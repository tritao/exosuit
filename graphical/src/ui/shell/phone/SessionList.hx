package ui.shell.phone;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.scroll.ScrollView;
import workspace.sessions.SessionIndex.SessionEntry;
import workspace.sessions.SessionIndex.SessionKind;
import workspace.sessions.SessionIndex.SessionSection;
import workspace.sessions.SessionIndex.SessionSectioning;
import workspace.sessions.SessionIndex.SessionState;

/** Section headers and session rows shared by the Sessions and All sessions screens. */
class SessionList extends PhoneUi {
	public static function kindLabel(kind:SessionKind):String
		return switch kind {
			case Claude: "Claude";
			case Codex: "Codex";
			case Antigravity: "Antigravity";
			case OpenCode: "OpenCode";
			case Terminal: "terminal";
			case Chat: "chat";
			case Other: "session";
		};

	public static function kindIcon(kind:SessionKind):IconName
		return switch kind {
			case Claude: IconName.Activity;
			case Codex: IconName.Sliders;
			case Antigravity: IconName.Radar;
			case OpenCode: IconName.Grid;
			case Terminal: IconName.Terminal;
			case Chat: IconName.InfoCircle;
			case Other: IconName.Cube;
		};

	public static function stateColor(state:SessionState):Color
		return switch state {
			case Attention: PhoneUi.ATTENTION;
			case Working: PhoneUi.ACCENT;
			case Idle | Exited: PhoneUi.IDLE;
		};

	public static function stateLabel(state:SessionState):String
		return switch state {
			case Attention: "Needs you";
			case Working: "Working";
			case Idle: "";
			case Exited: "Ended";
		};

	static function tileColors(state:SessionState):{fill:Color, ink:Color}
		return switch state {
			case Attention: {fill: PhoneUi.ATTENTION_TINT, ink: PhoneUi.ATTENTION};
			case Working: {fill: PhoneUi.ACCENT_TINT, ink: PhoneUi.ACCENT};
			case Idle | Exited: {fill: PhoneUi.CHIP, ink: PhoneUi.SECONDARY};
		};

	static function badgeColors(state:SessionState):{fill:Color, ink:Color}
		return switch state {
			case Attention: {fill: PhoneUi.ATTENTION_TINT, ink: PhoneUi.ATTENTION_TEXT};
			case Working: {fill: PhoneUi.ACCENT_TINT, ink: PhoneUi.ACCENT_DARK};
			case Idle | Exited: {fill: PhoneUi.CHIP, ink: PhoneUi.SECONDARY};
		};

	static function lastGroup(entry:SessionEntry):String
		return entry.groupNames.length == 0 ? "" : entry.groupNames[entry.groupNames.length - 1];

	/** The row's second line: its last line of output, else the kind and group. */
	public static function secondLine(entry:SessionEntry):String {
		if (entry.last != null && entry.last != "") return entry.last;
		var group = lastGroup(entry);
		return kindLabel(entry.kind) + (group == "" ? "" : " · " + group);
	}

	/** `workspace · group · kind`, the All sessions row's second line. */
	public static function whereLine(entry:SessionEntry):String {
		var parts = [entry.workspaceName];
		var group = lastGroup(entry);
		if (group != "") parts.push(group);
		parts.push(kindLabel(entry.kind));
		return parts.join(" · ");
	}

	/** Sections of one state label are merged (Idle and Exited are both RECENT). */
	public static function mergeByTitle(sections:Array<SessionSection>):Array<SessionSection> {
		var result:Array<SessionSection> = [];
		for (section in sections) {
			var last = result.length == 0 ? null : result[result.length - 1];
			if (last != null && last.title.join("/") == section.title.join("/")) last.entries = last.entries.concat(section.entries);
			else result.push({id: section.id, title: section.title, entries: section.entries.copy()});
		}
		return result;
	}

