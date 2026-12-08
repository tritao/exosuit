package workspace.provider;

import haxe.io.Path;
import process.ExecutablePath;
import sys.FileSystem;

typedef AcpProviderConfig = {
	var kind:String;
	var displayName:String;
	var defaultCommand:String;
	@:optional var fallbackCommands:Null<Array<String>>;
	var envBinaryVar:String;
	@:optional var envScriptVar:Null<String>;
	var args:Array<String>;
	@:optional var env:Null<Map<String, String>>;
	@:optional var supportsImages:Null<Bool>;
	@:optional var defaultPermissionMode:Null<String>;
	@:optional var permissionModes:Null<Array<String>>;
	@:optional var requestTimeoutMs:Null<Float>;
}

/**
 * Declarative specification for an Agent Client Protocol (ACP v1) CLI provider.
 * Adding another ACP-speaking CLI (e.g. OpenCode) requires only a small factory spec.
 */
class AcpProviderSpec {
	public final kind:String;
	public final displayName:String;
	public final defaultCommand:String;
	public final fallbackCommands:Array<String>;
	public final envBinaryVar:String;
	public final envScriptVar:Null<String>;
	public final args:Array<String>;
	public final env:Null<Map<String, String>>;
	public final supportsImages:Bool;
	public final defaultPermissionMode:String;
	public final permissionModes:Array<String>;
	public final requestTimeoutMs:Float;

	public function new(config:AcpProviderConfig) {
		this.kind = config.kind;
		this.displayName = config.displayName;
		this.defaultCommand = config.defaultCommand;
		this.fallbackCommands = config.fallbackCommands == null ? [] : config.fallbackCommands.copy();
		this.envBinaryVar = config.envBinaryVar;
		this.envScriptVar = config.envScriptVar;
		this.args = config.args == null ? [] : config.args.copy();
		this.env = config.env == null ? null : config.env.copy();
		this.supportsImages = config.supportsImages == null ? true : config.supportsImages;
		this.defaultPermissionMode = config.defaultPermissionMode == null ? "default" : config.defaultPermissionMode;
		this.permissionModes = config.permissionModes == null ? [] : config.permissionModes.copy();
		this.requestTimeoutMs = config.requestTimeoutMs == null ? 60000.0 : config.requestTimeoutMs;
	}

	static function findOnPath(name:String):Null<String> {
		if (name == null || name == "") return null;
		if (Sys.systemName() == "Windows") {
			var resolved = ExecutablePath.resolve(name);
			return (resolved != name || FileSystem.exists(resolved)) ? resolved : null;
		}
		if (name.indexOf("/") >= 0) return FileSystem.exists(name) && !FileSystem.isDirectory(name) ? name : null;
		var path = Sys.getEnv("PATH");
		if (path == null) return null;
		for (directory in path.split(":")) {
			if (directory == "") continue;
			var candidate = Path.join([directory, name]);
			if (FileSystem.exists(candidate) && !FileSystem.isDirectory(candidate)) return candidate;
		}
		return null;
	}

	/** Resolves the binary command from explicit override, environment override, or spec default/fallbacks. */
	public function resolveExecutable(?overrideExecutable:String):String {
		if (overrideExecutable != null && StringTools.trim(overrideExecutable) != "")
			return ExecutablePath.resolve(StringTools.trim(overrideExecutable));
		if (envBinaryVar != null && envBinaryVar != "") {
			var configured = Sys.getEnv(envBinaryVar);
			if (configured != null && StringTools.trim(configured) != "")
				return ExecutablePath.resolve(StringTools.trim(configured));
		}
		var primary = findOnPath(defaultCommand);
		if (primary != null) return primary;
		for (fallback in fallbackCommands) {
			var found = findOnPath(fallback);
			if (found != null) return found;
		}
		return ExecutablePath.resolve(defaultCommand);
	}

	/** Resolves an optional script prefix argument (e.g. python harness in tests). */
	public function resolvePrefix(?overrideScript:String):Array<String> {
		if (overrideScript != null && overrideScript != "") return [overrideScript];
		if (envScriptVar != null && envScriptVar != "") {
			var configured = Sys.getEnv(envScriptVar);
			if (configured != null && configured != "") return [configured];
		}
		return [];
	}

	/** Built-in ACP v1 specification for Antigravity CLI (`agy acp`). */
	public static function antigravity():AcpProviderSpec {
		return new AcpProviderSpec({
			kind: "antigravity",
			displayName: "Antigravity",
			defaultCommand: "agy",
			fallbackCommands: ["antigravity"],
			envBinaryVar: "EXOSUIT_ANTIGRAVITY_BIN",
			envScriptVar: "EXOSUIT_ANTIGRAVITY_SCRIPT",
			args: ["acp"],
			supportsImages: true,
			defaultPermissionMode: "default",
			permissionModes: ["default", "accept-edits", "auto", "plan"]
		});
	}

	/** Built-in ACP v1 specification for OpenCode CLI (`opencode acp`). */
	public static function opencode():AcpProviderSpec {
		return new AcpProviderSpec({
			kind: "opencode",
			displayName: "OpenCode",
			defaultCommand: "opencode",
			envBinaryVar: "EXOSUIT_OPENCODE_BIN",
			envScriptVar: "EXOSUIT_OPENCODE_SCRIPT",
			args: ["acp"],
			supportsImages: true,
			defaultPermissionMode: "default",
			permissionModes: []
		});
	}
}
