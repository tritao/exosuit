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
import workspace.provider.AgentRequestCounts;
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

	public function close(reason:String):Void {
		if (failure != null) return;
		failure = reason;
		closed = true;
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
	final client:RpcConnection;
	final server:RpcConnection;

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

	static function initResult(resume:Bool = true, load:Bool = true, list:Bool = true, image:Bool = true):Dynamic {
		var sessionCaps:Dynamic = {};
		if (resume) Reflect.setField(sessionCaps, "resume", {});
		if (load) Reflect.setField(sessionCaps, "load", {});
		if (list) Reflect.setField(sessionCaps, "list", {});
		return {
			protocolVersion: 1,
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
		var chunk = StringTools.rpad("", "x", 500);
		for (_ in 0...12) conv.delta("msg-1", "t1", chunk, "agentMessage");
		var page = conv.page();
		require(page.length == 1, "Expected 1 streamed item");
		require(page[0].text.length == 4096 && page[0].truncated, "Streamed delta did not cap preview at 4096 with truncated=true");
		var token = page[0].contentToken;
		require(token != null, "Streamed delta lost full content token");
		var cached = token == null ? null : conv.content("t1", "msg-1", token, 0);
		require(cached != null && cached.total == 6000, "Full content cache did not preserve all 6000 streamed bytes");
		for (i in 0...(AgentConversation.MAX_ENTRIES + 5)) conv.put("ev-" + i, "t2", "userMessage", "You", "hi", "", "completed");
		require(token == null || conv.content("t1", "msg-1", token, 0) == null, "Evicted entry remained addressable in AgentConversation");
	}

	static function terminalIdentityAndResumeTest(root:String):Void {
		var ident = root + "/agy-ident";
		var work = root + "/agy-work";
		FileSystem.createDirectory(work);
		function makeRec(?session:String):TerminalRecord return {
			id: "term-agy",
			name: "Antigravity · Terminal",
			group: "work",
			cwd: work,
			instance: "i",
			state: "lost",
			exitCode: 0,
			available: true,
			revision: haxe.Int64.ofInt(1),
			workspaceRoot: root,
			agentProvider: "antigravity",
			agentSession: session
		};

		var first = AgentTerminalResume.plan(makeRec(), false, ident);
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

		var resumed = AgentTerminalResume.plan(makeRec(), true, ident);
		require(resumed.session == conv2, "Antigravity resume did not select reported conversationId");
		require(resumed.arguments.length == 4 && resumed.arguments[2] == "--resume" && resumed.arguments[3] == conv2,
			"Antigravity resume args wrong: " + resumed.arguments.join(" "));

		AgentTerminalIdentity.remove(ident);
		require(!FileSystem.exists(ident), "AgentTerminalIdentity.remove did not remove nested .agents directory");
	}

	public static function run():Void {
		conversationDeltaOptimizationTest();

		var root = FileSystem.fullPath(Sys.getEnv("TEMP") != null ? Sys.getEnv("TEMP") : "/tmp") + "/exosuit-acp-test-" + Std.int(Sys.time() * 1000) + "-" + Std.random(100000);
		FileSystem.createDirectory(root);
		var workDir = root + "/repo";
		FileSystem.createDirectory(workDir);
		workDir = FileSystem.fullPath(workDir);
		terminalIdentityAndResumeTest(root);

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

		var readView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
		require(readView.connectionState == "connected" && readView.record.thread == sessionId, "Session not ready after handshake");
		var models = readView.models;
		require(models != null && models.length == 2 && readView.currentModel == "gemini-4-neon" && readView.currentEffort == "high",
			"Models/thinking configOptions not parsed");
		require(readView.supportsImageUpload == true, "Image upload capability not advertised");
		var commands = readView.commands;
		require(commands != null && commands.length == 1 && commands[0].invocation == "/plan", "Commands not parsed");

		// 2. Prompt with image attachment + streaming thought/message/tool_call/plan/session_info_update + permission approve/deny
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
		t1.notification("session/update", {sessionId: sessionId, update: {sessionUpdate: "tool_call_update", toolCallId: "tc-1", status: "completed", content: [{type: "content", content: {type: "text", text: "All passed"}}]}});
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
		require(items != null && items[4].kind == "agentMessage" && items[4].text == "Hello world!", "Streamed agentMessage text mismatch");
		var meta = doneView.record.nameMetadata;
		require(meta != null && meta.nativeName == "Screenshot Review", "session_info_update title lost");

		// 3. Cancel active turn + pending permission auto-cancelled
		rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "prompt", text: "Long task", request: null});
		var cancelPromptReq = t1.takeRequest("session/prompt");
		t1.serverRequest(101, "session/request_permission", {
			sessionId: sessionId,
			toolCall: {toolCallId: "tc-4", title: "Shell"},
			options: [{optionId: "allow_once", name: "Allow", kind: "allow_once"}]
		});
		rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "stop", text: "", request: null});
		require(t1.notifications.length == 1 && t1.notifications[0].method == "session/cancel", "stop did not emit session/cancel notification");
		require(t1.responses.length == 3 && t1.responses[2].id == 101
			&& Reflect.field(Reflect.field(t1.responses[2].result, "outcome"), "outcome") == "cancelled",
			"stop did not cancel pending permission request");
		cancelPromptReq.done(new JsonRpcResponse({stopReason: "cancelled"}, null));
		var stoppedView = rpc.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
		require(stoppedView.record.state == "interrupted", "Cancelled turn state should be interrupted");

		// 4. Model & thinking-level selection via session/set_config_option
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

		// 5. Discover via session/list reusing active transport
		var finishDiscover = rpc.startDiscover({workspace: "w", instance: "i", group: "work", cursor: null, provider: "antigravity"});
		var listReq = t1.takeRequest("session/list");
		listReq.done(new JsonRpcResponse({
			sessions: [{sessionId: "bbbbbbbb-bbbb-4bbb-bbbb-bbbbbbbbbbbb", cwd: "/C:/work/repo", title: "Earlier Chat"}],
			nextCursor: "next-page"
		}, null));
		var discovered = finishDiscover();
		require(discovered.threads.length == 1 && discovered.threads[0].title == "Earlier Chat" && discovered.next == "next-page",
			"discover() failed to map session/list");

		// 6. Restart persistence & session/resume (plus fallback to session/load)
		rpc.close();
		provider.dispose();
		var restored = new AcpProvider(spec, new WorkspaceDirectories(root), function() return groups, processes, clock, store, null, null, factory);
		require(restored.owns("acp-1"), "Restored provider did not load persisted ACP session");
		var rpc2 = new DirectProviderRpc(restored, clock);
		rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "connect", text: "", request: null});
		require(transports.length == 2, "Expected new transport on reconnect");
		var t2 = transports[1];
		t2.takeRequest("initialize").done(new JsonRpcResponse(initResult(true, true, true, true), null));
		var resumeReq = t2.takeRequest("session/resume");
		require(Reflect.field(resumeReq.params, "sessionId") == sessionId, "session/resume used wrong sessionId");
		resumeReq.done(new JsonRpcResponse(null, "Method not found: session/resume"));
		var loadReq = t2.takeRequest("session/load");
		require(Reflect.field(loadReq.params, "sessionId") == sessionId, "session/load fallback used wrong sessionId");
		loadReq.done(new JsonRpcResponse(sessionConfigResult(sessionId), null));
		t2.takeRequest("session/set_config_option").done(new JsonRpcResponse({}, null));
		t2.takeRequest("session/set_config_option").done(new JsonRpcResponse({}, null));
		var afterResume = rpc2.action({workspace: "w", instance: "i", id: "acp-1", action: "read", text: "", request: null});
		require(afterResume.connectionState == "connected" && afterResume.currentModel == "claude-sonnet-5-5",
			"Restored session did not reconnect and reapply preferences");

		rpc2.close();
		restored.dispose();
		processes.shutdown();
		store.close();
		Sys.println("PASS: ACP v1 provider (initialize, session/new, streaming chunks/tools/plan, permission allow/deny, cancel, model/thinking config, images, discover, resume/load fallback), AgentConversation optimization, and Antigravity terminal resume");
	}
}
