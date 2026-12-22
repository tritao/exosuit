package exohost.control;

import haxe.Json;
import haxe.io.Bytes;
import haxe.io.Path;
import haxeon.platform.app.Runtime;
import exohost.ExohostControl;
import sys.FileSystem;
import workspace.service.SessionLineage;
import workspace.transport.NativeRpcHub;
import workspace.transport.NativeRpcTransport;

/**
	`exosuitctl`, exohost's command line for the control plane (docs/design/exosuitctl/TDD-exosuit-ctl.md §8.2): Pragtical's
	command set (`list`, `status`, `focus`, `open`, `documents`, `save`, `project`, `call`) plus `quit` and `watch`, with
	Pragtical's options and exit codes. `exosuitctl` is exohost run with `--ctl` (scripts/exosuitctl.cmd); `exohost` itself takes
	`open`, `focus`, `documents`, `save`, `project` and `call` with the same meaning.

	Every command is a `control` request on exohost's main pipe; exohost routes it to a window (§6). exohost is always on, so a
	call that finds it down starts it and tries again for 2 s.
**/
class ExosuitCtl {
	public static final USAGE:String = [
		"usage: exosuitctl [options] <command>",
		"  list                         the Exosuit windows: id, pid, context and workspace folders",
		"  status                       the window's status (the most recently used, or --instance)",
		"  focus                        bring the window to the front",
		"  open PATH[:LINE[:COL]]...    open files (a tab) or folders (the workspace that holds it, or a new one named after it)",
		"  documents                    the window's open documents; * marks unsaved ones",
		"  save [PATH]                  save every document, or one",
		"  project add|change PATH      add a folder to the window's workspace, or open the workspace that holds it",
		"  call METHOD [JSON]           any control method with JSON params (e.g. exosuit.ui.snapshot, exosuit.state.get)",
		"  quit [--mode prompt|recover|save]  close the window (prompt asks about unsaved work)",
		"  watch [EVENT...]             print events as JSON lines until interrupted (all of them when none is named)",
		"  devices                      remote access: paired and pending devices, as JSON",
		"  approve --code NNNNNN [DEVICE] [WORKSPACE...]  approve the one pending device that shows this code (spaces are ignored: --code 760823 or --code \"760 823\"), granting the workspaces",
		"  dispatch spawn|rename|send|read|list|wait|watch|approve|stop ...  orchestrate & manage Exosuit sessions & terminals directly via exohost",
		"  layout get|split|move-tab|focus|swap|zoom|equalize|close-pane|dock|tile-children ...  drive splits, docking, and child tiling in the active window",
		"  mcp                          run the exosuit-dispatch JSON-RPC 2.0 MCP stdio server",
		"options: --instance ID, --new-window, --line N, --column N, --timeout N[s|ms] (default 5 s), --output text|json",
		"exit codes: 0 ok, 2 usage, 3 no such window, 4 connection or timeout, 5 the window refused, 6 protocol, 7 internal"
	].join("\n");

	static var json = false;
	static var timeout = 5.0;
	/** How long a call waits for an exohost it started. */
	static inline final START_SECONDS = 15.0;
	static var instance:Null<String> = null;

