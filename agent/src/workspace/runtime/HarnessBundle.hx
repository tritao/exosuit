package workspace.runtime;

import haxe.Json;
import haxe.crypto.Sha256;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import workspace.service.DispatchPermissions;

/** One environment entry in an ACP v1 `mcpServers` specification. */
typedef McpEnvEntry = {
	var name:String;
	var value:String;
}

/** Typed ACP v1 `mcpServers` entry (`session/new`, `session/resume`, `session/load`). */
typedef McpServerConfig = {
	var name:String;
	var command:String;
	var args:Array<String>;
	var env:Array<McpEnvEntry>;
}

/** Resolved command + optional library environment for invoking `exosuitctl mcp` / `exosuitctl`. */
typedef McpCommand = {
	var command:String;
	var args:Array<String>;
	@:optional var env:Map<String, String>;
	@:optional var libraryVar:String;
	@:optional var libraryDirs:String;
}

/** One companion reference file inside a skill directory (e.g. `LAYOUT.md`). */
typedef BundledSkillFile = {
	var path:String;
	var content:String;
}

/** One additional skill materialized alongside `exosuit-dispatch` into every harness bundle. */
typedef BundledSkill = {
	var name:String;
	var content:String;
	@:optional var files:Array<BundledSkillFile>;
}

/** Per-launch flags, environment, MCP servers, and instructions produced by `HarnessBundle`. */
typedef HarnessLaunch = {
	var extraArgs:Array<String>;
	var env:Map<String, String>;
	/** ACP v1 `mcpServers` entries (`{name, command, args, env: [{name, value}]}`). */
	var mcpServers:Array<McpServerConfig>;
	/** Per-thread developer instructions (used by shared-process Codex threads). */
	var developerInstructions:Null<String>;
}

/**
	Zero-global-state per-launch skill & MCP bundle materializer for all 5 Exosuit harnesses
	(Antigravity, Claude Code, Codex, Pi, OpenCode) plus plain shells.

	All files are materialized strictly inside Exosuit's own state directory (`<stateBase>/harness-bundle/<hash>/`
	and `<workspaceState>/dispatch-mcp/`). This module never reads or modifies `~/.claude`, `~/.codex`,
	`~/.agents`, `~/.pi`, or `~/.config/opencode`.
**/
class HarnessBundle {
	public static inline final SKILL_NAME = "exosuit-dispatch";

	static final FALLBACK_SKILL:String = [
		"---",
		"name: exosuit-dispatch",
		"description: Manage this or child Exosuit sessions or terminals directly via exohost (launch shell commands, rename, spawn, message, read, approve, wait, archive/unarchive, stop).",
		"---",
		"",
		"# Exosuit Dispatch",
		"",
		"Use the `exosuit-dispatch` MCP tools (`dispatch_rename`, `dispatch_spawn`, `dispatch_send`, `dispatch_read`, `dispatch_wait`, `dispatch_list`, `dispatch_approve`, `dispatch_archive`, `dispatch_stop`)",
		"or CLI (`exosuitctl dispatch rename|spawn|send|read|wait|list|approve|archive|unarchive|stop`) to manage this session/terminal and orchestrate children.",
		"Pass `command` (`--command`) on `dispatch_spawn` to run an arbitrary shell command in a child terminal.",
		"Identity env vars (`EXOSUIT_WORKSPACE_ID`, `EXOSUIT_SESSION_ID` / `EXOSUIT_TERMINAL_ID`, `EXOSUIT_SESSION_KIND`, `EXOSUIT_EXOHOST_HOME`) default `workspace`, `parent`, and `rename` target automatically.",
		"Use `dispatch_wait` (event-driven) instead of polling loops."
	].join("\n") + "\n";

	public final bundleDir:String;
	public final binDir:String;
	public final workspaceStateDir:String;
	public final skillContent:String;
	public final skillFiles:Array<BundledSkillFile>;
	public final extraSkills:Array<BundledSkill>;
	public final codexInstructionsPath:String;
	public final piSkillsDir:String;
	public final mcpCommand:Null<McpCommand>;

