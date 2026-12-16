package workspace.client;

import haxe.io.Path;
import sys.FileSystem;

/** Result of read-only local session GUID detection across supported Exosuit harnesses. */
typedef SessionIdDetection = {
	/** Unambiguous detected provider (`"antigravity"`, `"claude"`, `"codex"`, `"pi"`, `"opencode"`), or null if 0 or >1 matched. */
	var provider:Null<String>;
	/** All providers whose local session storage contained this conversation ID. */
	var matches:Array<String>;
}

/**
	Read-only conversation GUID validator and local provider detector.

	Inspects only existing user-local harness session directories without creating or modifying any files.
**/
class SessionIdDetector {
	static inline final MAX_SCAN_DIRS = 256;

	/** Valid conversation/session ID safe to pass as a provider resume argument (`[0-9A-Za-z][0-9A-Za-z._-]{0,127}`). */
	public static function validId(id:Null<String>):Bool
		return id != null && ~/^[0-9A-Za-z][0-9A-Za-z._-]{0,127}$/.match(id);

	/** Normalizes a pasted GUID (trims whitespace and surrounding quotes/braces). */
	public static function normalize(raw:Null<String>):Null<String> {
		if (raw == null) return null;
		var s = StringTools.trim(raw);
		if (s.length >= 2) {
			var first = s.charAt(0);
			var last = s.charAt(s.length - 1);
			if ((first == "\"" && last == "\"") || (first == "'" && last == "'") || (first == "{" && last == "}")) {
				s = StringTools.trim(s.substr(1, s.length - 2));
			}
		}
		return validId(s) ? s : null;
	}

	/** Detects which local harness(es) own `id`. Never writes to disk. */
	public static function detect(id:String, ?homeOverride:String):SessionIdDetection {
		var matches:Array<String> = [];
		if (!validId(id)) return {provider: null, matches: matches};
		var home = homeOverride != null && homeOverride.length > 0 ? homeOverride : userHome();
		if (home == null || home.length == 0) return {provider: null, matches: matches};

		if (hasAntigravity(home, id)) matches.push("antigravity");
		if (hasClaude(home, id)) matches.push("claude");
		if (hasCodex(home, id)) matches.push("codex");
		if (hasPi(home, id)) matches.push("pi");
		if (hasOpenCode(home, id)) matches.push("opencode");
		return {
			provider: matches.length == 1 ? matches[0] : null,
			matches: matches
		};
	}

	static function userHome():Null<String> {
		if (Sys.systemName() == "Windows") {
			var up = Sys.getEnv("USERPROFILE");
			if (up != null && up.length > 0) return up;
		}
		var h = Sys.getEnv("HOME");
		return h != null && h.length > 0 ? h : null;
	}

	static function existsSafe(path:String):Bool {
		try return FileSystem.exists(path) catch (_:Dynamic) return false;
	}

	static function isDirSafe(path:String):Bool {
		try return FileSystem.exists(path) && FileSystem.isDirectory(path) catch (_:Dynamic) return false;
	}

	static function readDirSafe(path:String):Array<String> {
		try return FileSystem.readDirectory(path) catch (_:Dynamic) return [];
	}

	static function hasAntigravity(home:String, id:String):Bool {
		var base = Path.join([home, ".gemini", "antigravity-cli"]);
		if (!isDirSafe(base)) return false;
		if (isDirSafe(Path.join([base, "brain", id]))) return true;
		if (existsSafe(Path.join([base, "conversations", id + ".pb"]))) return true;
		if (existsSafe(Path.join([base, "conversations", id]))) return true;
		return false;
	}

	static function hasClaude(home:String, id:String):Bool {
		var configDir = Sys.getEnv("CLAUDE_CONFIG_DIR");
		var base = configDir != null && StringTools.trim(configDir).length > 0 ? StringTools.trim(configDir) : Path.join([home, ".claude"]);
		var projects = Path.join([base, "projects"]);
		if (!isDirSafe(projects)) return false;
		var target = id + ".jsonl";
		var scanned = 0;
		for (entry in readDirSafe(projects)) {
			if (++scanned > MAX_SCAN_DIRS) break;
			var dir = Path.join([projects, entry]);
			if (existsSafe(Path.join([dir, target]))) return true;
		}
		return false;
	}

	static function hasCodex(home:String, id:String):Bool {
		var codexHome = Sys.getEnv("CODEX_HOME");
		var base = codexHome != null && StringTools.trim(codexHome).length > 0 ? StringTools.trim(codexHome) : Path.join([home, ".codex"]);
		var sessions = Path.join([base, "sessions"]);
		if (!isDirSafe(sessions)) return false;
		var dirsScanned = 0;
		for (year in readDirSafe(sessions)) {
			var yDir = Path.join([sessions, year]);
			if (!isDirSafe(yDir)) continue;
			for (month in readDirSafe(yDir)) {
				var mDir = Path.join([yDir, month]);
				if (!isDirSafe(mDir)) continue;
				for (day in readDirSafe(mDir)) {
					if (++dirsScanned > MAX_SCAN_DIRS) return false;
					var dDir = Path.join([mDir, day]);
					if (!isDirSafe(dDir)) continue;
					for (file in readDirSafe(dDir)) {
						if (file.indexOf(id) >= 0 && StringTools.endsWith(file, ".jsonl")) return true;
					}
				}
			}
		}
		return false;
	}

	static function hasPi(home:String, id:String):Bool {
		var sessions = Path.join([home, ".pi", "agent", "sessions"]);
		if (!isDirSafe(sessions)) return false;
		var scanned = 0;
		for (entry in readDirSafe(sessions)) {
			if (++scanned > MAX_SCAN_DIRS) break;
			var dir = Path.join([sessions, entry]);
			if (!isDirSafe(dir)) continue;
			for (file in readDirSafe(dir)) {
				if (file.indexOf(id) >= 0 && StringTools.endsWith(file, ".jsonl")) return true;
			}
		}
		return false;
	}

	static function hasOpenCode(home:String, id:String):Bool {
		var xdg = Sys.getEnv("XDG_DATA_HOME");
		var dataHome = xdg != null && StringTools.trim(xdg).length > 0 ? StringTools.trim(xdg) : Path.join([home, ".local", "share"]);
		var storage = Path.join([dataHome, "opencode", "storage", "session"]);
		if (!isDirSafe(storage)) return false;
		var scanned = 0;
		for (entry in readDirSafe(storage)) {
			if (++scanned > MAX_SCAN_DIRS) break;
			var dir = Path.join([storage, entry]);
			if (!isDirSafe(dir)) continue;
			if (existsSafe(Path.join([dir, id + ".json"]))) return true;
			for (file in readDirSafe(dir)) {
				if (file.indexOf(id) >= 0 && StringTools.endsWith(file, ".json")) return true;
			}
		}
		return false;
	}
}
