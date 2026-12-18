package ui.shell.phone;

import exohost.MachineCatalog.MachineWorkspace;
import haxeon.ui.core.View;
import ui.ExosuitApp;
import ui.UiEditorTabs;
import workspace.client.WorkspaceWorkbenchClient;
import workspace.service.WorkspaceTerminalProtocol.TerminalRecord;
import workspace.sessions.SessionIndex;
import workspace.sessions.SessionIndex.SessionEntry;
import workspace.sessions.SessionIndex.SessionKind;
import workspace.sessions.SessionIndex.SessionState;

/** A group the person can move a session to; `depth` indents it in the sheet. */
typedef PhoneGroup = {id:String, name:String, depth:Int}

/**
	Everything PhoneShell needs from ExosuitApp, in one place: the machine and its workspaces, the session index, opening
	a session as a view, session operations, and the Files and Search panels. Screens never touch ExosuitApp directly.
**/
class PhoneCore {
	public final app:ExosuitApp;
	/** The session a tap asked for in a workspace that was not open yet; opened when its link is up. */
	var pending:Null<SessionEntry>;
	var pendingSince = 0.0;
	/** Why the last session asked for could not be opened, until the shell takes it (`takeFailure`). */
	var failure:Null<String>;
	var knownIds:Null<Map<String, Bool>>;
	var knownSince = 0.0;
	/** The kind `create` started. */
	var createdKind:Null<SessionKind>;
	final fixturePath:Null<String>;
	var cachedIndex:Null<SessionIndex> = null;
	var cachedMachineObj:Null<ui.WorkbenchMachine> = null;
	var cachedClientObj:Null<WorkspaceWorkbenchClient> = null;
	var cachedMachineRev:Int = -1;
	var cachedWatchRev:Int = -1;
	var cachedClientTermRev:Int = -1;
	var cachedClientAgentRev:Int = -1;
	var lastLinkTouchAt:Float = 0.0;
	static inline final WAIT_SECONDS = 20.0;

	public function new(app:ExosuitApp) {
		this.app = app;
		var env:Null<String> = null;
		try env = Sys.getEnv("EXOSUIT_PHONE_SESSIONS") catch (_:Dynamic) {}
		fixturePath = (env != null && env != "") ? env : null;
	}

	// ---- machine and index

	function machineView():Null<ui.WorkbenchMachineView> {
		var machine = app.workbenchMachine();
		return machine == null ? null : machine.view();
	}

	public function machineName():String {
		var view = machineView();
		return view == null || view.machine == null ? "this machine" : view.machine.name;
	}

	public function machineOnline():Bool {
		var view = machineView();
		return view != null && view.machine != null && view.error == null;
	}

	public function workspaces():Array<MachineWorkspace> {
		var view = machineView();
		return view == null || view.machine == null ? [] : [for (w in view.machine.workspaces) if (w.archived != true) w];
	}

	public function workspaceName(id:Null<String>):String {
		if (id != null) for (workspace in workspaces()) if (workspace.id == id) return workspace.name;
		return id == null ? "All workspaces" : id;
	}

	/** The workspace the window has open, if any. */
	public function currentWorkspace():Null<String> {
		var machine = app.workbenchMachine();
		return machine == null ? null : machine.current();
	}

	/** Whether the workspace's service is running (a workspace that is not shows "idle"). */
	public function workspaceRunning(id:String):Bool {
		var view = machineView();
		if (view == null || view.watched == null) return id == currentWorkspace();
		var state = view.watched.get(id);
		return state != null && state.running;
	}

	/** Track D's index; cached per revision so multiple calls within a single build do not recompute or call Sys.getEnv. */
	var fixtureIndex:Null<SessionIndex> = null;
	final emptyIndex:SessionIndex = new SessionIndex();

