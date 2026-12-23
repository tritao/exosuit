For Haxeon work, read [the Haxeon skill](haxeon/skills/haxeon/SKILL.md) first.

For launching persistent or visible processes (such as `scripts/run.py --live`, dev servers, or watchers), use an Exosuit child terminal via [the exosuit-dispatch skill](skills/exosuit-dispatch/SKILL.md) (`dispatch_spawn` / `exosuitctl dispatch spawn --command ...`) instead of `Start-Process` or shell/daemon backgrounding.
