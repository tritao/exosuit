---
name: exosuit
description: Workspace router for Exosuit—maps child terminal/agent orchestration, window layout, and Haxeon development to their dedicated skills.
disable-model-invocation: true
---

# Exosuit Skill Map (`/exosuit`)

Read the dedicated skill for the task before acting:

| Domain | Skill / Reference | Path |
| --- | --- | --- |
| Child shell terminals (arbitrary commands), child agent terminals/chats, rename, message, wait, read, approve, archive/unarchive, stop | **`exosuit-dispatch`** | `../exosuit-dispatch/SKILL.md` |
| Window splits, pane focus/swap/zoom, docking tool panels, tiling children (`exosuitctl layout`) | **Layout reference** | `../exosuit-dispatch/LAYOUT.md` |
| Haxeon `.hx` code, `haxeon.toml`/`haxeon.json` builds, GC/perf tuning, GPU/Canvas/UI, HXI, wire/RPC, live reload | **`haxeon`** | `../haxeon/SKILL.md` |

Also check the workspace repository's `AGENTS.md`, `CLAUDE.md`, and `.agents/skills/` for project-specific skills.