	public static function run(arguments:Array<String>):Int {
		// Dispatch and MCP commands have their own option sets; route before global flag parsing.
		if (arguments.length > 0 && arguments[0] == "mcp")
			return ExosuitMcpServer.run();
		if (arguments.length > 0 && arguments[0] == "dispatch")
			return runDispatch(arguments.slice(1));
		if (arguments.length > 0 && arguments[0] == "layout")
			return runLayout(arguments.slice(1));
		// Also support global flags (--json, --instance, --timeout, --output) placed before `layout`.
		var preJson = false;
		var preTimeout:Null<Float> = null;
		var preInstance:Null<String> = null;
		var scan = 0;
		while (scan < arguments.length) {
			var a = arguments[scan];
			if (a == "--json") { preJson = true; scan++; }
			else if (a == "--output" && scan + 1 < arguments.length) { preJson = arguments[scan + 1] == "json"; scan += 2; }
			else if (a == "--instance" && scan + 1 < arguments.length) { preInstance = arguments[scan + 1]; scan += 2; }
			else if (a == "--timeout" && scan + 1 < arguments.length) {
				try preTimeout = seconds(arguments[scan + 1]) catch (_:Usage) break;
				scan += 2;
			}
			else if (a == "layout") return runLayout(arguments.slice(scan + 1), preJson, preTimeout, preInstance);
			else break;
		}
		var words:Array<String> = [];
		var line:Null<Int> = null, column:Null<Int> = null, newWindow = false, mode = "prompt", code:Null<String> = null;
		var index = 0;
		try {
			while (index < arguments.length) {
				var argument = arguments[index++];
				function value():String {
					if (index >= arguments.length)
						throw new Usage(argument + " needs a value");
					return arguments[index++];
				}
				switch argument {
					case "--instance":
						instance = value();
					case "--output":
						var output = value();
						if (output != "text" && output != "json")
							throw new Usage("--output is text or json");
						json = output == "json";
					case "--json":
						json = true;
					case "--timeout":
						timeout = seconds(value());
					case "--line":
						line = number(value());
					case "--column":
						column = number(value());
					case "--mode":
						mode = value();
					case "--code":
						code = value();
					case "--new-window":
						newWindow = true;
					case "--project":
						value(); // Pragtical's project filter for routing; exohost routes by path itself.
					case "-h" | "--help" | "help":
						print(USAGE);
						return 0;
					default:
						words.push(argument);
				}
			}
			if (words.length == 0)
				throw new Usage("no command");
			var command = words.shift() ?? throw new Usage("no command");
			switch command {
				case "list":
					var result = call("exosuit.instances", {}, null);
					var instances:Array<Dynamic> = result.instances;
					if (json)
						print(Json.stringify(result));
					else if (instances.length == 0)
						print("no Exosuit window is open");
					else
						for (item in instances)
							print(item.instance_id + "  pid " + item.pid + "  " + (item.context == null ? "-" : item.context) + "  "
								+ (item.project_roots : Array<String>).join(", "));
				case "status":
					report(call("instance.status", {}, null));
				case "focus":
					report(call("window.focus", {}, null));
				case "open":
					if (words.length == 0)
						throw new Usage("open needs a path");
					var opened:Array<Dynamic> = [];
					for (word in words) {
						var target = location(word, line, column);
						if (newWindow) {
							opened.push(call("exosuit.window.new", {paths: [target.path]}, null));
							continue;
						}
						var params:Dynamic = {path: target.path};
						if (target.line != null)
							params.line = target.line;
						if (target.column != null)
							params.column = target.column;
						opened.push(call("editor.open", params, {path: target.path}));
					}
					if (!newWindow)
						call("window.focus", {}, {path: location(words[words.length - 1], null, null).path});
					report(opened.length == 1 ? opened[0] : {opened: opened});
				case "documents":
					var result = call("editor.documents", {}, null);
					if (json)
						print(Json.stringify(result));
					else
						for (document in (result.documents : Array<Dynamic>))
							print((document.modified == true ? "* " : "  ") + (document.path == null ? document.document_id : document.path));
				case "save":
					report(call("editor.save", words.length > 0 ? {path: FileSystem.absolutePath(words[0])} : {}, null));
				case "project":
					if (words.length != 2 || (words[0] != "add" && words[0] != "change"))
						throw new Usage("project add|change PATH");
					var path = FileSystem.absolutePath(words[1]);
					report(call("project." + words[0], {path: path}, {path: path}));
				case "call":
					if (words.length < 1 || words.length > 2)
						throw new Usage("call METHOD [JSON]");
					var params:Dynamic = {};
					if (words.length == 2)
						try params = Json.parse(words[1]) catch (_:Dynamic) throw new Usage("the params are not JSON");
					print(Json.stringify(call(words[0], params, null)));
				case "quit":
					if (mode != "prompt" && mode != "recover" && mode != "save")
						throw new Usage("--mode is prompt, recover or save");
					report(call("exosuit.quit", {mode: mode}, null));
				case "watch":
					return watch(words);
				case "devices":
					print(Json.stringify(remote({op: "remote-devices"})));
				case "approve":
					// Approves only the pending device whose code is the one the person compared with the device's screen.
					if (code == null)
						throw new Usage("approve needs --code NNNNNN: the code the device shows");
					if (digits(code) == "")
						throw new Usage("--code needs the digits the device shows");
					var pending:Array<Dynamic> = remote({op: "remote-devices"}).pending ?? [];
					var named = words.length > 0 && !StringTools.startsWith(words[0], "workspace-") ? words.shift() : null;
					var matching = [for (item in pending) if (digits(item.authenticationCode) != "" && digits(item.authenticationCode) == digits(code) && (named == null || item.deviceId == named)) item];
					if (matching.length != 1)
						throw new Failed(new ControlError("not_found", matching.length == 0 ? "no pending device has code " + code : "more than one pending device has code " + code), 3);
					print(Json.stringify(remote({op: "remote-approve", deviceId: matching[0].deviceId, workspaces: [for (id in words) {workspace: id, preset: "all"}]}, 60)));
				default:
					throw new Usage("unknown command " + command);
			}
			return 0;
		} catch (usage:Usage) {
			Sys.stderr().writeString("exosuitctl: " + usage.message + "\n" + USAGE + "\n");
			return 2;
		} catch (failure:Failed) {
			if (json)
				print(Json.stringify({error: failure.error.json()}));
			else
				Sys.stderr().writeString("exosuitctl: " + failure.error.code + ": " + failure.error.message + "\n");
			return failure.exit;
		}
	}

