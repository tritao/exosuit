package ui;

import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.Insets;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.collections.TreeView.TreeController;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import haxeon.ui.widgets.text.Text;
import exohost.MachineCatalog.MachineWorkspace;
import ui.WorkbenchOrder;
import ui.WorkbenchRows.WorkbenchRowSource;
import workspace.client.WorkspaceWorkbenchClient;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol;

private enum BatchOp {
	Remove;
	Move(target:String);
	Archive(archived:Bool);
}

/** Parent terminal or agent target for manual child creation menus and commands. */
typedef ChildParentTarget = {
	var workspaceId:String;
	var group:String;
	var parentRef:String;
	var directory:Null<String>;
	var rowKey:Null<String>;
}

/**
	Groups and sessions own the sidebar; secondary actions live in contextual surfaces.

	Every row belongs to a workspace (WorkbenchRowKey) and acts through that workspace's client (`clientOf`): the
	window's own for the workspace it shows, else the link the window holds or makes for it (WorkbenchActions). Only
	what opens a tab of another workspace takes the window there first (`goThere`).
**/
class WorkbenchPanel implements View {
	/** The client of the workspace the window shows: the focused link's, which a switch replaces (ExosuitApp.focusLink). */
	var client(get, never):WorkspaceWorkbenchClient;
	final source:Void->WorkspaceWorkbenchClient;
	inline function get_client():WorkspaceWorkbenchClient return source();
	/** Opens a terminal of the given client's workspace in a tab here. */
	final open:(WorkspaceWorkbenchClient, TerminalRecord)->Bool;
	/** New Terminal in a workspace's group, in a tab here; the workspace's link has read its lists. */
	final createTerminal:(String, String)->Void;
	/** Opens a session of the workspace the window shows. */
	final openAgent:String->Void;
	/** A group's own action from its menu: "inherit", "remove", "parent", "directory" or "order". */
	final edit:(WorkspaceWorkbenchClient, WorkspaceGroup, String)->Void;
	final terminalActions:(WorkspaceWorkbenchClient, TerminalRecord)->Array<MenuItem>;
	final requestFrame:Void->Void;
	final showMenu:(Array<MenuItem>, UiEvent, Void->Bool)->Void;
	/** Attach existing Codex thread…: the workspace's client, the group and the folder it works in. */
	final attach:(WorkspaceWorkbenchClient, WorkspaceGroup, String)->Void;
	final closeAgentTab:(String, String)->Void;
	/** New Agent Session in the workspace the window shows. */
	final createProvider:(String, String)->Void;
	final canCreateAgent:Void->Bool;
	final tooltipDelay:Void->Float;
	public final model = new WorkbenchTreeModel();
	public final treeController = new TreeController();
	public final tree:TreeView;
	public var onError:Null<String->Void>;
	/** Informational notice (e.g. clicking an archived row); falls back to `onError` when unset. */
	public var onNotice:Null<String->Void>;
	/** Disposes open views of a terminal when archived from Workbench; set by the app. */
	public var onTerminalArchived:Null<TerminalRecord->Void>;
	/** Disposes open terminal and agent views of a group and its descendants when archived; set by the app. */
	public var onGroupArchived:Null<(WorkspaceWorkbenchClient, String)->Void>;
	/** Disposes open terminal and agent views of an archived session/terminal and its descendants; set by the app. */
	public var onItemArchived:Null<(WorkspaceWorkbenchClient, String)->Void>;
	/** Per-window toggle controlling whether archived groups, terminals and sessions are shown. Defaults to hidden. */
	public var showArchived(default, null):Bool = false;
	/** Makes the group the window's context (a click or Enter on its row); set by the app, which owns the context. */
	public var focusGroup:Null<String->Void>;
	/** Makes the open workspace's root the window's context (a click or Enter on its row). */
	public var focusRoot:Null<Void->Void>;
	/** Closes a catalog terminal and its views; selection actions use it. */
	public var closeTerminal:Null<(WorkspaceWorkbenchClient, TerminalRecord)->Void>;
	/** Asks which group (or the workspace root) a session moves to: its Move to Group…. */
	public var moveAgent:Null<(WorkspaceWorkbenchClient, WorkspaceAgentProtocol.AgentRecord)->Void>;
	/** Copies a session GUID to the clipboard; falls back to `actions.copySessionGuid` when unset. */
	public var copySessionGuid:Null<String->Void>;
	/** What the rows do to workspaces; its machine's workspaces are the tree's top level. */
	public var actions:Null<WorkbenchActions>;
	/** The provider New Agent Session starts at once (the "Default agent provider" setting). */
	public var defaultProvider:Void->String = function() return "antigravity";
	/** New Agent Session With… › Change Folder…: picks a folder, then starts a session of the provider in the group. */
	public var chooseSessionFolder:Null<(String, String)->Void>;
	/** Add Child Terminal under `parentRef` (`t:<id>` or `a:<id>`) in workspace `id`, `group`, optional `directory`. */
	public var createChildTerminal:Null<(String, String, String, Null<String>)->Void>;
	/** Add Child Agent with `provider` under `parentRef` (`t:<id>` or `a:<id>`) in `group`, optional `directory`. */
	public var createChildProvider:Null<(String, String, String, Null<String>)->Void>;
	/** Why the window could not connect to the workspace it shows, or null; set by the app. */
	public var connectionFailure:Null<Void->Null<String>>;
	var lastReportedError:Null<String>;
	// Selection actions run one step at a time, in one workspace: the service drops a mutation while another is in flight.
	var batchWorkspace = "";
	var batchKeys:Array<String> = [];
	var batchOp:BatchOp = BatchOp.Remove;
	var batchPlan:Array<PlaceStep> = [];
	// A drag in progress, seen from the panel's capture handlers: where the pointer is, and whether it left the press.
	var dragSource:Null<String>;
	var pressX = 0.0;
	var pressY = 0.0;
	var pointerY = Math.NaN;
	var dragMoved = false;
	var batchOwner = "";
	var batchTerminalError:Null<String>;
	var batchAgentError:Null<String>;
	var agentDraft:Null<AgentRecord>;
	var agentDraftWorkspace = "";
	var agentDraftOwner = "";
	var agentDraftName = "";
	var agentRenameNative = false;
	var agentPending = false;
	var agentEditor:Null<WorkbenchNameEditor>;
	var draft:Null<WorkspaceGroup>;
	var draftWorkspace = "";
	var draftName = "";
	var draftOwner = "";
	var creating = false;
	var pending = false;
	var pendingSince = 0.0;
	var draftError:Null<String>;
	var inlineEditor:Null<WorkbenchNameEditor>;
	var refreshModel = false;
	var pendingReveal:Null<String>;
	var pendingRevealUntil = 0.0;
	/** The row that entered a context: the tree's selection is kept per context, so the entered context's own selection must yield to it. */
	var pendingEnterKey:Null<String>;
	/**
		Until when the re-keyed tree may still come back with the old selection. A time, not a count of updates: the
		switch can take many frames (a group to its workspace's root, say), and the clicked row stays selected meanwhile.
	**/
	var pendingEnterUntil:Float = 0;
	var scrollTarget:Null<String>;
	var scrollPasses = 0;
	var pendingSessionSelection:Null<String>;
	/** Reusable scratch result for `workspaceDropAt` so PointerMove allocates zero heap objects. */
	final workspaceDropScratch:WorkspaceDrop = {targetId: "", insertAfter: false};
	// The machine rows' inputs at the last projection, kept to throttle catalog changes.
	final throttle = new CatalogThrottle();
	/** The workspace rows the tree has open, which are the ones whose rows the model projects. */
	final expandedWorkspaces:Map<String, Bool> = [];
	var expandRevision = 0;
	var observedOpenRow:Null<String>;

	public function new(source:Void->WorkspaceWorkbenchClient, open:(WorkspaceWorkbenchClient, TerminalRecord)->Bool, createTerminal:(String, String)->Void,
			edit:(WorkspaceWorkbenchClient, WorkspaceGroup, String)->Void, terminalActions:(WorkspaceWorkbenchClient, TerminalRecord)->Array<MenuItem>,
			requestFrame:Void->Void, openAgent:String->Void, showMenu:(Array<MenuItem>, UiEvent, Void->Bool)->Void,
			attach:(WorkspaceWorkbenchClient, WorkspaceGroup, String)->Void, closeAgentTab:(String, String)->Void, createProvider:(String, String)->Void,
			canCreateAgent:Void->Bool, ?tooltipDelay:Void->Float) {
		this.source = source; this.open = open; this.createTerminal = createTerminal; this.edit = edit;
		this.terminalActions = terminalActions; this.requestFrame = requestFrame;
		this.openAgent = openAgent; this.showMenu = showMenu; this.attach = attach; this.closeAgentTab = closeAgentTab;
		this.createProvider = createProvider;
		this.canCreateAgent = canCreateAgent;
		this.tooltipDelay = tooltipDelay == null ? function() return config.Settings.DEFAULT_TOOLTIP_DELAY : tooltipDelay;
		var style = new LayoutStyle(); style.width = LayoutAxis.stretch(); style.height = LayoutAxis.grow();
		model.groupEditor = function(key) return draft != null && key == WorkbenchRowKey.group(draftWorkspace, draft.id) ? inlineEditor : null;
		model.agentEditor = function(key) return agentDraft != null && key == WorkbenchRowKey.agent(agentDraftWorkspace, agentDraft.id) ? agentEditor : null;
		// TreeView's settings are final: given to its constructor by name.
		tree = new TreeView(model, style,
			onSelectionChanged: function(key) {
				// The user chose another row (a key, a click): the entered row's wish to be selected and focused is over, or the
				// tree's next build would take the keyboard back to it (TreeView.focusItem holds for 2 s). The re-keyed tree's
				// restore of a context's old selection does not notify, so it still yields to the entered row.
				if (key != pendingEnterKey) { pendingEnterKey = null; treeController.focusItem(null); }
				requestFrame();
			},
			onExpandedChanged: function(key, expanded) {
				if (WorkbenchRowKey.workspaceId(key) != null) {
					if (expanded) expandedWorkspaces.set(key, true);
					else expandedWorkspaces.remove(key);
					expandRevision++;
				}
				requestFrame();
			},
			// Enter, Space or a double click do what a click does.
			onActivate: function(key, event) {
				if (openRow(key)) return true;
				if (key == WorkbenchRowKey.NEW_WORKSPACE || key == WorkbenchRowKey.FOLDER_WORKSPACE) {
					// A click already ran New Workspace… (or Add Workspace from Folder…) on its first press.
					if (event.kind != haxeon.ui.core.UiEvent.UiEventKind.Click) {
						if (key == WorkbenchRowKey.NEW_WORKSPACE) createWorkspace();
						else createWorkspaceFromFolder();
					}
					return true;
				}
				return false;
			},
			// A click opens what the row is (Workbench design Q1): a workspace in this window, a group as the window's
			// context, a session or terminal in its tab, going to its workspace first. Only the chevron expands.
			onItemClicked: function(key, count) {
				if (agentDraft != null || draft != null) return;
				if (key == WorkbenchRowKey.NEW_WORKSPACE && count == 1) { clearPendingSelection(); createWorkspace(); return; }
				if (key == WorkbenchRowKey.FOLDER_WORKSPACE && count == 1) { clearPendingSelection(); createWorkspaceFromFolder(); return; }
				openRow(key);
			},
			// Every workspace row can expand, by its chevron. One with a running service shows its groups, sessions and
			// terminals from its link; an idle one shows them from the snapshot its service left, and starts nothing.
			hasChildrenHint: model.expandable,
			onItemContextMenu: function(key, event) {
				event.preventDefault(); event.stopPropagation();
				rowMenu(key, event);
			},
			canDragItem: canDragNode, canDropItem: canDropNode, onItemDrop: dropNode, multiSelect: true, treeController: treeController);
	}

	/**
		The client of workspace `id`'s link: the window's own for the workspace it shows, else the link the window holds
		for it, or null when it holds none. Asking makes no link; acting does (`inWorkspace`).
	**/
	function clientOf(id:Null<String>):Null<WorkspaceWorkbenchClient> {
		if (id == null) return null;
		if (id == model.openWorkspace) return client;
		var act = actions;
		return act == null ? null : act.linked(id);
	}

	/** Whether workspace `id`'s rows are the ones its link read, so its records can be acted on now. */
	function liveRows(id:String):Null<WorkbenchRows> {
		var rows = model.rows(id);
		return rows != null && rows.live && clientOf(id) != null ? rows : null;
	}

	/** The `w:` row of workspace `id`, where its root-level rows sit; null for a workspace the machine does not list. */
	function workspaceRow(id:String):Null<String>
		return model.workspaces.exists(id) ? WorkbenchRowKey.machineWorkspace(id) : null;

	/**
		Runs `action` with workspace `id`'s client once its link has read its lists (WorkbenchActions.inWorkspace): at
		once when it has. The window stays where it is.
	**/
	function inWorkspace(id:Null<String>, action:WorkspaceWorkbenchClient->Void, agents:Bool = false):Void {
		var act = actions, entry = id == null ? null : model.workspaces.get(id), known = clientOf(id);
		if (id != null && known != null && liveRows(id) != null && WorkbenchActions.rowsRead(known, agents)) action(known);
		else if (act != null && entry != null) act.inWorkspace(entry, action, agents);
		else if (id == model.openWorkspace) action(client);
	}

