package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.navigation.BottomBar;
import haxeon.ui.widgets.navigation.BottomBar.BottomBarItem;
import haxeon.ui.widgets.navigation.NavigationController;
import haxeon.ui.widgets.navigation.NavigationController.NavigationEntry;
import haxeon.ui.widgets.navigation.NavigationStack;
import haxeon.ui.widgets.text.TextField;
import ui.ExosuitApp;
import ui.UiEditorTabs;
import ui.shell.Shell;
import ui.shell.phone.PhoneSheet;
import ui.shell.phone.PhoneSheet.PhoneChoiceItem;
import ui.shell.phone.PhoneSheet.PhoneChoiceList;
import ui.shell.phone.PhoneSheet.PhoneSheetAction;
import workspace.client.MachinesPanelSource;
import workspace.client.MachinesPanelSource.PairedMachineCard;
import workspace.service.MachineDirectoryProtocol;
import workspace.sessions.SessionIndex.SessionEntry;
import workspace.sessions.SessionIndex.SessionKind;
import workspace.sessions.SessionIndex.SessionSectioning;
import workspace.sessions.SessionIndex.SessionState;

private typedef Sheet = {
	key:String,
	title:String,
	content:Void->View,
	?closed:Void->Void,
	?headerAction:Void->Null<PhoneSheetAction>,
	?footerAction:Void->Null<PhoneSheetAction>
}

private typedef Snack = {
	text:String,
	label:Null<String>,
	action:Null<Void->Void>,
	until:Float
}

private typedef GroupNode = {
	id:String,
	name:String,
	parent:Null<String>,
	depth:Int
}

/**
	The phone's shell (ADR 0007, docs/phone-ui/CONTRACTS.md section E): a navigation stack with a bottom bar, full-screen
	views, sheets for choices and a snackbar for notices. Back pops screens only; the filters live here (PhoneState),
	so leaving a terminal returns to the list as it was.
**/
class PhoneShell implements Shell implements PhoneHost {
	/** The device's paired machines, set by the phone factory; null on the desktop in phone form (this machine's card is shown). */
	public static var remoteMachines:Null<workspace.client.MachinesPanelSource>;

	static inline final SESSION_PREFIX = "session:";
	static inline final DOC_PREFIX = "doc:";
	static inline final SNACK_SECONDS = 4.0;

	final app:ExosuitApp;
	final phoneCore:PhoneCore;
	final phoneState:PhoneState;
	final controller:NavigationController;
	final sessionsScreen:SessionsScreen;
	final allScreen:AllSessionsScreen;
	final machinesScreen:MachinesScreen;
	var tab = "sessions";
	var sheet:Null<Sheet>;
	var snack:Null<Snack>;
	var renameText = "";
	/** Whether the next pending session open should replace the currently pushed session screen. */
	var pendingReplaceTop:Bool = false;
	/** The pushed session screens whose view was a tab's when pushed: the screen goes when that tab closes. */
	final tabScreens:Map<String, View> = [];
	/** Open document/image views keyed by ShellView.id so focus() and shell swaps can reopen them. */
	final docScreens:Map<String, ShellView> = [];
	/** Reused by syncShownTerminals on every poll. */
	final terminalTabs:Array<ui.UiTerminalTab> = [];
	/** Last observed active workspace id for syncing cold-start workspace restores before the user picks a scope. */
	var lastCurrentWorkspace:Null<String>;
	/** True once the user explicitly chose "All workspaces" or opened a session from AllSessionsScreen. */
	var explicitAllWorkspaces:Bool = false;

	public function new(app:ExosuitApp) {
		this.app = app;
		phoneCore = new PhoneCore(app);
		phoneState = new PhoneState();
		phoneState.workspace = phoneCore.currentWorkspace();
		lastCurrentWorkspace = phoneState.workspace;
		sessionsScreen = new SessionsScreen(this);
		allScreen = new AllSessionsScreen(this);
		machinesScreen = new MachinesScreen(this, function() return remoteMachines);
		// Fresh install (0 paired machines) or pending pairing link starts on Machines with pairing expanded (P0-11).
		var rm = remoteMachines;
		if (rm != null && (rm.pairedMachines().length == 0 || rm.hasPrefillUrl())) {
			tab = "machines";
			machinesScreen.openPairing();
		}
		machinesScreen.syncDevices();
		controller = new NavigationController(rootFor(tab));
		app.shellBack = handleBack;
	}

	public function core():PhoneCore return phoneCore;

	public function state():PhoneState return phoneState;

	public function kind():ShellKind return Phone;

	// ---- Shell

	static function normalizeTab(id:String):String
		return id == "workbench" ? "sessions" : id == "remote-access" ? "machines" : id;

	public function open(view:ShellView):Void {
		var mapped = normalizeTab(view.id);
		if (isTab(mapped)) {
			showTab(mapped);
			return;
		}
		if (view.document == true) {
			docScreens.set(view.id, view);
			pushDocument(view);
			return;
		}
		pushSession(view.id, view.title, entryOf(view.id), view.build());
	}

	public function focus(id:String):Void {
		var mapped = normalizeTab(id);
		if (isTab(mapped)) {
			showTab(mapped);
			return;
		}
		var wantedSession = SESSION_PREFIX + id;
		var wantedDoc = DOC_PREFIX + id;
		for (entry in controller.entries) if (entry.id == wantedSession || entry.id == wantedDoc) {
			while (controller.top.id != entry.id) {
				var popped = controller.top.id;
				if (!controller.pop()) break;
				prunePopped(popped);
			}
			app.requestFrame();
			return;
		}
		var doc = docScreens.get(id);
		if (doc == null) doc = app.shellViews.get(id);
		if (doc != null && doc.document == true) {
			pushDocument(doc);
			return;
		}
		var found = entryOf(id);
		if (found != null) {
			openSession(found);
			return;
		}
		var livePanel = phoneCore.existingPanel(id);
		if (livePanel != null) {
			var title = phoneCore.existingTitle(id);
			pushSession(id, title == null ? id : title, null, livePanel);
		}
	}