	public function new(stateBase:String, workspaceStateDir:String, ?skillSource:String, ?mcpCommand:McpCommand, ?extraSkills:Array<BundledSkill>) {
		this.workspaceStateDir = workspaceStateDir;
		var customPrimary = skillSource != null && skillSource.length > 0;
		if (customPrimary) {
			this.skillContent = skillSource;
			this.skillFiles = [];
		} else {
			var loaded = loadPrimarySkill();
			this.skillContent = loaded.content;
			this.skillFiles = loaded.files;
		}
		this.extraSkills = extraSkills != null ? normalizeExtraSkills(extraSkills) : (customPrimary ? [] : loadExtraSkills());
		this.mcpCommand = mcpCommand != null ? mcpCommand : resolveMcpCommand();
		var cmdKey = this.mcpCommand == null ? "" : this.mcpCommand.command + "\n" + this.mcpCommand.args.join("\n")
			+ "\n" + (this.mcpCommand.libraryVar == null ? "" : this.mcpCommand.libraryVar)
			+ "\n" + (this.mcpCommand.libraryDirs == null ? "" : this.mcpCommand.libraryDirs);
		var primaryFilesKey = [for (f in this.skillFiles) f.path + "\n" + f.content].join("\n---\n");
		var extraKey = [for (s in this.extraSkills) s.name + "\n" + s.content
			+ (s.files != null && s.files.length > 0 ? "\n" + [for (f in s.files) f.path + "\n" + f.content].join("\n") : "")].join("\n---\n");
		var hash = Sha256.encode(this.skillContent + "\n" + primaryFilesKey + "\n" + extraKey + "\n" + PLUGIN_JSON + "\n" + cmdKey).substr(0, 16);
		this.bundleDir = normalizePath(Path.join([stateBase, "harness-bundle", hash]));
		this.binDir = normalizePath(Path.join([bundleDir, "bin"]));
		this.piSkillsDir = normalizePath(Path.join([bundleDir, "skills"]));
		this.codexInstructionsPath = normalizePath(Path.join([bundleDir, "codex-instructions.md"]));
		materialize();
	}

	static final PLUGIN_JSON:String = Json.stringify({
		name: SKILL_NAME,
		version: "1.0.0",
		description: "Exosuit hierarchical parent-to-child harness orchestration skill"
	}, null, "  ") + "\n";

	static function normalizePath(path:String):String {
		if (path == null) return "";
		var normalized = Path.normalize(path);
		if (Sys.systemName() == "Windows") normalized = StringTools.replace(normalized, "\\", "/");
		return normalized;
	}

	static function ensureDir(path:String):Void {
		if (path == null || path == "" || FileSystem.exists(path)) return;
		var parent = Path.directory(path);
		if (parent != null && parent != "" && parent != path) ensureDir(parent);
		try FileSystem.createDirectory(path) catch (_:Dynamic) {}
	}

	static function writeIfChanged(path:String, content:String):Void {
		ensureDir(Path.directory(path));
		if (FileSystem.exists(path)) {
			try { if (File.getContent(path) == content) return; } catch (_:Dynamic) {}
		}
		core.LocalFiles.writeAtomic(path, content);
	}

	function materialize():Void {
		ensureDir(bundleDir);
		// Antigravity (`agy --add-dir <bundle>`) reads `.agents/skills/<name>/SKILL.md`
		writeIfChanged(Path.join([bundleDir, ".agents", "skills", SKILL_NAME, "SKILL.md"]), skillContent);
		// Claude Code (`claude --plugin-dir <bundle>`) reads `.claude-plugin/plugin.json` + `skills/<name>/SKILL.md`
		writeIfChanged(Path.join([bundleDir, ".claude-plugin", "plugin.json"]), PLUGIN_JSON);
		// Shared `skills/<name>/SKILL.md` for Claude Code, Pi (`pi --skill <bundle>/skills`), and OpenCode (`OPENCODE_CONFIG_DIR`)
		writeIfChanged(Path.join([bundleDir, "skills", SKILL_NAME, "SKILL.md"]), skillContent);
		for (f in skillFiles) {
			writeIfChanged(Path.join([bundleDir, ".agents", "skills", SKILL_NAME, f.path]), f.content);
			writeIfChanged(Path.join([bundleDir, "skills", SKILL_NAME, f.path]), f.content);
		}
		// Materialize any additional discovered skills (e.g. `exosuit`, `haxeon`) and their companion docs into every harness directory.
		for (extra in extraSkills) {
			writeIfChanged(Path.join([bundleDir, ".agents", "skills", extra.name, "SKILL.md"]), extra.content);
			writeIfChanged(Path.join([bundleDir, "skills", extra.name, "SKILL.md"]), extra.content);
			if (extra.files != null) for (f in extra.files) {
				writeIfChanged(Path.join([bundleDir, ".agents", "skills", extra.name, f.path]), f.content);
				writeIfChanged(Path.join([bundleDir, "skills", extra.name, f.path]), f.content);
			}
		}
		// Codex developer/model instructions file (`-c model_instructions_file='<path>'` or per-thread `developerInstructions`)
		writeIfChanged(codexInstructionsPath, codexInstructions(null, null));
		// Materialize `exosuitctl` CLI shims (`bin/exosuitctl.cmd` + `bin/exosuitctl`) so every harness/shell can run `exosuitctl dispatch ...`
		materializeCliShims();
	}

