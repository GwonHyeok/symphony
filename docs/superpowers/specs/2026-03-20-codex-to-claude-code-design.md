# Codex to Claude Code Migration Design

Status: Approved
Date: 2026-03-20

## Problem Statement

Symphony's execution layer currently depends on OpenAI's Codex app-server (JSON-RPC 2.0 over stdio) and the `gpt-5.3-codex` model. This design replaces the Codex execution layer with Claude Code CLI, eliminating the OpenAI dependency entirely while preserving all other Symphony components (Orchestrator, Workspace, Tracker, Hooks, Observability).

## Scope

**In scope:**
- Replace `Codex.AppServer` with `ClaudeCode.CLI` module
- Replace `Codex.DynamicTool` with an MCP server for `linear_graphql`
- Update `Config.Schema` from `codex` to `claude_code` settings
- Update `AgentRunner` to use the new CLI module
- Rename Codex references in Orchestrator metrics and messages
- Update WORKFLOW.md front matter (`codex:` to `claude_code:`)
- Maintain SSH remote worker support

**Out of scope:**
- WORKFLOW.md prompt body (Codex-specific terminology like "Codex Workpad", `.codex/skills/`)
- SPEC.md and README.md updates
- Orchestrator core logic (polling, dispatch, retry, concurrency)
- Workspace and Tracker layers

## Architecture: CLI Invocation Per Turn

### Key Difference from Codex

Codex uses a **long-running process** with JSON-RPC:
```
start_session() -> port opens, initialize, thread/start -> session struct
run_turn(session, prompt) -> turn/start + await completion (same process)
run_turn(session, prompt) -> repeat in same process
stop_session(session) -> port closes
```

Claude Code uses **per-turn CLI invocations** with session persistence:
```
run_turn(workspace, prompt, name: "ISSUE-123") -> new process, returns {session_id, result}
run_turn(workspace, prompt, resume: session_id) -> new process, resumes session, returns result
```

Session context is preserved across invocations via `--resume <session-uuid>`. Claude Code stores conversation history at `~/.claude/projects/<encoded-cwd>/<session-id>.jsonl`.

### Multi-Turn Session Resilience

