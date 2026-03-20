# Codex to Claude Code Migration Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace Symphony's Codex execution layer with Claude Code CLI, eliminating the OpenAI dependency.

**Architecture:** Per-turn CLI invocation via `claude -p --output-format stream-json --verbose`, with `--resume` for multi-turn sessions. MCP server for `linear_graphql` tool. All other Symphony layers (Orchestrator, Workspace, Tracker) unchanged.

**Tech Stack:** Elixir/OTP, Claude Code CLI, Node.js (MCP server), ExUnit

**Spec:** `docs/superpowers/specs/2026-03-20-codex-to-claude-code-design.md`

---

## File Structure

### New Files
| File | Responsibility |
|---|---|
| `lib/symphony_elixir/claude_code/cli.ex` | Claude Code CLI wrapper — command assembly, Port execution, stream receive loop |
| `lib/symphony_elixir/claude_code/stream_parser.ex` | NDJSON stream-json line parsing and Symphony event conversion |
| `priv/mcp/linear_graphql/index.js` | Node.js MCP server exposing `linear_graphql` tool |
| `priv/mcp/linear_graphql/package.json` | MCP server dependencies |
| `priv/mcp/symphony-mcp.json` | MCP config file for `--mcp-config` flag |
| `test/symphony_elixir/claude_code/stream_parser_test.exs` | StreamParser unit tests |
| `test/symphony_elixir/claude_code/cli_test.exs` | CLI module unit tests |

### Modified Files
| File | Changes |
|---|---|
| `lib/symphony_elixir/config/schema.ex` | Replace `Codex` schema with `ClaudeCode` schema |
| `lib/symphony_elixir/config.ex` | Remove `codex_runtime_settings`, add `claude_code` accessors |
| `lib/symphony_elixir/agent_runner.ex` | Replace `AppServer` calls with `ClaudeCode.CLI` calls |
| `lib/symphony_elixir/orchestrator.ex` | Rename `codex_*` → `claude_*` fields, messages, metrics |
| `lib/symphony_elixir/status_dashboard.ex` | Rename `codex_*` functions and references |
| `lib/symphony_elixir_web/presenter.ex` | Rename `codex_*` field references |
| `lib/symphony_elixir_web/live/dashboard_live.ex` | Rename `codex_*` template references |
| `elixir/WORKFLOW.md` | Front matter: `codex:` → `claude_code:` |
| `test/symphony_elixir/workspace_and_config_test.exs` | Update Codex schema tests to ClaudeCode |
| `test/symphony_elixir/core_test.exs` | Update config tests |
| `test/symphony_elixir/orchestrator_status_test.exs` | Rename codex references |
| `test/symphony_elixir/extensions_test.exs` | Rename `codex_*` field references (last_codex_event, codex_input_tokens, etc.) |
| `test/symphony_elixir/status_dashboard_snapshot_test.exs` | Update snapshot references |
| `test/support/test_support.exs` | Update config helpers |

### Deleted Files
| File | Reason |
|---|---|
| `lib/symphony_elixir/codex/app_server.ex` | Replaced by `claude_code/cli.ex` |
| `lib/symphony_elixir/codex/dynamic_tool.ex` | Replaced by MCP server |
| `test/symphony_elixir/app_server_test.exs` | Replaced by `claude_code/cli_test.exs` |
| `test/symphony_elixir/dynamic_tool_test.exs` | Replaced by MCP server tests |

---

## Task Execution Order

Tasks must be executed in this order due to dependencies:

1. **Task 1: Config Schema** — Must be first because all new modules depend on `Config.settings!().claude_code`
2. **Task 2: StreamParser** — No external dependencies after config is updated
3. **Task 3: ClaudeCode.CLI** — Depends on StreamParser and Config
4. **Task 4: MCP Server** — Independent (Node.js), can run in parallel with Task 3
5. **Task 5: AgentRunner** — Depends on CLI module
6. **Task 6: Orchestrator** — Depends on AgentRunner message key changes
7. **Task 7: StatusDashboard and Phoenix** — Depends on Orchestrator field renames
8. **Task 8: WORKFLOW.md and Cleanup** — Final cleanup, depends on all above
9. **Task 9: Final Verification** — Must be last

---

### Task 1: Config Schema — Replace Codex with ClaudeCode

This task MUST run first — all new modules depend on `Config.settings!().claude_code`.

**Files:**
- Modify: `lib/symphony_elixir/config/schema.ex` (lines 153-200, 270, 362, 380-386)
- Modify: `lib/symphony_elixir/config.ex` (lines 23-27, 64-73, 101-115)
- Modify: `test/symphony_elixir/workspace_and_config_test.exs`
- Modify: `test/symphony_elixir/core_test.exs`
- Modify: `test/support/test_support.exs`

