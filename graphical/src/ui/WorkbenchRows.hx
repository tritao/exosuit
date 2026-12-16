package ui;

import workspace.client.WorkspaceCatalogMirror;
import workspace.service.GroupFolders;
import workspace.service.SessionLineage;
import workspace.service.WorkspaceArchive;
import workspace.service.WorkspaceAgentProtocol.AgentCatalog;
import workspace.service.WorkspaceAgentProtocol.AgentRecord;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceProtocol.WorkspaceGroup;
import workspace.service.WorkspaceTerminalProtocol.TerminalCatalog;
import workspace.service.WorkspaceTerminalProtocol.TerminalRecord;

/** Where one workspace's rows come from: its link's lists once read, else a copy of its catalog. */
typedef WorkbenchRowSource = {
	/** The link's terminal list (groups and terminals) and session list, once read. */
	var terminals:Null<TerminalCatalog>;
	var agents:Null<AgentCatalog>;
	/** The catalog copy the link watches, else the snapshot the workspace's service left on disk. */
	var snapshot:Null<WorkspaceCatalogMirror>;
	/** Changes whenever any of them does; a workspace's rows are built again only then. */
	var revision:Int;
}

/**
	One workspace's groups, sessions and terminals as rows, laid out by one rule (`layOut`) whatever they come from: the
	lists its link has read, whose records the row actions use, or until then a copy of its catalog, which draws the
	same rows under the same keys. A source that has not changed keeps its rows (`sameSource`), so a busy session in one
	workspace rebuilds that workspace's rows alone.
**/
class WorkbenchRows {
	public final workspace:String;
	public final groups:Map<String, WorkspaceGroup> = [];
	/** Every group in the source (including archived ones when hidden), for effective-archive checks. */
	final allGroups:Map<String, WorkspaceGroup> = [];
	/** The terminal and session records by id, from the link's lists; empty for rows drawn from a catalog copy. */
	public final terminals:Map<String, TerminalRecord> = [];
	public final agents:Map<String, AgentRecord> = [];
	/** Whether the rows come from the link's lists, so the records above are there to act on. */
	public final live:Bool;
	/** Whether archived rows are included in this projection. */
	public final showArchived:Bool;
	/** Whether the source had at least one effectively archived group, terminal or session. */
	public var hasArchivedItems(default, null):Bool = false;
	/** The service's root folder, as its terminal list names it; null for rows drawn from a catalog copy. */
	public final root:Null<String>;
	/** The rows directly in the workspace: its top-level groups, then the sessions and terminals in no group. */
	public final top:Array<String> = [];
	/** Each group, parent session, or parent terminal row's direct children. */
	public final kids:Map<String, Array<String>> = [];
	final places:Map<String, RowPlace> = [];
	/** Highest stored order per parent group (ROOT_GROUP at root) across ALL items, including hidden archived ones. */
	final maxOrders:Map<String, Int> = [];
	/** Row keys that are effectively archived (directly, via an archived group/ancestor, or via an archived parent session/terminal). */
	final archivedRows:Map<String, Bool> = [];
	/** Item row keys whose archived state is inherited from an archived group/ancestor or an archived parent session/terminal. */
	final inheritedArchivedRows:Map<String, Bool> = [];
	/** The group each row sits in as the tree shows it (ROOT_GROUP at the workspace root). */
	final placedIn:Map<String, String> = [];
	/** The immediate tree parent row key (`a:...`, `t:...`, or `g:...`) of each row; absent/null for top-level workspace rows. */
	final parentOf:Map<String, String> = [];
	/** Descendant counts (total, running, attention) for parent session/terminal rows that own children. */
	final rollups:Map<String, RowRollup> = [];
	/** Each session's and terminal's name and state, by row key. */
	final labels:Map<String, RowLabel> = [];
	/** Terminal row keys backed by an agent harness (`agentProvider != null`), across live and cached rows. */
	final agentTerminalRows:Map<String, Bool> = [];
	final source:WorkbenchRowSource;
	final snapshotRevision:Int;
	final draft:Null<WorkspaceGroup>;