Because each turn is a cold CLI start that loads session history from disk (unlike Codex's persistent in-process thread), the following scenarios must be handled:

**Session file corruption or missing between turns:**
- If `--resume <uuid>` fails because the session file is missing or corrupt, `CLI.run_turn` returns `{:error, {:port_exit, status}}`.
- The `AgentRunner` treats this as a turn failure. The orchestrator retries with backoff, and the retry creates a fresh session (no `--resume`, uses `--name` instead).
- This is acceptable because the orchestrator already handles agent failures with exponential backoff.

**Cold-start latency:**
- Each `claude` CLI invocation has startup overhead (loading session from disk, connecting MCP servers, API handshake).
- This is negligible compared to turn execution time (typically minutes to tens of minutes per turn).
- `turn_timeout_ms` does not need adjustment — the existing 1-hour default already accounts for far more than startup overhead.

**Context window limits across turns:**
- Claude Code automatically manages context window limits via its built-in context compression (`compact_boundary` events).
- When resuming, if the conversation history exceeds the context window, Claude Code truncates older messages — this is the same behavior as within a single long session.
- This is functionally equivalent to Codex's persistent thread behavior where context also has limits.

## Verified Claude Code CLI Behavior

All items verified against Claude Code v2.1.80 by actual CLI testing.

### CLI Flags Used

| Flag | Purpose |
|---|---|
| `-p "prompt"` | Non-interactive mode, print response and exit |
| `--output-format stream-json` | NDJSON streaming output on stdout |
| `--verbose` | Required when using `--output-format stream-json` |
| `--name "SYM-123"` | Named session (first turn only) |
| `--resume <uuid>` | Resume session by UUID (subsequent turns) |
| `--dangerously-skip-permissions` | Bypass all permission checks including MCP tools |
| `--mcp-config <path>` | Load MCP servers from JSON file |
| `--strict-mcp-config` | Only use specified MCP servers (does not affect built-in tools) |
| `--model <model>` | Model selection (first turn only; remembered on resume) |
| `--append-system-prompt` | Add to default system prompt (optional) |
| `--max-budget-usd <amount>` | Per-turn cost limit (optional) |

### Verified Constraints

1. `--output-format stream-json` **requires `--verbose`**
2. `--resume` with `-p` **only accepts UUID**, not session names
3. MCP servers are **not persisted across resume** — must re-specify `--mcp-config` every invocation
4. `--dangerously-skip-permissions` must be **re-specified on each invocation**
5. There is **no `--cwd` flag** — use `cd <dir> && claude -p ...`
6. `--dangerously-skip-permissions` auto-approves **all tools including MCP** — `--allowedTools` not needed
7. Session ID is **UUID v4 format**
8. Every stream-json event includes `session_id` field; canonical source is `system/init` event
9. `--strict-mcp-config` only affects MCP server loading — **built-in tools (Bash, Read, Edit, etc.) remain available**
10. `--model` is **remembered on resume** — no need to re-specify on subsequent turns
11. `--name` and `--resume` are **mutually exclusive in `build_command`** — use `name` for first turn, `resume` for subsequent turns, never both

### CLI Command Templates

**First turn:**
```bash
cd /workspace/ISSUE-123 && claude \
  -p "prompt text" \
  --output-format stream-json \
  --verbose \
  --name "SYM-123" \
  --dangerously-skip-permissions \
  --mcp-config /path/to/symphony-mcp.json \
  --strict-mcp-config \
  --model claude-sonnet-4-6
```

**Subsequent turns:**
```bash
cd /workspace/ISSUE-123 && claude \
  -p "continuation prompt" \
  --output-format stream-json \
  --verbose \
  --resume <session-uuid> \
  --dangerously-skip-permissions \
  --mcp-config /path/to/symphony-mcp.json \
  --strict-mcp-config
```

## Stream-JSON Event Format

Each line on stdout is a newline-delimited JSON object with a `type` field.

### Event Types

| `type` | `subtype` | Description |
|---|---|---|
| `system` | `init` | First event. Contains `session_id`, `model`, `tools`, `mcp_servers` |
| `system` | `api_retry` | API retry (rate limit, server error) |
| `system` | `compact_boundary` | Context compression occurred |
| `assistant` | — | Assistant response (text, tool_use, thinking blocks) |
| `user` | — | Tool execution results |
| `result` | `success` | Turn completed successfully |
| `result` | `error_max_turns` | Max turns exceeded |
| `result` | `error_during_execution` | Error during execution |
| `result` | `error_max_budget_usd` | Budget exceeded |

### Key Event Structures

**system/init:**
```json
{
  "type": "system",
  "subtype": "init",
  "session_id": "dfca8497-3e49-4487-896c-7d318fe4821f",
  "model": "claude-sonnet-4-6",
  "tools": ["Bash", "Edit", "Read", ...],
  "mcp_servers": [{"name": "symphony-linear", "status": "connected"}],
  "permissionMode": "bypassPermissions",
  "uuid": "..."
}
```

**result/success:**
```json
{
  "type": "result",
  "subtype": "success",
  "session_id": "...",
  "is_error": false,
  "duration_ms": 45000,
  "num_turns": 3,
  "result": "final text output",
  "total_cost_usd": 0.12,
  "usage": {
    "input_tokens": 1234,
    "output_tokens": 567,
    "cache_creation_input_tokens": 100,
    "cache_read_input_tokens": 200
  }
}
```

**result/error_*:**
```json
{
  "type": "result",
  "subtype": "error_during_execution",
  "session_id": "...",
  "is_error": true,
  "errors": ["error message"],
  "usage": {...},
  "total_cost_usd": 0.05
}
```

### Codex Event to Claude Code Event Mapping

| Codex Event | Claude Code Source | Mapping |
|---|---|---|
| `session_started` | `system/init` | Extract `session_id`, build session metadata |
| `notification` | `assistant`, `user` | Forward content/tool info to orchestrator |
| `turn_completed` | `result/success` | Map `usage` to token metrics (see Token Mapping below) |
| `turn_failed` | `result/error_*` | Extract `errors[]` array |
| `approval_auto_approved` | N/A | `--dangerously-skip-permissions` handles this |
| `tool_call_completed` | N/A | MCP server handles directly |

### Token Usage Mapping

Claude Code's `result` event provides per-invocation cumulative totals (not deltas):

| Claude Code Field | Symphony Metric | Notes |
|---|---|---|
| `usage.input_tokens` | `claude_input_tokens` | Direct mapping |
| `usage.output_tokens` | `claude_output_tokens` | Direct mapping |
| (computed) | `claude_total_tokens` | `input_tokens + output_tokens` |
| `usage.cache_creation_input_tokens` | `claude_cache_creation_tokens` | New metric, no Codex equivalent |
| `usage.cache_read_input_tokens` | `claude_cache_read_tokens` | New metric, no Codex equivalent |
| `total_cost_usd` | `claude_total_cost_usd` | New metric, no Codex equivalent |

**Delta accounting change:** The current Codex integration uses delta-based token accounting (tracking `last_reported_*` fields across streaming events within a turn). With Claude Code, each `result` event provides the **complete totals for that invocation**. Delta tracking across streaming events within a turn is unnecessary — the orchestrator accumulates the `result` event's totals after each turn completes. The `last_reported_*` fields in the orchestrator are removed.

### Stall Detection

`assistant` and `user` stream-json events update `last_claude_timestamp` in the orchestrator. If no event arrives within `stall_timeout_ms`, the orchestrator considers the turn stalled. This matches current Codex behavior where any notification resets the stall timer.

### Process PID Tracking

The current `codex_app_server_pid` metric tracks the Codex process PID for the session lifetime. With Claude Code's per-turn model, the PID changes every turn. The `claude_pid` metric tracks the current turn's CLI process PID (from `Port.info(port, :os_pid)`), updated at turn start and cleared at turn end. This is sufficient for debugging (identifying which OS process to inspect during a running turn).

## Module Design

### New Files

#### `lib/symphony_elixir/claude_code/cli.ex`

Public API:
```elixir
defmodule SymphonyElixir.ClaudeCode.CLI do
  @type turn_result :: %{
    session_id: String.t(),
    result: :turn_completed | {:turn_failed, term()},
    usage: map(),
    total_cost_usd: float(),
    duration_ms: integer(),
    num_turns: integer()
  }

  @spec run_turn(Path.t(), String.t(), map(), keyword()) :: {:ok, turn_result()} | {:error, term()}
  def run_turn(workspace, prompt, issue, opts \\ [])
end
```

Opts:
- `name` — `--name` value (first turn only, mutually exclusive with `resume`)
- `resume` — `--resume` UUID (subsequent turns only, mutually exclusive with `name`)
- `worker_host` — SSH host or nil for local
- `on_message` — event callback function

Invariant: `name` and `resume` are mutually exclusive. `build_command` raises if both are provided.

Internal flow:
1. `validate_workspace(workspace, worker_host)` — reuse `AppServer.validate_workspace_cwd` logic (symlink escape prevention, path canonicalization, remote workspace sanitization)
2. `build_command(workspace, prompt, opts)` — assemble CLI command string
3. `start_port(command, worker_host)` — local `Port.open` or `SSH.start_port`
4. `receive_loop(port, on_message, timeout_ms, "")` — parse stream-json events
5. Extract `session_id` and `usage` from events, build `turn_result`
6. Port closes automatically when claude process exits

Port execution: `bash -lc "cd <workspace> && claude -p ..."` — same pattern as current `AppServer.start_port`.

SSH execution: `SSH.start_port(worker_host, "cd <workspace> && claude -p ...")` — same as current remote execution.

#### `lib/symphony_elixir/claude_code/stream_parser.ex`

```elixir
defmodule SymphonyElixir.ClaudeCode.StreamParser do
  @spec parse_line(String.t()) :: {:ok, map()} | {:error, term()}
  def parse_line(json_string)

  @spec to_symphony_event(map(), map()) :: map()
  def to_symphony_event(parsed_event, metadata)
end
```

Handles: JSON decode, event type dispatch, field extraction, non-JSON line filtering.

#### MCP Server: `linear_graphql`

Node.js stdio MCP server exposing one tool:

```json
{
  "name": "linear_graphql",
  "description": "Execute a raw GraphQL query or mutation against Linear using Symphony's configured auth.",
  "inputSchema": {
    "type": "object",
    "required": ["query"],
    "properties": {
      "query": {"type": "string"},
      "variables": {"type": "object"}
    }
  }
}
```

Functionally identical to current `DynamicTool.execute_linear_graphql`. Reads `LINEAR_API_KEY` from environment.

MCP config file (`symphony-mcp.json`):
```json
{
  "mcpServers": {
    "symphony-linear": {
      "command": "node",
      "args": ["/path/to/symphony-linear-mcp/index.js"],
      "env": {
        "LINEAR_API_KEY": "${LINEAR_API_KEY}"
      }
    }
  }
}
```

#### MCP Config File Lifecycle

The MCP config file (`symphony-mcp.json`) is a **static file on disk**, not generated per-issue.

**Creation:** Created once by the operator alongside WORKFLOW.md. The path is specified in `claude_code.mcp_config_path`.

**Environment variable resolution:** The `${LINEAR_API_KEY}` syntax in the MCP config is resolved by Claude Code at MCP server startup time (not by Symphony). Claude Code reads the calling shell's environment. Since the `claude` process inherits the environment from `bash -lc`, the `LINEAR_API_KEY` must be set in the shell environment where Symphony runs.

**SSH remote workers:** The `mcp_config_path` must point to a file that exists on the remote host. Two options:
1. Use an absolute path that exists on all worker hosts (e.g., `/etc/symphony/mcp.json`).
2. Place the MCP config inside the workspace root and use a relative path from workspace (but since `--mcp-config` takes absolute paths, this requires the `build_command` function to resolve it relative to the workspace).

The recommended approach is option 1 — a shared absolute path on all hosts.

**Per-invocation:** MCP servers start fresh with each `claude` CLI invocation and shut down when the process exits. They are not shared or persisted.

### Deleted Files

| File | Reason |
|---|---|
| `lib/symphony_elixir/codex/app_server.ex` | Replaced by `ClaudeCode.CLI` |
| `lib/symphony_elixir/codex/dynamic_tool.ex` | Replaced by MCP server |

### Modified Files

#### `lib/symphony_elixir/config/schema.ex`

Replace `Codex` embedded schema with `ClaudeCode`:

```elixir
defmodule ClaudeCode do
  embedded_schema do
    field(:command, :string, default: "claude")
    field(:model, :string, default: "claude-sonnet-4-6")
    field(:mcp_config_path, :string)
    field(:append_system_prompt, :string)
    field(:max_budget_usd, :float)
    field(:turn_timeout_ms, :integer, default: 3_600_000)
    field(:stall_timeout_ms, :integer, default: 300_000)
  end
end
```

Top-level schema: `embeds_one(:codex, Codex)` → `embeds_one(:claude_code, ClaudeCode)`.

Removed fields (Codex-specific, no Claude Code equivalent):
- `approval_policy` — hardcoded `--dangerously-skip-permissions`
- `thread_sandbox` — no equivalent concept
- `turn_sandbox_policy` — no equivalent concept
- `read_timeout_ms` — no JSON-RPC response wait

#### `lib/symphony_elixir/config.ex`

- Remove `codex_runtime_settings/1,2` (Codex approval/sandbox policy resolution)
- Add `claude_code` settings accessors
- Update `finalize_settings` to remove Codex normalization

#### `lib/symphony_elixir/agent_runner.ex`

- Replace `AppServer.start_session` / `run_turn` / `stop_session` with `ClaudeCode.CLI.run_turn`
- Remove `tool_executor` callback (MCP server handles tools)
- Pass `session_id` (UUID) through turn loop instead of `session` struct
- Rename message keys: `codex_worker_update` → `claude_worker_update`

Turn loop change:
```elixir
# Before: session-based (start → turns → stop)
{:ok, session} <- AppServer.start_session(workspace)
do_run_codex_turns(session, ..., turn, max_turns)
AppServer.stop_session(session)

# After: session_id-based (turns only)
do_run_claude_turns(workspace, ..., turn, max_turns, session_id = nil)
# First turn: name: issue.identifier → gets session_id from result
# Next turns: resume: session_id → continues session
```

#### `lib/symphony_elixir/orchestrator.ex`

- Rename message pattern: `{:codex_worker_update, ...}` → `{:claude_worker_update, ...}`
- Rename metric fields: `codex_*` → `claude_*`
- Add `claude_total_cost_usd` metric (new, from `result.total_cost_usd`)
- Rename `@empty_codex_totals` → `@empty_claude_totals`, add `cache_creation_tokens: 0` and `cache_read_tokens: 0` fields
- Rename `codex_totals` and `codex_rate_limits` in `State` struct → `claude_totals` and `claude_rate_limits`
- `claude_rate_limits`: populated from `system/api_retry` events (error_status, retry_delay_ms) instead of Codex's structured rate limit fields. If no `api_retry` events occur, remains empty.
- Stall detection: same logic, references `claude_code.stall_timeout_ms`

#### `WORKFLOW.md` (front matter only)

```yaml
# Before
codex:
  command: codex --model gpt-5.3-codex app-server
  approval_policy: never
  thread_sandbox: workspace-write
  turn_sandbox_policy:
    type: workspaceWrite

# After
claude_code:
  command: claude
  model: claude-sonnet-4-6
  mcp_config_path: /path/to/symphony-mcp.json
```

#### Phoenix Dashboard

- Display text: "Codex" → "Claude"
- Data fields: `codex_*` → `claude_*` rename

#### Tests

- Existing `Codex.AppServer` tests → `ClaudeCode.CLI` tests
- `StreamParser` unit tests with real stream-json samples
- `AgentRunner` integration tests with mock CLI process
- MCP server request/response tests

### Unchanged Files

- `workspace.ex` — agent execution independent
- `tracker.ex` / `linear/` — tracker layer independent
- `prompt_builder.ex` — prompt build logic unchanged
- `ssh.ex` — interface unchanged, command string differs
- `path_safety.ex` — utility, unchanged

## WORKFLOW.md Configuration Reference

```yaml
claude_code:
  command: "claude"                           # CLI executable (default: "claude")
  model: "claude-sonnet-4-6"                  # Model per invocation (default: "claude-sonnet-4-6")
  mcp_config_path: "/path/to/symphony-mcp.json"  # MCP server config file
  append_system_prompt: ""                    # Additional system prompt (optional)
  max_budget_usd: null                        # Per-turn cost limit (optional, null = unlimited)
  turn_timeout_ms: 3600000                    # Turn timeout, 1 hour (default)
  stall_timeout_ms: 300000                    # Stall detection, 5 minutes (default)
```

## Error Handling

| Scenario | Handling |
|---|---|
| Claude process exits with non-zero | `{:error, {:port_exit, status}}` — orchestrator retries with backoff |
| Turn timeout | `{:error, :turn_timeout}` — Port.close, orchestrator retries |
| `result/error_*` event | `{:error, {:turn_failed, event}}` — extract `errors[]`, log, retry |
| `result/error_max_budget_usd` | Budget exceeded — treat as turn failure, orchestrator decides retry |
| MCP server connection failure | Visible in `system/init` event's `mcp_servers` status — log warning |
| SSH connection failure | Same as current `SSH.start_port` error handling |
| Non-JSON stdout lines | Log and skip (stderr merged via `:stderr_to_stdout`) |
| `system/api_retry` event | Log retry info, continue waiting |

## Follow-Up Items (Out of Scope)

These items are explicitly deferred to future work:

1. **WORKFLOW.md prompt body** — Replace "Codex" terminology ("Codex Workpad", "Codex turn", `.codex/skills/`) with Claude Code equivalents.
2. **`AgentRunner.build_turn_prompt` continuation text** — Currently says "The previous Codex turn completed normally" — should say "Claude" or be agent-agnostic.
3. **SPEC.md and README.md** — Update references to Codex app-server protocol.
4. **Rollback mechanism** — A config-based switch to run either Codex or Claude Code. Currently not planned; the migration is a full replacement.

## Migration Path

1. Implement `ClaudeCode.CLI` and `StreamParser` modules
2. Implement `linear_graphql` MCP server (Node.js)
3. Update `Config.Schema` (`Codex` → `ClaudeCode`)
4. Update `AgentRunner` to use `ClaudeCode.CLI`
5. Update `Orchestrator` message keys and metric fields
6. Update Phoenix dashboard references
7. Update WORKFLOW.md front matter
8. Migrate tests
9. Delete `codex/` directory