- [ ] **Step 1: Replace Codex schema module in `config/schema.ex`**

Replace the `Codex` module (lines 153-200) with:

```elixir
defmodule ClaudeCode do
  @moduledoc false
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  embedded_schema do
    field(:command, :string, default: "claude")
    field(:model, :string, default: "claude-sonnet-4-6")
    field(:mcp_config_path, :string)
    field(:append_system_prompt, :string)
    field(:max_budget_usd, :float)
    field(:turn_timeout_ms, :integer, default: 3_600_000)
    field(:stall_timeout_ms, :integer, default: 300_000)
  end

  @spec changeset(%__MODULE__{}, map()) :: Ecto.Changeset.t()
  def changeset(schema, attrs) do
    schema
    |> cast(
      attrs,
      [:command, :model, :mcp_config_path, :append_system_prompt, :max_budget_usd,
       :turn_timeout_ms, :stall_timeout_ms],
      empty_values: []
    )
    |> validate_required([:command])
    |> validate_number(:turn_timeout_ms, greater_than: 0)
    |> validate_number(:stall_timeout_ms, greater_than_or_equal_to: 0)
    |> validate_number(:max_budget_usd, greater_than: 0)
  end
end
```

- [ ] **Step 2: Update embeds_one in top-level schema (line 270)**

Replace `embeds_one(:codex, Codex, ...)` with `embeds_one(:claude_code, ClaudeCode, on_replace: :update, defaults_to_struct: true)`.

- [ ] **Step 3: Update cast_embed in changeset (line 362)**

Replace `cast_embed(:codex, with: &Codex.changeset/2)` with `cast_embed(:claude_code, with: &ClaudeCode.changeset/2)`.

- [ ] **Step 4: Update finalize_settings (lines 380-386)**

Remove the `codex` block that normalizes `approval_policy` and `turn_sandbox_policy`. Keep `tracker` and `workspace` finalization.

- [ ] **Step 5: Remove `resolve_turn_sandbox_policy` and `resolve_runtime_turn_sandbox_policy` functions (lines 292-318)**

These are Codex-specific. Delete them.

- [ ] **Step 6: Remove `StringOrMap` type if only used by Codex**

Check if `StringOrMap` (lines 14-38) is used elsewhere. If only by `Codex.approval_policy`, delete it.

- [ ] **Step 7: Update `config.ex`**

Remove: `@type codex_runtime_settings` (lines 23-27), `codex_turn_sandbox_policy/1` (lines 64-73), `codex_runtime_settings/2` (lines 101-115).

- [ ] **Step 8: Update test files**

In `workspace_and_config_test.exs`: Replace `alias SymphonyElixir.Config.Schema.{Codex, StringOrMap}` with `alias SymphonyElixir.Config.Schema.ClaudeCode`. Update all `.codex` → `.claude_code`.

In `core_test.exs` and `test_support.exs`: Update config fixtures `codex:` → `claude_code:`.

- [ ] **Step 9: Run config tests**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test test/symphony_elixir/workspace_and_config_test.exs test/symphony_elixir/core_test.exs`
Expected: All PASS

- [ ] **Step 10: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add lib/symphony_elixir/config/ lib/symphony_elixir/config.ex test/
git commit -m "refactor: replace Codex config schema with ClaudeCode"
```

---

### Task 2: StreamParser Module

**Files:**
- Create: `lib/symphony_elixir/claude_code/stream_parser.ex`
- Create: `test/symphony_elixir/claude_code/stream_parser_test.exs`

- [ ] **Step 1: Write failing tests for `parse_line/1`**

