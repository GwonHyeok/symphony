defmodule SymphonyElixir.ClaudeCode.CLI do
  @moduledoc """
  Claude Code CLI wrapper for Symphony orchestration.

  Each turn spawns a `claude` CLI process with `--output-format stream-json`
  and parses the NDJSON output. Multi-turn sessions use `--resume` with the
  session UUID from the first turn's `system/init` event.
  """

  require Logger
  alias SymphonyElixir.{Config, PathSafety, SSH}
  alias SymphonyElixir.ClaudeCode.StreamParser

  @port_line_bytes 1_048_576
  @max_stream_log_bytes 1_000

  @type turn_result :: %{
          session_id: String.t(),
          result: :turn_completed | {:turn_failed, term()},
          usage: map(),
          total_cost_usd: float(),
          duration_ms: integer(),
          num_turns: integer()
        }

  @spec run_turn(Path.t(), String.t(), map(), keyword()) :: {:ok, turn_result()} | {:error, term()}
  def run_turn(workspace, prompt, issue, opts \\ []) do
    worker_host = Keyword.get(opts, :worker_host)
    on_message = Keyword.get(opts, :on_message, &default_on_message/1)

    with {:ok, validated_workspace} <- validate_workspace(workspace, worker_host) do
      command = build_command(validated_workspace, prompt, opts)
      metadata = %{issue_id: issue.id, issue_identifier: issue.identifier}

      Logger.info("Starting Claude Code turn for issue_id=#{issue.id} issue_identifier=#{issue.identifier}")

      case start_port(command, worker_host) do
        {:ok, port} ->
          port_metadata = port_metadata(port, worker_host)
          full_metadata = Map.merge(metadata, port_metadata)

          try do
            timeout_ms = Config.settings!().claude_code.turn_timeout_ms

            case receive_loop(port, on_message, timeout_ms, "", full_metadata) do
              {:ok, turn_result} ->
                {:ok, turn_result}

              {:error, reason} ->
                {:error, reason}
            end
          after
            stop_port(port)
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec build_command(Path.t(), String.t(), keyword()) :: String.t()
  def build_command(workspace, prompt, opts) do
    name = Keyword.get(opts, :name)
    resume = Keyword.get(opts, :resume)

    if name && resume do
      raise ArgumentError, "name and resume are mutually exclusive"
    end

    settings = Config.settings!().claude_code

    parts =
      [
        "cd #{shell_escape(workspace)} &&",
        # Do NOT shell-escape — this is a shell command fragment (e.g., "claude" or "/usr/local/bin/claude")
        settings.command,
        "-p #{shell_escape(prompt)}",
        "--output-format stream-json",
        "--verbose",
        "--dangerously-skip-permissions"
      ]
      |> append_if(name, "--name #{shell_escape(name)}")
      |> append_if(resume, "--resume #{shell_escape(resume)}")
      |> append_if(name && settings.model, "--model #{shell_escape(settings.model)}")
      |> append_mcp_config(settings.mcp_config_path)
      |> append_if(
        settings.append_system_prompt && settings.append_system_prompt != "",
        "--append-system-prompt #{shell_escape(settings.append_system_prompt)}"
      )
      |> append_if(settings.max_budget_usd, "--max-budget-usd #{settings.max_budget_usd}")

    Enum.join(parts, " ")
  end

  # --- Private ---

  defp validate_workspace(workspace, nil) when is_binary(workspace) do
    expanded = Path.expand(workspace)
    expanded_root = Path.expand(Config.settings!().workspace.root)
    expanded_root_prefix = expanded_root <> "/"

    with {:ok, canonical} <- PathSafety.canonicalize(expanded),
         {:ok, canonical_root} <- PathSafety.canonicalize(expanded_root) do
      canonical_root_prefix = canonical_root <> "/"

      cond do
        canonical == canonical_root ->
          {:error, {:invalid_workspace_cwd, :workspace_root, canonical}}

        String.starts_with?(canonical <> "/", canonical_root_prefix) ->
          {:ok, canonical}

        String.starts_with?(expanded <> "/", expanded_root_prefix) ->
          {:error, {:invalid_workspace_cwd, :symlink_escape, expanded, canonical_root}}

        true ->
          {:error, {:invalid_workspace_cwd, :outside_workspace_root, canonical, canonical_root}}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, {:invalid_workspace_cwd, :path_unreadable, path, reason}}
    end
  end

  defp validate_workspace(workspace, worker_host)
       when is_binary(workspace) and is_binary(worker_host) do
    cond do
      String.trim(workspace) == "" ->
        {:error, {:invalid_workspace_cwd, :empty_remote_workspace, worker_host}}

      String.contains?(workspace, ["\n", "\r", <<0>>]) ->
        {:error, {:invalid_workspace_cwd, :invalid_remote_workspace, worker_host, workspace}}

      true ->
        {:ok, workspace}
    end
  end

  defp start_port(command, nil) do
    executable = System.find_executable("bash")

    if is_nil(executable) do
      {:error, :bash_not_found}
    else
      port =
        Port.open(
          {:spawn_executable, String.to_charlist(executable)},
          [
            :binary,
            :exit_status,
            :stderr_to_stdout,
            args: [~c"-lc", String.to_charlist(command)],
            line: @port_line_bytes
          ]
        )

      {:ok, port}
    end
  end

  defp start_port(command, worker_host) when is_binary(worker_host) do
    SSH.start_port(worker_host, command, line: @port_line_bytes)
  end

  defp receive_loop(port, on_message, timeout_ms, pending_line, metadata) do
    receive do
      {^port, {:data, {:eol, chunk}}} ->
        line = pending_line <> to_string(chunk)
        handle_line(port, on_message, line, timeout_ms, metadata)

      {^port, {:data, {:noeol, chunk}}} ->
        receive_loop(port, on_message, timeout_ms, pending_line <> to_string(chunk), metadata)

      {^port, {:exit_status, status}} ->
        if status == 0 do
          # Clean exit without a result event — unexpected
          {:error, :unexpected_clean_exit}
        else
          {:error, {:port_exit, status}}
        end
    after
      timeout_ms -> {:error, :turn_timeout}
    end
  end

  defp handle_line(port, on_message, line, timeout_ms, metadata) do
    case StreamParser.parse_line(line) do
      {:ok, %{type: "system", subtype: "init"} = event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)
        updated_metadata = Map.put(metadata, :session_id, event.session_id)
        receive_loop(port, on_message, timeout_ms, "", updated_metadata)

      {:ok, %{type: "result", subtype: "success"} = event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)

        {:ok,
         %{
           session_id: event.session_id || metadata[:session_id],
           result: :turn_completed,
           usage: symphony_event[:usage] || %{},
           total_cost_usd: symphony_event[:total_cost_usd] || 0.0,
           duration_ms: symphony_event[:duration_ms] || 0,
           num_turns: symphony_event[:num_turns] || 0
         }}

      {:ok, %{type: "result"} = event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)

        {:error,
         {:turn_failed,
          %{
            session_id: event.session_id || metadata[:session_id],
            errors: symphony_event[:errors] || [],
            subtype: event.subtype,
            usage: symphony_event[:usage] || %{},
            total_cost_usd: symphony_event[:total_cost_usd] || 0.0
          }}}

      {:ok, %{type: "assistant"} = event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)
        receive_loop(port, on_message, timeout_ms, "", metadata)

      {:ok, %{type: "user"} = event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)
        receive_loop(port, on_message, timeout_ms, "", metadata)

      {:ok, %{type: "system", subtype: "api_retry"} = event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)
        Logger.warning("Claude Code API retry: attempt=#{event.raw["attempt"]} error=#{event.raw["error"]}")
        receive_loop(port, on_message, timeout_ms, "", metadata)

      {:ok, event} ->
        symphony_event = StreamParser.to_symphony_event(event, metadata)
        emit_message(on_message, symphony_event)
        receive_loop(port, on_message, timeout_ms, "", metadata)

      {:error, _} ->
        log_non_json_line(line)
        receive_loop(port, on_message, timeout_ms, "", metadata)
    end
  end

  defp port_metadata(port, worker_host) when is_port(port) do
    base =
      case :erlang.port_info(port, :os_pid) do
        {:os_pid, pid} -> %{claude_pid: to_string(pid)}
        _ -> %{}
      end

    case worker_host do
      host when is_binary(host) -> Map.put(base, :worker_host, host)
      _ -> base
    end
  end

  defp stop_port(port) when is_port(port) do
    case :erlang.port_info(port) do
      :undefined ->
        :ok

      _ ->
        try do
          Port.close(port)
          :ok
        rescue
          ArgumentError -> :ok
        end
    end
  end

  defp emit_message(on_message, event) when is_function(on_message, 1) do
    on_message.(event)
  end

  defp log_non_json_line(line) do
    text = line |> to_string() |> String.trim() |> String.slice(0, @max_stream_log_bytes)

    if text != "" do
      if String.match?(text, ~r/\b(error|warn|warning|failed|fatal|panic|exception)\b/i) do
        Logger.warning("Claude Code output: #{text}")
      else
        Logger.debug("Claude Code output: #{text}")
      end
    end
  end

  defp shell_escape(nil), do: "''"

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  # Reads the MCP config file, resolves relative paths in server `args` to absolute
  # paths based on the config file's directory, and returns inline JSON for --mcp-config.
  # This is necessary because `claude` runs with cwd set to the workspace directory,
  # but the MCP server scripts live relative to the Symphony project, not the workspace.
  defp append_mcp_config(parts, nil), do: parts

  defp append_mcp_config(parts, config_path) do
    abs_config_path =
      if Path.type(config_path) == :absolute do
        config_path
      else
        workflow_dir = SymphonyElixir.Workflow.workflow_file_path() |> Path.dirname()
        Path.join(workflow_dir, config_path) |> Path.expand()
      end

    case File.read(abs_config_path) do
      {:ok, content} ->
        case Jason.decode(content) do
          {:ok, config} ->
            # Resolve relative args paths from the workflow file's directory (project root),
            # not from the MCP config file's directory
            project_root = SymphonyElixir.Workflow.workflow_file_path() |> Path.dirname()
            resolved = resolve_mcp_server_paths(config, project_root)
            inline_json = Jason.encode!(resolved)
            parts ++ ["--mcp-config #{shell_escape(inline_json)}", "--strict-mcp-config"]

          {:error, _} ->
            Logger.warning("Failed to parse MCP config at #{abs_config_path}, passing path directly")
            parts ++ ["--mcp-config #{shell_escape(abs_config_path)}", "--strict-mcp-config"]
        end

      {:error, reason} ->
        Logger.warning("Failed to read MCP config at #{abs_config_path}: #{inspect(reason)}")
        parts
    end
  end

  defp resolve_mcp_server_paths(%{"mcpServers" => servers} = config, base_dir) when is_map(servers) do
    resolved_servers =
      Map.new(servers, fn {name, server} ->
        {name, resolve_server_args(server, base_dir)}
      end)

    Map.put(config, "mcpServers", resolved_servers)
  end

  defp resolve_mcp_server_paths(config, _base_dir), do: config

  defp resolve_server_args(%{"args" => args} = server, base_dir) when is_list(args) do
    resolved_args =
      Enum.map(args, fn
        arg when is_binary(arg) ->
          if Path.type(arg) == :relative and String.contains?(arg, "/") do
            Path.join(base_dir, arg) |> Path.expand()
          else
            arg
          end

        other ->
          other
      end)

    Map.put(server, "args", resolved_args)
  end

  defp resolve_server_args(server, _base_dir), do: server

  defp append_if(parts, nil, _arg), do: parts
  defp append_if(parts, false, _arg), do: parts
  defp append_if(parts, _truthy, arg), do: parts ++ [arg]

  defp default_on_message(_), do: :ok
end
