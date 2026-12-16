package workspace.provider;

import haxe.Json;
import haxe.io.Bytes;
import haxeon.rpc.RpcContext;
import haxeon.rpc.RpcError;
import process.OwnedProcess;
import process.ProcessManager;
import workspace.provider.AcpTransport.AcpClientTransport;
import workspace.runtime.HarnessBundle;
import workspace.runtime.WorkspaceDirectories;
import workspace.service.WorkspaceAgentPersistence;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceErrorCodes;
import workspace.service.WorkspaceProtocol;

private typedef AcpApproval = {
	var wireId:Dynamic;
	var detail:String;
	var reviewable:Bool;
	var allowOptionId:Null<String>;
	var denyOptionId:Null<String>;
	var options:Array<String>;
}

private typedef AcpSession = {
	var record:AgentRecord;
	var process:Null<OwnedProcess>;
	var transport:Null<AcpClientTransport>;
	var ready:Bool;
	var busy:Bool;
	var error:Null<String>;
	var conversation:AgentConversation;
	var approvals:Map<String, AcpApproval>;
	var models:Array<AgentModel>;
	var commands:Null<Array<AgentCommand>>;
	var modes:Array<String>;
	var modelConfigId:Null<String>;
	var effortConfigId:Null<String>;
	var modeConfigId:Null<String>;
	var supportedEfforts:Array<String>;
	var currentModel:Null<String>;
	var currentEffort:Null<String>;
	var currentMode:Null<String>;
	var supportsImagePrompt:Bool;
	var supportsLoadSession:Bool;
	var supportsResumeSession:Bool;
	var supportsListSessions:Bool;
	var serial:Int;
	var messageSerial:Int;
	var activeMessageId:Null<String>;
	var activeThoughtId:Null<String>;
	var activeUserId:Null<String>;
	var replayingHistory:Bool;
	var replayCleared:Bool;
	var interrupting:Bool;
	var queued:Null<AgentAction>;
	var broken:Null<String>;
	var inputs:AgentInputQueue;
	var changingMode:Bool;
	var pendingPermissionMode:Null<String>;
	var pendingSteer:Null<AgentInputMessage>;
	var pendingTurnAfterMode:Bool;
}

private typedef AcpDiscoveryTask = {
	var process:Null<OwnedProcess>;
	var transport:AcpClientTransport;
	var ctx:RpcContext<AgentDiscovery>;
	var done:Bool;
}

/**
 * Reusable Agent Client Protocol (ACP v1) provider engine.
 * Owns one native CLI subprocess per session over NDJSON JSON-RPC 2.0 (`AcpTransport`),
 * parameterized by `AcpProviderSpec` so Antigravity, OpenCode, and future ACP CLIs share one implementation.
 */
class AcpProvider implements AgentMessageSource implements AgentRequestCounts implements AgentImageConsumer {
	static inline final DISCOVERY_TIMEOUT_MS:Float = 15000.0;

	public var imageUploadAvailable:Bool = false;
	public var imagePrepare:Null<(String, Array<String>, Null<String>, Null<String>) -> Null<Array<Dynamic>>>;
	public var imageHold:Null<(String, String, String, String, Array<String>) -> Bool>;
	public var workspaceId:Null<String> = null;
	public var harnessBundle:Null<HarnessBundle> = null;
	public function supportsImageUpload():Bool return spec.supportsImages;
	public function allowsImageAction(action:String):Bool return spec.supportsImages && (action == "prompt" || action == "queue" || action == "steer");
	public function hasHeldImages(id:String):Bool {
		var s = sessions.get(id);
		return s != null && s.inputs.hasHeldImages();
	}

	final spec:AcpProviderSpec;
	final directories:WorkspaceDirectories;
	final groups:Void -> Array<WorkspaceGroup>;
	final processes:ProcessManager;
	final clock:Void -> Float;
	final persistence:Null<WorkspaceAgentPersistence>;
	final executable:String;
	final prefix:Array<String>;
	final transportFactory:Null<(String, Array<String>, String) -> AcpClientTransport>;
	final sessions:Map<String, AcpSession> = [];
	final discoveries:Array<AcpDiscoveryTask> = [];
	var storageFailed = false;

	public function new(
		spec:AcpProviderSpec,
		directories:WorkspaceDirectories,
		groups:Void -> Array<WorkspaceGroup>,
		processes:ProcessManager,
		clock:Void -> Float,
		?persistence:WorkspaceAgentPersistence,
		?executable:String,
		?script:String,
		?transportFactory:(String, Array<String>, String) -> AcpClientTransport
	) {
		this.spec = spec;
		this.directories = directories;
		this.groups = groups;
		this.processes = processes;
		this.clock = clock;
		this.persistence = persistence;
		this.executable = spec.resolveExecutable(executable);
		this.prefix = spec.resolvePrefix(script);
		this.transportFactory = transportFactory;
		if (persistence != null) for (r in persistence.loadAgents()) if (r.provider == spec.kind) {
			if (!valid(r.id, 128) || sessions.exists(r.id)) continue;
			var problem:Null<String> = null;
			if (!valid(r.name, 256)) r.name = spec.displayName + " session";
			// Defer dynamic mode clamping until applySessionConfig learns the server's real mode list.
			if (!valid(r.permissionMode, 128)) r.permissionMode = spec.defaultPermissionMode;
			if (!valid(r.cwd, 1024) || !inside(r.cwd))
				problem = "The saved session has no working folder; it cannot be resumed.";
			r.workspaceRoot = directories.root;
			r.state = problem != null ? "reconnect-failed"
				: r.state == "working" || r.state == "needs-attention" || r.state == "uncertain" ? "uncertain" : "disconnected";
			r.turn = null;
			var restored = makeSession(r);
			restored.broken = problem;
			restored.error = problem;
			sessions.set(r.id, restored);
		}
	}

	public function driverKind():String return spec.kind;
	public function nativeNamingSupported():Bool return false;
	public function owns(id:String):Bool return sessions.exists(id);

	public function summary():String {
		var count = 0;
		for (_ in sessions) count++;
		return spec.displayName + ": " + count + " sessions";
	}

	public function records():Array<AgentRecord> return [for (s in sessions) shown(s)];

	public function requestCounts():Map<String, Int> {
		var counts = new Map<String, Int>();
		for (id => s in sessions) {
			var waiting = 0;
			for (_ in s.approvals) waiting++;
			if (waiting > 0) counts.set(id, waiting);
		}
		return counts;
	}

	public function messageContent(session:String, turn:String, item:String, token:String, offset:Int):Null<AgentContentChunk> {
		var s = sessions.get(session);
		return s == null ? null : s.conversation.content(turn, item, token, offset);
	}

	public function modelCatalog(q:AgentModelsQuery, ctx:RpcContext<AgentModelsPage>):Void {
		for (s in sessions) if (s.ready && s.models.length > 0) {
			ctx.respond({models: s.models, next: null});
			return;
		}
		ctx.fail(Remote("unsupported_operation", "Load models from an attached session", false));
	}

	function spawnProcess(args:Array<String>, cwd:String, ?extraEnv:Map<String, String>):OwnedProcess {
		var env:Null<Map<String, String>> = spec.env == null ? null : spec.env.copy();
		if (extraEnv != null) {
			if (env == null) env = new Map<String, String>();
			for (k => v in extraEnv) env.set(k, v);
		}
		return ProcessManager.isWindowsBatch(executable)
			? processes.startBatch(executable, args, cwd, env)
			: processes.start(executable, args, cwd, env);
	}