	function new(workspace:String, source:WorkbenchRowSource, draft:Null<WorkspaceGroup>, live:Bool, root:Null<String>, showArchived:Bool) {
		this.workspace = workspace; this.source = source; this.draft = draft; this.live = live; this.root = root; this.showArchived = showArchived;
		snapshotRevision = source.snapshot == null ? -1 : source.snapshot.revision;
	}

	function noteOrder(parent:Null<String>, order:Null<Int>):Void {
		if (order == null) return;
		var key = parent == null ? WorkspaceProtocol.ROOT_GROUP : parent;
		var current = maxOrders.get(key);
		if (current == null || order > current) maxOrders.set(key, order);
	}

	/**
		Lays out `source`'s rows: from its lists once the terminal list is read and the session list too (or there is no
		catalog copy to wait with), else from its catalog copy; null when it has neither. `draft` is a group being named
		in this workspace, shown before the service has it. Effectively archived groups and items are excluded before
		layout when `showArchived` is false, so children of archived groups never orphan onto `top`.
	**/
	public static function build(workspace:String, source:WorkbenchRowSource, draft:Null<WorkspaceGroup>, showArchived:Bool = false):Null<WorkbenchRows> {
		var lists = source.terminals, sessions = source.agents, snapshot = source.snapshot;
		var items:Array<RowItem> = [];
		var built:WorkbenchRows;
		var allOrdered:Array<WorkspaceGroup>;
		var liveLists:Null<TerminalCatalog> = lists != null && (sessions != null || snapshot == null) ? lists : null;
		if (liveLists != null) {
			built = new WorkbenchRows(workspace, source, draft, true, liveLists.workspaceRoot, showArchived);
			allOrdered = liveLists.groups.copy();
		} else if (snapshot != null) {
			built = new WorkbenchRows(workspace, source, draft, false, null, showArchived);
			allOrdered = snapshot.groupList().copy();
		} else return null;
		if (draft != null && !Lambda.exists(allOrdered, function(g) return g.id == draft.id)) allOrdered.push(draft);
		for (g in allOrdered) {
			built.allGroups.set(g.id, g);
			built.noteOrder(g.parent, WorkspaceProtocol.order(g.order));
		}
		var visibleGroups:Array<WorkspaceGroup> = [];
		for (g in allOrdered) {
			var eff = WorkspaceArchive.isGroupArchivedInMap(g.id, built.allGroups);
			if (eff) built.hasArchivedItems = true;
			if (!eff || showArchived) {
				visibleGroups.push(g);
				built.groups.set(g.id, g);
				if (eff) built.archivedRows.set(WorkbenchRowKey.group(workspace, g.id), true);
			}
		}
		// Pre-index direct/group archive state and parentRef across all sessions & terminals so children of an archived
		// parent session/terminal inherit archived visibility and never orphan onto `top` when `showArchived` is false.
		var itemParentKey:Map<String, String> = [];
		var itemDirectArchived:Map<String, Bool> = [];
		function noteArchiveMeta(key:String, archived:Null<Bool>, group:String, parentRef:Null<String>):Void {
			itemDirectArchived.set(key, WorkspaceArchive.isItemArchivedInMap(archived, group, built.allGroups));
			var pKey = built.resolveParentRowKey(parentRef);
			if (pKey != null) itemParentKey.set(key, pKey);
		}
		if (liveLists != null) {
			for (t in liveLists.terminals) noteArchiveMeta(WorkbenchRowKey.terminal(workspace, t.id), t.archived, t.group, t.parentRef);
			if (sessions != null) for (a in sessions.records) noteArchiveMeta(WorkbenchRowKey.agent(workspace, a.id), a.archived, a.group, a.parentRef);
		} else if (snapshot != null) {
			for (t in snapshot.terminalList()) noteArchiveMeta(WorkbenchRowKey.terminal(workspace, t.id), t.archived, t.group, t.parentRef);
			for (a in snapshot.sessionList()) noteArchiveMeta(WorkbenchRowKey.agent(workspace, a.id), a.archived, a.group, a.parentRef);
		}
		var isDirect = function(k:String) return itemDirectArchived.get(k) == true;
		var getParent = function(k:String) return itemParentKey.get(k);
		function addTerminalRow(id:String, name:String, group:String, state:String, order:Null<Int>, agentProvider:Null<String>,
				activity:Null<String>, parentRef:Null<String>, attention:Int, ?record:TerminalRecord):Void {
			built.noteOrder(group, order);
			var key = WorkbenchRowKey.terminal(workspace, id);
			var eff = WorkspaceArchive.isRefOrAncestorArchived(key, isDirect, getParent);
			if (eff) built.hasArchivedItems = true;
			if (!eff || showArchived) {
				if (record != null) built.terminals.set(id, record);
				if (workspace.client.SessionGuid.isAgentProvider(agentProvider)) built.agentTerminalRows.set(key, true);
				built.labels.set(key, {
					name: name, state: state,
					text: eff ? "archived" : TerminalStateLabels.display(state, agentProvider, activity),
					archived: eff, activity: eff ? null : activity, isTerminal: true
				});
				if (eff) {
					built.archivedRows.set(key, true);
					if (WorkspaceArchive.isGroupArchivedInMap(group, built.allGroups) || WorkspaceArchive.hasArchivedParentRef(key, isDirect, getParent))
						built.inheritedArchivedRows.set(key, true);
				}
				items.push({
					kind: WorkbenchRowKind.Terminal, id: id, group: group, order: order,
					parentRef: parentRef, state: eff ? "archived" : state, attention: eff ? 0 : attention
				});
			}
		}
		function addAgentRow(id:String, name:String, group:String, state:String, order:Null<Int>, provider:Null<String>,
				parentRef:Null<String>, attention:Int, ?record:AgentRecord):Void {
			built.noteOrder(group, order);
			var key = WorkbenchRowKey.agent(workspace, id);
			var eff = WorkspaceArchive.isRefOrAncestorArchived(key, isDirect, getParent);
			if (eff) built.hasArchivedItems = true;
			if (!eff || showArchived) {
				if (record != null) built.agents.set(id, record);
				built.labels.set(key, {
					name: name, state: state,
					text: eff ? "archived" : agentStateLabel(state, provider),
					archived: eff, activity: null, isTerminal: false
				});
				if (eff) {
					built.archivedRows.set(key, true);
					if (WorkspaceArchive.isGroupArchivedInMap(group, built.allGroups) || WorkspaceArchive.hasArchivedParentRef(key, isDirect, getParent))
						built.inheritedArchivedRows.set(key, true);
				}
				items.push({
					kind: WorkbenchRowKind.Agent, id: id, group: group, order: order,
					parentRef: parentRef, state: eff ? "archived" : state, attention: eff ? 0 : attention
				});
			}
		}
		if (liveLists != null) {
			for (t in liveLists.terminals)
				addTerminalRow(t.id, t.name, t.group, t.state, t.order, t.agentProvider, t.activity, t.parentRef,
					(t.state == "exited" && t.exitCode != 0) || t.activity == "attention" ? 1 : 0, t);
			if (sessions != null)
				for (a in sessions.records)
					addAgentRow(a.id, a.name, a.group, a.state, a.order, a.provider, a.parentRef,
						a.state == "needs-attention" || a.state == "failed" || a.state == "reconnect-failed" ? 1 : 0, a);
		} else if (snapshot != null) {
			for (t in snapshot.terminalList())
				addTerminalRow(t.id, t.name, t.group, t.state, t.order, t.agentProvider, t.activity, t.parentRef, t.attention);
			for (a in snapshot.sessionList())
				addAgentRow(a.id, a.name, a.group, a.state, a.order, a.provider, a.parentRef, a.attention);
		}
		built.layOut(visibleGroups, items);
		return built;
	}

