package terminalsession;

/** Local shell profile. The program path must be absolute. */
class TerminalProfile {
    public final program:String;
    public final arguments:Array<String>;
    public final cwd:String;
    public final environment:Map<String, String>;

    public function new(program:String, arguments:Array<String>, cwd:String,
            ?environment:Map<String, String>) {
        if (program == null || !absolute(program))
            throw "Terminal program must have an absolute path";
        this.program = program;
        this.arguments = arguments == null ? [] : arguments.copy();
        this.cwd = cwd;
        this.environment = environment == null ? null : environment.copy();
    }

    public static function shell(?cwd:String, ?environment:Map<String, String>):TerminalProfile {
        if (Sys.systemName() == "Windows") return windowsShell(cwd, environment);
        var path = Sys.getEnv("SHELL");
        if (path == null || !StringTools.startsWith(path, "/")) path = "/bin/sh";
        return new TerminalProfile(path, [], cwd, environment);
    }

    /** Rejects control characters and shell metacharacters while permitting safe Windows/POSIX path characters (`~`, `()`, `+`, spaces). */
    static function safePathBody(text:String, allowQuotes:Bool):Bool {
        if (text == null || text.indexOf("..") >= 0) return false;
        for (i in 0...text.length) {
            var c = StringTools.fastCodeAt(text, i);
            // Reject ASCII control chars (incl. DEL), &, |, ;, <, >, %, !, ^, `, $, and unpermitted quotes.
            if (c < 32 || c == 127 || c == 38 || c == 124 || c == 59 || c == 60 || c == 62
                || c == 37 || c == 33 || c == 94 || c == 96 || c == 36)
                return false;
            if (!allowQuotes && (c == 34 || c == 39))
                return false;
        }
        return true;
    }

    /** An absolute path of safe characters (a settings, skill, or extension file), which a command shim passes through unchanged. */
    static function plainPath(argument:String):Bool
        return argument.length <= 1024 && absolute(argument) && safePathBody(argument, false);