	/**
		`path:line[:col]` (Q16): the suffix counts only when it is digits and the whole string is not an existing file, so
		`C:\a.txt` is a path and `C:\a.txt:12` is line 12. `--line` and `--column` win over a suffix.
	**/
	public static function location(word:String, line:Null<Int>, column:Null<Int>):{path:String, line:Null<Int>, column:Null<Int>} {
		var path = word, foundLine:Null<Int> = null, foundColumn:Null<Int> = null;
		if (!FileSystem.exists(word)) {
			var suffix = ~/^(.+?):([0-9]+)(?::([0-9]+))?$/;
			if (suffix.match(word) && suffix.matched(1).length > 1) {
				path = suffix.matched(1);
				var columnText = suffix.matched(3);
				if (columnText != null)
					foundColumn = decimal(columnText);
				foundLine = decimal(suffix.matched(2));
			}
		}
		return {path: FileSystem.absolutePath(path), line: line != null ? line : foundLine, column: column != null ? column : foundColumn};
	}

	/** A decimal number; `Std.parseInt` reads a leading 0 as octal in haxeon (docs/haxeon-compiler-bugs.md). */
	/** `text` with every character but the digits removed: a pairing code prints as "760 823" and is compared as 760823. */
	public static function digits(text:Null<String>):String {
		var kept = new StringBuf();
		for (index in 0...(text == null ? 0 : text.length)) {
			var code = StringTools.fastCodeAt(text, index);
			if (code >= 48 && code <= 57)
				kept.addChar(code);
		}
		return kept.toString();
	}

	static function decimal(text:String):Int {
		var result = 0;
		for (index in 0...text.length)
			result = result * 10 + (text.charCodeAt(index) - 48);
		return result;
	}

	static function number(text:String):Int {
		if (!~/^[0-9]+$/.match(text))
			throw new Usage("not a number: " + text);
		return decimal(text);
	}

	static function seconds(text:String):Float {
		var pattern = ~/^([0-9]+(?:\.[0-9]+)?)(ms|s)?$/;
		if (!pattern.match(text))
			throw new Usage("--timeout takes seconds, or a value with ms or s");
		var value = Std.parseFloat(pattern.matched(1));
		return pattern.matched(2) == "ms" ? value / 1000 : value;
	}

	static function report(result:Dynamic):Void
		print(json ? Json.stringify(result) : text(result));

	/** A result as `key: value` lines. */
	static function text(result:Dynamic):String {
		if (result == null || !Reflect.isObject(result))
			return Std.string(result);
		var lines = [for (field in Reflect.fields(result)) {
			var value:Dynamic = Reflect.field(result, field);
			field + ": " + (Std.isOfType(value, String) ? value : Json.stringify(value));
		}];
		return lines.join("\n");
	}

	/** One control call; throws Failed with its exit code. `target` adds routing to `--instance`. */
	static function call(method:String, params:Dynamic, target:Dynamic):Dynamic {
		var routing:Dynamic = target == null ? {} : target;
		if (instance != null)
			routing.instance_id = instance;
		var request = {op: "control", version: 1, client_id: "exohostctl:" + Sys.getPid(), method: method, params: params, target: routing};
		if (ExohostControl.request({op: "status"}, 0.5) == null) {
			// exohost is always on: a call that finds it down starts it and waits until it answers. A cold start (loading
			// the runtime, listening, the first machine read) takes a few seconds.
			startExohost();
			var deadline = Sys.time() + START_SECONDS;
			while (Sys.time() < deadline && ExohostControl.request({op: "status"}, 0.5) == null)
				Sys.sleep(0.2);
		}
		var reply = ExohostControl.request(request, timeout);
		if (reply == null)
			throw new Failed(ControlError.retry("timeout", "exohost did not answer within " + timeout + " s"), 4);
		if (Reflect.field(reply, "ok") != true) {
			var error = ControlError.read(Reflect.field(reply, "error"));
			throw new Failed(error, error.exitCode());
		}
		var result:Dynamic = Reflect.field(reply, "result");
		return result == null ? {} : result;
	}

	/** One exohost control request (`remote-*`); throws Failed (exit 4) when exohost does not answer, or its error. */
	static function remote(request:Dynamic, seconds:Float = 15):Dynamic {
		var reply = ExohostControl.request(request, seconds);
		if (reply == null)
			throw new Failed(ControlError.retry("timeout", "exohost did not answer within " + seconds + " s"), 4);
		if (Reflect.field(reply, "ok") != true)
			throw new Failed(ControlError.read(Reflect.field(reply, "error")), 5);
		return reply;
	}