	public function index():SessionIndex {
		// Layout work: EXOSUIT_PHONE_SESSIONS names a JSON file shaped like exohost's `sessions` reply, drawn instead of
		// the machine's sessions (for states the machine does not have, such as nested groups).
		if (fixturePath != null) {
			if (fixtureIndex == null && sys.FileSystem.exists(fixturePath)) {
				fixtureIndex = new SessionIndex();
				fixtureIndex.replace(SessionIndex.fromJson(haxe.Json.parse(sys.io.File.getContent(fixturePath))));
			}
			if (fixtureIndex != null) return fixtureIndex;
		}
		var machine = app.workbenchMachine();
		if (machine == null) return emptyIndex;
		var view = machine.view();
		var watchRev = view.watchRevision == null ? -1 : view.watchRevision;
		var client = app.workbenchClient;
		var termRev = client == null ? -1 : client.terminalCatalogRevision();
		var agentRev = client == null ? -1 : client.agentService().agentRevision();
		if (cachedIndex != null && cachedMachineObj == machine && cachedClientObj == client
			&& cachedMachineRev == view.revision && cachedWatchRev == watchRev
			&& cachedClientTermRev == termRev && cachedClientAgentRev == agentRev) {
			var now = Sys.time();
			if (now - lastLinkTouchAt >= 1.0) {
				lastLinkTouchAt = now;
				touchRunningLinks(machine, view);
			}
			return cachedIndex;
		}
		cachedMachineObj = machine;
		cachedClientObj = client;
		cachedMachineRev = view.revision;
		cachedWatchRev = watchRev;
		cachedClientTermRev = termRev;
		cachedClientAgentRev = agentRev;
		lastLinkTouchAt = Sys.time();
		cachedIndex = machine.sessionIndex();
		return cachedIndex;
	}

	static function touchRunningLinks(machine:ui.WorkbenchMachine, view:ui.WorkbenchMachineView):Void {
		var state = view.machine;
		var watched = view.watched;
		if (state == null || watched == null) return;
		for (entry in state.workspaces) {
			var known = watched.get(entry.id);
			if (known != null && known.running) machine.readLink(entry);
		}
	}

	/** Canonical per-revision session & attention count cache shared by PhoneCore and PhoneState. */
	static var cachedCountIndex:Null<SessionIndex> = null;
	static var cachedCountRev:Int = -1;
	static var cachedTotalSessions:Int = 0;
	static var cachedAttentionSessions:Int = 0;
	static final cachedWorkspaceSessions:Map<String, Int> = [];

	static function ensureCountCache(idx:SessionIndex):Void {
		if (cachedCountIndex == idx && cachedCountRev == idx.revision) return;
		cachedCountIndex = idx;
		cachedCountRev = idx.revision;
		cachedWorkspaceSessions.clear();
		var total = 0;
		var attention = 0;
		for (entry in idx.entries) {
			total++;
			if (entry.state == SessionState.Attention) attention++;
			var prev = cachedWorkspaceSessions.get(entry.workspaceId);
			cachedWorkspaceSessions.set(entry.workspaceId, prev == null ? 1 : prev + 1);
		}
		cachedTotalSessions = total;
		cachedAttentionSessions = attention;
	}

	public static function sessionCountIn(idx:SessionIndex, workspace:Null<String>):Int {
		ensureCountCache(idx);
		if (workspace == null) return cachedTotalSessions;
		var n = cachedWorkspaceSessions.get(workspace);
		return n == null ? 0 : n;
	}

	public function sessionCount(workspace:Null<String>):Int {
		return sessionCountIn(index(), workspace);
	}

	public function attentionCount():Int {
		ensureCountCache(index());
		return cachedAttentionSessions;
	}

	/** Opens a workspace in the window (its link is made behind it). */
	public function openWorkspace(id:String):Void {
		var machine = app.workbenchMachine();
		if (machine == null || machine.current() == id) return;
		for (workspace in workspaces()) if (workspace.id == id) {
			machine.open(workspace);
			return;
		}
	}

	function clientOf(workspaceId:String):Null<WorkspaceWorkbenchClient> {
		var machine = app.workbenchMachine();
		var shown = machine == null ? null : machine.shown(workspaceId);
		if (shown != null) return shown;
		return machine != null && machine.current() == workspaceId ? app.workbenchClient : null;
	}

	// ---- opening sessions

	/**
		The session's view, or null when it cannot be shown yet: its workspace is opened if needed and `pollPending`
		finishes once the workspace, its terminal record or its agent list is there. When it cannot be opened at all,
		`takeFailure` says why.
	**/
	public function open(entry:SessionEntry):Null<View> {
		failure = null;
		pending = null;
		var panel = panelFor(entry);
		if (panel != null || failure != null) return panel;
		pending = entry;
		pendingSince = Sys.time();
		if (clientOf(entry.workspaceId) == null) openWorkspace(entry.workspaceId);
		return null;
	}

