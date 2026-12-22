package exohost.control;

import haxe.Json;
import haxe.io.Bytes;
import haxeon.platform.app.Runtime;
import std.rpc.MessageTransport;
import sys.thread.Mutex;
import core.Threads;
import exohost.ExohostControl;
import exohost.ExohostLink;
import exohost.ExohostPaths;
import exohost.ExohostRecord.ExohostRecords;
import workspace.service.SessionLineage;
import workspace.transport.NativeRpcHub;

typedef BufferedDispatchEvent = {
	var seq:Int;
	var workspace:String;
	var ref:String;
	var mode:String;
	var state:String;
	var name:String;
	var parentRef:Null<String>;
	var attention:Int;
	var exitCode:Null<Int>;
}

private typedef McpWaitMatch = {
	var seq:Int;
	var ref:String;
	var mode:String;
	var state:String;
	var name:String;
	var parentRef:Null<String>;
	var attention:Int;
	var exitCode:Null<Int>;
	var reason:String;
}

private typedef McpToolDefinition = {
	var name:String;
	var description:String;
	var inputSchema:Dynamic;
}

/**
	JSON-RPC 2.0 MCP stdio server (`exosuitctl mcp`) exposing Exosuit Dispatch tools over `exohost`'s control pipe.

	Maintains a persistent `exosuit.events.subscribe` (`exosuit.dispatch.event`) connection on the main event loop while
	a dedicated reader thread reads NDJSON lines from stdin, so dispatch events emitted between tool calls are buffered
	and delivered immediately on the next `dispatch_wait` without ever dropping transitions or busy-polling.
**/
class ExosuitMcpServer {
	public static inline final PROTOCOL_VERSION = "2024-11-05";
	public static inline final SERVER_NAME = "exosuit-dispatch";
	public static inline final SERVER_VERSION = "1.0.0";
	static inline final MAX_BUFFERED_EVENTS = 256;

	final defaultWorkspace:Null<String>;
	final defaultParent:Null<String>;
	final buffered:Array<BufferedDispatchEvent> = [];
	public var cursorSeq(default, null):Int = 0;
	final rpcCall:(String, Dynamic, Float) -> Dynamic;

	public function new(?defaultWorkspace:String, ?defaultParent:String, ?rpcCall:(String, Dynamic, Float) -> Dynamic) {
		this.defaultWorkspace = defaultWorkspace != null ? defaultWorkspace : envWorkspace();
		this.defaultParent = defaultParent != null ? defaultParent : envParent();
		this.rpcCall = rpcCall != null ? rpcCall : defaultRpcCall;
	}

	public static function envWorkspace():Null<String> {
		var ws = Sys.getEnv("EXOSUIT_WORKSPACE_ID");
		return ws != null && StringTools.trim(ws) != "" ? StringTools.trim(ws) : null;
	}

	public static function envParent():Null<String> {
		var kind = Sys.getEnv("EXOSUIT_SESSION_KIND");
		if (kind == "terminal") {
			var tid = Sys.getEnv("EXOSUIT_TERMINAL_ID");
			if (tid == null || tid == "") tid = Sys.getEnv("EXOSUIT_SESSION_ID");
			return tid != null && tid != "" ? SessionLineage.terminalRef(tid) : null;
		}
		var sid = Sys.getEnv("EXOSUIT_SESSION_ID");
		if (sid != null && sid != "") return SessionLineage.agentRef(sid);
		var tid = Sys.getEnv("EXOSUIT_TERMINAL_ID");
		if (tid != null && tid != "") return SessionLineage.terminalRef(tid);
		return null;
	}

