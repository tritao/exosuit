package workspace.service;

/**
	Parsed parent/child reference for cross-mode session lineage (`"a:<id>"` for Chat agent sessions,
	`"t:<id>"` for Terminal sessions).
**/
typedef SessionRef = {
	/** `"agent"` or `"terminal"`. */
	var kind:String;
	var id:String;
}

/**
	Cycle-safe parent-child lineage helpers shared by workspace services, `exohost`, and Workbench UI.

	Lineage references use `"a:<id>"` (agent/chat session) and `"t:<id>"` (terminal), independent of
	workspace ids so records stay portable across catalogs and snapshots.
**/
class SessionLineage {
	public static inline final MAX_ID_LENGTH = 128;
	public static inline final MAX_DEPTH = 64;
	public static inline final MAX_DESCENDANTS = 256;

	public static function agentRef(id:String):String
		return "a:" + id;

	public static function terminalRef(id:String):String
		return "t:" + id;

	/** Parses `"a:<id>"` or `"t:<id>"`; returns null for null, empty, or malformed references. */
	public static function parseRef(ref:Null<String>):Null<SessionRef> {
		if (ref == null || ref.length < 3 || ref.charAt(1) != ":") return null;
		var prefix = ref.charAt(0);
		if (prefix != "a" && prefix != "t") return null;
		var id = ref.substring(2);
		if (id.length == 0 || id.length > MAX_ID_LENGTH) return null;
		for (i in 0...id.length) {
			var c = StringTools.fastCodeAt(id, i);
			if (c < 32 || c == 127) return null;
		}
		return {kind: prefix == "a" ? "agent" : "terminal", id: id};
	}

	/** Null is valid (root item without a parent); non-null must parse as `"a:<id>"` or `"t:<id>"`. */
	public static function validRef(ref:Null<String>):Bool
		return ref == null || parseRef(ref) != null;

	/**
		Normalizes an optional `parentRef` patch value: null means "unchanged", empty string clears to null,
		otherwise validates and returns the reference. Throws nothing; check `validPatch` first.
	**/
	public static function validPatch(ref:Null<String>):Bool
		return ref == null || ref == "" || parseRef(ref) != null;

	public static function applyPatch(current:Null<String>, patch:Null<String>):Null<String> {
		if (patch == null) return current;
		return patch == "" ? null : patch;
	}

	/**
		Returns the ancestor chain above `ref` (nearest parent first), stopping on null, missing parent,
		a cycle, or `limit` steps.
	**/
	public static function ancestors(ref:String, parentOf:String -> Null<String>, limit:Int = MAX_DEPTH):Array<String> {
		var result:Array<String> = [];
		var seen:Map<String, Bool> = [ref => true];
		var cursor = parentOf(ref);
		var steps = 0;
		while (cursor != null && steps < limit) {
			if (seen.exists(cursor)) break;
			seen.set(cursor, true);
			result.push(cursor);
			cursor = parentOf(cursor);
			steps++;
		}
		return result;
	}

	/**
		Whether attaching `ref` under `candidateParent` would create a cycle (including self-parenting)
		or exceed `limit` depth.
	**/
	public static function inCycle(ref:String, candidateParent:Null<String>, parentOf:String -> Null<String>, limit:Int = MAX_DEPTH):Bool {
		if (candidateParent == null) return false;
		if (candidateParent == ref) return true;
		var seen:Map<String, Bool> = [ref => true];
		var cursor:Null<String> = candidateParent;
		var steps = 0;
		while (cursor != null) {
			if (seen.exists(cursor) || ++steps > limit) return true;
			seen.set(cursor, true);
			cursor = parentOf(cursor);
		}
		return false;
	}

	/**
		Collects all descendants of `rootRef` in breadth-first (parent-before-child) order, guarded against
		cycles and bounded by `limit`. `rootRef` itself is not included.
	**/
	public static function descendants(rootRef:String, childrenOf:String -> Array<String>, limit:Int = MAX_DESCENDANTS):Array<String> {
		var result:Array<String> = [];
		var seen:Map<String, Bool> = [rootRef => true];
		var queue:Array<String> = [rootRef];
		var head = 0;
		while (head < queue.length && result.length < limit) {
			var current = queue[head++];
			var kids = childrenOf(current);
			if (kids == null) continue;
			for (child in kids) {
				if (child == null || seen.exists(child)) continue;
				seen.set(child, true);
				result.push(child);
				queue.push(child);
				if (result.length >= limit) break;
			}
		}
		return result;
	}

	/**
		Collects all descendants of `rootRef` in bottom-up (leaves-first) order for safe cascade stop/delete.
	**/
	public static function descendantsBottomUp(rootRef:String, childrenOf:String -> Array<String>, limit:Int = MAX_DESCENDANTS):Array<String> {
		var topDown = descendants(rootRef, childrenOf, limit);
		topDown.reverse();
		return topDown;
	}
}