	public function close(id:String):Void {
		docScreens.remove(id);
		tabScreens.remove(SESSION_PREFIX + id);
		var top = controller.top.id;
		if (top == SESSION_PREFIX + id || top == DOC_PREFIX + id) {
			dismissKeyboard();
			controller.pop();
		}
		app.requestFrame();
	}

	public function focusedView():Null<String> {
		var top = controller.top.id;
		if (StringTools.startsWith(top, SESSION_PREFIX)) return top.substr(SESSION_PREFIX.length);
		if (StringTools.startsWith(top, DOC_PREFIX)) return top.substr(DOC_PREFIX.length);
		return tab == "sessions" ? null : tab;
	}

	public function notice(text:String, ?actionLabel:String, ?action:Void->Void):Void {
		snack = {text: text, label: actionLabel, action: action, until: Sys.time() + SNACK_SECONDS};
		scheduleRedraw(Sys.time() + SNACK_SECONDS + 0.05);
		app.requestFrame();
	}

	function scheduleRedraw(deadline:Float):Void {
		if (deadline <= 0.0) return;
		if (app.shellRedrawAt <= 0.0 || deadline < app.shellRedrawAt) app.shellRedrawAt = deadline;
	}

	/** Syncs the workspace scope when cold-start restore opens a saved workspace before the user picks a scope. */
	public function restoreWorkspaceScope(workspaceId:String):Void {
		if (explicitAllWorkspaces || phoneState.workspace != null) return;
		phoneState.workspace = workspaceId;
		lastCurrentWorkspace = workspaceId;
		syncRoot();
		app.requestFrame();
	}

	/** Background polling moved out of tracked build() (P1-17). Called from ExosuitApp.pollBackground(). */
	public function poll():Void {
		var currentWs = phoneCore.currentWorkspace();
		if (lastCurrentWorkspace == null && currentWs != null && phoneState.workspace == null && !explicitAllWorkspaces) {
			phoneState.workspace = currentWs;
			app.requestFrame();
		}
		lastCurrentWorkspace = currentWs;
		var scoped = phoneState.workspace;
		if (scoped != null) {
			var clearScope = remoteMachines != null && remoteMachines.pairedMachines().length == 0;
			if (!clearScope && currentWs == null && phoneCore.machineOnline()) {
				var known = false;
				for (ws in phoneCore.workspaces()) if (ws.id == scoped) { known = true; break; }
				if (!known) clearScope = true;
			}
			if (clearScope) {
				phoneState.workspace = null;
				phoneState.groups = [];
				phoneState.sessionsSearchText = "";
				phoneState.sessionsSearchOpen = false;
				app.requestFrame();
			}
		}
		if (machinesScreen.syncDevices()) app.requestFrame();
		dropClosedSession();
		syncRoot();
		var made = phoneCore.pollNew();
		if (made != null) pushSession(made.id, made.title, entryOf(made.id), made.view);
		var waited = phoneCore.pollPending();
		if (waited != null) {
			var replace = pendingReplaceTop;
			pendingReplaceTop = false;
			if (replace) replaceSession(waited.entry.id, waited.entry.name, waited.entry, waited.view);
			else pushSession(waited.entry.id, waited.entry.name, waited.entry, waited.view);
		}
		var failed = phoneCore.takeFailure();
		if (failed != null) {
			pendingReplaceTop = false;
			notice(failed);
		}
		var now = Sys.time();
		var message = snack;
		if (message != null) {
			if (now > message.until) {
				snack = null;
				app.requestFrame();
			} else {
				scheduleRedraw(message.until + 0.05);
			}
		}
		syncShownTerminals(focusedView(), false);
		var deadline = phoneCore.nextDeadline();
		if (deadline > 0.0) scheduleRedraw(deadline);
	}

	public function choose(title:String, choices:Array<ShellChoice>, selected:Array<String>, multi:Bool, done:Array<String>->Void):Void {
		var items:Array<PhoneChoiceItem> = [for (choice in choices) {id: choice.id, label: choice.label, detail: choice.detail, depth: choice.depth}];
		var chosen = selected.copy();
		showChoices("shell-choose", title, items, function() return chosen, multi, function(ids) {
			chosen = ids;
			if (!multi) {
				closeSheet(false);
				done(ids);
			}
		}, multi ? function() done(chosen) : null, items.length > 8);
	}

	inline function keyboardOpen():Bool
		return app.hostContext != null && app.hostContext.keyboardBottom > 0.0;

	public function build():View {
		PhoneUi.syncTheme(app.theme.tokens, app.darkPalette);
		// ExosuitApp already lays the shell out inside the safe area; insetting the bar again would pad it twice (and
		// make it grow while the keyboard is up).
		BottomBar.defaultBottomInset = 0.0;
		var page = new NavigationStack(controller, grow(), back);
		var main:Array<Keyed> = [new Keyed("stack", page)];
		if (controller.depth == 1 && !keyboardOpen()) main.push(new Keyed("bar", bottomBar()));
		var layers = [new StackChild("main", new haxeon.ui.widgets.layout.Column(main, grow()), 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow())];
		var current = sheet;
		if (current != null) {
			var hFn = current.headerAction;
			var fFn = current.footerAction;
			var hAction = hFn == null ? null : hFn();
			var fAction = fFn == null ? null : fFn();
			layers.push(new StackChild("sheet",
				new PhoneSheet(current.key, current.title, current.content(), function() closeSheet(true), app.viewportHeight, hAction, fAction),
				0.0, 0.0, 10, LayoutAxis.grow(), LayoutAxis.grow()));
		}
		var message = snack;
		if (message != null && Sys.time() <= message.until)
			layers.push(new StackChild("snack", snackbar(message), 0.0, 0.0, 20, LayoutAxis.grow(), LayoutAxis.grow()));
		return new Stack(layers, grow());
	}

	public function dispose():Void {
		// The next shell (a phone unfolded to a tablet) shows panes its own way.
		syncShownTerminals(null, true);
		tabScreens.clear();
		docScreens.clear();
		app.shellBack = null;
	}