	public function discover(q:AgentDiscoveryQuery, ctx:RpcContext<AgentDiscovery>):Void {
		if (ctx.isCancelled()) return;
		var targetCwd = directories.root;
		if (q.group != null && q.group != "") {
			var resolved = directories.forGroup(groups(), q.group);
			if (resolved != null) targetCwd = resolved;
		}
		// Reuse an idle, ready session transport when available to avoid spawning a transient process.
		for (s in sessions) if (s.ready && !s.busy && s.transport != null && s.supportsListSessions) {
			requestSessionList(s.transport, targetCwd, q.cursor, ctx, null);
			return;
		}
		if (discoveries.length >= 4) {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, spec.displayName + " session discovery is busy", false));
			return;
		}
		var proc:Null<OwnedProcess> = null;
		var transport:AcpClientTransport;
		try {
			var args = prefix.concat(spec.args);
			if (transportFactory != null) {
				transport = transportFactory(executable, args, targetCwd);
			} else {
				proc = spawnProcess(args, targetCwd);
				transport = new AcpTransport(proc, spec.displayName, DISCOVERY_TIMEOUT_MS);
			}
		} catch (e:Dynamic) {
			if (proc != null) processes.release(proc);
			ctx.fail(Remote("provider_error", Std.string(e), false));
			return;
		}
		var task:AcpDiscoveryTask = {process: proc, transport: transport, ctx: ctx, done: false};
		discoveries.push(task);
		transport.request("initialize", initializeParams(), clock(), function(r) {
			if (task.done) return;
			if (r.error != null) {
				finishDiscovery(task, Remote("provider_error", r.error, false));
				return;
			}
			var proto:Dynamic = r.result == null ? null : Reflect.field(r.result, "protocolVersion");
			if (proto != 1) {
				finishDiscovery(task, Remote("provider_error", spec.displayName + " returned unsupported ACP protocolVersion: " + Std.string(proto), false));
				return;
			}
			var caps = parseCapabilities(r.result);
			if (!caps.list) {
				finishDiscovery(task, Remote("unsupported_operation", spec.displayName + " does not support session discovery", false));
				return;
			}
			requestSessionList(transport, targetCwd, q.cursor, ctx, task);
		});
	}

	function requestSessionList(transport:AcpClientTransport, cwd:String, cursor:Null<String>, ctx:RpcContext<AgentDiscovery>, task:Null<AcpDiscoveryTask>):Void {
		var params:Dynamic = {cwd: cwd};
		if (cursor != null && cursor != "") Reflect.setField(params, "cursor", cursor);
		transport.request("session/list", params, clock(), function(r) {
			if (task != null && task.done) return;
			if (r.error != null) {
				if (task != null) finishDiscovery(task, Remote("provider_error", r.error, false));
				else if (!ctx.isCancelled()) ctx.fail(Remote("provider_error", r.error, false));
				return;
			}
			var threads:Array<AgentThread> = [];
			var raw:Dynamic = r.result == null ? null : Reflect.field(r.result, "sessions");
			if (Std.isOfType(raw, Array)) {
				for (entry in (cast raw:Array<Dynamic>)) {
					if (threads.length >= 64) break;
					var sid = str(entry, "sessionId");
					if (!valid(sid, 256)) continue;
					var title = str(entry, "title");
					var scwd = normalizeCwd(str(entry, "cwd"));
					threads.push({
						id: sid,
						title: title != "" ? title.substring(0, 256) : spec.displayName + " session",
						cwd: scwd != "" ? scwd : cwd
					});
				}
			}
			var nextRaw = str(r.result, "nextCursor");
			var nextCursor:Null<String> = nextRaw != "" ? nextRaw : null;
			if (task != null) {
				task.done = true;
				cleanupDiscovery(task);
			}
			if (!ctx.isCancelled()) ctx.respond({threads: threads, next: nextCursor});
		});
	}

	function finishDiscovery(task:AcpDiscoveryTask, err:RpcError):Void {
		if (task.done) return;
		task.done = true;
		cleanupDiscovery(task);
		if (!task.ctx.isCancelled()) task.ctx.fail(err);
	}

	function cleanupDiscovery(task:AcpDiscoveryTask):Void {
		discoveries.remove(task);
		task.transport.close("Discovery complete");
		if (task.process != null) {
			processes.release(task.process);
			task.process = null;
		}
	}

	static function valid(v:String, n:Int):Bool return v != null && v.length > 0 && v.length <= n;

	static function validMode(v:Null<String>, allowed:Array<String>):Bool {
		if (v == null || v.length == 0 || v.length > 128) return false;
		return allowed.length == 0 || allowed.indexOf(v) >= 0;
	}

	static function str(v:Dynamic, key:String):String {
		var x = v == null ? null : Reflect.field(v, key);
		return Std.isOfType(x, String) ? cast x : "";
	}

	static function normalizeCwd(path:String):String {
		if (Sys.systemName() == "Windows" && path.length >= 3 && path.charCodeAt(0) == 47 && path.charCodeAt(2) == 58)
			return path.substr(1);
		return path;
	}

	function inside(path:String):Bool return WorkspaceDirectories.persisted(path);

	function makeSession(r:AgentRecord):AcpSession return {
		record: r,
		process: null,
		transport: null,
		ready: false,
		busy: false,
		error: null,
		conversation: new AgentConversation(spec.displayName, r.replay, new AgentResponseArchive(spec.kind, r.id, persistence)),
		approvals: [],
		models: [],
		commands: null,
		modes: [],
		modelConfigId: null,
		effortConfigId: null,
		modeConfigId: null,
		supportedEfforts: [],
		currentModel: r.preferredModel,
		currentEffort: r.preferredEffort,
		currentMode: null,
		supportsImagePrompt: false,
		supportsLoadSession: false,
		supportsResumeSession: false,
		supportsListSessions: false,
		serial: 0,
		messageSerial: 0,
		activeMessageId: null,
		activeThoughtId: null,
		activeUserId: null,
		replayingHistory: false,
		replayCleared: false,
		interrupting: false,
		queued: null,
		broken: null,
		inputs: new AgentInputQueue(r, spec.kind),
		changingMode: false,
		pendingPermissionMode: null,
		pendingSteer: null,
		pendingTurnAfterMode: false
	};

	static function copy(r:AgentRecord):AgentRecord {
		var result:AgentRecord = cast Reflect.copy(r);
		result.replay = null;
		result.inputMessages = null;
		return result;
	}

	function shown(s:AcpSession):AgentRecord {
		var r = copy(s.record);
		if (s.broken != null && (!valid(r.cwd, 1024) || !inside(r.cwd))) r.cwd = directories.root;
		return r;
	}

	function save(s:AcpSession):Void {
		if (storageFailed) throw "Agent storage requires recovery";
		s.record.replay = s.conversation.snapshot();
		var replay = s.record.replay;
		while (replay != null && replay.length > 0 && std.wire.MessagePack.encode(s.record).length > 16384)
			replay.shift();
		if (persistence != null) try persistence.saveAgent(s.record) catch (e:Dynamic) {
			storageFailed = true;
			throw e;
		}
		AgentViewChanges.mark(s.record.id);
	}

	function view(s:AcpSession, ?before:Int):AgentView {
		var pending = AgentRequestPage.project([
			for (id => r in s.approvals) {
				id: id,
				method: "item/commandExecution/requestApproval",
				detail: r.detail,
				reviewable: r.reviewable,
				options: r.options.length > 0 ? r.options : null
			}
		]);
		var steerPending = s.pendingSteer;
		var nativePending:Array<AgentNativeInput> = steerPending == null ? [] : [{
			kind: "steer",
			text: steerPending.text.substr(0, 2048),
			truncated: steerPending.text.length > 2048
		}];
		var advertisedModes = s.modes.length > 0 ? s.modes.copy() : (spec.permissionModes.length > 0 ? spec.permissionModes.copy() : null);
		return {
			record: shown(s),
			activity: "",
			items: s.conversation.page(before),
			itemsNext: s.conversation.next(before),
			itemsOmitted: false,
			supportsMessageContent: true,
			supportsImageUpload: imageUploadAvailable && spec.supportsImages && (!s.ready || s.supportsImagePrompt),
			historyEpoch: s.conversation.epoch(),
			historyOmitted: s.conversation.hasOmitted(),
			requests: pending.requests,
			requestsOmitted: pending.omitted,
			models: s.models,
			modelsNext: null,
			commands: s.commands,
			currentModel: s.currentModel,
			currentEffort: s.currentEffort,
			connectionState: s.ready ? "connected" : s.transport == null ? "disconnected" : "reconnecting",
			recoveryReason: s.ready ? null : "explicit-resume",
			error: s.error == null ? s.conversation.archiveError() : s.error,
			inputToken: s.inputs.token(),
			pendingInputs: s.inputs.pendingCopies(),
			queuePaused: s.record.queuePaused == true,
			nativePending: nativePending,
			inputBusy: s.inputs.hasActiveDelivery(),
			supportsSteering: true,
			supportsQueue: true,
			permissionModes: advertisedModes,
			promptResumes: !s.ready && s.broken == null && s.queued == null
				&& s.record.state != "uncertain" && s.record.state != "reconnect-failed"
				&& s.inputs.pending().length == 0
		};
	}

	function fail(s:AcpSession, reason:String):Void {
		if (s.queued != null) {
			s.queued = null;
			reason = "Your message was not sent: the session could not be resumed. " + reason;
		}
		var t = s.transport;
		s.transport = null;
		s.ready = false;
		s.busy = false;
		s.changingMode = false;
		s.pendingPermissionMode = null;
		s.pendingSteer = null;
		s.pendingTurnAfterMode = false;
		s.inputs.pause();
		s.activeMessageId = null;
		s.activeThoughtId = null;
		s.activeUserId = null;
		s.replayingHistory = false;
		s.replayCleared = false;
		s.error = reason.substring(0, 2048);
		s.approvals.clear();
		if (s.record.turn != null) s.conversation.finish(s.record.turn, "failed");
		s.record.state = s.record.state == "working" || s.record.state == "needs-attention" ? "uncertain" : "disconnected";
		s.record.turn = null;
		if (t != null) t.close(reason);
		if (s.process != null) {
			processes.release(s.process);
			s.process = null;
		}
		try save(s) catch (_:Dynamic) {}
		AgentViewChanges.mark(s.record.id);
	}

	static function initializeParams():Dynamic return {
		protocolVersion: 1,
		clientInfo: {name: "exosuit", version: "1.0.0"},
		clientCapabilities: {
			fs: {readTextFile: false, writeTextFile: false},
			terminal: false
		}
	};

	static function parseCapabilities(result:Dynamic):{image:Bool, load:Bool, resume:Bool, list:Bool} {
		var caps:Dynamic = result == null ? null : Reflect.field(result, "agentCapabilities");
		if (caps == null) return {image: false, load: false, resume: false, list: false};
		var promptCaps:Dynamic = Reflect.field(caps, "promptCapabilities");
		var sessionCaps:Dynamic = Reflect.field(caps, "sessionCapabilities");
		if (sessionCaps == null) sessionCaps = Reflect.field(caps, "session_capabilities");
		var load = Reflect.field(caps, "loadSession") == true || Reflect.field(caps, "load_session") == true
			|| (sessionCaps != null && Reflect.field(sessionCaps, "load") != null);
		var resume = sessionCaps != null && Reflect.field(sessionCaps, "resume") != null;
		var list = sessionCaps != null && Reflect.field(sessionCaps, "list") != null;
		var image = promptCaps != null && Reflect.field(promptCaps, "image") == true;
		return {image: image, load: load, resume: resume, list: list};
	}

	function parseConfigOptions(s:AcpSession, raw:Dynamic):Void {
		if (!Std.isOfType(raw, Array)) return;
		var options:Array<Dynamic> = cast raw;
		var parsedModels:Array<AgentModel> = [];
		var parsedEfforts:Array<String> = [];
		var parsedModes:Array<String> = [];
		for (opt in options) {
			var id = str(opt, "id");
			var category = str(opt, "category");
			var current = str(opt, "currentValue");
			var choices:Dynamic = Reflect.field(opt, "options");
			if (!valid(id, 128)) continue;
			if (category == "model" || id == "model") {
				s.modelConfigId = id;
				if (valid(current, 256)) s.currentModel = current;
				if (Std.isOfType(choices, Array)) {
					for (c in (cast choices:Array<Dynamic>)) {
						if (parsedModels.length >= 64) break;
						var val = str(c, "value"), label = str(c, "name");
						if (valid(val, 256)) parsedModels.push({model: val, name: valid(label, 256) ? label : val, supportedEfforts: []});
					}
				}
			} else if (category == "thought_level" || id == "thought_level") {
				s.effortConfigId = id;
				if (valid(current, 64)) s.currentEffort = current;
				if (Std.isOfType(choices, Array)) {
					for (c in (cast choices:Array<Dynamic>)) {
						var val = str(c, "value");
						if (valid(val, 64) && parsedEfforts.length < 16) parsedEfforts.push(val);
					}
				}
			} else if (category == "mode" || id == "mode") {
				s.modeConfigId = id;
				if (valid(current, 128)) s.currentMode = current;
				if (Std.isOfType(choices, Array)) {
					for (c in (cast choices:Array<Dynamic>)) {
						var val = str(c, "value");
						if (valid(val, 128) && parsedModes.length < 32) parsedModes.push(val);
					}
				}
			}
		}
		if (parsedEfforts.length > 0) s.supportedEfforts = parsedEfforts;
		if (parsedModels.length > 0) {
			for (m in parsedModels) m.supportedEfforts = s.supportedEfforts.copy();
			s.models = parsedModels;
		} else if (s.supportedEfforts.length > 0) {
			for (m in s.models) m.supportedEfforts = s.supportedEfforts.copy();
		}
		if (parsedModes.length > 0) s.modes = parsedModes;
	}

	function applySessionConfig(s:AcpSession, result:Dynamic):Void {
		if (result == null) return;
		var configOptions:Dynamic = Reflect.field(result, "configOptions");
		if (configOptions != null) parseConfigOptions(s, configOptions);

		// Fallback to ACP legacy `models` block if `configOptions` did not advertise models.
		if (s.models.length == 0) {
			var modelsObj:Dynamic = Reflect.field(result, "models");
			if (modelsObj != null) {
				var cur = str(modelsObj, "currentModelId");
				if (valid(cur, 256)) s.currentModel = cur;
				var avail:Dynamic = Reflect.field(modelsObj, "availableModels");
				if (Std.isOfType(avail, Array)) {
					for (m in (cast avail:Array<Dynamic>)) {
						if (s.models.length >= 64) break;
						var mid = str(m, "modelId"), mname = str(m, "name");
						if (valid(mid, 256)) s.models.push({model: mid, name: valid(mname, 256) ? mname : mid, supportedEfforts: s.supportedEfforts.copy()});
					}
				}
			}
		}

		// Fallback to ACP `modes` block if `configOptions` did not advertise modes.
		if (s.modes.length == 0) {
			var modesObj:Dynamic = Reflect.field(result, "modes");
			if (modesObj != null) {
				var avail:Dynamic = Reflect.field(modesObj, "availableModes");
				if (Std.isOfType(avail, Array)) {
					for (m in (cast avail:Array<Dynamic>)) {
						var mid = str(m, "id");
						if (valid(mid, 128) && s.modes.length < 32) s.modes.push(mid);
					}
				}
				var cur = str(modesObj, "currentModeId");
				if (valid(cur, 128)) s.currentMode = cur;
			}
		}

		if (s.modes.length == 0 && spec.permissionModes.length > 0)
			s.modes = spec.permissionModes.copy();

		// Reconcile/clamp persisted permissionMode against the server's real mode list.
		if (s.record.permissionMode == null || s.record.permissionMode == "" || !validMode(s.record.permissionMode, s.modes)) {
			if (s.currentMode != null && validMode(s.currentMode, s.modes))
				s.record.permissionMode = s.currentMode;
			else if (s.modes.length > 0)
				s.record.permissionMode = s.modes[0];
			else
				s.record.permissionMode = spec.defaultPermissionMode;
		}
	}

	function launch(s:AcpSession, resume:Bool):Void {
		if (s.transport != null) return;
		if (s.broken != null) {
			s.error = s.broken;
			AgentViewChanges.mark(s.record.id);
			return;
		}
		if (directories.resolve(s.record.cwd) != s.record.cwd) {
			fail(s, spec.displayName + " session directory no longer exists: " + s.record.cwd);
			return;
		}
		s.record.state = "reconnecting";
		s.error = null;
		AgentViewChanges.mark(s.record.id);
		try {
			var args = prefix.concat(spec.args);
			var extraEnv:Null<Map<String, String>> = null;
			var bundle = harnessBundle;
			if (bundle != null) {
				var launchOpts = bundle.forChat(spec.kind, workspaceId, s.record.id);
				if (launchOpts.extraArgs.length > 0) args = args.concat(launchOpts.extraArgs);
				extraEnv = launchOpts.env;
			} else if (workspaceId != null && workspaceId != "") {
				extraEnv = HarnessBundle.identityEnv(workspaceId, s.record.id, "agent");
			}
			var t:AcpClientTransport;
			if (transportFactory != null) {
				t = transportFactory(executable, args, s.record.cwd);
			} else {
				s.process = spawnProcess(args, s.record.cwd, extraEnv);
				t = new AcpTransport(s.process, spec.displayName, spec.requestTimeoutMs);
			}
			s.transport = t;
			t.notification = function(method, params) onNotification(s, method, params);
			t.serverRequest = function(id, method, params) onServerRequest(s, id, method, params);

			t.request("initialize", initializeParams(), clock(), function(r) {
				if (s.transport != t) return;
				if (r.error != null) {
					fail(s, r.error);
					return;
				}
				var proto:Dynamic = r.result == null ? null : Reflect.field(r.result, "protocolVersion");
				if (proto != 1) {
					fail(s, spec.displayName + " returned unsupported ACP protocolVersion: " + Std.string(proto));
					return;
				}
				var caps = parseCapabilities(r.result);
				s.supportsImagePrompt = spec.supportsImages && caps.image;
				s.supportsLoadSession = caps.load;
				s.supportsResumeSession = caps.resume;
				s.supportsListSessions = caps.list;

				var wantResume = resume && s.record.thread != "";
				if (wantResume) {
					if (s.supportsResumeSession) openSession(s, t, "session/resume", true);
					else if (s.supportsLoadSession) openSession(s, t, "session/load", false);
					else fail(s, spec.displayName + " does not support resuming saved sessions");
				} else {
					openSession(s, t, "session/new", false);
				}
			});
		} catch (e:Dynamic) {
			fail(s, Std.string(e));
		}
	}

	function openSession(s:AcpSession, t:AcpClientTransport, method:String, fallbackToLoad:Bool):Void {
		var mcpServers:Array<workspace.runtime.HarnessBundle.McpServerConfig> = [];
		var bundle = harnessBundle;
		if (bundle != null) {
			var launchOpts = bundle.forChat(spec.kind, workspaceId, s.record.id);
			if (launchOpts.mcpServers != null) mcpServers = launchOpts.mcpServers;
		}
		var params:Dynamic = {cwd: s.record.cwd, mcpServers: mcpServers};
		if (method != "session/new") Reflect.setField(params, "sessionId", s.record.thread);
		var isLoad = method == "session/load";
		if (isLoad) {
			s.replayingHistory = true;
			s.replayCleared = false;
		}
		t.request(method, params, clock(), function(r) {
			if (s.transport != t) return;
			if (isLoad) {
				s.replayingHistory = false;
				s.replayCleared = false;
			}
			if (r.error != null) {
				if (fallbackToLoad && s.supportsLoadSession && isMethodUnsupported(r.errorCode, r.error)) {
					openSession(s, t, "session/load", false);
					return;
				}
				fail(s, r.error);
				return;
			}
			var returnedId = str(r.result, "sessionId");
			if (method == "session/new") {
				if (!valid(returnedId, 256)) {
					fail(s, spec.displayName + " did not return a valid sessionId");
					return;
				}
				s.record.thread = returnedId;
			} else if (returnedId != "" && returnedId != s.record.thread) {
				fail(s, spec.displayName + " resumed a different session; refusing delivery");
				return;
			}
			if (isLoad) {
				s.conversation.finish("session", "completed");
				s.activeUserId = null;
				s.activeMessageId = null;
				s.activeThoughtId = null;
			}
			applySessionConfig(s, r.result);
			applyStartupPreferences(s, t);
		});
	}

	static function isMethodUnsupported(code:Null<Int>, message:Null<String>):Bool {
		if (code == -32601) return true;
		if (message == null) return false;
		var lower = message.toLowerCase();
		return lower.indexOf("method not found") >= 0 || lower.indexOf("not supported") >= 0 || lower.indexOf("unknown method") >= 0;
	}

	function applyStartupPreferences(s:AcpSession, t:AcpClientTransport):Void {
		function finishReady():Void {
			if (s.transport != t) return;
			s.ready = true;
			s.record.state = s.approvals.keys().hasNext() ? "needs-attention" : "idle";
			try save(s) catch (_:Dynamic) {
				fail(s, spec.displayName + " initialization could not be saved");
				return;
			}
			var waiting = s.queued;
			if (waiting != null) {
				s.queued = null;
				var problem = deliver(s, waiting);
				if (problem != null) {
					s.error = "Your message was not sent: " + problem.message;
					AgentViewChanges.mark(s.record.id);
				}
			}
		}

		function applyMode():Void {
			if (s.transport != t) return;
			var desiredMode = s.record.permissionMode;
			if (desiredMode != null && desiredMode != "" && desiredMode != s.currentMode && validMode(desiredMode, s.modes)) {
				sendModeChange(s, t, desiredMode, function(err) {
					if (s.transport != t) return;
					if (err != null) {
						s.error = spec.displayName + " mode sync failed: " + err;
						if (s.currentMode != null) s.record.permissionMode = s.currentMode;
					} else {
						s.currentMode = desiredMode;
					}
					finishReady();
				});
			} else {
				finishReady();
			}
		}

		function applyEffort():Void {
			if (s.transport != t) return;
			if (s.record.preferredEffort != null && s.record.preferredEffort != s.currentEffort && s.effortConfigId != null) {
				t.request("session/set_config_option", {
					sessionId: s.record.thread,
					configId: s.effortConfigId,
					value: s.record.preferredEffort
				}, clock(), function(r) {
					if (s.transport != t) return;
					if (r.error == null) {
						s.currentEffort = s.record.preferredEffort;
						if (r.result != null) parseConfigOptions(s, Reflect.field(r.result, "configOptions"));
					}
					applyMode();
				});
			} else {
				applyMode();
			}
		}

		if (s.record.preferredModel != null && s.record.preferredModel != s.currentModel) {
			sendModelChange(s, t, s.record.preferredModel, function(err) {
				if (s.transport != t) return;
				if (err == null) s.currentModel = s.record.preferredModel;
				applyEffort();
			});
		} else {
			applyEffort();
		}
	}

	function sendModelChange(s:AcpSession, t:AcpClientTransport, modelId:String, done:Null<String> -> Void):Void {
		if (s.modelConfigId != null) {
			t.request("session/set_config_option", {
				sessionId: s.record.thread,
				configId: s.modelConfigId,
				value: modelId
			}, clock(), function(r) {
				if (s.transport != t) {
					done(r.error != null ? r.error : "Session transport closed");
					return;
				}
				if (r.error == null && r.result != null) parseConfigOptions(s, Reflect.field(r.result, "configOptions"));
				done(r.error);
			});
		} else {
			t.request("session/set_model", {sessionId: s.record.thread, modelId: modelId}, clock(), function(r) {
				if (s.transport != t) {
					done(r.error != null ? r.error : "Session transport closed");
					return;
				}
				done(r.error);
			});
		}
	}

	function sendModeChange(s:AcpSession, t:AcpClientTransport, modeId:String, done:Null<String> -> Void):Void {
		if (s.modeConfigId != null) {
			t.request("session/set_config_option", {
				sessionId: s.record.thread,
				configId: s.modeConfigId,
				value: modeId
			}, clock(), function(r) {
				if (s.transport != t) {
					done(r.error != null ? r.error : "Session transport closed");
					return;
				}
				if (r.error == null && r.result != null) parseConfigOptions(s, Reflect.field(r.result, "configOptions"));
				done(r.error);
			});
		} else {
			t.request("session/set_mode", {sessionId: s.record.thread, modeId: modeId}, clock(), function(r) {
				if (s.transport != t) {
					done(r.error != null ? r.error : "Session transport closed");
					return;
				}
				done(r.error);
			});
		}
	}

	static function extractChunkText(update:Dynamic):String {
		var content:Dynamic = Reflect.field(update, "content");
		if (content != null) {
			if (Std.isOfType(content, String)) return cast content;
			var t = str(content, "text");
			if (t != "") return t;
		}
		return str(update, "text");
	}

	static function extractToolOutput(update:Dynamic):String {
		var buf:Null<StringBuf> = null;
		var content:Dynamic = Reflect.field(update, "content");
		if (Std.isOfType(content, Array)) {
			for (part in (cast content:Array<Dynamic>)) {
				var ptype = str(part, "type");
				var text = "";
				if (ptype == "content") {
					var inner = Reflect.field(part, "content");
					text = str(inner, "text");
				} else if (ptype == "diff") {
					var path = str(part, "path");
					text = path != "" ? "Modified " + path : "Diff update";
				} else if (ptype == "text") {
					text = str(part, "text");
				}
				if (text != "") {
					if (buf == null) buf = new StringBuf();
					else buf.add("\n");
					buf.add(text);
					if (buf.length >= 4096) break;
				}
			}
		}
		if (buf != null && buf.length > 0) return buf.toString();
		var rawOutput:Dynamic = Reflect.field(update, "rawOutput");
		if (rawOutput != null) {
			if (Std.isOfType(rawOutput, String)) return cast rawOutput;
			try return Json.stringify(rawOutput) catch (_:Dynamic) {}
		}
		return "";
	}

	static function extractToolDetail(update:Dynamic):String {
		var rawInput:Dynamic = Reflect.field(update, "rawInput");
		if (rawInput == null) return "";
		if (Std.isOfType(rawInput, String)) return cast rawInput;
		try return Json.stringify(rawInput) catch (_:Dynamic) return "";
	}

	static function mapToolStatus(status:String):String {
		return switch (status) {
			case "completed": "completed";
			case "failed", "error": "failed";
			default: "inProgress";
		};
	}

	function prepareHistoryReplay(s:AcpSession):Void {
		if (s.replayingHistory && !s.replayCleared) {
			s.conversation.clear();
			s.replayCleared = true;
			s.activeMessageId = null;
			s.activeThoughtId = null;
			s.activeUserId = null;
		}
	}

	function onNotification(s:AcpSession, method:String, params:Dynamic):Void {
		if (method != "session/update" || params == null) return;
		var sid = str(params, "sessionId");
		if (s.record.thread == "" || sid != s.record.thread) return;
		var u:Dynamic = Reflect.field(params, "update");
		if (u == null) return;
		var kind = str(u, "sessionUpdate");
		var turn = s.record.turn == null ? "session" : s.record.turn;

		switch (kind) {
			case "agent_message_chunk":
				var text = extractChunkText(u);
				if (text == "") return;
				prepareHistoryReplay(s);
				s.activeThoughtId = null;
				s.activeUserId = null;
				if (s.activeMessageId == null) s.activeMessageId = turn + ":msg:" + (++s.messageSerial);
				s.conversation.delta(s.activeMessageId, turn, text, "agentMessage");

			case "agent_thought_chunk":
				var text = extractChunkText(u);
				if (text == "") return;
				prepareHistoryReplay(s);
				s.activeMessageId = null;
				s.activeUserId = null;
				if (s.activeThoughtId == null) s.activeThoughtId = turn + ":thought:" + (++s.messageSerial);
				s.conversation.delta(s.activeThoughtId, turn, text, "reasoning");

			case "user_message_chunk":
				var text = extractChunkText(u);
				if (text == "") return;
				prepareHistoryReplay(s);
				s.activeMessageId = null;
				s.activeThoughtId = null;
				if (s.activeUserId == null) s.activeUserId = turn + ":user:" + (++s.messageSerial);
				s.conversation.delta(s.activeUserId, turn, text, "userMessage");

			case "tool_call", "tool_call_update":
				prepareHistoryReplay(s);
				s.activeMessageId = null;
				s.activeThoughtId = null;
				s.activeUserId = null;
				var callId = str(u, "toolCallId");
				if (!valid(callId, 256)) return;
				var title = str(u, "title");
				if (title == "") title = str(u, "kind");
				if (title == "") title = "Tool";
				var output = extractToolOutput(u);
				var detail = extractToolDetail(u);
				var state = mapToolStatus(str(u, "status"));
				s.conversation.put(turn + ":tool:" + callId, turn, "tool", title, output, detail, state);

			case "plan":
				var entries:Dynamic = Reflect.field(u, "entries");
				if (!Std.isOfType(entries, Array)) return;
				prepareHistoryReplay(s);
				var lines:Array<String> = [];
				for (item in (cast entries:Array<Dynamic>)) {
					if (lines.length >= 32) break;
					var content = str(item, "content");
					if (content == "") continue;
					var st = str(item, "status");
					var marker = st == "completed" ? "[x]" : st == "in_progress" ? "[~]" : "[ ]";
					lines.push(marker + " " + content);
				}
				if (lines.length > 0)
					s.conversation.put(turn + ":plan", turn, "system", "Plan", lines.join("\n"), "", "completed");

			case "available_commands_update":
				var raw:Dynamic = Reflect.field(u, "availableCommands");
				if (!Std.isOfType(raw, Array)) return;
				var parsed:Array<AgentCommand> = [];
				for (cmd in (cast raw:Array<Dynamic>)) {
					if (parsed.length >= 128) break;
					var name = str(cmd, "name");
					if (!valid(name, 128)) continue;
					var desc = str(cmd, "description");
					var invocation = StringTools.startsWith(name, "/") ? name : "/" + name;
					parsed.push({name: name, description: desc.substring(0, 512), kind: "command", invocation: invocation});
				}
				s.commands = parsed;
				AgentViewChanges.mark(s.record.id);

			case "config_option_update":
				parseConfigOptions(s, Reflect.field(u, "configOptions"));
				AgentViewChanges.mark(s.record.id);

			case "current_mode_update":
				var modeId = str(u, "currentModeId");
				if (valid(modeId, 128)) {
					s.currentMode = modeId;
					s.record.permissionMode = modeId;
					AgentViewChanges.mark(s.record.id);
				}

			case "session_info_update":
				var title = str(u, "title");
				if (valid(title, 256)) {
					var source = s.record.nameMetadata == null ? "native" : s.record.nameMetadata.source;
					s.record.nameMetadata = {source: source, nativeName: title};
					AgentViewChanges.mark(s.record.id);
				}

			default:
		}
	}

	function onServerRequest(s:AcpSession, wireId:Dynamic, method:String, params:Dynamic):Void {
		var t = s.transport;
		if (t == null) return;
		if (method != "session/request_permission") {
			if (!t.reject(wireId, -32601, "Unsupported ACP client method: " + method))
				fail(s, spec.displayName + " response queue is full");
			return;
		}
		var pendingCount = 0;
		for (_ in s.approvals) pendingCount++;
		if (pendingCount >= 16) {
			fail(s, "Too many " + spec.displayName + " approval requests");
			return;
		}
		var toolCall:Dynamic = params == null ? null : Reflect.field(params, "toolCall");
		var title = str(toolCall, "title");
		var kind = str(toolCall, "kind");
		var rawInput:Dynamic = toolCall == null ? null : Reflect.field(toolCall, "rawInput");
		var detail = title != "" ? title : (kind != "" ? kind : "Permission request");
		if (kind != "" && title != "" && title.toLowerCase().indexOf(kind.toLowerCase()) < 0)
			detail += " (" + kind + ")";
		if (rawInput != null) {
			var rendered = Std.isOfType(rawInput, String) ? (cast rawInput:String) : try Json.stringify(rawInput) catch (_:Dynamic) "";
			if (rendered != "" && rendered != "{}") detail += "\n" + rendered;
		}

		var allowOptionId:Null<String> = null;
		var denyOptionId:Null<String> = null;
		var optionLabels:Array<String> = [];
		var rawOptions:Dynamic = params == null ? null : Reflect.field(params, "options");
		if (Std.isOfType(rawOptions, Array)) {
			for (opt in (cast rawOptions:Array<Dynamic>)) {
				var optId = str(opt, "optionId");
				var optKind = str(opt, "kind");
				var optName = str(opt, "name");
				if (!valid(optId, 128)) continue;
				if (valid(optName, 256) && optionLabels.length < 16) optionLabels.push(optName);
				if (optKind == "allow_once") allowOptionId = optId;
				else if (optKind == "allow_always" && allowOptionId == null) allowOptionId = optId;
				else if (optKind == "reject_once") denyOptionId = optId;
				else if (optKind == "reject_always" && denyOptionId == null) denyOptionId = optId;
			}
		}

		var publicId = spec.kind + "-" + (++s.serial) + "-" + Std.string(clock());
		var reviewable = detail.length <= 2048;
		s.approvals.set(publicId, {
			wireId: wireId,
			detail: detail.substring(0, 2048),
			reviewable: reviewable,
			allowOptionId: allowOptionId,
			denyOptionId: denyOptionId,
			options: optionLabels
		});
		s.record.state = "needs-attention";
		AgentViewChanges.mark(s.record.id);
	}

	function deliver(s:AcpSession, q:AgentAction, ?input:AgentInputMessage, isSteer:Bool = false):Null<{code:String, message:String}> {
		var t = s.transport;
		if (t == null || !s.ready)
			return {code: WorkspaceErrorCodes.AGENT_DISCONNECTED, message: "Explicitly resume this " + spec.displayName + " session before sending requests"};
		function err(code:String, message:String):{code:String, message:String} return {code: code, message: message};
		var hasImages = q.imageIds != null && q.imageIds.length > 0;
		if (q.text == null || q.text.length > 8192 || (StringTools.trim(q.text) == "" && !hasImages) || s.busy || s.record.state == "uncertain")
			return err(WorkspaceErrorCodes.AGENT_BUSY, spec.displayName + " is busy or delivery requires reconciliation");
		if ((q.model != null && q.model != s.currentModel && q.model != s.record.preferredModel)
			|| (q.effort != null && q.effort != s.currentEffort && q.effort != s.record.preferredEffort))
			return err(WorkspaceErrorCodes.INVALID_INPUT, "Apply " + spec.displayName + " model/thinking settings before sending");

		var turn = input != null ? "turn-" + input.id : "turn-" + (++s.serial) + "-" + Std.string(clock());
		var itemId = input != null ? input.id : turn;
		var blocks:Array<Dynamic> = [];
		if (q.text != "") blocks.push({type: "text", text: q.text});
		if (hasImages) {
			if (!s.supportsImagePrompt || !imageUploadAvailable)
				return err("unsupported_operation", spec.displayName + " does not support image attachments on this session");
			var images = imagePrepare == null ? null : imagePrepare(s.record.id, q.imageIds, input != null ? turn : null, input != null ? itemId : null);
			if (images == null)
				return err("image_unavailable", "An image is unavailable; remove it and upload it again");
			// Estimate serialized frame size without double-stringifying multi-MiB base64 payloads.
			var estimatedBytes = 128 + Bytes.ofString(s.record.thread).length
				+ (q.text == "" ? 0 : Bytes.ofString(Json.stringify(q.text)).length + 32);
			for (image in images) {
				var dataStr = str(image, "data");
				var mimeStr = str(image, "mimeType");
				estimatedBytes += dataStr.length + mimeStr.length + 48;
				blocks.push({
					type: "image",
					data: dataStr,
					mimeType: mimeStr
				});
			}
			if (estimatedBytes > AcpTransport.MAX_FRAME_BYTES)
				return err("image_unavailable", "Images exceed the " + spec.displayName + " input limit");
			if (input == null && (imageHold == null || !imageHold(s.record.id, s.record.thread, turn, itemId, q.imageIds)))
				return err("image_unavailable", "Could not retain this image for " + spec.displayName);
		}

		s.record.state = "working";
		s.record.turn = turn;
		s.error = null;
		s.busy = true;
		s.interrupting = false;
		s.activeMessageId = null;
		s.activeThoughtId = null;
		s.activeUserId = null;
		if (input != null) input.state = "sending";
		s.conversation.put(itemId, turn, "userMessage", isSteer ? "You · Steering" : "You", q.text, "", "completed");
		if (hasImages) s.conversation.attachImages(turn, itemId, q.imageIds);

		// Write-ahead persistence before wire send: a daemon crash never replays a prompt silently.
		try save(s) catch (_:Dynamic) {
			s.busy = false;
			s.record.state = "uncertain";
			AgentViewChanges.mark(s.record.id);
			return err("storage_unavailable", "Prompt was not queued");
		}

		t.request("session/prompt", {sessionId: s.record.thread, prompt: blocks}, clock(), function(r) {
			if (s.transport != t) return;
			s.activeMessageId = null;
			s.activeThoughtId = null;
			s.activeUserId = null;
			if (r.error != null) {
				s.record.state = s.interrupting ? "interrupted" : "failed";
				s.error = r.error;
			} else {
				var stopReason = str(r.result, "stopReason");
				if (s.interrupting || stopReason == "cancelled") s.record.state = "interrupted";
				else if (stopReason == "refusal") s.record.state = "failed";
				else s.record.state = "completed";
			}
			var hadSteer = s.pendingSteer != null;
			s.interrupting = false;
			s.conversation.finish(turn, s.record.state);
			s.record.turn = null;
			s.busy = false;
			s.approvals.clear();
			if (!hadSteer && s.record.state != "completed" && s.inputs.pending().length > 0) s.record.queuePaused = true;
			try save(s) catch (_:Dynamic) {
				s.pendingSteer = null;
				s.pendingTurnAfterMode = false;
				fail(s, spec.displayName + " result could not be saved");
				return;
			}
			if (s.changingMode) {
				// Mode change RPC is still in flight; defer pending steer / drain until it settles.
				s.pendingTurnAfterMode = true;
				return;
			}
			syncPendingPermissionMode(s, t, function() finishAfterTurn(s, t));
		});
		if (input != null) {
			s.inputs.finish(input, "sent");
			try save(s) catch (_:Dynamic) {}
		}
		return null;
	}

	function finishAfterTurn(s:AcpSession, modeTransport:AcpClientTransport):Void {
		if (s.transport != modeTransport || !s.ready) return;
		var nextSteer = s.pendingSteer;
		s.pendingSteer = null;
		if (nextSteer != null) {
			deliverInput(s, nextSteer, true);
		} else {
			drain(s);
		}
	}

	function syncPendingPermissionMode(s:AcpSession, modeTransport:AcpClientTransport, onDone:Void -> Void):Void {
		var deferredMode = s.pendingPermissionMode;
		if (deferredMode == null || s.changingMode || !s.ready || s.transport != modeTransport) {
			onDone();
			return;
		}
		if (deferredMode == s.currentMode) {
			s.pendingPermissionMode = null;
			onDone();
			return;
		}
		s.changingMode = true;
		sendModeChange(s, modeTransport, deferredMode, function(err) {
			if (s.transport != modeTransport) return;
			s.changingMode = false;
			s.pendingPermissionMode = null;
			if (err == null) {
				s.currentMode = deferredMode;
				s.record.permissionMode = deferredMode;
				try save(s) catch (_:Dynamic) {}
			} else {
				if (s.currentMode != null) s.record.permissionMode = s.currentMode;
				s.error = err;
				try save(s) catch (_:Dynamic) {}
				AgentViewChanges.mark(s.record.id);
			}
			onDone();
		});
	}

	function deliverInput(s:AcpSession, input:AgentInputMessage, isSteer:Bool):Void {
		var action:AgentAction = {
			workspace: "",
			instance: "",
			id: s.record.id,
			action: "prompt",
			text: input.text,
			request: null,
			imageIds: input.imageIds
		};
		var problem = deliver(s, action, input, isSteer);
		if (problem != null) {
			if (problem.code == "image_unavailable") {
				if (s.inputs.pending().length > 0) s.record.queuePaused = true;
				s.error = problem.message;
				if (isSteer) s.inputs.requeue(input);
			} else {
				s.inputs.finish(input, "rejected", problem.message);
				if (!isSteer) s.record.queuePaused = true;
			}
			try save(s) catch (_:Dynamic) {}
		}
	}

	function drain(s:AcpSession):Void {
		if (!s.ready || s.busy || s.changingMode || s.record.queuePaused == true
			|| s.approvals.keys().hasNext() || s.pendingSteer != null || s.inputs.hasActiveDelivery()) return;
		var next = s.inputs.next();
		if (next != null) deliverInput(s, next, false);
	}

	function submitInput(s:AcpSession, q:AgentAction, ctx:RpcContext<AgentView>):Void {
		var kind = q.action == "queue" ? "queue" : "steer";
		var text = q.text;
		var ids = q.imageIds;
		var reqId = q.request;
		if (text == null || Bytes.ofString(text).length > AgentInputQueue.MAX_BYTES
			|| (StringTools.trim(text) == "" && (ids == null || ids.length == 0))
			|| reqId == null || !valid(reqId, 128)) {
			ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "A current input token and a message of at most 4096 bytes are required", false));
			return;
		}
		var existing = s.inputs.find(reqId);
		if (existing != null) {
			if (existing.kind != kind || existing.fingerprint != AgentInputQueue.fingerprint(kind, text, ids))
				ctx.fail(Remote("conflict", "Input token already belongs to another message", false));
			else
				ctx.respond(view(s));
			return;
		}
		if (reqId != s.inputs.token()) {
			ctx.fail(Remote("stale_input", "The input token has expired; refresh the session before submitting again", false));
			return;
		}
		var t = s.transport;
		if (!s.ready || t == null) {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_DISCONNECTED, "Resume " + spec.displayName + " before submitting messages", false));
			return;
		}
		var active = s.busy || s.approvals.keys().hasNext();
		if (kind == "steer" && (s.pendingSteer != null || s.inputs.hasActiveDelivery() || (!active && s.changingMode))) {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Wait for the pending " + spec.displayName + " operation", false));
			return;
		}
		if (!s.inputs.canAdd(text, kind, ids)) {
			ctx.fail(Remote("limit", "Pending inputs are limited to eight messages and 4096 total bytes", false));
			return;
		}
		if (ids != null && ids.length > 0) {
			if (!s.supportsImagePrompt || !imageUploadAvailable) {
				ctx.fail(Remote("unsupported_operation", spec.displayName + " does not support image attachments on this session", false));
				return;
			}
			var prepared = imagePrepare == null ? null : imagePrepare(s.record.id, ids, null, null);
			if (prepared == null) {
				ctx.fail(Remote("image_unavailable", "An image is unavailable; remove it and upload it again", false));
				return;
			}
			var holdTurn = "turn-" + reqId;
			if (imageHold == null || !imageHold(s.record.id, s.record.thread, holdTurn, reqId, ids)) {
				ctx.fail(Remote("image_unavailable", "Could not retain this image for " + spec.displayName, false));
				return;
			}
		}
		var initialState = kind == "queue" ? "queued" : (active ? "steering" : "sending");
		var input = s.inputs.add(reqId, kind, text, ids, initialState);
		try save(s) catch (_:Dynamic) {
			fail(s, spec.displayName + " input could not be saved before delivery");
			ctx.fail(Remote("storage_unavailable", spec.displayName + " input could not be saved", false));
			return;
		}
		if (kind == "queue") {
			drain(s);
			ctx.respond(view(s));
			return;
		}
		// kind == "steer"
		if (!active) {
			deliverInput(s, input, true);
			ctx.respond(view(s));
			return;
		}
		// ACP v1 has no native mid-turn steer RPC; cancel the active turn cleanly and immediately send the steering prompt.
		s.pendingSteer = input;
		s.interrupting = true;
		for (approval in s.approvals) {
			if (!t.respond(approval.wireId, {outcome: {outcome: "cancelled"}})) {
				s.pendingSteer = null;
				s.interrupting = false;
				s.inputs.finish(input, "rejected", spec.displayName + " permission cancel could not be queued");
				try save(s) catch (_:Dynamic) {}
				ctx.respond(view(s));
				return;
			}
		}
		s.approvals.clear();
		if (s.record.state == "needs-attention") s.record.state = "working";
		if (!s.busy) {
			s.pendingSteer = null;
			s.interrupting = false;
			deliverInput(s, input, true);
			ctx.respond(view(s));
			return;
		}
		if (!t.notify("session/cancel", {sessionId: s.record.thread})) {
			s.pendingSteer = null;
			s.interrupting = false;
			s.inputs.finish(input, "rejected", spec.displayName + " cancel notification could not be queued");
			try save(s) catch (_:Dynamic) {}
			ctx.respond(view(s));
			return;
		}
		AgentViewChanges.mark(s.record.id);
		ctx.respond(view(s));
	}

	function isArchived(s:AcpSession, ?groupList:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>):Bool
		return workspace.service.WorkspaceArchive.isItemArchived(s.record.archived, s.record.group, groupList == null ? groups() : groupList);

	function releaseForArchive(s:AcpSession):Void {
		var transport = s.transport;
		var proc = s.process;
		var hadRuntime = transport != null || proc != null || s.busy || s.ready || s.queued != null
			|| s.approvals.keys().hasNext() || s.record.state != "disconnected";
		s.transport = null;
		s.process = null;
		s.ready = false;
		s.busy = false;
		s.changingMode = false;
		s.pendingPermissionMode = null;
		s.pendingSteer = null;
		s.pendingTurnAfterMode = false;
		s.inputs.pause();
		s.queued = null;
		s.interrupting = false;
		s.approvals.clear();
		s.record.state = "disconnected";
		s.record.turn = null;
		s.error = null;
		if (transport != null) transport.close("Session archived");
		if (proc != null) processes.release(proc);
		if (hadRuntime) {
			try save(s) catch (_:Dynamic) {}
			AgentViewChanges.mark(s.record.id);
		}
	}

	public function enforceArchived(groupList:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>):Void {
		for (s in sessions) if (isArchived(s, groupList)) releaseForArchive(s);
	}

	public function create(q:AgentCreate, ctx:RpcContext<AgentRecord>):Void {
		if (storageFailed) {
			ctx.fail(Remote("storage_unavailable", "Agent storage requires recovery", false));
			return;
		}
		if (!valid(q.id, 128) || !valid(q.name, 256)
			|| (q.thread != null && !valid(q.thread, 256))
			|| (q.defaultModel != null && !valid(q.defaultModel, 256))
			|| (q.defaultEffort != null && !valid(q.defaultEffort, 64))) {
			ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid " + spec.displayName + " session configuration", false));
			return;
		}
		var previous = sessions.get(q.id);
		if (previous == null && workspace.service.WorkspaceArchive.isGroupArchived(q.group, groups())) {
			ctx.fail(Remote(workspace.service.WorkspaceErrorCodes.GROUP_ARCHIVED, "Group is archived; unarchive it first", false));
			return;
		}
		if (previous != null) {
			if (previous.record.name != q.name || previous.record.group != q.group
				|| (q.thread != null && previous.record.thread != q.thread)
				|| directories.differs(q.directory, previous.record.cwd))
				ctx.fail(Remote("conflict", "Agent identity is already reserved", false));
			else
				ctx.respond(copy(previous.record));
			return;
		}
		var cwd = directories.forAgent(groups(), q.group, q.directory, error -> ctx.fail(error));
		if (cwd == null) return;
		var selectedMode = q.permissionProfile == null ? spec.defaultPermissionMode : q.permissionProfile;
		if (!validMode(selectedMode, spec.permissionModes)) {
			ctx.fail(Remote("invalid_permissions", "Unsupported permission mode for " + spec.displayName, false));
			return;
		}
		if (q.thread != null) for (s in sessions) if (s.record.thread == q.thread) {
			ctx.fail(Remote("conflict", "Session is already attached", false));
			return;
		}
		var s = makeSession({
			id: q.id,
			name: q.name,
			group: q.group,
			cwd: cwd,
			thread: q.thread == null ? "" : q.thread,
			state: "disconnected",
			turn: null,
			workspaceRoot: directories.root,
			provider: spec.kind,
			nameMetadata: {source: "native", nativeName: null},
			permissionMode: selectedMode,
			preferredModel: q.defaultModel,
			preferredEffort: q.defaultEffort,
			parentRef: q.parentRef,
			notifyParent: q.notifyParent
		});
		try save(s) catch (_:Dynamic) {
			ctx.fail(Remote("storage_unavailable", spec.displayName + " reservation failed", false));
			return;
		}
		sessions.set(q.id, s);
		launch(s, q.thread != null);
		ctx.respond(copy(s.record));
	}

	public function action(q:AgentAction, ctx:RpcContext<AgentView>):Void {
		var s = sessions.get(q.id);
		if (s == null) {
			ctx.fail(Remote("unknown_agent", "Unknown " + spec.displayName + " agent", false));
			return;
		}
		function error(code:String, message:String, ambiguous:Bool = false):Void ctx.fail(Remote(code, message, ambiguous));

		if (q.action == "read") {
			var before = q.after == null ? null : s.conversation.offset(q.after);
			if (q.after != null && before == null) {
				error("invalid_cursor", "Refresh activity history");
				return;
			}
			ctx.respond(view(s, before));
			return;
		}
		if (storageFailed) {
			error("storage_unavailable", "Agent storage requires recovery");
			return;
		}
		if (q.action == "archive" || q.action == "unarchive") {
			var wantArchived = q.action == "archive";
			try AgentMetadata.setArchived(s.record, wantArchived, function() save(s)) catch (_:Dynamic) {
				storageFailed = true;
				error("storage_unavailable", "Session archive state could not be saved");
				return;
			}
			if (wantArchived || isArchived(s)) releaseForArchive(s);
			AgentViewChanges.mark(s.record.id);
			ctx.respond(view(s));
			return;
		}
		if (q.action == "move" || q.action == "rename") {
			try {
				var err = q.action == "move"
					? AgentMetadata.move(s.record, q.request, q.text, groups(), function() save(s), q.order, q.parentRef)
					: AgentMetadata.rename(s.record, q.request, q.text, function() save(s));
				if (err != null) {
					error(err, "Session metadata changed or the new name or destination is invalid");
					return;
				}
			} catch (_:Dynamic) {
				storageFailed = true;
				error("storage_unavailable", "Session metadata could not be saved");
				return;
			}
			if (q.action == "move" && isArchived(s)) releaseForArchive(s);
			ctx.respond(view(s));
			return;
		}
		if (q.action == "delete") {
			if (s.busy || s.changingMode || s.pendingSteer != null || s.record.state == "needs-attention" || s.inputs.pending().length > 0) {
				error(WorkspaceErrorCodes.AGENT_BUSY, "Stop the turn and remove pending inputs before removing this session");
				return;
			}
			var result = view(s);
			try {
				if (persistence != null) persistence.removeAgent(q.id);
			} catch (_:Dynamic) {
				storageFailed = true;
				error("storage_unavailable", "Session could not be removed");
				return;
			}
			// Detach transport and remove session BEFORE close() so synchronous pending callbacks
			// cannot see `s.transport == t` and resurrect the deleted record via `fail()` -> `save()`.
			var transport = s.transport;
			var proc = s.process;
			s.transport = null;
			s.process = null;
			s.ready = false;
			s.busy = false;
			s.queued = null;
			s.approvals.clear();
			sessions.remove(q.id);
			AgentViewChanges.forget(q.id);
			if (transport != null) transport.close("Session deleted");
			if (proc != null) processes.release(proc);
			ctx.respond(result);
			return;
		}
		if (isArchived(s)) {
			error(workspace.service.WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first");
			return;
		}
		if (q.action == "queue" || q.action == "steer") {
			submitInput(s, q, ctx);
			return;
		}
		if (q.action == "remove-input") {
			var input = s.inputs.find(q.request);
			if (input == null) {
				error("resolved", "This input is no longer retained");
				return;
			}
			if (input.state == "cancelled") {
				ctx.respond(view(s));
				return;
			}
			if (input.state != "queued" && input.state != "uncertain" && input.state != "rejected") {
				error("resolved", spec.displayName + " already accepted this message");
				return;
			}
			s.inputs.finish(input, "cancelled");
			s.inputs.clearPauseIfEmpty();
			try save(s) catch (_:Dynamic) {
				error("storage_unavailable", "Input removal could not be saved");
				return;
			}
			ctx.respond(view(s));
			return;
		}
		if (q.action == "resume-queue" || q.action == "pause-queue") {
			if (q.action == "resume-queue" && !s.ready) {
				error(WorkspaceErrorCodes.AGENT_DISCONNECTED, "Resume " + spec.displayName + " before resuming queued messages");
				return;
			}
			s.record.queuePaused = q.action == "pause-queue";
			try save(s) catch (_:Dynamic) {
				error("storage_unavailable", "Queue policy could not be saved");
				return;
			}
			if (q.action == "resume-queue") drain(s);
			ctx.respond(view(s));
			return;
		}
		if (q.action == "permissions") {
			var allowedModes = s.modes.length > 0 ? s.modes : spec.permissionModes;
			if (!validMode(q.text, allowedModes)) {
				error(WorkspaceErrorCodes.INVALID_INPUT, "Unsupported " + spec.displayName + " permission mode");
				return;
			}
			var modeTransport = s.transport;
			if (!s.ready || modeTransport == null) {
				if (s.broken != null) {
					error(WorkspaceErrorCodes.AGENT_DISCONNECTED, s.broken);
					return;
				}
				var previousMode = s.record.permissionMode;
				s.record.permissionMode = q.text;
				s.pendingPermissionMode = null;
				try save(s) catch (_:Dynamic) {
					s.record.permissionMode = previousMode;
					error("storage_unavailable", spec.displayName + " settings could not be saved");
					return;
				}
				ctx.respond(view(s));
				return;
			}
			if (s.changingMode) {
				error(WorkspaceErrorCodes.AGENT_BUSY, "A permission change is already in progress");
				return;
			}
			var wasMidTurn = s.busy || s.approvals.keys().hasNext();
			s.changingMode = true;
			sendModeChange(s, modeTransport, q.text, function(err) {
				if (s.transport != modeTransport) {
					error("provider_error", err != null ? err : "Session transport closed", true);
					return;
				}
				s.changingMode = false;
				if (modeTransport.failure != null) {
					error("provider_error", err != null ? err : "Session transport closed", true);
					return;
				}
				if (err != null) {
					if (wasMidTurn || s.busy || s.approvals.keys().hasNext()) {
						// Active turn rejected live mode change: persist immediately and sync at turn end without interrupting.
						var previousMode = s.record.permissionMode;
						s.record.permissionMode = q.text;
						s.pendingPermissionMode = q.text;
						try save(s) catch (_:Dynamic) {
							s.record.permissionMode = previousMode;
							s.pendingPermissionMode = null;
							error("storage_unavailable", spec.displayName + " settings could not be saved", true);
							return;
						}
						// If the turn already settled while the rejection was in flight, sync now before delivering steer/queue.
						if (!s.busy && !s.approvals.keys().hasNext()) {
							s.pendingTurnAfterMode = false;
							syncPendingPermissionMode(s, modeTransport, function() finishAfterTurn(s, modeTransport));
						}
						ctx.respond(view(s));
						return;
					}
					fail(s, err);
					error("provider_error", err, true);
					return;
				}
				s.currentMode = q.text;
				s.record.permissionMode = q.text;
				s.pendingPermissionMode = null;
				try save(s) catch (_:Dynamic) {
					fail(s, spec.displayName + " settings could not be saved");
					error("storage_unavailable", spec.displayName + " settings could not be saved", true);
					return;
				}
				if (s.pendingTurnAfterMode && !s.busy && !s.approvals.keys().hasNext()) {
					s.pendingTurnAfterMode = false;
					finishAfterTurn(s, modeTransport);
				}
				ctx.respond(view(s));
			});
			return;
		}
		if (q.action == "connect") {
			if (s.broken != null) {
				error("session_unavailable", s.broken);
				return;
			}
			if (s.transport == null) launch(s, s.record.thread != "");
			ctx.respond(view(s));
			return;
		}
		if (!s.ready || s.transport == null) {
			if (q.action == "prompt" && s.broken == null && s.queued == null
				&& s.record.state != "uncertain" && s.record.state != "reconnect-failed"
				&& s.inputs.pending().length == 0
				&& (q.imageIds == null || q.imageIds.length == 0)
				&& q.text != null && q.text.length <= 8192 && StringTools.trim(q.text) != "") {
				s.queued = q;
				AgentViewChanges.mark(s.record.id);
				if (s.transport == null) launch(s, s.record.thread != "");
				if (s.transport == null) {
					error(WorkspaceErrorCodes.AGENT_DISCONNECTED, s.error == null ? "The session could not be resumed" : s.error);
					return;
				}
				ctx.respond(view(s));
				return;
			}
			error(WorkspaceErrorCodes.AGENT_DISCONNECTED, s.broken != null ? s.broken : "Explicitly resume this " + spec.displayName + " session before sending requests");
			return;
		}

		var t = s.transport;
		if (q.action == "models" || q.action == "commands") {
			ctx.respond(view(s));
			return;
		}
		if (q.action == "stop") {
			var hasApprovals = s.approvals.keys().hasNext();
			var pendingSteer = s.pendingSteer;
			if (pendingSteer != null) {
				s.inputs.finish(pendingSteer, "cancelled");
				s.pendingSteer = null;
			}
			s.pendingTurnAfterMode = false;
			if (s.inputs.pending().length > 0) s.record.queuePaused = true;
			try save(s) catch (_:Dynamic) {}
			if (!s.busy && !hasApprovals) {
				ctx.respond(view(s));
				return;
			}
			s.interrupting = true;
			// Cancel any pending permission requests so the agent can unwind cleanly without deadlocking.
			for (approval in s.approvals) {
				if (!t.respond(approval.wireId, {outcome: {outcome: "cancelled"}})) {
					fail(s, spec.displayName + " permission cancel could not be queued");
					error("backpressure", spec.displayName + " cancel was not queued", true);
					return;
				}
			}
			s.approvals.clear();
			if (s.record.state == "needs-attention") s.record.state = s.busy ? "working" : "idle";
			AgentViewChanges.mark(s.record.id);
			if (s.busy && !t.notify("session/cancel", {sessionId: s.record.thread})) {
				fail(s, spec.displayName + " cancel notification could not be queued");
				error("backpressure", spec.displayName + " cancel was not queued", true);
				return;
			}
			ctx.respond(view(s));
			return;
		}
		if (q.action == "model-settings") {
			if (s.busy || s.changingMode || s.approvals.keys().hasNext()) {
				error(WorkspaceErrorCodes.AGENT_BUSY, "Wait for this turn to finish");
				return;
			}
			if ((q.model != null && !valid(q.model, 256)) || (q.effort != null && !valid(q.effort, 64))) {
				error(WorkspaceErrorCodes.INVALID_INPUT, "Unsupported " + spec.displayName + " model or thinking setting");
				return;
			}
			if (q.effort != null && (s.effortConfigId == null || (s.supportedEfforts.length > 0 && s.supportedEfforts.indexOf(q.effort) < 0))) {
				error(WorkspaceErrorCodes.INVALID_INPUT, "Unsupported " + spec.displayName + " thinking level");
				return;
			}
			s.busy = true;
			function finishSettings():Void {
				s.busy = false;
				try save(s) catch (_:Dynamic) {
					fail(s, spec.displayName + " settings could not be saved");
					error("storage_unavailable", spec.displayName + " settings could not be saved", true);
					return;
				}
				ctx.respond(view(s));
			}
			function applyEffort():Void {
				if (q.effort != null && q.effort != s.currentEffort) {
					t.request("session/set_config_option", {
						sessionId: s.record.thread,
						configId: s.effortConfigId,
						value: q.effort
					}, clock(), function(r) {
						if (s.transport != t) {
							s.busy = false;
							error("provider_error", r.error != null ? r.error : "Session transport closed", true);
							return;
						}
						if (r.error != null) {
							s.busy = false;
							fail(s, r.error);
							error("provider_error", r.error, true);
							return;
						}
						s.record.preferredEffort = q.effort;
						s.currentEffort = q.effort;
						if (r.result != null) parseConfigOptions(s, Reflect.field(r.result, "configOptions"));
						finishSettings();
					});
				} else {
					s.record.preferredEffort = q.effort;
					finishSettings();
				}
			}
			if (q.model != null && q.model != s.currentModel) {
				sendModelChange(s, t, q.model, function(err) {
					if (s.transport != t) {
						s.busy = false;
						error("provider_error", err != null ? err : "Session transport closed", true);
						return;
					}
					if (err != null) {
						s.busy = false;
						fail(s, err);
						error("provider_error", err, true);
						return;
					}
					s.record.preferredModel = q.model;
					s.currentModel = q.model;
					applyEffort();
				});
			} else {
				if (q.model != null) s.record.preferredModel = q.model;
				applyEffort();
			}
			return;
		}
		if (q.action == "prompt") {
			if (s.changingMode) {
				error(WorkspaceErrorCodes.AGENT_BUSY, "A permission change is already in progress");
				return;
			}
			var problem = deliver(s, q);
			if (problem != null) error(problem.code, problem.message);
			else ctx.respond(view(s));
			return;
		}
		if (q.action == "approve" || q.action == "decline" || q.action == "deny") {
			var r = q.request == null ? null : s.approvals.get(q.request);
			if (r == null) {
				error("resolved", "Request has resolved or disconnected");
				return;
			}
			var outcome:Dynamic;
			if (q.action == "approve") {
				if (!r.reviewable || r.allowOptionId == null) {
					error("unsupported_request", "Review the complete request before responding");
					return;
				}
				outcome = {outcome: "selected", optionId: r.allowOptionId};
			} else {
				outcome = r.denyOptionId != null
					? {outcome: "selected", optionId: r.denyOptionId}
					: {outcome: "cancelled"};
			}
			if (!t.respond(r.wireId, {outcome: outcome})) {
				error("backpressure", spec.displayName + " permission response was not queued");
				return;
			}
			s.approvals.remove(q.request);
			if (!s.approvals.keys().hasNext()) s.record.state = s.busy ? "working" : "idle";
			AgentViewChanges.mark(s.record.id);
			ctx.respond(view(s));
			return;
		}
		error("unsupported_request", "Unsupported " + spec.displayName + " action");
	}

	public function poll():Void {
		var now = clock();
		for (s in sessions) {
			var t = s.transport;
			if (t != null) {
				t.poll(now);
				if (t.failure != null && s.transport == t) fail(s, t.failure);
				else drain(s);
			}
		}
		var i = discoveries.length - 1;
		while (i >= 0) {
			if (i >= discoveries.length) {
				i = discoveries.length - 1;
				continue;
			}
			var task = discoveries[i];
			if (task.done) {
				discoveries.splice(i, 1);
				i--;
				continue;
			}
			if (task.ctx.isCancelled()) {
				task.done = true;
				cleanupDiscovery(task);
				i--;
				continue;
			}
			task.transport.poll(now);
			if (!task.done && task.transport.failure != null)
				finishDiscovery(task, Remote("provider_error", task.transport.failure, false));
			i--;
		}
	}

	public function activeCount():Int {
		var count = 0;
		for (s in sessions) if (s.busy || s.changingMode || s.pendingSteer != null || s.record.state == "needs-attention" || (s.inputs.next() != null && s.record.queuePaused != true)) count++;
		return count;
	}

	public function updateActivityCount():Int {
		var count = 0;
		for (s in sessions) if (s.transport != null) count++;
		return count + discoveries.length;
	}

	public function dispose():Void {
		while (discoveries.length > 0) {
			var task = discoveries[discoveries.length - 1];
			finishDiscovery(task, Remote("provider_error", "Workspace daemon closed", false));
		}
		for (s in sessions) if (s.transport != null)
			fail(s, "Workspace daemon closed; explicitly resume this session");
	}
}