```elixir
# test/symphony_elixir/claude_code/stream_parser_test.exs
defmodule SymphonyElixir.ClaudeCode.StreamParserTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.StreamParser

  describe "parse_line/1" do
    test "parses system/init event" do
      line = Jason.encode!(%{
        "type" => "system",
        "subtype" => "init",
        "session_id" => "dfca8497-3e49-4487-896c-7d318fe4821f",
        "model" => "claude-sonnet-4-6",
        "tools" => ["Bash", "Edit", "Read"],
        "mcp_servers" => [%{"name" => "symphony-linear", "status" => "connected"}],
        "permissionMode" => "bypassPermissions",
        "uuid" => "uuid-1"
      })

      assert {:ok, %{type: "system", subtype: "init", session_id: "dfca8497-3e49-4487-896c-7d318fe4821f"}} =
               StreamParser.parse_line(line)
    end

    test "parses result/success event" do
      line = Jason.encode!(%{
        "type" => "result",
        "subtype" => "success",
        "session_id" => "abc-123",
        "is_error" => false,
        "duration_ms" => 45000,
        "num_turns" => 3,
        "result" => "final output",
        "total_cost_usd" => 0.12,
        "usage" => %{
          "input_tokens" => 1234,
          "output_tokens" => 567,
          "cache_creation_input_tokens" => 100,
          "cache_read_input_tokens" => 200
        },
        "uuid" => "uuid-2"
      })

      assert {:ok, %{type: "result", subtype: "success", session_id: "abc-123"}} =
               StreamParser.parse_line(line)
    end

    test "parses result/error event" do
      line = Jason.encode!(%{
        "type" => "result",
        "subtype" => "error_during_execution",
        "session_id" => "abc-123",
        "is_error" => true,
        "errors" => ["something went wrong"],
        "usage" => %{"input_tokens" => 100, "output_tokens" => 50},
        "total_cost_usd" => 0.05,
        "uuid" => "uuid-3"
      })

      assert {:ok, %{type: "result", subtype: "error_during_execution"}} =
               StreamParser.parse_line(line)
    end

    test "parses assistant event" do
      line = Jason.encode!(%{
        "type" => "assistant",
        "session_id" => "abc-123",
        "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "hello"}]},
        "uuid" => "uuid-4"
      })

      assert {:ok, %{type: "assistant"}} = StreamParser.parse_line(line)
    end

    test "parses user event" do
      line = Jason.encode!(%{
        "type" => "user",
        "session_id" => "abc-123",
        "message" => %{"role" => "user", "content" => []},
        "uuid" => "uuid-5"
      })

      assert {:ok, %{type: "user"}} = StreamParser.parse_line(line)
    end

    test "parses system/api_retry event" do
      line = Jason.encode!(%{
        "type" => "system",
        "subtype" => "api_retry",
        "session_id" => "abc-123",
        "attempt" => 1,
        "max_retries" => 3,
        "retry_delay_ms" => 5000,
        "error_status" => 429,
        "error" => "rate_limit",
        "uuid" => "uuid-6"
      })

      assert {:ok, %{type: "system", subtype: "api_retry"}} = StreamParser.parse_line(line)
    end

    test "returns error for non-JSON" do
      assert {:error, _} = StreamParser.parse_line("not json at all")
    end

    test "returns error for empty string" do
      assert {:error, _} = StreamParser.parse_line("")
    end
  end

  describe "to_symphony_event/2" do
    test "converts system/init to session_started" do
      parsed = %{type: "system", subtype: "init", session_id: "abc-123", raw: %{}}
      metadata = %{claude_pid: "1234"}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :session_started
      assert event.session_id == "abc-123"
    end

    test "converts result/success to turn_completed" do
      parsed = %{
        type: "result", subtype: "success", session_id: "abc-123",
        raw: %{
          "usage" => %{"input_tokens" => 100, "output_tokens" => 50},
          "total_cost_usd" => 0.05, "duration_ms" => 1000, "num_turns" => 1
        }
      }
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :turn_completed
    end

    test "converts result/error_* to turn_failed" do
      parsed = %{
        type: "result", subtype: "error_during_execution", session_id: "abc-123",
        raw: %{"errors" => ["failed"], "usage" => %{}, "total_cost_usd" => 0.01}
      }
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :turn_failed
    end

    test "converts assistant to notification" do
      parsed = %{type: "assistant", session_id: "abc-123", raw: %{}}
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :notification
    end
  end
end
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test test/symphony_elixir/claude_code/stream_parser_test.exs`
Expected: Compilation error — `SymphonyElixir.ClaudeCode.StreamParser` module not found

- [ ] **Step 3: Implement StreamParser module**