	/** After `open` returned null: the session once it can be shown, else null. Gives up after a while (`takeFailure` says so). */
	public function pollPending():Null<{entry:SessionEntry, view:View}> {
		var entry = pending;
		if (entry == null) return null;
		var panel = panelFor(entry);
		if (panel == null) {
			if (failure != null) pending = null;
			else if (Sys.time() - pendingSince > WAIT_SECONDS) {
				pending = null;
				failure = "Could not open " + entry.name + ".";
			}
			return null;
		}
		pending = null;
		return {entry: entry, view: panel};
	}

	/** Why the last session asked for cannot be opened, once; null when nothing failed. */
	public function takeFailure():Null<String> {
		var why = failure;
		failure = null;
		return why;
	}

	public function hasPending():Bool return pending != null || knownIds != null;

	/** Earliest timeout deadline (in Sys.time() seconds) for pending opens/creations, or 0.0 when none. */
	public function nextDeadline():Float {
		var earliest = 0.0;
		if (pending != null) earliest = pendingSince + WAIT_SECONDS + 0.05;
		if (knownIds != null) {
			var d = knownSince + WAIT_SECONDS + 0.05;
			if (earliest == 0.0 || d < earliest) earliest = d;
		}
		return earliest;
	}

	public function cancelPending():Void pending = null;

	/** The session's view, opening its tab when its workspace has it; null while it is not there yet. Sets `failure` when it cannot be opened. */
	function panelFor(entry:SessionEntry):Null<View> {
		var found = existingPanel(entry.id);
		if (found != null) return found;
		var client = clientOf(entry.workspaceId);
		if (client == null) return null;
		var record = terminalRecord(client, entry.id);
		if (record != null) {
			if (app.terminalTabs.openCatalogTerminal(client, record)) return existingPanel(entry.id);
			failure = !record.available ? entry.name + " is not available right now." : entry.name + " cannot be opened from here.";
			return null;
		}
		var agents = client.agentService().agents();
		if (agents != null) for (agent in agents.records) if (agent.id == entry.id) {
			app.agentTabs.openCodexAgent(entry.id, client);
			return existingPanel(entry.id);
		}
		return null;
	}