	/**
		Builds the list: for each section a header (collapsible with a count when the sectioning is Group), then its rows
		framed by `RULE` hairlines with inset `RULE_SOFT` dividers between consecutive rows.
	**/
	public static function build(host:PhoneHost, sections:Array<SessionSection>, sectioning:SessionSectioning, tiles:Bool):View {
		var nowMs = Date.now().getTime();
		var children:Array<KeyedView> = [];
		var collapsible = sectioning == SessionSectioning.Group;
		for (section in sections) {
			var folded = collapsible && host.state().collapsed.exists(section.id);
			if (sectioning != SessionSectioning.None)
				children.push(PhoneUi.kv("h:" + section.id, header(host, section, sectioning, collapsible, folded)));
			if (folded || section.entries.length == 0) continue;
			children.push(PhoneUi.kv("top:" + section.id, PhoneUi.rule("top-" + section.id, PhoneUi.RULE)));
			var lastIdx = section.entries.length - 1;
			for (i in 0...section.entries.length) {
				var entry = section.entries[i];
				var rowKey = "r:" + entry.workspaceId + ":" + entry.id;
				children.push(PhoneUi.kv(rowKey, tiles ? tileRow(host, entry, nowMs, i < lastIdx) : dotRow(host, entry, nowMs, i < lastIdx)));
			}
			children.push(PhoneUi.kv("bot:" + section.id, PhoneUi.rule("bot-" + section.id, PhoneUi.RULE)));
		}
		if (sections.length == 0 || children.length == 0)
			children.push(PhoneUi.kv("empty", emptyState(host)));
		children.push(PhoneUi.kv("end", PhoneUi.filler("end", 24)));
		var content = PhoneUi.column("list-content", children, function(s) {
			s.width = LayoutAxis.stretch();
			return s;
		});
		var viewport = new LayoutStyle();
		viewport.width = LayoutAxis.stretch();
		viewport.height = LayoutAxis.grow();
		return new ScrollView("list-scroll", content, viewport);
	}

	/** Centered flagship empty states for unpaired, offline, filtered, and empty states. */
	static function emptyState(host:PhoneHost):View {
		var core = host.core(), state = host.state();
		var rm = PhoneShell.remoteMachines;
		var unpaired = rm != null && rm.pairedMachines().length == 0;
		var filtered = state.groups.length > 0 || state.kinds.length > 0
			|| (state.workspace == null
				? (state.workspaces.length > 0 || StringTools.trim(state.text).length > 0)
				: StringTools.trim(state.sessionsSearchText).length > 0);
		if (unpaired) {
			return PhoneUi.emptyCard("empty", IconName.Remote, PhoneUi.ACCENT_TINT, PhoneUi.ACCENT,
				"No machines paired",
				"Pair your computer to view and control sessions from here.",
				"Pair a machine", function() host.showTab("machines"), true);
		}
		if (!core.machineOnline()) {
			return PhoneUi.emptyCard("empty", IconName.AlertTriangle, PhoneUi.ATTENTION_TINT, PhoneUi.ATTENTION,
				core.machineName() + " is offline",
				"Waiting to reconnect. Check that your computer is awake and online.",
				"Open Machines", function() host.showTab("machines"), false);
		}
		if (filtered) {
			return PhoneUi.emptyCard("empty", IconName.Search, PhoneUi.CHIP, PhoneUi.SECONDARY,
				"No matching sessions",
				"No sessions match your current filters.",
				"Clear filters", host.clearFilters, false);
		}
		if (state.workspace != null) {
			return PhoneUi.emptyCard("empty", IconName.Terminal, PhoneUi.ACCENT_TINT, PhoneUi.ACCENT,
				"No sessions yet",
				"No sessions in this workspace yet. Start an agent or terminal session to get going.",
				"New session", host.newSession, true);
		}
		return PhoneUi.emptyCard("empty", IconName.Terminal, PhoneUi.ACCENT_TINT, PhoneUi.ACCENT,
			"No sessions yet",
			"Choose a workspace to view or start sessions.",
			core.workspaces().length > 0 ? "Choose a workspace" : null,
			core.workspaces().length > 0 ? host.chooseScope : null, false);
	}

	static function stateInk(section:SessionSection):Color {
		var first = section.entries.length == 0 ? null : section.entries[0].state;
		if (first == SessionState.Attention) return PhoneUi.ATTENTION_TEXT;
		return first == SessionState.Working ? PhoneUi.ACCENT_DARK : PhoneUi.SECTION;
	}