	static function stripNewlines(value:String):String
		return StringTools.replace(StringTools.replace(value, "\r", ""), "\n", "");

	static function validEnvName(name:Null<String>):Bool
		return name != null && ~/^[A-Za-z_][A-Za-z0-9_]*$/.match(name);

	static function quoteShSingle(value:String):String
		return "'" + StringTools.replace(stripNewlines(value), "'", "'\"'\"'") + "'";

	static function quoteCmdDouble(value:String):String
		return "\"" + StringTools.replace(StringTools.replace(stripNewlines(value), "%", "%%"), "\"", "") + "\"";

	function ctlBaseArgs():Array<String> {
		var mc = mcpCommand;
		if (mc == null) return [];
		if (mc.args.length > 0 && mc.args[mc.args.length - 1] == "mcp")
			return mc.args.slice(0, mc.args.length - 1);
		return mc.args.copy();
	}

	static function toPosixPath(value:String):String {
		var norm = normalizePath(value);
		if (norm.length >= 2 && norm.charAt(1) == ":" && (norm.length == 2 || norm.charAt(2) == "/")) {
			return "/" + norm.charAt(0).toLowerCase() + norm.substr(2);
		}
		return norm;
	}

	function materializeCliShims():Void {
		var mc = mcpCommand;
		if (mc == null) return;
		var baseArgs = ctlBaseArgs();
		var cmdParts = [quoteCmdDouble(Sys.systemName() == "Windows" ? StringTools.replace(mc.command, "/", "\\") : mc.command)];
		for (arg in baseArgs) cmdParts.push(quoteCmdDouble(Sys.systemName() == "Windows" ? StringTools.replace(arg, "/", "\\") : arg));
		var cmdLines = ["@echo off", "setlocal DisableDelayedExpansion"];
		var libVar = mc.libraryVar;
		var libDirs = mc.libraryDirs;
		var hasLib = validEnvName(libVar) && libDirs != null && libDirs.length > 0;
		if (hasLib && libVar != null && libDirs != null) {
			var dirs = StringTools.replace(StringTools.replace(stripNewlines(libDirs), "/", "\\"), "\"", "");
			cmdLines.push("set \"" + libVar + "=" + StringTools.replace(dirs, "%", "%%") + ";%" + libVar + "%\"");
		}
		cmdLines.push(cmdParts.join(" ") + " %*");
		writeIfChanged(Path.join([binDir, "exosuitctl.cmd"]), cmdLines.join("\r\n") + "\r\n");

		var shParts = [quoteShSingle(mc.command)];
		for (arg in baseArgs) shParts.push(quoteShSingle(arg));
		var shLines = ["#!/bin/sh"];
		if (hasLib && libVar != null && libDirs != null) {
			var cleanLibDirs = stripNewlines(libDirs);
			var shDirs:String = Sys.systemName() == "Windows"
				? [for (d in cleanLibDirs.split(";")) if (d.length > 0) toPosixPath(d)].join(":")
				: cleanLibDirs;
			if (shDirs.length > 0) {
				// Avoid emitting a trailing ":" when the target env var is unset/empty (prevents CWD library/PATH hijacking).
				var quoted = quoteShSingle(shDirs);
				shLines.push("if [ -n \"${" + libVar + ":-}\" ]; then export " + libVar + "=" + quoted + ":\"$" + libVar + "\"; else export " + libVar + "=" + quoted + "; fi");
			}
		}
		shLines.push("exec " + shParts.join(" ") + " \"$@\"");
		var shPath = Path.join([binDir, "exosuitctl"]);
		writeIfChanged(shPath, shLines.join("\n") + "\n");
		if (Sys.systemName() != "Windows") {
			try Sys.command("chmod", ["+x", shPath]) catch (_:Dynamic) {}
		}
	}

