defmodule SymphonyElixir.ClaudeCode.CLITest do
  use SymphonyElixir.TestSupport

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
      assert String.contains?(command, "--model")
      refute String.contains?(command, "--resume")
    end

    test "builds resume turn command with --resume" do
      command = CLI.build_command("/workspace/SYM-123", "continue", resume: "abc-uuid-123")

      assert String.contains?(command, "--resume 'abc-uuid-123'")
      refute String.contains?(command, "--name")
      refute String.contains?(command, "--model")
    end

    test "raises if both name and resume provided" do
      assert_raise ArgumentError, "name and resume are mutually exclusive", fn ->
        CLI.build_command("/workspace", "prompt", name: "SYM-123", resume: "uuid")
      end
    end

    test "includes --model from settings on first turn" do
      command = CLI.build_command("/workspace", "prompt", name: "test")
      assert String.contains?(command, "--model 'claude-sonnet-4-6'")
    end

    test "does not include --model on resume turn" do
      command = CLI.build_command("/workspace", "prompt", resume: "some-uuid")
      refute String.contains?(command, "--model")
    end

    test "shell-escapes workspace path" do
      command = CLI.build_command("/work space/project", "prompt", name: "test")
      assert String.contains?(command, "cd '/work space/project'")
    end

    test "shell-escapes prompt" do
      command = CLI.build_command("/workspace", "it's a test", name: "test")
      assert String.contains?(command, "-p 'it'\"'\"'s a test'")
    end

    test "does not shell-escape the command setting" do
      # The default command is "claude" — it should appear unquoted
      command = CLI.build_command("/workspace", "prompt", name: "test")
      assert String.contains?(command, "&& claude -p")
    end

    test "includes --mcp-config and --strict-mcp-config when configured" do
      write_workflow_file!(
        Application.get_env(:symphony_elixir, :workflow_file_path),
        claude_code_mcp_config_path: "/path/to/mcp.json"
      )

      command = CLI.build_command("/workspace", "prompt", name: "test")
      assert String.contains?(command, "--mcp-config '/path/to/mcp.json'")
      assert String.contains?(command, "--strict-mcp-config")
    end

    test "includes --append-system-prompt when configured" do
      write_workflow_file!(
        Application.get_env(:symphony_elixir, :workflow_file_path),
        claude_code_append_system_prompt: "Always use TypeScript"
      )

      command = CLI.build_command("/workspace", "prompt", name: "test")
      assert String.contains?(command, "--append-system-prompt 'Always use TypeScript'")
    end

    test "does not include --append-system-prompt when empty" do
      write_workflow_file!(
        Application.get_env(:symphony_elixir, :workflow_file_path),
        claude_code_append_system_prompt: ""
      )

      command = CLI.build_command("/workspace", "prompt", name: "test")
      refute String.contains?(command, "--append-system-prompt")
    end

    test "includes --max-budget-usd when configured" do
      write_workflow_file!(
        Application.get_env(:symphony_elixir, :workflow_file_path),
        claude_code_max_budget_usd: 5.0
      )

      command = CLI.build_command("/workspace", "prompt", name: "test")
      assert String.contains?(command, "--max-budget-usd 5.0")
    end

    test "does not include --max-budget-usd when not configured" do
      command = CLI.build_command("/workspace", "prompt", name: "test")
      refute String.contains?(command, "--max-budget-usd")
    end

    test "does not include --mcp-config when not configured" do
      command = CLI.build_command("/workspace", "prompt", name: "test")
      refute String.contains?(command, "--mcp-config")
      refute String.contains?(command, "--strict-mcp-config")
    end
  end
end