	static function startExohost():Void {
		var launcher = ExohostClient.findLauncher();
		if (launcher == null)
			launcher = core.LocalFiles.fullPath(Sys.programPath());
		try ExohostClient.startDaemon(launcher) catch (_:Dynamic) {}
	}

	/** `watch`: subscribes and prints every event as one JSON line until exohost closes the connection. */
	static function watch(names:Array<String>, ?filterWorkspace:String, ?filterParent:String):Int {
		var runtime = Runtime.start();
		var hub = new NativeRpcHub(runtime.events, 4, 4, ExohostLink.MAX_MESSAGE_BYTES);
		var transport:Null<std.rpc.MessageTransport> = null;
		var failed = false;
		hub.connect(NativeRpcHub.local(ExohostPaths.endpoint()), function(result) {
			switch result {
				case Ok(opened):
					transport = opened;
				default:
					failed = true;
			}
		});
		var subscribed = false, sent = false;
		var deadline = Sys.time() + timeout;
		var params:Dynamic = {names: names};
		if (instance != null)
			params.instance = instance;
		while (!failed) {
			runtime.events.wait(0.2);
			for (_ in 0...64)
				if (!runtime.events.poll())
					break;
			var current = transport;
			if (current == null) {
				if (Sys.time() > deadline)
					break;
				continue;
			}
			if (!current.isOpen())
				break;
			if (!sent)
				sent = current.send(Bytes.ofString(Json.stringify({op: "control", version: 1, client_id: "exohostctl:" + Sys.getPid(),
					method: "exosuit.events.subscribe", params: params})));
			while (true) {
				var received = current.receive();
				if (received == null)
					break;
				if (!subscribed) {
					subscribed = true;
					continue;
				}
				var line = received.toString();
				if ((filterWorkspace != null && filterWorkspace != "") || (filterParent != null && filterParent != "")) {
					if (!matchesDispatchFilter(line, filterWorkspace, filterParent)) continue;
				}
				Sys.stdout().writeString(line + "\n");
				Sys.stdout().flush();
			}
		}
		hub.dispose();
		runtime.dispose();
		if (!subscribed) {
			Sys.stderr().writeString("exosuitctl: timeout: exohost did not answer\n");
			return 4;
		}
		return 0;
	}

	public static function matchesDispatchFilter(line:String, filterWorkspace:Null<String>, filterParent:Null<String>):Bool {
		var hasFilter = (filterWorkspace != null && filterWorkspace != "") || (filterParent != null && filterParent != "");
		try {
			var parsed:Dynamic = Json.parse(line);
			var payload:Dynamic = Reflect.field(parsed, "data");
			if (payload == null || !Reflect.isObject(payload)) return !hasFilter;
			if (filterWorkspace != null && filterWorkspace != "") {
				var ws = exohost.ExohostRecord.ExohostRecords.stringField(payload, "workspace");
				if (ws != filterWorkspace) return false;
			}
			if (filterParent != null && filterParent != "") {
				var p = exohost.ExohostRecord.ExohostRecords.stringField(payload, "parentRef");
				var ref = exohost.ExohostRecord.ExohostRecords.stringField(payload, "ref");
				if (p != filterParent && ref != filterParent) return false;
			}
			return true;
		} catch (_:Dynamic) {
			return !hasFilter;
		}
	}

	static function arrayItems(value:Dynamic):Array<Dynamic> {
		var raw:Dynamic = value == null ? null : Reflect.field(value, "items");
		if (raw != null && Std.isOfType(raw, Array)) {
			var typed:Array<Dynamic> = raw;
			return typed;
		}
		return [];
	}

	static function print(text:String):Void
		Sys.stdout().writeString(text + "\n");

	static final DISPATCH_USAGE:String = [
		"usage: exosuitctl dispatch <subcommand> [options]",
		"  spawn [--workspace ID] [--parent REF] [--mode chat|terminal] [--provider NAME] [--command CMD] [--prompt TEXT] [--cwd PATH] [--model ID] [--effort LEVEL] [--permissions TIER] [--name NAME] [--split right|down|left|up|tile|grid] [--notify-parent]",
		"  rename [--workspace ID] [--target REF] [a:<id>|t:<id>] <name...>",
		"  send [--workspace ID] [--mode prompt|steer|queue|input] [--no-submit] [--enter] <target> [text...]",
		"  read [--workspace ID] [--limit N] [--after CURSOR] [--no-scrollback] <target>",
		"  list [--workspace ID] [--parent REF] [--recursive]",
		"  wait [--workspace ID] [--parent REF] [--target REF]... [--until STATE[,STATE...]] [--since SEQ] [--idle-after MS] [--timeout N[s|ms]]",
		"  watch [--workspace ID] [--parent REF]",
		"  approve [--workspace ID] [--request ID] [--decision approve|deny|answer] [--text TEXT] <target>",
		"  stop [--workspace ID] [--no-cascade] [--delete] <target>",
		"  archive [--workspace ID] <target>",
		"  unarchive [--workspace ID] <target>",
		"  common: --json, --timeout N[s|ms] (defaults --workspace/--parent from EXOSUIT_WORKSPACE_ID / EXOSUIT_SESSION_ID / EXOSUIT_TERMINAL_ID)"
	].join("\n");