	/** Prepends this bundle's `bin/` directory to `PATH` (preserving Windows key casing) so `exosuitctl` is always on PATH. */
	public function prependPathEnv(env:Map<String, String>):Void {
		if (mcpCommand == null) return;
		var windows = Sys.systemName() == "Windows";
		var sep = windows ? ";" : ":";
		var entry = windows ? StringTools.replace(binDir, "/", "\\") : binDir;
		var pathKey = "PATH";
		var existing:Null<String> = null;
		for (k => v in env) {
			if (windows ? k.toUpperCase() == "PATH" : k == "PATH") {
				pathKey = k;
				existing = v;
				break;
			}
		}
		if (existing == null) {
			var inherited = Sys.environment();
			for (k => v in inherited) {
				if (windows ? k.toUpperCase() == "PATH" : k == "PATH") {
					pathKey = k;
					existing = v;
					break;
				}
			}
		}
		if (existing == null || existing.length == 0) {
			env.set(pathKey, entry);
			return;
		}
		for (part in existing.split(sep)) {
			if (windows ? part.toLowerCase() == entry.toLowerCase() : part == entry) {
				env.set(pathKey, existing);
				return;
			}
		}
		env.set(pathKey, entry + sep + existing);
	}

	/** Builds the environment map passed to the `exosuit-dispatch` MCP server (identity + required native library path). */
	function mcpServerEnv(identity:Map<String, String>):Map<String, String> {
		var merged = new Map<String, String>();
		var mc = mcpCommand;
		if (mc != null && mc.env != null) {
			for (k => v in mc.env) merged.set(k, v);
		}
		for (k => v in identity) {
			if (Sys.systemName() == "Windows" && k.toUpperCase() == "PATH") continue;
			if (k == "PATH") continue;
			merged.set(k, v);
		}
		return merged;
	}

	/** Builds the self-identity environment map injected into every spawned Chat provider and Terminal. */
	public static function identityEnv(workspaceId:Null<String>, sessionId:String, kind:String):Map<String, String> {
		var env = new Map<String, String>();
		if (workspaceId != null && workspaceId != "") env.set("EXOSUIT_WORKSPACE_ID", workspaceId);
		env.set("EXOSUIT_SESSION_KIND", kind);
		if (kind == "terminal") {
			env.set("EXOSUIT_TERMINAL_ID", sessionId);
			env.set("EXOSUIT_SESSION_ID", sessionId);
		} else {
			env.set("EXOSUIT_SESSION_ID", sessionId);
		}
		var exohostHome = Sys.getEnv("EXOSUIT_EXOHOST_HOME");
		if (exohostHome != null && exohostHome != "") env.set("EXOSUIT_EXOHOST_HOME", exohostHome);
		return env;
	}

