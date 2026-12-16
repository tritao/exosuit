package app;

import haxe.Json;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import language.JsonRpcResponse;
import process.ProcessManager;
import sys.FileSystem;
import sys.io.File;
import workspace.provider.AcpProvider;
import workspace.provider.AcpProviderSpec;
import workspace.provider.AcpTransport.AcpClientTransport;
import workspace.provider.AgentConversation;
import workspace.provider.AgentImageConsumer;
import workspace.provider.AgentProviderFactory;
import workspace.provider.AgentRequestCounts;
import workspace.provider.WorkspaceAgentService;
import workspace.runtime.AgentTerminalIdentity;
import workspace.runtime.AgentTerminalResume;
import workspace.runtime.WorkspaceDirectories;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.storage.WorkspaceSqliteStore;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcCalls;
import workspace.transport.RpcFailures;

private typedef SentRequest = {
	var id:Int;
	var method:String;
	var params:Dynamic;
	var done:JsonRpcResponse -> Void;
	var onReject:Null<String -> Void>;
}

/** Deterministic in-memory ACP transport for unit testing `AcpProvider`. */
private class MockAcpTransport implements AcpClientTransport {
	public var notification:(String, Dynamic) -> Void = function(_, _) {};
	public var serverRequest:(Dynamic, String, Dynamic) -> Void = function(_, _, _) {};
	public var failure(default, null):Null<String>;
	public final requests:Array<SentRequest> = [];
	public final notifications:Array<{method:String, params:Dynamic}> = [];
	public final responses:Array<{id:Dynamic, result:Dynamic}> = [];
	public final rejections:Array<{id:Dynamic, code:Int, message:String}> = [];
	public var closed = false;
	var nextId = 1;

	public function new() {}

	public function request(method:String, params:Dynamic, now:Float, done:JsonRpcResponse -> Void, ?onReject:String -> Void):Void {
		if (failure != null) {
			done(new JsonRpcResponse(null, failure));
			return;
		}
		requests.push({id: nextId++, method: method, params: params, done: done, onReject: onReject});
	}

	public function notify(method:String, params:Dynamic):Bool {
		if (failure != null) return false;
		notifications.push({method: method, params: params});
		return true;
	}

	public function respond(id:Dynamic, result:Dynamic):Bool {
		if (failure != null) return false;
		responses.push({id: id, result: result});
		return true;
	}

	public function reject(id:Dynamic, code:Int, message:String):Bool {
		if (failure != null) return false;
		rejections.push({id: id, code: code, message: message});
		return true;
	}

	public function poll(now:Float):Void {}

	/** Mirrors `AgentLineTransport.close()`: synchronously fails all in-flight pending requests. */
	public function close(reason:String):Void {
		if (failure != null) return;
		failure = reason;
		closed = true;
		var pending = requests.copy();
		requests.truncate(0);
		for (req in pending)
			req.done(new JsonRpcResponse(null, reason));
	}

	public function takeRequest(expectedMethod:String):SentRequest {
		var req = requests.shift();
		if (req == null) throw "Expected ACP request " + expectedMethod + " but queue was empty";
		if (req.method != expectedMethod) throw "Expected ACP request " + expectedMethod + " but got " + req.method;
		return req;
	}
}

/** Lightweight RPC harness bound directly to an `AcpProvider` so MessagePack wire encoding is exercised too. */
private class DirectProviderRpc {
	public final client:RpcConnection;
	public final server:RpcConnection;

	public function new(provider:AcpProvider, clock:Void -> Float) {
		var pair = MemoryTransport.pair();
		client = new RpcConnection(pair.client, new ClockTimeSource(clock));
		server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		server.register(WorkspaceAgentProtocol.CREATE, function(q, ctx) provider.create(q, ctx));
		server.register(WorkspaceAgentProtocol.ACTION, function(q, ctx) provider.action(q, ctx));
		server.register(WorkspaceAgentProtocol.DISCOVER, function(q, ctx) provider.discover(q, ctx));
	}

	public function pump():Void {
		client.poll();
		server.poll();
		client.poll();
	}

	public function create(q:AgentCreate):AgentRecord {
		var out:Null<AgentRecord> = null;
		var err:Null<String> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, q, 5000, function(r) out = r, function(e) err = RpcFailures.message(e));
		pump();
		if (err != null) throw "CREATE failed: " + err;
		var result = out;
		if (result == null) throw "CREATE did not respond";
		return result;
	}

	public function action(q:AgentAction):AgentView {
		var out:Null<AgentView> = null;
		var err:Null<String> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, q, 5000, function(v) out = v, function(e) err = RpcFailures.message(e));
		pump();
		if (err != null) throw "ACTION " + q.action + " failed: " + err;
		var result = out;
		if (result == null) throw "ACTION " + q.action + " did not respond";
		return result;
	}

	public function startAction(q:AgentAction):Void -> AgentView {
		var out:Null<AgentView> = null;
		var err:Null<String> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, q, 5000, function(v) out = v, function(e) err = RpcFailures.message(e));
		pump();
		return function():AgentView {
			pump();
			if (err != null) throw "ACTION " + q.action + " failed: " + err;
			var result = out;
			if (result == null) throw "ACTION " + q.action + " did not complete";
			return result;
		};
	}

	public function startActionResult(q:AgentAction):Void -> {view:Null<AgentView>, error:Null<String>} {
		var out:Null<AgentView> = null;
		var err:Null<String> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, q, 5000, function(v) out = v, function(e) err = RpcFailures.message(e));
		pump();
		return function() {
			pump();
			return {view: out, error: err};
		};
	}

	public function startDiscover(q:AgentDiscoveryQuery):Void -> AgentDiscovery {
		var out:Null<AgentDiscovery> = null;
		var err:Null<String> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.DISCOVER, q, 5000, function(d) out = d, function(e) err = RpcFailures.message(e));
		pump();
		return function():AgentDiscovery {
			pump();
			if (err != null) throw "DISCOVER failed: " + err;
			var result = out;
			if (result == null) throw "DISCOVER did not complete";
			return result;
		};
	}

	public function close():Void {
		client.close();
		server.close();
	}
}