	// ---- PhoneHost

	public function openSession(entry:SessionEntry):Void {
		if (phoneState.workspace == null) explicitAllWorkspaces = true;
		pendingReplaceTop = false;
		var view = phoneCore.open(entry);
		var failed = view == null ? phoneCore.takeFailure() : null;
		if (view != null) pushSession(entry.id, entry.name, entry, view);
		else notice(failed != null ? failed : "Opening " + entry.workspaceName + "…");
		app.requestFrame();
	}

	public function switchSession(currentId:Null<String>):Void {
		var entries = phoneCore.index().entries;
		var attention:Array<SessionEntry> = [];
		var byId:Map<String, SessionEntry> = [];
		for (e in entries) {
			byId.set(e.id, e);
			if (e.state == SessionState.Attention && e.id != currentId) attention.push(e);
		}
		var recent:Array<SessionEntry> = [];
		var seen:Map<String, Bool> = [];
		for (e in attention) seen.set(e.id, true);
		for (id in phoneState.recentSessionIds) {
			var e = byId.get(id);
			if (e != null && !seen.exists(e.id)) {
				seen.set(e.id, true);
				recent.push(e);
			}
		}
		var remaining = [for (e in entries) if (!seen.exists(e.id)) e];
		remaining.sort(function(a, b) return a.lastActive > b.lastActive ? -1 : a.lastActive < b.lastActive ? 1 : 0);
		for (e in remaining) recent.push(e);

		var items:Array<PhoneChoiceItem> = [];
		var lookup:Map<String, SessionEntry> = [];
		if (attention.length > 0) {
			items.push({id: "hdr-attention", label: "Needs you", header: true});
			for (e in attention) {
				lookup.set(e.id, e);
				items.push({
					id: e.id,
					label: e.name,
					detail: SessionList.whereLine(e),
					icon: SessionList.kindIcon(e.kind),
					badge: "Needs you",
					badgeTone: "attention"
				});
			}
		}
		if (recent.length > 0) {
			items.push({id: "hdr-recent", label: "Recent sessions", header: true});
			for (e in recent) {
				lookup.set(e.id, e);
				items.push({
					id: e.id,
					label: e.name,
					detail: SessionList.whereLine(e),
					icon: SessionList.kindIcon(e.kind),
					badge: e.state == SessionState.Working ? "Working" : e.state == SessionState.Attention ? "Needs you" : null,
					badgeTone: e.state == SessionState.Attention ? "attention" : "working"
				});
			}
		}
		if (lookup.keys().hasNext()) {
			showChoices("switch-session", "Switch session", items, function() return currentId == null ? [] : [currentId], false, function(ids) {
				if (ids.length == 0) return;
				var target = lookup.get(ids[0]);
				closeSheet(false);
				if (target == null || target.id == currentId) return;
				var view = phoneCore.open(target);
				var failed = view == null ? phoneCore.takeFailure() : null;
				if (view != null) {
					replaceSession(target.id, target.name, target, view);
				} else {
					if (failed == null) pendingReplaceTop = true;
					notice(failed != null ? failed : "Opening " + target.workspaceName + "…");
				}
				app.requestFrame();
			}, null, items.length > 8);
		} else {
			notice("No other sessions available.");
		}
	}

	public function chooseScope():Void {
		var rm = remoteMachines;
		var paired = rm == null ? null : rm.pairedMachines();
		if (rm != null && paired != null && paired.length > 0) {
			var items:Array<PhoneChoiceItem> = [];
			var actions:Map<String, Void->Void> = [];
			var activeMachines = [for (m in paired) if (m.refusal == null) m];
			var single = activeMachines.length <= 1;
			for (machine in activeMachines) {
				var mId = machine.machineId, dId = machine.deviceId;
				if (!single) {
					items.push({
						id: "hdr:" + mId + ":" + dId,
						label: machine.name,
						detail: machine.online ? "online" : "offline",
						header: true
					});
				}
				var allKey = "all:" + mId + ":" + dId;
				items.push({
					id: allKey,
					label: "All workspaces",
					detail: single ? ("on " + machine.name + (machine.online ? "" : " (offline)")) : null,
					icon: IconName.Cube
				});
				actions.set(allKey, function() {
					rm.selectMachine(mId, dId);
					scopeTo(null);
				});
				if (machine.workspaces != null) {
					for (ws in machine.workspaces) {
						var wsId = ws.workspace;
						var wsKey = "ws:" + mId + ":" + dId + ":" + wsId;
						items.push({
							id: wsKey,
							label: ws.name,
							detail: ws.status == MachineDirectoryProtocol.RUNNING ? "running" : "idle",
							icon: IconName.FolderClosed,
							depth: single ? 0 : 1
						});
						actions.set(wsKey, function() {
							rm.openMachineWorkspace(mId, dId, wsId);
							scopeTo(wsId);
						});
					}
				}
			}
			var selectedId = function():Array<String> {
				if (phoneState.workspace == null) {
					for (m in activeMachines) if (m.name == phoneCore.machineName()) return ["all:" + m.machineId + ":" + m.deviceId];
					return [];
				}
				for (m in activeMachines) if (m.workspaces != null) for (ws in m.workspaces)
					if (ws.workspace == phoneState.workspace) return ["ws:" + m.machineId + ":" + m.deviceId + ":" + ws.workspace];
				return [];
			};
			showChoices("scope", single ? phoneCore.machineName() : "Switch workspace", items, selectedId, false, function(ids) {
				if (ids.length == 0) return;
				var run = actions.get(ids[0]);
				if (run != null) run();
			}, null, items.length > 7);
			return;
		}
		var items:Array<PhoneChoiceItem> = [{id: "*", label: "All workspaces", detail: "on " + phoneCore.machineName(), icon: IconName.Cube}];
		for (workspace in phoneCore.workspaces())
			items.push({id: "ws:" + workspace.id, label: workspace.name, detail: phoneCore.workspaceRunning(workspace.id) ? "running" : "idle", icon: IconName.FolderClosed});
		showChoices("scope", phoneCore.machineName(), items, function() return [phoneState.workspace == null ? "*" : "ws:" + phoneState.workspace], false,
			function(ids) {
				if (ids.length == 0) return;
				scopeTo(ids[0] == "*" ? null : ids[0].substr(3));
			}, null, items.length > 7);
	}

