# Exosuit Dispatch (`exosuit-dispatch`) — Design

## Overview

`exosuit-dispatch` enables hierarchical parent-to-child agent orchestration directly inside Exosuit across **both Chat and Terminal sessions**, across all 5 supported agent harnesses (**Codex**, **Claude Code**, **Pi**, **Antigravity**, **OpenCode**) plus plain shells, with:

- **Zero SQLite schema migrations** (optional disjoint MessagePack `@:id` tags on existing records)
- **Zero global state pollution** (per-launch skill & MCP bundle materialized solely inside Exosuit's state directory; never touches `~/.claude`, `~/.codex`, `~/.agents`, `~/.pi`, or `~/.config/opencode`)
- **Direct `exohost` orchestration** (connects directly to workspace services over local pipes, waking idle workspaces without an editor window or UI busy locks)
- **Event-driven wakeup** (no busy-polling; `dispatch_wait` blocks on workspace `CATALOG_CHANGED`, `AGENT_CHANGED`, and `TERMINAL_CHANGED` notifications plus terminal output quiescence, with a buffered event cursor in `exosuitctl mcp`)
- **Nested parent→child Workbench UI** (expandable parent rows with live child/running/attention rollup indicators)

---

## 1. Parent-Child Lineage Protocol & Storage

Records carry an optional `parentRef: Null<String>` formatted as `"a:<id>"` (Chat session) or `"t:<id>"` (Terminal), while retaining `group: String` (inherited from the parent). All new wire tags are optional and disjoint from parallel feature branches:

| Protocol File | Type | Field | Wire `@:id` |
| --- | --- | --- | --- |
| `WorkspaceAgentProtocol.hx` | `AgentRecord` | `parentRef` / `notifyParent` | `25` / `26` |
| `WorkspaceAgentProtocol.hx` | `AgentCreate` | `parentRef` / `notifyParent` | `13` / `26` |
| `WorkspaceAgentProtocol.hx` | `AgentAction` | `parentRef` | `15` |
| `WorkspaceTerminalProtocol.hx` | `TerminalOpen` | `parentRef` / `name` / `permissionMode` / `notifyParent` / `noControl` | `15` / `20` / `21` / `22` / `23` |
| `WorkspaceTerminalProtocol.hx` | `TerminalRecord` | `parentRef` / `notifyParent` / `permissionMode` | `15` / `22` / `23` |
| `WorkspaceTerminalProtocol.hx` | `TerminalRename` | `parentRef` | `9` |
| `WorkspaceTerminalProtocol.hx` | `TerminalInfo` | `parentRef` | `19` |
| `WorkspaceTerminalProtocol.hx` | `TerminalInput` | `dispatch` (non-destructive programmatic input) | `20` |
| `WorkspaceTerminalProtocol.hx` | `TerminalTerminate` | `dispatch` (non-lease-blocked terminate) | `20` |
| `WorkspaceCatalogProtocol.hx` | `CatalogSession` | `parentRef` | `10` |
| `WorkspaceCatalogProtocol.hx` | `CatalogTerminal` | `parentRef` | `13` |

`SessionLineage` (`src/workspace/service/SessionLineage.hx`) provides cycle-safe reference parsing, ancestor walks, cycle detection, and bottom-up descendant collection shared across services, `exohost`, and Workbench.

### Cascade Stop & Opt-in Parent Push

- **Cascade stop**: When a parent Chat session is deleted (`WorkspaceAgentService.onSessionRemoved`) or a parent Terminal is terminated/forgotten (`WorkspaceTerminalManager.onTerminalClosed`), `AgentMain` walks descendants bottom-up via `SessionLineage.descendantsBottomUp` and stops every running child terminal (`stopTerminal`) and active child agent turn (`stopSession`), retaining `parentRef` on records that remain in the catalog.
- **Opt-in Chat parent push (`notifyParent: true`)**: When a child with `notifyParent: true` and an `"a:<parentId>"` parent finishes a turn, hits `needs-attention`, fails, or exits, `WorkspaceAgentService` queues a concise `[exosuit-dispatch]` notification turn and delivers it as soon as the parent session is `idle`/`completed`.

---

## 2. Zero-Global-State Skill & Identity Injection

### Self-Identity Environment

Every spawned Chat provider process and every Terminal (shell or agent) receives:

- `EXOSUIT_WORKSPACE_ID`
- `EXOSUIT_SESSION_ID` (and `EXOSUIT_TERMINAL_ID` for terminals)
- `EXOSUIT_SESSION_KIND` (`"agent"` or `"terminal"`)
- `EXOSUIT_EXOHOST_HOME`

### Bundled Skill & Per-Launch Bundle Layout (`HarnessBundle`)

The dispatch skill lives at `skills/exosuit-dispatch/SKILL.md`. Keep the [Haxeon skill](../../../haxeon/skills/haxeon/SKILL.md)
in the Haxeon checkout, not in a second source copy under Exosuit's `skills/`.

By default, [HarnessBundle](../../../agent/src/workspace/runtime/HarnessBundle.hx) looks for additional
`<name>/SKILL.md` files in `EXOSUIT_SKILLS_DIR` first, then in `skills`, `resources/skills` and `haxeon/skills`
at each level starting from the program's directory and walking up (eight levels total). First match by name wins.
For a build outside the checkout, set `EXOSUIT_SKILLS_DIR` to the absolute path of `haxeon/skills`, **not**
`haxeon/skills/haxeon`, before starting the workspace service.

Additional skills participate in the bundle hash. Codex gets the bundled path and the single-line frontmatter
`description` in its instructions. The other harnesses get files, as shown here for a checkout with Haxeon:

```text
<stateBase>/harness-bundle/<hash>/
├── .agents/skills/exosuit-dispatch/SKILL.md   # Antigravity (--add-dir)
├── .agents/skills/haxeon/SKILL.md
├── .claude-plugin/plugin.json                 # Claude Code (--plugin-dir)
├── skills/exosuit-dispatch/SKILL.md           # Claude Code, Pi (--skill), OpenCode
├── skills/haxeon/SKILL.md
└── codex-instructions.md                      # Codex (-c model_instructions_file='...')

<workspaceState>/dispatch-mcp/
├── claude-<sessionHash>.json                  # Claude Code (--mcp-config)
└── opencode-<sessionHash>/
    ├── opencode.json                          # OpenCode (OPENCODE_CONFIG_DIR)
    ├── skills/exosuit-dispatch/SKILL.md
    └── skills/haxeon/SKILL.md
```

| Harness | Chat Injection | Terminal Injection |
| --- | --- | --- |
| **Antigravity** | `agy acp --add-dir <bundle>` + ACP `mcpServers` + env | `agy --add-dir <bundle>` + env |
| **Claude Code** | `--plugin-dir <bundle> --mcp-config <file>` + env | `--plugin-dir <bundle> --mcp-config <file>` + env |
| **Pi** | `--skill <bundle>/skills` + env | `--skill <bundle>/skills` + env |
| **OpenCode** | `OPENCODE_CONFIG_DIR=<sessionDir>` + ACP `mcpServers` + env | `OPENCODE_CONFIG_DIR=<sessionDir>` + env |
| **Codex** | Per-thread `developerInstructions` on `thread/start` + proxy env | `-c model_instructions_file='<bundle>/codex-instructions.md'` + env |

### Cross-Harness Permission Mapping (`DispatchPermissions`)

When `permissions` is omitted on `spawn`, the child inherits the parent's permission tier mapped onto its target harness:

| Canonical Tier | Codex | Claude Code | Pi | Antigravity | OpenCode |
| --- | --- | --- | --- | --- | --- |
| `full-access` | `full-access` | `bypassPermissions` | `fullAccess` | `auto` | `default` |
| `workspace-write` | `workspace-write` | `acceptEdits` | `supervised` | `accept-edits` | `default` |
| `read-only` | `read-only` | `default` | `supervised` | `default` | `default` |
| `plan` | `read-only` | `plan` | `supervised` | `plan` | `default` |

---

## 3. Direct `exohost` Dispatch Plane & Event Bus

`ExohostDispatch` (`exohost/src/exohost/control/ExohostDispatch.hx`) intercepts `exosuit.dispatch.*` in `ControlRouter` before window routing, wakes target workspaces via `ExohostServices.open()`, and maintains pooled local RPC connections with active catalog/agent/terminal watches:

- **`exosuit.dispatch.spawn`**: Inherits parent's mode (`chat` vs `terminal`), group, cwd, provider, and mapped permissions by default; creates the child and delivers any initial `prompt`.
- **`exosuit.dispatch.send`**: Sends `prompt`/`steer`/`queue` to Chat sessions or non-destructive `TerminalInput(dispatch: true)` to Terminals without disturbing a human viewer's `SET_CONTROL` lease.
- **`exosuit.dispatch.read`**: Paginates Chat `AgentView` and dereferences `MESSAGE_CONTENT` chunks for full text; for Terminals, pages `SNAPSHOT(history: true)` and decodes `PTSMVTS` screen cells + ANSI-stripped scrollback in pure Haxe (`TerminalSnapshotDecoder`).
- **`exosuit.dispatch.list`**: Lists sessions and terminals with lineage, mode, provider, state, and pending approval counts (`parent` + `recursive` filtering).
- **`exosuit.dispatch.approve`**: Resolves Chat `needs-attention` requests (`approve`, `deny`, `answer`).
- **`exosuit.dispatch.stop`**: Stops target and bottom-up descendants (`cascade: true` by default; optional `delete: true`).
- **`exosuit.dispatch.wait`**: Purely event-driven wakeup from `CATALOG_CHANGED`, `AGENT_CHANGED`, `TERMINAL_CHANGED`, and terminal output quiescence (`idleAfterMs`), backed by a monotonic `eventSeq` ring buffer and `ControlRouter.publish("exosuit.dispatch.event", ...)`.

---

## 4. CLI & MCP Surface

- **CLI (`exosuitctl dispatch ...`)**: `spawn`, `send`, `read`, `list`, `wait`, `watch`, `approve`, `stop` with `--json` output and automatic `--workspace`/`--parent` defaults from self-identity env vars.
- **MCP Stdio Server (`exosuitctl mcp` / `ExosuitMcpServer`)**: JSON-RPC 2.0 stdio server exposing `dispatch_spawn`, `dispatch_send`, `dispatch_read`, `dispatch_list`, `dispatch_wait`, `dispatch_approve`, and `dispatch_stop`. Holds a persistent `exosuit.events.subscribe` connection on the event loop while a background reader thread consumes stdin lines, buffering `exosuit.dispatch.event` transitions between tool calls so `dispatch_wait` never misses an event.

---

## 5. Workbench Nested Tree UI

- `WorkbenchRows` parses `parentRef` (`a:` / `t:`) on both live catalogs and catalog mirrors, attaches children under their parent row key when present and acyclic (falling back to `item.group` otherwise), tracks immediate tree parents in `parentOf` separately from `placedIn` (group), and computes recursive descendant rollups (`childCount`, `runningChildren`, `attentionChildren`).
- `WorkbenchTreeModel` automatically shows expandable chevrons on parent rows via `expandable(key)` (`childCount(key) > 0`), while clicking the row continues to open its tab.
- `WorkbenchSessionLabel` renders a compact rollup badge (`running/total` or `total`, with `!` warning highlight when any descendant needs attention) while preserving `ROW_HEIGHT = 30`.
- `WorkbenchPanel`, `WorkbenchOrder`, and `WorkbenchDropRules` walk `parentOfRow` for `expandAncestorsForRow` and `outermost`, key sibling ordering by `parentOfRow`, and keep parent subtrees cohesive during drag-and-drop.