	/** Records an event pushed by `exohost`'s `exosuit.events.subscribe` stream. */
	public function ingestEvent(envelope:Dynamic):Void {
		if (envelope == null || ExohostRecords.stringField(envelope, "kind") != "event") return;
		if (ExohostRecords.stringField(envelope, "event") != "exosuit.dispatch.event") return;
		var data:Dynamic = Reflect.field(envelope, "data");
		if (data == null) return;
		var seq = ExohostRecords.intField(data, "seq");
		var ws = ExohostRecords.stringField(data, "workspace");
		var ref = ExohostRecords.stringField(data, "ref");
		var state = ExohostRecords.stringField(data, "state");
		if (seq == null || ws == null || ref == null || state == null) return;
		var mode = ExohostRecords.stringField(data, "mode");
		var name = ExohostRecords.stringField(data, "name");
		var attention = ExohostRecords.intField(data, "attention");
		buffered.push({
			seq: seq,
			workspace: ws,
			ref: ref,
			mode: mode == null ? "chat" : mode,
			state: state,
			name: name == null ? "" : name,
			parentRef: ExohostRecords.stringField(data, "parentRef"),
			attention: attention == null ? 0 : attention,
			exitCode: ExohostRecords.intField(data, "exitCode")
		});
		if (buffered.length > MAX_BUFFERED_EVENTS) buffered.shift();
	}