	public function scopeTo(workspaceId:Null<String>):Void {
		closeSheet(false);
		explicitAllWorkspaces = workspaceId == null;
		if (workspaceId != phoneState.workspace || workspaceId == null) {
			phoneState.groups = [];
			phoneState.workspaces = [];
			phoneState.sessionsSearchText = "";
			phoneState.sessionsSearchOpen = false;
		}
		phoneState.workspace = workspaceId;
		if (workspaceId != null) phoneCore.openWorkspace(workspaceId);
		showTab("sessions");
	}

	public function chooseGroups():Void {
		var nodes = groupNodes();
		var items:Array<PhoneChoiceItem> = [for (node in nodes) {id: node.id, label: node.name, depth: node.depth}];
		showChoices("groups", "Group", items, function() return phoneState.groups, true, function(ids) {
			var before = phoneState.groups;
			var result = ids.copy();
			// A parent selects its children, and clearing it clears them.
			for (id in ids) if (before.indexOf(id) < 0) for (child in descendants(nodes, id)) if (result.indexOf(child) < 0) result.push(child);
			for (id in before) if (ids.indexOf(id) < 0) for (child in descendants(nodes, id)) result.remove(child);
			phoneState.groups = result;
		});
	}

	public function chooseKinds():Void {
		var items:Array<PhoneChoiceItem> = [
			{id: "claude", label: "Claude", icon: SessionList.kindIcon(SessionKind.Claude)},
			{id: "codex", label: "Codex", icon: SessionList.kindIcon(SessionKind.Codex)},
			{id: "antigravity", label: "Antigravity", icon: SessionList.kindIcon(SessionKind.Antigravity)},
			{id: "opencode", label: "OpenCode", icon: SessionList.kindIcon(SessionKind.OpenCode)},
			{id: "terminal", label: "Terminal", icon: SessionList.kindIcon(SessionKind.Terminal)},
			{id: "chat", label: "Chat", icon: SessionList.kindIcon(SessionKind.Chat)}
		];
		showChoices("kinds", "Kind", items, function() return [for (k in phoneState.kinds) (k : String)], true, function(ids) {
			phoneState.kinds = [for (id in ids) (cast id : SessionKind)];
		}, null, false);
	}

	public function chooseWorkspaces():Void {
		var items:Array<PhoneChoiceItem> = [for (workspace in phoneCore.workspaces()) {id: workspace.id, label: workspace.name, icon: IconName.FolderClosed}];
		showChoices("workspaces", "Workspace", items, function() return phoneState.workspaces, true, function(ids) phoneState.workspaces = ids);
	}

	public function chooseSectioning(all:Bool):Void {
		var options = all ? [SessionSectioning.State, SessionSectioning.Workspace, SessionSectioning.Group, SessionSectioning.Day, SessionSectioning.None]
			: [SessionSectioning.Group, SessionSectioning.State, SessionSectioning.Day, SessionSectioning.None];
		var items:Array<PhoneChoiceItem> = [for (option in options) {id: PhoneState.sectioningLabel(option), label: capital(PhoneState.sectioningLabel(option))}];
		var current = all ? phoneState.allSectioning : phoneState.sessionsSectioning;
		showChoices("sections-" + (all ? "all" : "ws"), "Sections", items, function() return [PhoneState.sectioningLabel(current)], false, function(ids) {
			if (ids.length == 0) return;
			for (option in options) if (PhoneState.sectioningLabel(option) == ids[0]) {
				if (all) phoneState.allSectioning = option; else phoneState.sessionsSectioning = option;
			}
			closeSheet(false);
		}, null, false);
	}

	public function sessionMenu(entry:SessionEntry):Void {
		var items:Array<PhoneChoiceItem> = [
			{id: "rename", label: "Rename", icon: IconName.Sliders},
			{id: "restart", label: "Restart", icon: IconName.Reset},
			{id: "move", label: "Move to group", icon: IconName.FolderClosed},
			{id: "stop", label: "Stop", icon: IconName.Stop, destructive: true}
		];
		showChoices("session-menu", entry.name, items, function() return [], false, function(ids) {
			if (ids.length == 0) return;
			closeSheet(false);
			sessionAction(entry, ids[0]);
		}, null, false);
	}

	public function terminalMenu(title:String, entry:Null<SessionEntry>, pane:ui.TerminalPane):Void {
		var items:Array<PhoneChoiceItem> = [{id: "copy-visible", label: "Copy visible output", icon: IconName.Copy}];
		if (pane.canManualReconnect()) items.push({id: "reconnect", label: "Reconnect", icon: IconName.Reset});
		var operable = entry != null && phoneCore.canOperate(entry);
		if (operable) {
			items.push({id: "rename", label: "Rename", icon: IconName.Sliders});
			items.push({id: "restart", label: "Restart", icon: IconName.Reset});
			items.push({id: "move", label: "Move to group", icon: IconName.FolderClosed});
			items.push({id: "stop", label: "Stop", icon: IconName.Stop, destructive: true});
		}
		showChoices("terminal-menu", title, items, function() return [], false, function(ids) {
			if (ids.length == 0) return;
			closeSheet(false);
			switch ids[0] {
				case "copy-visible":
					var text = pane.visibleText();
					if (text.length == 0) notice("No visible output to copy.");
					else {
						app.ui.clipboard.writeText(text);
						notice("Copied visible output");
					}
				case "reconnect":
					pane.reconnectNow();
					notice("Reconnecting…");
				default:
					if (entry != null) sessionAction(entry, ids[0]);
			}
		}, null, false);
	}