	static function header(host:PhoneHost, section:SessionSection, sectioning:SessionSectioning, collapsible:Bool, folded:Bool):View {
		var parts:Array<KeyedView> = [];
		var title = section.title.length == 0 ? ["Ungrouped"] : section.title;
		if (collapsible) parts.push(PhoneUi.kv("chev", PhoneUi.icon("chev", folded ? IconName.ChevronRight : IconName.ChevronDown, 14, PhoneUi.SECTION)));
		if (sectioning == SessionSectioning.Group && title.length > 1) {
			// Cap parent breadcrumb so the leaf group name is never squeezed off-screen.
			var rawParents = title.slice(0, title.length - 1).join(" / ");
			var clippedParents = rawParents.length <= 22 ? rawParents + " /" : "…/" + PhoneUi.clip(title[title.length - 2], 18) + " /";
			parts.push(PhoneUi.kv("parents", PhoneUi.text(clippedParents, 12, PhoneUi.MUTED, false, 0.5)));
			parts.push(PhoneUi.kv("last", PhoneUi.text(PhoneUi.clip(title[title.length - 1].toUpperCase(), 24), 12, PhoneUi.SECTION, true, 0.6)));
		} else {
			var label = sectioning == SessionSectioning.Group ? PhoneUi.clip(title[0], 28) : title.join(" / ").toUpperCase();
			parts.push(PhoneUi.kv("title", PhoneUi.text(label, 12, sectioning == SessionSectioning.State ? stateInk(section) : PhoneUi.SECTION, true, 0.6)));
		}
		if (collapsible)
			parts.push(PhoneUi.kv("count", PhoneUi.text(section.entries.length + (folded ? " · folded" : ""), 12, PhoneUi.MUTED)));
		var line = PhoneUi.row("header", parts, function(s) {
			s.width = LayoutAxis.stretch();
			if (collapsible) s.height = LayoutAxis.fit(44.0);
			s.padding = new Insets(16, collapsible ? 10 : 14, 16, collapsible ? 6 : 6);
			s.childGap = 6;
			return s;
		});
		if (!collapsible) return line;
		var id = section.id;
		return PhoneUi.tappable("header-tap", line, function() {
			if (host.state().collapsed.exists(id)) host.state().collapsed.remove(id); else host.state().collapsed.set(id, true);
			host.refresh();
		}, null, "Toggle " + title.join(" / "));
	}