	/** Returns the MCP tool catalog (`tools/list`). */
	public static function toolDefinitions():Array<McpToolDefinition> {
		return [
			{
				name: "dispatch_spawn",
				description: "Spawn a child Chat session or Terminal in Exosuit, inheriting workspace, group, mode, and permissions from the parent by default.",
				inputSchema: {
					type: "object",
					properties: {
						workspace: {type: "string", description: "Target workspace id (defaults to EXOSUIT_WORKSPACE_ID)"},
						parent: {type: "string", description: "Parent ref a:<id> or t:<id> (defaults to current session)"},
						mode: {type: "string", "enum": ["chat", "terminal"], description: "Child mode; defaults to matching parent's mode"},
						provider: {type: "string", description: "Provider: codex, claude, pi, antigravity, opencode, or shell"},
						prompt: {type: "string", description: "Initial prompt or command to send after spawn"},
						command: {type: "string", description: "Shell command to run in a child shell terminal (defaults mode='terminal', provider='shell')"},
						cwd: {type: "string", description: "Working directory (defaults to parent's cwd)"},
						model: {type: "string", description: "Optional model id"},
						effort: {type: "string", description: "Optional reasoning effort"},
						permissions: {type: "string", description: "Permission tier (full-access/auto, workspace-write, read-only, plan, or yolo); defaults to inheriting parent's mode (global default: full-access)"},
						name: {type: "string", description: "Display name in Workbench"},
						resume: {type: "string", description: "Existing conversation/session GUID to resume (auto-detects provider locally when omitted)"},
						notifyParent: {type: "boolean", description: "If true and parent is Chat, auto-queue a notification turn when child finishes or needs attention"}
					}
				}
			},
			{
				name: "dispatch_rename",
				description: "Rename the current session/terminal (when target is omitted) or any Chat session (a:<id>) or Terminal (t:<id>) in Exosuit.",
				inputSchema: {
					type: "object",
					required: ["name"],
					properties: {
						workspace: {type: "string", description: "Target workspace id (defaults to EXOSUIT_WORKSPACE_ID)"},
						target: {type: "string", description: "Target ref: a:<id> or t:<id> (defaults to current session/terminal)"},
						name: {type: "string", description: "New display name in Workbench"}
					}
				}
			},
			{
				name: "dispatch_send",
				description: "Send a message or input to a child Chat session (a:<id>) or Terminal (t:<id>). Terminal sends do not steal a human viewer's control lease.",
				inputSchema: {
					type: "object",
					required: ["target", "text"],
					properties: {
						workspace: {type: "string"},
						target: {type: "string", description: "Target ref: a:<id> or t:<id>"},
						text: {type: "string", description: "Message or terminal text"},
						mode: {type: "string", "enum": ["prompt", "steer", "queue", "input"]},
						submit: {type: "boolean", description: "For terminals, append carriage return (default true)"}
					}
				}
			},
			{
				name: "dispatch_read",
				description: "Read recent messages from a Chat child (dereferencing full untruncated content) or rendered screen + scrollback from a Terminal child.",
				inputSchema: {
					type: "object",
					required: ["target"],
					properties: {
						workspace: {type: "string"},
						target: {type: "string", description: "Target ref: a:<id> or t:<id>"},
						limit: {type: "integer", description: "Max items (Chat) or lines (Terminal)"},
						after: {type: "string", description: "Chat history pagination cursor"},
						includeScrollback: {type: "boolean", description: "Include terminal scrollback history (default true)"}
					}
				}
			},
			{
				name: "dispatch_list",
				description: "List sessions and terminals with parentRef lineage, state, provider, mode, and pendingApprovals.",
				inputSchema: {
					type: "object",
					properties: {
						workspace: {type: "string"},
						parent: {type: "string", description: "Filter to children of parent ref (defaults to current session if omitted; pass '' for whole workspace)"},
						recursive: {type: "boolean", description: "Include all descendants recursively"}
					}
				}
			},
			{
				name: "dispatch_wait",
				description: "Event-driven wait for one or more children to reach a target state (idle, completed, needs-attention, failed, exited). Never busy-poll; use this instead.",
				inputSchema: {
					type: "object",
					properties: {
						workspace: {type: "string"},
						parent: {type: "string", description: "Wait on all children of this parent ref when targets is omitted"},
						targets: {type: "array", items: {type: "string"}, description: "Specific child refs (a:<id> or t:<id>)"},
						until: {type: "array", items: {type: "string"}, description: "Target states (default: idle, completed, needs-attention, failed, exited, interrupted)"},
						since: {type: "integer", description: "Event sequence cursor (defaults to server cursor)"},
						timeoutMs: {type: "integer", description: "Max wait duration in ms (default 30000)"},
						idleAfterMs: {type: "integer", description: "Terminal output quiescence window in ms (default 1500)"}
					}
				}
			},
			{
				name: "dispatch_approve",
				description: "Approve, deny, or answer a pending approval/question request on a Chat child session.",
				inputSchema: {
					type: "object",
					required: ["target", "decision"],
					properties: {
						workspace: {type: "string"},
						target: {type: "string", description: "Chat child ref a:<id>"},
						requestId: {type: "string", description: "Optional request id (defaults to oldest pending request)"},
						decision: {type: "string", "enum": ["approve", "deny", "answer"]},
						text: {type: "string", description: "Answer text when decision is answer"}
					}
				}
			},
			{
				name: "dispatch_stop",
				description: "Stop a child session or terminal, cascade-stopping its descendants by default.",
				inputSchema: {
					type: "object",
					required: ["target"],
					properties: {
						workspace: {type: "string"},
						target: {type: "string", description: "Target ref: a:<id> or t:<id>"},
						cascade: {type: "boolean", description: "Cascade stop descendants (default true)"},
						delete: {type: "boolean", description: "Also remove stopped records from the catalog (default false)"}
					}
				}
			},
			{
				name: "dispatch_archive",
				description: "Archive or unarchive a child session (a:<id>) or terminal (t:<id>). Archiving stops the live process and hides it from the default Workbench view while preserving its record and history.",
				inputSchema: {
					type: "object",
					required: ["target"],
					properties: {
						workspace: {type: "string"},
						target: {type: "string", description: "Target ref: a:<id> or t:<id>"},
						archived: {type: "boolean", description: "True to archive (default), false to unarchive"}
					}
				}
			}
		];
	}

	/** Handles one decoded JSON-RPC 2.0 request; returns response object or null for notifications. */
	public function handleJsonRpc(message:Dynamic):Null<Dynamic> {
		if (message == null || !Reflect.isObject(message))
			return rpcError(null, -32600, "Invalid Request");
		var hasId = Reflect.hasField(message, "id");
		var id:Dynamic = hasId ? Reflect.field(message, "id") : null;
		var method = ExohostRecords.stringField(message, "method");
		if (method == null)
			return hasId ? rpcError(id, -32600, "Missing method") : null;
		if (!hasId || StringTools.startsWith(method, "notifications/"))
			return null;
		var params:Dynamic = Reflect.field(message, "params");
		if (params == null) params = {};

		return switch method {
			case "initialize":
				rpcOk(id, {
					protocolVersion: PROTOCOL_VERSION,
					capabilities: {tools: {}},
					serverInfo: {name: SERVER_NAME, version: SERVER_VERSION}
				});
			case "ping":
				rpcOk(id, {});
			case "tools/list":
				rpcOk(id, {tools: toolDefinitions()});
			case "tools/call":
				handleToolCall(id, params);
			default:
				rpcError(id, -32601, "Method not found: " + method);
		};
	}