	/** Concise developer instructions for Codex threads (includes per-thread session identity when known). */
	public function codexInstructions(workspaceId:Null<String>, sessionId:Null<String>):String {
		var header = [
			"## Exosuit Dispatch Context",
			"You are running inside an Exosuit workspace and can orchestrate child sessions/terminals using `exosuitctl dispatch` or the `exosuit-dispatch` MCP server."
		];
		if (workspaceId != null && workspaceId != "") header.push("- EXOSUIT_WORKSPACE_ID=" + workspaceId);
		if (sessionId != null && sessionId != "") {
			header.push("- EXOSUIT_SESSION_ID=" + sessionId);
			header.push("- EXOSUIT_SESSION_KIND=agent");
		}
		var exohostHome = Sys.getEnv("EXOSUIT_EXOHOST_HOME");
		if (exohostHome != null && exohostHome != "") header.push("- EXOSUIT_EXOHOST_HOME=" + exohostHome);
		header.push("");
		var body = header.join("\n") + skillContent;
		if (skillFiles.length > 0) {
			var refLines = ["", "## Exosuit Dispatch Companion References"];
			for (f in skillFiles) {
				var refPath = normalizePath(Path.join([bundleDir, "skills", SKILL_NAME, f.path]));
				refLines.push("- **" + f.path + "** (`" + refPath + "`)");
			}
			body += refLines.join("\n") + "\n";
		}
		if (extraSkills.length > 0) {
			var skillLines = ["", "## Bundled Workspace Skills", "Read these skill files before working in their domain:"];
			for (extra in extraSkills) {
				var skillPath = normalizePath(Path.join([bundleDir, "skills", extra.name, "SKILL.md"]));
				var desc = extractFrontmatterDescription(extra.content);
				skillLines.push("- **" + extra.name + "** (`" + skillPath + "`)" + (desc != "" ? ": " + desc : ""));
			}
			body += skillLines.join("\n") + "\n";
		}
		return body;
	}

	/** Writes a per-session Claude `--mcp-config` JSON file inside Exosuit's workspace state dir. */
	function writeClaudeMcpConfig(sessionId:String, env:Map<String, String>):Null<String> {
		var mc = mcpCommand;
		if (mc == null) return null;
		var dir = normalizePath(Path.join([workspaceStateDir, "dispatch-mcp"]));
		ensureDir(dir);
		var path = normalizePath(Path.join([dir, "claude-" + Sha256.encode(sessionId).substr(0, 16) + ".json"]));
		var envObj:Dynamic = {};
		for (k => v in mcpServerEnv(env)) Reflect.setField(envObj, k, v);
		var serverObj:Dynamic = {
			command: mc.command,
			args: mc.args,
			env: envObj
		};
		var mcpServers:Dynamic = {};
		Reflect.setField(mcpServers, SKILL_NAME, serverObj);
		writeIfChanged(path, Json.stringify({mcpServers: mcpServers}, null, "  ") + "\n");
		return path;
	}

	/** Writes a per-session OpenCode config dir (`OPENCODE_CONFIG_DIR`) with skill + MCP server config. */
	function writeOpenCodeConfigDir(sessionId:String, env:Map<String, String>):String {
		var dir = normalizePath(Path.join([workspaceStateDir, "dispatch-mcp", "opencode-" + Sha256.encode(sessionId).substr(0, 16)]));
		writeIfChanged(Path.join([dir, "skills", SKILL_NAME, "SKILL.md"]), skillContent);
		for (f in skillFiles) {
			writeIfChanged(Path.join([dir, "skills", SKILL_NAME, f.path]), f.content);
		}
		for (extra in extraSkills) {
			writeIfChanged(Path.join([dir, "skills", extra.name, "SKILL.md"]), extra.content);
			if (extra.files != null) for (f in extra.files) {
				writeIfChanged(Path.join([dir, "skills", extra.name, f.path]), f.content);
			}
		}
		var mc = mcpCommand;
		if (mc != null) {
			var envObj:Dynamic = {};
			for (k => v in mcpServerEnv(env)) Reflect.setField(envObj, k, v);
			var mcp:Dynamic = {};
			Reflect.setField(mcp, SKILL_NAME, {
				type: "local",
				command: [mc.command].concat(mc.args),
				enabled: true,
				environment: envObj
			});
			writeIfChanged(Path.join([dir, "opencode.json"]), Json.stringify({mcp: mcp}, null, "  ") + "\n");
		}
		return dir;
	}

	/** Builds ACP v1 `mcpServers` entry for `session/new` / `session/resume` / `session/load`. */
	function acpMcpServers(env:Map<String, String>):Array<McpServerConfig> {
		var mc = mcpCommand;
		if (mc == null) return [];
		var envPairs:Array<McpEnvEntry> = [];
		for (k => v in mcpServerEnv(env)) envPairs.push({name: k, value: v});
		return [{
			name: SKILL_NAME,
			command: mc.command,
			args: mc.args,
			env: envPairs
		}];
	}

	/** Escapes `value` as a TOML basic (double-quoted) string so paths with `'`, spaces, `~`, or parens pass safely. */
	public static function tomlString(value:String):String {
		var escaped = StringTools.replace(value, "\\", "\\\\");
		escaped = StringTools.replace(escaped, "\"", "\\\"");
		return "\"" + escaped + "\"";
	}