	static function tileRow(host:PhoneHost, entry:SessionEntry, nowMs:Float, showDivider:Bool):View {
		var isAttention = entry.state == SessionState.Attention;
		var tc = tileColors(entry.state);
		var bc = badgeColors(entry.state);
		var ageText = PhoneUi.age(entry.lastActive, nowMs);
		var badgeText = stateLabel(entry.state);

		var topLineParts:Array<KeyedView> = [
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(entry.name, 48), 15.5, PhoneUi.TEXT, true))
		];
		if (ageText.length > 0)
			topLineParts.push(PhoneUi.kv("age", PhoneUi.text(ageText, 12, PhoneUi.MUTED)));
		var topLine = PhoneUi.row("top", topLineParts, function(s) {
			s.width = LayoutAxis.stretch();
			s.childGap = 8;
			return s;
		});

		var botLineParts:Array<KeyedView> = [
			PhoneUi.kv("last", PhoneUi.text(PhoneUi.clip(secondLine(entry), 60), 13, PhoneUi.SECONDARY, true))
		];
		if (badgeText.length > 0)
			botLineParts.push(PhoneUi.kv("badge", PhoneUi.badge("badge", badgeText, bc.fill, bc.ink)));
		var botLine = PhoneUi.row("bot", botLineParts, function(s) {
			s.width = LayoutAxis.stretch();
			s.childGap = 8;
			return s;
		});

		var texts = PhoneUi.column("texts", [
			PhoneUi.kv("top", topLine),
			PhoneUi.kv("bot", botLine)
		], function(s) {
			s.width = LayoutAxis.grow();
			s.childGap = 3;
			s.clipHorizontal = true;
			return s;
		});

		var rowParts:Array<KeyedView> = [
			PhoneUi.kv("tile", PhoneUi.tile("tile", 40, 11, tc.fill, PhoneUi.icon("i", kindIcon(entry.kind), 20, tc.ink))),
			PhoneUi.kv("texts", texts)
		];
		var inner = PhoneUi.row("row-inner", rowParts, function(s) {
			s.width = LayoutAxis.grow();
			s.height = LayoutAxis.fit(70);
			s.padding = new Insets(isAttention ? 13 : 16, 12, 16, 12);
			s.childGap = 14;
			s.background = PhoneUi.SURFACE;
			return s;
		});
		var line:View = isAttention ? PhoneUi.row("row-accent", [
			PhoneUi.kv("bar", PhoneUi.column("att-bar", [], function(s) {
				s.width = LayoutAxis.fixed(3);
				s.height = LayoutAxis.stretch();
				s.background = PhoneUi.ATTENTION;
				return s;
			})),
			PhoneUi.kv("inner", inner)
		], function(s) {
			s.width = LayoutAxis.stretch();
			s.background = PhoneUi.SURFACE;
			return s;
		}) : inner;
		return entryView(host, entry, line, showDivider, 70.0);
	}

	static function dotRow(host:PhoneHost, entry:SessionEntry, nowMs:Float, showDivider:Bool):View {
		var isAttention = entry.state == SessionState.Attention;
		var ageText = PhoneUi.age(entry.lastActive, nowMs);
		var topLineParts:Array<KeyedView> = [
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(entry.name, 48), 15, PhoneUi.TEXT, true))
		];
		if (ageText.length > 0)
			topLineParts.push(PhoneUi.kv("age", PhoneUi.text(ageText, 12, PhoneUi.MUTED)));
		var topLine = PhoneUi.row("top", topLineParts, function(s) {
			s.width = LayoutAxis.stretch();
			s.childGap = 8;
			return s;
		});

		var botLineParts:Array<KeyedView> = [
			PhoneUi.kv("where", PhoneUi.text(PhoneUi.clip(whereLine(entry), 60), 13, PhoneUi.SECONDARY, true))
		];
		if (isAttention) {
			botLineParts.push(PhoneUi.kv("badge", PhoneUi.badge("b", "Needs you", PhoneUi.ATTENTION_TINT, PhoneUi.ATTENTION_TEXT)));
		} else if (entry.state == SessionState.Exited) {
			botLineParts.push(PhoneUi.kv("badge", PhoneUi.badge("b", "Ended", PhoneUi.CHIP, PhoneUi.SECONDARY)));
		}
		var botLine = PhoneUi.row("bot", botLineParts, function(s) {
			s.width = LayoutAxis.stretch();
			s.childGap = 8;
			return s;
		});

		var texts = PhoneUi.column("texts", [
			PhoneUi.kv("top", topLine),
			PhoneUi.kv("bot", botLine)
		], function(s) {
			s.width = LayoutAxis.grow();
			s.childGap = 2;
			s.clipHorizontal = true;
			return s;
		});

		var inner = PhoneUi.row("row-inner", [
			PhoneUi.kv("dot", PhoneUi.dot("dot", stateColor(entry.state), 8.0)),
			PhoneUi.kv("texts", texts)
		], function(s) {
			s.width = LayoutAxis.grow();
			s.height = LayoutAxis.fit(62);
			s.padding = new Insets(isAttention ? 13 : 16, 10, 16, 10);
			s.childGap = 12;
			s.background = PhoneUi.SURFACE;
			return s;
		});
		var line:View = isAttention ? PhoneUi.row("row-accent", [
			PhoneUi.kv("bar", PhoneUi.column("att-bar", [], function(s) {
				s.width = LayoutAxis.fixed(3);
				s.height = LayoutAxis.stretch();
				s.background = PhoneUi.ATTENTION;
				return s;
			})),
			PhoneUi.kv("inner", inner)
		], function(s) {
			s.width = LayoutAxis.stretch();
			s.background = PhoneUi.SURFACE;
			return s;
		}) : inner;
		return entryView(host, entry, line, showDivider, 36.0);
	}

	static function entryView(host:PhoneHost, entry:SessionEntry, line:View, showDivider:Bool, dividerInset:Float):View {
		var parts:Array<KeyedView> = [
			PhoneUi.kv("tap", PhoneUi.tappable("tap", line, function() host.openSession(entry), function() host.sessionMenu(entry), entry.name))
		];
		if (showDivider)
			parts.push(PhoneUi.kv("rule", PhoneUi.insetRule("rule", dividerInset, PhoneUi.RULE_SOFT, PhoneUi.SURFACE)));
		return PhoneUi.column("entry", parts, function(s) {
			s.width = LayoutAxis.stretch();
			return s;
		});
	}
}