	static function runDispatch(arguments:Array<String>):Int {
		json = false;
		timeout = 30.0;
		instance = null;
		try {
			if (arguments.length == 0 || arguments[0] == "-h" || arguments[0] == "--help" || arguments[0] == "help") {
				print(DISPATCH_USAGE);
				return 0;
			}
			var sub = arguments[0];
			var rest = arguments.slice(1);
			var workspace:Null<String> = ExosuitMcpServer.envWorkspace();
			var parent:Null<String> = ExosuitMcpServer.envParent();
			var mode:Null<String> = null, provider:Null<String> = null, prompt:Null<String> = null, command:Null<String> = null;
			var cwd:Null<String> = null, model:Null<String> = null, effort:Null<String> = null;
			var permissions:Null<String> = null, name:Null<String> = null, after:Null<String> = null, resume:Null<String> = null, split:Null<String> = null;
			var requestId:Null<String> = null, decision = "approve", answerText:Null<String> = null;
			var limit:Null<Int> = null, since:Null<Int> = null, idleAfterMs:Null<Int> = null;
			var recursive = false, notifyParent = false, noSubmit = false, enterOnly = false, noScrollback = false, noCascade = false, deleteFlag = false;
			var targets:Array<String> = [];
			var until:Array<String> = [];
			var positional:Array<String> = [];
			var i = 0;
			while (i < rest.length) {
				var arg = rest[i++];
				function nextVal():String {
					if (i >= rest.length) throw new Usage(arg + " needs a value");
					return rest[i++];
				}
				switch arg {
					case "--workspace": workspace = nextVal();
					case "--parent": parent = nextVal();
					case "--mode": mode = nextVal();
					case "--provider": provider = nextVal();
					case "--prompt": prompt = nextVal();
					case "--command": command = nextVal();
					case "--cwd": cwd = nextVal();
					case "--model": model = nextVal();
					case "--effort": effort = nextVal();
					case "--permissions": permissions = nextVal();
					case "--name": name = nextVal();
					case "--resume": resume = nextVal();
					case "--split": split = nextVal();
					case "--after": after = nextVal();
					case "--request": requestId = nextVal();
					case "--decision": decision = nextVal();
					case "--text": answerText = nextVal();
					case "--limit": limit = number(nextVal());
					case "--since": since = number(nextVal());
					case "--idle-after": idleAfterMs = number(nextVal());
					case "--target": targets.push(nextVal());
					case "--until":
						for (part in nextVal().split(",")) {
							var trimmed = StringTools.trim(part);
							if (trimmed != "") until.push(trimmed);
						}
					case "--timeout": timeout = seconds(nextVal());
					case "--recursive": recursive = true;
					case "--notify-parent": notifyParent = true;
					case "--no-submit": noSubmit = true;
					case "--enter": enterOnly = true;
					case "--no-scrollback": noScrollback = true;
					case "--no-cascade": noCascade = true;
					case "--delete": deleteFlag = true;
					case "--json": json = true;
					case "--output":
						var output = nextVal();
						if (output != "text" && output != "json") throw new Usage("--output is text or json");
						json = output == "json";
					case "-h" | "--help":
						print(DISPATCH_USAGE);
						return 0;
					default:
						positional.push(arg);
				}
			}

			var params:Dynamic = {};
			if (workspace != null && workspace != "") Reflect.setField(params, "workspace", workspace);

			switch sub {
				case "spawn":
					if (parent != null && parent != "") Reflect.setField(params, "parent", parent);
					if (mode != null) Reflect.setField(params, "mode", mode);
					if (provider != null) Reflect.setField(params, "provider", provider);
					if (command != null) Reflect.setField(params, "command", command);
					if (prompt == null && command == null && positional.length > 0) prompt = positional.join(" ");
					if (prompt != null) Reflect.setField(params, "prompt", prompt);
					if (cwd != null) Reflect.setField(params, "cwd", FileSystem.absolutePath(cwd));
					if (model != null) Reflect.setField(params, "model", model);
					if (effort != null) Reflect.setField(params, "effort", effort);
					if (permissions != null) Reflect.setField(params, "permissions", permissions);
					if (name != null) Reflect.setField(params, "name", name);
					if (resume != null) Reflect.setField(params, "resume", resume);
					if (notifyParent) Reflect.setField(params, "notifyParent", true);
					var spawned = call("exosuit.dispatch.spawn", params, null);
					if (split != null && split != "") {
						var splitLower = StringTools.trim(split).toLowerCase();
						var spawnedRef:Null<String> = Reflect.field(spawned, "ref");
						try {
							if (splitLower == "tile" || splitLower == "stack" || splitLower == "grid") {
								var tileParams:Dynamic = {mode: splitLower == "grid" ? "grid" : "stack"};
								if (parent != null && parent != "") Reflect.setField(tileParams, "parent", parent);
								if (spawnedRef != null && spawnedRef != "") Reflect.setField(tileParams, "ref", spawnedRef);
								call("exosuit.layout.tile_children", tileParams, null);
							} else {
								var splitParams:Dynamic = {direction: splitLower};
								if (spawnedRef != null && spawnedRef != "") Reflect.setField(splitParams, "ref", spawnedRef);
								if (parent != null && parent != "") Reflect.setField(splitParams, "parent", parent);
								call("exosuit.layout.split", splitParams, null);
							}
						} catch (failure:Failed) {
							Reflect.setField(spawned, "layout_warning", failure.error.code + ": " + failure.error.message);
						} catch (layoutErr:Dynamic) {
							Reflect.setField(spawned, "layout_warning", Std.string(layoutErr));
						}
					}
					report(spawned);
				case "rename":
					if (targets.length > 1) throw new Usage("dispatch rename accepts at most one --target");
					var renameTarget:Null<String> = targets.length == 1 ? targets[0] : null;
					var renameWords = positional.copy();
					if (renameTarget == null && renameWords.length >= 2 && SessionLineage.parseRef(renameWords[0]) != null) {
						renameTarget = renameWords.shift();
					}
					if (renameTarget == null) renameTarget = parent;
					var renameName = name != null ? name : (renameWords.length > 0 ? renameWords.join(" ") : null);
					if (renameTarget == null || renameTarget == "")
						throw new Usage("dispatch rename needs <target> (a:<id> or t:<id>) when not running inside an Exosuit session");
					if (renameName == null || StringTools.trim(renameName) == "")
						throw new Usage("dispatch rename [a:<id>|t:<id>] <name...>");
					Reflect.setField(params, "target", renameTarget);
					Reflect.setField(params, "name", renameName);
					report(call("exosuit.dispatch.rename", params, null));
				case "send":
					if (enterOnly) {
						if (positional.length != 1) throw new Usage("dispatch send --enter <target>");
						Reflect.setField(params, "target", positional[0]);
						Reflect.setField(params, "text", "\r");
					} else {
						if (positional.length < 2) throw new Usage("dispatch send <target> <text...>");
						Reflect.setField(params, "target", positional[0]);
						Reflect.setField(params, "text", positional.slice(1).join(" "));
						if (mode != null) Reflect.setField(params, "mode", mode);
						if (noSubmit) Reflect.setField(params, "submit", false);
					}
					report(call("exosuit.dispatch.send", params, null));
				case "read":
					if (positional.length != 1) throw new Usage("dispatch read <target>");
					Reflect.setField(params, "target", positional[0]);
					if (limit != null) Reflect.setField(params, "limit", limit);
					if (after != null) Reflect.setField(params, "after", after);
					if (noScrollback) Reflect.setField(params, "includeScrollback", false);
					var result = call("exosuit.dispatch.read", params, null);
					if (json) print(Json.stringify(result));
					else if (Reflect.field(result, "mode") == "terminal") print(Std.string(Reflect.field(result, "text")));
					else {
						var items = arrayItems(result);
						for (it in items) print("[" + Reflect.field(it, "kind") + "] " + Reflect.field(it, "text"));
					}
				case "list":
					if (parent != null && parent != "")
						Reflect.setField(params, "parent", parent);
					if (recursive) Reflect.setField(params, "recursive", true);
					var result = call("exosuit.dispatch.list", params, null);
					if (json) print(Json.stringify(result));
					else {
						var items = arrayItems(result);
						if (items.length == 0) print("no sessions");
						else for (it in items)
							print(Reflect.field(it, "ref") + "  " + Reflect.field(it, "mode") + "  " + Reflect.field(it, "provider") + "  "
								+ Reflect.field(it, "state") + "  " + (Reflect.field(it, "parentRef") == null ? "-" : Reflect.field(it, "parentRef"))
								+ "  " + Reflect.field(it, "name") + (Reflect.field(it, "archived") == true ? "  [archived]" : ""));
					}
				case "wait":
					if (parent != null && parent != "") Reflect.setField(params, "parent", parent);
					for (p in positional) targets.push(p);
					if (targets.length > 0) Reflect.setField(params, "targets", targets);
					if (until.length > 0) Reflect.setField(params, "until", until);
					if (since != null) Reflect.setField(params, "since", since);
					if (idleAfterMs != null) Reflect.setField(params, "idleAfterMs", idleAfterMs);
					Reflect.setField(params, "timeoutMs", Std.int(timeout * 1000));
					timeout = timeout + 5.0;
					report(call("exosuit.dispatch.wait", params, null));
				case "watch":
					return watch(["exosuit.dispatch.event"], workspace, parent);
				case "approve":
					if (positional.length != 1) throw new Usage("dispatch approve <target>");
					Reflect.setField(params, "target", positional[0]);
					if (requestId != null) Reflect.setField(params, "requestId", requestId);
					Reflect.setField(params, "decision", decision);
					if (answerText != null) Reflect.setField(params, "text", answerText);
					report(call("exosuit.dispatch.approve", params, null));
				case "stop":
					if (positional.length != 1) throw new Usage("dispatch stop <target>");
					Reflect.setField(params, "target", positional[0]);
					if (noCascade) Reflect.setField(params, "cascade", false);
					if (deleteFlag) Reflect.setField(params, "delete", true);
					report(call("exosuit.dispatch.stop", params, null));
				case "archive":
					if (positional.length != 1) throw new Usage("dispatch archive <target>");
					Reflect.setField(params, "target", positional[0]);
					Reflect.setField(params, "archived", true);
					report(call("exosuit.dispatch.archive", params, null));
				case "unarchive":
					if (positional.length != 1) throw new Usage("dispatch unarchive <target>");
					Reflect.setField(params, "target", positional[0]);
					Reflect.setField(params, "archived", false);
					report(call("exosuit.dispatch.archive", params, null));
				default:
					throw new Usage("unknown dispatch subcommand " + sub);
			}
			return 0;
		} catch (usage:Usage) {
			Sys.stderr().writeString("exosuitctl dispatch: " + usage.message + "\n" + DISPATCH_USAGE + "\n");
			return 2;
		} catch (failure:Failed) {
			if (json)
				print(Json.stringify({error: failure.error.json()}));
			else
				Sys.stderr().writeString("exosuitctl dispatch: " + failure.error.code + ": " + failure.error.message + "\n");
			return failure.exit;
		}
	}