	/**
		Runs `action` in workspace `id` with the window there: at once when the window shows it with its rows in, else
		once it does (WorkbenchActions.goTo opens it here first). For what opens that workspace's tab or context
		(Workbench design Q2).
	**/
	function goThere(id:Null<String>, action:Void->Void, agents:Bool = false):Void {
		var act = actions, entry = id == null ? null : model.workspaces.get(id);
		if (id != null && id == model.openWorkspace && liveRows(id) != null && WorkbenchActions.rowsRead(client, agents)) action();
		else if (act != null && entry != null) act.goTo(entry, action, agents);
		else if (id == model.openWorkspace) action();
	}

	/** Toggles visibility of archived groups, terminals and sessions in this window. */
	public function toggleShowArchived():Void {
		setShowArchived(!showArchived);
	}

	/** Sets visibility of archived rows in this window and rebuilds immediately. */
	public function setShowArchived(value:Bool):Void {
		if (showArchived == value) return;
		showArchived = value;
		refreshModel = true;
		requestFrame();
	}

	function reportNotice(message:String):Void {
		var handler = onNotice;
		if (handler != null) handler(message);
		else reportError(message);
	}

	function archivedRowName(key:String, row:WorkbenchRowKey, rows:WorkbenchRows):String {
		if (row.kind == WorkbenchRowKind.Group) {
			var g = rows.groups.get(row.id);
			return g != null ? g.name : row.id;
		}
		var lbl = rows.label(key);
		return lbl != null ? lbl.name : row.id;
	}

	/** Opens the row (a click, Enter or a double click); false for a row that opens nothing. */
	function openRow(key:String):Bool {
		clearPendingSelection();
		// "exohost is not answering" row (no machine at all): trying again is its action.
		if (key == WorkbenchRowKey.status("error") && model.machineMissing()) {
			var act = actions;
			if (act != null) act.retryMachine();
			return true;
		}
		var id = WorkbenchRowKey.workspaceId(key);
		if (id == null) id = WorkbenchRowKey.noteWorkspace(key);
		if (id != null) {
			var entry = model.workspaces.get(id), act = actions;
			if (entry == null || act == null) return false;
			var row = WorkbenchRowKey.machineWorkspace(id);
			if (entry.archived == true) {
				WorkbenchTreeSafe.select(treeController, row);
				reportNotice(entry.name + " is archived — unarchive it to open");
				requestFrame();
				return true;
			}
			// The open workspace's row enters its root, keeping the keyboard on the tree.
			if (row == model.openRow && focusRoot != null) focusRoot();
			else act.open(entry);
			enterRow(row);
			return true;
		}
		var row = WorkbenchRowKey.parse(key);
		if (row == null) return false;
		var shownRows = model.rows(row.workspace);
		if (model.isWorkspaceArchived(row.workspace)) {
			WorkbenchTreeSafe.select(treeController, key);
			var wsEntry = model.workspaces.get(row.workspace);
			reportNotice((wsEntry == null ? row.workspace : wsEntry.name) + " is archived — unarchive it to open");
			requestFrame();
			return true;
		}
		if (shownRows != null && shownRows.isArchived(key)) {
			WorkbenchTreeSafe.select(treeController, key);
			reportNotice(archivedRowName(key, row, shownRows) + " is archived — unarchive it to run");
			requestFrame();
			return true;
		}
		// A group is entered, and a session or terminal opened, in its workspace: the window goes there. It can get there
		// at once, before the tree's model follows, so the action opens the row without asking where the window is again.
		if (row.workspace != model.openWorkspace) goThere(row.workspace, function() openInWorkspace(key, row), row.kind == WorkbenchRowKind.Agent);
		else openInWorkspace(key, row);
		return true;
	}

	/** Opens a group, session or terminal row with the window on its workspace, whose client `client` is. */
	function openInWorkspace(key:String, row:WorkbenchRowKey):Void {
		if (row.kind == WorkbenchRowKind.Group) {
			if (focusGroup != null) focusGroup(row.id);
			enterRow(key);
			return;
		}
		if (row.kind == WorkbenchRowKind.Agent) {
			client.agentService().agentAction(row.id, "read", "", null);
			openAgent(row.id);
		} else {
			var rows = liveRows(row.workspace), terminal = rows == null ? null : rows.terminals.get(row.id);
			if (terminal != null) open(client, terminal);
		}
	}

	/** A click or keyboard activation is the user's choice and outranks an older pending enter, reveal or tab sync. */
	function clearPendingSelection():Void {
		pendingEnterKey = null;
		pendingReveal = null;
		pendingSessionSelection = null;
	}

	/** Entering a context rebuilds the window's views, which drops focus; keep the keyboard and selection on `key`. */
	function enterRow(key:String):Void {
		treeController.focusItem(key);
		selectAfterEnter(key);
	}

	function selectAfterEnter(key:String):Void {
		// The switch brought in the context's front tab, whose row would take the selection: the entered row keeps it.
		pendingSessionSelection = null;
		pendingEnterKey = key; pendingEnterUntil = Sys.time() + 1.5;
		requestFrame();
	}

	/**
		The re-keyed tree comes back with the selection the entered context last had; the row that was entered wins. Only
		for the moment the switch takes (and not past the user's next choice of row), so a later selection is never
		overridden.
	**/
	function applyPendingEnterSelection():Void {
		var key = pendingEnterKey;
		if (key == null) return;
		if (Sys.time() > pendingEnterUntil) { pendingEnterKey = null; return; }
		if (treeController.selectedKey == key) { requestFrame(); return; }
		pendingEnterKey = null;
		WorkbenchTreeSafe.select(treeController, key, false);
		requestFrame();
	}

	/** The workspaces whose rows are expanded now (the window keeps a link to each that runs, for its rows). */
	public function expandedWorkspaceIds():Array<String> {
		// The window asks on every poll: the list is made again only after a row was expanded or collapsed.
		if (expandedIdsRevision == expandRevision) return expandedIds;
		var ids:Array<String> = [];
		for (key in expandedWorkspaces.keys()) {
			var id = WorkbenchRowKey.workspaceId(key);
			if (id != null) ids.push(id);
		}
		expandedIds = ids; expandedIdsRevision = expandRevision;
		return ids;
	}

	var expandedIds:Array<String> = [];
	var expandedIdsRevision = -1;

	function createWorkspace():Void {
		var act = actions;
		if (act != null) act.create();
	}

	function createWorkspaceFromFolder():Void {
		var act = actions;
		if (act != null) act.createFromFolder();
	}

	/**
		Every row's menu (Workbench design Q1), the same in every workspace: a workspace's (its note's too) whether it is
		open, running or idle; a group's, session's or terminal's; New Workspace….
	**/
	function rowMenu(key:String, event:UiEvent):Void {
		var id = WorkbenchRowKey.workspaceId(key);
		if (id == null) id = WorkbenchRowKey.noteWorkspace(key);
		var entry = id == null ? null : model.workspaces.get(id);
		if (entry != null) { workspaceMenu(entry, event); return; }
		if (WorkbenchRowKey.isMachineRow(key)) { machineMenu(event); return; }
		var row = WorkbenchRowKey.parse(key);
		if (row == null) return;
		if (liveRows(row.workspace) != null) menu(row.workspace, groupFor(key), event, key);
		else snapshotMenu(row, key, event);
	}

	/** New Workspace… and Add Workspace from Folder…, from the machine's status rows and their own rows. */
	function machineMenu(event:UiEvent):Void {
		var act = actions;
		if (act != null && act.manages()) showMenu([
			new MenuItem("machine-new-workspace", "New Workspace…", act.create, !act.busy()),
			new MenuItem("machine-folder-workspace", "Add Workspace from Folder…", act.createFromFolder, !act.busy())
		], event, function() return true);
	}

	/** A workspace row's menu, the same for every workspace: create in it, then its own actions and New Workspace…. */
	function workspaceMenu(entry:MachineWorkspace, event:UiEvent):Void {
		var act = actions;
		if (act == null) return;
		var idle = !act.busy(), target = entry, archived = entry.archived == true;
		var items = archived ? [] : createItems(entry.id, WorkspaceProtocol.ROOT_GROUP, event);
		// A device uses the workspaces it is granted; only exohost's own machine changes them.
		if (!act.manages()) {
			if (items.length > 0) showMenu(items, event, function() return act.workspaceById(target.id) != null);
			return;
		}
		if (!archived) {
			items.push(new MenuItem("machine-workspace-rename", "Rename…", function() act.rename(target), idle, "F2", true));
			items.push(new MenuItem("machine-workspace-attach-folder", "Attach Folder…", function() act.attachFolder(target), idle));
			items.push(new MenuItem("machine-workspace-detach-folder", "Detach Folder…", function() act.detachFolder(target), idle && target.folders.length > 0));
			items.push(new MenuItem("machine-workspace-new-window", "Open in New Window", function() act.openInNewWindow(target, null), true, null, true));
			items.push(new MenuItem("machine-workspace-archive", "Archive Workspace", function() act.archiveWorkspace(target, true), idle, null, true));
		} else {
			items.push(new MenuItem("machine-workspace-unarchive", "Unarchive Workspace", function() act.archiveWorkspace(target, false), idle));
		}
		items.push(new MenuItem("machine-workspace-remove", "Remove from This Machine", function() act.remove(target), idle, null, archived));
		items.push(new MenuItem("machine-new-workspace", "New Workspace…", act.create, idle, null, true));
		items.push(new MenuItem("machine-folder-workspace", "Add Workspace from Folder…", act.createFromFolder, idle));
		showMenu(items, event, function() return act.workspaceById(target.id) != null);
	}

	/**
		What every row makes in its workspace `id` or group (`group`, ROOT_GROUP for the workspace itself): New Agent
		Session with the default provider at once (Workbench design Q7), New Agent Session With… for the other providers
		and Change Folder…, New Terminal and New Group. Until the workspace's link has read its lists they are offered,
		and refused with the reason once it has.
	**/
	function createItems(id:String, group:String, event:Null<UiEvent>):Array<MenuItem> {
		var known = liveRows(id) == null ? null : clientOf(id);
		var provider = defaultProvider();
		var canAgent = id != model.openWorkspace || canCreateAgent();
		var items = [
			new MenuItem("new-agent", "New Agent Session", function() make(id, group, false, provider), canAgent,
				WorkbenchActions.providerLabel(provider)),
			new MenuItem("new-agent-with", "New Agent Session With…", function() { if (event != null) showMenu(providerItems(id, group, provider), event, function() return true); }, canAgent),
			new MenuItem("new-chat-with", "New Chat With…", function() { if (event != null) showMenu(chatItems(id, group), event, function() return true); }, actions != null),
			new MenuItem("resume-session-id", "Resume Session by ID…", function() resumeById(id, group), actions != null),
			new MenuItem("new-terminal", "New Terminal", function() make(id, group, true),
				known == null || known.canCreateGroupedTerminals() && !known.terminalCatalogBusy()),
			new MenuItem("new-group", "New Group", function() inWorkspace(id, function(_) {
				var rows = model.rows(id), parent = WorkspaceProtocol.isRoot(group) ? null : group;
				reveal(id);
				beginGroup(id, {id: workspace.client.WorkspaceIds.create("group"), name: "", cwd: null, revision: 0, parent: parent,
					order: rows == null ? 0 : rows.nextOrder(parent)}, true);
			}), known == null || known.canEditGroups() && !known.terminalCatalogBusy() && !pending)
		];
		return items;
	}

	/**
		What New Terminal (`terminal`) or New Agent Session with `provider` (the default one when null) on a row does, in
		workspace `id` (the open one when null), in `group` (ROOT_GROUP for the workspace itself). A terminal is made in
		that workspace and opens in a tab here; a session opens in its workspace, and the window goes there (Workbench
		design Q2). The control plane's `exosuit.terminal.create` and `exosuit.agent.create` run this too.
	**/
	public function make(id:Null<String>, group:String, terminal:Bool, ?provider:String):Void {
		// The rows are synced before a frame is built, and a window that draws no frames (macOS stops them while the screen
		// is locked) would leave the model without its open workspace: the control plane's create would do nothing.
		syncState();
		var workspace = id == null ? model.openWorkspace : id;
		if (workspace == null || model.isWorkspaceArchived(workspace)) return;
		if (terminal) inWorkspace(workspace, function(_) { reveal(workspace); createTerminal(workspace, group); });
		else goThere(workspace, function() { reveal(workspace); createProvider(provider == null ? defaultProvider() : provider, group); });
	}

	function beginChildCreate(target:ChildParentTarget):Null<String> {
		syncState();
		var workspace = target.workspaceId == "" ? model.openWorkspace : target.workspaceId;
		if (workspace == null || model.isWorkspaceArchived(workspace) || !workspace.service.SessionLineage.validRef(target.parentRef)) return null;
		var rows = model.rows(workspace);
		if (target.rowKey != null && rows != null && rows.isArchived(target.rowKey)) return null;
		return workspace;
	}

	function expandForChild(workspace:String, rowKey:Null<String>):Void {
		reveal(workspace);
		if (rowKey != null) WorkbenchTreeSafe.setExpanded(treeController, rowKey, true);
	}

	function resolveChildDirectory(workspace:String, target:ChildParentTarget):Null<String> {
		if (target.directory != null) return target.directory;
		var rows = liveRows(workspace);
		var parsed = rows == null ? null : workspace.service.SessionLineage.parseRef(target.parentRef);
		if (rows == null || parsed == null) return null;
		if (parsed.kind == "terminal") {
			var term = rows.terminals.get(parsed.id);
			return term == null ? null : term.cwd;
		}
		var agent = rows.agents.get(parsed.id);
		return agent == null ? null : agent.cwd;
	}