	/** Per-launch options for a Chat provider (`antigravity`, `claude`, `codex`, `pi`, `opencode`). */
	public function forChat(provider:String, workspaceId:Null<String>, sessionId:String):HarnessLaunch {
		var env = identityEnv(workspaceId, sessionId, "agent");
		prependPathEnv(env);
		var extraArgs:Array<String> = [];
		var mcpServers:Array<McpServerConfig> = [];
		var instructions:Null<String> = null;
		switch provider {
			case "antigravity":
				extraArgs = ["--add-dir", bundleDir];
				mcpServers = acpMcpServers(env);
			case "opencode":
				var ocDir = writeOpenCodeConfigDir(sessionId, env);
				env.set("OPENCODE_CONFIG_DIR", ocDir);
				mcpServers = acpMcpServers(env);
			case "claude":
				extraArgs = ["--plugin-dir", bundleDir];
				var mcpConfig = writeClaudeMcpConfig(sessionId, env);
				if (mcpConfig != null) {
					extraArgs.push("--mcp-config");
					extraArgs.push(mcpConfig);
				}
			case "pi":
				extraArgs = ["--skill", piSkillsDir];
			case "codex":
				instructions = codexInstructions(workspaceId, sessionId);
			default:
		}
		return {
			extraArgs: extraArgs,
			env: env,
			mcpServers: mcpServers,
			developerInstructions: instructions
		};
	}

	/** Per-launch options for a Terminal (`provider == null` for shell, or one of the 5 agent CLIs). */
	public function forTerminal(provider:Null<String>, workspaceId:Null<String>, terminalId:String, ?permissionMode:String, ?model:String, ?effort:String):HarnessLaunch {
		var env = identityEnv(workspaceId, terminalId, "terminal");
		prependPathEnv(env);
		var extraArgs:Array<String> = [];
		if (provider != null) {
			switch provider {
				case "antigravity":
					extraArgs = ["--add-dir", bundleDir];
				case "claude":
					extraArgs = ["--plugin-dir", bundleDir];
					var mcpConfig = writeClaudeMcpConfig("t-" + terminalId, env);
					if (mcpConfig != null) {
						extraArgs.push("--mcp-config");
						extraArgs.push(mcpConfig);
					}
				case "pi":
					extraArgs = ["--skill", piSkillsDir];
				case "opencode":
					var ocDir = writeOpenCodeConfigDir("t-" + terminalId, env);
					env.set("OPENCODE_CONFIG_DIR", ocDir);
				case "codex":
					extraArgs = ["-c", "model_instructions_file=" + tomlString(codexInstructionsPath)];
				default:
			}
			var permArgs = DispatchPermissions.forTerminalArgs(provider, permissionMode);
			if (permArgs.length > 0) extraArgs = extraArgs.concat(permArgs);
			var trimmedModel = model != null ? StringTools.trim(model) : "";
			if (trimmedModel != "") {
				switch provider {
					case "codex":
						extraArgs.push("-m");
						extraArgs.push(trimmedModel);
					case "claude", "antigravity", "pi", "opencode":
						extraArgs.push("--model");
						extraArgs.push(trimmedModel);
					default:
				}
			}
			var trimmedEffort = effort != null ? StringTools.trim(effort) : "";
			if (trimmedEffort != "") {
				switch provider {
					case "codex":
						extraArgs.push("-c");
						extraArgs.push("model_reasoning_effort=" + tomlString(trimmedEffort));
					case "claude", "antigravity":
						extraArgs.push("--effort");
						extraArgs.push(trimmedEffort);
					default:
				}
			}
		}
		return {
			extraArgs: extraArgs,
			env: env,
			mcpServers: [],
			developerInstructions: null
		};
	}