	function handleToolCall(id:Dynamic, params:Dynamic):Dynamic {
		var name = ExohostRecords.stringField(params, "name");
		var args:Dynamic = Reflect.field(params, "arguments");
		if (args == null || !Reflect.isObject(args)) args = {};
		var forwarded:Dynamic = Reflect.copy(args);

		// Apply self-identity env defaults when omitted by caller.
		if (ExohostRecords.stringField(forwarded, "workspace") == null && defaultWorkspace != null)
			Reflect.setField(forwarded, "workspace", defaultWorkspace);
		if (!Reflect.hasField(forwarded, "parent") && defaultParent != null
			&& (name == "dispatch_spawn" || name == "dispatch_wait" || name == "dispatch_list")) {
			Reflect.setField(forwarded, "parent", defaultParent);
		}
		if (name == "dispatch_rename" && ExohostRecords.stringField(forwarded, "target") == null && defaultParent != null) {
			Reflect.setField(forwarded, "target", defaultParent);
		}

		var dispatchMethod = switch name {
			case "dispatch_spawn": "exosuit.dispatch.spawn";
			case "dispatch_rename": "exosuit.dispatch.rename";
			case "dispatch_send": "exosuit.dispatch.send";
			case "dispatch_read": "exosuit.dispatch.read";
			case "dispatch_list": "exosuit.dispatch.list";
			case "dispatch_wait": "exosuit.dispatch.wait";
			case "dispatch_approve": "exosuit.dispatch.approve";
			case "dispatch_stop": "exosuit.dispatch.stop";
			case "dispatch_archive": "exosuit.dispatch.archive";
			default: null;
		};
		if (dispatchMethod == null)
			return rpcError(id, -32602, "Unknown tool: " + Std.string(name));

		// For dispatch_wait: check buffered subscription events first so transitions between calls are never missed.
		// Never silently inject `since` when the caller omitted it: if a target is already idle/exited, ExohostDispatch
		// must check live state and return immediately instead of blocking for a future transition.
		if (name == "dispatch_wait") {
			var since = ExohostRecords.intField(forwarded, "since");
			var checkSince = since != null ? since : (cursorSeq > 0 ? cursorSeq : null);
			if (checkSince != null) {
				var hit = matchBufferedEvents(forwarded, checkSince);
				if (hit != null) {
					var maxSeq:Int = ExohostRecords.intField(hit, "eventSeq") ?? cursorSeq;
					if (maxSeq > cursorSeq) cursorSeq = maxSeq;
					return toolResult(id, hit, false);
				}
			}
		}

		var timeoutSec = 30.0;
		if (name == "dispatch_wait") {
			var ms = ExohostRecords.intField(forwarded, "timeoutMs");
			timeoutSec = (ms != null && ms > 0 ? ms / 1000.0 : 30.0) + 10.0;
		}
		var reply = rpcCall(dispatchMethod, forwarded, timeoutSec);
		if (reply == null)
			return toolResult(id, {error: "timeout", message: "exohost did not answer"}, true);
		if (Reflect.field(reply, "ok") != true) {
			return toolResult(id, {error: Reflect.field(reply, "error")}, true);
		}
		var result:Dynamic = Reflect.field(reply, "result");
		if (result != null) {
			var seq = ExohostRecords.intField(result, "eventSeq");
			if (seq != null && seq > cursorSeq) cursorSeq = seq;
		}
		return toolResult(id, result == null ? {} : result, false);
	}