class AcpProviderTest {
	static function require(cond:Bool, msg:String):Void {
		if (!cond) throw msg;
	}

	static function removeTree(path:String):Void {
		if (path == null || !FileSystem.exists(path)) return;
		try {
			for (entry in core.LocalFiles.readDirectoryEntries(path)) {
				var child = path + "/" + entry.name;
				try {
					if (entry.isLink) {
						if (entry.isDirectory && Sys.systemName() == "Windows") FileSystem.deleteDirectory(child);
						else FileSystem.deleteFile(child);
					} else if (entry.isDirectory) {
						removeTree(child);
					} else {
						FileSystem.deleteFile(child);
					}
				} catch (_:Dynamic) {}
			}
			FileSystem.deleteDirectory(path);
		} catch (_:Dynamic) {}
	}

	static function initResult(resume:Bool = true, load:Bool = true, list:Bool = true, image:Bool = true, protocolVersion:Int = 1):Dynamic {
		var sessionCaps:Dynamic = {};
		if (resume) Reflect.setField(sessionCaps, "resume", {});
		if (load) Reflect.setField(sessionCaps, "load", {});
		if (list) Reflect.setField(sessionCaps, "list", {});
		return {
			protocolVersion: protocolVersion,
			agentInfo: {name: "Mock ACP", version: "1.0.0"},
			agentCapabilities: {
				loadSession: load,
				promptCapabilities: {image: image, audio: false, embeddedContext: true},
				sessionCapabilities: sessionCaps
			}
		};
	}

	static function sessionConfigResult(sessionId:String):Dynamic return {
		sessionId: sessionId,
		configOptions: [
			{
				id: "model",
				name: "Model",
				category: "model",
				type: "select",
				currentValue: "gemini-4-neon",
				options: [
					{value: "gemini-4-neon", name: "Gemini 4 Neon"},
					{value: "claude-sonnet-5-5", name: "Claude Sonnet 5.5"}
				]
			},
			{
				id: "thought_level",
				name: "Thinking Level",
				category: "thought_level",
				type: "select",
				currentValue: "high",
				options: [
					{value: "low", name: "Low"},
					{value: "medium", name: "Medium"},
					{value: "high", name: "High"}
				]
			},
			{
				id: "mode",
				name: "Mode",
				category: "mode",
				type: "select",
				currentValue: "default",
				options: [
					{value: "default", name: "Default"},
					{value: "accept-edits", name: "Accept edits"},
					{value: "auto", name: "Auto"},
					{value: "plan", name: "Plan"}
				]
			}
		]
	};

	static function conversationDeltaOptimizationTest():Void {
		var conv = new AgentConversation("Antigravity");
		// Null-guard checks on content / attachImages / toolPatch
		require(conv.content(null, "msg-1", "tok", 0) == null, "AgentConversation.content did not guard null turn");
		require(conv.content("t1", null, "tok", 0) == null, "AgentConversation.content did not guard null id");
		conv.attachImages(null, "id", ["img"]);
		conv.toolPatch(null, "t1", null);

		var chunk = StringTools.rpad("", "x", 500);
		for (_ in 0...12) conv.delta("msg-1", "t1", chunk, "agentMessage");
		var page = conv.page();
		require(page.length == 1, "Expected 1 streamed item");
		require(page[0].text.length == 4096 && page[0].truncated, "Streamed delta did not cap preview at 4096 with truncated=true");
		var token = page[0].contentToken;
		require(token != null, "Streamed delta lost full content token");
		var cached = conv.content("t1", "msg-1", token, 0);
		require(cached != null && cached.total == 6000, "Full content cache did not preserve all 6000 streamed bytes");

		// Partial tool_call_update with empty text must preserve captured output.
		conv.put("t1:tool:c1", "t1", "tool", "Run tests", "stdout line 1", "{\"cmd\":\"pytest\"}", "inProgress");
		conv.put("t1:tool:c1", "t1", "tool", "Run tests", "", "", "completed");
		var toolPage = conv.page();
		require(toolPage[1].text == "stdout line 1" && toolPage[1].detail == "{\"cmd\":\"pytest\"}" && toolPage[1].state == "completed",
			"Partial tool update clobbered captured output or detail");

		// userMessage delta uses title "You".
		conv.delta("u1", "t1", "Hello ", "userMessage");
		conv.delta("u1", "t1", "there", "userMessage");
		var userPage = conv.page();
		require(userPage[2].title == "You" && userPage[2].text == "Hello there", "userMessage delta did not coalesce under title You");

		for (i in 0...(AgentConversation.MAX_ENTRIES + 5)) conv.put("ev-" + i, "t2", "userMessage", "You", "hi", "", "completed");
		require(conv.content("t1", "msg-1", token, 0) == null, "Evicted entry remained addressable in AgentConversation");
	}