	/** Whether these rows were built from `source` as it is now, with the same group being named and archive visibility. */
	public function sameSource(next:WorkbenchRowSource, nextDraft:Null<WorkspaceGroup>, nextShowArchived:Bool = false):Bool
		return next.revision == source.revision && next.terminals == source.terminals && next.agents == source.agents
			&& next.snapshot == source.snapshot && (next.snapshot == null || next.snapshot.revision == snapshotRevision)
			&& nextDraft == draft && nextShowArchived == showArchived;

	/** Whether `key` is effectively archived (directly, via an archived group/ancestor, or via an archived parent session/terminal). */
	public function isArchived(key:String):Bool
		return archivedRows.get(key) == true;

	/** Whether terminal row `key` is an agent-harness terminal rather than a plain shell terminal. */
	public function isAgentTerminal(key:String):Bool
		return agentTerminalRows.get(key) == true;

	/** Whether group `id` is effectively archived (directly or via an ancestor). */
	public function isGroupArchived(id:Null<String>):Bool
		return WorkspaceArchive.isGroupArchivedInMap(id, allGroups);

	/** Whether group `id` has a strict ancestor that is archived. */
	public function isGroupInheritedArchived(id:Null<String>):Bool
		return WorkspaceArchive.hasArchivedAncestorInMap(id, allGroups);

