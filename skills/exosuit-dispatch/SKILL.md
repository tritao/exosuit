---
name: exosuit-dispatch
description: Spawn, message, read, approve, wait on, and stop child agent sessions or terminals inside Exosuit across Chat and Terminal harnesses (Codex, Claude Code, Pi, Antigravity, OpenCode, or Shell) with event-driven wakeup and automatic lineage tracking.
---

# Exosuit Dispatch (`exosuit-dispatch`)

Use Exosuit Dispatch to orchestrate child agent sessions and terminals directly through `exohost` without relying on a UI window. Every child session inherits your workspace, group, mode (Chat or Terminal by default), and permission tier (mapped automatically across harnesses), and appears nested underneath your session in the Exosuit Workbench tree.

## Self-Identity Environment

Exosuit automatically injects your session identity into your environment:

- `EXOSUIT_WORKSPACE_ID` — your workspace id in `exohost`
- `EXOSUIT_SESSION_ID` — your Chat session id (when `EXOSUIT_SESSION_KIND=agent`)
- `EXOSUIT_TERMINAL_ID` — your Terminal id (when `EXOSUIT_SESSION_KIND=terminal`)
- `EXOSUIT_SESSION_KIND` — `"agent"` (Chat) or `"terminal"` (Terminal)
- `EXOSUIT_EXOHOST_HOME` — isolated `exohost` state directory (if set)

Both the MCP tools and `exosuitctl dispatch` automatically default `workspace` and `parent` from these environment variables.

## Preferred Surface: MCP Tools (`exosuit-dispatch` server)

When the `exosuit-dispatch` MCP server is connected, prefer its typed tools:

1. **`dispatch_spawn`** — Create a child Chat session or Terminal.
   - Parameters: `prompt?`, `mode?` (`"chat"` | `"terminal"`, defaults to matching your own mode), `provider?` (`"codex"` | `"claude"` | `"pi"` | `"antigravity"` | `"opencode"` | `"shell"`), `cwd?`, `model?`, `effort?`, `permissions?` (`"full-access"` | `"workspace-write"` | `"read-only"` | `"plan"`, defaults to inheriting yours), `name?`, `notifyParent?: Bool`, `workspace?`, `parent?`.
   - Returns `{ref: "a:<id>" | "t:<id>", id, mode, provider, state, parentRef, workspace}`.
2. **`dispatch_send`** — Send follow-up input to a child.
   - Parameters: `target` (`"a:<id>"` or `"t:<id>"`), `text`, `mode?` (`"prompt"` | `"steer"` | `"queue"` | `"input"`), `submit?` (default `true` for terminals), `workspace?`.
   - Terminal sends use non-destructive dispatch input so they never steal a human viewer's control lease.
3. **`dispatch_read`** — Read recent messages (Chat) or rendered screen + scrollback (Terminal).
   - Parameters: `target`, `limit?`, `after?`, `includeScrollback?` (default `true` for terminals), `workspace?`.
4. **`dispatch_wait`** — **Event-driven wakeup** waiting for one or more children to reach a target state.
   - Parameters: `targets?` (array of refs; omit to wait on all children of `parent`), `until?` (default `["idle", "completed", "needs-attention", "failed", "exited"]`), `since?` (event cursor), `timeoutMs?` (default `30000`), `idleAfterMs?` (terminal output quiescence window, default `1500`), `workspace?`, `parent?`.
   - **Never busy-poll** `dispatch_read` or `dispatch_list` in a sleep loop! Always call `dispatch_wait` to block cleanly on `exohost` service events (`AGENT_CHANGED`, `TERMINAL_CHANGED`, `CATALOG_CHANGED`).
5. **`dispatch_list`** — Inspect your children (or the workspace tree).
   - Parameters: `parent?`, `recursive?` (default `false`), `workspace?`.
6. **`dispatch_approve`** — Approve, deny, or answer a child's pending approval/question request (`state == "needs-attention"`).
   - Parameters: `target`, `requestId?` (defaults to the oldest pending request), `decision` (`"approve"` | `"deny"` | `"answer"`), `text?`, `workspace?`.
7. **`dispatch_stop`** — Stop a child (and cascade-stop its descendants by default).
   - Parameters: `target`, `cascade?` (default `true`), `delete?` (default `false`), `workspace?`.

## CLI Fallback (`exosuitctl dispatch`)

Every MCP tool has a 1:1 CLI equivalent (useful in Shell/Terminal harnesses or Codex threads):

```bash
exosuitctl dispatch spawn --provider claude --name "Reviewer" --prompt "Audit auth.hx"
exosuitctl dispatch wait --timeout 60s
exosuitctl dispatch read a:<id>
exosuitctl dispatch send a:<id> "Apply the fix and run tests"
exosuitctl dispatch approve a:<id> --decision approve
exosuitctl dispatch list --recursive
exosuitctl dispatch stop a:<id>
```

Use `--json` for machine-readable output. Pass `--mode terminal` or `--mode chat` to cross between Chat and Terminal modes.

## Best Practices

- **Wait, don't poll**: Spawn all independent children first, then call `dispatch_wait` once to wake on the first completion or `needs-attention` event.
- **Check `needs-attention`**: When `dispatch_wait` returns a child in `needs-attention`, inspect `pendingApprovals` via `dispatch_read` and resolve with `dispatch_approve` (or escalate to the user if risky).
- **Clean up when done**: Call `dispatch_stop` on long-running terminal children (servers, watchers) before finishing your turn. Closing or deleting a parent automatically cascade-stops its descendants.
- **Opt-in push notifications**: For Chat parents that want automatic wakeups without holding a blocking `dispatch_wait`, pass `notifyParent: true` on `dispatch_spawn` so the workspace service queues a concise summary turn when the child completes or needs attention.
