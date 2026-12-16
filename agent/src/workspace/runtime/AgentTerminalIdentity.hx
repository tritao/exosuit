package workspace.runtime;

import haxe.io.Path;
import sys.FileSystem;

private typedef ClaudeCommandHook = {
 var type:String;
 var timeout:Int;
 var command:String;
 @:optional var shell:String;
}

private typedef AntigravityCommandHook = {
 var type:String;
 var command:String;
 var timeout:Int;
}

/**
 * How a provider terminal says which conversation it is in. Each terminal has a folder in the service's state (never the
 * user's own provider settings) holding `sessions.log`, to which its provider appends a line each time it goes on with a
 * conversation, through the provider's own extension point:
 *
 * - Claude Code: `--settings <folder>/claude-settings.json`, whose SessionStart hook appends the hook's input (with
 *   `session_id`). Claude runs it at startup, on a resume (also one that carries on under a new id) and after `/clear`.
 * - Codex: `-c notify=[<folder>/codex-notify script]`. Codex runs the program after each turn with a JSON argument
 *   holding `thread-id`, also after `/new` or a resume from its own picker. Until a first turn completes there is
 *   nothing to resume, and nothing is reported. The setting replaces a `notify` of the user's own Codex configuration
 *   in this terminal.
 * - Pi: `--extension <folder>/pi-identity.mjs`, whose `session_start` handler appends `session_id` (Pi runs it at
 *   startup and after `/new`, `/resume` and `/fork`).
 * - Antigravity: `--add-dir <folder>`, whose `<folder>/.agents/hooks.json` `SessionStart` and `Stop` hooks append
 *   the hook input (with camelCase `conversationId`) to `sessions.log` and emit `{}` on stdout, without touching
 *   `~/.gemini/` or the user's `statusLine`.
 *
 * The last id in the log is the terminal's conversation, and a restart resumes it: a conversation is never taken by its
 * folder and time, and the providers' own files are not searched for it.
 */
class AgentTerminalIdentity {
 static inline final READ_BYTES:Int = 64 * 1024;
 static inline final MAX_LOG_BYTES:Int = 4 * 1024 * 1024;

 /** The terminal's folder under the service's state folder; null when there is no state folder. */
 public static function folder(state:Null<String>, terminal:String):Null<String> {
  if (state == null || terminal == null || terminal == "") return null;
  return Path.join([state, "agent-identity", haxe.crypto.Sha256.encode(terminal).substr(0, 24)]);
 }

 /** A path a command shim and the reporting shell pass unchanged: absolute, plain characters, no quotes. */
 static function plain(path:String):Bool
  return path.length <= 900 && path.indexOf("..") < 0 && ~/^([A-Za-z]:[\\\/]|\/)[A-Za-z0-9 _.\\\/:-]+$/.match(path);