	public function machineMenu(devices:MachinesPanelSource, machine:PairedMachineCard):Void {
		var machineId = machine.machineId, deviceId = machine.deviceId;
		var items:Array<PhoneChoiceItem> = [
			{id: "sessions", label: "All sessions on " + PhoneUi.clip(machine.name, 22), icon: IconName.Terminal},
			{id: "retry", label: "Retry connection", icon: IconName.Reset},
			{id: "forget", label: "Forget machine", icon: IconName.Trash, destructive: true}
		];
		showChoices("machine-menu", machine.name, items, function() return [], false, function(ids) {
			if (ids.length == 0) return;
			closeSheet(false);
			switch ids[0] {
				case "sessions":
					devices.selectMachine(machineId, deviceId);
					scopeTo(null);
				case "retry":
					devices.retryMachine(machineId, deviceId);
					notice("Reconnecting to " + machine.name + "…");
				case "forget":
					confirmForgetMachine(devices, machine);
				default:
			}
		}, null, false);
	}

	function confirmForgetMachine(devices:MachinesPanelSource, machine:PairedMachineCard):Void {
		var machineId = machine.machineId, deviceId = machine.deviceId;
		var items:Array<PhoneChoiceItem> = [
			{id: "confirm", label: "Forget " + PhoneUi.clip(machine.name, 24), detail: "Remove saved pairing keys from this device", icon: IconName.Trash, destructive: true},
			{id: "cancel", label: "Cancel"}
		];
		showChoices("machine-forget-confirm", "Forget " + machine.name + "?", items, function() return [], false, function(ids) {
			closeSheet(false);
			if (ids.length > 0 && ids[0] == "confirm") {
				devices.forget(machineId, deviceId);
				notice("Forgot " + machine.name);
				app.requestFrame();
			}
		}, null, false);
	}

	public function documentMenu(title:String, path:Null<String>, readContents:Null<Void->String>, onRefresh:Null<Void->Void>):Void {
		var isImage = path == null && readContents == null;
		var wrapped = app.application.settings.current.wordWrap;
		var items:Array<PhoneChoiceItem> = [];
		if (!isImage)
			items.push({id: "wrap", label: "Wrap lines", detail: wrapped ? "On" : "Off", icon: IconName.Sliders});
		if (path != null && path.length > 0)
			items.push({id: "copy-path", label: "Copy path", detail: PhoneUi.clip(path, 40), icon: IconName.Copy});
		if (readContents != null)
			items.push({id: "copy-contents", label: "Copy contents", icon: IconName.Copy});
		if (onRefresh != null)
			items.push({id: "refresh", label: "Refresh", icon: IconName.Reset});
		if (items.length == 0) {
			notice("No document actions available.");
			return;
		}
		showChoices("doc-menu", title, items, function() return !isImage && wrapped ? ["wrap"] : [], false, function(ids) {
			if (ids.length == 0) return;
			closeSheet(false);
			switch ids[0] {
				case "wrap":
					var next = !app.application.settings.current.wordWrap;
					app.application.settings.store.set("editor/display/word_wrap", haxeon.ui.properties.PropertyValue.Bool(next));
					notice(next ? "Line wrap enabled" : "Line wrap disabled");
					app.requestFrame();
				case "copy-path":
					if (path != null) {
						app.ui.clipboard.writeText(path);
						notice("Copied path");
					}
				case "copy-contents":
					if (readContents != null) {
						var text = readContents();
						if (text == null || text.length == 0) notice("Nothing to copy.");
						else {
							app.ui.clipboard.writeText(text);
							notice("Copied contents");
						}
					}
				case "refresh":
					if (onRefresh != null) {
						onRefresh();
						notice("Refreshing…");
					}
				default:
			}
		}, null, false);
	}

	public function clearFilters():Void {
		phoneState.groups = [];
		phoneState.kinds = [];
		phoneState.workspaces = [];
		phoneState.text = "";
		phoneState.sessionsSearchText = "";
		phoneState.sessionsSearchOpen = false;
		app.requestFrame();
	}

	public function newSession():Void {
		var wanted = phoneState.workspace;
		if (wanted == null) {
			wanted = phoneCore.currentWorkspace();
			if (wanted == null) {
				var allWs = phoneCore.workspaces();
				if (allWs.length == 1) wanted = allWs[0].id;
				else if (allWs.length > 1) {
					chooseScope();
					return;
				}
			}
		}
		if (wanted == null || phoneCore.currentWorkspace() != wanted) {
			if (wanted == null) notice("Choose a workspace first");
			else {
				phoneCore.openWorkspace(wanted);
				notice("Opening " + phoneCore.workspaceName(wanted) + "… try again in a moment");
			}
			return;
		}
		var items:Array<PhoneChoiceItem> = [
			{id: "claude", label: "Claude", icon: SessionList.kindIcon(SessionKind.Claude)},
			{id: "codex", label: "Codex", icon: SessionList.kindIcon(SessionKind.Codex)},
			{id: "antigravity", label: "Antigravity", icon: SessionList.kindIcon(SessionKind.Antigravity)},
			{id: "opencode", label: "OpenCode", icon: SessionList.kindIcon(SessionKind.OpenCode)},
			{id: "terminal", label: "Terminal", icon: SessionList.kindIcon(SessionKind.Terminal)}
		];
		showChoices("new-session", "New session", items, function() return [], false, function(ids) {
			if (ids.length == 0) return;
			closeSheet(false);
			var ok = phoneCore.create(ids[0] == "terminal" ? SessionKind.Terminal : ids[0] == "codex" ? SessionKind.Codex : ids[0] == "antigravity" ? SessionKind.Antigravity : ids[0] == "opencode" ? SessionKind.OpenCode : SessionKind.Claude);
			if (!ok) {
				var err = phoneCore.takeFailure();
				notice(err != null ? err : "Could not start session.");
			} else {
				notice("Starting…");
				var deadline = phoneCore.nextDeadline();
				if (deadline > 0.0) scheduleRedraw(deadline);
			}
		}, null, false);
	}

