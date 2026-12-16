package ui;

import workspace.service.SessionLineage;
import workspace.service.WorkspaceTerminalProtocol.TerminalCatalog;
import workspace.service.WorkspaceAgentProtocol.AgentCatalog;
import workspace.service.WorkspaceArchive;
import workspace.service.WorkspaceProtocol;

/** Pure policy evaluated against the current workspace snapshot, including at release. */
class WorkbenchDropRules {
	/**
		Where a drop onto `target` puts things: a group's id, the workspace root for `rootRow` (the workspace's row; null
		when its rows are not under one), or null for a row that takes no drops.
	**/
	public static function destination(target:String, rootRow:Null<String>):Null<String>
		return rootRow != null && target == rootRow ? WorkspaceProtocol.ROOT_GROUP : WorkbenchRowKey.idOf(target, WorkbenchRowKind.Group);

	/**
		The zone of a row `offset` pixels below its centre. A row that takes drops (a group) gives its upper and lower
		quarters to the edges and the middle to a move into it; any other row is split in halves.
	**/
	public static function zone(offset:Float, height:Float, takesDrops:Bool):WorkbenchDropZone {
		if (Math.isNaN(offset) || height <= 0) return takesDrops ? WorkbenchDropZone.Into : WorkbenchDropZone.After;
		var edge = takesDrops ? height / 4 : 0.0;
		return offset < -edge ? WorkbenchDropZone.Before : offset > edge ? WorkbenchDropZone.After : takesDrops ? WorkbenchDropZone.Into : WorkbenchDropZone.After;
	}

	/** Whether `source` may move into `target`, a group or the root row of the same workspace, by that workspace's lists. */
	public static function canDrop(source:String, target:String, catalog:TerminalCatalog, agents:Null<AgentCatalog>, rootRow:Null<String>):Bool {
		var into = destination(target, rootRow), row = WorkbenchRowKey.parse(source), onto = WorkbenchRowKey.parse(target);
		if (into == null || row == null || (onto != null && onto.workspace != row.workspace)
			|| !WorkspaceProtocol.knownGroup(into, catalog.groups)
			|| WorkspaceArchive.isGroupArchived(into, catalog.groups)) return false;
		var id = row.id, parent = WorkspaceProtocol.parentFor(into);
		switch row.kind {
			case WorkbenchRowKind.Group:
				if (WorkspaceArchive.isGroupArchived(id, catalog.groups)) return false;
				for (group in catalog.groups) if (group.id == id)
					return group.parent != parent && (parent == null || GroupContextActions.canParent(id, parent, catalog.groups));
			case WorkbenchRowKind.Terminal:
				for (terminal in catalog.terminals) if (terminal.id == id)
					return !WorkspaceArchive.isItemArchived(terminal.archived, terminal.group, catalog.groups)
						&& terminal.group != into && !hasLiveParent(terminal.parentRef, catalog, agents);
			case WorkbenchRowKind.Agent:
				if (agents != null && agents.instance == catalog.instance && agents.root == catalog.workspaceRoot)
					for (agent in agents.records) if (agent.id == id)
						return !WorkspaceArchive.isItemArchived(agent.archived, agent.group, catalog.groups)
							&& agent.group != into && !hasLiveParent(agent.parentRef, catalog, agents);
		}
		return false;
	}

	static function hasLiveParent(parentRef:Null<String>, catalog:TerminalCatalog, agents:Null<AgentCatalog>):Bool {
		var parsed = SessionLineage.parseRef(parentRef);
		if (parsed == null) return false;
		if (parsed.kind == "terminal") {
			for (t in catalog.terminals) if (t.id == parsed.id) return true;
			return false;
		}
		if (agents != null) {
			for (a in agents.records) if (a.id == parsed.id) return true;
		}
		return false;
	}
}