 /**
  * The arguments that make the terminal's provider report its conversation into the log of `folder`; none when the
  * folder cannot be used (its path has characters a command line or a shell would change, or it cannot be written).
  * `fresh` empties the log: a terminal's first start, whose conversation is the one it is given.
  */
 public static function reporting(provider:String, folder:Null<String>, fresh:Bool):Array<String> {
  if (folder == null || provider == "opencode") return [];
  try {
   var full = Path.normalize(folder);
   if (!plain(full)) return [];
   var parent = Path.directory(full);
   if (!FileSystem.exists(parent)) FileSystem.createDirectory(parent);
   if (!FileSystem.exists(full)) FileSystem.createDirectory(full);
   var log = Path.join([full, "sessions.log"]);
   var activityLog = Path.join([full, "activity.log"]);
   // Best effort: a log that cannot be removed leaves the reporting on, as before haxeon's deletes threw.
   if (fresh && FileSystem.exists(log)) try FileSystem.deleteFile(log) catch (_:Dynamic) {}
   if (FileSystem.exists(activityLog)) try FileSystem.deleteFile(activityLog) catch (_:Dynamic) {}
   var windows = Sys.systemName() == "Windows";
   switch (provider) {
    case "claude":
     // Windows: PowerShell, which every Windows has (Git Bash is optional); elsewhere the hook's default shell.
     var hook:ClaudeCommandHook = windows
      ? {type: "command", shell: "powershell", timeout: 10,
       command: "$t=[Console]::In.ReadToEnd(); Add-Content -LiteralPath '" + log + "' -Value $t"}
      : {type: "command", timeout: 10, command: "cat >> '" + log + "'; echo >> '" + log + "'"};
     function claudeActivityHook(state:String):ClaudeCommandHook
      return windows
       ? {type: "command", shell: "powershell", timeout: 5,
        command: "Add-Content -LiteralPath '" + activityLog + "' -Value '" + state + "'"}
       : {type: "command", timeout: 5, command: "printf '%s\\n' '" + state + "' >> '" + activityLog + "'"};
     var settings = Path.join([full, "claude-settings.json"]);
     sys.io.File.saveContent(settings, haxe.Json.stringify({hooks: {
      SessionStart: [{hooks: [hook]}],
      UserPromptSubmit: [{hooks: [claudeActivityHook("working")]}],
      PreToolUse: [{hooks: [claudeActivityHook("working")]}],
      Notification: [{hooks: [claudeActivityHook("waiting")]}],
      Stop: [{hooks: [claudeActivityHook("idle")]}]
     }}, null, " "));
     return ["--settings", settings];
    case "codex":
     // The program gets the turn as JSON in its last argument. The setting is a TOML list of literal strings: it has
     // no `"`, which a Windows command shim would take as quoting.
     var script = Path.join([full, windows ? "codex-notify.ps1" : "codex-notify.sh"]);
     sys.io.File.saveContent(script, windows
      ? "param([string]$turn)\r\nAdd-Content -LiteralPath '" + log + "' -Value $turn\r\nAdd-Content -LiteralPath '" + activityLog + "' -Value 'idle'\r\n"
      : "printf '%s\\n' \"$1\" >> '" + log + "'\nprintf 'idle\\n' >> '" + activityLog + "'\n");
     var program = windows ? ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", script] : ["sh", script];
     return ["-c", "notify=[" + [for (part in program) "'" + part + "'"].join(",") + "]"];
    case "pi":
     var extension = Path.join([full, "pi-identity.mjs"]);
     var actJson = haxe.Json.stringify(activityLog);
     sys.io.File.saveContent(extension, 'import { appendFileSync } from "node:fs";\n'
      + "function reportActivity(state) { try { appendFileSync(" + actJson + ', state + "\\n"); } catch {} }\n'
      + "export default function (pi) {\n"
      + ' pi.on("session_start", (_event, ctx) => {\n'
      + "  try { appendFileSync(" + haxe.Json.stringify(log)
      + ', JSON.stringify({ session_id: ctx.sessionManager.getSessionId() }) + "\\n"); } catch {}\n'
      + '  reportActivity("idle");\n'
      + " });\n"
      + ' try { pi.on("agent_start", () => reportActivity("working")); } catch {}\n'
      + ' try { pi.on("turn_start", () => reportActivity("working")); } catch {}\n'
      + ' try { pi.on("agent_end", () => reportActivity("idle")); } catch {}\n'
      + "}\n");
     return ["--extension", extension];
    case "antigravity":
     var agentsDir = Path.join([full, ".agents"]);
     if (!FileSystem.exists(agentsDir)) FileSystem.createDirectory(agentsDir);
     // SessionStart and Stop record conversationId to sessions.log; high-frequency activity hooks write only to activity.log
     // so tool payloads never bloat sessions.log past MAX_LOG_BYTES.
     var identityScript = Path.join([full, windows ? "agy-identity.ps1" : "agy-identity.sh"]);
     sys.io.File.saveContent(identityScript, windows
      ? "param([string]$state)\r\n$t=[Console]::In.ReadToEnd()\r\nif ($t) { Add-Content -LiteralPath '" + log + "' -Value $t }\r\nif ($state) { Add-Content -LiteralPath '" + activityLog + "' -Value $state }\r\nWrite-Output '{}'\r\n"
      : "state=\"$1\"\ncat >> '" + log + "'\necho >> '" + log + "'\nif [ -n \"$state\" ]; then printf '%s\\n' \"$state\" >> '" + activityLog + "'; fi\nprintf '{}\\n'\n");
     var activityScript = Path.join([full, windows ? "agy-activity.ps1" : "agy-activity.sh"]);
     sys.io.File.saveContent(activityScript, windows
      ? "param([string]$state)\r\nif ($state) { Add-Content -LiteralPath '" + activityLog + "' -Value $state }\r\nWrite-Output '{}'\r\n"
      : "if [ -n \"$1\" ]; then printf '%s\\n' \"$1\" >> '" + activityLog + "'; fi\nprintf '{}\\n'\n");
     function agyHandler(targetScript:String, ?state:String):AntigravityCommandHook {
      var cmd = windows
       ? "powershell -NoProfile -ExecutionPolicy Bypass -File \"" + targetScript + "\"" + (state == null ? "" : " " + state)
       : "sh '" + targetScript + "'" + (state == null ? "" : " " + state);
      return {type: "command", command: cmd, timeout: 10};
     }
     var hooks = Path.join([agentsDir, "hooks.json"]);
     sys.io.File.saveContent(hooks, haxe.Json.stringify({"exosuit-identity": {
      SessionStart: [agyHandler(identityScript, "idle")],
      BeforeAgent: [agyHandler(activityScript, "working")],
      BeforeTool: [agyHandler(activityScript, "working")],
      Notification: [agyHandler(activityScript, "waiting")],
      Stop: [agyHandler(identityScript, "idle")]
     }}, null, " "));
     return ["--add-dir", full];
    default:
   }
  } catch (_:Dynamic) {}
  return [];
 }