```elixir
# lib/symphony_elixir/claude_code/stream_parser.ex
defmodule SymphonyElixir.ClaudeCode.StreamParser do
  @moduledoc """
  Parses Claude Code CLI stream-json (NDJSON) output lines into structured events.
  """

  @type parsed_event :: %{
          type: String.t(),
          subtype: String.t() | nil,
          session_id: String.t() | nil,
          raw: map()
        }

  @spec parse_line(String.t()) :: {:ok, parsed_event()} | {:error, term()}
  def parse_line(line) when is_binary(line) do
    trimmed = String.trim(line)

    case Jason.decode(trimmed) do
      {:ok, %{"type" => type} = payload} ->
        {:ok,
         %{
           type: type,
           subtype: Map.get(payload, "subtype"),
           session_id: Map.get(payload, "session_id"),
           raw: payload
         }}

      {:ok, _payload} ->
        {:error, :missing_type_field}

      {:error, reason} ->
        {:error, {:json_decode_failed, reason}}
    end
  end

  def parse_line(_), do: {:error, :invalid_input}

  @spec to_symphony_event(parsed_event(), map()) :: map()
  def to_symphony_event(%{type: "system", subtype: "init"} = event, metadata) do
    metadata
    |> Map.merge(%{
      event: :session_started,
      session_id: event.session_id,
      payload: event.raw,
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(%{type: "result", subtype: "success"} = event, metadata) do
    usage = get_in(event.raw, ["usage"]) || %{}

    metadata
    |> Map.merge(%{
      event: :turn_completed,
      session_id: event.session_id,
      payload: event.raw,
      usage: normalize_usage(usage),
      total_cost_usd: Map.get(event.raw, "total_cost_usd", 0.0),
      duration_ms: Map.get(event.raw, "duration_ms", 0),
      num_turns: Map.get(event.raw, "num_turns", 0),
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(%{type: "result"} = event, metadata) do
    metadata
    |> Map.merge(%{
      event: :turn_failed,
      session_id: event.session_id,
      payload: event.raw,
      errors: Map.get(event.raw, "errors", []),
      usage: normalize_usage(get_in(event.raw, ["usage"]) || %{}),
      total_cost_usd: Map.get(event.raw, "total_cost_usd", 0.0),
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(%{type: "assistant"} = event, metadata) do
    metadata
    |> Map.merge(%{
      event: :notification,
      session_id: event.session_id,
      payload: event.raw,
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(%{type: "user"} = event, metadata) do
    metadata
    |> Map.merge(%{
      event: :notification,
      session_id: event.session_id,
      payload: event.raw,
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(%{type: "system", subtype: "compact_boundary"} = event, metadata) do
    metadata
    |> Map.merge(%{
      event: :compact_boundary,
      session_id: event.session_id,
      payload: event.raw,
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(%{type: "system", subtype: "api_retry"} = event, metadata) do
    metadata
    |> Map.merge(%{
      event: :api_retry,
      session_id: event.session_id,
      payload: event.raw,
      attempt: Map.get(event.raw, "attempt"),
      error_status: Map.get(event.raw, "error_status"),
      retry_delay_ms: Map.get(event.raw, "retry_delay_ms"),
      timestamp: DateTime.utc_now()
    })
  end

  def to_symphony_event(event, metadata) do
    metadata
    |> Map.merge(%{
      event: :other,
      session_id: event.session_id,
      payload: event.raw,
      timestamp: DateTime.utc_now()
    })
  end

  defp normalize_usage(usage) when is_map(usage) do
    input = Map.get(usage, "input_tokens", 0)
    output = Map.get(usage, "output_tokens", 0)

    %{
      input_tokens: input,
      output_tokens: output,
      total_tokens: input + output,
      cache_creation_input_tokens: Map.get(usage, "cache_creation_input_tokens", 0),
      cache_read_input_tokens: Map.get(usage, "cache_read_input_tokens", 0)
    }
  end
end
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test test/symphony_elixir/claude_code/stream_parser_test.exs`
Expected: All tests PASS

- [ ] **Step 5: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add lib/symphony_elixir/claude_code/stream_parser.ex test/symphony_elixir/claude_code/stream_parser_test.exs
git commit -m "feat: add ClaudeCode.StreamParser for stream-json parsing"
```

---

### Task 3: ClaudeCode.CLI Module

**Files:**
- Create: `lib/symphony_elixir/claude_code/cli.ex`
- Create: `test/symphony_elixir/claude_code/cli_test.exs`

- [ ] **Step 1: Write failing tests for command building and turn result parsing**

```elixir
# test/symphony_elixir/claude_code/cli_test.exs
defmodule SymphonyElixir.ClaudeCode.CLITest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.CLI

  describe "build_command/3" do
    test "builds first turn command with --name" do
      command = CLI.build_command("/workspace/SYM-123", "do the work", name: "SYM-123")

      assert String.contains?(command, "cd '/workspace/SYM-123'")
      assert String.contains?(command, "-p")
      assert String.contains?(command, "--output-format stream-json")
      assert String.contains?(command, "--verbose")
      assert String.contains?(command, "--dangerously-skip-permissions")
      assert String.contains?(command, "--name 'SYM-123'")
      refute String.contains?(command, "--resume")
    end

    test "builds resume turn command with --resume" do
      command = CLI.build_command("/workspace/SYM-123", "continue", resume: "abc-uuid-123")

      assert String.contains?(command, "--resume 'abc-uuid-123'")
      refute String.contains?(command, "--name")
    end

    test "raises if both name and resume provided" do
      assert_raise ArgumentError, fn ->
        CLI.build_command("/workspace", "prompt", name: "SYM-123", resume: "uuid")
      end
    end

    test "includes --model from settings" do
      command = CLI.build_command("/workspace", "prompt", name: "test")
      assert String.contains?(command, "--model")
    end

    test "includes --mcp-config when configured" do
      command = CLI.build_command("/workspace", "prompt", name: "test")
      # Will depend on Config.settings!() — test with mock config
    end
  end