	function matchBufferedEvents(params:Dynamic, since:Int):Null<Dynamic> {
		if (buffered.length == 0) return null;
		var ws = ExohostRecords.stringField(params, "workspace");
		var parent = ExohostRecords.stringField(params, "parent");
		var targets = ExohostRecords.stringArrayField(params, "targets");
		var until:Array<String> = ExohostDispatch.DEFAULT_UNTIL;
		var parsedUntil = ExohostRecords.stringArrayField(params, "until");
		if (parsedUntil != null && parsedUntil.length > 0) until = parsedUntil;
		var matched:Array<McpWaitMatch> = [];
		var latestSeq = since;
		for (ev in buffered) {
			if (ev.seq <= since) continue;
			if (ws != null && ws != "" && ev.workspace != ws) continue;
			var inScope = targets != null && targets.length > 0
				? targets.indexOf(ev.ref) >= 0
				: (parent == null || parent == "" || ev.parentRef == parent);
			if (!inScope) continue;
			if (until.indexOf(ev.state) < 0) continue;
			if (ev.seq > latestSeq) latestSeq = ev.seq;
			matched.push({
				seq: ev.seq,
				ref: ev.ref,
				mode: ev.mode,
				state: ev.state,
				name: ev.name,
				parentRef: ev.parentRef,
				attention: ev.attention,
				exitCode: ev.exitCode,
				reason: "buffered-event"
			});
		}
		if (matched.length == 0) return null;
		return {
			timedOut: false,
			workspace: ws != null ? ws : buffered[buffered.length - 1].workspace,
			eventSeq: latestSeq,
			matched: matched
		};
	}

	static function defaultRpcCall(method:String, params:Dynamic, timeoutSec:Float):Dynamic {
		return ExohostControl.request({
			op: "control",
			version: 1,
			client_id: "exosuitctl-mcp:" + Sys.getPid(),
			method: method,
			params: params,
			target: {}
		}, timeoutSec);
	}

	static function toolResult(id:Dynamic, payload:Dynamic, isError:Bool):Dynamic {
		return rpcOk(id, {
			content: [{type: "text", text: Json.stringify(payload)}],
			isError: isError
		});
	}

	static function rpcOk(id:Dynamic, result:Dynamic):Dynamic
		return {jsonrpc: "2.0", id: id, result: result};

	static function rpcError(id:Dynamic, code:Int, message:String):Dynamic
		return {jsonrpc: "2.0", id: id, error: {code: code, message: message}};

