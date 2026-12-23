package ui;





import sys.FileSystem;
import feedback.NotificationKind;

/**
	Moving the window between workspaces and groups: switching to a context, the recent contexts and the switcher,
	opening one in a new window, the start context `--context=` asks for, and leaving a group or workspace that was
	removed. ExosuitApp owns one.
**/
@:allow(ui)
class ContextSwitching {
	final app:ExosuitApp;

	public function new(app:ExosuitApp)
		this.app = app;

	/** The context a window opened by Open in New Window was asked for (`--context=`), until it is applied. */
	var startContext:Null<workspace.ContextInfo>;
	/**
		A group context whose group the workspace no longer has goes back to the workspace. The group was removed, or
		an earlier run saved it and it is gone now; otherwise the window keeps the group's name as its title and offers
		"Back to Workspace" from a group that does not exist. Only a fully loaded catalog can tell, and an action waiting
		to take the window to another workspace (WorkbenchActions.goTo) is left to finish.
	**/
	function leaveMissingGroup():Void {
		var active = app.application.activeContext;
		if (active.kind != workspace.ContextKind.Group || app.workbenchActions.isWaiting()) return;
		var client = app.workbenchClient, catalog = client == null ? null : client.terminalCatalog();
		if (catalog == null || catalog.next != null) return;
		for (group in catalog.groups) if (group.id == active.id) {
			if (workspace.service.WorkspaceArchive.isGroupArchived(group.id, catalog.groups)) break;
			return;
		}
		active.useWorkspace();
		app.requestFrame();
	}
	/** A deleted workspace: leave it first if it is on screen, then close its contexts, keeping every unsaved tab. */
	function removeWorkspaceContexts(id:String):Void {
		var active = app.application.activeContext;
		if (active.contextWorkspaceId == id) {
			if (app.pendingForgetWorkspaces.indexOf(id) < 0) app.pendingForgetWorkspaces.push(id);
			var other = previousContext(id);
			if (other != null) switchToContext(other); else app.application.savedWorkspaces.close();
		}
		forgetDeletedWorkspace(id);
	}
	function forgetDeletedWorkspace(id:String):Void {
		if (app.application.activeContext.contextWorkspaceId == id) return;
		app.pendingForgetWorkspaces.remove(id);
		var moved = app.host.forgetWorkspaceContexts(id);
		app.application.activeContext.forgetWorkspace(id);
		if (moved > 0) app.host.getNotifications().publish(moved + (moved == 1 ? " unsaved tab" : " unsaved tabs") + " from the deleted workspace moved to this one.", feedback.NotificationKind.Warning, "workspace");
		app.requestFrame();
	}
	/** Takes the window to `info`; a switch still waiting for another workspace's rows is dropped. */
	public function switchToContext(info:workspace.ContextInfo):Void {
		app.workbenchActions.cancelWaiting();
		var active = app.application.activeContext;
		if (info.workspace == active.contextWorkspaceId) {
			var known = app.workbenchActions.workspaceById(info.workspace);
			if (known != null && known.archived == true) return;
			if (info.isRoot()) active.useWorkspace();
			else if (info.directory.length > 0 && !isArchivedContext(info)) active.focusGroup(info.group, info.label, info.directory);
		} else {
			var known = app.workbenchActions.workspaceById(info.workspace);
			if (known == null || known.archived == true) return;
			if (info.isRoot()) app.workbenchActions.open(known);
			else app.workbenchActions.goTo(known, function() focusGroupIfKnown(info.group));
		}
		app.requestFrame();
	}
	/** Enters group `id` of the open workspace if its catalog still has it and it is not archived. */
	function focusGroupIfKnown(id:String):Void {
		var client = app.workbenchClient, catalog = client == null ? null : client.terminalCatalog();
		if (catalog != null && Lambda.exists(catalog.groups, function(group) return group.id == id)
			&& !workspace.service.WorkspaceArchive.isGroupArchived(id, catalog.groups)) app.focusGroupById(id);
	}
	/** The editor window `--context=` asked for: once exohost lists the machine's workspaces, opens that workspace and group. */
	public function startInContext(key:Null<String>):Void {
		var parsed = key == null ? null : workspace.ContextKey.parse(key);
		if (parsed != null) startContext = new workspace.ContextInfo(parsed.machine, parsed.workspace, parsed.group, "", "", "");
	}
	function applyStartContext():Void {
		var target = startContext, machine = app.machineClient;
		if (target == null || machine == null) return;
		if (machine.machine == null) { if (machine.error != null) startContext = null; return; }
		startContext = null;
		var entry = machine.workspaceById(target.workspace);
		if (entry == null) { app.application.reportError("workspace", "This workspace is not on this machine."); return; }
		if (entry.archived == true) { app.application.reportError("workspace", "This workspace is archived — unarchive it to open it."); return; }
		var active = app.application.activeContext;
		if (active.contextWorkspaceId != target.workspace) switchToContext(target);
		else if (target.isRoot()) active.useWorkspace();
		else {
			var known = app.workbenchActions.workspaceById(target.workspace);
			if (known != null) app.workbenchActions.goTo(known, function() focusGroupIfKnown(target.group));
		}
	}
	/** Starts another editor window on a workspace, or on one of its groups (Open in New Window). */
	function openContextInNewWindow(workspaceId:String, group:Null<String>):Void {
		var failure = workspace.NewWindow.open(workspace.ContextKey.make(app.application.activeContext.machineId, workspaceId, group == null ? "" : group));
		if (failure != null) app.application.reportError("workspace", failure);
		app.requestFrame();
	}
	function openActiveContextInNewWindow():Void {
		var active = app.application.activeContext;
		openContextInNewWindow(active.contextWorkspaceId, active.kind == workspace.ContextKind.Group ? active.id : null);
	}
	/** Ctrl+Tab: back to the context used before this one. */
	public function switchToPreviousContext():Void {
		var target = previousContext();
		if (target != null) switchToContext(target);
	}
	/** Whether `info` refers to an archived workspace or a group that is currently archived in its workspace's catalog. */
	function isArchivedContext(info:workspace.ContextInfo):Bool {
		var ws = app.machineClient == null ? null : app.machineClient.workspaceById(info.workspace);
		if (ws != null && ws.archived == true) return true;
		if (info.isRoot()) return false;
		var client = info.workspace == app.application.activeContext.contextWorkspaceId ? app.workbenchClient : app.workbenchActions.linked(info.workspace);
		var catalog = client == null ? null : client.terminalCatalog();
		return catalog != null && workspace.service.WorkspaceArchive.isGroupArchived(info.group, catalog.groups);
	}
	/** The most recent context before this one that can still be entered; stale or archived entries are skipped. */
	function previousContext(?excludingWorkspace:String):Null<workspace.ContextInfo> {
		var active = app.application.activeContext, activeKey = active.key();
		for (info in active.recent) {
			if (info.key() == activeKey || excludingWorkspace != null && info.workspace == excludingWorkspace) continue;
			if (isArchivedContext(info)) continue;
			if (contextStillExists(info) && (info.workspace == active.contextWorkspaceId || app.machineClient != null && app.machineClient.workspaceById(info.workspace) != null)) return info;
		}
		return null;
	}
	/**
		Whether a remembered context can still be entered: its workspace was not deleted (listed by the catalog before, not
		now) and a group's folder exists. A workspace the catalog never listed stays.
	**/
	function contextStillExists(info:workspace.ContextInfo):Bool {
		return app.application.activeContext.stillExists(info, function(path) return sys.FileSystem.exists(path));
	}
	/** Forgets recents of deleted workspaces and vanished group folders; runs whenever the catalog changes. */
	function pruneRecentContexts():Void {
		var machine = app.machineClient == null ? null : app.machineClient.machine;
		if (machine == null) return;
		app.application.activeContext.catalogChanged([for (entry in machine.workspaces) entry.id], function(path) return sys.FileSystem.exists(path));
	}
	/**
		Workspace switcher (`Ctrl+K P` / `Ctrl+K Ctrl+P`): non-archived workspaces in MRU descending order with the
		current workspace at index 0 and the previous most recently active workspace at index 1 (pre-selected when
		available), so `Ctrl+K P`, Enter switches directly to the last active workspace.
	**/
	public function openWorkspaceSwitcher():Void {
		var entries:Array<commandview.CommandViewEntry> = [];
		var active = app.application.activeContext;
		var activeWsId = active.contextWorkspaceId;
		var machine = app.machineClient == null ? null : app.machineClient.machine;
		var seen:Map<String, Bool> = [];
		function addWorkspace(id:String, label:String, detail:String):Void {
			if (id == null || id.length == 0 || seen.exists(id)) return;
			seen.set(id, true);
			entries.push(new commandview.CommandViewEntry(label, detail, "ws:" + id, null, null, "Workspaces"));
		}
		// Index 0: current workspace (if present and not archived).
		var hasCurrentAtZero = false;
		if (activeWsId != null && activeWsId.length > 0) {
			var currentEntry = machine == null ? null : app.machineClient.workspaceById(activeWsId);
			if (currentEntry == null || currentEntry.archived != true) {
				var currentLabel = currentEntry != null ? currentEntry.name : null;
				if (currentLabel == null || currentLabel.length == 0) {
					for (info in active.recent) if (info.workspace == activeWsId && info.workspaceLabel.length > 0) { currentLabel = info.workspaceLabel; break; }
				}
				if (currentLabel == null || currentLabel.length == 0)
					currentLabel = active.label.length > 0 ? active.label : activeWsId;
				addWorkspace(activeWsId, currentLabel, "current");
				hasCurrentAtZero = entries.length == 1;
			}
		}
		// Index 1..N: recently visited workspaces in MRU descending order (deduplicated by workspace id).
		for (info in active.recent) {
			if (info.workspace == null || info.workspace.length == 0 || seen.exists(info.workspace)) continue;
			var known = machine == null ? null : app.machineClient.workspaceById(info.workspace);
			if (machine != null && (known == null || known.archived == true)) continue;
			if (machine == null && (!contextStillExists(info) || isArchivedContext(info))) continue;
			var name = known != null ? known.name : info.workspaceLabel;
			var warm = app.host.contextIsWarm(workspace.ContextKey.make(info.machine, info.workspace, ""));
			addWorkspace(info.workspace, name, warm ? "open" : "workspace");
		}
		// Remaining non-archived workspaces from the machine catalog.
		if (machine != null) for (entry in machine.workspaces)
			if (entry.archived != true)
				addWorkspace(entry.id, entry.name, "workspace");
		app.host.openCommandView(new commandview.CommandViewProvider("Switch Workspace: ", entries, function(_) {}, function(entry, _, _) {
			if (entry == null) return;
			app.host.closeCommandView();
			var value = entry.value;
			if (StringTools.startsWith(value, "ws:")) {
				var id = value.substr(3);
				var root:Null<workspace.ContextInfo> = null;
				var fallback:Null<workspace.ContextInfo> = null;
				for (info in app.application.activeContext.recent) if (info.workspace == id) {
					if (info.isRoot()) { root = info; break; }
					if (fallback == null) fallback = info;
				}
				var known = app.machineClient == null ? null : app.machineClient.workspaceById(id);
				if (root != null) switchToContext(root);
				else if (known != null) switchToContext(new workspace.ContextInfo(active.machineId, id, "", known.name, known.name, ""));
				else if (fallback != null) switchToContext(fallback);
			}
			app.requestFrame();
		}));
		if (hasCurrentAtZero && entries.length > 1) app.host.commandView.cycleNext();
	}
	/** The quick switch: recent contexts first, then the machine's workspaces and the current workspace's groups. */
	public function openContextSwitcher():Void {
		var entries:Array<commandview.CommandViewEntry> = [];
		var active = app.application.activeContext, activeKey = active.key();
		var recent = active.recent;
		for (index in 0...recent.length) {
			var info = recent[index];
			if (info.key() == activeKey || !contextStillExists(info) || isArchivedContext(info)) continue;
			var name = info.isRoot() ? info.workspaceLabel : info.workspaceLabel + " / " + info.label;
			entries.push(new commandview.CommandViewEntry(name, app.host.contextIsWarm(info.key()) ? "open" : "", "ctx:" + info.key(), null, null, "Recent"));
		}
		var machine = app.machineClient == null ? null : app.machineClient.machine;
		if (machine != null) for (entry in machine.workspaces)
			if (entry.archived != true)
				entries.push(new commandview.CommandViewEntry(entry.name, "workspace", "ws:" + entry.id, null, null, "Workspaces"));
		for (key in app.host.recoveredContextKeys())
			entries.push(new commandview.CommandViewEntry("Recovered: " + key.split("#")[0], app.host.recoveredSummary(key), "rec:" + key, null, null, "Recovered"));
		var client = app.workbenchClient, catalog = client == null ? null : client.terminalCatalog();
		if (catalog != null) for (group in catalog.groups)
			if (!workspace.service.WorkspaceArchive.isGroupArchived(group.id, catalog.groups))
				entries.push(new commandview.CommandViewEntry(group.name, "group", "grp:" + group.id, null, null, "Groups"));
		app.host.openCommandView(new commandview.CommandViewProvider("Switch to: ", entries, function(_) {}, function(entry, _, _) {
			if (entry == null) return;
			app.host.closeCommandView();
			var value = entry.value;
			if (StringTools.startsWith(value, "rec:")) {
				// Opening a recovered layout merges its tabs into the context on screen.
				var moved = app.host.mergeContext(value.substr(4), false);
				app.host.getNotifications().publish(moved + (moved == 1 ? " recovered tab" : " recovered tabs") + " opened here.", feedback.NotificationKind.Information, "workspace");
			} else if (StringTools.startsWith(value, "ctx:")) {
				for (info in app.application.activeContext.recent) if ("ctx:" + info.key() == value) { switchToContext(info); break; }
			} else if (StringTools.startsWith(value, "ws:")) {
				var id = value.substr(3);
				var root:Null<workspace.ContextInfo> = null;
				for (info in app.application.activeContext.recent) if (info.workspace == id && info.isRoot()) root = info;
				var known = app.machineClient == null ? null : app.machineClient.workspaceById(id);
				if (root != null) switchToContext(root);
				else if (known != null) switchToContext(new workspace.ContextInfo(active.machineId, id, "", known.name, known.name, ""));
			} else if (StringTools.startsWith(value, "grp:") && catalog != null) {
				app.application.activeContext.openSessionGroup(value.substr(4), catalog.groups, catalog.workspaceRoot);
			}
			app.requestFrame();
		}));
	}
}