	/**
		Add Child Terminal (`terminal == true`) or Add Child Agent (`terminal == false`, with `provider` or the default)
		nested under `target.parentRef` (`t:<id>` or `a:<id>`).
	**/
	public function makeChild(target:ChildParentTarget, terminal:Bool, ?provider:String):Void {
		var workspace = beginChildCreate(target);
		if (workspace == null) return;
		var chosen = provider == null ? defaultProvider() : provider;
		if (terminal) inWorkspace(workspace, function(_) {
			expandForChild(workspace, target.rowKey);
			var dir = resolveChildDirectory(workspace, target);
			var child = createChildTerminal;
			if (child != null) child(workspace, target.group, target.parentRef, dir);
			else createTerminal(workspace, target.group);
		});
		else goThere(workspace, function() {
			expandForChild(workspace, target.rowKey);
			var dir = resolveChildDirectory(workspace, target);
			var child = createChildProvider;
			if (child != null) child(chosen, target.group, target.parentRef, dir);
			else createProvider(chosen, target.group);
		});
	}

	/** Add Child Chat with `provider` nested under `target.parentRef` (`t:<id>` or `a:<id>`). */
	public function makeChildChat(target:ChildParentTarget, ?provider:String):Void {
		var act = actions, workspace = act == null ? null : beginChildCreate(target);
		if (workspace == null || act == null) return;
		var chosen = provider == null ? defaultProvider() : provider;
		goThere(workspace, function() {
			expandForChild(workspace, target.rowKey);
			act.createChildChat(chosen, target.group, target.parentRef, resolveChildDirectory(workspace, target));
		});
	}

	/** Context menu items for creating a child terminal, child agent, or child chat nested under `target`. */
	public function childCreateItems(target:ChildParentTarget, event:Null<UiEvent>, leadingSeparator:Bool = true):Array<MenuItem> {
		var id = target.workspaceId;
		var known = liveRows(id) == null ? null : clientOf(id);
		var provider = defaultProvider();
		var canTerminal = known == null || (known.canCreateGroupedTerminals() && !known.terminalCatalogBusy());
		var canAgent = id != model.openWorkspace || canTerminal;
		var canChat = actions != null && (id != model.openWorkspace || known == null
			|| (known.agentService().canControlAgents() && known.agentService().agentCreation() == null));
		return [
			new MenuItem("add-child-terminal", "Add Child Terminal",
				function() makeChild(target, true), canTerminal, null, leadingSeparator),
			new MenuItem("add-child-agent", "Add Child Agent",
				function() makeChild(target, false, provider), canAgent, WorkbenchActions.providerLabel(provider)),
			new MenuItem("add-child-agent-with", "Add Child Agent With…", function() {
				if (event != null) showMenu(childProviderItems(target, provider, false), event, function() return true);
			}, canAgent),
			new MenuItem("add-child-chat", "Add Child Chat",
				function() makeChildChat(target, provider), canChat, WorkbenchActions.providerLabel(provider)),
			new MenuItem("add-child-chat-with", "Add Child Chat With…", function() {
				if (event != null) showMenu(childProviderItems(target, provider, true), event, function() return true);
			}, canChat)
		];
	}

	/** Prepends child creation actions onto an open terminal or agent tab's context menu when the target is active. */
	public function prependTabChildMenuItems(items:Array<MenuItem>, client:WorkspaceWorkbenchClient, workspaceId:String,
			group:String, parentRef:String, directory:Null<String>, rowKey:String, event:UiEvent):Void {
		if (model.isWorkspaceArchived(workspaceId) || WorkbenchActions.isItemArchivedWithLineage(client, parentRef)) return;
		var target:ChildParentTarget = {workspaceId: workspaceId, group: group, parentRef: parentRef, directory: directory, rowKey: rowKey};
		insertChildMenuItems(items, "", childCreateItems(target, event, false));
	}

	function childProviderItems(target:ChildParentTarget, preferred:String, chat:Bool):Array<MenuItem> {
		var items:Array<MenuItem> = [];
		for (provider in WorkbenchActions.orderedProviders(preferred)) {
			var chosen = provider;
			var keyPrefix = chat ? "add-child-chat-" : "add-child-agent-";
			items.push(new MenuItem(keyPrefix + chosen, WorkbenchActions.providerLabel(chosen), function() {
				if (chat) makeChildChat(target, chosen);
				else makeChild(target, false, chosen);
			}));
		}
		return items;
	}

	/** Inserts `childItems` into `list` right after `afterKey` (or at the front when absent), keeping clean separators around the block. */
	public static function insertChildMenuItems(list:Array<MenuItem>, afterKey:String, childItems:Array<MenuItem>):Void {
		if (childItems.length == 0) return;
		var insertAt = 0;
		if (afterKey != "") {
			for (i in 0...list.length) if (list[i].key == afterKey) { insertAt = i + 1; break; }
		}
		if (insertAt < list.length && !list[insertAt].separatorBefore) {
			var next = list[insertAt];
			list[insertAt] = new MenuItem(next.key, next.label, next.onSelect == null ? null : next.onSelect.call, next.enabled, next.shortcut, true);
		}
		for (i in 0...childItems.length) {
			var item = childItems[i];
			if (i == 0 && insertAt == 0 && item.separatorBefore)
				item = new MenuItem(item.key, item.label, item.onSelect == null ? null : item.onSelect.call, item.enabled, item.shortcut, false);
			list.insert(insertAt + i, item);
		}
	}

	/** Selected non-archived terminal or agent row in the Workbench tree, for Add Child commands; null otherwise. */
	public function selectedChildTarget():Null<ChildParentTarget> {
		var key = treeController.selectedKey;
		var row = WorkbenchRowKey.parse(key);
		if (key == null || row == null || model.isWorkspaceArchived(row.workspace)) return null;
		var rows = model.rows(row.workspace);
		if (rows == null || rows.isArchived(key)) return null;
		return switch row.kind {
			case WorkbenchRowKind.Terminal:
				var terminal = rows.terminals.get(row.id);
				var group = terminal != null ? terminal.group : rows.itemGroup(WorkbenchRowKind.Terminal, row.id);
				{workspaceId: row.workspace, group: group != null ? group : WorkspaceProtocol.ROOT_GROUP,
					parentRef: workspace.service.SessionLineage.terminalRef(row.id),
					directory: terminal != null ? terminal.cwd : null, rowKey: key};
			case WorkbenchRowKind.Agent:
				var agent = rows.agents.get(row.id);
				var group = agent != null ? agent.group : rows.itemGroup(WorkbenchRowKind.Agent, row.id);
				{workspaceId: row.workspace, group: group != null ? group : WorkspaceProtocol.ROOT_GROUP,
					parentRef: workspace.service.SessionLineage.agentRef(row.id),
					directory: agent != null ? agent.cwd : null, rowKey: key};
			case WorkbenchRowKind.Group: null;
		};
	}

	/** Expands the row of workspace `id`, so what is made in it is in view. */
	function reveal(id:String):Void {
		var row = workspaceRow(id);
		if (row != null) WorkbenchTreeSafe.setExpanded(treeController, row, true);
	}

	/**
		New Chat With… `provider` in workspace `id` (the open one when null), in `group`: the session opens in the chat
		view, not a terminal, and the window goes to its workspace as New Agent Session's does.
	**/
	public function makeChat(id:Null<String>, group:String, provider:String):Void {
		syncState();
		var workspace = id == null ? model.openWorkspace : id, act = actions;
		if (workspace == null || act == null || model.isWorkspaceArchived(workspace)) return;
		goThere(workspace, function() { reveal(workspace); act.createChat(provider, group); });
	}

	/** Resume Session by ID…: switches to workspace `id` (the open one when null) and prompts for a conversation GUID. */
	public function resumeById(id:Null<String>, group:String):Void {
		syncState();
		var workspace = id == null ? model.openWorkspace : id, act = actions;
		if (workspace == null || act == null || model.isWorkspaceArchived(workspace)) return;
		goThere(workspace, function() { reveal(workspace); act.resumeSessionById(group); });
	}

	/** New Chat With…: every provider, default first, each opening its chat in the workspace. */
	function chatItems(id:String, group:String):Array<MenuItem> {
		var items:Array<MenuItem> = [];
		for (provider in WorkbenchActions.orderedProviders(defaultProvider())) {
			var chosen = provider;
			items.push(new MenuItem("new-chat-" + chosen, WorkbenchActions.providerLabel(chosen), function() makeChat(id, group, chosen)));
		}
		return items;
	}

	/** New Agent Session With…: the other providers, then Change Folder… for the default one; each goes to the workspace. */
	function providerItems(id:String, group:String, provider:String):Array<MenuItem> {
		var items:Array<MenuItem> = [];
		for (other in WorkbenchActions.PROVIDERS) if (other != provider) {
			var chosen = other;
			items.push(new MenuItem("new-agent-" + chosen, WorkbenchActions.providerLabel(chosen), function() make(id, group, false, chosen)));
		}
		var choose = chooseSessionFolder;
		if (choose != null)
			items.push(new MenuItem("new-agent-folder", "Change Folder…", function() goThere(id, function() { reveal(id); choose(provider, group); }), true, null, true));
		return items;
	}

	/**
		The menu of a group, session or terminal drawn from a copy of its workspace's catalog, before the workspace's link
		has read its lists (an idle workspace's row, say): the same actions as a live row's, each run on the row once the
		lists are in (`runItem`); creating and Open in New Window need no row.
	**/
	function snapshotMenu(row:WorkbenchRowKey, key:String, event:UiEvent):Void {
		var act = actions, entry = model.workspaces.get(row.workspace);
		if (act == null || entry == null) return;
		var agents = row.kind == WorkbenchRowKind.Agent, id = row.workspace;
		var rows = model.rows(id);
		var archived = rows != null && rows.isArchived(key);
		var deferred = function(item:String, label:String, separator:Bool = false)
			return new MenuItem(item, label, function() inWorkspace(id, function(_) runItem(key, item, label), agents), true, null, separator);
		var items:Array<MenuItem> = switch row.kind {
			case WorkbenchRowKind.Group:
				var inherited = rows != null && rows.isGroupInheritedArchived(row.id);
				var made = archived ? [] : createItems(id, row.id, event);
				made.push(deferred("rename-group", "Rename Group", !archived));
				if (!archived) {
					made.push(deferred("group-directory", "Change Working Directory…"));
					made.push(deferred("group-parent", "Move to Group…", true));
					made.push(deferred("group-order", "Change Sort Order…"));
					var group = row.id;
					if (act.manages()) made.push(new MenuItem("group-new-window", "Open in New Window", function() act.openInNewWindow(entry, group), true, null, true));
				}
				if (inherited) made.push(new MenuItem("group-archived-inherited", "Archived with group", null, false, null, true));
				else if (archived) made.push(deferred("group-unarchive", "Unarchive Group", true));
				else made.push(deferred("group-archive", "Archive Group", true));
				made.push(deferred("group-remove", "Remove Group", true));
				made;
			case WorkbenchRowKind.Agent:
				var parentGroup = rows == null ? null : rows.itemGroup(WorkbenchRowKind.Agent, row.id);
				var groupInherited = rows != null && rows.isItemInheritedArchived(parentGroup);
				var inherited = rows != null && rows.isItemInheritedArchivedKey(key);
				var hasParent = rows != null && rows.hasLiveItemParent(key);
				var list:Array<MenuItem> = [];
				if (!archived) list.push(new MenuItem("open-codex", "Open agent session", function() openRow(key)));
				if (!archived && !model.isWorkspaceArchived(id)) {
					var target:ChildParentTarget = {workspaceId: id, group: parentGroup != null ? parentGroup : WorkspaceProtocol.ROOT_GROUP,
						parentRef: workspace.service.SessionLineage.agentRef(row.id), directory: null, rowKey: key};
					for (ci in childCreateItems(target, event, list.length > 0)) list.push(ci);
				}
				list.push(deferred("rename-agent", "Rename session…", !archived && list.length > 0));
				if (!archived && !hasParent) list.push(deferred("move-agent", "Move to Group…"));
				list.push(deferred("copy-session-guid", "Copy Session Guid", list.length > 0));
				if (inherited) list.push(new MenuItem("agent-archived-inherited", groupInherited ? "Archived with group" : "Archived with parent", null, false, null, true));
				else if (archived) list.push(deferred("unarchive-agent", "Unarchive Session", true));
				else list.push(deferred("archive-agent", "Archive Session", true));
				list.push(deferred("delete-codex-leaf", "Remove from Workbench", true));
				list;
			case WorkbenchRowKind.Terminal:
				var parentGroup = rows == null ? null : rows.itemGroup(WorkbenchRowKind.Terminal, row.id);
				var groupInherited = rows != null && rows.isItemInheritedArchived(parentGroup);
				var inherited = rows != null && rows.isItemInheritedArchivedKey(key);
				var hasParent = rows != null && rows.hasLiveItemParent(key);
				var list:Array<MenuItem> = [];
				if (!archived) list.push(deferred("terminal-open", "Open Terminal"));
				if (!archived && !model.isWorkspaceArchived(id)) {
					var target:ChildParentTarget = {workspaceId: id, group: parentGroup != null ? parentGroup : WorkspaceProtocol.ROOT_GROUP,
						parentRef: workspace.service.SessionLineage.terminalRef(row.id), directory: null, rowKey: key};
					for (ci in childCreateItems(target, event, list.length > 0)) list.push(ci);
				}
				list.push(deferred("terminal-rename", "Rename Terminal…", !archived && list.length > 0));
				if (!archived && !hasParent) list.push(deferred("terminal-group", "Move to Group…"));
				if (rows != null && rows.isAgentTerminal(key)) list.push(deferred("terminal-copy-guid", "Copy Session Guid", list.length > 0));
				if (inherited) list.push(new MenuItem("terminal-archived-inherited", groupInherited ? "Archived with group" : "Archived with parent", null, false, null, true));
				else if (archived) list.push(deferred("terminal-unarchive", "Unarchive Terminal", true));
				else list.push(deferred("terminal-archive", "Archive Terminal", true));
				list.push(deferred("terminal-close", "Close Terminal", true));
				list;
		};
		showMenu(items, event, function() return model.workspaces.exists(id));
	}