end
```

Note: Full CLI tests will need Config mocking. The `build_command` function should be public for testability. The `run_turn` function will be tested via integration tests with a mock CLI script.

- [ ] **Step 2: Run tests to verify they fail**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test test/symphony_elixir/claude_code/cli_test.exs`
Expected: Compilation error — module not found

- [ ] **Step 3: Implement CLI module**

```elixir
# lib/symphony_elixir/claude_code/cli.ex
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
        settings.command,  # Do NOT shell-escape — this is a shell command fragment (e.g., "claude" or "/usr/local/bin/claude")
        "-p #{shell_escape(prompt)}",
        "--output-format stream-json",
        "--verbose",
        "--dangerously-skip-permissions"
      ]
      |> append_if(name, "--name #{shell_escape(name)}")
      |> append_if(resume, "--resume #{shell_escape(resume)}")
      |> append_if(name && settings.model, "--model #{shell_escape(settings.model)}")
      |> append_if(settings.mcp_config_path, "--mcp-config #{shell_escape(settings.mcp_config_path)}")
      |> append_if(settings.mcp_config_path, "--strict-mcp-config")
      |> append_if(settings.append_system_prompt && settings.append_system_prompt != "",
           "--append-system-prompt #{shell_escape(settings.append_system_prompt)}")
      |> append_if(settings.max_budget_usd,
           "--max-budget-usd #{settings.max_budget_usd}")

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
      :undefined -> :ok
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

  defp append_if(parts, nil, _arg), do: parts
  defp append_if(parts, false, _arg), do: parts
  defp append_if(parts, _truthy, arg), do: parts ++ [arg]

  defp default_on_message(_), do: :ok
end
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test test/symphony_elixir/claude_code/cli_test.exs`
Expected: All tests PASS

- [ ] **Step 5: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add lib/symphony_elixir/claude_code/cli.ex test/symphony_elixir/claude_code/cli_test.exs
git commit -m "feat: add ClaudeCode.CLI module for Claude Code integration"
```

---

### Task 4: MCP Server for linear_graphql

**Files:**
- Create: `priv/mcp/linear_graphql/package.json`
- Create: `priv/mcp/linear_graphql/index.js`
- Create: `priv/mcp/symphony-mcp.json`

- [ ] **Step 1: Create package.json**

```json
{
  "name": "symphony-linear-mcp",
  "version": "1.0.0",
  "private": true,
  "type": "module",
  "dependencies": {
    "@modelcontextprotocol/sdk": "^1.0.0"
  }
}
```

- [ ] **Step 2: Implement MCP server**

```javascript
// priv/mcp/linear_graphql/index.js
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";

const LINEAR_ENDPOINT = process.env.LINEAR_ENDPOINT || "https://api.linear.app/graphql";
const LINEAR_API_KEY = process.env.LINEAR_API_KEY;

const server = new McpServer({
  name: "symphony-linear",
  version: "1.0.0",
});

server.tool(
  "linear_graphql",
  "Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.",
  {
    query: { type: "string", description: "GraphQL query or mutation document to execute against Linear." },
    variables: { type: "object", description: "Optional GraphQL variables object.", default: {} },
  },
  async ({ query, variables }) => {
    if (!LINEAR_API_KEY) {
      return {
        content: [{ type: "text", text: JSON.stringify({ error: { message: "LINEAR_API_KEY not set" } }) }],
        isError: true,
      };
    }

    try {
      const response = await fetch(LINEAR_ENDPOINT, {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          Authorization: LINEAR_API_KEY,
        },
        body: JSON.stringify({ query, variables: variables || {} }),
      });

      if (!response.ok) {
        return {
          content: [{ type: "text", text: JSON.stringify({ error: { message: `HTTP ${response.status}`, status: response.status } }) }],
          isError: true,
        };
      }

      const data = await response.json();
      const hasErrors = data.errors && data.errors.length > 0;

      return {
        content: [{ type: "text", text: JSON.stringify(data, null, 2) }],
        isError: hasErrors,
      };
    } catch (err) {
      return {
        content: [{ type: "text", text: JSON.stringify({ error: { message: err.message } }) }],
        isError: true,
      };
    }
  }
);