	function dismissKeyboard():Void {
		app.context().textInput.deactivate();
		app.ui.clearFocus();
	}

	/** Leaving a terminal's screen keeps its pane open, so the pane is told: only the shown one may hold control. */
	function syncShownTerminals(shown:Null<String>, all:Bool):Void {
		for (terminal in app.host.collectTerminalTabs(terminalTabs)) {
			if (!terminal.remote || terminal.disposed) continue;
			var pane = Std.downcast(terminal.panel, ui.TerminalPane);
			if (pane != null) pane.setShown(all || terminal.resourceId == shown);
		}
		terminalTabs.truncate(0);
	}

	function prunePopped(entryId:String):Void {
		tabScreens.remove(entryId);
		if (StringTools.startsWith(entryId, DOC_PREFIX))
			docScreens.remove(entryId.substr(DOC_PREFIX.length));
	}

	public function showTab(id:String):Void {
		var mapped = normalizeTab(id);
		dismissKeyboard();
		if (mapped == "machines") machinesScreen.syncDevices();
		tab = mapped;
		tabScreens.clear();
		docScreens.clear();
		controller.replaceRoot(rootFor(mapped));
		app.requestFrame();
	}

	public function back():Void {
		dismissKeyboard();
		var popped = controller.top.id;
		if (controller.pop()) prunePopped(popped);
		syncRoot();
		app.requestFrame();
	}

	public function refresh():Void app.requestFrame();

	// ---- navigation

	function handleBack():Bool {
		if (sheet != null) {
			closeSheet(true);
			return true;
		}
		var popped = controller.top.id;
		if (!controller.handleBack()) return false;
		prunePopped(popped);
		syncRoot();
		dismissKeyboard();
		app.requestFrame();
		return true;
	}

	static function isTab(id:String):Bool return id == "files" || id == "search" || id == "machines" || id == "sessions" || id == "workbench" || id == "remote-access";

	/** The list root follows the scope: All sessions for the machine, Sessions for one workspace. */
	function syncRoot():Void {
		if (controller.depth != 1) return;
		var wanted = rootFor(tab);
		if (controller.top.id != wanted.id) controller.replaceRoot(wanted);
	}

	function rootFor(id:String):NavigationEntry {
		switch id {
			case "files": return {id: "files", build: function(_) return panelScreen("Files", "files")};
			case "search": return {id: "search", build: function(_) return panelScreen("Search", "search")};
			case "machines": return {id: "machines", build: function(_) return machinesScreen};
			default:
				return phoneState.workspace == null
					? {id: "all-sessions", build: function(_) return allScreen.build()}
					: {id: "sessions", build: function(_) return sessionsScreen.build()};
		}
	}

