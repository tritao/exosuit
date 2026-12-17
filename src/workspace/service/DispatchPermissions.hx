package workspace.service;

/**
	Cross-harness permission level mapping for `exosuit-dispatch` and terminal/chat launches.

	Normalizes provider-specific permission modes (`yolo`, `bypassPermissions`, `full-access`, `fullAccess`,
	`auto`, `workspace-write`, `acceptEdits`, `accept-edits`, `read-only`, `default`, `supervised`, `plan`)
	into a canonical tier and maps cleanly onto any target harness (Chat or Terminal).

	`FULL_ACCESS` ("full access auto") is the global default; `YOLO` (bypass/skip-permissions) is an explicit
	opt-in tier separate from `FULL_ACCESS`.
**/
class DispatchPermissions {
	public static inline final YOLO = "yolo";
	public static inline final FULL_ACCESS = "full-access";
	public static inline final WORKSPACE_WRITE = "workspace-write";
	public static inline final READ_ONLY = "read-only";
	public static inline final PLAN = "plan";
	/** Global default permission tier ("full access auto", never YOLO). */
	public static inline final DEFAULT_TIER = FULL_ACCESS;

	/** Normalizes a provider-native or user-specified permission mode into a canonical tier; fails closed to READ_ONLY on unknown inputs. */
	public static function canonical(mode:Null<String>):String {
		if (mode == null) return READ_ONLY;
		var normalized = StringTools.trim(mode).toLowerCase();
		return switch normalized {
			case "yolo", "bypass", "bypasspermissions", "bypass-permissions", "dangerously-skip-permissions", "unrestricted":
				YOLO;
			case "full-access", "fullaccess", "full", "auto", "full-access-auto", "full-auto":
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

	/** Numeric privilege rank (`plan < read-only < workspace-write < full-access < yolo`). */
	public static function rank(mode:Null<String>):Int {
		return switch canonical(mode) {
			case PLAN: 0;
			case READ_ONLY: 1;
			case WORKSPACE_WRITE: 2;
			case FULL_ACCESS: 3;
			case YOLO: 4;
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
					case YOLO, FULL_ACCESS: "full-access";
					case WORKSPACE_WRITE: "workspace-write";
					default: "read-only";
				};
			case "claude":
				switch tier {
					case YOLO: "bypassPermissions";
					case FULL_ACCESS: "auto";
					case WORKSPACE_WRITE: "acceptEdits";
					case PLAN: "plan";
					default: "default";
				};
			case "pi":
				switch tier {
					case YOLO, FULL_ACCESS: "fullAccess";
					default: "supervised";
				};
			case "antigravity":
				switch tier {
					case YOLO, FULL_ACCESS: "auto";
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
				switch tier {
					case YOLO: ["--permission-mode", "bypassPermissions"];
					case FULL_ACCESS: ["--permission-mode", "auto"];
					case WORKSPACE_WRITE: ["--permission-mode", "acceptEdits"];
					case PLAN: ["--permission-mode", "plan"];
					default: [];
				};
			case "codex":
				switch tier {
					case YOLO: ["--dangerously-bypass-approvals-and-sandbox"];
					case FULL_ACCESS: ["-s", "danger-full-access", "-a", "on-request", "-c", "approvals_reviewer=\"auto_review\""];
					case WORKSPACE_WRITE: ["-s", "workspace-write", "-a", "on-request"];
					default: ["-s", "read-only", "-a", "on-request"];
				};
			case "antigravity":
				switch tier {
					case YOLO: ["--dangerously-skip-permissions"];
					case FULL_ACCESS: ["--mode", "auto"];
					case WORKSPACE_WRITE: ["--mode", "accept-edits"];
					case PLAN: ["--mode", "plan"];
					default: [];
				};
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