	/** Whether an item in `groupId` is archived because of its group or an ancestor group. */
	public function isItemInheritedArchived(groupId:Null<String>):Bool
		return WorkspaceArchive.isGroupArchivedInMap(groupId, allGroups);

	/** Whether an item row `key` is archived because of its group/ancestor group OR an archived parent session/terminal. */
	public function isItemInheritedArchivedKey(key:String):Bool
		return inheritedArchivedRows.get(key) == true;

	/** Whether row `key` is nested directly under a live parent session or terminal (not a group). */
	public function hasLiveItemParent(key:String):Bool {
		var p = parentOf.get(key);
		var parsed = WorkbenchRowKey.parse(p);
		return parsed != null && parsed.kind != WorkbenchRowKind.Group;
	}

	/** Claude, Pi, Antigravity and OpenCode continue the same conversation when a prompt arrives; a Codex session is only disconnected. */
	public static function agentStateLabel(state:String, ?provider:String):String {
		return switch (state) {
			case "working": "active";
			case "needs-attention", "uncertain": "waiting for input";
			case "interrupted": "stopped";
			case "reconnecting": "Reconnecting…";
			case "reconnect-failed": "Session unavailable";
			// Stopped with the service; a message (or Resume) continues the same conversation.
			case "disconnected": provider == "claude" || provider == "pi" || provider == "antigravity" || provider == "opencode" ? "Resumable" : "Disconnected";
			default: state;
		};
	}

	/**
		The one rule that lays a workspace's rows out: groups under their parent, sessions and terminals under their
		`parentRef` session/terminal row when present and acyclic, else under their group. A row whose group is unknown,
		and a group that is its own ancestor or hangs under one, sits at the workspace root (`top`), so every item shows
		once and the tree is finite. Placed rows sort by position, then by kind and arrival.
	**/
	function layOut(groupList:Array<WorkspaceGroup>, items:Array<RowItem>):Void {
		var byId:Map<String, WorkspaceGroup> = [];
		var lists:Array<Array<String>> = [top];
		for (g in groupList) {
			byId.set(g.id, g);
			var rows:Array<String> = [];
			kids.set(WorkbenchRowKey.group(workspace, g.id), rows);
			lists.push(rows);
			places.set(WorkbenchRowKey.group(workspace, g.id), new RowPlace(WorkspaceProtocol.order(g.order), 0, 0));
		}
		var place = function(row:String, group:Null<String>):Void {
			var groupKey = group == null ? null : WorkbenchRowKey.group(workspace, group);
			var siblings = groupKey == null ? null : kids.get(groupKey);
			if (siblings == null) {
				top.push(row);
			} else {
				siblings.push(row);
				parentOf.set(row, groupKey);
			}
			placedIn.set(row, siblings == null || group == null ? WorkspaceProtocol.ROOT_GROUP : group);
		};
		for (g in groupList)
			place(WorkbenchRowKey.group(workspace, g.id), inCycle(g, byId, groupList.length) ? null : g.parent);

		// Index every session/terminal row key and its candidate item-parent row key for cycle-safe nesting.
		var itemByRow:Map<String, RowItem> = [];
		var itemParentRow:Map<String, String> = [];
		for (item in items) {
			var row = new WorkbenchRowKey(item.kind, workspace, item.id).toString();
			itemByRow.set(row, item);
		}
		for (item in items) {
			var row = new WorkbenchRowKey(item.kind, workspace, item.id).toString();
			var parentKey = resolveParentRowKey(item.parentRef);
			if (parentKey != null && itemByRow.exists(parentKey)) {
				itemParentRow.set(row, parentKey);
			}
		}

		var arrival = 0;
		for (item in items) {
			var row = new WorkbenchRowKey(item.kind, workspace, item.id).toString();
			var parentKey = itemParentRow.get(row);
			if (parentKey != null && !inItemCycle(row, parentKey, itemParentRow, items.length)) {
				var children = kids.get(parentKey);
				if (children == null) {
					children = [];
					kids.set(parentKey, children);
					lists.push(children);
				}
				children.push(row);
				parentOf.set(row, parentKey);
				var resolvedGroup = WorkspaceProtocol.isRoot(item.group) || !byId.exists(item.group) ? WorkspaceProtocol.ROOT_GROUP : item.group;
				placedIn.set(row, resolvedGroup);
			} else {
				place(row, WorkspaceProtocol.isRoot(item.group) ? null : item.group);
			}
			places.set(row, new RowPlace(item.order, item.kind == WorkbenchRowKind.Terminal ? 1 : 2, arrival++));
		}
		var compare = function(a:String, b:String) return RowPlace.compare(places.get(a), places.get(b), a, b);
		for (rows in lists)
			rows.sort(compare);
		computeRollups(itemByRow);
	}

