package workspace.provider;

typedef AcpProviderConfig = {
	var kind:String;
	var displayName:String;
	var defaultCommand:String;
	var envBinaryVar:String;
	@:optional var envScriptVar:Null<String>;
	var args:Array<String>;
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
	public final envBinaryVar:String;
	public final envScriptVar:Null<String>;
	public final args:Array<String>;
	public final supportsImages:Bool;
	public final defaultPermissionMode:String;
	public final permissionModes:Array<String>;
	public final requestTimeoutMs:Float;

	public function new(config:AcpProviderConfig) {
		this.kind = config.kind;
		this.displayName = config.displayName;
		this.defaultCommand = config.defaultCommand;
		this.envBinaryVar = config.envBinaryVar;
		this.envScriptVar = config.envScriptVar;
		this.args = config.args == null ? [] : config.args.copy();
		this.supportsImages = config.supportsImages == null ? true : config.supportsImages;
		this.defaultPermissionMode = config.defaultPermissionMode == null ? "default" : config.defaultPermissionMode;
		this.permissionModes = config.permissionModes == null ? [] : config.permissionModes.copy();
		this.requestTimeoutMs = config.requestTimeoutMs == null ? 60000.0 : config.requestTimeoutMs;
	}

	/** Resolves the binary command from environment override or spec default. */
	public function resolveExecutable(?overrideExecutable:String):String {
		if (overrideExecutable != null && StringTools.trim(overrideExecutable) != "") return overrideExecutable;
		if (envBinaryVar != null && envBinaryVar != "") {
			var configured = Sys.getEnv(envBinaryVar);
			if (configured != null && StringTools.trim(configured) != "") return configured;
		}
		return defaultCommand;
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
			envBinaryVar: "EXOSUIT_ANTIGRAVITY_BIN",
			envScriptVar: "EXOSUIT_ANTIGRAVITY_SCRIPT",
			args: ["acp"],
			supportsImages: true,
			defaultPermissionMode: "default",
			permissionModes: ["default", "accept-edits", "auto", "plan"]
		});
	}
}
