---
name: exosuit-dispatch
description: Manage this or child Exosuit chat sessions and terminals directly via exohost: rename, spawn, message, read, list, approve, wait on, and stop sessions across Codex, Claude Code, Pi, Antigravity, OpenCode, and Shell.
---

# Exosuit Dispatch (`exosuit-dispatch`)

Manage your current Exosuit session/terminal and orchestrate child sessions directly through `exohost` without a UI window or `--instance` lookup. Child sessions inherit your workspace, group, mode (Chat or Terminal), and permission tier automatically, and nest beneath you in the Workbench tree.

## Self-Identity & Local IPC

Exosuit injects your session identity into the environment:

- `EXOSUIT_WORKSPACE_ID` — current workspace id
- `EXOSUIT_SESSION_ID` — current Chat session id (`EXOSUIT_SESSION_KIND=agent`)
- `EXOSUIT_TERMINAL_ID` — current Terminal id (`EXOSUIT_SESSION_KIND=terminal`)
- `EXOSUIT_SESSION_KIND` — `"agent"` or `"terminal"`
- `EXOSUIT_EXOHOST_HOME` — isolated `exohost` state directory (when set)

Both MCP tools and `exosuitctl dispatch` default `workspace`, `parent`, and (for `rename`) `target` from these variables—run them directly without checking `EXOSUIT_*` or `exosuitctl list` first.

**Sandboxed shells:** `exosuitctl` connects to `exohost` over a local IPC pipe/socket. In a sandboxed shell that blocks local IPC (e.g., `transport_error -15`), run `exosuitctl` outside the sandbox directly.

## Preferred Surface: MCP Tools (`exosuit-dispatch` server)

When the `exosuit-dispatch` MCP server is connected, use its typed tools:

1. **`dispatch_rename`** — Rename this session/terminal (omit `target`) or any `a:<id>` / `t:<id>` session.
   - Parameters: `name`, `target?` (defaults to current session/terminal), `workspace?`.
2. **`dispatch_spawn`** — Create a child Chat session or Terminal.
   - Parameters: `prompt?`, `mode?` (`"chat"` | `"terminal"`, defaults to your mode), `provider?` (`"codex"` | `"claude"` | `"pi"` | `"antigravity"` | `"opencode"` | `"shell"`), `cwd?`, `model?`, `effort?`, `permissions?` (`"full-access"` / `"auto"`, `"workspace-write"`, `"read-only"`, `"plan"`, or `"yolo"`; defaults to inheriting your mode, globally `"full-access"`), `name?`, `resume?`, `notifyParent?: Bool`, `workspace?`, `parent?`.
   - Returns `{ref: "a:<id>" | "t:<id>", id, mode, provider, state, parentRef, workspace}`.
3. **`dispatch_send`** — Send input to a Chat session or Terminal (`t:<id>` uses non-destructive dispatch input that preserves any human viewer's control lease, and automatically sends Enter after a short burst-safe delay when `submit` is `true` so interactive TUIs like Codex submit cleanly in one call).
   - Parameters: `target` (`"a:<id>"` | `"t:<id>"`), `text`, `mode?` (`"prompt"` | `"steer"` | `"queue"` | `"input"`), `submit?` (default `true` for terminals), `workspace?`.
4. **`dispatch_read`** — Read recent Chat messages or rendered Terminal screen + scrollback.
   - Parameters: `target`, `limit?`, `after?`, `includeScrollback?` (default `true` for terminals), `workspace?`.
5. **`dispatch_wait`** — Event-driven wait on `exohost` state transitions (`AGENT_CHANGED`, `TERMINAL_CHANGED`, `CATALOG_CHANGED`).
   - Parameters: `targets?` (array of refs; omit to wait on all children of `parent`), `until?` (default `["idle", "completed", "needs-attention", "failed", "exited", "interrupted"]`), `since?`, `timeoutMs?` (default `30000`), `idleAfterMs?` (terminal quiescence window, default `1500`), `workspace?`, `parent?`.
6. **`dispatch_list`** — Inspect children (or pass `parent: ""` for the whole workspace).
   - Parameters: `parent?`, `recursive?` (default `false`), `workspace?`.
7. **`dispatch_approve`** — Approve, deny, or answer a pending Chat request (`state == "needs-attention"`).
   - Parameters: `target`, `requestId?` (defaults to oldest pending), `decision` (`"approve"` | `"deny"` | `"answer"`), `text?`, `workspace?`.
8. **`dispatch_stop`** — Stop a child (and cascade-stop its descendants by default).
   - Parameters: `target`, `cascade?` (default `true`), `delete?` (default `false`), `workspace?`.

## CLI Equivalent (`exosuitctl dispatch`)

Every MCP tool has a 1:1 CLI command (available on `PATH` in every Exosuit terminal/harness):

```bash
exosuitctl dispatch rename "New Name"              # rename this terminal or chat session
exosuitctl dispatch rename t:<id> "Build watcher"  # rename another terminal or chat session
exosuitctl dispatch spawn --provider codex --model gpt-6.3-astra --name "Worker" --split right
exosuitctl dispatch wait --timeout 60s
exosuitctl dispatch read t:<id>
exosuitctl dispatch send t:<id> "Apply the fix and run tests"
exosuitctl dispatch approve a:<id> --decision approve
exosuitctl dispatch list --recursive
exosuitctl dispatch stop t:<id>
```

Pass `--json` for machine-readable output, `--mode terminal` or `--mode chat` to cross between modes, and `--split right|down|left|up|tile|grid` on `dispatch spawn` to automatically open and split/tile the child in the active Exosuit window.

## Window Layout & Tiling (`exosuitctl layout`)

Arrange splits, tool panels, and child sessions directly from any terminal:

```bash
exosuitctl layout get
exosuitctl layout split right [--move] [--outer]
exosuitctl layout move-tab right [--new-split] [--outer]
exosuitctl layout focus left|right|up|down|next|prev
exosuitctl layout swap right
exosuitctl layout zoom [on|off|toggle]
exosuitctl layout equalize
exosuitctl layout close-pane
exosuitctl layout dock files|search|changes|workbench|problems|build|terminal left|right|bottom|top
exosuitctl layout tile-children [--mode stack|grid] [--max 4] [--parent t:<id>|a:<id>]
```

## Operating Practices

- **Spawn first, wait once**: Launch independent children, then call `dispatch_wait` to wake on the first completion or `needs-attention` event rather than polling.
- **Resolve `needs-attention`**: Inspect `pendingApprovals` with `dispatch_read` and resolve with `dispatch_approve` (or escalate risky requests to the user).
- **Stop background children**: Call `dispatch_stop` on long-running child terminals (servers, watchers) before ending your turn.
- **Push notifications for Chat parents**: Pass `notifyParent: true` on `dispatch_spawn` to receive an automatic summary turn when a child finishes or needs attention.