    /** A setting whose value is a list of literal strings of safe characters (Codex `notify=['program','path']`): no `"`. */
    static function plainList(argument:String):Bool
        return argument.length <= 2048 && safePathBody(argument, true)
            && argument.indexOf("\"") < 0
            && ~/^[a-z_]{1,64}=\['[^']*'(,'[^']*')*\]$/.match(argument);

    /** A key=value config override with safe characters or quoted TOML string (Codex `-c model_instructions_file="..."` / `'...'`). */
    static function plainSetting(argument:String):Bool {
        if (argument == null || argument.length > 2048) return false;
        if (~/^[a-z_]{1,64}=[A-Za-z0-9._-]{1,128}$/.match(argument)) return true;
        var eq = argument.indexOf("=");
        if (eq <= 0 || eq > 64 || !~/^[a-z_]+$/.match(argument.substr(0, eq))) return false;
        var val = argument.substr(eq + 1);
        if (val.length < 2) return false;
        var first = StringTools.fastCodeAt(val, 0);
        var last = StringTools.fastCodeAt(val, val.length - 1);
        if (first == 39 && last == 39) {
            var inner = val.substr(1, val.length - 2);
            return inner.indexOf("'") < 0 && inner.indexOf("\"") < 0 && safePathBody(inner, false);
        }
        if (first == 34 && last == 34) {
            var inner = val.substr(1, val.length - 2);
            // Allow escaped \" and \\ inside TOML double-quoted strings, plus literal ', ~, (), +, spaces.
            var unescaped = StringTools.replace(StringTools.replace(inner, "\\\\", ""), "\\\"", "");
            return unescaped.indexOf("\"") < 0 && safePathBody(unescaped, true);
        }
        return false;
    }

    /** Whether a resolved Windows `.cmd`/`.bat` path is safe to pass through `cmd.exe /d /c call`. */
    static function safeBatchPath(path:String):Bool {
        if (path == null || path.length == 0 || path.length > 1024) return false;
        var hasSpace = path.indexOf(" ") >= 0 || path.indexOf("\t") >= 0;
        for (i in 0...path.length) {
            var c = StringTools.fastCodeAt(path, i);
            // Reject cmd.exe metacharacters and control characters; when unquoted (no spaces), also reject parens/delimiters.
            if (c < 32 || c == 34 || c == 37 || c == 33 || c == 38 || c == 124 || c == 60 || c == 62 || c == 94)
                return false;
            if (!hasSpace && (c == 40 || c == 41 || c == 59 || c == 44 || c == 61))
                return false;
        }
        return true;
    }

    /**
     * Interactive CLI, without a command string injected into a shell. `extra` comes after the program (and its script
     * override): the provider's own arguments, such as the conversation to resume. Each must be a plain word (letters,
     * digits, `.`, `_`, `-`), an absolute path of plain characters or a list of such, because a Windows command shim
     * passes them through the command processor.
     */
    public static function agent(provider:String, cwd:String, ?extra:Array<String>, ?environment:Map<String, String>):TerminalProfile {
        if (extra == null) extra = [];
        for (argument in extra)
            if (!~/^[A-Za-z0-9-][A-Za-z0-9._-]{0,127}$/.match(argument) && !plainPath(argument) && !plainList(argument) && !plainSetting(argument))
                throw "Invalid terminal agent argument";
        if (["codex", "claude", "pi", "antigravity", "opencode"].indexOf(provider) < 0) throw "Unsupported terminal agent provider";
        var overrideName = "EXOSUIT_" + provider.toUpperCase() + "_BIN";
        var configured = Sys.getEnv(overrideName);
        var commands = configured != null && StringTools.trim(configured) != ""
            ? [StringTools.trim(configured)]
            : provider == "antigravity" ? ["agy", "antigravity"] : [provider];
        var script = Sys.getEnv("EXOSUIT_" + provider.toUpperCase() + "_SCRIPT");
        var arguments = script == null || script.length == 0 ? [] : [script];
        var windows = Sys.systemName() == "Windows";
        var path = Sys.getEnv("PATH");
        var extensions = windows ? [".exe", ".cmd", ".bat", ""] : [""];
        var candidates:Array<String> = [];
        for (command in commands) {
            if (absolute(command)) candidates.push(command);
            else if (path != null) for (directory in path.split(windows ? ";" : ":")) {
                if (directory.length == 0) continue;
                for (extension in extensions) candidates.push(haxe.io.Path.join([directory, command + extension]));
            }
        }
        for (candidate in candidates) {
            if (!sys.FileSystem.exists(candidate) || sys.FileSystem.isDirectory(candidate)) continue;
            var resolved = sys.FileSystem.fullPath(candidate);
            if (windows && (StringTools.endsWith(resolved.toLowerCase(), ".cmd") || StringTools.endsWith(resolved.toLowerCase(), ".bat"))) {
                var processor = Sys.getEnv("ComSpec");
                if (processor == null || !absolute(processor)) throw "Command processor is unavailable";
                if (arguments.length > 0) throw "Script overrides require an executable rather than a command shim";
                if (!safeBatchPath(resolved)) throw "Unsafe command shim path";
                // Prefix with `call` so the command string after `/c` does not start with `"` — otherwise `cmd.exe`
                // strips the first and last quotes when both the `.cmd` path and an argument contain spaces (>2 quotes).
                return new TerminalProfile(processor, ["/d", "/c", "call", resolved].concat(extra), cwd, environment);
            }
            return new TerminalProfile(resolved, arguments.concat(extra), cwd, environment);
        }
        throw 'The $provider CLI was not found on the workspace host PATH';
    }

    /** PowerShell 7 from PATH, then Windows PowerShell, then the command processor. */
    static function windowsShell(?cwd:String, ?environment:Map<String, String>):TerminalProfile {
        var path = Sys.getEnv("PATH");
        if (path != null)
            for (directory in path.split(";")) {
                if (directory.length == 0) continue;
                var candidate = haxe.io.Path.join([directory, "pwsh.exe"]);
                if (absolute(candidate) && sys.FileSystem.exists(candidate))
                    return new TerminalProfile(candidate, ["-NoLogo"], cwd, environment);
            }
        var root = Sys.getEnv("SystemRoot");
        if (root != null) {
            var powershell = root + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe";
            if (sys.FileSystem.exists(powershell))
                return new TerminalProfile(powershell, ["-NoLogo"], cwd, environment);
        }
        var processor = Sys.getEnv("ComSpec");
        if (processor == null || !absolute(processor))
            processor = (root == null ? "C:\\Windows" : root) + "\\System32\\cmd.exe";
        return new TerminalProfile(processor, [], cwd, environment);
    }

    /** POSIX paths start at the root; Windows paths start at a drive or UNC share. */
    static function absolute(path:String):Bool {
        if (Sys.systemName() != "Windows") return StringTools.startsWith(path, "/");
        return ~/^[A-Za-z]:[\\\/]/.match(path) || StringTools.startsWith(path, "\\\\");
    }

    public function copy():TerminalProfile
        return new TerminalProfile(program, arguments, cwd, environment);

    /** Snapshot the parent environment and apply terminal-specific settings. */
    public function childEnvironment():Array<String> {
        var inherited = Sys.environment();
        inherited.remove("NO_COLOR");
        inherited.set("TERM", "xterm-256color");
        var windows = Sys.systemName() == "Windows";
        if (environment != null)
            for (name in environment.keys()) {
                if (name == "NO_COLOR" || name == "TERM") continue;
                if (name.length == 0 || name.indexOf("=") >= 0 || containsNul(name))
                    throw "Invalid terminal environment name";
                var value = environment.get(name);
                if (value == null || containsNul(value))
                    throw "Invalid terminal environment value";
                if (windows) {
                    var target = name.toUpperCase();
                    for (existing in [for (k in inherited.keys()) k])
                        if (existing != name && existing.toUpperCase() == target) inherited.remove(existing);
                }
                inherited.set(name, value);
            }
        var result:Array<String> = [];
        for (name in inherited.keys()) result.push(name + "=" + inherited.get(name));
        return result;
    }

    static function containsNul(text:String):Bool {
        for (i in 0...text.length) if (StringTools.fastCodeAt(text, i) == 0) return true;
        return false;
    }
}