	function resolveParentRowKey(parentRef:Null<String>):Null<String> {
		var parsed = SessionLineage.parseRef(parentRef);
		if (parsed == null) return null;
		return parsed.kind == "agent" ? WorkbenchRowKey.agent(workspace, parsed.id) : WorkbenchRowKey.terminal(workspace, parsed.id);
	}

	static function inItemCycle(row:String, parentKey:String, itemParentRow:Map<String, String>, limit:Int):Bool {
		return SessionLineage.inCycle(row, parentKey, function(k) return itemParentRow.get(k), limit);
	}

	function computeRollups(itemByRow:Map<String, RowItem>):Void {
		for (row => _ in itemByRow) {
			var direct = kids.get(row);
			if (direct == null || direct.length == 0) continue;
			var descendants = SessionLineage.descendants(row, function(k) return kids.exists(k) ? kids.get(k) : []);
			if (descendants.length == 0) continue;
			var running = 0;
			var attention = 0;
			for (descKey in descendants) {
				var info = itemByRow.get(descKey);
				if (info == null) continue;
				if (info.state == "running" || info.state == "working" || info.state == "starting"
					|| info.state == "creating" || info.state == "reconnecting") {
					running++;
				}
				if (info.attention > 0 || info.state == "needs-attention" || info.state == "uncertain"
					|| info.state == "failed" || info.state == "reconnect-failed") {
					attention++;
				}
			}
			rollups.set(row, {childCount: descendants.length, runningChildren: running, attentionChildren: attention});
		}
	}

	/** Whether walking up from `group`'s parent reaches `group` again or never ends (a group can name itself or a descendant as its parent). */
	static function inCycle(group:WorkspaceGroup, byId:Map<String, WorkspaceGroup>, limit:Int):Bool {
		var cursor = group.parent, steps = 0;
		while (cursor != null) {
			if (cursor == group.id || ++steps > limit)
				return true;
			var up = byId.get(cursor);
			if (up == null)
				return false;
			cursor = up.parent;
		}
		return false;
	}

	/** The rows under group row `key`, or null for a row with none. */
	public function rowsUnder(key:String):Null<Array<String>>
		return kids.get(key);

	/** A session's or terminal's name and state, or null for a row this workspace does not have. */
	public function label(key:String):Null<RowLabel>
		return labels.get(key);

	/** The group a session or terminal of this workspace is in, as its source says; null for one it does not have. */
	public function itemGroup(kind:WorkbenchRowKind, id:String):Null<String> {
		var key = new WorkbenchRowKey(kind, workspace, id).toString(), at = placedIn.get(key);
		if (at == null) return null;
		var record:Null<String> = switch kind {
			case WorkbenchRowKind.Terminal: var terminal = terminals.get(id); terminal == null ? null : terminal.group;
			case WorkbenchRowKind.Agent: var agent = agents.get(id); agent == null ? null : agent.group;
			case WorkbenchRowKind.Group: null;
		};
		return record != null ? record : at;
	}

