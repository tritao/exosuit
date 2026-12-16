package workspace.service;

/**
	Cross-harness permission level mapping for `exosuit-dispatch`.

	Normalizes provider-specific permission modes (`full-access`, `bypassPermissions`, `fullAccess`, `auto`,
	`workspace-write`, `acceptEdits`, `accept-edits`, `read-only`, `default`, `supervised`, `plan`) into a
	canonical tier and maps cleanly onto any target harness (Chat or Terminal).
**/
class DispatchPermissions {
	public static inline final FULL_ACCESS = "full-access";
	public static inline final WORKSPACE_WRITE = "workspace-write";
	public static inline final READ_ONLY = "read-only";
	public static inline final PLAN = "plan";

	/** Normalizes a provider-native or user-specified permission mode into a canonical tier; fails closed to READ_ONLY on unknown inputs. */
	public static function canonical(mode:Null<String>):String {
		if (mode == null) return READ_ONLY;
		var normalized = StringTools.trim(mode).toLowerCase();
		return switch normalized {
			case "full-access", "fullaccess", "full", "auto", "bypasspermissions", "bypass-permissions", "yolo", "unrestricted":
				FULL_ACCESS;
			case "workspace-write", "workspacewrite", "acceptedits", "accept-edits", "edit", "edits", "write":
				WORKSPACE_WRITE;
			case "plan":
				PLAN;
			case "read-only", "readonly", "default", "supervised", "safe", "ask":
				READ_ONLY;
			default:
				READ_ONLY;
		};
	}

	/** Numeric privilege rank for non-escalation checks (`plan < read-only < workspace-write < full-access`). */
	public static function rank(mode:Null<String>):Int {
		return switch canonical(mode) {
			case PLAN: 0;
			case READ_ONLY: 1;
			case WORKSPACE_WRITE: 2;
			case FULL_ACCESS: 3;
			default: 1;
		};
	}

	/** Whether `requested` exceeds the privilege tier allowed by `ceiling`. */
	public static function exceeds(requested:Null<String>, ceiling:Null<String>):Bool {
		if (requested == null || StringTools.trim(requested) == "" || ceiling == null || StringTools.trim(ceiling) == "")
			return false;
		return rank(requested) > rank(ceiling);
	}

	/** Maps a canonical or provider-native permission level to the target Chat provider's `permissionProfile`. */
	public static function forChatProvider(provider:String, permission:Null<String>):String {
		var tier = canonical(permission);
		var p = provider == null ? "codex" : provider.toLowerCase();
		return switch p {
			case "codex":
				switch tier {
					case FULL_ACCESS: "full-access";
					case WORKSPACE_WRITE: "workspace-write";
					default: "read-only";
				};
			case "claude":
				switch tier {
					case FULL_ACCESS: "bypassPermissions";
					case WORKSPACE_WRITE: "acceptEdits";
					case PLAN: "plan";
					default: "default";
				};
			case "pi":
				switch tier {
					case FULL_ACCESS: "fullAccess";
					default: "supervised";
				};
			case "antigravity":
				switch tier {
					case FULL_ACCESS: "auto";
					case WORKSPACE_WRITE: "accept-edits";
					case PLAN: "plan";
					default: "default";
				};
			case "opencode":
				"default";
			default:
				tier;
		};
	}

	/** Maps a canonical or provider-native permission level to CLI flags for a Terminal provider launch. */
	public static function forTerminalArgs(provider:Null<String>, permission:Null<String>):Array<String> {
		if (provider == null || permission == null || StringTools.trim(permission) == "") return [];
		var tier = canonical(permission);
		return switch provider.toLowerCase() {
			case "claude":
				var mode = forChatProvider("claude", tier);
				mode == "default" ? [] : ["--permission-mode", mode];
			case "codex":
				switch tier {
					case FULL_ACCESS: ["-s", "danger-full-access", "-a", "never"];
					case WORKSPACE_WRITE: ["-s", "workspace-write", "-a", "on-request"];
					default: ["-s", "read-only", "-a", "on-request"];
				};
			case "antigravity":
				var mode = forChatProvider("antigravity", tier);
				mode == "default" ? [] : ["--mode", mode];
			default:
				[];
		};
	}

	/** Extracts a Chat `AgentRecord`'s effective permission string across all providers. */
	public static function ofAgentRecord(record:WorkspaceAgentProtocol.AgentRecord):Null<String> {
		if (record == null) return null;
		if (record.permissionProfile != null && record.permissionProfile != "") return record.permissionProfile;
		if (record.permissionMode != null && record.permissionMode != "") return record.permissionMode;
		return null;
	}
}