	/** Resolves the directory holding `skills/exosuit-dispatch/SKILL.md`, or null when falling back to embedded text. */
	static function findPrimarySkillDir():Null<String> {
		var configured = Sys.getEnv("EXOSUIT_SKILLS_DIR");
		if (configured != null && configured.length > 0) {
			var p = Path.join([configured, SKILL_NAME, "SKILL.md"]);
			if (FileSystem.exists(p)) return Path.join([configured, SKILL_NAME]);
		}
		var dir = Path.directory(core.LocalFiles.fullPath(Sys.programPath()));
		for (_ in 0...8) {
			for (candidate in [
				Path.join([dir, "skills", SKILL_NAME]),
				Path.join([dir, "resources", "skills", SKILL_NAME])
			]) {
				if (FileSystem.exists(Path.join([candidate, "SKILL.md"]))) return candidate;
			}
			var parent = Path.directory(dir);
			if (parent == null || parent == "" || parent == dir) break;
			dir = parent;
		}
		return null;
	}

	static function validFileName(name:Null<String>):Bool
		return name != null && name != "" && name != "SKILL.md" && ~/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.match(name);

	/** Reads sibling Markdown reference files (`*.md` other than `SKILL.md`) from a skill directory. */
	static function loadCompanionMarkdown(skillDir:String):Array<BundledSkillFile> {
		if (skillDir == null || skillDir == "" || !FileSystem.exists(skillDir) || !FileSystem.isDirectory(skillDir)) return [];
		var entries:Null<Array<String>> = try FileSystem.readDirectory(skillDir) catch (_:Dynamic) null;
		if (entries == null) return [];
		entries.sort(function(a, b) return a < b ? -1 : a > b ? 1 : 0);
		var out:Array<BundledSkillFile> = [];
		for (entry in entries) {
			if (!StringTools.endsWith(entry.toLowerCase(), ".md") || !validFileName(entry)) continue;
			var full = Path.join([skillDir, entry]);
			if (!FileSystem.exists(full) || FileSystem.isDirectory(full)) continue;
			var content = try File.getContent(full) catch (_:Dynamic) null;
			if (content != null && content.length > 0) out.push({path: entry, content: content});
		}
		return out;
	}

	static function loadPrimarySkill():{content:String, files:Array<BundledSkillFile>} {
		var dir = findPrimarySkillDir();
		if (dir != null) {
			var content = try File.getContent(Path.join([dir, "SKILL.md"])) catch (_:Dynamic) null;
			if (content != null && content.length > 0) return {content: content, files: loadCompanionMarkdown(dir)};
		}
		return {content: FALLBACK_SKILL, files: []};
	}

	/** Finds `skills/exosuit-dispatch/SKILL.md` from env override, install layout, or repo root; falls back to embedded copy. */
	public static function loadSkillSource():String
		return loadPrimarySkill().content;

	static function validSkillName(name:Null<String>):Bool
		return name != null && name != "" && name != SKILL_NAME && ~/^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.match(name);