	/** Runs menu item `item` of row `key`, as its live menu offers it now; says so when it cannot. */
	function runItem(key:String, item:String, label:String):Void {
		var row = WorkbenchRowKey.parse(key);
		if (row != null && liveRows(row.workspace) != null)
			for (candidate in rowItems(row.workspace, groupFor(key), key, null)) if (candidate.key == item) {
				if (candidate.enabled && candidate.onSelect != null) { candidate.onSelect.call(); requestFrame(); return; }
				break;
			}
		reportError(label + " is not available for that row now");
	}

	/** Asked on every hover, so it only answers. */
	function canDragNode(key:String):Bool
		return canDragRow(key);

	function canDragWorkspace(key:String):Bool {
		var id = WorkbenchRowKey.workspaceId(key);
		if (id == null || draft != null || agentDraft != null || pending) return false;
		var act = actions;
		return act != null && act.manages() && !act.busy() && !model.isWorkspaceArchived(id);
	}

	function canDragRow(key:String):Bool {
		if (canDragWorkspace(key)) return true;
		var row = WorkbenchRowKey.parse(key);
		if (row == null || draft != null || agentDraft != null || pending || model.isWorkspaceArchived(row.workspace)) return false;
		var rows = liveRows(row.workspace), known = clientOf(row.workspace);
		if (rows == null || known == null || known.terminalCatalogBusy() || rows.isArchived(key)) return false;
		return switch row.kind {
			case WorkbenchRowKind.Group: known.canEditGroups() && rows.groups.exists(row.id);
			case WorkbenchRowKind.Terminal: known.canControlTerminals() && rows.terminals.exists(row.id);
			case WorkbenchRowKind.Agent: known.agentService().canControlAgents() && !known.agentService().agentBusy() && rows.agents.exists(row.id);
		};
	}

	/** Whether the pointer is over the middle of `target` now; only that moves a row into it, the edges place it between rows. */
	function canDropNode(source:String, target:String):Bool {
		if (WorkbenchRowKey.isWorkspaceRow(source)) return false;
		return rowZone(target) == WorkbenchDropZone.Into && canMoveInto(source, target);
	}

	/** Whether `source` may move into `target` (of the same workspace) by the live catalog, permissions and mutation state; says nothing of the pointer. */
	function canMoveInto(source:String, target:String):Bool {
		var row = WorkbenchRowKey.parse(source);
		if (row == null || model.workspaceOfRow(target) != row.workspace || !canDragRow(source)) return false;
		var known = clientOf(row.workspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || catalog == null) return false;
		return WorkbenchDropRules.canDrop(source, target, catalog, known.agentService().agents(), workspaceRow(row.workspace));
	}

	/** Where the pointer is on `key`'s row; onto it when the row or the pointer is not known. */
	function rowZone(key:String):WorkbenchDropZone {
		var row = WorkbenchRowKey.parse(key), centre = model.centreOf(key);
		if (row == null || centre == null) return WorkbenchDropZone.Into;
		return WorkbenchDropRules.zone(pointerY - centre, WorkbenchSessionLabel.ROW_HEIGHT, row.kind == WorkbenchRowKind.Group);
	}

	function dropNode(source:String, target:String):Void {
		var keys = treeController.isSelected(source) ? outermost(WorkbenchTreeSafe.selectedKeys(treeController)).filter(function(key) return key != target) : [source];
		var movable = keys.filter(function(key) return canDropNode(key, target));
		reportSkipped(keys.length - movable.length);
		if (movable.length > 0) startBatch(movable, BatchOp.Move(target));
		WorkbenchTreeSafe.setExpanded(treeController, target, true);
		requestFrame();
	}

	/** Moves `rowKey` (and its non-archived dispatched descendants) into `destGroup` using the panel's batch queue. */
	public function moveRowToGroup(rowKey:String, destGroup:String):Bool {
		if (batchKeys.length > 0 || batchPlan.length > 0) return false;
		var row = WorkbenchRowKey.parse(rowKey);
		if (row == null) return false;
		var target = WorkspaceProtocol.isRoot(destGroup) ? workspaceRow(row.workspace) : WorkbenchRowKey.group(row.workspace, destGroup);
		if (!canMoveInto(rowKey, target)) return false;
		startBatch([rowKey], BatchOp.Move(target));
		requestFrame();
		return true;
	}

	/** Rows of a multi-row drop that could not go there stay where they are, and the user is told. */
	function reportSkipped(count:Int):Void {
		if (count > 0) reportError(plural(count, "selected row") + " could not be moved there and " + (count == 1 ? "was" : "were") + " left in place");
	}

	/** The rows a drag started on `source` carries: the selection when it is selected, else the row alone. */
	function dragKeys(source:String):Array<String>
		return treeController.isSelected(source) ? outermost(WorkbenchTreeSafe.selectedKeys(treeController)) : [source];

	/** Cheaply resolves where dragging workspace row `source` to height `y` would land, or null if unchanged. */
	function workspaceDropAt(source:String, y:Float):Null<WorkspaceDrop> {
		var sourceId = WorkbenchRowKey.workspaceId(source);
		if (sourceId == null || draft != null || agentDraft != null || pending) return null;
		var act = actions;
		if (act == null || !act.manages() || act.busy() || model.isWorkspaceArchived(sourceId)) return null;
		var view = model.machine, state = view == null ? null : view.machine;
		if (state == null) return null;
		var hit = model.rowAt(y);
		var targetId:Null<String> = null;
		var after = false;
		var hitWs = hit == null ? null : WorkbenchRowKey.workspaceId(hit.key);
		if (hit != null && hitWs != null && !model.isWorkspaceArchived(hitWs)) {
			targetId = hitWs;
			after = WorkbenchDropRules.zone(y - hit.centre, WorkbenchSessionLabel.ROW_HEIGHT, false) == WorkbenchDropZone.After;
		} else if (hit != null && hitWs == null) {
			// Dragging a workspace over an expanded workspace's children or note targets the boundary after that workspace.
			var owner = model.workspaceOfRow(hit.key);
			if (owner != null && !model.isWorkspaceArchived(owner)) {
				targetId = owner;
				after = true;
			}
		}
		if (targetId == null) {
			// Dragging past the bottom of the last active workspace (over New Workspace…, archived workspaces, or empty space) appends to the end.
			targetId = model.lastActiveWorkspaceAfterY(y);
			if (targetId == null) return null;
			after = true;
		}
		if (WorkbenchOrder.isWorkspaceReorderNoOp(state.workspaces, sourceId, targetId, after)) return null;
		workspaceDropScratch.targetId = targetId;
		workspaceDropScratch.insertAfter = after;
		return workspaceDropScratch;
	}

	/** Where a drop at height `y` would put the dragged rows between siblings, or null for a position that places nothing. */
	function placementAt(source:String, y:Float):Null<Placement> {
		var from = WorkbenchRowKey.parse(source), hit = model.rowAt(y);
		if (from == null || hit == null || !canDragRow(source)) return null;
		var known = clientOf(from.workspace), rows = liveRows(from.workspace), catalog = known == null ? null : known.terminalCatalog();
		var row = WorkbenchRowKey.parse(hit.key);
		if (known == null || rows == null || catalog == null || !known.canReorder() || row == null || row.workspace != from.workspace) return null;
		var zone = WorkbenchDropRules.zone(y - hit.centre, WorkbenchSessionLabel.ROW_HEIGHT, row.kind == WorkbenchRowKind.Group);
		if (zone == WorkbenchDropZone.Into) return null;
		var anchor = hit.key, after = zone == WorkbenchDropZone.After;
		if (after && row.kind == WorkbenchRowKind.Group && WorkbenchTreeSafe.isExpanded(treeController, hit.key)) {
			// The lower edge of an open group is the upper edge of its first active row.
			var inside = rows.siblings(row.id);
			for (child in inside) if (!rows.isArchived(child)) { anchor = child; after = false; break; }
		}
		return WorkbenchOrder.plan(rows, catalog, known.agentService().agents(), dragKeys(source), anchor, after, canWriteRow);
	}

	/** Whether the row's client can write `key`'s group or position now; a write it cannot make is dropped silently by the client. */
	function canWriteRow(key:String):Bool {
		var row = WorkbenchRowKey.parse(key);
		if (row == null) return false;
		var known = clientOf(row.workspace), rows = liveRows(row.workspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || rows == null || catalog == null || rows.isArchived(key)) return false;
		return switch row.kind {
			case WorkbenchRowKind.Group: known.canEditGroups() && rows.groups.exists(row.id);
			case WorkbenchRowKind.Terminal:
				var terminal = rows.terminals.get(row.id);
				known.canControlTerminals() && terminal != null && terminal.workspaceRoot == catalog.workspaceRoot;
			case WorkbenchRowKind.Agent:
				var service = known.agentService(), agents = service.agents();
				service.canControlAgents() && agents != null && agents.canMove == true && agents.instance == catalog.instance
					&& agents.root == catalog.workspaceRoot && rows.agents.exists(row.id);
		};
	}

	/** Alt+Up and Alt+Down move the selected row one place among its siblings. */
	function nudge(delta:Int):Bool {
		var key = treeController.selectedKey;
		if (key == null || WorkbenchTreeSafe.selectedKeys(treeController).length != 1) return false;
		var wsId = WorkbenchRowKey.workspaceId(key);
		if (wsId != null) {
			if (!canDragWorkspace(key)) return false;
			var view = model.machine, state = view == null ? null : view.machine, act = actions;
			if (state == null || act == null) return false;
			var fullIds = WorkbenchOrder.nudgeWorkspaceOrder(state.workspaces, wsId, delta);
			if (fullIds == null) return false;
			act.reorderWorkspaces(fullIds);
			return true;
		}
		var row = WorkbenchRowKey.parse(key);
		if (row == null || !canDragRow(key)) return false;
		var known = clientOf(row.workspace), rows = liveRows(row.workspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || rows == null || catalog == null || !known.canReorder() || !batchIdle()) return false;
		var group = rows.groupOfRow(key);
		if (group == null) return false;
		var siblings = rows.siblingsOf(key), at = siblings.indexOf(key), to = at + delta;
		if (at < 0 || to < 0 || to >= siblings.length) return false;
		var plan = WorkbenchOrder.plan(rows, catalog, known.agentService().agents(), [key], siblings[to], delta > 0, canWriteRow);
		if (plan == null) return false;
		if (plan.refusal != null) { reportError(plan.refusal); return true; }
		startPlan(row.workspace, plan.steps);
		return true;
	}

	function startPlan(workspace:String, steps:Array<PlaceStep>):Void {
		var known = clientOf(workspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || catalog == null || steps.length == 0 || batchKeys.length > 0 || batchPlan.length > 0) return;
		var expanded = steps.copy();
		var rows = model.rows(workspace);
		if (rows != null) {
			var planned:Map<String, Bool> = [for (s in expanded) s.key => true];
			for (step in steps) {
				var row = WorkbenchRowKey.parse(step.key);
				if (row == null || row.kind == WorkbenchRowKind.Group) continue;
				if (rows.groupOfRow(step.key) == step.group) continue;
				appendDescendantGroupSteps(rows, step.key, step.group, planned, expanded);
			}
		}
		batchWorkspace = workspace; batchPlan = expanded; batchOwner = catalog.instance;
		batchTerminalError = known.terminalCatalogError(); batchAgentError = known.agentService().agentError();
		runBatch();
	}

	/** Keeps nested non-archived children's stored `group` aligned when their parent session/terminal moves to another group. */
	static function appendDescendantGroupSteps(rows:WorkbenchRows, parentKey:String, destGroup:String, planned:Map<String, Bool>, out:Array<PlaceStep>):Void {
		for (descKey in rows.descendantsOfRow(parentKey)) {
			if (planned.exists(descKey) || rows.isArchived(descKey)) continue;
			var descRow = WorkbenchRowKey.parse(descKey);
			if (descRow == null || descRow.kind == WorkbenchRowKind.Group) continue;
			if (rows.groupOfRow(descKey) == destGroup) continue;
			planned.set(descKey, true);
			var existingOrder = rows.orderOfRow(descKey);
			out.push({key: descKey, group: destGroup, order: existingOrder != null ? existingOrder : 0});
		}
	}

	/** Writes one step of a placement against the catalogs as they are now. */
	function placeNode(known:WorkspaceWorkbenchClient, step:PlaceStep):Void {
		var catalog = known.terminalCatalog(), row = WorkbenchRowKey.parse(step.key);
		if (catalog == null || row == null) return;
		var id = row.id;
		switch row.kind {
			case WorkbenchRowKind.Group:
				for (group in catalog.groups) if (group.id == id)
					known.changeGroup(catalog.instance, group, group.name, WorkspaceProtocol.parentFor(step.group), group.cwd, step.order, false);
			case WorkbenchRowKind.Terminal:
				for (terminal in catalog.terminals) if (terminal.id == id) known.renameTerminal(terminal, terminal.name, step.group, step.order);
			case WorkbenchRowKind.Agent:
				var agents = known.agentService().agents();
				if (agents == null) return;
				for (agent in agents.records) if (agent.id == id)
					known.agentService().agentAction(id, "move", step.group, agent.group, null, null, null, null, null, step.order);
		}
	}