	static function terminalIdentityAndResumeTest(root:String):Void {
		var ident = root + "/agy-ident";
		var work = root + "/agy-work";
		FileSystem.createDirectory(work);
		function makeRec(provider:String, ?session:String):TerminalRecord return {
			id: "term-" + provider,
			name: provider + " · Terminal",
			group: "work",
			cwd: work,
			instance: "i",
			state: "lost",
			exitCode: 0,
			available: true,
			revision: haxe.Int64.ofInt(1),
			workspaceRoot: root,
			agentProvider: provider,
			agentSession: session
		};

		var first = AgentTerminalResume.plan(makeRec("antigravity"), false, ident);
		require(first.session == null, "Antigravity first start should not invent a session id");
		require(first.arguments.length == 2 && first.arguments[0] == "--add-dir", "Expected --add-dir reporting argument: " + first.arguments.join(" "));
		var hooksPath = ident + "/.agents/hooks.json";
		require(FileSystem.exists(hooksPath), "Antigravity hooks.json was not created");
		var hooksJson = File.getContent(hooksPath);
		require(hooksJson.indexOf("SessionStart") >= 0 && hooksJson.indexOf("Stop") >= 0, "Antigravity hooks.json missing SessionStart/Stop");

		var conv1 = "11111111-1111-4111-a111-111111111111";
		var conv2 = "22222222-2222-4222-a222-222222222222";
		File.saveContent(ident + "/sessions.log",
			Json.stringify({conversationId: conv1, hookEventName: "SessionStart"}) + "\n"
			+ Json.stringify({conversationId: conv2, hookEventName: "Stop"}) + "\n");
		require(AgentTerminalIdentity.reported(ident) == conv2, "reported() did not pick last camelCase conversationId");

		var resumed = AgentTerminalResume.plan(makeRec("antigravity"), true, ident);
		require(resumed.session == conv2, "Antigravity resume did not select reported conversationId");
		require(resumed.arguments.length == 4 && resumed.arguments[2] == "--resume" && resumed.arguments[3] == conv2,
			"Antigravity resume args wrong: " + resumed.arguments.join(" "));

		AgentTerminalIdentity.remove(ident);
		require(!FileSystem.exists(ident), "AgentTerminalIdentity.remove did not remove nested .agents directory");

		// OpenCode terminal resume: pre-generates UUID with `--session <id>`, no hook files needed.
		var ocIdent = root + "/opencode-ident";
		var ocFirst = AgentTerminalResume.plan(makeRec("opencode"), false, ocIdent);
		require(ocFirst.session != null && ocFirst.arguments.length == 2 && ocFirst.arguments[0] == "--session" && ocFirst.arguments[1] == ocFirst.session,
			"OpenCode first start args wrong: " + ocFirst.arguments.join(" "));
		require(!FileSystem.exists(ocIdent), "OpenCode should not create hook files or identity dir");
		var ocResume = AgentTerminalResume.plan(makeRec("opencode", ocFirst.session), true, ocIdent);
		require(ocResume.session == ocFirst.session && ocResume.arguments.length == 2 && ocResume.arguments[0] == "--session" && ocResume.arguments[1] == ocFirst.session,
			"OpenCode resume args wrong: " + ocResume.arguments.join(" "));
	}

	static function opencodeAndServiceIntegrationTest(root:String, workDir:String):Void {
		var ocSpec = AcpProviderSpec.opencode();
		require(ocSpec.kind == "opencode" && ocSpec.displayName == "OpenCode" && ocSpec.defaultCommand == "opencode"
			&& ocSpec.args.length == 1 && ocSpec.args[0] == "acp" && ocSpec.supportsImages == true,
			"AcpProviderSpec.opencode() mismatch");

		var now = 2000.0;
		var clock = function() return now;
		var groups:Array<WorkspaceGroup> = [{id: "work", name: "Work", cwd: workDir, revision: 1}];
		var store = new WorkspaceSqliteStore(root + "/service.sqlite", "w", {epoch: "e", cursor: 0, groups: groups}, root);
		var processes = new ProcessManager();
		var ocTransports:Array<MockAcpTransport> = [];
		var noImgTransports:Array<MockAcpTransport> = [];

		var ocProvider = new AcpProvider(ocSpec, new WorkspaceDirectories(root), function() return groups, processes, clock, store, null, null,
			function(_, _, _) { var t = new MockAcpTransport(); ocTransports.push(t); return t; });
		var noImgSpec = new AcpProviderSpec({
			kind: "noimg", displayName: "NoImg", defaultCommand: "noimg", envBinaryVar: "EXOSUIT_NOIMG_BIN", args: ["acp"], supportsImages: false
		});
		var noImgProvider = new AcpProvider(noImgSpec, new WorkspaceDirectories(root), function() return groups, processes, clock, store, null, null,
			function(_, _, _) { var t = new MockAcpTransport(); noImgTransports.push(t); return t; });

		var service = new WorkspaceAgentService("w", "i", root, AgentProviderFactory.built([ocProvider, noImgProvider]), store, root + "/img-id");
		var pair = MemoryTransport.pair();
		var client = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		service.bind(server, [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL]);
		function pump():Void { client.poll(); server.poll(); service.poll(); client.poll(); }

		// Create OpenCode session through WorkspaceAgentService
		var created:Null<AgentRecord> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, {
			workspace: "w", instance: "i", id: "oc-1", group: "work", name: "OpenCode", thread: null, provider: "opencode", permissionProfile: "default"
		}, 5000, function(r) created = r, function(e) throw "OpenCode CREATE failed: " + RpcFailures.message(e));
		pump();
		require(created != null && created.provider == "opencode" && ocTransports.length == 1, "WorkspaceAgentService failed to create OpenCode session");