const transport = new StdioServerTransport();
await server.connect(transport);
```

- [ ] **Step 3: Create MCP config file**

```json
{
  "mcpServers": {
    "symphony-linear": {
      "command": "node",
      "args": ["priv/mcp/linear_graphql/index.js"],
      "env": {
        "LINEAR_API_KEY": "${LINEAR_API_KEY}",
        "LINEAR_ENDPOINT": "${LINEAR_ENDPOINT:-https://api.linear.app/graphql}"
      }
    }
  }
}
```

Note: The `args` path is relative to Symphony's working directory. For production, use an absolute path via `claude_code.mcp_config_path` in WORKFLOW.md.

- [ ] **Step 4: Install dependencies**

Run: `cd /Users/ghyeok/Developments/symphony/elixir/priv/mcp/linear_graphql && npm install`

- [ ] **Step 5: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add priv/mcp/
git commit -m "feat: add linear_graphql MCP server for Claude Code integration"
```

---

### Task 5: AgentRunner — Replace AppServer with ClaudeCode.CLI

**Files:**
- Modify: `lib/symphony_elixir/agent_runner.ex`

- [ ] **Step 1: Update aliases and module doc**

Replace:
```elixir
alias SymphonyElixir.Codex.AppServer
```
With:
```elixir
alias SymphonyElixir.ClaudeCode.CLI, as: ClaudeCodeCLI
```

Update `@moduledoc` to say "Executes a single Linear issue in its workspace with Claude Code."

- [ ] **Step 2: Replace `run_codex_turns` with `run_claude_turns`**

Replace `run_codex_turns/5` (lines 79-89) — remove `AppServer.start_session` / `stop_session` wrapping:

```elixir
defp run_claude_turns(workspace, issue, claude_update_recipient, opts, worker_host) do
  max_turns = Keyword.get(opts, :max_turns, Config.settings!().agent.max_turns)
  issue_state_fetcher = Keyword.get(opts, :issue_state_fetcher, &Tracker.fetch_issue_states_by_ids/1)

  do_run_claude_turns(workspace, issue, claude_update_recipient, opts, issue_state_fetcher,
    1, max_turns, _session_id = nil, worker_host)
end
```

- [ ] **Step 3: Replace `do_run_codex_turns` with `do_run_claude_turns`**

```elixir
defp do_run_claude_turns(workspace, issue, claude_update_recipient, opts,
       issue_state_fetcher, turn_number, max_turns, session_id, worker_host) do
  prompt = build_turn_prompt(issue, opts, turn_number, max_turns)

  turn_opts =
    case session_id do
      nil -> [name: issue.identifier, worker_host: worker_host]
      id -> [resume: id, worker_host: worker_host]
    end
    |> Keyword.put(:on_message, claude_message_handler(claude_update_recipient, issue))

  with {:ok, turn_result} <- ClaudeCodeCLI.run_turn(workspace, prompt, issue, turn_opts) do
    new_session_id = turn_result.session_id || session_id

    Logger.info("Completed Claude Code turn for #{issue_context(issue)} session_id=#{new_session_id} workspace=#{workspace} turn=#{turn_number}/#{max_turns}")

    case continue_with_issue?(issue, issue_state_fetcher) do
      {:continue, refreshed} when turn_number < max_turns ->
        Logger.info("Continuing for #{issue_context(refreshed)} turn=#{turn_number}/#{max_turns}")
        do_run_claude_turns(workspace, refreshed, claude_update_recipient, opts,
          issue_state_fetcher, turn_number + 1, max_turns, new_session_id, worker_host)

      {:continue, refreshed} ->
        Logger.info("Reached max_turns for #{issue_context(refreshed)}")
        :ok

      {:done, _} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
```

- [ ] **Step 4: Rename message handlers and parameters**

Replace `codex_message_handler` → `claude_message_handler` and `send_codex_update` → `send_claude_update`.

Replace message key: `{:codex_worker_update, issue_id, message}` → `{:claude_worker_update, issue_id, message}`.

Rename parameter `codex_update_recipient` → `claude_update_recipient` in `run/3` (line 13), `run_on_worker_host/4` (line 29), and all functions that pass it.

**Note (deferred):** `build_turn_prompt/4` (line 136-144) says "The previous Codex turn completed normally" — this is intentionally deferred per spec Follow-Up Item #2. Do NOT change the prompt body in this task.

- [ ] **Step 5: Update `run_on_worker_host` to call `run_claude_turns`**

Replace `run_codex_turns(workspace, issue, ...)` with `run_claude_turns(workspace, issue, ...)`.

- [ ] **Step 6: Run existing tests**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test`
Expected: Compilation succeeds. Tests referencing old module names may need updating.

- [ ] **Step 7: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add lib/symphony_elixir/agent_runner.ex
git commit -m "refactor: replace AppServer with ClaudeCode.CLI in AgentRunner"
```

---

### Task 6: Orchestrator — Rename codex References

**Files:**
- Modify: `lib/symphony_elixir/orchestrator.ex` (lines 17-22, 40-41, 63-64, 184-204, 1147-1148, 1280-1351)