	/** The pointer moved with a row held: show where it would land between rows. */
	function dragMovedTo(y:Float):Void {
		var source = dragSource;
		if (source == null) return;
		if (WorkbenchRowKey.isWorkspaceRow(source)) {
			var sourceId = WorkbenchRowKey.workspaceId(source);
			var drop = workspaceDropAt(source, y);
			var changed = drop == null || sourceId == null ? model.setInsertion(null)
				: model.setWorkspaceInsertion(sourceId, drop.targetId, drop.insertAfter);
			if (changed) requestFrame();
			return;
		}
		var placement = placementAt(source, y);
		var changed = placement == null || placement.refusal != null
			? model.setInsertion(null) : model.setInsertion(placement.anchor, placement.after);
		if (changed) requestFrame();
	}

	static function overPanel(node:ViewRoot, x:Float, y:Float):Bool {
		var bounds = node.globalBounds();
		return x >= bounds.x && x <= bounds.x + bounds.width && y >= bounds.y && y <= bounds.y + bounds.height;
	}

	function endDrag():Void {
		dragSource = null; dragMoved = false;
		model.setInsertion(null);
	}

	function moveNode(source:String, target:String):Void {
		// The zone was decided once at release; a batch step rechecks only the live catalog, permissions and mutation state.
		if (!canMoveInto(source, target)) return;
		var row = WorkbenchRowKey.parse(source);
		if (row == null) return;
		var known = clientOf(row.workspace), rows = model.rows(row.workspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || rows == null || catalog == null) return;
		// A group id, or the workspace root for its workspace's row.
		var into = WorkbenchDropRules.destination(target, workspaceRow(row.workspace));
		if (into == null) return;
		var id = row.id, parent = WorkspaceProtocol.parentFor(into);
		switch row.kind {
			case WorkbenchRowKind.Group:
				for (group in catalog.groups) if (group.id == id)
					known.changeGroup(catalog.instance, group, group.name, parent, group.cwd, rows.nextOrder(parent), false);
			case WorkbenchRowKind.Terminal:
				for (terminal in catalog.terminals) if (terminal.id == id) {
					known.renameTerminal(terminal, terminal.name, into, rows.nextOrder(parent));
					if (terminal.group != into) {
						var planned:Map<String, Bool> = [for (s in batchPlan) s.key => true];
						appendDescendantGroupSteps(rows, source, into, planned, batchPlan);
					}
				}
			case WorkbenchRowKind.Agent:
				var agents = known.agentService().agents();
				if (agents == null) return;
				for (agent in agents.records) if (agent.id == id) {
					known.agentService().agentAction(id, "move", into, agent.group, null, null, null, null, null, rows.nextOrder(parent));
					if (agent.group != into) {
						var planned:Map<String, Bool> = [for (s in batchPlan) s.key => true];
						appendDescendantGroupSteps(rows, source, into, planned, batchPlan);
					}
				}
		}
	}

	/** A moved group or parent session/terminal carries its contents, so selected descendants stay where they are. */
	function outermost(keys:Array<String>):Array<String> {
		var selected = [for (key in keys) key => true];
		return keys.filter(function(key) {
			var row = WorkbenchRowKey.parse(key), rows = model.rowsOf(key);
			if (row == null || rows == null) return true;
			var visited:Map<String, Bool> = [];
			var parentKey = rows.parentOfRow(key);
			while (parentKey != null && !visited.exists(parentKey)) {
				if (selected.exists(parentKey)) return false;
				visited.set(parentKey, true);
				parentKey = rows.parentOfRow(parentKey);
			}
			return true;
		});
	}

	/** Selected terminals and agent sessions that can be closed or removed now, of the workspace of the first such row. */
	function removableKeys(keys:Array<String>):Array<String> {
		var workspace:Null<String> = null;
		return keys.filter(function(key) {
			var row = WorkbenchRowKey.parse(key);
			if (row == null || (workspace != null && row.workspace != workspace)) return false;
			var known = clientOf(row.workspace), rows = liveRows(row.workspace);
			if (known == null || rows == null) return false;
			var removable = switch row.kind {
				case WorkbenchRowKind.Terminal: closeTerminal != null && known.canControlTerminals() && rows.terminals.exists(row.id);
				case WorkbenchRowKind.Agent: known.agentService().canControlAgents() && agentCanBeRemoved(rows.agents.get(row.id));
				case WorkbenchRowKind.Group: false;
			};
			if (removable) workspace = row.workspace;
			return removable;
		});
	}

	function removeNode(key:String):Void {
		var row = WorkbenchRowKey.parse(key);
		if (row == null || row.kind == WorkbenchRowKind.Group) return;
		if (row.kind == WorkbenchRowKind.Agent) { removeAgent(key, false); return; }
		var known = clientOf(row.workspace), catalog = known == null ? null : known.terminalCatalog(), close = closeTerminal;
		if (known == null || catalog == null || close == null) return;
		for (terminal in catalog.terminals) if (terminal.id == row.id) { close(known, terminal); return; }
	}

	/** Selected groups, terminals and agent sessions eligible to archive (`archive=true`) or unarchive (`archive=false`). */
	function archivableKeys(keys:Array<String>, archive:Bool):Array<String> {
		var workspace:Null<String> = null;
		var eligible = keys.filter(function(key) {
			var row = WorkbenchRowKey.parse(key);
			if (row == null || (workspace != null && row.workspace != workspace)) return false;
			var known = clientOf(row.workspace), rows = liveRows(row.workspace);
			if (known == null || rows == null || !known.canArchive()) return false;
			var ok = switch row.kind {
				case WorkbenchRowKind.Group:
					var g = rows.groups.get(row.id);
					g != null && known.canEditGroups() && (archive ? !rows.isArchived(key) : g.archived == true && !rows.isGroupInheritedArchived(row.id));
				case WorkbenchRowKind.Terminal:
					var t = rows.terminals.get(row.id);
					t != null && known.canControlTerminals() && (archive ? !rows.isArchived(key) : t.archived == true && !rows.isItemInheritedArchivedKey(key));
				case WorkbenchRowKind.Agent:
					var a = rows.agents.get(row.id);
					a != null && known.agentService().canControlAgents() && (archive ? !rows.isArchived(key) : a.archived == true && !rows.isItemInheritedArchivedKey(key));
			};
			if (ok) workspace = row.workspace;
			return ok;
		});
		return archive ? outermost(eligible) : eligible;
	}

	function archiveNode(key:String, archived:Bool):Void {
		var row = WorkbenchRowKey.parse(key);
		if (row == null) return;
		var known = clientOf(row.workspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || catalog == null || !known.canArchive()) return;
		switch row.kind {
			case WorkbenchRowKind.Group:
				if (!known.canEditGroups()) return;
				for (group in catalog.groups) if (group.id == row.id) {
					known.changeGroup(catalog.instance, group, group.name, group.parent, group.cwd, WorkspaceProtocol.order(group.order), false, null, archived);
					if (archived && onGroupArchived != null) onGroupArchived(known, group.id);
					return;
				}
			case WorkbenchRowKind.Terminal:
				if (!known.canControlTerminals()) return;
				for (terminal in catalog.terminals) if (terminal.id == row.id) {
					known.renameTerminal(terminal, terminal.name, terminal.group, null, archived);
					if (archived) {
						if (onItemArchived != null) onItemArchived(known, workspace.service.SessionLineage.terminalRef(terminal.id));
						else if (onTerminalArchived != null) onTerminalArchived(terminal);
					}
					return;
				}
			case WorkbenchRowKind.Agent:
				var service = known.agentService(), agents = service.agents();
				if (agents == null || !service.canControlAgents()) return;
				for (agent in agents.records) if (agent.id == row.id) {
					service.agentAction(row.id, archived ? "archive" : "unarchive", "", null, null, null, function() {
						if (archived) {
							if (onItemArchived != null) onItemArchived(known, workspace.service.SessionLineage.agentRef(row.id));
							else closeAgentTab(row.id, agent.workspaceRoot);
						}
						requestFrame();
					});
					return;
				}
		}
	}

	/** Whether no selection action runs and the batch's workspace (the open one when none ran) is not busy. */
	function batchIdle():Bool {
		var known = clientOf(batchKeys.length > 0 || batchPlan.length > 0 ? batchWorkspace : model.openWorkspace);
		return batchKeys.length == 0 && batchPlan.length == 0 && (known == null || !known.terminalCatalogBusy() && !known.agentService().agentBusy());
	}

	/** Runs a batch of remove, move or archive/unarchive steps in one workspace, each against the catalog current at its turn. */
	function startBatch(keys:Array<String>, op:BatchOp):Void {
		var workspace = keys.length == 0 ? null : model.workspaceOfRow(keys[0]);
		var known = clientOf(workspace), catalog = known == null ? null : known.terminalCatalog();
		if (workspace == null || known == null || catalog == null || batchKeys.length > 0 || batchPlan.length > 0) return;
		batchWorkspace = workspace; batchKeys = keys.copy(); batchOp = op; batchOwner = catalog.instance;
		batchTerminalError = known.terminalCatalogError(); batchAgentError = known.agentService().agentError();
		runBatch();
	}