	/** Runs the MCP server over stdin/stdout with a persistent `exohost` event subscription. */
	public static function run():Int {
		var runtime = Runtime.start();
		var hub = new NativeRpcHub(runtime.events, 16, 4, ExohostLink.MAX_MESSAGE_BYTES);
		var subTransport:Null<MessageTransport> = null;
		var subConnecting = false;
		var subSent = false;
		var subSubscribed = false;
		var nextReconnectAt = 0.0;
		var server:Null<ExosuitMcpServer> = null;

		function connectEvents():Void {
			if (subConnecting || subTransport != null) return;
			subConnecting = true;
			subSent = false;
			subSubscribed = false;
			try {
				hub.connect(NativeRpcHub.local(ExohostPaths.endpoint()), function(result) {
					subConnecting = false;
					switch result {
						case Ok(opened):
							subTransport = opened;
						case Err(_):
							nextReconnectAt = Sys.time() + 1.0;
					}
				});
			} catch (_:Dynamic) {
				subConnecting = false;
				nextReconnectAt = Sys.time() + 1.0;
			}
		}

		function pumpEvents():Void {
			var now = Sys.time();
			var sub = subTransport;
			if (sub != null) {
				if (!sub.isOpen()) {
					subTransport = null;
					subSent = false;
					subSubscribed = false;
					nextReconnectAt = now + 1.0;
				} else {
					if (!subSent) {
						subSent = sub.send(Bytes.ofString(Json.stringify({
							op: "control",
							version: 1,
							client_id: "exosuitctl-mcp:" + Sys.getPid(),
							method: "exosuit.events.subscribe",
							params: {names: ["exosuit.dispatch.event"]}
						})));
					}
					while (true) {
						var frame = try sub.receive() catch (_:Dynamic) { sub.close(); null; };
						if (frame == null) break;
						if (!subSubscribed) {
							subSubscribed = true;
							continue;
						}
						try {
							var parsed:Dynamic = Json.parse(frame.toString());
							if (server != null) server.ingestEvent(parsed);
						} catch (e:Dynamic) {
							Sys.stderr().writeString("exosuit-mcp: event parse failed: " + Std.string(e) + "\n");
						}
					}
				}
			} else if (!subConnecting && now >= nextReconnectAt) {
				connectEvents();
			}
		}

		function callExohost(method:String, params:Dynamic, timeoutSec:Float):Dynamic {
			var transport:Null<MessageTransport> = null;
			var failed = false;
			var finished = false;
			var reply:Null<Dynamic> = null;
			var sent = false;
			var payload = Bytes.ofString(Json.stringify({
				op: "control",
				version: 1,
				client_id: "exosuitctl-mcp:" + Sys.getPid(),
				method: method,
				params: params,
				target: {}
			}));
			try {
				hub.connect(NativeRpcHub.local(ExohostPaths.endpoint()), function(result) {
					switch result {
						case Ok(opened):
							if (finished) {
								try opened.close() catch (_:Dynamic) {}
							} else {
								transport = opened;
							}
						default:
							failed = true;
					}
				});
				var deadline = Sys.time() + timeoutSec;
				while (!failed && Sys.time() < deadline) {
					runtime.events.wait(0.02);
					for (_ in 0...64)
						if (!runtime.events.poll()) break;
					pumpEvents();
					var current = transport;
					if (current == null) continue;
					if (!current.isOpen()) break;
					if (!sent) sent = current.send(payload);
					var received = current.receive();
					if (received != null) {
						reply = Json.parse(received.toString());
						break;
					}
				}
			} catch (e:Dynamic) {
				Sys.stderr().writeString("exosuit-mcp: exohost call " + method + " failed: " + Std.string(e) + "\n");
				reply = null;
			}
			finished = true;
			if (transport != null) try transport.close() catch (_:Dynamic) {}
			return reply;
		}

		server = new ExosuitMcpServer(null, null, callExohost);

		// Background thread reads stdin lines so the main loop stays responsive to exohost events.
		var lock = new Mutex();
		var inbox:Array<String> = [];
		var eof = false;
		Threads.start("exo.mcp.stdin", function() {
			var input = Sys.stdin();
			while (true) {
				try {
					var line = input.readLine();
					lock.acquire();
					inbox.push(line);
					lock.release();
				} catch (_:Dynamic) {
					lock.acquire();
					eof = true;
					lock.release();
					break;
				}
			}
		});

		connectEvents();
		while (true) {
			runtime.events.wait(0.02);
			for (_ in 0...64)
				if (!runtime.events.poll()) break;
			pumpEvents();

			var pending:Array<String> = [];
			var done = false;
			lock.acquire();
			while (inbox.length > 0) {
				var next = inbox.shift();
				if (next != null) pending.push(next);
			}
			done = eof;
			lock.release();

			for (line in pending) {
				var trimmed = StringTools.trim(line);
				if (trimmed == "") continue;
				var parsed:Dynamic = null;
				var parseFailed = false;
				try {
					parsed = Json.parse(trimmed);
				} catch (_:Dynamic) {
					parseFailed = true;
				}
				var response:Null<Dynamic> = null;
				if (parseFailed) {
					response = rpcError(null, -32700, "Parse error");
				} else {
					try {
						response = server.handleJsonRpc(parsed);
					} catch (e:Dynamic) {
						var id:Dynamic = parsed != null && Reflect.isObject(parsed) && Reflect.hasField(parsed, "id")
							? Reflect.field(parsed, "id") : null;
						response = rpcError(id, -32603, "Internal error: " + Std.string(e));
					}
				}
				if (response != null) {
					Sys.stdout().writeString(Json.stringify(response) + "\n");
					Sys.stdout().flush();
				}
			}
			if (done && pending.length == 0) break;
		}
		if (subTransport != null) try subTransport.close() catch (_:Dynamic) {}
		hub.dispose();
		runtime.dispose();
		return 0;
	}
}
