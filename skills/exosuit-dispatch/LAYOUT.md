# Exosuit Window Layout & Tiling (`exosuitctl layout`)

Arrange splits, tool panels, and child sessions in the active Exosuit window directly from any terminal:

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

Combine with `exosuitctl dispatch spawn --split right|down|left|up|tile|grid` to open and arrange a newly spawned child in one command.