	function runBatch():Void {
		if (batchKeys.length == 0 && batchPlan.length == 0) return;
		var known = clientOf(batchWorkspace), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || catalog == null || catalog.instance != batchOwner) { batchKeys = []; batchPlan = []; return; }
		var service = known.agentService();
		if (known.terminalCatalogBusy() || service.agentBusy()) return;
		// A failed step stops the rest; the panel already reports its error.
		var terminalError = known.terminalCatalogError(), agentError = service.agentError();
		if ((terminalError != null && terminalError != batchTerminalError) || (agentError != null && agentError != batchAgentError)) {
			batchKeys = []; batchPlan = []; return;
		}
		batchTerminalError = terminalError; batchAgentError = agentError;
		if (batchPlan.length > 0) {
			placeNode(known, batchPlan.shift() ?? throw "No placement step");
			requestFrame();
			return;
		}
		var key = batchKeys.shift() ?? throw "No selected row";
		switch batchOp {
			case Remove: removeNode(key);
			case Move(target): moveNode(key, target);
			case Archive(archived): archiveNode(key, archived);
		}
		requestFrame();
	}

	static function plural(count:Int, noun:String):String return count + " " + noun + (count == 1 ? "" : "s");

	/** Closing treats every row alike: terminals stop and are forgotten, sessions leave Workbench. */
	static function closeSelectionLabel(keys:Array<String>, removable:Array<String>):String {
		var terminals = removable.filter(function(key) return WorkbenchRowKey.isKind(key, WorkbenchRowKind.Terminal)).length;
		var noun = terminals == removable.length ? "Terminal" : terminals == 0 ? "Session" : "Item";
		var busy = keys.filter(function(key) return WorkbenchRowKey.isKind(key, WorkbenchRowKind.Agent)).length
			- (removable.length - terminals);
		return "Close " + plural(removable.length, noun) + (busy > 0 ? ' ($busy busy)' : "");
	}

	function selectionMenu(keys:Array<String>, event:UiEvent):Void {
		var toArchive = archivableKeys(keys, true);
		var toUnarchive = archivableKeys(keys, false);
		var removable = removableKeys(keys);
		var sampleKey = toArchive.length > 0 ? toArchive[0] : toUnarchive.length > 0 ? toUnarchive[0] : removable.length > 0 ? removable[0] : null;
		var known = clientOf(sampleKey == null ? null : model.workspaceOfRow(sampleKey));
		var catalog = known == null ? null : known.terminalCatalog();
		var owner = catalog == null ? "" : catalog.instance;
		var items = [new MenuItem("selection-count", keys.length + " items selected", null, false)];
		if (toArchive.length > 0)
			items.push(new MenuItem("archive-selection", "Archive " + plural(toArchive.length, "Item"), function() startBatch(toArchive, BatchOp.Archive(true)), batchIdle(), null, true));
		if (toUnarchive.length > 0)
			items.push(new MenuItem("unarchive-selection", "Unarchive " + plural(toUnarchive.length, "Item"), function() startBatch(toUnarchive, BatchOp.Archive(false)), batchIdle(), null, toArchive.length == 0));
		if (removable.length > 0)
			items.push(new MenuItem("close-selection", closeSelectionLabel(keys, removable), function() startBatch(removable, BatchOp.Remove), batchIdle(), null, true));
		showMenu(items, event, function() {
			var current = known == null ? null : known.terminalCatalog();
			return known == null || current != null && current.instance == owner;
		});
	}

	function reportError(message:String):Void {
		var handler = onError;
		if (handler != null) handler(message);
	}

	function copyGuid(guid:Null<String>):Void {
		if (guid == null) return;
		var handler = copySessionGuid;
		if (handler != null) { handler(guid); return; }
		var act = actions;
		if (act != null) act.copySessionGuid(guid);
	}

	/** The selected row's group, when it belongs to the workspace the window shows. */
	public function selectedGroupId():Null<String> {
		var key = treeController.selectedKey, group = groupFor(key);
		return group == null || model.workspaceOfRow(key) != model.openWorkspace ? null : group.id;
	}

	/** A row's group: a group row's own, a session's or terminal's; null for the workspace root or no row. */
	function groupFor(key:Null<String>):Null<WorkspaceGroup>
		return WorkbenchRowKey.groupOf(model, key);

	/**
		Where New terminal and New Codex create: the selected group, or the group of the selected session or terminal;
		otherwise (nothing selected, a root item, a workspace row) the workspace root.
	**/
	function createTarget(key:Null<String>):String {
		var group = groupFor(key);
		return group == null ? WorkspaceProtocol.ROOT_GROUP : group.id;
	}

	function agentCanBeRemoved(agent:Null<WorkspaceAgentProtocol.AgentRecord>):Bool {
		if (agent == null) return false;
		return agent.state != "creating" && agent.state != "reconnecting"
			&& agent.state != "working" && agent.state != "needs-attention";
	}

	/** The menu of a row of workspace `id` (or of the panel's background, with no `key`), whose link has read its lists. */
	function menu(id:Null<String>, group:Null<WorkspaceGroup>, event:UiEvent, ?key:String, ?overflow:Array<MenuItem>):Void {
		if (key != null && treeController.isSelected(key)) {
			var selection = WorkbenchTreeSafe.selectedKeys(treeController);
			if (selection.length > 1) { selectionMenu(selection, event); return; }
		}
		var known = clientOf(id);
		if (id == null || known == null) return;
		var catalog = known.terminalCatalog();
		var owner = catalog == null ? "" : catalog.instance;
		var valid = function() {
			var current = known.terminalCatalog();
			if (current == null || current.instance != owner) return false;
			if (group == null) return true;
			for (candidate in current.groups) if (candidate.id == group.id) return candidate.revision == group.revision;
			return false;
		};
		var terminalId = WorkbenchRowKey.idOf(key, WorkbenchRowKind.Terminal), rows = model.rows(id);
		var terminal = terminalId == null || rows == null ? null : rows.terminals.get(terminalId);
		if (terminal != null) {
			var shown = terminal;
			valid = function() {
				var current = known.terminalCatalog();
				if (current == null || current.instance != owner) return false;
				for (candidate in current.terminals) if (candidate.id == shown.id)
					return candidate.instance == shown.instance && haxe.Int64.compare(candidate.revision, shown.revision) == 0;
				return false;
			};
		}
		var items = rowItems(id, group, key, event, overflow);
		if (items.length > 0) showMenu(items, event, valid);
	}

	/**
		The menu items of row `key` of workspace `id` (null for the panel's background), in `group`: a terminal's, a
		session's, or a group's and the workspace root's. Its workspace's link has read its lists.
	**/
	function rowItems(id:String, group:Null<WorkspaceGroup>, key:Null<String>, event:Null<UiEvent>, ?overflow:Array<MenuItem>):Array<MenuItem> {
		var known = clientOf(id), rows = model.rows(id);
		if (known == null || rows == null) return [];
		var catalog = known.terminalCatalog();
		var editable = known.canEditGroups() && !known.terminalCatalogBusy();
		var cwd = group == null ? null : model.directory(id, group);
		var items:Array<MenuItem> = [];
		var terminalId = WorkbenchRowKey.idOf(key, WorkbenchRowKind.Terminal);
		if (terminalId != null && key != null) {
			var terminal = rows.terminals.get(terminalId);
			if (terminal == null) return [];
			var list = terminalActions(known, terminal);
			if (!rows.isArchived(key) && !model.isWorkspaceArchived(id)) {
				var target:ChildParentTarget = {workspaceId: id, group: terminal.group,
					parentRef: workspace.service.SessionLineage.terminalRef(terminal.id), directory: terminal.cwd, rowKey: key};
				insertChildMenuItems(list, "terminal-open", childCreateItems(target, event, true));
			}
			return list;
		}
		var agentId = WorkbenchRowKey.idOf(key, WorkbenchRowKind.Agent);
		if (agentId != null && key != null) {
			var agent = rows.agents.get(agentId), row = key;
			if (agent == null) return [];
			var service = known.agentService();
			var archived = rows.isArchived(row);
			var groupInherited = rows.isItemInheritedArchived(agent.group);
			var inherited = rows.isItemInheritedArchivedKey(row);
			var hasParent = rows.hasLiveItemParent(row);
			if (!archived) items.push(new MenuItem("open-codex", "Open agent session", function() openRow(row)));
			if (!archived && !model.isWorkspaceArchived(id)) {
				var target:ChildParentTarget = {workspaceId: id, group: agent.group,
					parentRef: workspace.service.SessionLineage.agentRef(agent.id), directory: agent.cwd, rowKey: row};
				for (ci in childCreateItems(target, event, items.length > 0)) items.push(ci);
			}
			var nativeName = canRenameNative(known, agent.id);
			var canRename = service.canControlAgents() && !service.agentBusy() && !pending && !agentPending;
			items.push(new MenuItem("rename-agent", nativeName ? "Rename session…" : "Rename in Workbench…",
				function() beginAgentRename(row, nativeName), canRename, "F2", !archived && items.length > 0));
			if (nativeName) items.push(new MenuItem("rename-agent-label", "Rename in Workbench…",
				function() beginAgentRename(row, false), canRename));
			var move = moveAgent;
			if (!archived && !hasParent && move != null && service.canControlAgents())
				items.push(new MenuItem("move-agent", "Move to Group…", function() { move(known, agent); }, !service.agentBusy()));
			var guid = workspace.client.SessionGuid.fromAgent(agent);
			items.push(new MenuItem("copy-session-guid", "Copy Session Guid", function() copyGuid(guid), guid != null, null, items.length > 0));
			if (service.canControlAgents() && known.canArchive()) {
				if (inherited) items.push(new MenuItem("agent-archived-inherited", groupInherited ? "Archived with group" : "Archived with parent", null, false, null, true));
				else if (archived) items.push(new MenuItem("unarchive-agent", "Unarchive Session", function() archiveNode(row, false), !service.agentBusy(), null, true));
				else items.push(new MenuItem("archive-agent", "Archive Session", function() archiveNode(row, true), !service.agentBusy(), null, true));
			}
			if (service.canControlAgents() && agentCanBeRemoved(agent))
				items.push(new MenuItem("delete-codex-leaf", "Remove from Workbench", function() removeAgent(row), !service.agentBusy(), null, true));
			return items;
		}
		var groupArchived = group != null && rows.isGroupArchived(group.id);
		var groupInherited = group != null && rows.isGroupInheritedArchived(group.id);
		// Without a group (no row selected), they create at the workspace root. Archived workspaces and groups cannot create items.
		if (!groupArchived && !model.isWorkspaceArchived(id))
			for (item in createItems(id, group == null ? WorkspaceProtocol.ROOT_GROUP : group.id, event)) items.push(item);
		if (known.canEditGroups()) {
			if (group != null) {
				items.push(new MenuItem("rename-group", "Rename Group", function() beginGroup(id, group, false), editable && !pending, null, !groupArchived));
				if (!groupArchived) {
					items.push(new MenuItem("group-directory", "Change Working Directory…", function() edit(known, group, "directory"), editable));
					if (GroupContextActions.canInherit(group))
						items.push(new MenuItem("group-inherit", "Use Inherited Working Directory", function() edit(known, group, "inherit"), editable));
					var moveSeparator = true;
					if (catalog != null && GroupContextActions.canMove(group, catalog.groups)) {
						items.push(new MenuItem("group-parent", "Move to Group…", function() edit(known, group, "parent"), editable, null, true));
						moveSeparator = false;
					}
					items.push(new MenuItem("group-order", "Change Sort Order…", function() edit(known, group, "order"), editable, null, moveSeparator));
				}
			}
		}
		if (!groupArchived && cwd != null && group != null)
			items.push(new MenuItem("open-folder", "Open folder", function() openRow(WorkbenchRowKey.group(id, group.id)), true, null, true));
		var owner = model.workspaces.get(id), act = actions;
		if (!groupArchived && group != null && owner != null && act != null)
			items.push(new MenuItem("group-new-window", "Open in New Window", function() act.openInNewWindow(owner, group.id), true));
		if (!groupArchived && group != null && cwd != null && known.agentService().canControlAgents()) {
			var folder = cwd;
			items.push(new MenuItem("attach-codex", "Attach existing Codex thread…", function() attach(known, group, folder)));
		}
		if (group != null && known.canEditGroups() && known.canArchive()) {
			if (groupInherited) items.push(new MenuItem("group-archived-inherited", "Archived with group", null, false, null, true));
			else if (groupArchived) items.push(new MenuItem("group-unarchive", "Unarchive Group", function() edit(known, group, "unarchive"), editable, null, true));
			else items.push(new MenuItem("group-archive", "Archive Group", function() edit(known, group, "archive"), editable, null, true));
		}
		// Shown whenever the service can remove groups; disabled, with the reason, while this one still has contents.
		var removal = group == null ? GroupRemoval.NotPermitted : GroupContextActions.removal(group, known);
		if (group != null && removal != GroupRemoval.NotPermitted)
			items.push(new MenuItem("group-remove", GroupContextActions.removeLabel(removal), function() edit(known, group, "remove"),
				editable && removal == GroupRemoval.Allowed, null, true));
		if (key == null) {
			items.push(new MenuItem("refresh", "Refresh Workbench", function() {
				if (known.canReadTerminals()) known.refreshTerminals(true);
				if (known.agentService().canReadAgents()) known.agentService().refreshAgents();
			}, known.canReadTerminals() || known.agentService().canReadAgents(), null, true));
		}
		if (overflow != null) for (item in overflow) items.push(item);
		return items;
	}

	/** Removes session row `key` from its workspace's Workbench, closing its tab here. */
	function removeAgent(key:String, select:Bool = true):Void {
		var row = WorkbenchRowKey.parse(key);
		if (row == null) return;
		var known = clientOf(row.workspace), rows = liveRows(row.workspace);
		var agent = rows == null ? null : rows.agents.get(row.id);
		if (known == null || agent == null || !agentCanBeRemoved(agent) || !known.agentService().canControlAgents() || known.agentService().agentBusy()) return;
		if (select) WorkbenchTreeSafe.select(treeController, key);
		var group = agent.group, workspace = row.workspace;
		known.agentService().deleteAgent(row.id, function() {
			closeAgentTab(row.id, agent.workspaceRoot);
			var after = model.rows(workspace);
			if (select && after != null && after.groups.exists(group)) WorkbenchTreeSafe.select(treeController, WorkbenchRowKey.group(workspace, group));
			requestFrame();
		});
		requestFrame();
	}

	/** Names a group of workspace `id` in place: a new one (`create`) or a rename. */
	function beginGroup(id:String, group:WorkspaceGroup, create:Bool):Void {
		var known = clientOf(id), catalog = known == null ? null : known.terminalCatalog();
		if (known == null || catalog == null || !known.canEditGroups() || pending || agentPending) return;
		cancelAgentRename();
		draft = group; draftWorkspace = id; creating = create; draftName = group.name;
		draftOwner = catalog.instance; draftError = null;
		inlineEditor = new WorkbenchNameEditor(group.id, draftName, function(value) draftName = value, saveGroup, cancelGroup);
		refreshModel = true;
		revealNode(WorkbenchRowKey.group(id, group.id));
		requestFrame();
	}

	/** Selects row `key` once it is there (a catalog delivery may follow its creation), for a few seconds at most. */
	public function revealNode(key:String):Void {
		pendingReveal = key;
		pendingRevealUntil = Sys.time() + 10;
		requestFrame();
	}

	/** Keeps the tree's selection on the active session's or terminal's row, `key`, once it is there. */
	public function syncActiveSession(key:Null<String>):Void {
		if (key == null || treeController.selectedKey == key) {
			pendingSessionSelection = null;
			return;
		}
		if (pendingSessionSelection == key) return;
		pendingSessionSelection = key;
		requestFrame();
	}

	/** The window now shows another workspace: a drag and a delayed tab-to-row selection are over. */
	public function focusChanged():Void {
		treeController.cancelDrag();
		pendingSessionSelection = null;
		var scrolled = WorkbenchRowKey.parse(scrollTarget);
		if (scrolled != null && scrolled.kind != WorkbenchRowKind.Group) scrollTarget = null;
	}

	function applyPendingSessionSelection():Void {
		var key = pendingSessionSelection, row = WorkbenchRowKey.parse(key), rows = model.rowsOf(key);
		if (key == null || row == null || rows == null || rows.groupOfRow(key) == null) return;
		if (!expandAncestorsForRow(row.workspace, key)) return;
		if (treeController.selectedKey != key) {
			// A key the tree does not show yet stays wanted: the next frame tries again.
			if (!WorkbenchTreeSafe.select(treeController, key)) { requestFrame(); return; }
			scrollTarget = key;
			scrollPasses = 2;
		}
		pendingSessionSelection = null;
	}

	/** Expands workspace `id`'s row and every ancestor row (`a:`/`t:` lineage chain and `g:` group chain) above `key`. */
	function expandAncestorsForRow(id:String, key:String):Bool {
		var nesting = workspaceRow(id), rows = model.rows(id);
		if (nesting != null) WorkbenchTreeSafe.setExpanded(treeController, nesting, true);
		if (rows == null) return false;
		var ancestors:Array<String> = [];
		var visited:Map<String, Bool> = [];
		var parentKey = rows.parentOfRow(key);
		while (parentKey != null && !visited.exists(parentKey)) {
			visited.set(parentKey, true);
			ancestors.unshift(parentKey);
			parentKey = rows.parentOfRow(parentKey);
		}
		for (ancestor in ancestors) WorkbenchTreeSafe.setExpanded(treeController, ancestor, true);
		return true;
	}

	/** Expands workspace `id`'s row, then `groupId` and every group above it so a row inside shows; false when the chain is broken. */
	function expandAncestors(id:String, groupId:Null<String>):Bool {
		var nesting = workspaceRow(id), rows = model.rows(id);
		if (nesting != null) WorkbenchTreeSafe.setExpanded(treeController, nesting, true);
		if (rows == null) return false;
		var ancestors:Array<String> = [];
		var visited:Map<String, Bool> = [];
		var parent = groupId;
		while (parent != null && !visited.exists(parent)) {
			visited.set(parent, true);
			ancestors.unshift(WorkbenchRowKey.group(id, parent));
			var ancestor = rows.groups.get(parent);
			if (ancestor == null) return false;
			parent = ancestor.parent;
		}
		for (ancestor in ancestors) WorkbenchTreeSafe.setExpanded(treeController, ancestor, true);
		return true;
	}

	function applyPendingReveal():Void {
		var key = pendingReveal, row = WorkbenchRowKey.parse(key), rows = model.rowsOf(key);
		if (key == null || row == null) return;
		if (Sys.time() > pendingRevealUntil) { pendingReveal = null; return; }
		if (rows == null || rows.groupOfRow(key) == null) return;
		if (!expandAncestorsForRow(row.workspace, key)) return;
		if (!WorkbenchTreeSafe.select(treeController, key)) { requestFrame(); return; }
		scrollTarget = key;
		scrollPasses = 2;
		pendingReveal = null;
	}

	function canRenameNative(known:WorkspaceWorkbenchClient, id:String):Bool {
		var catalog = known.agentService().agents();
		if (catalog == null || catalog.nativeRenameProviders == null) return false;
		for (record in catalog.records) if (record.id == id) return record.thread != "" && catalog.nativeRenameProviders.indexOf(record.provider == null ? "codex" : record.provider) >= 0;
		return false;
	}

	/** Names session row `key` in place: its own (native) name, or its Workbench label. */
	function beginAgentRename(key:String, nativeName:Bool = false, inspected:Bool = false):Void {
		var row = WorkbenchRowKey.parse(key), known = row == null ? null : clientOf(row.workspace);
		if (row == null || known == null) return;
		var service = known.agentService(), catalog = service.agents(), id = row.id;
		if (catalog == null || draft != null || pending || agentPending || !service.canControlAgents() || service.agentBusy()) return;
		if (catalog.canRename != true) {
			reportError("This workspace service cannot rename agent sessions.");
			return;
		}
		var record:Null<AgentRecord> = null;
		for (candidate in catalog.records) if (candidate.id == id) record = candidate;
		if (record == null) return;
		if (nativeName && !canRenameNative(known, id)) { reportError("Native renaming is no longer available. Reopen the session menu."); return; }
		if (nativeName && !inspected) {
			var owner = catalog.instance, root = catalog.root;
			service.agentAction(id, "inspect-name", "", null, null, null, function() {
				var current = service.agents();
				if (current != null && current.instance == owner && current.root == root) beginAgentRename(key, true, true);
			});
			requestFrame(); return;
		}
		if (nativeName && record.nameMetadata == null) { reportError("Refresh the native session name before renaming."); return; }
		agentDraft = record; agentDraftWorkspace = row.workspace; agentDraftOwner = catalog.instance; agentRenameNative = nativeName;
		var naming = record.nameMetadata;
		agentDraftName = nativeName && naming != null && naming.nativeName != null ? naming.nativeName : record.name;
		agentEditor = new WorkbenchNameEditor(id, agentDraftName, function(value) agentDraftName = value,
			saveAgentName, cancelAgentRename, "agent", nativeName ? "Session name" : "Workbench label");
		agentEditor.onBlur = function() finishAgentRename(false);
		refreshModel = true; revealNode(key); requestFrame();
	}

	function cancelAgentRename():Void finishAgentRename(true);

	function finishAgentRename(restoreRowFocus:Bool):Void {
		if (agentPending || agentDraft == null) return;
		var editor = agentEditor;
		var restore = editor == null ? null : editor.restoreFocus;
		if (restoreRowFocus && restore != null) restore();
		agentDraft = null; agentEditor = null; refreshModel = true; requestFrame();
	}

	function saveAgentName():Void {
		var base = agentDraft, known = clientOf(agentDraftWorkspace);
		if (base == null || known == null) return;
		var service = known.agentService(), catalog = service.agents();
		if (agentPending || service.agentBusy() || !service.canControlAgents()) return;
		var name = workspace.service.AgentNames.normalize(agentDraftName);
		if (name == null) { reportError("Enter a session name of 1–256 characters without line breaks or control characters."); return; }
		if (catalog == null || catalog.instance != agentDraftOwner || catalog.root != base.workspaceRoot) {
			reportError("The workspace changed. Cancel and try again."); return;
		}
		if (name == base.name && !agentRenameNative) { cancelAgentRename(); return; }
		agentPending = true;
		var metadata = base.nameMetadata;
		service.agentAction(base.id, agentRenameNative ? "rename-native" : "rename", name, base.name, null, null, function() {
			if (agentDraft != base) return;
			agentPending = false; cancelAgentRename();
		}, agentRenameNative && metadata != null ? metadata.nativeName : null);
		requestFrame();
	}

	function cancelGroup():Void {
		if (pending) return;
		draft = null; inlineEditor = null; draftError = null;
		refreshModel = true; requestFrame();
	}

	function saveGroup():Void {
		var base = draft, known = clientOf(draftWorkspace);
		if (base == null || known == null || pending || known.terminalCatalogBusy()) return;
		var name = StringTools.trim(draftName);
		if (name == "") { draftError = "Enter a group name."; requestFrame(); return; }
		var catalog = known.terminalCatalog();
		if (catalog == null || catalog.instance != draftOwner) {
			draftError = "The workspace changed. Cancel and try again."; requestFrame(); return;
		}
		draftName = name; draftError = null; pending = true; pendingSince = Sys.time();
		known.changeGroup(draftOwner, base, name, base.parent, base.cwd, WorkspaceProtocol.order(base.order), creating);
		requestFrame();
	}

	function toolbarButton(label:String, icon:IconName, action:Null<Void->Void>, key:String, enabled:Bool, ?onClickEvent:UiEvent->Void, selected:Bool = false):Button {
		var style = new LayoutStyle(); style.width = LayoutAxis.fixed(24); style.height = LayoutAxis.fixed(24);
		style.padding = new Insets(4, 4, 4, 4);
		return new Button("", style, action, enabled, ButtonVariant.Navigation, selected, [ExosuitPalette.ChromeActionClass], icon,
			accessibilityLabel: label, onClickEvent: onClickEvent, styleId: key);
	}

	/**
		Brings the rows and drafts up to date with the machine, the catalogs and the panel's own state, and reports a new
		error. The app calls it before each build that shows the panel, outside tracking: it writes the tree model, the
		tree's selection and expansion, and requests frames, none of which a build may do.
	**/
	public function prepareBuild():Void {
		syncState();
		var error = draftError == null ? client.terminalCatalogError() : draftError;
		if (error == null) error = client.agentService().agentError();
		if (error != lastReportedError) {
			lastReportedError = error;
			if (error != null) reportError(error);
		}
	}

	function syncState():Void {
		var drafted = draft == null ? null : clientOf(draftWorkspace);
		if (pending && (drafted == null || !drafted.terminalCatalogBusy())) {
			var saved = false;
			var base = draft, catalog = drafted == null ? null : drafted.terminalCatalog();
			if (catalog != null && catalog.instance == draftOwner && base != null)
				for (group in catalog.groups) if (group.id == base.id && group.name == draftName && group.revision > base.revision) saved = true;
			var failure = drafted == null ? "The workspace is no longer connected." : drafted.terminalCatalogError();
			if (saved) { pending = false; cancelGroup(); if (base != null) revealNode(WorkbenchRowKey.group(draftWorkspace, base.id)); }
			else if (failure != null || Sys.time() - pendingSince > 10) {
				pending = false;
				draftError = failure == null ? "Could not confirm the save. Refresh before retrying." : failure;
			}
		}
		if (inlineEditor != null) inlineEditor.enabled = !pending;
		var renamed = agentDraft == null ? null : clientOf(agentDraftWorkspace);
		if (agentPending && (renamed == null || !renamed.agentService().agentBusy())) agentPending = false;
		if (agentEditor != null) agentEditor.enabled = !agentPending;
		var view = actions == null ? WorkbenchActions.NO_MACHINE : actions.view();
		// A row the tree expanded by itself (the workspace the window started on, or one just made) is followed like one
		// the chevron expanded: its rows stay shown after the window moves on.
		var state = view.machine;
		if (state != null) {
			for (entry in state.workspaces) {
				var key = WorkbenchRowKey.machineWorkspace(entry.id);
				if (entry.archived == true) {
					if (expandedWorkspaces.remove(key)) expandRevision++;
					if (WorkbenchTreeSafe.isExpanded(treeController, key)) WorkbenchTreeSafe.setExpanded(treeController, key, false);
				} else if (!expandedWorkspaces.exists(key) && WorkbenchTreeSafe.isExpanded(treeController, key)) {
					expandedWorkspaces.set(key, true); expandRevision++;
				}
			}
			inline function isActiveWorkspaceKey(key:String):Bool {
				var wsId = WorkbenchRowKey.workspaceId(key);
				var active = false;
				if (wsId != null) for (entry in state.workspaces)
					if (entry.id == wsId && entry.archived != true) { active = true; break; }
				return active;
			}
			var hasStale = false;
			for (key in expandedWorkspaces.keys()) if (!isActiveWorkspaceKey(key)) { hasStale = true; break; }
			if (hasStale) {
				for (key in expandedWorkspaces.keyArray())
					if (!isActiveWorkspaceKey(key) && expandedWorkspaces.remove(key)) expandRevision++;
			}
		}
		model.openFailure = connectionFailure == null ? null : connectionFailure();
		var sources = view.rows == null ? new Map<String, WorkbenchRowSource>() : view.rows;
		// The open workspace's rows follow at once; the other workspaces' changes alone can wait a moment.
		var open = view.openWorkspace == null ? null : sources.get(view.openWorkspace);
		var nextStructure = view.revision + "\n" + view.openWorkspace + "\n" + expandRevision + "\n" + model.openFailure
			+ "\n" + (showArchived ? "1" : "0")
			+ "\n" + (open == null ? "" : open.revision + ":" + (open.terminals != null) + ":" + (open.snapshot == null ? -1 : open.snapshot.revision));
		var nextMachineKey = nextStructure + "\n" + view.watchRevision;
		var now = Sys.time();
		var due = throttle.due(nextStructure, nextMachineKey, now);
		if (throttle.waiting) requestFrame();
		if (refreshModel || due) {
			refreshModel = false; throttle.took(nextStructure, nextMachineKey, now);
			model.expandedRows = expandedWorkspaces;
			model.update(view, sources, creating ? draft : null, draftWorkspace, showArchived);
			followOpenWorkspace();
		}
		applyPendingReveal();
		applyPendingSessionSelection();
		applyPendingEnterSelection();
		runBatch();
	}

	/**
		A workspace just made from New Workspace… or Add Workspace from Folder… takes the selection from that row, so the keyboard and the header
		buttons act on the new workspace. Expanding stays the user's (the chevron): opening a workspace does not.
	**/
	function followOpenWorkspace():Void {
		var open = model.openRow;
		if (open == observedOpenRow) return;
		observedOpenRow = open;
		var selected = treeController.selectedKey;
		if (open != null && (selected == WorkbenchRowKey.NEW_WORKSPACE || selected == WorkbenchRowKey.FOLDER_WORKSPACE)) selectAfterEnter(open);
	}

	public function headerActions(availableWidth:Float = 260):View return new WorkbenchHeaderActions(this, availableWidth);

	/** The header's buttons act in the selected row's workspace, else in the one the window shows. */
	public function buildHeaderActions(context:BuildContext, availableWidth:Float):ViewRoot {
		return headerActions(availableWidth).build(context);
	}

	internal function headerTooltipDelay():Float return tooltipDelay();

	internal function buildHeaderActionsWithState(context:BuildContext, availableWidth:Float, tooltipState:WorkbenchHeaderTooltipState):ViewRoot {
		var selectedKey = treeController.selectedKey, workspace = model.workspaceOfRow(selectedKey);
		if (workspace == null) workspace = model.openWorkspace;
		var id = workspace, here = id != null && id == model.openWorkspace, known = clientOf(workspace);
		var selected = groupFor(selectedKey), into = createTarget(selectedKey);
		var shownRows = model.rows(workspace);
		var workspaceArchived = id != null && model.isWorkspaceArchived(id);
		var itemArchived = (selectedKey != null && shownRows != null && shownRows.isArchived(selectedKey))
			|| (shownRows != null && shownRows.isGroupArchived(into));
		var targetArchived = workspaceArchived || itemArchived;
		var terminal = toolbarButton("New terminal", IconName.Terminal, function() make(id, into, true), "workbench-new-terminal",
			!targetArchived && (known == null ? !here && id != null : known.canCreateGroupedTerminals() && !known.terminalCatalogBusy()));
		var provider = defaultProvider(), agentLabel = "New " + WorkbenchActions.providerLabel(provider) + " session";
		var agent = toolbarButton(agentLabel, IconName.Plus, function() make(id, into, false, provider), "workbench-new-agent",
			!targetArchived && (here ? canCreateAgent() : id != null));
		var selectedAgentId = WorkbenchRowKey.idOf(selectedKey, WorkbenchRowKind.Agent), rows = liveRows(workspace);
		var selectedAgent = selectedAgentId == null || rows == null ? null : rows.agents.get(selectedAgentId);
		var selection = WorkbenchTreeSafe.selectedKeys(treeController);
		var multiple = selection.length > 1;
		var removable = multiple ? removableKeys(selection) : [];
		var removeSelected = function() {
			if (multiple) startBatch(removable, BatchOp.Remove);
			else if (selectedAgent != null && selectedKey != null) removeAgent(selectedKey);
		};
		var deleteAgent = toolbarButton("Remove selected leaf from Workbench", IconName.Trash, removeSelected, "workbench-delete-codex",
			multiple ? removable.length > 0 && batchIdle()
			: known != null && agentCanBeRemoved(selectedAgent) && known.agentService().canControlAgents() && !known.agentService().agentBusy());
		var archivedLabel = showArchived ? "Hide archived" : "Show archived";
		var archivedToggle = toolbarButton(archivedLabel, IconName.Cube, toggleShowArchived, "workbench-toggle-archived", true, null, showArchived);
		var overflow:Array<MenuItem> = [];
		if (availableWidth < 260 && (selectedAgent != null || multiple))
			overflow.push(new MenuItem("delete-selected-agent", multiple ? closeSelectionLabel(selection, removable) : "Remove from Workbench",
				removeSelected, deleteAgent.enabled));
		var hasLiveMenu = id != null && liveRows(id) != null;
		if (availableWidth < 195)
			overflow.push(new MenuItem("toggle-show-archived", showArchived ? "Hide Archived" : "Show Archived", toggleShowArchived, true, null, hasLiveMenu || overflow.length > 0));
		var more = toolbarButton("Workbench actions", IconName.ChevronDown, null, "workbench-actions", true, function(event) {
			if (id != null && liveRows(id) != null) menu(id, selected, event, null, overflow);
			else if (overflow.length > 0) showMenu(overflow, event, function() return true);
		});
		var toolbarStyle = new LayoutStyle(); toolbarStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center; toolbarStyle.childGap = 2;
		toolbarStyle.padding = new Insets(2, 0, 4, 0);
		var delay = tooltipDelay();
		var hover = tooltipState.hover;
		hover.delaySeconds = delay;
		function tip(key:String, anchor:View, label:String):View return new TabTooltip(key, anchor, new Text(label),
			function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), delay, Below, hover, tooltipState.visibleTooltip == key);
		var actions:Array<Keyed> = [];
		if (availableWidth >= 170) actions.push(new Keyed("terminal", tip("new-terminal-tip", terminal,
				workspaceArchived ? "Unarchive workspace before creating a terminal"
				: itemArchived ? "Unarchive group or item before creating a terminal"
				: known == null ? "New terminal"
				: !known.canReadTerminals() ? "Connect to a workspace with terminal read permission"
				: !known.canControlTerminals() ? "Terminal creation requires terminal control permission"
				: !known.canCreateGroupedTerminals() ? "This workspace does not support grouped terminals" : "New terminal")));
		if (availableWidth >= 210) actions.push(new Keyed("agent", tip("new-agent-tip", agent,
			workspaceArchived ? "Unarchive workspace before creating an agent session"
			: itemArchived ? "Unarchive group or item before creating an agent session" : agentLabel)));
		if (availableWidth >= 260) actions.push(new Keyed("delete-agent", tip("delete-agent-tip", deleteAgent, "Remove from Workbench")));
		if (availableWidth >= 195) actions.push(new Keyed("archived", tip("toggle-archived-tip", archivedToggle, archivedLabel)));
		actions.push(new Keyed("more", tip("workbench-actions-tip", more, "Actions")));
		return new Row(actions, toolbarStyle).build(context);
	}

	/** Whether the open workspace's row says it has nothing yet (a test seam for the automation snapshot). */
	public function showsEmptyState():Bool {
		var open = model.openRow, id = model.openWorkspace;
		return open != null && id != null && model.childCount(open) == 1 && model.childKeyAt(open, 0) == WorkbenchRowKey.note(WorkbenchRowKey.NOTE_EMPTY, id);
	}

	public function build(context:BuildContext):ViewRoot {
		var rows:Array<Keyed> = [];
		rows.push(new Keyed("tree", tree));
		var creation = client.agentService().agentCreation();
		var progress = creation != null ? "Starting " + creation.name + " session…"
			: client.agentService().agentBusy() || client.terminalCatalogBusy() ? "Session operation in progress…" : null;
		if (progress != null) rows.push(new Keyed("operation-pending", new Text(progress, null, null,
			haxeon.ui.core.TextStyleOverride.text(Length.px(12)))));

		var style = new LayoutStyle(); style.width = LayoutAxis.stretch(); style.height = LayoutAxis.grow();
		var panel = new RootModifier();
		var built:Null<ViewRoot> = null;
		panel.onRoot(function(root) built = root);
		panel.onResolved(function(_) {
			var node = built;
			if (node != null) model.layoutChanged(node);
			var target = scrollTarget;
			if (target != null && scrollPasses > 0) {
				// A second layout uses the expanded tree's updated scroll extent.
				if (!WorkbenchTreeSafe.scrollTo(treeController, target)) scrollTarget = null;
				scrollPasses--;
				if (scrollPasses == 0) scrollTarget = null;
				requestFrame();
			}
		});
		// The tree owns the drag; these only watch it from the capture phase to place rows between their siblings.
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.PointerDown, function(event) {
			if (event.button != 0) return;
			pressX = event.x; pressY = event.y; pointerY = event.y; dragMoved = false;
			// The row under the press is the one a drag would carry; hover queries of the tree must not decide that.
			var pressed = model.rowAt(event.y);
			dragSource = pressed != null && canDragRow(pressed.key) ? pressed.key : null;
		}, UiEventPhase.Capture);
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.PointerMove, function(event) {
			pointerY = event.y;
			if (dragSource == null) return;
			if (!dragMoved) {
				var dx = event.x - pressX, dy = event.y - pressY;
				if (dx * dx + dy * dy < 36) return;
				dragMoved = true;
			}
			// Outside the panel nothing would be placed, so no line is shown there.
			var node = built;
			if (node != null && overPanel(node, event.x, event.y)) dragMovedTo(event.y);
			else if (model.insertion != null) { model.setInsertion(null); requestFrame(); }
		}, UiEventPhase.Capture);
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.PointerUp, function(event) {
			pointerY = event.y;
			var source = dragSource, moved = dragMoved, node = built;
			if (event.button != 0 || source == null) return;
			if (WorkbenchRowKey.isWorkspaceRow(source)) {
				var drop = moved && node != null && overPanel(node, event.x, event.y) ? workspaceDropAt(source, event.y) : null;
				var state = model.machine == null ? null : model.machine.machine;
				var sourceId = WorkbenchRowKey.workspaceId(source);
				var fullIds = drop != null && state != null && sourceId != null
					? WorkbenchOrder.reorderWorkspaces(state.workspaces, sourceId, drop.targetId, drop.insertAfter) : null;
				endDrag();
				var act = actions;
				if (fullIds != null && act != null) { act.reorderWorkspaces(fullIds); requestFrame(); }
				return;
			}
			var placement = moved && node != null && overPanel(node, event.x, event.y) ? placementAt(source, event.y) : null;
			endDrag();
			if (placement == null) return;
			// The rows go between siblings, not into a row, so the tree sees no valid drop and leaves the rest to us.
			var refusal = placement.refusal;
			if (refusal != null) { reportError(refusal); requestFrame(); return; }
			reportSkipped(placement.skipped);
			var workspace = model.workspaceOfRow(source);
			if (workspace != null) startPlan(workspace, placement.steps);
			requestFrame();
		}, UiEventPhase.Capture);
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.PointerCancel, function(_) endDrag(), UiEventPhase.Capture);
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, function(event) {
			if (event.key == haxeon.ui.core.UiKey.Escape && dragSource != null) {
				// The tree's own drag ends too, so a release after Escape cannot still move a row into a group.
				endDrag(); treeController.cancelDrag(); event.cancelPointerCapture();
			}
			else if ((event.key == haxeon.ui.core.UiKey.Up || event.key == haxeon.ui.core.UiKey.Down) && event.modifiers.contains(haxeon.ui.core.UiEvent.UiModifier.Alt)
				&& draft == null && agentDraft == null) {
				var sel = treeController.selectedKey;
				if (nudge(event.key == haxeon.ui.core.UiKey.Up ? -1 : 1) || (sel != null && canDragRow(sel))) {
					event.preventDefault(); event.stopPropagation();
				}
			}
		}, UiEventPhase.Capture);
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, function(event) {
			if (event.key == haxeon.ui.core.UiKey.F2 && draft == null && agentDraft == null) {
				var key = treeController.selectedKey, row = WorkbenchRowKey.parse(key);
				var workspaceId = WorkbenchRowKey.workspaceId(key), act = actions;
				var renamed = workspaceId == null ? null : model.workspaces.get(workspaceId);
				var known = row == null || liveRows(row.workspace) == null ? null : clientOf(row.workspace);
				if (renamed != null && act != null && renamed.archived != true) {
					event.preventDefault(); event.stopPropagation();
					act.rename(renamed);
				} else if (key != null && row != null && known != null && !model.isWorkspaceArchived(row.workspace) && row.kind == WorkbenchRowKind.Agent) {
					event.preventDefault(); event.stopPropagation(); beginAgentRename(key, canRenameNative(known, row.id));
				} else if (row != null && known != null && !model.isWorkspaceArchived(row.workspace) && row.kind == WorkbenchRowKind.Group && known.canEditGroups()) {
					var group = groupFor(key);
					if (group != null) { event.preventDefault(); event.stopPropagation(); beginGroup(row.workspace, group, false); }
				}
			}
		}, UiEventPhase.Capture);
		panel.on(haxeon.ui.core.UiEvent.UiEventKind.PointerDown, function(event) {
			if (event.button == 1 && !event.defaultPrevented) {
				var open = model.openWorkspace;
				event.preventDefault(); event.stopPropagation();
				if (open != null && liveRows(open) != null) menu(open, null, event);
			}
		});
		return context.build(new Column(rows, style), panel);
	}
}

