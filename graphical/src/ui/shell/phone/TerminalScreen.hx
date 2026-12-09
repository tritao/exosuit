package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import ui.TerminalPane;
import workspace.sessions.SessionIndex.SessionEntry;
import workspace.sessions.SessionIndex.SessionState;

/**
	A session full screen (docs/phone-ui/mockups/Terminal.dc.html): back, quick-switcher title (`name ▾` with amber
	attention badge when another session needs you), `workspace · group · control`, compact Take-control pill when
	observing, crisp vector overflow menu, and the existing view below.
**/
@:access(ui.TerminalPane)
class TerminalScreen extends PhoneUi {
	final host:PhoneHost;
	final title:String;
	final entry:Null<SessionEntry>;
	final panel:View;

	public function new(host:PhoneHost, title:String, entry:Null<SessionEntry>, panel:View) {
		this.host = host;
		this.title = title;
		this.entry = entry;
		this.panel = panel;
		var pane = Std.downcast(panel, TerminalPane);
		if (pane != null) {
			pane.touchKeys = true;
			pane.enterLabel = "Send";
		}
	}

	function subtitle():String {
		var parts:Array<String> = [];
		if (entry != null) {
			parts.push(entry.workspaceName);
			if (entry.groupNames.length > 0) parts.push(entry.groupNames[entry.groupNames.length - 1]);
		}
		var pane = Std.downcast(panel, TerminalPane);
		if (pane != null) {
			var status = pane.controlStatus();
			parts.push(pane.controlling() ? "you have control" : status == null ? "watching" : status);
		}
		return parts.join(" · ");
	}

	function hasOtherAttention(currentId:Null<String>):Bool {
		for (item in host.core().index().entries) {
			if (item.state == SessionState.Attention && item.id != currentId) return true;
		}
		return false;
	}

	public function build():View {
		var pane = Std.downcast(panel, TerminalPane);
		var isChat = Std.isOfType(panel, ui.CodexSessionPanel);
		var currentId = entry == null ? null : entry.id;
		var back = PhoneUi.tappableFit("back",
			PhoneUi.tile("back-tile", 44, 10, PhoneUi.SURFACE, PhoneUi.icon("back", IconName.ArrowLeft, 22, PhoneUi.TEXT)),
			host.back, "Back", 10.0);

		var nameParts:Array<KeyedView> = [
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(title, 34), 15.5, PhoneUi.TEXT, true)),
			PhoneUi.kv("chev", PhoneUi.icon("chev", IconName.ChevronDown, 15, PhoneUi.SECONDARY))
		];
		if (hasOtherAttention(currentId))
			nameParts.push(PhoneUi.kv("att", PhoneUi.dot("att", PhoneUi.ATTENTION, 8.0)));
		var nameRow = PhoneUi.row("name-row", nameParts, function(s) {
			s.width = LayoutAxis.stretch();
			s.childGap = 5;
			return s;
		});

		var titleLines:Array<KeyedView> = [PhoneUi.kv("name-row", nameRow)];
		// Avoid duplicate status header on chat sessions (CodexSessionPanel renders its own status bar).
		var sub = isChat ? (entry != null ? entry.workspaceName : "") : subtitle();
		if (sub.length > 0)
			titleLines.push(PhoneUi.kv("sub", PhoneUi.text(PhoneUi.clip(sub, 52), 12, PhoneUi.SECONDARY, true)));
		var titleBlock = PhoneUi.column("titles-inner", titleLines, function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fit(44.0);
			s.padding = new Insets(4, 4, 4, 4);
			s.childGap = 1;
			s.clipHorizontal = true;
			return s;
		});
		var texts = PhoneUi.column("titles", [
			PhoneUi.kv("tap", PhoneUi.tappable("switch-session", titleBlock, function() host.switchSession(currentId), null, "Switch session", 8.0))
		], function(s) {
			s.width = LayoutAxis.grow(0.0);
			s.clipHorizontal = true;
			return s;
		});

		var parts:Array<KeyedView> = [PhoneUi.kv("back", back), PhoneUi.kv("titles", texts)];

		// Compact single-tap control-lease pill in header when observing a controllable remote terminal.
		if (pane != null && pane.remoteBackend != null && !pane.controlling() && pane.remoteBackend.controlAction() == "Take control") {
			var takePill = PhoneUi.row("take-pill", [
				PhoneUi.kv("t", PhoneUi.text("Take", 12.5, PhoneUi.ACCENT_DARK))
			], function(s) {
				s.height = LayoutAxis.fixed(30.0);
				s.padding = new Insets(10, 0, 10, 0);
				s.background = PhoneUi.ACCENT_TINT;
				s = PhoneUi.radius(s, 15.0);
				return s;
			});
			var takeHit = PhoneUi.row("take-hit", [PhoneUi.kv("p", takePill)], function(s) {
				s.height = LayoutAxis.fixed(44.0);
				return s;
			});
			parts.push(PhoneUi.kv("control-pill", PhoneUi.tappableFit("take-control-pill", takeHit, function() {
				pane.remoteBackend.activateControl();
				pane.syncControlLayout();
				PhoneUi.triggerHaptic(0);
				host.refresh();
			}, "Take terminal control", 15.0)));
		}

		var menuEntry = entry;
		if (pane != null) {
			parts.push(PhoneUi.kv("menu", PhoneUi.tappableFit("menu",
				PhoneUi.tile("menu-tile", 44, 10, PhoneUi.SURFACE, PhoneUi.moreIcon("more", PhoneUi.TEXT)),
				function() host.terminalMenu(title, menuEntry, pane), "Session menu", 10.0)));
		} else if (menuEntry != null && host.core().canOperate(menuEntry)) {
			// Hide terminal-only overflow actions for chat/non-operable sessions (P1-15).
			parts.push(PhoneUi.kv("menu", PhoneUi.tappableFit("menu",
				PhoneUi.tile("menu-tile", 44, 10, PhoneUi.SURFACE, PhoneUi.moreIcon("more", PhoneUi.TEXT)),
				function() host.sessionMenu(menuEntry), "Session menu", 10.0)));
		}
		var header = PhoneUi.row("terminal-header", parts, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(6, 6, 6, 6);
			s.childGap = 4;
			s.background = PhoneUi.SURFACE;
			return s;
		});
		var body = PhoneUi.column("terminal-body", [PhoneUi.kv("panel", panel)], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.grow();
			return s;
		});
		return PhoneChrome.screen("terminal-screen", [
			PhoneUi.kv("header", header),
			PhoneUi.kv("rule", PhoneUi.rule("rule")),
			PhoneUi.kv("body", body)
		], false);
	}
}
