---
name: exosuit-dispatch
description: Manage this or child Exosuit chat sessions and terminals directly via exohost: launch child shell terminals for arbitrary commands, spawn child agent terminals or chats, rename, message, read, list, approve, wait on, stop, archive, and unarchive across Codex, Claude Code, Pi, Antigravity, OpenCode, and Shell.
---

# Exosuit Dispatch (`exosuit-dispatch`)

Orchestrate child terminals and agent sessions directly through `exohost` without a UI window or `--instance` lookup. Children inherit your workspace, group, working directory, and permission tier automatically, and nest beneath your session in the Workbench tree.

## Self-Identity & Local IPC

Exosuit injects your session identity into the environment:

- `EXOSUIT_WORKSPACE_ID` — current workspace id
- `EXOSUIT_SESSION_ID` — current Chat session id (`EXOSUIT_SESSION_KIND=agent`)
- `EXOSUIT_TERMINAL_ID` — current Terminal id (`EXOSUIT_SESSION_KIND=terminal`)
- `EXOSUIT_SESSION_KIND` — `"agent"` or `"terminal"`
- `EXOSUIT_EXOHOST_HOME` — isolated `exohost` state directory (when set)

Both MCP tools and `exosuitctl dispatch` default `workspace`, `parent`, and (for `rename`) `target` from these variables—call them directly without probing `EXOSUIT_*` or `exosuitctl list` first.

**Sandboxed shells:** `exosuitctl` connects to `exohost` over a local IPC pipe/socket. In a sandboxed shell that blocks local IPC (`transport_error -15`), run `exosuitctl` outside the sandbox directly.

## Choosing a Child Type

- **Arbitrary command in a visible/persistent terminal** (dev servers, test runners, watchers, interactive repros): pass `command` / `--command "<cmd>"` on spawn (defaults `mode="terminal"`, `provider="shell"`).
- **Delegated coding or research task**: pass `provider` (`codex`, `claude`, `pi`, `antigravity`, `opencode`) and optional `mode` (`"terminal"` or `"chat"`).
- **Done with a child**: `archive` stops it and hides it from the default Workbench while preserving scrollback/history (recoverable with `unarchive`); `stop --delete` discards it permanently.

## MCP Tools (`exosuit-dispatch` server)

Prefer the typed MCP tools whenever the `exosuit-dispatch` server is connected:

1. **`dispatch_spawn`** — Create a child Shell terminal, Agent terminal, or Chat session.
   - Parameters: `command?` (shell command; defaults `mode="terminal"`, `provider="shell"`), `prompt?`, `mode?` (`"chat"` | `"terminal"`, defaults to your mode), `provider?` (`"codex"` | `"claude"` | `"pi"` | `"antigravity"` | `"opencode"` | `"shell"`), `cwd?`, `model?`, `effort?`, `permissions?` (`"full-access"` / `"auto"`, `"workspace-write"`, `"read-only"`, `"plan"`, or `"yolo"`), `name?`, `resume?`, `notifyParent?: Bool`, `workspace?`, `parent?`.
   - Returns `{ref: "a:<id>" | "t:<id>", id, mode, provider, state, parentRef, workspace}`.
2. **`dispatch_rename`** — Rename this session/terminal (omit `target`) or any `a:<id>` / `t:<id>`.
   - Parameters: `name`, `target?`, `workspace?`.
3. **`dispatch_send`** — Send a message or terminal input (`t:<id>` preserves any human viewer's control lease and appends Enter safely when `submit` is `true`).
   - Parameters: `target`, `text`, `mode?` (`"prompt"` | `"steer"` | `"queue"` | `"input"`), `submit?` (default `true` for terminals), `workspace?`.
4. **`dispatch_read`** — Read recent Chat messages (full untruncated content) or rendered Terminal screen + scrollback.
   - Parameters: `target`, `limit?`, `after?`, `includeScrollback?` (default `true`), `workspace?`.
5. **`dispatch_wait`** — Event-driven wait on `exohost` state transitions (`AGENT_CHANGED`, `TERMINAL_CHANGED`, `CATALOG_CHANGED`).
   - Parameters: `targets?` (omit to wait on all children of `parent`), `until?` (default `["idle", "completed", "needs-attention", "failed", "exited", "interrupted"]`), `since?`, `timeoutMs?` (default `30000`), `idleAfterMs?` (terminal quiescence window, default `1500`), `workspace?`, `parent?`.
6. **`dispatch_list`** — Inspect children (pass `parent: ""` for the whole workspace; archived children include `archived: true`).
   - Parameters: `parent?`, `recursive?` (default `false`), `workspace?`.
7. **`dispatch_approve`** — Approve, deny, or answer a pending Chat request (`state == "needs-attention"`).
   - Parameters: `target`, `requestId?` (defaults to oldest pending), `decision` (`"approve"` | `"deny"` | `"answer"`), `text?`, `workspace?`.
8. **`dispatch_archive`** — Archive (`archived: true`, default) or unarchive (`archived: false`) a child session or terminal.
   - Parameters: `target`, `archived?` (default `true`), `workspace?`.
9. **`dispatch_stop`** — Stop a child (cascade-stopping descendants by default). Pass `delete: true` to permanently remove its record.
   - Parameters: `target`, `cascade?` (default `true`), `delete?` (default `false`), `workspace?`.

## CLI Equivalent (`exosuitctl dispatch`)

Every MCP tool has a 1:1 CLI command on `PATH`:

```bash
exosuitctl dispatch spawn --command "npm run dev" --name "Dev Server" --split right --json
exosuitctl dispatch spawn --provider codex --name "Worker" --split right
exosuitctl dispatch rename "New Name"
exosuitctl dispatch rename t:<id> "Build watcher"
exosuitctl dispatch wait t:<id> --timeout 60s --json
exosuitctl dispatch read t:<id>
exosuitctl dispatch send t:<id> "Apply the fix and run tests"
exosuitctl dispatch approve a:<id> --decision approve
exosuitctl dispatch list --recursive
exosuitctl dispatch archive t:<id>
exosuitctl dispatch unarchive t:<id>
exosuitctl dispatch stop t:<id> [--delete]
```

Pass `--json` for machine-readable output, `--mode terminal|chat` to cross modes, and `--split right|down|left|up|tile|grid` on `spawn` to open and arrange the child in the active Exosuit window.

## Operating Practices

- **Spawn first, wait once**: Launch independent children, then call `dispatch_wait` to wake on the first completion or `needs-attention` event rather than polling.
- **Resolve `needs-attention`**: Inspect `pendingApprovals` with `dispatch_read` and resolve with `dispatch_approve` (or escalate risky requests to the user).
- **Stop temporary children**: Archive or stop temporary background child terminals (test runners, one-off watchers) before ending your turn; leave user-requested persistent launches (such as relaunching `scripts/run.py --live`) running.
- **Push notifications for Chat parents**: Pass `notifyParent: true` on `dispatch_spawn` to receive an automatic summary turn when a child finishes or needs attention.

## Related References & Skills

- **Window layout & tiling (`exosuitctl layout`)**: read `LAYOUT.md` in this skill directory.
- **Haxeon language & runtime**: read `../haxeon/SKILL.md` before editing `.hx` code or `haxeon.json`/`haxeon.toml` projects.