 /** The last conversation id the terminal's provider reported; null when it reported none. */
 public static function reported(folder:Null<String>):Null<String> {
  var result = readReported(folder, -1);
  return result == null ? null : result.session;
 }

 /**
  * Reads the latest hook-reported conversation id from `sessions.log` in `folder` when its file size differs
  * from `lastSize` (pass `-1` to always read). Returns null when unchanged, missing, or unreadable.
  */
 public static function readReported(folder:Null<String>, lastSize:Int):Null<{session:Null<String>, size:Int}> {
  if (folder == null) return null;
  try {
   var log = Path.join([folder, "sessions.log"]);
   // A report is a few hundred bytes per conversation start or turn; a log far larger than that is not one.
   var metadata = core.LocalFiles.metadata(log);
   if (metadata == null || metadata.size <= 0 || metadata.size == lastSize || metadata.size > MAX_LOG_BYTES) return null;
   var bytes = sys.io.File.getBytes(log);
   var from = bytes.length > READ_BYTES ? bytes.length - READ_BYTES : 0;
   var text = bytes.getString(from, bytes.length - from);
   // Claude and Pi report `session_id`, Codex `thread-id`, Antigravity `conversationId`.
   var pattern = ~/"(session_id|thread-id|conversationId)"\s*:\s*"([0-9A-Za-z][0-9A-Za-z._-]{0,127})"/;
   var last:Null<String> = null;
   var pos = 0;
   var len = text.length;
   while (pos < len && pattern.matchSub(text, pos)) {
    last = pattern.matched(2);
    var m = pattern.matchedPos();
    pos = m.pos + m.len;
   }
   return {session: last, size: bytes.length};
  } catch (_:Dynamic) {}
  return null;
 }

 /**
  * Reads the latest hook-reported activity state ("working", "waiting", "idle") from `activity.log` in `folder`
  * if its file size differs from `lastSize`. Returns null when unchanged, missing, or unreadable.
  */
 public static function readActivity(folder:Null<String>, lastSize:Int):Null<{state:String, size:Int}> {
  if (folder == null) return null;
  try {
   var log = Path.join([folder, "activity.log"]);
   var metadata = core.LocalFiles.metadata(log);
   if (metadata == null || metadata.size <= 0 || metadata.size == lastSize || metadata.size > MAX_LOG_BYTES) return null;
   var bytes = sys.io.File.getBytes(log);
   var tail = 512;
   var from = bytes.length > tail ? bytes.length - tail : 0;
   var text = bytes.getString(from, bytes.length - from);
   var lines = text.split("\n");
   var i = lines.length - 1;
   while (i >= 0) {
    var line = StringTools.trim(lines[i]);
    if (line == "working" || line == "waiting" || line == "idle")
     return {state: line, size: bytes.length};
    i--;
   }
  } catch (_:Dynamic) {}
  return null;
 }

 /** Removes the terminal's folder (the terminal was removed). Never follows symlinks or junctions; depth capped at 2. */
 public static function remove(folder:Null<String>):Void {
  removeBounded(folder, 0);
 }

 static function removeBounded(folder:Null<String>, depth:Int):Void {
  if (folder == null || depth > 2) return;
  try {
   if (!FileSystem.exists(folder)) return;
   // Every entry it can (including nested hook folders such as `.agents`), then the folder.
   for (entry in core.LocalFiles.readDirectoryEntries(folder)) {
    var child = Path.join([folder, entry.name]);
    try {
     if (entry.isLink) {
      // Never recurse into symlinks or Windows junctions; unlink only the link itself.
      if (entry.isDirectory && Sys.systemName() == "Windows") {
       try FileSystem.deleteDirectory(child) catch (_:Dynamic) FileSystem.deleteFile(child);
      } else {
       FileSystem.deleteFile(child);
      }
     } else if (entry.isDirectory) {
      if (depth < 2) removeBounded(child, depth + 1);
     } else {
      FileSystem.deleteFile(child);
     }
    } catch (_:Dynamic) {}
   }
   FileSystem.deleteDirectory(folder);
  } catch (_:Dynamic) {}
 }
}