/** Stable parent handles commit/cancel while the text field patches its own state. */
private class WorkbenchNameEditor implements View {
    final id:String;
    var value:String;
    public var enabled = true;
	public var restoreFocus:Null<Void->Void>;
	public var onBlur:Null<Void->Void>;
    final change:String->Void;
    final save:Void->Void;
    final cancel:Void->Void;
    var focusRequested = false;
	final kind:String;
	final label:String;
	var selection:haxeon.ui.widgets.text.TextEditorState.TextSelection;
    public function new(id:String, value:String, change:String->Void, save:Void->Void, cancel:Void->Void, kind:String = "group", ?label:String) {
        this.id = id; this.value = value; this.change = change; this.save = save; this.cancel = cancel;
		this.kind = kind; this.label=label==null ? "Group name" : label; selection = new haxeon.ui.widgets.text.TextEditorState.TextSelection(0, new haxeon.editor.TextDocument(value).codepointCount);
    }
    public function build(context:BuildContext):ViewRoot {
        var style = new LayoutStyle(); style.width = LayoutAxis.grow(); style.height = LayoutAxis.fixed(28);
        style.padding = new Insets(4, 2, 4, 2);
        var field = new haxeon.ui.widgets.text.TextField(value, function(next) { value = next; change(next); }, style, label,
          placeholder:kind == "agent" ? "Session name" : "New group", enabled:enabled,
          onSelectionChange:function(value) selection = value, selectionProvider:function() return selection);
		var blur = function(_:UiEvent) {
			var handler = onBlur;
			if (handler != null) handler();
		};
		var editing = new RootModifier();
		editing.on(haxeon.ui.core.UiEvent.UiEventKind.Blur, blur);
		editing.on(haxeon.ui.core.UiEvent.UiEventKind.FocusLost, blur);
		var inputId:Null<haxeon.ui.core.NodeId> = null;
		editing.onRoot(function(root) inputId = root.id);
		var input = context.build(field, editing);
		// A field built this frame is not focusable until it is laid out: a request from its geometry callback is
		// refused, so the editor asks for focus once layout has placed it.
		var focus = inputId;
		if (!focusRequested && focus != null) {
			focusRequested = true;
			context.requestFocusAfterLayout(focus);
		}
        var containerStyle = new LayoutStyle(); containerStyle.width = LayoutAxis.grow(); containerStyle.height = LayoutAxis.fixed(28);
        var node = new RenderNode(context.id(kind + "-name-editor"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, containerStyle);
        node.add(input);
		restoreFocus = function() {
			var row = node.parent;
			while (row != null && !row.focusable) row = row.parent;
			if (row != null) context.requestFocusAfterLayout(row.id);
		};
		node.on(haxeon.ui.core.UiEvent.UiEventKind.Click, function(event) event.stopPropagation());
        node.on(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, function(event) {
            if (event.key == haxeon.ui.core.UiKey.Enter || event.key == haxeon.ui.core.UiKey.Escape) {
                event.preventDefault(); event.stopImmediatePropagation();
                if (event.key == haxeon.ui.core.UiKey.Enter) save(); else cancel();
            }
        }, UiEventPhase.Capture);
        return node;
    }
}

private class WorkbenchHeaderTooltipState implements Observable implements Disposable {
	public var visibleTooltip:Null<String> = null;
	@:unobservable public final hover:TooltipHoverGroup;

	public function new(animations:haxeon.ui.animation.AnimationScheduler, delay:Float) {
		hover = new TooltipHoverGroup(animations, function(key) visibleTooltip = key, delay);
	}

	public function dispose():Void {
		hover.dispose();
	}
}

/** Header actions share the panel selection and current service capabilities. */
private class WorkbenchHeaderActions implements Stateful<WorkbenchHeaderTooltipState> {
	static final Kind = new StyleType("workbench-header-actions");
	final panel:WorkbenchPanel;
	final width:Float;
	public function new(panel:WorkbenchPanel, width:Float) { this.panel = panel; this.width = width; }
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):WorkbenchHeaderTooltipState
		return new WorkbenchHeaderTooltipState(context.animations, panel.headerTooltipDelay());
	public function body(context:BuildContext, state:WorkbenchHeaderTooltipState):ViewRoot
		return panel.buildHeaderActionsWithState(context, width, state);
}
