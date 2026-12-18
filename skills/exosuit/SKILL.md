---
name: exosuit
description: Navigate Exosuit workspace capabilities and bundled skills—choose when to use child terminals for arbitrary commands, spawn child agents/chats, archive or unarchive children, arrange window layouts, or switch to domain skills like exosuit-dispatch and haxeon.
---

# Exosuit Workspace Guide (`exosuit`)

You are running inside an **Exosuit** workspace. Every terminal and chat session receives `exosuitctl` on `PATH`, session identity environment variables (`EXOSUIT_WORKSPACE_ID`, `EXOSUIT_SESSION_ID` / `EXOSUIT_TERMINAL_ID`, `EXOSUIT_SESSION_KIND`), and bundled skills.

## Skill Index

Read the matching skill before acting in its domain:

| Skill | When to load it | Path |
| --- | --- | --- |
| **`exosuit-dispatch`** | Launch child shell terminals to run arbitrary commands, spawn child agent terminals or chats (Codex, Claude Code, Pi, Antigravity, OpenCode), send input, wait/read output, rename, approve, stop, or archive/unarchive children. | `../exosuit-dispatch/SKILL.md` |
| **`haxeon`** | Edit or debug Haxeon `.hx` code, `haxeon.toml`/`haxeon.json` projects, GC/performance tuning, GPU/Canvas/UI, Wasm/AOT/Android builds, HXI native bindings, wire/RPC contracts, or live reload. | `../haxeon/SKILL.md` |
| **Window layout reference** | Split panes, move/focus/swap/zoom tabs, dock tool panels, or tile child sessions in the active Exosuit window via `exosuitctl layout`. | `../exosuit-dispatch/LAYOUT.md` |

Check the workspace repository's `AGENTS.md`, `CLAUDE.md`, or `.agents/skills/` for additional project-specific skills.

## Choosing the Right Execution Mechanism

- **Short local command**: Run it directly in your shell tool.
- **Arbitrary command in a visible, persistent, or long-running child terminal** (dev servers, test watchers, interactive scripts, parallel builds): Spawn a child shell terminal via `exosuit-dispatch` (`dispatch_spawn` with `command`, or `exosuitctl dispatch spawn --command "<cmd>"`). It nests under your session in the Workbench tree so both you and the user can inspect or interact with it.
- **Delegated coding or research task**: Spawn a child agent terminal or chat via `exosuit-dispatch` (`--provider claude|codex|antigravity|pi|opencode`).
- **Cleaning up finished children**:
  - **Archive** (`dispatch_archive` / `exosuitctl dispatch archive <ref>`) to stop a child and hide it from the default Workbench while keeping its scrollback/history recoverable via `unarchive`.
  - **Stop & delete** (`dispatch_stop` with `delete: true` / `exosuitctl dispatch stop --delete <ref>`) only when discarding a throwaway child permanently.

## Local IPC Note

`exosuitctl` talks to `exohost` over a local IPC pipe/socket. In a sandboxed shell that blocks local IPC (`transport_error -15`), run `exosuitctl` outside the sandbox directly. Prefer the `exosuit-dispatch` MCP tools when the MCP server is connected.