	static function normalizeExtraSkills(skills:Array<BundledSkill>):Array<BundledSkill> {
		var seen = new Map<String, Bool>();
		var out:Array<BundledSkill> = [];
		for (s in skills) {
			if (s == null || !validSkillName(s.name) || s.content == null || s.content.length == 0) continue;
			if (seen.exists(s.name)) continue;
			seen.set(s.name, true);
			var files:Array<BundledSkillFile> = [];
			var seenFiles = new Map<String, Bool>();
			if (s.files != null) for (f in s.files) {
				if (f != null && validFileName(f.path) && !seenFiles.exists(f.path) && f.content != null && f.content.length > 0) {
					seenFiles.set(f.path, true);
					files.push({path: f.path, content: f.content});
				}
			}
			files.sort(function(a, b) return a.path < b.path ? -1 : a.path > b.path ? 1 : 0);
			out.push({name: s.name, content: s.content, files: files});
		}
		out.sort(function(a, b) return a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
		return out;
	}

	/** Extracts the single-line `description:` field from YAML frontmatter, if present. */
	public static function extractFrontmatterDescription(content:String):String {
		if (content == null) return "";
		var lines = StringTools.replace(content, "\r\n", "\n").split("\n");
		if (lines.length < 3 || StringTools.trim(lines[0]) != "---") return "";
		for (i in 1...lines.length) {
			var line = StringTools.trim(lines[i]);
			if (line == "---") break;
			if (StringTools.startsWith(line, "description:")) {
				var value = StringTools.trim(line.substr("description:".length));
				if (value.length >= 2 && ((StringTools.startsWith(value, "\"") && StringTools.endsWith(value, "\""))
					|| (StringTools.startsWith(value, "'") && StringTools.endsWith(value, "'")))) {
					value = value.substr(1, value.length - 2);
				}
				return value;
			}
		}
		return "";
	}

	static function scanSkillsDir(root:String, seen:Map<String, Bool>, out:Array<BundledSkill>):Void {
		if (root == null || root == "" || !FileSystem.exists(root) || !FileSystem.isDirectory(root)) return;
		var entries:Null<Array<String>> = try FileSystem.readDirectory(root) catch (_:Dynamic) null;
		if (entries == null) return;
		entries.sort(function(a, b) return a < b ? -1 : a > b ? 1 : 0);
		for (entry in entries) {
			if (!validSkillName(entry) || seen.exists(entry)) continue;
			var skillDir = Path.join([root, entry]);
			var skillFile = Path.join([skillDir, "SKILL.md"]);
			if (!FileSystem.exists(skillFile) || FileSystem.isDirectory(skillFile)) continue;
			var content = try File.getContent(skillFile) catch (_:Dynamic) null;
			if (content != null && content.length > 0) {
				seen.set(entry, true);
				out.push({name: entry, content: content, files: loadCompanionMarkdown(skillDir)});
			}
		}
	}

	/** Discovers additional skills (such as `haxeon/skills/haxeon/SKILL.md`) from env override, install layout, or repo root. */
	public static function loadExtraSkills(?searchRoots:Array<String>):Array<BundledSkill> {
		var seen = new Map<String, Bool>();
		var out:Array<BundledSkill> = [];
		if (searchRoots != null) {
			for (r in searchRoots) scanSkillsDir(r, seen, out);
			out.sort(function(a, b) return a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
			return out;
		}
		var configured = Sys.getEnv("EXOSUIT_SKILLS_DIR");
		if (configured != null && configured.length > 0) scanSkillsDir(configured, seen, out);
		var dir = Path.directory(core.LocalFiles.fullPath(Sys.programPath()));
		for (_ in 0...8) {
			for (candidate in [
				Path.join([dir, "skills"]),
				Path.join([dir, "resources", "skills"]),
				Path.join([dir, "haxeon", "skills"])
			]) {
				scanSkillsDir(candidate, seen, out);
			}
			var parent = Path.directory(dir);
			if (parent == null || parent == "" || parent == dir) break;
			dir = parent;
		}
		out.sort(function(a, b) return a.name < b.name ? -1 : a.name > b.name ? 1 : 0);
		return out;
	}

	/** Resolves how to invoke `exosuitctl mcp` (prefers explicit launcher or `hl <exohost.hl> --ctl mcp` with its native library path). */
	public static function resolveMcpCommand():Null<McpCommand> {
		var overrideCtl = Sys.getEnv("EXOSUIT_CTL_BIN");
		if (overrideCtl != null && StringTools.trim(overrideCtl) != "") {
			return {command: StringTools.trim(overrideCtl), args: ["mcp"]};
		}
		var exohostLauncher = exohost.ExohostClient.findLauncher();
		if (exohostLauncher != null && FileSystem.exists(exohostLauncher)) {
			var exe = core.LocalFiles.fullPath(Sys.executablePath());
			if (exe != null && FileSystem.exists(exe)) {
				var libVar = exohost.ExohostClient.libraryVariable();
				var fullLibPath = exohost.ExohostClient.nativePath(exohostLauncher);
				var env = new Map<String, String>();
				if (fullLibPath.length > 0) env.set(libVar, fullLibPath);
				var sep = Sys.systemName() == "Windows" ? ";" : ":";
				var inherited = Sys.getEnv(libVar);
				var dirsOnly = fullLibPath;
				if (inherited != null && inherited.length > 0) {
					var suffix = sep + inherited;
					if (StringTools.endsWith(dirsOnly, suffix))
						dirsOnly = dirsOnly.substr(0, dirsOnly.length - suffix.length);
					else if (dirsOnly == inherited)
						dirsOnly = "";
				}
				return {
					command: normalizePath(exe),
					args: [normalizePath(exohostLauncher), "--ctl", "mcp"],
					env: env,
					libraryVar: libVar,
					libraryDirs: dirsOnly
				};
			}
		}
		return null;
	}
}