	/** The group a row sits in as the tree shows it (the workspace root for a top-level group or a root item); null for other rows. */
	public function groupOfRow(key:String):Null<String>
		return placedIn.get(key);

	/** The immediate parent row key (`a:...`, `t:...`, or `g:...`) in the tree, or null for a workspace root row. */
	public function parentOfRow(key:String):Null<String>
		return parentOf.get(key);

	/** Descendant rollup counts for a parent session/terminal row, or null when it has no children. */
	public function rollup(key:String):Null<RowRollup>
		return rollups.get(key);

	/** The sibling list containing `key` (its parent session/terminal's children, its group's children, or `top`). */
	public function siblingsOf(key:String):Array<String> {
		var parentKey = parentOf.get(key);
		var items = parentKey == null ? top : kids.get(parentKey);
		return items == null ? [] : items.copy();
	}

	/** Cycle-safe list of all descendant row keys nested directly or indirectly under `key`. */
	public function descendantsOfRow(key:String):Array<String>
		return SessionLineage.descendants(key, function(k) return kids.exists(k) ? kids.get(k) : []);

	/** A row's stored position among its siblings; null for a session or terminal not yet placed, and for other rows. */
	public function orderOfRow(key:String):Null<Int> {
		var place = places.get(key);
		return place == null ? null : place.order;
	}

	/** The rows directly in `group` (the workspace root for ROOT_GROUP), in the order the tree shows them. */
	public function siblings(group:String):Array<String> {
		var items = WorkspaceProtocol.isRoot(group) ? top : kids.get(WorkbenchRowKey.group(workspace, group));
		return items == null ? [] : items.copy();
	}

	/** The position after every placed row in `parent` (null for the workspace root), including hidden archived siblings: one step past the last, or 0 in a group with none. */
	public function nextOrder(parent:Null<String>):Int {
		var into = parent == null ? WorkspaceProtocol.ROOT_GROUP : parent;
		var last:Null<Int> = maxOrders.get(into);
		for (key => place in places) {
			var order = place.order;
			if (order != null && placedIn.get(key) == into && (last == null || order > last)) last = order;
		}
		return last == null ? 0 : Std.int(Math.min(WorkspaceProtocol.MAX_ORDER, last + WorkbenchOrder.STEP));
	}

	/** The folder `group` works in: its own or inherited, else `first`, the workspace's first folder. */
	public function directory(group:WorkspaceGroup, first:Null<String>):Null<String> {
		var folder = GroupFolders.nearest(groups, group);
		return folder == null ? first : folder;
	}
}

/** What a session or terminal row shows: its name, its state, the state as words, whether archived, and ephemeral terminal activity. */
typedef RowLabel = {name:String, state:String, text:String, archived:Bool, ?activity:Null<String>, ?isTerminal:Bool};

/** Descendant summary shown on parent session/terminal rows that own child rows. */
typedef RowRollup = {childCount:Int, runningChildren:Int, attentionChildren:Int};

/** Where a row sorts among its siblings: by position when it has one, then by kind, then by arrival. */
private class RowPlace {
	public final order:Null<Int>;
	final kind:Int;
	final arrival:Int;

	public function new(order:Null<Int>, kind:Int, arrival:Int) {
		this.order = order; this.kind = kind; this.arrival = arrival;
	}

	/** Placed rows first, by position; ties by kind (groups, terminals, sessions), then groups by id and the rest as they arrived. */
	public static function compare(a:RowPlace, b:RowPlace, keyA:String, keyB:String):Int {
		var left = a.order, right = b.order;
		if (left != null && right == null) return -1;
		if (left == null && right != null) return 1;
		if (left != null && right != null && left != right) return left - right;
		if (a.kind != b.kind) return a.kind - b.kind;
		return a.kind == 0 ? Reflect.compare(keyA, keyB) : a.arrival - b.arrival;
	}
}

/** What the layout rule needs of a session or terminal: where it goes, its parent lineage, and where it sorts. */
private typedef RowItem = {kind:WorkbenchRowKind, id:String, group:String, order:Null<Int>, parentRef:Null<String>, state:String, attention:Int};
