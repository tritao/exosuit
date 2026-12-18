package ui;

import exohost.MachineCatalog.MachineWorkspace;
import workspace.service.WorkspaceAgentProtocol.AgentCatalog;
import workspace.service.WorkspaceArchive;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol.TerminalCatalog;

/** One write that puts a row at `order` in `group` (the workspace root for ROOT_GROUP). */
typedef PlaceStep = {
	var key:String;
	var group:String;
	var order:Int;
}

/** Where a drop between rows lands, and the writes that make it so; `refusal` is set instead of steps when the client may not make them. */
typedef Placement = {
	/** The row the dropped rows go before or after; an expanded group's lower edge is its first child's upper edge. */
	var anchor:String;
	var after:Bool;
	var steps:Array<PlaceStep>;
	/** Selected rows that cannot go there, and so stay put. */
	var skipped:Int;
	/** Why the drop is refused, when its writes include rows this client may not change; the steps are then empty. */
	var refusal:Null<String>;
}

/** Where a workspace drag would land between active workspaces (resolved cheaply on PointerMove). */
typedef WorkspaceDrop = {
	var anchor:String;
	var visualAfter:Bool;
	var targetId:String;
	var insertAfter:Bool;
}

/**
	Re-ordering policy: pure functions of one workspace's rows and its current catalogs, evaluated at release as well as while
	dragging. Positions are spaced `STEP` apart, so a move writes only the moved rows, at the middle between their new
	neighbours. Siblings are renumbered with that spacing only when no gap is left there, or a neighbour has no position
	yet, and then only the rows whose group or number changes are written. Only rows the client may write are planned;
	a placement that needs another write is refused.
**/
class WorkbenchOrder {
	/** The distance between neighbouring positions after a renumbering, and the room appended rows are given. */
	public static inline final STEP = 1024;

	/** O(W) zero-alloc check: whether moving active `sourceId` before/after active `targetId` leaves active order unchanged. */
	public static function isWorkspaceReorderNoOp(workspaces:Array<MachineWorkspace>, sourceId:String, targetId:String, after:Bool):Bool {
		if (sourceId == targetId) return true;
		var sourceIdx = -1, targetIdx = -1, activeIdx = 0;
		for (w in workspaces) {
			if (w.archived == true) continue;
			if (w.id == sourceId) sourceIdx = activeIdx;
			else if (w.id == targetId) targetIdx = activeIdx;
			activeIdx++;
		}
		if (activeIdx < 2 || sourceIdx < 0 || targetIdx < 0) return true;
		return (!after && targetIdx == sourceIdx + 1) || (after && targetIdx == sourceIdx - 1);
	}

	/** Splices `nextActive` back into the active slots of `workspaces`, keeping archived workspaces at their exact indices. */
	public static function mergeActiveWorkspaceOrder(workspaces:Array<MachineWorkspace>, nextActive:Array<String>):Array<String> {
		var result:Array<String> = [];
		var activePos = 0;
		for (w in workspaces) {
			if (w.archived == true) result.push(w.id);
			else if (activePos < nextActive.length) result.push(nextActive[activePos++]);
		}
		while (activePos < nextActive.length) result.push(nextActive[activePos++]);
		return result;
	}

	/** Computes the full ordered workspace IDs for moving active `sourceId` before/after active `targetId`, or null if no-op. */
	public static function reorderWorkspaces(workspaces:Array<MachineWorkspace>, sourceId:String, targetId:String, after:Bool):Null<Array<String>> {
		if (isWorkspaceReorderNoOp(workspaces, sourceId, targetId, after)) return null;
		var activeIds = [for (w in workspaces) if (w.archived != true) w.id];
		var nextActive = sequence(activeIds, [sourceId], targetId, after);
		return mergeActiveWorkspaceOrder(workspaces, nextActive);
	}

	/** Computes the full ordered workspace IDs for nudging active `sourceId` by `delta` (-1/+1), or null at boundary. */
	public static function nudgeWorkspaceOrder(workspaces:Array<MachineWorkspace>, sourceId:String, delta:Int):Null<Array<String>> {
		var activeIds = [for (w in workspaces) if (w.archived != true) w.id];
		var at = activeIds.indexOf(sourceId), to = at + delta;
		if (at < 0 || to < 0 || to >= activeIds.length) return null;
		var nextActive = sequence(activeIds, [sourceId], activeIds[to], delta > 0);
		return mergeActiveWorkspaceOrder(workspaces, nextActive);
	}

	/** `siblings` with `moving` (in the order given) taken out and put before or after `anchor`, which is not among them. */
	public static function sequence(siblings:Array<String>, moving:Array<String>, anchor:String, after:Bool):Array<String> {
		var rest = siblings.filter(function(key) return moving.indexOf(key) < 0);
		var at = rest.indexOf(anchor);
		if (at < 0) at = rest.length;
		else if (after) at++;
		return rest.slice(0, at).concat(moving).concat(rest.slice(at));
	}

