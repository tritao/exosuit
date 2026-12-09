package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import ui.shell.phone.PhoneSheet.PhoneChip;
import workspace.sessions.SessionIndex;
import workspace.sessions.SessionIndex.SessionSectioning;

/** The header, filter chips and screen frame the list screens share. */
class PhoneChrome extends PhoneUi {
	/** A screen: the children stacked, filling the stack's page on the ground colour. */
	public static function screen(key:String, children:Array<KeyedView>, background = true):View
		return PhoneUi.column(key, children, function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.stretch();
			if (background) s.background = PhoneUi.GROUND;
			return s;
		});

	/** `Machines`, `Files`, `Search`: a plain heading over a surface band. */
	public static function heading(title:String):View
		return PhoneUi.column("heading", [
			PhoneUi.kv("t", PhoneUi.text(title, 24, PhoneUi.TEXT))
		], function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, 16, 16, 12);
			s.background = PhoneUi.SURFACE;
			return s;
		});

	/**
		The title switcher: entire block (title + subtitle) is tappable (`>= 48dp` target).
		When `inlineSubtitle` is true (AllSessions), renders `title ▾  subtitle` on a single 44dp row to reclaim ~55dp above the fold.
	**/
	public static function switcher(host:PhoneHost, title:String, subtitle:String, trailing:Null<View>, belowRule:Bool,
			inlineSubtitle:Bool = false):View {
		var block:View;
		if (inlineSubtitle) {
			var lineParts:Array<KeyedView> = [
				PhoneUi.kv("t", PhoneUi.text(PhoneUi.clip(title, 18), 19, PhoneUi.TEXT)),
				PhoneUi.kv("c", PhoneUi.icon("c", IconName.ChevronDown, 16, PhoneUi.SECONDARY))
			];
			if (subtitle != null && subtitle.length > 0) {
				lineParts.push(PhoneUi.kv("sub", PhoneUi.text(PhoneUi.clip(subtitle, 34), 13, PhoneUi.SECONDARY, true)));
			}
			var inlineRow = PhoneUi.row("switch-inline", lineParts, function(s) {
				s.width = LayoutAxis.stretch();
				s.height = LayoutAxis.fit(44.0);
				s.childGap = 6;
				return s;
			});
			block = PhoneUi.column("switch-block", [
				PhoneUi.kv("tap", PhoneUi.tappable("tap", inlineRow, host.chooseScope, null, "Switch workspace", 8.0))
			], function(s) {
				s.width = LayoutAxis.grow();
				s.clipHorizontal = true;
				return s;
			});
		} else {
			var label = PhoneUi.row("switch-label", [
				PhoneUi.kv("t", PhoneUi.text(PhoneUi.clip(title, 24), 21, PhoneUi.TEXT, true)),
				PhoneUi.kv("c", PhoneUi.icon("c", IconName.ChevronDown, 17, PhoneUi.SECONDARY))
			], function(s) {
				s.width = LayoutAxis.stretch();
				s.childGap = 5;
				return s;
			});
			var innerLines:Array<KeyedView> = [PhoneUi.kv("lbl", label)];
			if (subtitle != null && subtitle.length > 0)
				innerLines.push(PhoneUi.kv("sub", PhoneUi.text(PhoneUi.clip(subtitle, 52), 13, PhoneUi.SECONDARY, true)));
			var innerBlock = PhoneUi.column("switch-inner", innerLines, function(s) {
				s.width = LayoutAxis.stretch();
				s.height = LayoutAxis.fit(48.0);
				s.childGap = 2;
				s.clipHorizontal = true;
				return s;
			});
			block = PhoneUi.column("switch-block", [
				PhoneUi.kv("tap", PhoneUi.tappable("tap", innerBlock, host.chooseScope, null, "Switch workspace", 8.0))
			], function(s) {
				s.width = LayoutAxis.grow();
				s.clipHorizontal = true;
				return s;
			});
		}
		var parts = [PhoneUi.kv("block", block)];
		if (trailing != null) parts.push(PhoneUi.kv("trailing", trailing));
		var bar = PhoneUi.row("switch-bar", parts, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, inlineSubtitle ? 8 : 10, 12, inlineSubtitle ? 6 : 8);
			s.childGap = 8;
			s.background = PhoneUi.SURFACE;
			return s;
		});
		return belowRule ? PhoneUi.column("switch-framed", [PhoneUi.kv("bar", bar), PhoneUi.kv("rule", PhoneUi.rule("rule"))], function(s) {
			s.width = LayoutAxis.stretch();
			return s;
		}) : bar;
	}

	/** The round accent "+" button (44x44 hit target). */
	public static function newButton(host:PhoneHost):View
		return PhoneUi.tappableFit("new-session",
			PhoneUi.tile("new-tile", 44, 22, PhoneUi.ACCENT, PhoneUi.icon("plus", IconName.Plus, 20, PhoneUi.WHITE)),
			host.newSession, "New session", 22.0);

	/** Reusable 44x44 header icon button with rounded press highlight. */
	public static function iconButton(key:String, iconName:IconName, onTap:Void->Void, accessibilityLabel:String,
			active:Bool = false):View {
		var tint = active ? PhoneUi.ACCENT_TINT : PhoneUi.SURFACE;
		var ink = active ? PhoneUi.ACCENT : PhoneUi.TEXT;
		return PhoneUi.tappableFit(key, PhoneUi.tile(key + "-tile", 44, 10, tint, PhoneUi.icon("i", iconName, 20, ink)),
			onTap, accessibilityLabel, 10.0);
	}

	static function groupName(index:SessionIndex, id:String):String {
		for (entry in index.entries) for (i in 0...entry.groupPath.length)
			if (entry.groupPath[i] == id && i < entry.groupNames.length) return entry.groupNames[i];
		return id;
	}

	static function filterChip(key:String, none:String, names:Array<String>, onOpen:Void->Void, onClear:Void->Void):View {
		if (names.length == 0) return new PhoneChip(key, none, onOpen, false, true);
		var label = names.length == 1 ? PhoneUi.clip(names[0], 18) : none + " · " + names.length;
		return new PhoneChip(key, label, onOpen, true, false, onClear);
	}

	public static function groupChip(host:PhoneHost):View {
		var index = host.core().index();
		var names = [for (id in host.state().groups) groupName(index, id)];
		return filterChip("chip-group", "Group", names, host.chooseGroups, function() {
			host.state().groups = [];
			host.refresh();
		});
	}

	public static function kindChip(host:PhoneHost):View {
		var names = [for (kind in host.state().kinds) SessionList.kindLabel(kind)];
		return filterChip("chip-kind", "Kind", names, host.chooseKinds, function() {
			host.state().kinds = [];
			host.refresh();
		});
	}

	public static function workspaceChip(host:PhoneHost):View {
		var names = [for (id in host.state().workspaces) host.core().workspaceName(id)];
		return filterChip("chip-workspace", "Workspace", names, host.chooseWorkspaces, function() {
			host.state().workspaces = [];
			host.refresh();
		});
	}

	/** `Sections: group ▾`, sleek 34dp visual pill centered inside a 44dp hit target. */
	public static function sectionsPill(host:PhoneHost, value:SessionSectioning, all:Bool, compact:Bool):View {
		var label = "Sections: " + PhoneState.sectioningLabel(value);
		var pillView = PhoneUi.row("pill", [
			PhoneUi.kv("t", PhoneUi.text(label, compact ? 13 : 13.5, PhoneUi.ACCENT_DARK)),
			PhoneUi.kv("chev", PhoneUi.icon("chev", IconName.ChevronDown, 13, PhoneUi.ACCENT_DARK))
		], function(s) {
			s.height = LayoutAxis.fixed(34.0);
			s.padding = new Insets(12, 0, 10, 0);
			s.childGap = 4.0;
			s.background = PhoneUi.ACCENT_TINT;
			s = PhoneUi.radius(s, 17.0);
			return s;
		});
		var hit = PhoneUi.row("sections-hit", [PhoneUi.kv("pill", pillView)], function(s) {
			s.height = LayoutAxis.fixed(44.0);
			return s;
		});
		return PhoneUi.tappableFit("sections", hit, function() host.chooseSectioning(all), "Sections", 17.0);
	}

	/** Horizontally scrollable compact filter bar (48dp tall). */
	public static function chipRow(key:String, chips:Array<KeyedView>):View {
		var inner = PhoneUi.row(key + "-inner", chips, function(s) {
			s.width = LayoutAxis.fit();
			s.padding = new Insets(16, 2, 16, 2);
			s.childGap = 8;
			return s;
		});
		var scrollStyle = new LayoutStyle();
		scrollStyle.width = LayoutAxis.stretch();
		scrollStyle.height = LayoutAxis.fixed(48.0);
		scrollStyle.background = PhoneUi.SURFACE;
		return new ScrollView(key + "-scroll", inner, scrollStyle, ScrollAxis.Horizontal, null, null, false);
	}
}
