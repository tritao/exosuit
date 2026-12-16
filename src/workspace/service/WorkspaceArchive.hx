package workspace.service;

import workspace.service.WorkspaceProtocol.WorkspaceGroup;

/**
	Effective archive state across groups, terminals and agent sessions.

	Archiving a parent group sets `archived = true` only on that group; descendants and items inside it become
	effectively archived while keeping their own explicit `archived` flags intact, so unarchiving the parent restores
	active children without unarchiving explicitly archived ones. All walks are cycle-safe.
**/
class WorkspaceArchive {
	/** Whether `groupId` or any non-cyclic ancestor in `groups` has `archived == true`. */
	public static function isGroupArchived(groupId:Null<String>, groups:Array<WorkspaceGroup>):Bool {
		if (groupId == null || WorkspaceProtocol.isRoot(groupId) || groups == null || groups.length == 0)
			return false;
		return isGroupArchivedInMap(groupId, GroupFolders.byId(groups));
	}

	static function walkArchived(current:Null<WorkspaceGroup>, groups:Map<String, WorkspaceGroup>, skipId:Null<String>):Bool {
		var seen:Map<String, Bool> = [];
		if (skipId != null)
			seen.set(skipId, true);
		while (current != null) {
			if (seen.exists(current.id))
				return false;
			seen.set(current.id, true);
			if (current.archived == true)
				return true;
			current = current.parent == null ? null : groups.get(current.parent);
		}
		return false;
	}

	/** Map-based overload of `isGroupArchived` to avoid repeated map construction in hot loops. */
	public static function isGroupArchivedInMap(groupId:Null<String>, groups:Map<String, WorkspaceGroup>):Bool {
		if (groupId == null || WorkspaceProtocol.isRoot(groupId) || groups == null)
			return false;
		return walkArchived(groups.get(groupId), groups, null);
	}

	/** Whether any non-cyclic strict ancestor of `groupId` in `groups` has `archived == true`. */
	public static function hasArchivedAncestor(groupId:Null<String>, groups:Array<WorkspaceGroup>):Bool {
		if (groupId == null || WorkspaceProtocol.isRoot(groupId) || groups == null || groups.length == 0)
			return false;
		return hasArchivedAncestorInMap(groupId, GroupFolders.byId(groups));
	}

	/** Map-based overload of `hasArchivedAncestor`. */
	public static function hasArchivedAncestorInMap(groupId:Null<String>, groups:Map<String, WorkspaceGroup>):Bool {
		if (groupId == null || WorkspaceProtocol.isRoot(groupId) || groups == null)
			return false;
		var start = groups.get(groupId);
		if (start == null || start.parent == null)
			return false;
		return walkArchived(groups.get(start.parent), groups, start.id);
	}

	/** Whether an item (terminal or agent session) is archived directly or via its group/ancestors. */
	public static function isItemArchived(archived:Null<Bool>, groupId:Null<String>, groups:Array<WorkspaceGroup>):Bool
		return archived == true || isGroupArchived(groupId, groups);

	/** Map-based overload of `isItemArchived`. */
	public static function isItemArchivedInMap(archived:Null<Bool>, groupId:Null<String>, groups:Map<String, WorkspaceGroup>):Bool
		return archived == true || isGroupArchivedInMap(groupId, groups);

	/**
		Cycle-safe walk across `parentRef` lineage (`"a:<id>"` / `"t:<id>"`): whether `ref` itself or any ancestor
		is archived according to `directArchived` (which should include direct flag + group archive).
	**/
	public static function isRefOrAncestorArchived(ref:Null<String>, directArchived:String -> Bool, parentOf:String -> Null<String>):Bool {
		var cursor = ref;
		var seen:Map<String, Bool> = [];
		while (cursor != null && !seen.exists(cursor)) {
			seen.set(cursor, true);
			if (directArchived(cursor)) return true;
			cursor = parentOf(cursor);
		}
		return false;
	}

	/** Cycle-safe walk across strict `parentRef` ancestors of `ref`: whether any ancestor is archived. */
	public static function hasArchivedParentRef(ref:Null<String>, directArchived:String -> Bool, parentOf:String -> Null<String>):Bool {
		if (ref == null) return false;
		var parent = parentOf(ref);
		if (parent == null || parent == ref) return false;
		var seen:Map<String, Bool> = [ref => true];
		var cursor:Null<String> = parent;
		while (cursor != null && !seen.exists(cursor)) {
			seen.set(cursor, true);
			if (directArchived(cursor)) return true;
			cursor = parentOf(cursor);
		}
		return false;
	}
}
