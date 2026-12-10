package workspace.provider;

/**
 * Lightweight per-session change counter bumped whenever a provider mutates a session's
 * conversation or view state. WorkspaceAgentService reads this in O(1) to emit coalesced
 * WorkspaceAgentProtocol.CHANGED hints to watching connections without polling providers.
 */
class AgentViewChanges {
	static final revisions:Map<String, Int> = [];

	/** Marks session `id` as changed (increments its monotonic revision). */
	public static function mark(id:Null<String>):Void {
		if (id == null || id.length == 0)
			return;
		var current = revisions.get(id);
		revisions.set(id, current == null ? 1 : current + 1);
	}

	/** Current monotonic revision for session `id` (0 if never marked). */
	public static function revision(id:String):Int {
		var current = revisions.get(id);
		return current == null ? 0 : current;
	}

	/** Removes tracking for a deleted session so the map stays bounded. */
	public static function forget(id:Null<String>):Void {
		if (id != null)
			revisions.remove(id);
	}
}
