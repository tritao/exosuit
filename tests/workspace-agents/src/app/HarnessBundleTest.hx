package app;

import haxe.Json;
import haxe.io.Path;
import sys.FileSystem;
import sys.io.File;
import terminalsession.TerminalProfile;
import workspace.runtime.HarnessBundle;

/**
	Verifies `HarnessBundle` per-launch zero-global-state skill & MCP materialization and flag/env generation
	for all 5 harnesses (Antigravity, Claude Code, Pi, OpenCode, Codex) in both Chat and Terminal modes.
**/
class HarnessBundleTest {
	static function require(cond:Bool, msg:String):Void {
		if (!cond) throw "HarnessBundleTest: " + msg;
	}

	static function removeTree(path:String):Void {
		if (!FileSystem.exists(path)) return;
		if (FileSystem.isDirectory(path)) {
			for (entry in FileSystem.readDirectory(path)) removeTree(Path.join([path, entry]));
			try FileSystem.deleteDirectory(path) catch (_:Dynamic) {}
		} else {
			try FileSystem.deleteFile(path) catch (_:Dynamic) {}
		}
	}

	public static function run():Void {
		var tmpBase = Sys.systemName() == "Windows" ? Sys.getEnv("TEMP") : "/tmp";
		var root = Path.join([tmpBase == null ? "." : tmpBase, "exosuit-harness-bundle-test-" + Sys.getPid() + "-" + Std.int(Sys.time() * 1000)]);
		var stateBase = Path.join([root, "state-base"]);
		var wsState = Path.join([root, "ws-state"]);
		var fakeHome = Path.join([root, "fake-user-home"]);
		FileSystem.createDirectory(root);
		FileSystem.createDirectory(stateBase);
		FileSystem.createDirectory(wsState);
		FileSystem.createDirectory(fakeHome);

		var prevHome = Sys.getEnv("HOME");
		var prevUserProfile = Sys.getEnv("USERPROFILE");
		Sys.putEnv("HOME", fakeHome);
		Sys.putEnv("USERPROFILE", fakeHome);
		function restoreHome():Void {
			Sys.putEnv("HOME", prevHome == null ? "" : prevHome);
			Sys.putEnv("USERPROFILE", prevUserProfile == null ? "" : prevUserProfile);
		}

		try {
			var mcpLibEnv = new Map<String, String>();
			mcpLibEnv.set("EXOSUIT_TEST_LIB", "C:/native/lib");
			var bundle = new HarnessBundle(stateBase, wsState, "# Test Dispatch Skill\n", {
				command: "C:/bin/exosuitctl",
				args: ["mcp"],
				env: mcpLibEnv,
				libraryVar: "PATH",
				libraryDirs: "C:/native/lib"
			});
			// 1. All materialized files stay strictly under stateBase/wsState (zero global state).
			var normState = StringTools.replace(Path.normalize(stateBase), "\\", "/");
			require(StringTools.startsWith(bundle.bundleDir, normState), "bundleDir escaped stateBase: " + bundle.bundleDir);
			require(FileSystem.exists(Path.join([bundle.bundleDir, ".agents", "skills", "exosuit-dispatch", "SKILL.md"])), "Antigravity SKILL.md missing");
			require(FileSystem.exists(Path.join([bundle.bundleDir, ".claude-plugin", "plugin.json"])), "Claude plugin.json missing");
			require(FileSystem.exists(Path.join([bundle.bundleDir, "skills", "exosuit-dispatch", "SKILL.md"])), "Shared SKILL.md missing");
			require(FileSystem.exists(bundle.codexInstructionsPath), "Codex instructions file missing");
			var cmdShimPath = Path.join([bundle.binDir, "exosuitctl.cmd"]);
			var shShimPath = Path.join([bundle.binDir, "exosuitctl"]);
			require(FileSystem.exists(cmdShimPath), "exosuitctl.cmd shim missing");
			require(FileSystem.exists(shShimPath), "exosuitctl POSIX shim missing");
			var cmdShim = File.getContent(cmdShimPath);
			var shShim = File.getContent(shShimPath);
			require(cmdShim.indexOf("setlocal DisableDelayedExpansion") >= 0, "exosuitctl.cmd must disable delayed expansion");
			require(cmdShim.indexOf("set \"PATH=C:\\native\\lib;%PATH%\"") >= 0, "exosuitctl.cmd missing libraryDirs PATH setup");
			require(shShim.indexOf("if [ -n \"${PATH:-}\" ]; then export PATH=") >= 0 && shShim.indexOf("else export PATH=") >= 0,
				"exosuitctl POSIX shim must guard against trailing colon when env var is empty");
			if (Sys.systemName() == "Windows") {
				require(shShim.indexOf("'/c/native/lib'") >= 0, "exosuitctl POSIX shim must convert Windows drive path for Git Bash");
			}
			require(FileSystem.readDirectory(fakeHome).length == 0, "Global HOME/USERPROFILE was touched");

			// 2. Antigravity (Chat + Terminal) — typed McpServerConfig access (no Dynamic/Reflect)
			var agyChat = bundle.forChat("antigravity", "ws-1", "s-agy");
			require(agyChat.extraArgs.length == 2 && agyChat.extraArgs[0] == "--add-dir" && agyChat.extraArgs[1] == bundle.bundleDir, "agy chat args wrong");
			require(agyChat.mcpServers.length == 1 && agyChat.mcpServers[0].name == "exosuit-dispatch"
				&& agyChat.mcpServers[0].command == "C:/bin/exosuitctl", "agy chat mcpServers wrong");
			require(Lambda.exists(agyChat.mcpServers[0].env, function(e) return e.name == "EXOSUIT_TEST_LIB" && e.value == "C:/native/lib"),
				"agy chat mcpServers missing library env");
			require(agyChat.env.get("EXOSUIT_WORKSPACE_ID") == "ws-1" && agyChat.env.get("EXOSUIT_SESSION_ID") == "s-agy" && agyChat.env.get("EXOSUIT_SESSION_KIND") == "agent", "agy chat env wrong");
			var agyTerm = bundle.forTerminal("antigravity", "ws-1", "t-agy", "full-access");
			require(agyTerm.extraArgs.indexOf("--add-dir") >= 0 && agyTerm.extraArgs.indexOf("--mode") >= 0 && agyTerm.extraArgs.indexOf("auto") >= 0, "agy term args wrong");
			require(agyTerm.env.get("EXOSUIT_TERMINAL_ID") == "t-agy" && agyTerm.env.get("EXOSUIT_SESSION_KIND") == "terminal", "agy term env wrong");

			// 3. Claude Code (Chat + Terminal)
			var claudeChat = bundle.forChat("claude", "ws-1", "s-claude");
			var mcpIdx = claudeChat.extraArgs.indexOf("--mcp-config");
			require(claudeChat.extraArgs.indexOf("--plugin-dir") >= 0 && mcpIdx >= 0 && mcpIdx + 1 < claudeChat.extraArgs.length, "claude chat args wrong");
			var mcpPath = claudeChat.extraArgs[mcpIdx + 1];
			require(StringTools.startsWith(mcpPath, StringTools.replace(Path.normalize(wsState), "\\", "/")), "claude mcp-config escaped wsState");
			var mcpJson:Dynamic = Json.parse(File.getContent(mcpPath));
			var srv:Dynamic = Reflect.field(Reflect.field(mcpJson, "mcpServers"), "exosuit-dispatch");
			require(srv != null && Reflect.field(srv, "command") == "C:/bin/exosuitctl", "claude mcp-config JSON invalid");
			var claudeTerm = bundle.forTerminal("claude", "ws-1", "t-claude", "full-access");
			require(claudeTerm.extraArgs.indexOf("--plugin-dir") >= 0 && claudeTerm.extraArgs.indexOf("bypassPermissions") >= 0, "claude term args wrong");

			// 4. Pi (Chat + Terminal)
			var piChat = bundle.forChat("pi", "ws-1", "s-pi");
			require(piChat.extraArgs.length == 2 && piChat.extraArgs[0] == "--skill" && piChat.extraArgs[1] == bundle.piSkillsDir, "pi chat args wrong");
			var piTerm = bundle.forTerminal("pi", "ws-1", "t-pi");
			require(piTerm.extraArgs.length == 2 && piTerm.extraArgs[0] == "--skill", "pi term args wrong");

			// 5. OpenCode (Chat + Terminal)
			var ocChat = bundle.forChat("opencode", "ws-1", "s-oc");
			var ocDir = ocChat.env.get("OPENCODE_CONFIG_DIR");
			require(ocDir != null && FileSystem.exists(Path.join([ocDir, "opencode.json"]))
				&& FileSystem.exists(Path.join([ocDir, "skills", "exosuit-dispatch", "SKILL.md"])), "opencode chat config dir incomplete");
			require(ocChat.mcpServers.length == 1, "opencode chat ACP mcpServers missing");

			// 6. Codex (Chat developerInstructions + Terminal -c model_instructions_file TOML double-quoted)
			var codexChat = bundle.forChat("codex", "ws-1", "s-codex");
			require(codexChat.developerInstructions != null && codexChat.developerInstructions.indexOf("EXOSUIT_SESSION_ID=s-codex") >= 0, "codex chat instructions missing identity");
			var codexTerm = bundle.forTerminal("codex", "ws-1", "t-codex", "workspace-write");
			require(codexTerm.extraArgs.length >= 2 && codexTerm.extraArgs[0] == "-c"
				&& StringTools.startsWith(codexTerm.extraArgs[1], "model_instructions_file=\""), "codex term -c args wrong: " + codexTerm.extraArgs.join(" "));

			// 7. Regression (#5): Windows paths with `~`, parens `(x86)`, `+`, and `'` pass HarnessBundle + TerminalProfile validation,
			// while shell metacharacters (`&`, `|`, `;`, `%`) are rejected.
			var trickyState = Path.join([root, "PROGRA~1", "O'Brien (x86)+dev"]);
			var trickyBundle = new HarnessBundle(trickyState, wsState, "# Tricky Path Skill\n", {command: "C:/bin/exosuitctl", args: ["mcp"]});
			var trickyCodex = trickyBundle.forTerminal("codex", "ws-1", "t-tricky");
			require(trickyCodex.extraArgs.length == 2 && trickyCodex.extraArgs[1].indexOf("O'Brien (x86)+dev") >= 0,
				"tricky Windows path lost in codex args: " + trickyCodex.extraArgs.join(" "));
			var fakeBin = Path.join([root, Sys.systemName() == "Windows" ? "fake-codex.cmd" : "fake-codex"]);
			File.saveContent(fakeBin, Sys.systemName() == "Windows" ? "@echo off\r\n" : "#!/bin/sh\n");
			var prevCodexBin = Sys.getEnv("EXOSUIT_CODEX_BIN");
			Sys.putEnv("EXOSUIT_CODEX_BIN", fakeBin);
			try {
				var okProfile = TerminalProfile.agent("codex", root, trickyCodex.extraArgs, trickyCodex.env);
				require(okProfile.arguments.indexOf(trickyCodex.extraArgs[1]) >= 0, "TerminalProfile.agent dropped tricky codex arg");
				var okPathProfile = TerminalProfile.agent("codex", root, ["--add-dir", Path.join([root, "PROGRA~1", "App (x86)+1"])], null);
				require(okPathProfile.arguments.length >= 2, "TerminalProfile.agent rejected safe Windows ~/(x86)/+ path");
				var rejected = false;
				try {
					TerminalProfile.agent("codex", root, ["-c", "model_instructions_file=\"C:/a&calc.exe\""], null);
				} catch (_:Dynamic) {
					rejected = true;
				}
				require(rejected, "TerminalProfile.agent failed to reject & shell metacharacter");
			} catch (e:Dynamic) {
				Sys.putEnv("EXOSUIT_CODEX_BIN", prevCodexBin == null ? "" : prevCodexBin);
				throw e;
			}
			Sys.putEnv("EXOSUIT_CODEX_BIN", prevCodexBin == null ? "" : prevCodexBin);

			// 8. Verify TerminalProfile.shell accepts environment map cleanly, prepends binDir to PATH without duplicates, and global fakeHome remained untouched.
			var shellEnv = bundle.forTerminal(null, "ws-1", "t-shell").env;
			var shellProf = TerminalProfile.shell(root, shellEnv);
			var childEnv = shellProf.childEnvironment();
			require(Lambda.exists(childEnv, function(e) return e == "EXOSUIT_WORKSPACE_ID=ws-1")
				&& Lambda.exists(childEnv, function(e) return e == "EXOSUIT_TERMINAL_ID=t-shell")
				&& Lambda.exists(childEnv, function(e) return e == "EXOSUIT_SESSION_KIND=terminal"),
				"TerminalProfile.shell dropped self-identity env vars");
			var pathEntries = [for (e in childEnv) if (StringTools.startsWith(e.toUpperCase(), "PATH=")) e];
			require(pathEntries.length == 1, "Expected single PATH entry in childEnvironment, got " + pathEntries.length);
			var expectedBin = Sys.systemName() == "Windows" ? StringTools.replace(bundle.binDir, "/", "\\") : bundle.binDir;
			require(pathEntries[0].indexOf(expectedBin) >= 0, "childEnvironment PATH missing bundle binDir: " + pathEntries[0]);
			var prevExohostHome = Sys.getEnv("EXOSUIT_EXOHOST_HOME");
			Sys.putEnv("EXOSUIT_EXOHOST_HOME", "");
			try {
				var defaultIdentity = HarnessBundle.identityEnv("ws-1", "s-default", "agent");
				require(!defaultIdentity.exists("EXOSUIT_EXOHOST_HOME"),
					"identityEnv must not set EXOSUIT_EXOHOST_HOME when unset (would hash the default Windows exohost pipe)");
				Sys.putEnv("EXOSUIT_EXOHOST_HOME", "C:/isolated/exohost");
				var isolatedIdentity = HarnessBundle.identityEnv("ws-1", "s-iso", "agent");
				require(isolatedIdentity.get("EXOSUIT_EXOHOST_HOME") == "C:/isolated/exohost",
					"identityEnv must forward explicit EXOSUIT_EXOHOST_HOME");
			} catch (e:Dynamic) {
				Sys.putEnv("EXOSUIT_EXOHOST_HOME", prevExohostHome == null ? "" : prevExohostHome);
				throw e;
			}
			Sys.putEnv("EXOSUIT_EXOHOST_HOME", prevExohostHome == null ? "" : prevExohostHome);
			require(FileSystem.readDirectory(fakeHome).length == 0, "Global HOME/USERPROFILE was touched during launch generation");

			Sys.println("PASS: HarnessBundle zero-global-state skill/MCP injection for all 5 harnesses + shell + Windows path quoting");
		} catch (e:Dynamic) {
			restoreHome();
			removeTree(root);
			throw e;
		}
		restoreHome();
		removeTree(root);
	}
}
