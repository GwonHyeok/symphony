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