- [ ] **Step 1: Rename `@empty_codex_totals` → `@empty_claude_totals`**

At line 17-22, rename and add new fields:
```elixir
@empty_claude_totals %{
  input_tokens: 0,
  output_tokens: 0,
  total_tokens: 0,
  cache_creation_input_tokens: 0,
  cache_read_input_tokens: 0,
  total_cost_usd: 0.0,
  seconds_running: 0
}
```

- [ ] **Step 2: Rename State struct fields**

At lines 40-41:
```elixir
# Before
codex_totals: nil,
codex_rate_limits: nil
# After
claude_totals: nil,
claude_rate_limits: nil
```

At lines 63-64 (initialization):
```elixir
claude_totals: @empty_claude_totals,
claude_rate_limits: nil
```

- [ ] **Step 3: Rename message handlers**

At line 184: `{:codex_worker_update, ...}` → `{:claude_worker_update, ...}`
At line 204: catch-all handler same rename.
Rename `apply_codex_rate_limits/2` → `apply_claude_rate_limits/2`.

- [ ] **Step 4: Rename snapshot payload fields**

At lines 1147-1148:
```elixir
# Before
codex_totals: snapshot.codex_totals,
codex_rate_limits: snapshot.codex_rate_limits
# After
claude_totals: snapshot.claude_totals,
claude_rate_limits: snapshot.claude_rate_limits
```

- [ ] **Step 5: Remove delta-based token accounting and simplify**

The design spec says: "Delta tracking across streaming events within a turn is unnecessary — the orchestrator accumulates the result event's totals after each turn completes."

Remove these functions and their delta machinery:
- `apply_codex_token_delta/2` (line ~1315) → DELETE
- `apply_token_delta/2` (line ~1337) → DELETE
- `compute_token_delta` / `extract_token_delta` helpers → DELETE
- All `codex_last_reported_*` / `last_reported_*` fields in running entries → DELETE

Replace with a simpler `accumulate_claude_turn_totals/2` that takes the `result` event's usage and adds it to `claude_totals`:

```elixir
defp accumulate_claude_turn_totals(state, usage) when is_map(usage) do
  update_in(state.claude_totals, fn totals ->
    %{totals |
      input_tokens: totals.input_tokens + Map.get(usage, :input_tokens, 0),
      output_tokens: totals.output_tokens + Map.get(usage, :output_tokens, 0),
      total_tokens: totals.total_tokens + Map.get(usage, :total_tokens, 0),
      cache_creation_input_tokens: totals.cache_creation_input_tokens + Map.get(usage, :cache_creation_input_tokens, 0),
      cache_read_input_tokens: totals.cache_read_input_tokens + Map.get(usage, :cache_read_input_tokens, 0),
      total_cost_usd: totals.total_cost_usd + Map.get(usage, :total_cost_usd, 0.0)
    }
  end)
end
```

Rename `apply_codex_rate_limits/2` → `apply_claude_rate_limits/2`. Update to populate from `api_retry` events instead of Codex's structured rate limit fields.

Rename `integrate_codex_update/2` → `integrate_claude_update/2`.
Rename `summarize_codex_update/1` → `summarize_claude_update/1`.

Rewrite `record_session_completion_totals` — it currently calls the deleted `apply_token_delta`. Replace with:

```elixir
defp record_session_completion_totals(state, running_entry) when is_map(running_entry) do
  runtime_seconds = running_seconds(running_entry.started_at, DateTime.utc_now())
  update_in(state.claude_totals, fn totals ->
    %{totals | seconds_running: totals.seconds_running + runtime_seconds}
  end)
end
```

Token totals are now accumulated via `accumulate_claude_turn_totals/2` at turn completion, not at session completion. `record_session_completion_totals` only handles `seconds_running`.

- [ ] **Step 6: Rename running entry fields and update stall detection**

All `last_codex_event` → `last_claude_event`, `last_codex_timestamp` → `last_claude_timestamp`, `last_codex_message` → `last_claude_message`, `codex_app_server_pid` → `claude_pid`, `codex_input_tokens` → `claude_input_tokens`, etc.

Remove all `codex_last_reported_input_tokens`, `codex_last_reported_output_tokens`, `codex_last_reported_total_tokens` fields from running entries.

**Critical:** Update stall detection at line ~449: `Config.settings!().codex.stall_timeout_ms` → `Config.settings!().claude_code.stall_timeout_ms`.

Update stall error message at line ~482: `"stalled for #{elapsed_ms}ms without codex activity"` → `"stalled for #{elapsed_ms}ms without claude activity"`.