		var t = ocTransports[0];
		t.takeRequest("initialize").done(new JsonRpcResponse(initResult(), null));
		// OpenCode advertises legacy `modes` block (`build` / `plan`) and `models` block (no `configOptions`).
		var ocSessionId = "cccccccc-cccc-4ccc-cccc-cccccccccccc";
		t.takeRequest("session/new").done(new JsonRpcResponse({
			sessionId: ocSessionId,
			models: {
				currentModelId: "anthropic/claude-sonnet-4-5",
				availableModels: [{modelId: "anthropic/claude-sonnet-4-5", name: "Claude Sonnet 4.5"}]
			},
			modes: {
				currentModeId: "build",
				availableModes: [{id: "build", name: "Build"}, {id: "plan", name: "Plan"}]
			}
		}, null));
		// "default" reconciled to server's actual currentModeId ("build") -> no spurious session/set_mode!
		require(t.requests.length == 0, "Expected no spurious mode change when default reconciles to currentModeId");

		var ocView:Null<AgentView> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "i", id: "oc-1", action: "read", text: "", request: null
		}, 5000, function(v) ocView = v, function(e) throw "OpenCode read failed: " + RpcFailures.message(e));
		pump();
		require(ocView != null && ocView.connectionState == "connected" && ocView.record.permissionMode == "build" && ocView.models != null && ocView.models.length == 1,
			"OpenCode modes/models fallback failed");

		// Switch OpenCode mode to "plan" via session/set_mode (no modeConfigId)
		var permDone:Null<AgentView> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "i", id: "oc-1", action: "permissions", text: "plan", request: null
		}, 5000, function(v) permDone = v, function(e) throw "OpenCode permissions failed: " + RpcFailures.message(e));
		pump();
		var setModeReq = t.takeRequest("session/set_mode");
		require(Reflect.field(setModeReq.params, "modeId") == "plan", "Expected session/set_mode(plan)");
		setModeReq.done(new JsonRpcResponse({}, null));
		pump();
		require(permDone != null && permDone.record.permissionMode == "plan", "OpenCode mode did not update to plan");

		// Verify supportsImageUpload() is honored by WorkspaceAgentService.IMAGE_UPLOAD
		var noImgCreated:Null<AgentRecord> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, {
			workspace: "w", instance: "i", id: "noimg-1", group: "work", name: "NoImg", thread: null, provider: "noimg"
		}, 5000, function(r) noImgCreated = r, function(e) throw "NoImg CREATE failed: " + RpcFailures.message(e));
		pump();
		require(noImgCreated != null && !noImgProvider.imageUploadAvailable, "NoImg provider should have imageUploadAvailable=false");
		var uploadErr:Null<String> = null;
		RpcCalls.call(client, WorkspaceAgentProtocol.IMAGE_UPLOAD, {
			workspace: "w", instance: "i", session: "noimg-1", operation: "start", upload: null, size: 8, offset: 0,
			bytes: haxe.io.Bytes.alloc(8)
		}, 5000, function(_) throw "IMAGE_UPLOAD should fail when supportsImageUpload()==false", function(e) uploadErr = e.code());
		pump();
		require(uploadErr == "unsupported_operation", "Expected unsupported_operation for IMAGE_UPLOAD on supportsImages=false provider, got " + uploadErr);

		// Verify cancelled transient discover() closes its transport immediately on poll()
		var cancelProvider = new AcpProvider(ocSpec, new WorkspaceDirectories(root), function() return groups, processes, clock, null, null, null,
			function(_, _, _) { var mt = new MockAcpTransport(); ocTransports.push(mt); return mt; });
		var cancelRpc = new DirectProviderRpc(cancelProvider, clock);
		var beforeCount = ocTransports.length;
		var discoverCall = cancelRpc.client.call(WorkspaceAgentProtocol.DISCOVER, {workspace: "w", instance: "i", group: "work", cursor: null, provider: "opencode"}, 5000);
		cancelRpc.pump();
		require(ocTransports.length == beforeCount + 1, "Expected transient discovery transport");
		var transient = ocTransports[ocTransports.length - 1];
		require(!transient.closed, "Transient discovery transport closed prematurely");
		require(discoverCall.cancel(), "Failed to cancel discovery RPC");
		cancelRpc.server.poll();
		cancelProvider.poll();
		require(transient.closed, "Cancelled discover() did not close transient transport on poll()");
		cancelRpc.close();
		cancelProvider.dispose();

		client.close();
		server.close();
		service.dispose();
		processes.shutdown();
		store.close();
	}

	public static function run():Void {
		conversationDeltaOptimizationTest();

		var root = FileSystem.fullPath(Sys.getEnv("TEMP") != null ? Sys.getEnv("TEMP") : "/tmp") + "/exosuit-acp-test-" + Std.int(Sys.time() * 1000) + "-" + Std.random(100000);
		FileSystem.createDirectory(root);
		try {
			var workDir = root + "/repo";
			FileSystem.createDirectory(workDir);
			workDir = FileSystem.fullPath(workDir);
			terminalIdentityAndResumeTest(root);
			opencodeAndServiceIntegrationTest(root, workDir);

			var spec = AcpProviderSpec.antigravity();
			require(spec.kind == "antigravity" && spec.defaultCommand == "agy" && spec.args.length == 1 && spec.args[0] == "acp",
				"AcpProviderSpec.antigravity() mismatch");

			var now = 1000.0;
			var clock = function() return now;
			var groups:Array<WorkspaceGroup> = [{id: "work", name: "Work", cwd: workDir, revision: 1}];
			var store = new WorkspaceSqliteStore(root + "/acp.sqlite", "w", {epoch: "e", cursor: 0, groups: groups}, root);
			var processes = new ProcessManager();
			var transports:Array<MockAcpTransport> = [];
			var factory = function(exe:String, args:Array<String>, cwd:String):AcpClientTransport {
				var t = new MockAcpTransport();
				transports.push(t);
				return t;
			};

			var provider = new AcpProvider(spec, new WorkspaceDirectories(root), function() return groups, processes, clock, store, null, null, factory);
			require(Std.isOfType(provider, AgentImageConsumer), "AcpProvider must implement AgentImageConsumer");
			require(Std.isOfType(provider, AgentRequestCounts), "AcpProvider must implement AgentRequestCounts");
			var rpc = new DirectProviderRpc(provider, clock);

			var heldImages:Array<String> = [];
			provider.imageUploadAvailable = true;
			provider.imagePrepare = function(session, ids, turn, item) return [
				for (_ in ids) {type: "image", mimeType: "image/png", data: "iVBORw0KGgo="}
			];
			provider.imageHold = function(session, thread, turn, item, ids) {
				for (id in ids) heldImages.push(session + ":" + thread + ":" + id);
				return true;
			};

			// 1. Create session -> initialize -> session/new
			var created = rpc.create({
				workspace: "w", instance: "i", id: "acp-1", group: "work", name: "Antigravity", thread: null
			});
			require(created.provider == "antigravity", "Create failed");
			require(transports.length == 1, "Expected 1 mock transport");
			var t1 = transports[0];

			var initReq = t1.takeRequest("initialize");
			require(Reflect.field(initReq.params, "protocolVersion") == 1, "Expected protocolVersion 1");
			initReq.done(new JsonRpcResponse(initResult(), null));

			var newReq = t1.takeRequest("session/new");
			require(Reflect.field(newReq.params, "cwd") == workDir, "session/new cwd mismatch");
			var sessionId = "aaaaaaaa-aaaa-4aaa-aaaa-aaaaaaaaaaaa";
			newReq.done(new JsonRpcResponse(sessionConfigResult(sessionId), null));

			t1.notification("session/update", {
				sessionId: sessionId,
				update: {
					sessionUpdate: "available_commands_update",
					availableCommands: [{name: "plan", description: "Plan carefully"}]
				}
			});
			// Mismatched sessionId notification must be ignored
			t1.notification("session/update", {
				sessionId: "wrong-session",
				update: {sessionUpdate: "agent_message_chunk", content: {type: "text", text: "INTRUDER"}}
			});

			var readView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			require(readView.connectionState == "connected" && readView.record.thread == sessionId, "Session not ready after handshake");
			require(readView.items != null && readView.items.length == 0, "Mismatched sessionId update leaked into conversation");
			var models = readView.models;
			require(models != null && models.length == 2 && readView.currentModel == "gemini-4-neon" && readView.currentEffort == "high",
				"Models/thinking configOptions not parsed");
			require(readView.supportsImageUpload == true, "Image upload capability not advertised");
			var commands = readView.commands;
			require(commands != null && commands.length == 1 && commands[0].invocation == "/plan", "Commands not parsed");

			// Stop while idle must be a no-op (no session/cancel notification emitted).
			rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "stop", text: "", request: null});
			require(t1.notifications.length == 0, "Idle stop should not emit session/cancel");

			// 2. Prompt with image attachment + streaming thought/message/tool_call/partial tool_call_update/plan/session_info_update + permission approve/deny
			var promptView = rpc.action({
				workspace: "w", instance: "i", id: "acp-1", action: "prompt", text: "Check screenshot", request: null, imageIds: ["img-001"]
			});
			require(promptView.record.state == "working", "Prompt did not enter working state");
			require(heldImages.length == 1 && heldImages[0] == "acp-1:" + sessionId + ":img-001", "Image was not held");

			var promptReq = t1.takeRequest("session/prompt");
			var promptBlocks:Array<Dynamic> = cast Reflect.field(promptReq.params, "prompt");
			require(promptBlocks.length == 2 && Reflect.field(promptBlocks[0], "type") == "text"
				&& Reflect.field(promptBlocks[1], "type") == "image" && Reflect.field(promptBlocks[1], "mimeType") == "image/png",
				"ACP prompt content blocks malformed");

			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "agent_thought_chunk", content: {type: "text", text: "Thinking..."}}});
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "tool_call", toolCallId: "tc-1", title: "Run tests", kind: "execute", status: "in_progress", rawInput: {cmd: "pytest"}}});
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "tool_call_update", toolCallId: "tc-1", status: "in_progress", content: [{type: "content", content: {type: "text", text: "All passed"}}]}});
			// Partial status-only update without output must preserve "All passed"
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "tool_call_update", toolCallId: "tc-1", status: "completed"}});
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "plan", entries: [{content: "Step 1", status: "completed"}, {content: "Step 2", status: "in_progress"}]}});
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "agent_message_chunk", content: {type: "text", text: "Hello "}}});
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "agent_message_chunk", content: {type: "text", text: "world!"}}});
			t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "session_info_update", title: "Screenshot Review"}});

			t1.serverRequest(99, "session/request_permission", {
				sessionId: sessionId,
				toolCall: {toolCallId: "tc-2", title: "Edit file", kind: "edit", rawInput: {path: "a.hx"}},
				options: [
					{optionId: "allow_once", name: "Allow once", kind: "allow_once"},
					{optionId: "reject_once", name: "Reject", kind: "reject_once"}
				]
			});
			var counts = provider.requestCounts();
			require(counts.get("acp-1") == 1, "Pending permission not counted in requestCounts()");
			var permView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			require(permView.requests.length == 1 && permView.record.state == "needs-attention", "Permission request missing from AgentView");
			var reqId1 = permView.requests[0].id;
			rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "approve", text: "", request: reqId1});
			require(t1.responses.length == 1 && t1.responses[0].id == 99
				&& Reflect.field(Reflect.field(t1.responses[0].result, "outcome"), "optionId") == "allow_once",
				"Approve did not send ACP allow_once outcome");

			t1.serverRequest(100, "session/request_permission", {
				sessionId: sessionId,
				toolCall: {toolCallId: "tc-3", title: "Delete file", kind: "delete"},
				options: [
					{optionId: "allow_once", name: "Allow", kind: "allow_once"},
					{optionId: "reject_once", name: "Deny", kind: "reject_once"}
				]
			});
			var permView2 = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			var reqId2 = permView2.requests[0].id;
			rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "decline", text: "", request: reqId2});
			require(t1.responses.length == 2 && t1.responses[1].id == 100
				&& Reflect.field(Reflect.field(t1.responses[1].result, "outcome"), "optionId") == "reject_once",
				"Decline did not send ACP reject_once outcome");

			promptReq.done(new JsonRpcResponse({stopReason: "end_turn"}, null));
			var doneView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			var items = doneView.items;
			require(doneView.record.state == "completed" && items != null && items.length == 5,
				"Completed turn items mismatch: " + (items == null ? "null" : Std.string(items.length)));
			require(items[2].kind == "tool" && items[2].text == "All passed" && items[2].state == "completed",
				"Partial tool_call_update clobbered captured output");
			require(items[4].kind == "agentMessage" && items[4].text == "Hello world!", "Streamed agentMessage text mismatch");
			var meta = doneView.record.nameMetadata;
			require(meta != null && meta.nativeName == "Screenshot Review", "session_info_update title lost");

			// 3. Cancel active turn + pending permission auto-cancelled + state exits needs-attention
			rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "prompt", text: "Long task", request: null});
			var cancelPromptReq = t1.takeRequest("session/prompt");
			t1.serverRequest(101, "session/request_permission", {
				sessionId: sessionId,
				toolCall: {toolCallId: "tc-4", title: "Shell"},
				options: [{optionId: "allow_once", name: "Allow", kind: "allow_once"}]
			});
			var stopView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "stop", text: "", request: null});
			require(stopView.record.state == "working", "stop did not transition state out of needs-attention");
			require(t1.notifications.length == 1 && t1.notifications[0].method == "session/cancel", "stop did not emit session/cancel notification");
			require(t1.responses.length == 3 && t1.responses[2].id == 101
				&& Reflect.field(Reflect.field(t1.responses[2].result, "outcome"), "outcome") == "cancelled",
				"stop did not cancel pending permission request");
			cancelPromptReq.done(new JsonRpcResponse({stopReason: "cancelled"}, null));
			var stoppedView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			require(stoppedView.record.state == "interrupted", "Cancelled turn state should be interrupted");

			// 4. Model & thinking-level selection via session/set_config_option (and persisting preferredModel even when unchanged)
			var finishSettings = rpc.startAction({
				workspace: "w", instance: "i", id: "acp-1", action: "model-settings", text: "", request: null,
				model: "claude-sonnet-5-5", effort: "medium"
			});
			var setModelReq = t1.takeRequest("session/set_config_option");
			require(Reflect.field(setModelReq.params, "configId") == "model" && Reflect.field(setModelReq.params, "value") == "claude-sonnet-5-5", "Model configId mismatch");
			setModelReq.done(new JsonRpcResponse({}, null));
			var setEffortReq = t1.takeRequest("session/set_config_option");
			require(Reflect.field(setEffortReq.params, "configId") == "thought_level" && Reflect.field(setEffortReq.params, "value") == "medium", "Effort configId mismatch");
			setEffortReq.done(new JsonRpcResponse({}, null));
			var settingsView = finishSettings();
			require(settingsView.currentModel == "claude-sonnet-5-5" && settingsView.currentEffort == "medium",
				"Model/effort update not reflected in view");

			// 5. Discover via session/list reusing idle active transport
			var finishDiscover = rpc.startDiscover({workspace: "w", instance: "i", group: "work", cursor: null, provider: "antigravity"});
			var listReq = t1.takeRequest("session/list");
			listReq.done(new JsonRpcResponse({
				sessions: [{sessionId: "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb", cwd: "/C:/work/repo", title: "Earlier Chat"}],
				nextCursor: "next-page"
			}, null));
			var discovered = finishDiscover();
			require(discovered.threads.length == 1 && discovered.threads[0].title == "Earlier Chat" && discovered.next == "next-page",
				"discover() failed to map session/list");

			// 6. Restart persistence & session/resume -> session/load fallback via JSON-RPC errorCode -32601 + history replay coalescing/dedup/archiving
			rpc.close();
			provider.dispose();
			var restored = new AcpProvider(spec, new WorkspaceDirectories(root), function() return groups, processes, clock, store, null, null, factory);
			require(restored.owns("acp-1"), "Restored provider did not load persisted ACP session");
			var rpc2 = new DirectProviderRpc(restored, clock);
			var beforeReconnect = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			require(beforeReconnect.items != null && beforeReconnect.items.length > 0, "Expected restored preview items before session/load");

			rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "connect", text: "", request: null});
			require(transports.length == 2, "Expected new transport on reconnect");
			var t2 = transports[1];
			t2.takeRequest("initialize").done(new JsonRpcResponse(initResult(true, true, true, true), null));
			var resumeReq = t2.takeRequest("session/resume");
			require(Reflect.field(resumeReq.params, "sessionId") == sessionId, "session/resume used wrong sessionId");
			// Use JSON-RPC error code -32601 with an opaque message (no "method not found" substring!)
			resumeReq.done(new JsonRpcResponse(null, "Unsupported RPC", -32601));
			var loadReq = t2.takeRequest("session/load");
			require(Reflect.field(loadReq.params, "sessionId") == sessionId, "session/load fallback used wrong sessionId");

			// Stream replayed history chunks during session/load: should replace restored preview, coalesce user_message_chunk, and finalize all items to "completed"
			t2.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "user_message_chunk", content: {type: "text", text: "Part 1 "}}});
			t2.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "user_message_chunk", content: {type: "text", text: "Part 2"}}});
			t2.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "agent_message_chunk", content: {type: "text", text: "Replayed reply"}}});
			loadReq.done(new JsonRpcResponse(sessionConfigResult(sessionId), null));
			t2.takeRequest("session/set_config_option").done(new JsonRpcResponse({}, null));
			t2.takeRequest("session/set_config_option").done(new JsonRpcResponse({}, null));
			var afterResume = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			require(afterResume.connectionState == "connected" && afterResume.currentModel == "claude-sonnet-5-5",
				"Restored session did not reconnect and reapply preferences");
			var afterItems = afterResume.items;
			require(afterItems != null && afterItems.length == 2, "session/load replay did not deduplicate restored preview or coalesce user chunks: " + (afterItems == null ? -1 : afterItems.length));
			require(afterItems[0].kind == "userMessage" && afterItems[0].title == "You"
				&& afterItems[0].text == "Part 1 Part 2" && afterItems[0].state == "completed",
				"Coalesced replayed user message mismatch");
			require(afterItems[1].kind == "agentMessage" && afterItems[1].text == "Replayed reply"
				&& afterItems[1].state == "completed",
				"Replayed agent message remained inProgress or text mismatch");

			// 7. Mid-turn live permissions, deferred mode sync fallback, follow-up queue auto-drain, and cancel-and-steer
			var midTurnView = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "prompt", text: "Long task", request: null});
			require(midTurnView.record.state == "working" && midTurnView.supportsQueue == true && midTurnView.supportsSteering == true
				&& midTurnView.inputToken != null, "ACP active turn did not advertise queue/steer capabilities");
			var livePromptReq = t2.takeRequest("session/prompt");

			// 7a. Live mid-turn permission switch sends session/set_config_option immediately without clobbering active turn
			var livePermPending = rpc2.startActionResult({workspace: "w", instance: "i", id: "acp-1", action: "permissions", text: "auto", request: null});
			var liveModeReq = t2.takeRequest("session/set_config_option");
			require(Reflect.field(liveModeReq.params, "value") == "auto", "Mid-turn ACP permissions sent wrong mode value");
			liveModeReq.done(new JsonRpcResponse({}, null));
			var livePermRes = livePermPending();
			var livePermView = livePermRes.view;
			require(livePermRes.error == null && livePermView != null
				&& livePermView.record.permissionMode == "auto" && livePermView.record.state == "working",
				"Live mid-turn ACP permissions failed or corrupted active turn state");

			// 7b. Mid-turn permission error falls back cleanly to deferred sync at turn end without failing active turn
			var deferredPermPending = rpc2.startActionResult({workspace: "w", instance: "i", id: "acp-1", action: "permissions", text: "accept-edits", request: null});
			var deferredModeReq = t2.takeRequest("session/set_config_option");
			deferredModeReq.done(new JsonRpcResponse(null, "Busy switching mode"));
			var deferredPermRes = deferredPermPending();
			var deferredPermView = deferredPermRes.view;
			require(deferredPermRes.error == null && deferredPermView != null
				&& deferredPermView.record.permissionMode == "accept-edits" && deferredPermView.record.state == "working",
				"Mid-turn ACP mode error killed active turn instead of deferring sync");

			// 7c. Queue follow-up while turn is running; it stays pending until the turn finishes, then drains after deferred mode sync
			var qTok = deferredPermView == null ? null : deferredPermView.inputToken;
			var queuedView = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "queue", text: "Follow-up task", request: qTok});
			var qPending = queuedView.pendingInputs;
			require(qPending != null && qPending.length == 1
				&& qPending[0].state == "queued" && queuedView.record.state == "working",
				"Queued ACP follow-up was not retained during active turn");
			livePromptReq.done(new JsonRpcResponse({stopReason: "end_turn"}, null));
			// Deferred mode sync runs first, then the queued follow-up starts automatically
			var syncModeReq = t2.takeRequest("session/set_config_option");
			require(Reflect.field(syncModeReq.params, "value") == "accept-edits", "Deferred ACP permission mode was not synced after turn");
			syncModeReq.done(new JsonRpcResponse({}, null));
			var drainedPromptReq = t2.takeRequest("session/prompt");
			var drainedView = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			var drainedPending = drainedView.pendingInputs;
			require(drainedView.record.state == "working" && drainedPending != null && drainedPending.length == 0,
				"Queued ACP follow-up did not auto-drain after turn completion");

			// 7d. Steer now during active turn cancels current turn (session/cancel) and immediately sends steering prompt
			var steerTok = drainedView.inputToken;
			var steerView = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "steer", text: "Switch direction now", request: steerTok});
			require(t2.notifications.length > 0 && t2.notifications[t2.notifications.length - 1].method == "session/cancel",
				"ACP mid-turn steer did not send session/cancel");
			var steerNative = steerView.nativePending;
			require(steerNative != null && steerNative.length == 1
				&& steerNative[0].kind == "steer", "ACP steer did not expose pending steer feedback");
			drainedPromptReq.done(new JsonRpcResponse({stopReason: "cancelled"}, null));
			var steeredPromptReq = t2.takeRequest("session/prompt");
			steeredPromptReq.done(new JsonRpcResponse({stopReason: "end_turn"}, null));
			var afterSteer = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			var sawSteerItem = false;
			var steerItems = afterSteer.items;
			if (steerItems != null) for (it in steerItems)
				if (it.kind == "userMessage" && it.title == "You · Steering" && it.text == "Switch direction now") sawSteerItem = true;
			require(afterSteer.record.state == "completed" && sawSteerItem,
				"ACP cancel-and-steer did not deliver steering message with steering title");

			// 7e. Deferred permission sync failure rolls back permissionMode and surfaces error; removing last queued item clears queuePaused
			var rollbackPromptView = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "prompt", text: "Turn for deferred rollback", request: null});
			var rollbackPromptReq = t2.takeRequest("session/prompt");
			var failPermPending = rpc2.startActionResult({workspace: "w", instance: "i", id: "acp-1", action: "permissions", text: "plan", request: null});
			var failPermReq = t2.takeRequest("session/set_config_option");
			failPermReq.done(new JsonRpcResponse(null, "Busy"));
			var failPermRes = failPermPending();
			require(failPermRes.error == null && failPermRes.view != null && failPermRes.view.record.permissionMode == "plan",
				"Deferred ACP permission request did not defer cleanly");
			var qPausedTok = rollbackPromptView.inputToken;
			rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "queue", text: "Paused follow-up", request: qPausedTok});
			rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "pause-queue", text: "", request: null});
			var removedView = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "remove-input", text: "", request: qPausedTok});
			require(removedView.queuePaused == false, "Removing last queued ACP item did not reset queuePaused");
			rollbackPromptReq.done(new JsonRpcResponse({stopReason: "end_turn"}, null));
			var failedSyncReq = t2.takeRequest("session/set_config_option");
			failedSyncReq.done(new JsonRpcResponse(null, "Mode plan rejected"));
			var afterRollback = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
			require(afterRollback.record.permissionMode == "accept-edits" && afterRollback.error != null,
				"Deferred ACP permission sync failure did not roll back permissionMode and surface error");

			// 8. Hung RPC prevention: teardown during in-flight permissions/model-settings must settle RPC with error
			var pendingPerm = rpc2.startActionResult({workspace: "w", instance: "i", id: "acp-1", action: "permissions", text: "plan", request: null});
			require(t2.requests.length == 1 && t2.requests[0].method == "session/set_config_option",
				"Expected pending session/set_config_option before teardown");
			// Close transport mid-flight (e.g. CLI crash / daemon teardown)
			t2.close("CLI exited unexpectedly");
			var permRes = pendingPerm();
			require(permRes.error != null, "permissions RPC hung or succeeded instead of failing on transport teardown");

			// 8. Delete while handshake request is pending must NOT resurrect session in SQLite
			rpc2.create({workspace: "w", instance: "i", id: "acp-del", group: "work", name: "DeleteMe", thread: null});
			require(transports.length == 3, "Expected transport for acp-del");
			var t3 = transports[2];
			require(t3.requests.length == 1 && t3.requests[0].method == "initialize", "Expected pending initialize on acp-del");
			rpc2.action({workspace: "w", instance: "i", id: "acp-del", action: "delete", text: "", request: null});
			require(t3.closed && !restored.owns("acp-del"), "delete() did not close transport or remove session");
			for (rec in store.loadAgents())
				require(rec.id != "acp-del", "Zombie session resurrected into SQLite after delete()!");

			rpc2.close();
			restored.dispose();
			processes.shutdown();
			store.close();
			Sys.println("PASS: ACP v1 provider (Antigravity + OpenCode, initialize/protocolVersion, session/new, streaming/coalescing/partial tool_call_update, permission allow/deny, cancel, model/thinking/modes config, images, cancelled discover, -32601 resume->load replay dedup, teardown RPC settlement, delete non-resurrection, WorkspaceAgentService integration)");
		} catch (e:Dynamic) {
			removeTree(root);
			throw e;
		}
		removeTree(root);
	}
}
