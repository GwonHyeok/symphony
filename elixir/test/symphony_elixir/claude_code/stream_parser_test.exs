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

    test "converts result/success to turn_completed with usage" do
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
      assert event.usage.input_tokens == 100
      assert event.usage.output_tokens == 50
      assert event.usage.total_tokens == 150
      assert event.usage.cache_creation_input_tokens == 0
      assert event.usage.cache_read_input_tokens == 0
      assert event.total_cost_usd == 0.05
      assert event.duration_ms == 1000
      assert event.num_turns == 1
    end

    test "converts result/error_* to turn_failed" do
      parsed = %{
        type: "result", subtype: "error_during_execution", session_id: "abc-123",
        raw: %{"errors" => ["failed"], "usage" => %{}, "total_cost_usd" => 0.01}
      }
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :turn_failed
      assert event.errors == ["failed"]
    end

    test "converts assistant to notification" do
      parsed = %{type: "assistant", subtype: nil, session_id: "abc-123", raw: %{}}
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :notification
    end

    test "converts compact_boundary to compact_boundary" do
      parsed = %{type: "system", subtype: "compact_boundary", session_id: "abc-123", raw: %{}}
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :compact_boundary
      assert event.session_id == "abc-123"
    end

    test "converts api_retry to api_retry" do
      parsed = %{
        type: "system", subtype: "api_retry", session_id: "abc-123",
        raw: %{"attempt" => 2, "error_status" => 429, "retry_delay_ms" => 5000}
      }
      metadata = %{}

      event = StreamParser.to_symphony_event(parsed, metadata)
      assert event.event == :api_retry
      assert event.attempt == 2
      assert event.error_status == 429
      assert event.retry_delay_ms == 5000
    end
  end
end