- [ ] **Step 7: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add lib/symphony_elixir/orchestrator.ex
git commit -m "refactor: rename codex references to claude in orchestrator"
```

---

### Task 7: StatusDashboard and Phoenix — Rename codex References

**Files:**
- Modify: `lib/symphony_elixir/status_dashboard.ex` (lines 339-341, 596-601, 1071-1520)
- Modify: `lib/symphony_elixir_web/presenter.ex` (lines 22, 79, 107-145, 182)
- Modify: `lib/symphony_elixir_web/live/dashboard_live.ex` (lines 96-98, 265)

- [ ] **Step 1: Rename functions in `status_dashboard.ex`**

Rename all `humanize_codex_*` functions:
- `humanize_codex_message/1` → `humanize_claude_message/1`
- `humanize_codex_event/3` → `humanize_claude_event/3`
- `humanize_codex_payload/1` → `humanize_claude_payload/1`
- `humanize_codex_method/2` → `humanize_claude_method/2`
- `humanize_codex_wrapper_event/2` → `humanize_claude_wrapper_event/2`

Rename field references: `codex_totals` → `claude_totals`, `codex_total_tokens` → `claude_total_tokens`, etc.

- [ ] **Step 2: Update `presenter.ex`**

Rename all `codex_*` field references to `claude_*`.
Update `StatusDashboard.humanize_codex_message` call to `humanize_claude_message`.

- [ ] **Step 3: Update `dashboard_live.ex`**

Rename template references: `@payload.codex_totals` → `@payload.claude_totals`.
Update display labels from "Codex" to "Claude".

- [ ] **Step 4: Update all remaining test files**

Update these test files — rename all `codex_` references to `claude_`:
- `test/symphony_elixir/orchestrator_status_test.exs`
- `test/symphony_elixir/extensions_test.exs` (has `last_codex_event`, `codex_input_tokens`, `codex_totals`, `codex_app_server_pid`, etc.)
- `test/symphony_elixir/status_dashboard_snapshot_test.exs`

Update snapshot fixture files in `test/fixtures/status_dashboard_snapshots/` if they contain `codex_` keys.

- [ ] **Step 5: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add lib/symphony_elixir/status_dashboard.ex lib/symphony_elixir_web/ test/
git commit -m "refactor: rename codex references to claude in dashboard and presenter"
```

---

### Task 8: WORKFLOW.md Front Matter and Cleanup

**Files:**
- Modify: `elixir/WORKFLOW.md` (front matter only)
- Delete: `lib/symphony_elixir/codex/app_server.ex`
- Delete: `lib/symphony_elixir/codex/dynamic_tool.ex`
- Delete: `test/symphony_elixir/app_server_test.exs`
- Delete: `test/symphony_elixir/dynamic_tool_test.exs`

- [ ] **Step 1: Update WORKFLOW.md front matter**

Replace:
```yaml
codex:
  command: codex --config shell_environment_policy.inherit=all --config model_reasoning_effort=xhigh --model gpt-5.3-codex app-server
  approval_policy: never
  thread_sandbox: workspace-write
  turn_sandbox_policy:
    type: workspaceWrite
```
With:
```yaml
claude_code:
  command: claude
  model: claude-sonnet-4-6
  mcp_config_path: priv/mcp/symphony-mcp.json
```

- [ ] **Step 2: Delete Codex modules**

```bash
rm lib/symphony_elixir/codex/app_server.ex
rm lib/symphony_elixir/codex/dynamic_tool.ex
rmdir lib/symphony_elixir/codex/   # if empty
```

- [ ] **Step 3: Delete Codex tests**

```bash
rm test/symphony_elixir/app_server_test.exs
rm test/symphony_elixir/dynamic_tool_test.exs
```

- [ ] **Step 4: Run full test suite**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test`
Expected: All tests PASS. No compilation errors referencing deleted modules.

- [ ] **Step 5: Commit**

```bash
cd /Users/ghyeok/Developments/symphony/elixir
git add -A
git commit -m "chore: remove Codex modules and update WORKFLOW.md for Claude Code"
```

---

### Task 9: Final Verification

- [ ] **Step 1: Run full test suite**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix test`
Expected: All tests PASS

- [ ] **Step 2: Run compilation with warnings as errors**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && mix compile --warnings-as-errors`
Expected: No warnings

- [ ] **Step 3: Verify no remaining Codex references**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && grep -r "Codex\.\|codex_\|codex:" lib/ --include="*.ex" --include="*.exs"`
Expected: No matches (except possibly in WORKFLOW.md prompt body, which is out of scope)

- [ ] **Step 4: Verify no remaining codex references in tests**

Run: `cd /Users/ghyeok/Developments/symphony/elixir && grep -r "Codex\.\|codex_" test/ --include="*.exs"`
Expected: No matches

- [ ] **Step 5: Commit any fixes**

If any issues found, fix and commit.
