package ui.shell.phone;

import workspace.sessions.SessionIndex;
import workspace.sessions.SessionIndex.SessionKind;
import workspace.sessions.SessionIndex.SessionQuery;
import workspace.sessions.SessionIndex.SessionSection;
import workspace.sessions.SessionIndex.SessionSectioning;

/**
	The list filters and per-revision query caches. They live in PhoneShell, not in a screen, so leaving a terminal
	returns to the list as it was (ADR 0007: scope is a filter, Back belongs to screens).
**/
class PhoneState {
	/** The workspace the list is scoped to; null is the whole machine (All sessions). */
	public var workspace:Null<String>;
	public var groups:Array<String> = [];
	public var kinds:Array<SessionKind> = [];
	public var workspaces:Array<String> = [];
	public var text:String = "";
	/** Collapsible search state for the workspace-scoped Sessions screen. */
	public var sessionsSearchOpen:Bool = false;
	public var sessionsSearchText:String = "";
	/** The Sessions screen's sectioning (Group or None) and the All sessions screen's (State, Workspace, Group, Day). */
	public var sessionsSectioning:SessionSectioning = Group;
	public var allSectioning:SessionSectioning = State;
	/** Section ids the person folded. */
	public final collapsed:Map<String, Bool> = [];
	/** Most-recently-opened session IDs (newest first) for the quick session switcher. */
	public final recentSessionIds:Array<String> = [];

	// ---- Query caches keyed by (index reference, index.revision, filter key)
	var cachedQueryIndex:Null<SessionIndex> = null;
	var cachedQueryRev:Int = -1;
	var cachedSessionsKey:String = "";
	var cachedSessionsResult:Null<Array<SessionSection>> = null;
	var cachedAllKey:String = "";
	var cachedAllResult:Null<Array<SessionSection>> = null;

	public function new() {}

	public function recordRecent(id:String):Void {
		if (id == null || id.length == 0) return;
		recentSessionIds.remove(id);
		recentSessionIds.unshift(id);
		if (recentSessionIds.length > 16) recentSessionIds.pop();
	}

	public function sessionsQuery():SessionQuery {
		return {
			workspaces: workspace == null ? [] : [workspace],
			groups: groups,
			kinds: kinds,
			text: sessionsSearchText,
			sectioning: sessionsSectioning
		};
	}

	public function allQuery():SessionQuery {
		return {
			workspaces: workspaces,
			groups: groups,
			kinds: kinds,
			text: text,
			sectioning: allSectioning
		};
	}

	function ensureQueryCache(index:SessionIndex):Void {
		if (cachedQueryIndex != index || cachedQueryRev != index.revision) {
			cachedQueryIndex = index;
			cachedQueryRev = index.revision;
			cachedSessionsResult = null;
			cachedAllResult = null;
		}
	}

	function filterKey(wsList:Array<String>, search:String, sectioning:SessionSectioning):String {
		var kindStrings = [for (k in kinds) (k : String)];
		return wsList.join(",") + "|" + groups.join(",") + "|" + kindStrings.join(",") + "|" + search + "|" + sectioningLabel(sectioning);
	}

	/** Cached `SessionIndex.query` + `SessionList.mergeByTitle` for the workspace-scoped Sessions screen. */
	public function querySessions(index:SessionIndex):Array<SessionSection> {
		ensureQueryCache(index);
		var wsList = workspace == null ? [] : [workspace];
		var key = filterKey(wsList, sessionsSearchText, sessionsSectioning);
		if (cachedSessionsResult != null && cachedSessionsKey == key) return cachedSessionsResult;
		cachedSessionsKey = key;
		cachedSessionsResult = SessionList.mergeByTitle(index.query(sessionsQuery()));
		return cachedSessionsResult;
	}

	/** Cached `SessionIndex.query` + `SessionList.mergeByTitle` for the AllSessions screen. */
	public function queryAll(index:SessionIndex):Array<SessionSection> {
		ensureQueryCache(index);
		var key = filterKey(workspaces, text, allSectioning);
		if (cachedAllResult != null && cachedAllKey == key) return cachedAllResult;
		cachedAllKey = key;
		cachedAllResult = SessionList.mergeByTitle(index.query(allQuery()));
		return cachedAllResult;
	}

	public function sessionCount(index:SessionIndex, workspaceId:Null<String>):Int {
		return PhoneCore.sessionCountIn(index, workspaceId);
	}

	public static function sectioningLabel(value:SessionSectioning):String
		return switch value {
			case None: "none";
			case Workspace: "workspace";
			case Group: "group";
			case State: "state";
			case Day: "day";
		};
}