	/** The existing Files or Search panel, full screen under a heading, with clean unpaired/no-workspace empty states. */
	function panelScreen(title:String, panelId:String):View {
		var rm = remoteMachines;
		var unpaired = rm != null && rm.pairedMachines().length == 0;
		var isFiles = panelId == "files";
		var bodyView:View;
		if (unpaired) {
			bodyView = PhoneUi.emptyCard(panelId + "-unpaired", isFiles ? IconName.FolderClosed : IconName.Search,
				PhoneUi.ACCENT_TINT, PhoneUi.ACCENT,
				"No machines paired",
				isFiles ? "Pair your computer to browse workspace files from your phone."
					: "Pair your computer to search files across your workspace.",
				"Pair a machine", function() showTab("machines"), true);
		} else if (phoneCore.currentWorkspace() == null && app.workbenchClient == null && app.application.workspace.projects.length == 0) {
			var hasWorkspaces = phoneCore.workspaces().length > 0;
			bodyView = PhoneUi.emptyCard(panelId + "-no-ws", isFiles ? IconName.FolderClosed : IconName.Search,
				PhoneUi.CHIP, PhoneUi.SECONDARY,
				"No workspace open",
				isFiles ? "Choose a workspace to browse its files." : "Choose a workspace to search across its files.",
				hasWorkspaces ? "Choose a workspace" : "Open Machines",
				hasWorkspaces ? chooseScope : function() showTab("machines"), false);
		} else {
			var panel = phoneCore.panel(panelId);
			bodyView = panel != null ? panel : PhoneUi.emptyCard(panelId + "-missing", isFiles ? IconName.FolderClosed : IconName.Search,
				PhoneUi.CHIP, PhoneUi.SECONDARY, title + " unavailable", title + " is not available right now.");
		}
		var body = PhoneUi.column("panel-body", [PhoneUi.kv("panel", bodyView)], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.grow();
			return s;
		});
		return PhoneChrome.screen(panelId + "-screen", [
			PhoneUi.kv("heading", PhoneChrome.heading(title)),
			PhoneUi.kv("rule", PhoneUi.rule("rule")),
			PhoneUi.kv("body", body)
		]);
	}

	function documentMeta(view:ShellView):{subtitle:Null<String>, fullPath:Null<String>, readContents:Null<Void->String>} {
		for (pane in app.host.panes) for (item in pane.items) {
			var wsFile = UiEditorTabs.workspaceFile(item);
			if (wsFile != null && wsFile.id == view.id) {
				var dir = haxe.io.Path.directory(wsFile.path);
				var sub = dir.length > 0 ? wsFile.rootName + " / " + dir : wsFile.rootName;
				var scope = wsFile.scope;
				var root = wsFile.root;
				var path = wsFile.path;
				return {
					subtitle: sub,
					fullPath: wsFile.path,
					readContents: function() {
						var cur = app.host.workspaceFile(scope, root, path);
						if (cur == null || cur.loading || cur.loadError != null) return null;
						return cur.textModel.document().text;
					}
				};
			}
			var doc = UiEditorTabs.document(item);
			if (doc != null && UiEditorTabs.key(item) == view.id) {
				var path = doc.document.hasBackingPath() ? doc.document.requirePath() : null;
				var sub:Null<String> = null;
				if (path != null) {
					var display = path;
					for (project in app.application.workspace.projects) {
						var rel = relativeUnder(project.root, path);
						if (rel != null && rel.length > 0) { display = rel; break; }
					}
					sub = haxe.io.Path.directory(display);
				}
				var d = doc;
				return {
					subtitle: sub != null && sub.length > 0 ? sub : null,
					fullPath: path,
					readContents: function() return d.document.buffer.text
				};
			}
		}
		return {subtitle: null, fullPath: null, readContents: null};
	}

	function pushDocument(view:ShellView):Void {
		var key = DOC_PREFIX + view.id;
		if (controller.top.id == key) {
			app.requestFrame();
			return;
		}
		for (entry in controller.entries) if (entry.id == key) {
			while (controller.top.id != key) {
				var popped = controller.top.id;
				if (!controller.pop()) break;
				prunePopped(popped);
			}
			app.requestFrame();
			return;
		}
		var meta = documentMeta(view);
		var screen = new DocumentScreen(this, view.title, view.build, view.refresh, meta.subtitle, meta.fullPath, meta.readContents);
		controller.push({id: key, build: function(_) return screen.build()});
		app.requestFrame();
	}

	function pushSession(id:String, title:String, entry:Null<SessionEntry>, panel:View):Void {
		var key = SESSION_PREFIX + id;
		phoneState.recordRecent(id);
		if (controller.top.id == key) return;
		var screen = new TerminalScreen(this, title, entry, panel, dismissKeyboard);
		if (phoneCore.panelLive(panel)) tabScreens.set(key, panel); else tabScreens.remove(key);
		controller.push({id: key, build: function(_) return screen.build()});
		app.requestFrame();
	}

	/** Replaces the currently pushed session screen in-place so quick-switching keeps Back returning to the list. */
	function replaceSession(id:String, title:String, entry:Null<SessionEntry>, panel:View):Void {
		var key = SESSION_PREFIX + id;
		phoneState.recordRecent(id);
		if (controller.top.id == key) return;
		if (controller.depth > 1 && StringTools.startsWith(controller.top.id, SESSION_PREFIX)) {
			tabScreens.remove(controller.top.id);
			controller.pop();
		}
		var screen = new TerminalScreen(this, title, entry, panel, dismissKeyboard);
		if (phoneCore.panelLive(panel)) tabScreens.set(key, panel); else tabScreens.remove(key);
		controller.push({id: key, build: function(_) return screen.build()});
		app.requestFrame();
	}

	/** A session screen on top whose tab was closed or disposed (its terminal ended, the tab was closed elsewhere) is popped. */
	function dropClosedSession():Void {
		var dropped = false;
		while (controller.depth > 1) {
			var key = controller.top.id;
			var panel = tabScreens.get(key);
			if (panel == null || phoneCore.panelLive(panel)) break;
			tabScreens.remove(key);
			controller.pop();
			dropped = true;
		}
		if (dropped) {
			dismissKeyboard();
			app.requestFrame();
		}
	}

	function entryOf(id:String):Null<SessionEntry> {
		for (entry in phoneCore.index().entries) if (entry.id == id) return entry;
		return null;
	}

	function bottomBar():View {
		var attention = phoneCore.attentionCount();
		var refusals = 0;
		var rm = remoteMachines;
		if (rm != null) for (m in rm.pairedMachines()) if (m.refusal != null) refusals++;
		var items:Array<BottomBarItem> = [
			new BottomBarItem("sessions", IconName.Terminal, "Sessions", attention > 0 ? attention : null),
			new BottomBarItem("files", IconName.FolderClosed, "Files"),
			new BottomBarItem("search", IconName.Search, "Search"),
			new BottomBarItem("machines", IconName.Remote, "Machines", refusals > 0 ? refusals : null)
		];
		return new BottomBar(items, tab, showTab);
	}

	// ---- sheets

	function closeSheet(dismissed:Bool):Void {
		var closing = sheet;
		sheet = null;
		var done = closing == null ? null : closing.closed;
		if (dismissed && done != null) done();
		app.requestFrame();
	}

	/**
		A ChoiceList sheet. `selected` is read on every build; `onChange` gets the new selection; `closed` runs when a
		multi-select sheet is dismissed. Multi-select sheets automatically expose "Clear" (header) and "Done" (footer).
	**/
	function showChoices(key:String, title:String, items:Array<PhoneChoiceItem>, selected:Void->Array<String>, multi:Bool, onChange:Array<String>->Void,
			?closed:Void->Void, searchable:Bool = true):Void {
		sheet = {
			key: key,
			title: title,
			content: function() return new PhoneChoiceList(key, items, selected(), multi, function(ids) {
				onChange(ids);
				app.requestFrame();
			}, searchable ? "Search" : null, app.viewportHeight, multi),
			closed: closed,
			headerAction: multi ? function():Null<PhoneSheetAction> {
				if (selected().length == 0) return null;
				return {
					label: "Clear",
					onTap: function() {
						onChange([]);
						app.requestFrame();
					}
				};
			} : null,
			footerAction: multi ? function():Null<PhoneSheetAction> {
				return {
					label: "Done",
					onTap: function() closeSheet(true)
				};
			} : null
		};
		app.requestFrame();
	}

	function snackbar(message:Snack):View {
		var textCol = PhoneUi.column("snack-text-col", [
			PhoneUi.kv("text", PhoneUi.wrapText(message.text, 14.0, PhoneUi.SNACK_TEXT))
		], function(s) {
			s.width = LayoutAxis.grow(0.0);
			s.height = LayoutAxis.fit(0.0, 44.0);
			s.clipVertical = true;
			s.clipHorizontal = true;
			return s;
		});
		var parts:Array<Keyed> = [PhoneUi.kv("text", textCol)];
		if (message.label != null && message.label.length > 0) {
			var actionText = PhoneUi.row("snack-action-row", [
				PhoneUi.kv("t", PhoneUi.text(message.label, 14.0, PhoneUi.SNACK_ACTION))
			], function(s) {
				s.height = LayoutAxis.fixed(44.0);
				s.padding = new Insets(12.0, 0.0, 12.0, 0.0);
				return s;
			});
			parts.push(PhoneUi.kv("action", PhoneUi.tappableFit("snack-action", actionText, function() {
				var action = message.action;
				snack = null;
				if (action != null) action();
				app.requestFrame();
			}, message.label, 8.0)));
		}
		var barStyle = function(s:LayoutStyle):LayoutStyle {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fit(48.0);
			s.padding = new Insets(16.0, 8.0, message.label != null && message.label.length > 0 ? 8.0 : 16.0, 8.0);
			s.childGap = 12.0;
			s.background = PhoneUi.SNACK_BG;
			s = PhoneUi.radius(s, 12.0);
			return s;
		};
		var bar:View = PhoneUi.DARK
			? PhoneUi.borderedRow("phone-snack", parts, PhoneUi.CARD_BORDER, 1.0, barStyle)
			: PhoneUi.row("phone-snack", parts, barStyle);
		var bottomPad = controller.depth > 1 || keyboardOpen() ? 12.0 : 84.0;
		var holderStyle = new LayoutStyle();
		holderStyle.width = LayoutAxis.stretch();
		holderStyle.height = LayoutAxis.stretch();
		holderStyle.childDistribution = LayoutDistribution.End;
		holderStyle.padding = new Insets(12, 0, 12, bottomPad);
		var holder = new haxeon.ui.widgets.layout.Column([new Keyed("bar", bar)], holderStyle, styleId: "snack-holder");
		// Never swallow touches outside the snackbar itself (P0-10).
		var passthrough = new RootModifier();
		passthrough.hitTestSelf = false;
		return passthrough.modify(holder);
	}

	// ---- session actions

	function sessionAction(entry:SessionEntry, action:String):Void {
		if (!phoneCore.canOperate(entry)) {
			notice("This session cannot be changed from here.");
			return;
		}
		switch action {
			case "rename":
				renameText = entry.name;
				sheet = {key: "rename", title: "Rename", content: function() return renameSheet(entry)};
				app.requestFrame();
			case "restart":
				notice(phoneCore.restart(entry) ? "Restarting " + entry.name : "Could not restart.");
			case "stop":
				notice(phoneCore.stop(entry) ? "Stopping " + entry.name : "Could not stop.");
			case "move":
				var groups = phoneCore.groupsOf(entry.workspaceId);
				var items:Array<PhoneChoiceItem> = [{id: "", label: "No group"}];
				for (group in groups) items.push({id: group.id, label: group.name, depth: group.depth, icon: IconName.FolderClosed});
				showChoices("move", "Move to group", items, function() return [], false, function(ids) {
					if (ids.length == 0) return;
					closeSheet(false);
					notice(phoneCore.move(entry, ids[0]) ? "Moved " + entry.name : "Could not move.");
				});
			default:
		}
	}

	function renameSheet(entry:SessionEntry):View {
		var field = new TextField(renameText, function(value) {
			renameText = value;
			app.requestFrame();
		}, ui.TextFieldStyles.singleLine(LayoutAxis.stretch()), "Name");
		var saveStyle = new LayoutStyle();
		saveStyle.width = LayoutAxis.stretch();
		saveStyle.height = LayoutAxis.fixed(44.0);
		saveStyle = PhoneUi.radius(saveStyle, 10.0);
		saveStyle.childDistribution = LayoutDistribution.Center;
		var save = new Button("Save", saveStyle, function() {
			closeSheet(false);
			notice(phoneCore.rename(entry, renameText) ? "Renamed" : "Could not rename.");
		}, enabled: StringTools.trim(renameText) != "", variant: ButtonVariant.Primary);
		return PhoneUi.column("rename-content", [PhoneUi.kv("field", field), PhoneUi.kv("save", save)], function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, 8, 16, 16);
			s.childGap = 12;
			return s;
		});
	}

	// ---- groups

	/** The groups of the sessions in scope, parents before children, as the Group sheet lists them. */
	function groupNodes():Array<GroupNode> {
		var found:Map<String, GroupNode> = [];
		var order:Array<String> = [];
		for (entry in phoneCore.index().entries) {
			if (phoneState.workspace != null && entry.workspaceId != phoneState.workspace) continue;
			for (i in 0...entry.groupPath.length) {
				var id = entry.groupPath[i];
				if (found.exists(id)) continue;
				found.set(id, {id: id, name: i < entry.groupNames.length ? entry.groupNames[i] : id, parent: i == 0 ? null : entry.groupPath[i - 1], depth: i});
				order.push(id);
			}
		}
		var result:Array<GroupNode> = [];
		var walk:(Null<String>) -> Void = null;
		walk = function(parent:Null<String>) {
			var children:Array<GroupNode> = [];
			for (id in order) {
				var node = found.get(id);
				if (node != null && node.parent == parent) children.push(node);
			}
			children.sort(function(a, b) return a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
			for (child in children) {
				result.push(child);
				walk(child.id);
			}
		};
		walk(null);
		return result;
	}

	static function descendants(nodes:Array<GroupNode>, id:String):Array<String> {
		var result:Array<String> = [];
		var pending = [id];
		while (pending.length > 0) {
			var parent = pending.pop();
			for (node in nodes) if (node.parent == parent) {
				result.push(node.id);
				pending.push(node.id);
			}
		}
		return result;
	}

	static function relativeUnder(root:String, path:String):Null<String> {
		if (root == null || path == null || root.length == 0) return null;
		var normRoot = StringTools.replace(root, "\\", "/");
		while (normRoot.length > 1 && StringTools.endsWith(normRoot, "/")) normRoot = normRoot.substr(0, normRoot.length - 1);
		var normPath = StringTools.replace(path, "\\", "/");
		var prefix = normRoot + "/";
		return StringTools.startsWith(normPath, prefix) ? normPath.substr(prefix.length) : null;
	}

	static function capital(value:String):String return value.substr(0, 1).toUpperCase() + value.substr(1);

	static function grow():LayoutStyle {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		return style;
	}
}