	public function existingPanel(id:String):Null<View> {
		for (tab in app.host.allTerminalTabs()) if (!tab.disposed && (tab.resourceId == id || tab.id == id)) return tab.panel;
		for (pane in app.host.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null && agent.resource == id) return agent.panel;
		}
		return null;
	}

	public function existingTitle(id:String):Null<String> {
		for (tab in app.host.allTerminalTabs()) if (!tab.disposed && (tab.resourceId == id || tab.id == id)) return tab.title;
		for (pane in app.host.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null && agent.resource == id) return agent.title;
		}
		return null;
	}

	/** Whether `panel` is the view of a terminal or agent tab that is still open. */
	public function panelLive(panel:View):Bool {
		for (tab in app.host.allTerminalTabs()) if (!tab.disposed && tab.panel == panel) return true;
		for (pane in app.host.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null && agent.panel == panel) return true;
		}
		return false;
	}

	static function terminalRecord(client:WorkspaceWorkbenchClient, id:String):Null<TerminalRecord> {
		var catalog = client.terminalCatalog();
		if (catalog != null) for (record in catalog.terminals) if (record.id == id) return record;
		return null;
	}

	// ---- new sessions

	function openIds():Map<String, Bool> {
		var ids:Map<String, Bool> = [];
		for (tab in app.host.allTerminalTabs()) ids.set(tab.resourceId, true);
		for (pane in app.host.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null) ids.set(agent.resource, true);
		}
		return ids;
	}

	/** Starts a session of `kind` in the open workspace; `pollNew` returns its view once it exists. Returns false on immediate failure. */
	public function create(kind:SessionKind):Bool {
		failure = null;
		knownIds = openIds();
		knownSince = Sys.time();
		createdKind = kind;
		app.agentTabs.lastCreateError = null;
		switch kind {
			case Terminal:
				if (!app.terminalTabs.canCreateTerminal()) {
					knownIds = null;
					failure = "Cannot start a terminal while the workspace is disconnected.";
					return false;
				}
				app.terminalTabs.newTerminal();
			case Codex: app.agentTabs.createProviderAgent("codex", "");
			case Antigravity: app.agentTabs.createProviderAgent("antigravity", "");
			case OpenCode: app.agentTabs.createProviderAgent("opencode", "");
			default: app.agentTabs.createProviderAgent("claude", "");
		}
		if (app.agentTabs.lastCreateError != null) {
			failure = app.agentTabs.lastCreateError;
			app.agentTabs.lastCreateError = null;
			knownIds = null;
			return false;
		}
		return true;
	}

	/**
		The session `create` started, as soon as its tab exists (title and view), else null.
		Scans BOTH terminal tabs and integrated agent tabs regardless of `createdKind`, since default
		`agentSessionMode = "terminal"` spawns agent sessions as terminal tabs (P0-9).
	**/
	public function pollNew():Null<{id:String, title:String, view:View}> {
		var known = knownIds;
		if (known == null) return null;
		if (app.agentTabs.lastCreateError != null) {
			failure = app.agentTabs.lastCreateError;
			app.agentTabs.lastCreateError = null;
			knownIds = null;
			return null;
		}
		if (Sys.time() - knownSince > WAIT_SECONDS) {
			knownIds = null;
			failure = "Timed out starting new session.";
			return null;
		}
		var waiting = pending;
		var skip = waiting == null ? null : waiting.id;
		for (tab in app.host.allTerminalTabs()) if (!tab.disposed && !known.exists(tab.resourceId) && tab.resourceId != skip) {
			knownIds = null;
			return {id: tab.resourceId, title: tab.title, view: tab.panel};
		}
		for (pane in app.host.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null && !known.exists(agent.resource) && agent.resource != skip) {
				knownIds = null;
				return {id: agent.resource, title: agent.title, view: agent.panel};
			}
		}
		return null;
	}

	// ---- operations on a session (terminals; other kinds answer false)

	public function canOperate(entry:SessionEntry):Bool {
		var client = clientOf(entry.workspaceId);
		return client != null && client.canControlTerminals() && terminalRecord(client, entry.id) != null;
	}

	public function rename(entry:SessionEntry, name:String):Bool {
		var client = clientOf(entry.workspaceId);
		var record = client == null ? null : terminalRecord(client, entry.id);
		if (client == null || record == null || StringTools.trim(name) == "") return false;
		client.renameTerminal(record, StringTools.trim(name), record.group);
		return true;
	}

	public function restart(entry:SessionEntry):Bool {
		var client = clientOf(entry.workspaceId);
		var record = client == null ? null : terminalRecord(client, entry.id);
		if (client == null || record == null) return false;
		client.restartTerminal(record);
		return true;
	}

	public function stop(entry:SessionEntry):Bool {
		var client = clientOf(entry.workspaceId);
		var record = client == null ? null : terminalRecord(client, entry.id);
		if (client == null || record == null) return false;
		client.stopTerminal(record);
		return true;
	}

	public function move(entry:SessionEntry, group:String):Bool {
		var client = clientOf(entry.workspaceId);
		var record = client == null ? null : terminalRecord(client, entry.id);
		if (client == null || record == null) return false;
		client.renameTerminal(record, record.name, group);
		return true;
	}

	/** The workspace's groups, parents before children, for the "Move to group" sheet. */
	public function groupsOf(workspaceId:String):Array<PhoneGroup> {
		var client = clientOf(workspaceId);
		var catalog = client == null ? null : client.terminalCatalog();
		var result:Array<PhoneGroup> = [];
		if (catalog == null) return result;
		var add:(Null<String>, Int) -> Void = null;
		add = function(parent:Null<String>, depth:Int) {
			for (group in catalog.groups) {
				var own = group.parent == null || group.parent == "" ? null : group.parent;
				if (own == parent) {
					result.push({id: group.id, name: group.name, depth: depth});
					if (depth < 8) add(group.id, depth + 1);
				}
			}
		};
		add(null, 0);
		return result;
	}

	// ---- panels

	/** The Files or Search panel the sidebar shows ("files", "search"), or null. */
	public function panel(id:String):Null<View> {
		var mode = app.sidebar.find(id);
		return mode == null ? null : mode.provider();
	}
}