	/**
		The placement that puts `keys` before or after `anchor`, in the anchor's group; null when nothing can go there or
		every row is already in place. Rows that cannot move (a session of another workspace, a group into its own
		contents) are left out and counted in `skipped`.
	**/
	public static function plan(rows:WorkbenchRows, catalog:TerminalCatalog, agents:Null<AgentCatalog>, keys:Array<String>, anchor:String,
			after:Bool, writable:String->Bool):Null<Placement> {
		var destination = rows.groupOfRow(anchor);
		if (destination == null || !WorkspaceProtocol.knownGroup(destination, catalog.groups)
			|| WorkspaceArchive.isGroupArchived(destination, catalog.groups) || rows.isArchived(anchor)) return null;
		var anchorParent = rows.parentOfRow(anchor);
		var anchorParentParsed = WorkbenchRowKey.parse(anchorParent);
		var insideItemParent = anchorParentParsed != null && anchorParentParsed.kind != WorkbenchRowKind.Group;
		var parent = WorkspaceProtocol.parentFor(destination), moving:Array<String> = [];
		for (key in keys) {
			if (key == anchor || moving.indexOf(key) >= 0) continue;
			var keyParent = rows.parentOfRow(key);
			var keyParentParsed = WorkbenchRowKey.parse(keyParent);
			var keyInsideItemParent = keyParentParsed != null && keyParentParsed.kind != WorkbenchRowKind.Group;
			// Child rows nested under a session/terminal reorder only among their own parent's children.
			if (insideItemParent != keyInsideItemParent || (insideItemParent && keyParent != anchorParent)) continue;
			if (writable(key) && canPlace(rows, catalog, agents, key, destination, parent)) moving.push(key);
		}
		var skipped = Lambda.count(keys, function(key) return key != anchor) - moving.length;
		if (moving.length == 0) return null;
		var current = rows.siblingsOf(anchor);
		var shown = sequence(current, moving, anchor, after);
		var first = shown.indexOf(moving[0]);
		var left = first > 0 ? shown[first - 1] : null, right = first + moving.length < shown.length ? shown[first + moving.length] : null;
		var steps:Array<PlaceStep> = [];
		var targets = gap(rows, left, right, moving.length);
		if (targets != null) {
			if (inPlace(rows, destination, moving, current, shown, left, right)) return null;
			for (index in 0...moving.length) {
				var key = moving[index];
				if (rows.groupOfRow(key) != destination || rows.orderOfRow(key) != targets[index]) steps.push({key: key, group: destination, order: targets[index]});
			}
		} else {
			// No room between the neighbours, or one has no position: number every sibling with room again.
			var step = Std.int(Math.max(1, Math.min(STEP, WorkspaceProtocol.MAX_ORDER / Math.max(1, shown.length))));
			for (index in 0...shown.length) {
				var key = shown[index], order = index * step;
				if (rows.groupOfRow(key) != destination || rows.orderOfRow(key) != order) steps.push({key: key, group: destination, order: order});
			}
		}
		if (steps.length == 0) return null;
		var blocked = steps.filter(function(step) return !writable(step.key)).length;
		if (blocked > 0)
			return {anchor: anchor, after: after, steps: [], skipped: skipped,
				refusal: "That place needs " + blocked + " other " + (blocked == 1 ? "row" : "rows") + " renumbered, which you can't change"};
		return {anchor: anchor, after: after, steps: steps, skipped: skipped, refusal: null};
	}

	/**
		`count` positions that sort between `left` and `right` (rows beside the moved ones, null at an end), spread evenly; null when
		there is no room, or `left` has no position (rows without one sort after every row with one).
	**/
	static function gap(rows:WorkbenchRows, left:Null<String>, right:Null<String>, count:Int):Null<Array<Int>> {
		var low:Null<Int> = left == null ? null : rows.orderOfRow(left), high:Null<Int> = right == null ? null : rows.orderOfRow(right);
		if (left != null && low == null) return null;
		if (high != null) {
			var from:Int = low == null ? -1 : low, room:Int = high - from;
			if (room < count + 1) return null;
			return [for (index in 0...count) from + Std.int(room / (count + 1) * (index + 1))];
		}
		var start:Int = low == null ? -STEP : low, last = start + STEP * count;
		if (last > WorkspaceProtocol.MAX_ORDER) return null;
		return [for (index in 0...count) start + STEP * (index + 1)];
	}

	/** Whether dropping already leaves the rows where they sort: the same sequence, their positions between the neighbours', in order. */
	static function inPlace(rows:WorkbenchRows, destination:String, moving:Array<String>, current:Array<String>, shown:Array<String>,
			left:Null<String>, right:Null<String>):Bool {
		if (current.join(",") != shown.join(",")) return false;
		var low:Null<Int> = left == null ? null : rows.orderOfRow(left), high:Null<Int> = right == null ? null : rows.orderOfRow(right);
		var previous:Int = left == null ? -1 : low == null ? -1 : low;
		for (key in moving) {
			var order = rows.orderOfRow(key);
			if (rows.groupOfRow(key) != destination) return false;
			if (order == null) {
				// A row without a position sorts after every placed one, so it is in place only among such rows.
				if (left != null && low != null && right != null && high != null) return false;
				continue;
			}
			if (order <= previous || (high != null && order >= high)) return false;
			previous = order;
		}
		return true;
	}

	static function canPlace(rows:WorkbenchRows, catalog:TerminalCatalog, agents:Null<AgentCatalog>, key:String, destination:String,
			parent:Null<String>):Bool {
		var row = WorkbenchRowKey.parse(key);
		if (row == null || rows.groupOfRow(key) == null || rows.isArchived(key)
			|| WorkspaceArchive.isGroupArchived(destination, catalog.groups)) return false;
		return switch row.kind {
			case WorkbenchRowKind.Group:
				var group = rows.groups.get(row.id);
				group != null && (group.parent == parent || GroupContextActions.canParent(row.id, parent, catalog.groups));
			case WorkbenchRowKind.Terminal: true;
			case WorkbenchRowKind.Agent: agents != null && agents.instance == catalog.instance && agents.root == catalog.workspaceRoot;
		};
	}
}