	static final LAYOUT_USAGE:String = [
		"usage: exosuitctl layout <subcommand> [options]",
		"  get                                            inspect open panes, tabs, zoom, and dock tree",
		"  split <left|right|up|down> [--move] [--outer] [--ref t:...|a:...] [--parent t:...|a:...]",
		"  move-tab <left|right|up|down> [--new-split] [--outer] [--key K --source P --target P]",
		"  focus <left|right|up|down|next|prev | --pane ID>",
		"  swap <left|right|up|down>",
		"  zoom [on|off|toggle]",
		"  equalize                                       rebalance editor split ratios",
		"  close-pane                                     close the active split pane without losing its tabs",
		"  dock <files|search|changes|workbench|problems|build|terminal> <left|right|bottom|top|center> [--target ID] [--inner]",
		"  tile-children [--mode stack|grid] [--max N] [--parent t:...|a:...]",
		"  common: --instance ID, --json, --output text|json, --timeout N[s|ms]"
	].join("\n");

	static function runLayout(arguments:Array<String>, initJson:Bool = false, ?initTimeout:Float, ?initInstance:String):Int {
		json = initJson;
		timeout = initTimeout != null ? initTimeout : 10.0;
		instance = initInstance;
		try {
			if (arguments.length == 0 || arguments[0] == "-h" || arguments[0] == "--help" || arguments[0] == "help") {
				print(LAYOUT_USAGE);
				return 0;
			}
			var sub = arguments[0];
			var rest = arguments.slice(1);
			var mode:Null<String> = null, parent:Null<String> = null, ref:Null<String> = null;
			var key:Null<String> = null, source:Null<String> = null, targetPane:Null<String> = null, paneId:Null<String> = null;
			var maxSplits:Null<Int> = null;
			var moveFlag = false, newSplitFlag = false, outerFlag = false, innerFlag = false;
			var positional:Array<String> = [];
			var i = 0;
			while (i < rest.length) {
				var arg = rest[i++];
				function nextVal():String {
					if (i >= rest.length) throw new Usage(arg + " needs a value");
					return rest[i++];
				}
				switch arg {
					case "--instance": instance = nextVal();
					case "--timeout": timeout = seconds(nextVal());
					case "--mode": mode = nextVal();
					case "--parent": parent = nextVal();
					case "--ref": ref = nextVal();
					case "--key": key = nextVal();
					case "--source": source = nextVal();
					case "--target": targetPane = nextVal();
					case "--pane": paneId = nextVal();
					case "--max": maxSplits = number(nextVal());
					case "--move": moveFlag = true;
					case "--new-split": newSplitFlag = true;
					case "--outer": outerFlag = true;
					case "--inner": innerFlag = true;
					case "--json": json = true;
					case "--output":
						var output = nextVal();
						if (output != "text" && output != "json") throw new Usage("--output is text or json");
						json = output == "json";
					case "-h" | "--help":
						print(LAYOUT_USAGE);
						return 0;
					default:
						if (StringTools.startsWith(arg, "-")) throw new Usage("unknown option " + arg);
						positional.push(arg);
				}
			}
			switch sub {
				case "get":
					report(call("exosuit.layout.get", {}, null));
				case "split":
					if (positional.length < 1) throw new Usage("layout split needs direction (left|right|up|down)");
					var params:Dynamic = {direction: positional[0]};
					if (moveFlag) Reflect.setField(params, "move", true);
					if (outerFlag) Reflect.setField(params, "outer", true);
					if (ref != null) Reflect.setField(params, "ref", ref);
					if (parent != null) Reflect.setField(params, "parent", parent);
					report(call("exosuit.layout.split", params, null));
				case "move-tab":
					var params:Dynamic = {};
					if (positional.length > 0) Reflect.setField(params, "direction", positional[0]);
					if (newSplitFlag) Reflect.setField(params, "new_split", true);
					if (outerFlag) Reflect.setField(params, "outer", true);
					if (key != null) Reflect.setField(params, "key", key);
					if (source != null) Reflect.setField(params, "source", source);
					if (targetPane != null) Reflect.setField(params, "target", targetPane);
					report(call("exosuit.layout.move_tab", params, null));
				case "focus":
					var params:Dynamic = {};
					if (paneId != null) Reflect.setField(params, "pane", paneId);
					else if (positional.length > 0) Reflect.setField(params, "direction", positional[0]);
					else throw new Usage("layout focus needs direction or --pane ID");
					report(call("exosuit.layout.focus", params, null));
				case "swap":
					if (positional.length < 1) throw new Usage("layout swap needs direction (left|right|up|down)");
					report(call("exosuit.layout.swap", {direction: positional[0]}, null));
				case "zoom":
					var params:Dynamic = {};
					if (positional.length > 0) {
						var v = StringTools.trim(positional[0]).toLowerCase();
						if (v == "on" || v == "true" || v == "1") Reflect.setField(params, "enabled", true);
						else if (v == "off" || v == "false" || v == "0") Reflect.setField(params, "enabled", false);
						else if (v != "toggle") throw new Usage("layout zoom expects on, off, or toggle");
					}
					report(call("exosuit.layout.zoom", params, null));
				case "equalize":
					report(call("exosuit.layout.equalize", {}, null));
				case "close-pane":
					report(call("exosuit.layout.close_pane", {}, null));
				case "dock":
					if (positional.length < 2) throw new Usage("layout dock needs <panel> <left|right|bottom|top|center>");
					var params:Dynamic = {panel: positional[0], zone: positional[1], outer: targetPane == null && !innerFlag};
					if (targetPane != null) Reflect.setField(params, "target", targetPane);
					report(call("exosuit.layout.dock", params, null));
				case "tile-children":
					var params:Dynamic = {};
					if (mode != null) Reflect.setField(params, "mode", mode);
					if (maxSplits != null) Reflect.setField(params, "max", maxSplits);
					var effectiveParent = parent != null ? parent : ExosuitMcpServer.envParent();
					if (effectiveParent != null && effectiveParent != "") Reflect.setField(params, "parent", effectiveParent);
					report(call("exosuit.layout.tile_children", params, null));
				default:
					throw new Usage("unknown layout subcommand " + sub);
			}
			return 0;
		} catch (usage:Usage) {
			Sys.stderr().writeString("exosuitctl layout: " + usage.message + "\n" + LAYOUT_USAGE + "\n");
			return 2;
		} catch (failure:Failed) {
			if (json)
				print(Json.stringify({error: failure.error.json()}));
			else
				Sys.stderr().writeString("exosuitctl layout: " + failure.error.code + ": " + failure.error.message + "\n");
			return failure.exit;
		}
	}
}

private class Usage {
	public final message:String;

	public function new(message:String)
		this.message = message;
}

private class Failed {
	public final error:ControlError;
	public final exit:Int;

	public function new(error:ControlError, exit:Int) {
		this.error = error;
		this.exit = exit;
	}
}
