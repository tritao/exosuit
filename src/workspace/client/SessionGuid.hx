package workspace.client;

import workspace.service.WorkspaceAgentProtocol.AgentRecord;
import workspace.service.WorkspaceTerminalProtocol.TerminalRecord;

/**
	Resolves the raw harness conversation/session GUID for Agent Chat sessions and agent-harness terminals.

	Every non-null value returned satisfies `SessionIdDetector.validId` so it can be pasted directly into
	"Resume Session by ID…". Plain non-agent shell terminals and sessions that have not yet been assigned
	a harness GUID return `null`.
**/
class SessionGuid {
	/** Whether `provider` names an agent harness rather than a plain shell. */
	public static function isAgentProvider(provider:Null<String>):Bool
		return provider != null && StringTools.trim(provider).length > 0;

	/** Whether `record` represents an agent-harness terminal (as opposed to a plain shell terminal). */
	public static function isAgentTerminal(record:Null<TerminalRecord>):Bool
		return record != null && isAgentProvider(record.agentProvider);

	/** Returns the raw harness conversation GUID for an agent-harness terminal, or `null` for plain shells or unassigned sessions. */
	public static function fromTerminal(record:Null<TerminalRecord>):Null<String> {
		if (record == null || !isAgentProvider(record.agentProvider)) return null;
		var raw = record.agentSession;
		if (raw == null) return null;
		var trimmed = StringTools.trim(raw);
		return SessionIdDetector.validId(trimmed) ? trimmed : null;
	}

	/**
		Returns the raw harness conversation GUID for an Agent Chat session, or `null` when unavailable.

		Codex, Claude, Antigravity, and OpenCode store their GUID directly in `record.thread`.
		Pi Chat stores the absolute `.jsonl` session file path (e.g. `<dir>/<timestamp>_<guid>.jsonl`),
		from which the trailing GUID stem is extracted.
	**/
	public static function fromAgent(record:Null<AgentRecord>):Null<String> {
		if (record == null || record.thread == null) return null;
		var trimmed = StringTools.trim(record.thread);
		if (trimmed.length == 0) return null;
		if (SessionIdDetector.validId(trimmed)) return trimmed;
		if (record.provider == "pi") return extractPiSessionId(trimmed);
		return null;
	}

	static function extractPiSessionId(path:String):Null<String> {
		var normalized = StringTools.replace(path, "\\", "/");
		var slash = normalized.lastIndexOf("/");
		var base = slash >= 0 ? normalized.substr(slash + 1) : normalized;
		if (StringTools.endsWith(base, ".jsonl")) base = base.substr(0, base.length - 6);
		if (base.length == 0) return null;
		var underscore = base.lastIndexOf("_");
		if (underscore >= 0 && underscore + 1 < base.length) {
			var tail = base.substr(underscore + 1);
			if (SessionIdDetector.validId(tail)) return tail;
		}
		return SessionIdDetector.validId(base) ? base : null;
	}
}
