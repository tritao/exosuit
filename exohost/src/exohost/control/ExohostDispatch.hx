package exohost.control;

import haxe.crypto.Sha256;
import haxe.io.Bytes;
import haxeon.rpc.RpcClient;
import haxeon.rpc.RpcClientState;
import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcError;
import haxeon.rpc.RpcPeerOptions;
import std.time.MonotonicTime;
import exohost.ExohostRecord.ExohostRecords;
import exohost.ExohostServices;
import exohost.MachineCatalog.MachineState;
import exohost.remote.DeferredReply;
import workspace.client.OpenedService;
import workspace.client.WorkspaceCatalogMirror;
import workspace.client.WorkspaceCatalogWatch;
import workspace.service.AgentNames;
import workspace.service.DispatchPermissions;
import workspace.service.GroupFolders;
import workspace.service.SessionLineage;
import workspace.service.TerminalSnapshotDecoder;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceArchive;
import workspace.service.WorkspaceCatalogProtocol;
import workspace.service.WorkspaceErrorCodes;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceProtocol.WorkspaceGroup;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.NativeRpcConnector;
import workspace.transport.NativeRpcHub;
import workspace.transport.RpcCalls;

private typedef DispatchEvent = {
	var seq:Int;
	var workspace:String;
	var ref:String;
	var mode:String;
	var state:String;
	var name:String;
	var parentRef:Null<String>;
	var attention:Int;
	var exitCode:Null<Int>;
	var timestamp:Float;
}

typedef DispatchWaitOp = {
	var workspace:String;
	var parent:Null<String>;
	var targets:Null<Array<String>>;
	var until:Array<String>;
	var since:Null<Int>;
	var idleAfterSec:Float;
	var deadline:Float;
	var startedAt:Float;
	var reply:DeferredReply;
	var done:Bool;
}

private typedef PendingPrompt = {
	var workspace:String;
	var agentId:String;
	var text:String;
	var deadline:Float;
	var nextTryAt:Float;
	var inFlight:Bool;
	var onDone:(Bool, Null<String>) -> Void;
}

private typedef PendingDelete = {
	var workspace:String;
	var agentId:String;
	var deadline:Float;
	var nextTryAt:Float;
	var inFlight:Bool;
	var onDone:(Bool, Null<String>) -> Void;
}

private typedef PendingTerminalSubmit = {
	var workspace:String;
	var terminalId:String;
	var target:String;
	var textBytes:Int;
	var sendAt:Float;
	var inFlight:Bool;
	var reply:DeferredReply;
}

private typedef DispatchListItem = {
	var ref:String;
	var id:String;
	var mode:String;
	var provider:String;
	var name:String;
	var group:String;
	var cwd:String;
	var state:String;
	var parentRef:Null<String>;
	var pendingApprovals:Int;
	@:optional var permissions:Null<String>;
	@:optional var exitCode:Null<Int>;
	@:optional var archived:Null<Bool>;
}

private typedef DispatchReadItem = {
	var id:String;
	var turn:Null<String>;
	var kind:String;
	var title:Null<String>;
	var text:String;
	var detail:Null<String>;
	var state:Null<String>;
	var truncated:Bool;
}

private typedef DispatchApprovalItem = {
	var id:String;
	var method:String;
	var detail:String;
	var reviewable:Bool;
	var inputKind:Null<String>;
	var options:Null<Array<String>>;
}

private typedef DispatchStopError = {
	var ref:String;
	var error:String;
}

private typedef DispatchWaitMatch = {
	var ref:String;
	var mode:String;
	var state:String;
	var name:String;
	var parentRef:Null<String>;
	var attention:Int;
	var reason:String;
	@:optional var seq:Null<Int>;
	@:optional var exitCode:Null<Int>;
}

private typedef TerminalSpawnResult = {
	var ref:String;
	var id:String;
	var mode:String;
	var provider:String;
	var name:Null<String>;
	var group:String;
	var cwd:String;
	var state:String;
	var parentRef:Null<String>;
	var permissions:Null<String>;
	var workspace:String;
	var promptSent:Bool;
	var eventSeq:Int;
	@:optional var promptError:Null<String>;
}

private typedef WorkspaceSession = {
	var workspace:String;
	var endpoint:String;
	var instance:String;
	var root:String;
	var client:Null<RpcClient>;
	var connection:Null<RpcConnection>;
	var watch:Null<WorkspaceCatalogWatch>;
	var opening:Bool;
	var ready:Bool;
	var lastUsed:Float;
	var lastWatchRevision:Int;
	var readyCallbacks:Array<(Null<WorkspaceSession>, Null<ControlError>) -> Void>;
	var lastStates:Map<String, String>;
	var terminalOutputAt:Map<String, Float>;
	var watchedAgents:Map<String, Bool>;
	var watchedAgentOrder:Array<String>;
	var agentReadInFlight:Map<String, Bool>;
	var agentReadDirty:Map<String, Bool>;
	var watchedTerminals:Map<String, Bool>;
}

/**
	Direct `exohost` orchestration engine for `exosuit-dispatch`.

	Connects directly to each target workspace's service over its local pipe (waking idle workspaces
	through `ExohostServices` without needing an open editor window or touching UI focus/busy locks),
	exposes `exosuit.dispatch.{spawn,rename,send,read,list,approve,stop,archive,wait}`, and drives `wait` purely from
	workspace service push notifications (`CATALOG_CHANGED`, `AGENT_CHANGED`, `TERMINAL_CHANGED`) plus
	terminal output quiescence.
**/
class ExohostDispatch {
	static inline final RPC_TIMEOUT_MS = 15000;
	static inline final IDLE_DISCONNECT_SECONDS = 90.0;
	static inline final EVENT_RING_LIMIT = 512;
	static inline final DEFAULT_WAIT_MS = 30000;
	static inline final DEFAULT_IDLE_AFTER_MS = 1500;
	/** Delay before sending standalone CR on terminal submit so TUI paste-burst detectors (e.g. Codex) treat it as Enter, not a newline. */
	static inline final TERMINAL_SUBMIT_DELAY_SEC = 0.45;

	public static final DEFAULT_UNTIL:Array<String> = ["idle", "completed", "needs-attention", "failed", "exited", "interrupted"];

	final hub:NativeRpcHub;
	final services:ExohostServices;
	final machine:Void -> MachineState;
	final activeWorkspace:Void -> Null<String>;
	final publishEvent:(String, Dynamic, Null<String>) -> Void;

	final links:Map<String, WorkspaceSession> = [];
	final waiters:Array<DispatchWaitOp> = [];
	final pendingPrompts:Array<PendingPrompt> = [];
	final pendingDeletes:Array<PendingDelete> = [];
	final pendingSubmits:Array<PendingTerminalSubmit> = [];
	final events:Array<DispatchEvent> = [];
	var eventSeq:Int = 0;
	var idSerial:Int = 0;

	public function new(
		hub:NativeRpcHub,
		services:ExohostServices,
		machine:Void -> MachineState,
		activeWorkspace:Void -> Null<String>,
		publishEvent:(String, Dynamic, Null<String>) -> Void
	) {
		this.hub = hub;
		this.services = services;
		this.machine = machine;
		this.activeWorkspace = activeWorkspace;
		this.publishEvent = publishEvent;
	}

	/** Whether `method` belongs to the direct dispatch plane (never routed through an editor window). */
	public static function handles(method:Null<String>):Bool
		return method != null && StringTools.startsWith(method, "exosuit.dispatch.");

	/** Whether active dispatch work or waits need fast daemon polling. */
	public function busy():Bool {
		if (waiters.length > 0 || pendingPrompts.length > 0 || pendingDeletes.length > 0 || pendingSubmits.length > 0) return true;
		for (link in links)
			if (link.opening || link.readyCallbacks.length > 0) return true;
		return false;
	}

	/** Handles one `exosuit.dispatch.*` control call; returns a `DeferredReply` or immediate error payload. */
	public function handle(method:String, params:Dynamic):Dynamic {
		if (params == null) params = {};
		return switch method {
			case "exosuit.dispatch.spawn": handleSpawn(params);
			case "exosuit.dispatch.rename": handleRename(params);
			case "exosuit.dispatch.send": handleSend(params);
			case "exosuit.dispatch.read": handleRead(params);
			case "exosuit.dispatch.list": handleList(params);
			case "exosuit.dispatch.approve": handleApprove(params);
			case "exosuit.dispatch.stop": handleStop(params);
			case "exosuit.dispatch.archive": handleArchive(params);
			case "exosuit.dispatch.wait": handleWait(params);
			default: failPayload(new ControlError("unknown_method", "unknown dispatch method " + method));
		};
	}

	/** Advances RPC clients, catalog watches, queued initial prompts, and event-driven waiters. */
	public function poll():Void {
		var now = Sys.time();
		for (wsId in [for (k in links.keys()) k]) {
			var link = links.get(wsId);
			if (link == null) continue;
			var client = link.client;
			if (client != null) {
				try client.poll() catch (e:Dynamic) Sys.stderr().writeString("exosuit-dispatch: client.poll failed for " + wsId + ": " + Std.string(e) + "\n");
				var watch = link.watch;
				if (watch != null) {
					try watch.poll() catch (e:Dynamic) Sys.stderr().writeString("exosuit-dispatch: watch.poll failed for " + wsId + ": " + Std.string(e) + "\n");
					if (watch.live && !watch.mirror.partial) {
						if (watch.mirror.instance != null && watch.mirror.instance != "")
							link.instance = watch.mirror.instance;
						if (!link.ready) {
							link.ready = true;
							seedStates(link);
							flushReady(link, null);
						} else if (watch.revision != link.lastWatchRevision) {
							link.lastWatchRevision = watch.revision;
							diffCatalogEvents(link);
						}
					} else if (watch.error != null && !watch.live && !link.ready) {
						flushReady(link, new ControlError("service_unavailable", watch.error));
					}
				}
				if (client.state == RpcClientState.Closed) {
					closeLink(wsId, new ControlError("service_closed", "workspace service connection closed"));
					continue;
				}
			}
			// Evict idle connections when no waiters, prompts, submits, or deletes depend on them.
			if (link.ready && !link.opening && link.readyCallbacks.length == 0
				&& !hasWaitersFor(wsId) && !hasPromptsFor(wsId) && !hasDeletesFor(wsId) && !hasSubmitsFor(wsId)
				&& now - link.lastUsed >= IDLE_DISCONNECT_SECONDS) {
				closeLink(wsId, null);
			}
		}
		pollPendingPrompts(now);
		pollPendingDeletes(now);
		pollPendingSubmits(now);
		pollWaiters(now);
	}

	public function dispose():Void {
		for (w in waiters)
			if (!w.done) {
				w.done = true;
				w.reply.resolve(failPayload(new ControlError("shutdown", "exohost shutting down")));
			}
		for (s in pendingSubmits)
			s.reply.resolve(failPayload(new ControlError("shutdown", "exohost shutting down")));
		waiters.truncate(0);
		pendingPrompts.truncate(0);
		pendingDeletes.truncate(0);
		pendingSubmits.truncate(0);
		for (wsId in [for (k in links.keys()) k]) closeLink(wsId, new ControlError("shutdown", "exohost shutting down"));
	}

	// ---- Workspace resolution & pooled connection ----

	function resolveWorkspaceId(params:Dynamic):{id:Null<String>, error:Null<ControlError>} {
		var explicit = ExohostRecords.stringField(params, "workspace");
		var state = machine();
		if (explicit != null && explicit != "") {
			for (w in state.workspaces)
				if (w.id == explicit) return {id: w.id, error: null};
			// Also allow matching by workspace name if unique
			var byName = [for (w in state.workspaces) if (w.name == explicit) w.id];
			if (byName.length == 1) return {id: byName[0], error: null};
			return {id: null, error: new ControlError("not_found", "unknown workspace " + explicit)};
		}
		var active = activeWorkspace();
		if (active != null && active != "") {
			for (w in state.workspaces)
				if (w.id == active) return {id: w.id, error: null};
		}
		if (state.workspaces.length == 1) return {id: state.workspaces[0].id, error: null};
		if (state.workspaces.length == 0)
			return {id: null, error: new ControlError("not_found", "no workspaces are configured in exohost")};
		return {id: null, error: new ControlError("invalid_request", "workspace parameter is required when multiple workspaces exist")};
	}

	function withWorkspace(params:Dynamic, reply:DeferredReply, fn:WorkspaceSession -> Void):Void {
		var resolved = resolveWorkspaceId(params);
		if (resolved.error != null || resolved.id == null) {
			reply.resolve(failPayload(resolved.error != null ? resolved.error : new ControlError("not_found", "unknown workspace")));
			return;
		}
		var wsId = resolved.id;
		var existing = links.get(wsId);
		if (existing != null && existing.ready && existing.connection != null && existing.connection.isOpen()) {
			existing.lastUsed = Sys.time();
			fn(existing);
			return;
		}
		var session:WorkspaceSession = existing != null ? existing : {
			workspace: wsId,
			endpoint: "",
			instance: "",
			root: "",
			client: null,
			connection: null,
			watch: null,
			opening: false,
			ready: false,
			lastUsed: Sys.time(),
			lastWatchRevision: -1,
			readyCallbacks: [],
			lastStates: [],
			terminalOutputAt: [],
			watchedAgents: [],
			watchedAgentOrder: [],
			agentReadInFlight: [],
			agentReadDirty: [],
			watchedTerminals: []
		};
		if (existing == null) links.set(wsId, session);
		session.lastUsed = Sys.time();
		session.readyCallbacks.push(function(sess, err) {
			if (err != null || sess == null) {
				reply.resolve(failPayload(err != null ? err : new ControlError("service_unavailable", "workspace service unavailable")));
				return;
			}
			fn(sess);
		});
		if (!session.opening) {
			session.opening = true;
			services.open(wsId, function(opened:Null<OpenedService>, failure:Null<String>) {
				var current = links.get(wsId);
				if (current != session) return;
				if (opened == null) {
					closeLink(wsId, new ControlError("service_unavailable", failure == null ? "could not start workspace service" : failure));
					return;
				}
				session.endpoint = opened.endpoint;
				session.instance = opened.generation;
				session.root = opened.root;
				connectLink(session);
			});
		}
	}

	function connectLink(link:WorkspaceSession):Void {
		var caps = [
			WorkspaceProtocol.READ,
			WorkspaceProtocol.TREE,
			WorkspaceProtocol.IDENTITY_CAPABILITY,
			WorkspaceCatalogProtocol.CAPABILITY,
			WorkspaceAgentProtocol.READ,
			WorkspaceAgentProtocol.CONTROL,
			WorkspaceTerminalProtocol.READ,
			WorkspaceTerminalProtocol.CONTROL,
			WorkspaceTerminalProtocol.CATALOG
		];
		try {
			link.client = new RpcClient(
				new NativeRpcConnector(hub, NativeRpcHub.local(link.endpoint)),
				MonotonicTime.shared,
				Math.random,
				new RpcPeerOptions("exosuit-dispatch/1", caps, [WorkspaceProtocol.READ, WorkspaceProtocol.IDENTITY_CAPABILITY], 5000, 262144, 64, 4 * 1024 * 1024),
				function(connection:RpcConnection, _:Int, _:Array<String>) {
					link.connection = connection;
					// Subscribe to Agent and Terminal push notifications on this connection.
					connection.onNotification(WorkspaceAgentProtocol.CHANGED, WorkspaceAgentProtocol.decodeChange, function(change) {
						onAgentChanged(link, change.id);
					});
					connection.onNotification(WorkspaceTerminalProtocol.CHANGED, WorkspaceTerminalProtocol.decodeChange, function(change) {
						onTerminalChanged(link, change.id);
					});
					var watch = WorkspaceCatalogWatch.shared({machine: "local", workspace: "workspace"}, function() return Sys.time() * 1000, true);
					link.watch = watch;
					watch.attach(connection);
				},
				100, 500, 5000
			);
		} catch (e:Dynamic) {
			closeLink(link.workspace, new ControlError("service_unavailable", Std.string(e)));
		}
	}

	function flushReady(link:WorkspaceSession, err:Null<ControlError>):Void {
		link.opening = false;
		var callbacks = link.readyCallbacks.copy();
		link.readyCallbacks.truncate(0);
		for (cb in callbacks)
			try cb(err == null ? link : null, err) catch (e:Dynamic) Sys.stderr().writeString("exosuit-dispatch: ready callback failed for " + link.workspace + ": " + Std.string(e) + "\n");
	}

	function closeLink(wsId:String, err:Null<ControlError>):Void {
		var link = links.get(wsId);
		if (link == null) return;
		links.remove(wsId);
		if (err != null) flushReady(link, err);
		if (link.watch != null) try link.watch.dispose() catch (_:Dynamic) {}
		if (link.client != null) try link.client.close() catch (_:Dynamic) {}
		link.connection = null;
		link.client = null;
		link.watch = null;
		// Wake any active waiters for this workspace immediately so they never stall until timeout.
		var closeErr = err != null ? err : new ControlError("service_closed", "workspace connection closed");
		failWaitersForWorkspace(waiters, wsId, closeErr);
		var si = pendingSubmits.length;
		while (si-- > 0) {
			var sub = pendingSubmits[si];
			if (sub.workspace == wsId) {
				pendingSubmits.splice(si, 1);
				sub.reply.resolve(failPayload(closeErr));
			}
		}
	}

	/** Resolves and removes all active waiters targeting `wsId` with `err`; returns the number woken. */
	public static function failWaitersForWorkspace(waiters:Array<DispatchWaitOp>, wsId:String, err:ControlError):Int {
		var woken = 0;
		var i = waiters.length;
		while (i-- > 0) {
			var op = waiters[i];
			if (op.workspace == wsId) {
				waiters.splice(i, 1);
				if (!op.done) {
					op.done = true;
					op.reply.resolve(failPayload(err));
					woken++;
				}
			}
		}
		return woken;
	}

	// ---- Event bus & state tracking ----

	function seedStates(link:WorkspaceSession):Void {
		var watch = link.watch;
		if (watch == null) return;
		link.lastWatchRevision = watch.revision;
		for (s in watch.mirror.sessionList()) {
			var effState = s.attention > 0 ? WorkspaceCatalogProtocol.NEEDS_ATTENTION : s.state;
			link.lastStates.set(SessionLineage.agentRef(s.id), effState + ":" + s.attention);
		}
		for (t in watch.mirror.terminalList())
			link.lastStates.set(SessionLineage.terminalRef(t.id), t.state + ":" + t.exitCode + ":" + t.attention);
	}

	function recordEvent(ev:DispatchEvent):Void {
		events.push(ev);
		if (events.length > EVENT_RING_LIMIT) events.shift();
		publishEvent("exosuit.dispatch.event", {
			seq: ev.seq,
			workspace: ev.workspace,
			ref: ev.ref,
			mode: ev.mode,
			state: ev.state,
			name: ev.name,
			parentRef: ev.parentRef,
			attention: ev.attention,
			exitCode: ev.exitCode,
			timestamp: ev.timestamp
		}, null);
	}

	function diffCatalogEvents(link:WorkspaceSession):Void {
		var watch = link.watch;
		if (watch == null) return;
		var mirror = watch.mirror;
		var now = Sys.time();
		var seen:Map<String, Bool> = [];
		for (s in mirror.sessionList()) {
			var ref = SessionLineage.agentRef(s.id);
			seen.set(ref, true);
			var effState = s.attention > 0 ? WorkspaceCatalogProtocol.NEEDS_ATTENTION : s.state;
			var stamp = effState + ":" + s.attention;
			if (link.lastStates.get(ref) != stamp) {
				link.lastStates.set(ref, stamp);
				eventSeq++;
				recordEvent({
					seq: eventSeq,
					workspace: link.workspace,
					ref: ref,
					mode: "chat",
					state: effState,
					name: s.name,
					parentRef: s.parentRef,
					attention: s.attention,
					exitCode: null,
					timestamp: now
				});
			}
		}
		for (t in mirror.terminalList()) {
			var ref = SessionLineage.terminalRef(t.id);
			seen.set(ref, true);
			var stamp = t.state + ":" + t.exitCode + ":" + t.attention;
			if (link.lastStates.get(ref) != stamp) {
				link.lastStates.set(ref, stamp);
				eventSeq++;
				recordEvent({
					seq: eventSeq,
					workspace: link.workspace,
					ref: ref,
					mode: "terminal",
					state: t.state,
					name: t.name,
					parentRef: t.parentRef,
					attention: t.attention,
					exitCode: t.exitCode,
					timestamp: now
				});
			}
		}
		for (ref in [for (k in link.lastStates.keys()) k]) {
			if (!seen.exists(ref)) {
				link.lastStates.remove(ref);
				link.terminalOutputAt.remove(ref);
				eventSeq++;
				var parsed = SessionLineage.parseRef(ref);
				recordEvent({
					seq: eventSeq,
					workspace: link.workspace,
					ref: ref,
					mode: parsed != null && parsed.kind == "terminal" ? "terminal" : "chat",
					state: "removed",
					name: "",
					parentRef: null,
					attention: 0,
					exitCode: null,
					timestamp: now
				});
			}
		}
		pollWaiters(now);
	}

	function onAgentChanged(link:WorkspaceSession, agentId:String):Void {
		var conn = link.connection;
		if (conn == null || !conn.isOpen()) return;
		if (link.agentReadInFlight.exists(agentId)) {
			link.agentReadDirty.set(agentId, true);
			return;
		}
		link.agentReadInFlight.set(agentId, true);
		link.agentReadDirty.remove(agentId);
		var req:AgentAction = {
			workspace: "workspace",
			instance: link.instance,
			id: agentId,
			action: "read",
			text: "",
			request: null
		};
		function finish():Void {
			link.agentReadInFlight.remove(agentId);
			if (link.agentReadDirty.exists(agentId)) {
				link.agentReadDirty.remove(agentId);
				onAgentChanged(link, agentId);
			}
		}
		RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, req, RPC_TIMEOUT_MS, function(view) {
			var ref = SessionLineage.agentRef(agentId);
			var attention = WorkspaceCatalogProtocol.sessionAttention(view.record, view.requests == null ? 0 : view.requests.length);
			var effState = attention > 0 ? WorkspaceCatalogProtocol.NEEDS_ATTENTION : view.record.state;
			var stamp = effState + ":" + attention;
			if (link.lastStates.get(ref) != stamp) {
				link.lastStates.set(ref, stamp);
				eventSeq++;
				recordEvent({
					seq: eventSeq,
					workspace: link.workspace,
					ref: ref,
					mode: "chat",
					state: effState,
					name: view.record.name,
					parentRef: view.record.parentRef,
					attention: attention,
					exitCode: null,
					timestamp: Sys.time()
				});
			}
			pollWaiters(Sys.time());
			finish();
		}, function(_) {
			finish();
		});
	}

	function onTerminalChanged(link:WorkspaceSession, terminalId:String):Void {
		var ref = SessionLineage.terminalRef(terminalId);
		var now = Sys.time();
		link.terminalOutputAt.set(ref, now);
		pollWaiters(now);
	}

	// ---- RPC: exosuit.dispatch.list ----

	function handleList(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		withWorkspace(params, reply, function(link) {
			var parent = ExohostRecords.stringField(params, "parent");
			var recursive = Reflect.field(params, "recursive") == true;
			if (parent != null && parent != "" && SessionLineage.parseRef(parent) == null) {
				reply.resolve(failPayload(new ControlError("invalid_request", "parent must be a:<id> or t:<id>")));
				return;
			}
			fetchAllRecords(link, function(agents, terminals, groups, err) {
				if (err != null) {
					reply.resolve(failPayload(err));
					return;
				}
				var allItems = buildItemList(agents, terminals, groups);
				var filtered = filterByParent(allItems, parent, recursive);
				reply.resolve(okPayload({
					workspace: link.workspace,
					eventSeq: eventSeq,
					items: filtered
				}));
			});
		});
		return reply;
	}

	// ---- RPC: exosuit.dispatch.spawn ----

	function handleSpawn(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		withWorkspace(params, reply, function(link) {
			var parent = ExohostRecords.stringField(params, "parent");
			if (parent != null && parent == "") parent = null;
			if (!SessionLineage.validRef(parent)) {
				reply.resolve(failPayload(new ControlError("invalid_request", "parent must be a:<id> or t:<id>")));
				return;
			}
			var reqMode = ExohostRecords.stringField(params, "mode");
			if (reqMode != null && reqMode != "chat" && reqMode != "terminal") {
				reply.resolve(failPayload(new ControlError("invalid_request", "mode must be chat or terminal")));
				return;
			}
			var reqProvider = ExohostRecords.stringField(params, "provider");
			var rawResume = ExohostRecords.stringField(params, "resume");
			var reqResume:Null<String> = null;
			if (rawResume != null && StringTools.trim(rawResume) != "") {
				reqResume = workspace.client.SessionIdDetector.normalize(rawResume);
				if (reqResume == null) {
					reply.resolve(failPayload(new ControlError("invalid_request", "resume must be a valid conversation id")));
					return;
				}
				if (reqProvider == null || reqProvider == "") {
					var detected = workspace.client.SessionIdDetector.detect(reqResume);
					if (detected.provider != null) reqProvider = detected.provider;
				}
			}
			var reqPrompt = ExohostRecords.stringField(params, "prompt");
			var reqCommand = ExohostRecords.stringField(params, "command");
			if (reqCommand != null && StringTools.trim(reqCommand) != "") {
				if (reqMode != null && reqMode != "terminal") {
					reply.resolve(failPayload(new ControlError("invalid_request", "command is only supported for terminal mode")));
					return;
				}
				if (reqProvider != null && reqProvider != "" && reqProvider != "shell") {
					reply.resolve(failPayload(new ControlError("invalid_request", "command is only supported for shell terminals; use prompt for agent providers")));
					return;
				}
				if (reqPrompt != null && StringTools.trim(reqPrompt) != "") {
					reply.resolve(failPayload(new ControlError("invalid_request", "specify either command or prompt, not both")));
					return;
				}
				reqMode = "terminal";
				reqProvider = "shell";
				reqPrompt = reqCommand;
			}
			var reqCwd = ExohostRecords.stringField(params, "cwd");
			var reqModel = ExohostRecords.stringField(params, "model");
			var reqEffort = ExohostRecords.stringField(params, "effort");
			var reqPerms = ExohostRecords.stringField(params, "permissions");
			var reqName = ExohostRecords.stringField(params, "name");
			var reqGroup = ExohostRecords.stringField(params, "group");
			var notifyParent = Reflect.field(params, "notifyParent") == true;
			var reqCols = ExohostRecords.intField(params, "columns");
			var reqRows = ExohostRecords.intField(params, "rows");

			fetchAllRecords(link, function(agents, terminals, groups, err) {
				if (err != null) {
					reply.resolve(failPayload(err));
					return;
				}
				var archivedSet = archivedRefsOfRecords(agents, terminals, groups);
				var parentAgent:Null<AgentRecord> = null;
				var parentTerminal:Null<TerminalRecord> = null;
				if (parent != null) {
					var parsed = SessionLineage.parseRef(parent);
					if (parsed != null && parsed.kind == "agent") {
						for (a in agents) if (a.id == parsed.id) { parentAgent = a; break; }
					} else if (parsed != null && parsed.kind == "terminal") {
						for (t in terminals) if (t.id == parsed.id) { parentTerminal = t; break; }
					}
					if (archivedSet.exists(parent)) {
						reply.resolve(failPayload(new ControlError(WorkspaceErrorCodes.PARENT_ARCHIVED, "Parent session is archived; unarchive it first")));
						return;
					}
				}
				// Default mode: match parent's mode when parent exists, else "chat" (or "terminal" if provider == "shell").
				var mode:String = reqMode != null ? reqMode
					: reqProvider == "shell" ? "terminal"
					: parentTerminal != null ? "terminal"
					: "chat";
				var group:String = reqGroup != null && reqGroup != "" ? reqGroup
					: parentAgent != null ? parentAgent.group
					: parentTerminal != null ? parentTerminal.group
					: WorkspaceProtocol.ROOT_GROUP;
				var directory:Null<String> = reqCwd != null && reqCwd != "" ? reqCwd
					: parentAgent != null ? parentAgent.cwd
					: parentTerminal != null ? parentTerminal.cwd
					: null;
				var parentPerm:Null<String> = parentAgent != null ? DispatchPermissions.ofAgentRecord(parentAgent)
					: parentTerminal != null ? parentTerminal.permissionMode
					: null;
				var explicitPerm = reqPerms != null && StringTools.trim(reqPerms) != "";
				var inheritedPerm:String = explicitPerm
					? DispatchPermissions.canonical(reqPerms)
					: (parentPerm != null && StringTools.trim(parentPerm) != "" ? parentPerm : DispatchPermissions.DEFAULT_TIER);
				var childId = nextChildId();
				var conn = link.connection;
				if (conn == null || !conn.isOpen()) {
					reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
					return;
				}

				if (mode == "chat") {
					var provider:String = reqProvider != null && reqProvider != "" && reqProvider != "shell" ? reqProvider
						: parentAgent != null && parentAgent.provider != null ? parentAgent.provider
						: parentTerminal != null && parentTerminal.agentProvider != null ? parentTerminal.agentProvider
						: "codex";
					var mappedPerm = DispatchPermissions.forChatProvider(provider, inheritedPerm);
					var childName = reqName != null && StringTools.trim(reqName) != "" ? StringTools.trim(reqName) : defaultChildName(provider, false);
					var createReq:AgentCreate = {
						workspace: "workspace",
						instance: link.instance,
						id: childId,
						group: group,
						name: childName,
						thread: reqResume,
						defaultModel: reqModel,
						defaultEffort: reqEffort,
						permissionProfile: mappedPerm,
						provider: provider,
						directory: directory,
						parentRef: parent,
						notifyParent: notifyParent ? true : null
					};
					RpcCalls.call(conn, WorkspaceAgentProtocol.CREATE, createReq, RPC_TIMEOUT_MS, function(created) {
						ensureAgentWatch(link, created.id);
						if (reqPrompt != null && StringTools.trim(reqPrompt) != "") {
							queueInitialPrompt(link, created.id, reqPrompt, function(sent, promptErr) {
								reply.resolve(okPayload({
									ref: SessionLineage.agentRef(created.id),
									id: created.id,
									mode: "chat",
									provider: created.provider == null ? provider : created.provider,
									name: created.name,
									group: created.group,
									cwd: created.cwd,
									state: created.state,
									parentRef: created.parentRef,
									permissions: DispatchPermissions.ofAgentRecord(created),
									workspace: link.workspace,
									promptSent: sent,
									promptError: promptErr,
									eventSeq: eventSeq
								}));
							});
						} else {
							reply.resolve(okPayload({
								ref: SessionLineage.agentRef(created.id),
								id: created.id,
								mode: "chat",
								provider: created.provider == null ? provider : created.provider,
								name: created.name,
								group: created.group,
								cwd: created.cwd,
								state: created.state,
								parentRef: created.parentRef,
								permissions: DispatchPermissions.ofAgentRecord(created),
								workspace: link.workspace,
								promptSent: false,
								eventSeq: eventSeq
							}));
						}
					}, function(rpcErr) {
						reply.resolve(failPayload(fromRpcError(rpcErr)));
					});
				} else {
					var termProvider:Null<String> = reqProvider == "shell" ? null
						: reqProvider != null && reqProvider != "" ? reqProvider
						: parentTerminal != null ? parentTerminal.agentProvider
						: parentAgent != null ? parentAgent.provider
						: null;
					if (reqResume != null && termProvider == null) {
						reply.resolve(failPayload(new ControlError("invalid_request", "provider could not be auto-detected for resume; specify --provider")));
						return;
					}
					var termPerm:Null<String> = termProvider != null || explicitPerm ? inheritedPerm : null;
					var openReq:TerminalOpen = {
						workspace: "workspace",
						instance: link.instance,
						id: childId,
						create: true,
						columns: reqCols != null && reqCols >= 20 ? reqCols : 120,
						rows: reqRows != null && reqRows >= 8 ? reqRows : 36,
						group: group,
						directory: directory,
						watch: true,
						agentProvider: termProvider,
						agentSession: reqResume,
						parentRef: parent,
						name: reqName != null && StringTools.trim(reqName) != "" ? StringTools.trim(reqName) : null,
						permissionMode: termPerm,
						model: reqModel != null && StringTools.trim(reqModel) != "" ? StringTools.trim(reqModel) : null,
						effort: reqEffort != null && StringTools.trim(reqEffort) != "" ? StringTools.trim(reqEffort) : null,
						notifyParent: notifyParent ? true : null,
						noControl: true
					};
					RpcCalls.call(conn, WorkspaceTerminalProtocol.OPEN, openReq, RPC_TIMEOUT_MS, function(info) {
						link.watchedTerminals.set(info.id, true);
						link.terminalOutputAt.set(SessionLineage.terminalRef(info.id), Sys.time());
						if (reqPrompt != null && reqPrompt != "") {
							var text = StringTools.endsWith(reqPrompt, "\r") || StringTools.endsWith(reqPrompt, "\n") ? reqPrompt : reqPrompt + "\r";
							var inputReq:TerminalInput = {
								workspace: "workspace",
								instance: link.instance,
								id: info.id,
								sequence: 1,
								data: Bytes.ofString(text),
								dispatch: true
							};
							RpcCalls.call(conn, WorkspaceTerminalProtocol.INPUT, inputReq, RPC_TIMEOUT_MS, function(_) {
								reply.resolve(okPayload(terminalSpawnResult(link.workspace, info, group, termProvider, termPerm, true, null)));
							}, function(inputErr) {
								reply.resolve(okPayload(terminalSpawnResult(link.workspace, info, group, termProvider, termPerm, false, fromRpcError(inputErr).message)));
							});
						} else {
							reply.resolve(okPayload(terminalSpawnResult(link.workspace, info, group, termProvider, termPerm, false, null)));
						}
					}, function(rpcErr) {
						reply.resolve(failPayload(fromRpcError(rpcErr)));
					});
				}
			});
		});
		return reply;
	}

	function terminalSpawnResult(workspace:String, info:TerminalInfo, group:String, provider:Null<String>, permissions:Null<String>, promptSent:Bool, promptError:Null<String>):TerminalSpawnResult {
		var result:TerminalSpawnResult = {
			ref: SessionLineage.terminalRef(info.id),
			id: info.id,
			mode: "terminal",
			provider: provider == null ? "shell" : provider,
			name: info.name,
			group: group,
			cwd: info.cwd,
			state: info.state,
			parentRef: info.parentRef,
			permissions: permissions,
			workspace: workspace,
			promptSent: promptSent,
			eventSeq: eventSeq
		};
		if (promptError != null) result.promptError = promptError;
		return result;
	}

	// ---- RPC: exosuit.dispatch.send ----

	function handleSend(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		var target = ExohostRecords.stringField(params, "target");
		var text = ExohostRecords.stringField(params, "text");
		var mode = ExohostRecords.stringField(params, "mode");
		var submit = Reflect.field(params, "submit") != false;
		var parsed = SessionLineage.parseRef(target);
		if (parsed == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "target must be a:<id> or t:<id>")));
			return reply;
		}
		if (text == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "text is required")));
			return reply;
		}
		withWorkspace(params, reply, function(link) {
			var conn = link.connection;
			if (conn == null || !conn.isOpen()) {
				reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
				return;
			}
			if (parsed.kind == "agent") {
				var actionName = switch (mode == null ? "prompt" : mode) {
					case "steer": "steer";
					case "queue": "queue";
					default: "prompt";
				};
				var req:AgentAction = {
					workspace: "workspace",
					instance: link.instance,
					id: parsed.id,
					action: actionName,
					text: text,
					request: null
				};
				RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, req, RPC_TIMEOUT_MS, function(view) {
					ensureAgentWatch(link, parsed.id);
					reply.resolve(okPayload({
						ref: target,
						mode: "chat",
						action: actionName,
						state: view.record.state,
						workspace: link.workspace,
						eventSeq: eventSeq
					}));
				}, function(rpcErr) {
					reply.resolve(failPayload(fromRpcError(rpcErr)));
				});
			} else {
				var needsDelayedEnter = submit && text.length > 0 && !StringTools.endsWith(text, "\r") && !StringTools.endsWith(text, "\n");
				var payload = needsDelayedEnter ? text
					: (submit && !StringTools.endsWith(text, "\r") && !StringTools.endsWith(text, "\n") ? text + "\r" : text);
				var req:TerminalInput = {
					workspace: "workspace",
					instance: link.instance,
					id: parsed.id,
					sequence: 1,
					data: Bytes.ofString(payload),
					dispatch: true
				};
				RpcCalls.call(conn, WorkspaceTerminalProtocol.INPUT, req, RPC_TIMEOUT_MS, function(info) {
					ensureTerminalWatch(link, parsed.id);
					link.terminalOutputAt.set(SessionLineage.terminalRef(parsed.id), Sys.time());
					if (needsDelayedEnter) {
						pendingSubmits.push({
							workspace: link.workspace,
							terminalId: parsed.id,
							target: target,
							textBytes: payload.length,
							sendAt: Sys.time() + TERMINAL_SUBMIT_DELAY_SEC,
							inFlight: false,
							reply: reply
						});
					} else {
						reply.resolve(okPayload({
							ref: target,
							mode: "terminal",
							sent: payload.length,
							state: info.state,
							workspace: link.workspace,
							eventSeq: eventSeq
						}));
					}
				}, function(rpcErr) {
					reply.resolve(failPayload(fromRpcError(rpcErr)));
				});
			}
		});
		return reply;
	}

	// ---- RPC: exosuit.dispatch.read ----

	function handleRead(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		var target = ExohostRecords.stringField(params, "target");
		var limit = ExohostRecords.intField(params, "limit");
		var after = ExohostRecords.stringField(params, "after");
		var includeScrollback = Reflect.field(params, "includeScrollback") != false;
		var parsed = SessionLineage.parseRef(target);
		if (parsed == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "target must be a:<id> or t:<id>")));
			return reply;
		}
		withWorkspace(params, reply, function(link) {
			var conn = link.connection;
			if (conn == null || !conn.isOpen()) {
				reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
				return;
			}
			if (parsed.kind == "agent") {
				readChat(link, parsed.id, limit, after, reply);
			} else {
				readTerminal(link, parsed.id, limit, includeScrollback, reply);
			}
		});
		return reply;
	}

	function readChat(link:WorkspaceSession, agentId:String, limit:Null<Int>, after:Null<String>, reply:DeferredReply):Void {
		var conn = link.connection;
		if (conn == null || !conn.isOpen()) {
			reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
			return;
		}
		var req:AgentAction = {
			workspace: "workspace",
			instance: link.instance,
			id: agentId,
			action: "read",
			text: "",
			request: null,
			after: after
		};
		RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, req, RPC_TIMEOUT_MS, function(view) {
			var rawItems = view.items == null ? [] : view.items.copy();
			if (limit != null && limit > 0 && rawItems.length > limit) {
				rawItems = rawItems.slice(rawItems.length - limit);
			}
			// Dereference truncated items via MESSAGE_CONTENT so callers get full text.
			var resolvedTexts = new Map<Int, String>();
			var toFetch:Array<{idx:Int, item:AgentActivityItem}> = [];
			if (view.supportsMessageContent == true) {
				for (i in 0...rawItems.length) {
					var it = rawItems[i];
					if (it.truncated && it.contentToken != null && it.contentToken != "")
						toFetch.push({idx: i, item: it});
				}
			}
			function finish():Void {
				var outItems:Array<DispatchReadItem> = [];
				for (i in 0...rawItems.length) {
					var it = rawItems[i];
					var full = resolvedTexts.get(i);
					outItems.push({
						id: it.id,
						turn: it.turn,
						kind: it.kind,
						title: it.title,
						text: full != null ? full : it.text,
						detail: it.detail,
						state: it.state,
						truncated: full != null ? false : it.truncated
					});
				}
				var approvals:Array<DispatchApprovalItem> = [];
				if (view.requests != null)
					for (r in view.requests)
						approvals.push({
							id: r.id,
							method: r.method,
							detail: r.detail,
							reviewable: r.reviewable,
							inputKind: r.inputKind,
							options: r.options
						});
				reply.resolve(okPayload({
					ref: SessionLineage.agentRef(agentId),
					id: agentId,
					mode: "chat",
					workspace: link.workspace,
					name: view.record.name,
					provider: view.record.provider == null ? "codex" : view.record.provider,
					state: view.record.state,
					parentRef: view.record.parentRef,
					items: outItems,
					itemsNext: view.itemsNext,
					pendingApprovals: approvals,
					error: view.error,
					eventSeq: eventSeq
				}));
			}
			if (toFetch.length == 0) {
				finish();
				return;
			}
			var pos = 0;
			function fetchNext():Void {
				if (pos >= toFetch.length) {
					finish();
					return;
				}
				var entry = toFetch[pos++];
				fetchFullContent(link, agentId, entry.item, function(text) {
					if (text != null) resolvedTexts.set(entry.idx, text);
					fetchNext();
				});
			}
			fetchNext();
		}, function(rpcErr) {
			reply.resolve(failPayload(fromRpcError(rpcErr)));
		});
	}

	function fetchFullContent(link:WorkspaceSession, agentId:String, item:AgentActivityItem, done:Null<String> -> Void):Void {
		var conn = link.connection;
		var token = item.contentToken;
		if (conn == null || !conn.isOpen() || token == null) {
			done(null);
			return;
		}
		var chunks:Array<Bytes> = [];
		var totalBytes = 0;
		function step(offset:Int):Void {
			var q:AgentContentQuery = {
				workspace: "workspace",
				instance: link.instance,
				session: agentId,
				turn: item.turn,
				item: item.id,
				token: token,
				offset: offset
			};
			RpcCalls.call(conn, WorkspaceAgentProtocol.MESSAGE_CONTENT, q, RPC_TIMEOUT_MS, function(chunk) {
				if (chunk.bytes != null && chunk.bytes.length > 0) {
					chunks.push(chunk.bytes);
					totalBytes += chunk.bytes.length;
				}
				var nextOffset = chunk.offset + (chunk.bytes == null ? 0 : chunk.bytes.length);
				if (nextOffset < chunk.total && chunk.bytes != null && chunk.bytes.length > 0 && totalBytes < 512 * 1024) {
					step(nextOffset);
				} else {
					var merged = Bytes.alloc(totalBytes);
					var writeAt = 0;
					for (part in chunks) {
						merged.blit(writeAt, part, 0, part.length);
						writeAt += part.length;
					}
					done(merged.toString());
				}
			}, function(_) done(null));
		}
		step(0);
	}

	function readTerminal(link:WorkspaceSession, terminalId:String, limit:Null<Int>, includeScrollback:Bool, reply:DeferredReply):Void {
		var conn = link.connection;
		if (conn == null || !conn.isOpen()) {
			reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
			return;
		}
		var parts:Array<Bytes> = [];
		var totalLen = 0;
		var historyBytes = 0;
		var terminalInfo:Null<TerminalInfo> = null;
		function finish():Void {
			var merged = Bytes.alloc(totalLen);
			var at = 0;
			for (p in parts) {
				merged.blit(at, p, 0, p.length);
				at += p.length;
			}
			var decoded = TerminalSnapshotDecoder.decodeSnapshotPayload(merged, historyBytes);
			var scrollback = decoded.scrollback;
			var screenLines = decoded.screen != null ? decoded.screen.lines : [];
			// Trim trailing empty screen lines for concise output.
			var visible = screenLines.copy();
			while (visible.length > 0 && visible[visible.length - 1] == "") visible.pop();
			var combined = includeScrollback ? scrollback.concat(visible) : visible;
			if (limit != null && limit > 0 && combined.length > limit) {
				combined = combined.slice(combined.length - limit);
			}
			var info = terminalInfo;
			reply.resolve(okPayload({
				ref: SessionLineage.terminalRef(terminalId),
				id: terminalId,
				mode: "terminal",
				workspace: link.workspace,
				name: info != null ? info.name : null,
				provider: info != null && info.agentProvider != null ? info.agentProvider : "shell",
				state: info != null ? info.state : "unknown",
				exitCode: info != null ? info.exitCode : 0,
				parentRef: info != null ? info.parentRef : null,
				columns: decoded.screen != null ? decoded.screen.columns : (info != null ? info.columns : 0),
				rows: decoded.screen != null ? decoded.screen.rows : (info != null ? info.rows : 0),
				lines: visible,
				scrollback: includeScrollback ? scrollback : [],
				text: combined.join("\n"),
				eventSeq: eventSeq
			}));
		}
		function fetchPage(token:Int, offset:Int):Void {
			var q:TerminalSnapshotQuery = {
				workspace: "workspace",
				instance: link.instance,
				id: terminalId,
				token: token,
				offset: offset,
				history: token == 0 ? includeScrollback : null,
				historyLimit: token == 0 && includeScrollback ? 262144 : null
			};
			RpcCalls.call(conn, WorkspaceTerminalProtocol.SNAPSHOT, q, RPC_TIMEOUT_MS, function(snap) {
				terminalInfo = snap.terminal;
				if (token == 0 && snap.history != null) historyBytes = snap.history;
				if (snap.data != null && snap.data.length > 0) {
					parts.push(snap.data);
					totalLen += snap.data.length;
				}
				var nextOffset = (snap.offset == null ? 0 : snap.offset) + (snap.data == null ? 0 : snap.data.length);
				if (snap.total != null && nextOffset < snap.total && snap.token != null && snap.token > 0 && snap.data != null && snap.data.length > 0) {
					fetchPage(snap.token, nextOffset);
				} else {
					finish();
				}
			}, function(rpcErr) {
				reply.resolve(failPayload(fromRpcError(rpcErr)));
			});
		}
		fetchPage(0, 0);
	}

	// ---- RPC: exosuit.dispatch.approve ----

	function handleApprove(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		var target = ExohostRecords.stringField(params, "target");
		var requestId = ExohostRecords.stringField(params, "requestId");
		var decision = ExohostRecords.stringField(params, "decision");
		var text = ExohostRecords.stringField(params, "text");
		var parsed = SessionLineage.parseRef(target);
		if (parsed == null || parsed.kind != "agent") {
			reply.resolve(failPayload(new ControlError("invalid_request", "approve requires a Chat agent target (a:<id>)")));
			return reply;
		}
		var actionName = switch (decision == null ? "approve" : decision.toLowerCase()) {
			case "approve", "allow", "accept": "approve";
			case "deny", "decline", "reject": "decline";
			case "answer": "answer";
			default: null;
		};
		if (actionName == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "decision must be approve, deny, or answer")));
			return reply;
		}
		withWorkspace(params, reply, function(link) {
			var conn = link.connection;
			if (conn == null || !conn.isOpen()) {
				reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
				return;
			}
			function sendDecision(reqId:String):Void {
				var act:AgentAction = {
					workspace: "workspace",
					instance: link.instance,
					id: parsed.id,
					action: actionName,
					text: text == null ? "" : text,
					request: reqId
				};
				RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, act, RPC_TIMEOUT_MS, function(view) {
					reply.resolve(okPayload({
						ref: target,
						requestId: reqId,
						decision: decision == null ? "approve" : decision,
						state: view.record.state,
						remainingApprovals: view.requests == null ? 0 : view.requests.length,
						workspace: link.workspace,
						eventSeq: eventSeq
					}));
				}, function(rpcErr) {
					reply.resolve(failPayload(fromRpcError(rpcErr)));
				});
			}
			if (requestId != null && requestId != "") {
				sendDecision(requestId);
				return;
			}
			// Pick the oldest pending approval request automatically.
			var readReq:AgentAction = {
				workspace: "workspace",
				instance: link.instance,
				id: parsed.id,
				action: "read",
				text: "",
				request: null
			};
			RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, readReq, RPC_TIMEOUT_MS, function(view) {
				if (view.requests == null || view.requests.length == 0) {
					reply.resolve(failPayload(new ControlError("not_found", "no pending approval requests on " + target)));
					return;
				}
				sendDecision(view.requests[0].id);
			}, function(rpcErr) {
				reply.resolve(failPayload(fromRpcError(rpcErr)));
			});
		});
		return reply;
	}

	// ---- RPC: exosuit.dispatch.stop ----

	function handleStop(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		var target = ExohostRecords.stringField(params, "target");
		var cascade = Reflect.field(params, "cascade") != false;
		var deleteAfter = Reflect.field(params, "delete") == true;
		var parsed = SessionLineage.parseRef(target);
		if (parsed == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "target must be a:<id> or t:<id>")));
			return reply;
		}
		withWorkspace(params, reply, function(link) {
			fetchAllRecords(link, function(agents, terminals, _, err) {
				if (err != null) {
					reply.resolve(failPayload(err));
					return;
				}
				var order:Array<String> = [];
				if (cascade) {
					var childrenMap:Map<String, Array<String>> = [];
					function add(p:Null<String>, c:String):Void {
						if (p == null) return;
						var l = childrenMap.get(p);
						if (l == null) { l = []; childrenMap.set(p, l); }
						l.push(c);
					}
					for (a in agents) add(a.parentRef, SessionLineage.agentRef(a.id));
					for (t in terminals) add(t.parentRef, SessionLineage.terminalRef(t.id));
					order = SessionLineage.descendantsBottomUp(target, function(ref) return childrenMap.exists(ref) ? childrenMap.get(ref) : []);
				}
				order.push(target);
				var termMap = new Map<String, TerminalRecord>();
				for (t in terminals) termMap.set(t.id, t);
				var stopped:Array<String> = [];
				var deleted:Array<String> = [];
				var errors:Array<DispatchStopError> = [];
				var idx = 0;
				function step():Void {
					if (idx >= order.length) {
						reply.resolve(okPayload({
							target: target,
							cascade: cascade,
							stopped: stopped,
							deleted: deleted,
							errors: errors,
							workspace: link.workspace,
							eventSeq: eventSeq
						}));
						return;
					}
					var ref = order[idx++];
					var p = SessionLineage.parseRef(ref);
					var conn = link.connection;
					if (p == null || conn == null || !conn.isOpen()) {
						step();
						return;
					}
					if (p.kind == "terminal") {
						var rec = termMap.get(p.id);
						if (deleteAfter && rec != null) {
							var forgetReq:TerminalForget = {
								workspace: "workspace",
								instance: link.instance,
								id: p.id,
								resourceInstance: rec.instance,
								expectedRevision: rec.revision,
								terminate: true
							};
							RpcCalls.call(conn, WorkspaceTerminalProtocol.FORGET, forgetReq, RPC_TIMEOUT_MS, function(_) {
								stopped.push(ref);
								deleted.push(ref);
								step();
							}, function(e) {
								errors.push({ref: ref, error: fromRpcError(e).message});
								step();
							});
						} else {
							var termReq:TerminalTerminate = {workspace: "workspace", instance: link.instance, id: p.id, dispatch: true};
							RpcCalls.call(conn, WorkspaceTerminalProtocol.TERMINATE, termReq, RPC_TIMEOUT_MS, function(_) {
								stopped.push(ref);
								step();
							}, function(e) {
								if (rec != null && rec.state != "running") {
									stopped.push(ref);
								} else {
									errors.push({ref: ref, error: fromRpcError(e).message});
								}
								step();
							});
						}
					} else {
						var stopReq:AgentAction = {
							workspace: "workspace",
							instance: link.instance,
							id: p.id,
							action: "stop",
							text: "",
							request: null
						};
						RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, stopReq, RPC_TIMEOUT_MS, function(_) {
							stopped.push(ref);
							if (deleteAfter) {
								queueAgentDelete(link, p.id, function(ok, delErr) {
									if (ok) deleted.push(ref);
									else errors.push({ref: ref, error: delErr != null ? delErr : "delete failed"});
									step();
								});
							} else {
								step();
							}
						}, function(_) {
							// An idle/disconnected agent rejects `stop`; still allow `delete` if requested.
							if (deleteAfter) {
								queueAgentDelete(link, p.id, function(ok, delErr) {
									if (ok) {
										stopped.push(ref);
										deleted.push(ref);
									} else {
										errors.push({ref: ref, error: delErr != null ? delErr : "delete failed"});
									}
									step();
								});
							} else {
								stopped.push(ref);
								step();
							}
						});
					}
				}
				step();
			});
		});
		return reply;
	}

	// ---- RPC: exosuit.dispatch.archive ----

	static function checkUnarchiveAllowed(parentRef:Null<String>, group:String, archivedSet:Map<String, Bool>, groups:Array<WorkspaceGroup>):Null<ControlError> {
		if (parentRef != null && archivedSet.exists(parentRef))
			return new ControlError(WorkspaceErrorCodes.PARENT_ARCHIVED, "Parent session is archived; unarchive it first");
		if (WorkspaceArchive.isGroupArchived(group, groups))
			return new ControlError("invalid_request", "Group is archived; unarchive the group first");
		return null;
	}

	function handleArchive(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		var target = ExohostRecords.stringField(params, "target");
		var archived = Reflect.field(params, "archived") != false;
		var parsed = SessionLineage.parseRef(target);
		if (parsed == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "target must be a:<id> or t:<id>")));
			return reply;
		}
		withWorkspace(params, reply, function(link) {
			fetchAllRecords(link, function(agents, terminals, groups, err) {
				if (err != null) {
					reply.resolve(failPayload(err));
					return;
				}
				var conn = link.connection;
				if (conn == null || !conn.isOpen()) {
					reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
					return;
				}
				var archivedSet = archivedRefsOfRecords(agents, terminals, groups);
				if (parsed.kind == "terminal") {
					var rec:Null<TerminalRecord> = null;
					for (t in terminals) if (t.id == parsed.id) { rec = t; break; }
					if (rec == null) {
						reply.resolve(failPayload(new ControlError("not_found", "terminal not found: " + target)));
						return;
					}
					if (!archived) {
						var guardErr = checkUnarchiveAllowed(rec.parentRef, rec.group, archivedSet, groups);
						if (guardErr != null) { reply.resolve(failPayload(guardErr)); return; }
					}
					var renameReq:TerminalRename = {
						workspace: "workspace",
						instance: link.instance,
						id: parsed.id,
						name: rec.name,
						group: rec.group,
						expectedRevision: rec.revision,
						archived: archived
					};
					RpcCalls.call(conn, WorkspaceTerminalProtocol.RENAME, renameReq, RPC_TIMEOUT_MS, function(updated) {
						reply.resolve(okPayload({
							ref: target,
							id: updated.id,
							mode: "terminal",
							name: updated.name,
							archived: updated.archived == true,
							state: updated.state,
							workspace: link.workspace,
							eventSeq: eventSeq
						}));
					}, function(rpcErr) {
						reply.resolve(failPayload(fromRpcError(rpcErr)));
					});
				} else {
					var rec:Null<AgentRecord> = null;
					for (a in agents) if (a.id == parsed.id) { rec = a; break; }
					if (rec == null) {
						reply.resolve(failPayload(new ControlError("not_found", "agent session not found: " + target)));
						return;
					}
					if (!archived) {
						var guardErr = checkUnarchiveAllowed(rec.parentRef, rec.group, archivedSet, groups);
						if (guardErr != null) { reply.resolve(failPayload(guardErr)); return; }
					}
					var actionReq:AgentAction = {
						workspace: "workspace",
						instance: link.instance,
						id: parsed.id,
						action: archived ? "archive" : "unarchive",
						text: "",
						request: null
					};
					RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, actionReq, RPC_TIMEOUT_MS, function(view) {
						var updated = view != null && view.record != null ? view.record : rec;
						reply.resolve(okPayload({
							ref: target,
							id: updated.id,
							mode: "chat",
							name: updated.name,
							archived: updated.archived == true,
							state: updated.state,
							workspace: link.workspace,
							eventSeq: eventSeq
						}));
					}, function(rpcErr) {
						reply.resolve(failPayload(fromRpcError(rpcErr)));
					});
				}
			});
		});
		return reply;
	}

	// ---- RPC: exosuit.dispatch.rename ----

	function handleRename(params:Dynamic):DeferredReply {
		var reply = new DeferredReply();
		var target = ExohostRecords.stringField(params, "target");
		var rawName = ExohostRecords.stringField(params, "name");
		var parsed = SessionLineage.parseRef(target);
		if (parsed == null) {
			reply.resolve(failPayload(new ControlError("invalid_request", "target must be a:<id> or t:<id>")));
			return reply;
		}
		var name:Null<String> = null;
		if (parsed.kind == "terminal") {
			if (!WorkspaceTerminalProtocol.validName(rawName)) {
				reply.resolve(failPayload(new ControlError("invalid_request", "terminal name must be 1..128 characters without control whitespace")));
				return reply;
			}
			name = StringTools.trim(rawName);
		} else {
			name = AgentNames.normalize(rawName);
			if (name == null) {
				reply.resolve(failPayload(new ControlError("invalid_request", "session name must be 1..256 characters without control characters")));
				return reply;
			}
		}
		withWorkspace(params, reply, function(link) {
			var conn = link.connection;
			if (conn == null || !conn.isOpen()) {
				reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
				return;
			}
			if (parsed.kind == "terminal") {
				function findTerminal(after:Null<String>):Void {
					var q:TerminalCatalogQuery = {workspace: "workspace", instance: link.instance, after: after};
					RpcCalls.call(conn, WorkspaceTerminalProtocol.LIST, q, RPC_TIMEOUT_MS, function(cat) {
						var found:Null<TerminalRecord> = null;
						for (r in cat.terminals) {
							if (r.id == parsed.id) {
								found = r;
								break;
							}
						}
						if (found != null) {
							if (found.name == name) {
								reply.resolve(okPayload({
									ref: target,
									id: found.id,
									mode: "terminal",
									name: found.name,
									state: found.state,
									workspace: link.workspace,
									eventSeq: eventSeq
								}));
								return;
							}
							var renameReq:TerminalRename = {
								workspace: "workspace",
								instance: link.instance,
								id: found.id,
								name: name,
								group: found.group,
								expectedRevision: found.revision
							};
							RpcCalls.call(conn, WorkspaceTerminalProtocol.RENAME, renameReq, RPC_TIMEOUT_MS, function(updated) {
								reply.resolve(okPayload({
									ref: target,
									id: updated.id,
									mode: "terminal",
									name: updated.name,
									state: updated.state,
									workspace: link.workspace,
									eventSeq: eventSeq
								}));
							}, function(rpcErr) {
								reply.resolve(failPayload(fromRpcError(rpcErr)));
							});
						} else if (cat.next != null) {
							findTerminal(cat.next);
						} else {
							reply.resolve(failPayload(new ControlError("not_found", "no terminal " + parsed.id)));
						}
					}, function(rpcErr) {
						reply.resolve(failPayload(fromRpcError(rpcErr)));
					});
				}
				findTerminal(null);
			} else {
				function findAgent(after:Null<String>):Void {
					var q:AgentQuery = {workspace: "workspace", instance: link.instance, after: after};
					RpcCalls.call(conn, WorkspaceAgentProtocol.LIST, q, RPC_TIMEOUT_MS, function(cat) {
						var found:Null<AgentRecord> = null;
						for (r in cat.records) {
							if (r.id == parsed.id) {
								found = r;
								break;
							}
						}
						if (found != null) {
							if (found.name == name) {
								reply.resolve(okPayload({
									ref: target,
									id: found.id,
									mode: "chat",
									name: found.name,
									state: found.state,
									workspace: link.workspace,
									eventSeq: eventSeq
								}));
								return;
							}
							var renameReq:AgentAction = {
								workspace: "workspace",
								instance: link.instance,
								id: found.id,
								action: "rename",
								text: name,
								request: found.name
							};
							RpcCalls.call(conn, WorkspaceAgentProtocol.ACTION, renameReq, RPC_TIMEOUT_MS, function(view) {
								reply.resolve(okPayload({
									ref: target,
									id: view.record.id,
									mode: "chat",
									name: view.record.name,
									state: view.record.state,
									workspace: link.workspace,
									eventSeq: eventSeq
								}));
							}, function(rpcErr) {
								reply.resolve(failPayload(fromRpcError(rpcErr)));
							});
						} else if (cat.next != null) {
							findAgent(cat.next);
						} else {
							reply.resolve(failPayload(new ControlError("not_found", "no agent " + parsed.id)));
						}
					}, function(rpcErr) {
						reply.resolve(failPayload(fromRpcError(rpcErr)));
					});
				}
				findAgent(null);
			}
		});
		return reply;
	}

	// ---- RPC: exosuit.dispatch.wait (event-driven, zero polling) ----

	function handleWait(params:Dynamic):DeferredReply {
		var timeoutMs = ExohostRecords.intField(params, "timeoutMs");
		if (timeoutMs == null || timeoutMs <= 0) timeoutMs = DEFAULT_WAIT_MS;
		var reply = new DeferredReply(timeoutMs / 1000.0 + 5.0);
		var parent = ExohostRecords.stringField(params, "parent");
		if (parent != null && parent == "") parent = null;
		if (!SessionLineage.validRef(parent)) {
			reply.resolve(failPayload(new ControlError("invalid_request", "parent must be a:<id> or t:<id>")));
			return reply;
		}
		var targets:Null<Array<String>> = null;
		if (Reflect.hasField(params, "targets") && Reflect.field(params, "targets") != null) {
			var parsedTargets = ExohostRecords.stringArrayField(params, "targets");
			if (parsedTargets == null) {
				reply.resolve(failPayload(new ControlError("invalid_request", "targets must be an array of a:<id> or t:<id>")));
				return reply;
			}
			for (entry in parsedTargets) {
				if (SessionLineage.parseRef(entry) == null) {
					reply.resolve(failPayload(new ControlError("invalid_request", "every wait target must be a:<id> or t:<id>")));
					return reply;
				}
			}
			targets = parsedTargets;
		}
		var until:Array<String> = DEFAULT_UNTIL.copy();
		var parsedUntil = ExohostRecords.stringArrayField(params, "until");
		if (parsedUntil != null && parsedUntil.length > 0) until = parsedUntil;
		var since = ExohostRecords.intField(params, "since");
		var idleAfterMs = ExohostRecords.intField(params, "idleAfterMs");
		var idleAfterSec = (idleAfterMs != null && idleAfterMs > 0 ? idleAfterMs : DEFAULT_IDLE_AFTER_MS) / 1000.0;

		withWorkspace(params, reply, function(link) {
			var now = Sys.time();
			var op:DispatchWaitOp = {
				workspace: link.workspace,
				parent: parent,
				targets: targets,
				until: until,
				since: since,
				idleAfterSec: idleAfterSec,
				deadline: now + timeoutMs / 1000.0,
				startedAt: now,
				reply: reply,
				done: false
			};
			subscribeWaitTargets(link, op);
			if (checkWaiter(link, op, now)) return;
			waiters.push(op);
		});
		return reply;
	}

	function subscribeWaitTargets(link:WorkspaceSession, op:DispatchWaitOp):Void {
		var watch = link.watch;
		if (watch == null) return;
		var mirror = watch.mirror;
		var wantSet = resolveWaitTargetRefs(mirror, op);
		for (ref in wantSet) {
			var parsed = SessionLineage.parseRef(ref);
			if (parsed == null) continue;
			if (parsed.kind == "agent") ensureAgentWatch(link, parsed.id);
			else ensureTerminalWatch(link, parsed.id);
		}
	}

	function resolveWaitTargetRefs(mirror:WorkspaceCatalogMirror, op:DispatchWaitOp):Array<String> {
		if (op.targets != null && op.targets.length > 0) return op.targets;
		var archived = archivedRefsOfMirror(mirror);
		var out:Array<String> = [];
		for (s in mirror.sessionList()) {
			var ref = SessionLineage.agentRef(s.id);
			if (!archived.exists(ref) && (op.parent == null || s.parentRef == op.parent)) out.push(ref);
		}
		for (t in mirror.terminalList()) {
			var ref = SessionLineage.terminalRef(t.id);
			if (!archived.exists(ref) && (op.parent == null || t.parentRef == op.parent)) out.push(ref);
		}
		return out;
	}

	function checkWaiter(link:WorkspaceSession, op:DispatchWaitOp, now:Float):Bool {
		if (op.done) return true;
		var watch = link.watch;
		if (watch == null || !watch.live) return false;
		var mirror = watch.mirror;
		var targetRefs = resolveWaitTargetRefs(mirror, op);
		var targetSet = new Map<String, Bool>();
		for (r in targetRefs) targetSet.set(r, true);

		// 1. Check buffered events strictly newer than `since` (never miss an event emitted between calls!).
		var sinceSeq = op.since;
		if (sinceSeq != null) {
			var matchedEvents:Array<DispatchWaitMatch> = [];
			for (ev in events) {
				if (ev.seq <= sinceSeq || ev.workspace != link.workspace) continue;
				var matchesScope = targetSet.exists(ev.ref) || (op.targets == null && op.parent != null && ev.parentRef == op.parent);
				if (!matchesScope) continue;
				if (op.until.indexOf(ev.state) >= 0) {
					matchedEvents.push({
						seq: ev.seq,
						ref: ev.ref,
						mode: ev.mode,
						state: ev.state,
						name: ev.name,
						parentRef: ev.parentRef,
						attention: ev.attention,
						exitCode: ev.exitCode,
						reason: "event"
					});
				}
			}
			if (matchedEvents.length > 0) {
				op.done = true;
				op.reply.resolve(okPayload({
					timedOut: false,
					workspace: link.workspace,
					eventSeq: eventSeq,
					matched: matchedEvents
				}));
				return true;
			}
		}

		// 2. Check current catalog states (when `since == null`, or terminal output quiescence).
		var matched:Array<DispatchWaitMatch> = [];
		for (s in mirror.sessionList()) {
			var ref = SessionLineage.agentRef(s.id);
			if (!targetSet.exists(ref)) continue;
			var effState = s.attention > 0 ? WorkspaceCatalogProtocol.NEEDS_ATTENTION : s.state;
			if (op.since == null && op.until.indexOf(effState) >= 0) {
				matched.push({
					ref: ref,
					mode: "chat",
					state: effState,
					name: s.name,
					parentRef: s.parentRef,
					attention: s.attention,
					reason: "state"
				});
			}
		}
		for (t in mirror.terminalList()) {
			var ref = SessionLineage.terminalRef(t.id);
			if (!targetSet.exists(ref)) continue;
			if (op.since == null && op.until.indexOf(t.state) >= 0) {
				matched.push({
					ref: ref,
					mode: "terminal",
					state: t.state,
					name: t.name,
					parentRef: t.parentRef,
					exitCode: t.exitCode,
					attention: t.attention,
					reason: "state"
				});
			} else if (t.state == "running" && op.until.indexOf("idle") >= 0) {
				var lastOut = link.terminalOutputAt.get(ref);
				var quietSince = lastOut != null ? lastOut : op.startedAt;
				if (now - quietSince >= op.idleAfterSec) {
					matched.push({
						ref: ref,
						mode: "terminal",
						state: "idle",
						name: t.name,
						parentRef: t.parentRef,
						exitCode: t.exitCode,
						attention: t.attention,
						reason: "quiescent"
					});
				}
			}
		}
		if (matched.length > 0) {
			op.done = true;
			op.reply.resolve(okPayload({
				timedOut: false,
				workspace: link.workspace,
				eventSeq: eventSeq,
				matched: matched
			}));
			return true;
		}
		return false;
	}

	function pollWaiters(now:Float):Void {
		var i = waiters.length;
		while (i-- > 0) {
			var op = waiters[i];
			if (op.done) {
				waiters.splice(i, 1);
				continue;
			}
			var link = links.get(op.workspace);
			if (link != null && checkWaiter(link, op, now)) {
				waiters.splice(i, 1);
				continue;
			}
			if (now >= op.deadline) {
				op.done = true;
				waiters.splice(i, 1);
				op.reply.resolve(okPayload({
					timedOut: true,
					workspace: op.workspace,
					eventSeq: eventSeq,
					matched: []
				}));
			}
		}
	}

	// ---- Helpers ----

	function hasWaitersFor(wsId:String):Bool {
		for (w in waiters) if (w.workspace == wsId) return true;
		return false;
	}

	function hasPromptsFor(wsId:String):Bool {
		for (p in pendingPrompts) if (p.workspace == wsId) return true;
		return false;
	}

	function hasDeletesFor(wsId:String):Bool {
		for (d in pendingDeletes) if (d.workspace == wsId) return true;
		return false;
	}

	function hasSubmitsFor(wsId:String):Bool {
		for (s in pendingSubmits) if (s.workspace == wsId) return true;
		return false;
	}

	function pollPendingSubmits(now:Float):Void {
		var i = pendingSubmits.length;
		while (i-- > 0) {
			var s = pendingSubmits[i];
			if (s.inFlight || now < s.sendAt) continue;
			var link = links.get(s.workspace);
			if (link == null || link.connection == null || !link.connection.isOpen()) {
				pendingSubmits.splice(i, 1);
				s.reply.resolve(failPayload(new ControlError("service_closed", "workspace connection closed")));
				continue;
			}
			s.inFlight = true;
			var enterReq:TerminalInput = {
				workspace: "workspace",
				instance: link.instance,
				id: s.terminalId,
				sequence: 2,
				data: Bytes.ofString("\r"),
				dispatch: true
			};
			RpcCalls.call(link.connection, WorkspaceTerminalProtocol.INPUT, enterReq, RPC_TIMEOUT_MS, function(info) {
				pendingSubmits.remove(s);
				link.terminalOutputAt.set(SessionLineage.terminalRef(s.terminalId), Sys.time());
				s.reply.resolve(okPayload({
					ref: s.target,
					mode: "terminal",
					sent: s.textBytes + 1,
					state: info.state,
					workspace: link.workspace,
					eventSeq: eventSeq
				}));
			}, function(rpcErr) {
				pendingSubmits.remove(s);
				s.reply.resolve(failPayload(fromRpcError(rpcErr)));
			});
		}
	}

	function ensureAgentWatch(link:WorkspaceSession, agentId:String):Void {
		var already = link.watchedAgents.exists(agentId);
		if (already) {
			// Refresh LRU position so active/waited sessions are never evicted.
			link.watchedAgentOrder.remove(agentId);
			link.watchedAgentOrder.push(agentId);
			return;
		}
		link.watchedAgents.set(agentId, true);
		link.watchedAgentOrder.push(agentId);
		while (link.watchedAgentOrder.length > 32) {
			var evicted = link.watchedAgentOrder.shift();
			if (evicted != null) link.watchedAgents.remove(evicted);
		}
		var conn = link.connection;
		if (conn == null || !conn.isOpen()) return;
		var req:AgentWatch = {workspace: "workspace", instance: link.instance, ids: link.watchedAgentOrder.copy()};
		RpcCalls.call(conn, WorkspaceAgentProtocol.WATCH, req, RPC_TIMEOUT_MS, function(_) {}, function(_) {});
	}

	function ensureTerminalWatch(link:WorkspaceSession, terminalId:String):Void {
		if (link.watchedTerminals.exists(terminalId)) return;
		link.watchedTerminals.set(terminalId, true);
		var conn = link.connection;
		if (conn == null || !conn.isOpen()) return;
		var req:TerminalOpen = {
			workspace: "workspace",
			instance: link.instance,
			id: terminalId,
			create: false,
			columns: 80,
			rows: 24,
			watch: true,
			noControl: true
		};
		RpcCalls.call(conn, WorkspaceTerminalProtocol.OPEN, req, RPC_TIMEOUT_MS, function(_) {}, function(_) {});
	}

	function queueAgentDelete(link:WorkspaceSession, agentId:String, done:(Bool, Null<String>) -> Void):Void {
		var now = Sys.time();
		pendingDeletes.push({
			workspace: link.workspace,
			agentId: agentId,
			deadline: now + 4.0,
			nextTryAt: now,
			inFlight: false,
			onDone: done
		});
		pollPendingDeletes(now);
	}

	function pollPendingDeletes(now:Float):Void {
		var i = pendingDeletes.length;
		while (i-- > 0) {
			var d = pendingDeletes[i];
			if (d.inFlight) continue;
			var link = links.get(d.workspace);
			if (link == null || link.connection == null || !link.connection.isOpen()) {
				pendingDeletes.splice(i, 1);
				d.onDone(false, "workspace service disconnected");
				continue;
			}
			if (now >= d.deadline) {
				pendingDeletes.splice(i, 1);
				d.onDone(false, "timed out waiting for stopped session to become deletable");
				continue;
			}
			if (now < d.nextTryAt) continue;
			d.inFlight = true;
			var req:AgentAction = {
				workspace: "workspace",
				instance: link.instance,
				id: d.agentId,
				action: "delete",
				text: "",
				request: null
			};
			RpcCalls.call(link.connection, WorkspaceAgentProtocol.ACTION, req, RPC_TIMEOUT_MS, function(_) {
				pendingDeletes.remove(d);
				d.onDone(true, null);
			}, function(rpcErr) {
				d.inFlight = false;
				var ce = fromRpcError(rpcErr);
				if (ce.code == "unknown_agent") {
					pendingDeletes.remove(d);
					d.onDone(true, null);
				} else if (ce.code == "agent_busy" && Sys.time() < d.deadline) {
					d.nextTryAt = Sys.time() + 0.15;
				} else {
					pendingDeletes.remove(d);
					d.onDone(false, ce.message);
				}
			});
		}
	}

	function queueInitialPrompt(link:WorkspaceSession, agentId:String, text:String, done:(Bool, Null<String>) -> Void):Void {
		var now = Sys.time();
		pendingPrompts.push({
			workspace: link.workspace,
			agentId: agentId,
			text: text,
			deadline: now + 8.0,
			nextTryAt: now,
			inFlight: false,
			onDone: done
		});
		pollPendingPrompts(now);
	}

	function pollPendingPrompts(now:Float):Void {
		var i = pendingPrompts.length;
		while (i-- > 0) {
			var p = pendingPrompts[i];
			if (p.inFlight) continue;
			var link = links.get(p.workspace);
			if (link == null || link.connection == null || !link.connection.isOpen()) {
				pendingPrompts.splice(i, 1);
				p.onDone(false, "workspace service disconnected");
				continue;
			}
			if (now >= p.deadline) {
				pendingPrompts.splice(i, 1);
				p.onDone(false, "timed out waiting for session to become ready for prompt");
				continue;
			}
			if (now < p.nextTryAt) continue;
			p.inFlight = true;
			var req:AgentAction = {
				workspace: "workspace",
				instance: link.instance,
				id: p.agentId,
				action: "prompt",
				text: p.text,
				request: null
			};
			RpcCalls.call(link.connection, WorkspaceAgentProtocol.ACTION, req, RPC_TIMEOUT_MS, function(_) {
				pendingPrompts.remove(p);
				p.onDone(true, null);
			}, function(rpcErr) {
				p.inFlight = false;
				var ce = fromRpcError(rpcErr);
				// Retry briefly if the newly created provider process is still initializing.
				if ((ce.code == "agent_disconnected" || ce.code == "provider_starting" || ce.code == "agent_busy") && Sys.time() < p.deadline) {
					p.nextTryAt = Sys.time() + 0.15;
				} else {
					pendingPrompts.remove(p);
					p.onDone(false, ce.message);
				}
			});
		}
	}

	function fetchAllRecords(link:WorkspaceSession, done:(Array<AgentRecord>, Array<TerminalRecord>, Array<WorkspaceGroup>, Null<ControlError>) -> Void):Void {
		var conn = link.connection;
		if (conn == null || !conn.isOpen()) {
			done([], [], [], new ControlError("service_closed", "workspace connection closed"));
			return;
		}
		var agents:Array<AgentRecord> = [];
		var terminals:Array<TerminalRecord> = [];
		var groups:Array<WorkspaceGroup> = [];
		var groupsLoaded = false;
		function loadTerminals(after:Null<String>):Void {
			var q:TerminalCatalogQuery = {workspace: "workspace", instance: link.instance, after: after};
			RpcCalls.call(conn, WorkspaceTerminalProtocol.LIST, q, RPC_TIMEOUT_MS, function(cat) {
				if (!groupsLoaded) {
					groupsLoaded = true;
					for (g in cat.groups) groups.push(g);
				}
				for (r in cat.terminals) terminals.push(r);
				if (cat.next != null) loadTerminals(cat.next);
				else done(agents, terminals, groups, null);
			}, function(rpcErr) {
				done([], [], [], fromRpcError(rpcErr));
			});
		}
		function loadAgents(after:Null<String>):Void {
			var q:AgentQuery = {workspace: "workspace", instance: link.instance, after: after};
			RpcCalls.call(conn, WorkspaceAgentProtocol.LIST, q, RPC_TIMEOUT_MS, function(cat) {
				for (r in cat.records) agents.push(r);
				if (cat.next != null) loadAgents(cat.next);
				else loadTerminals(null);
			}, function(rpcErr) {
				done([], [], [], fromRpcError(rpcErr));
			});
		}
		loadAgents(null);
	}

	static function archivedRefsOfRecords(agents:Array<AgentRecord>, terminals:Array<TerminalRecord>, groups:Array<WorkspaceGroup>):Map<String, Bool> {
		var groupMap = GroupFolders.byId(groups);
		var direct:Map<String, Bool> = [];
		var parentOf:Map<String, String> = [];
		for (a in agents) {
			var ref = SessionLineage.agentRef(a.id);
			if (WorkspaceArchive.isItemArchivedInMap(a.archived, a.group, groupMap)) direct.set(ref, true);
			if (a.parentRef != null) parentOf.set(ref, a.parentRef);
		}
		for (t in terminals) {
			var ref = SessionLineage.terminalRef(t.id);
			if (WorkspaceArchive.isItemArchivedInMap(t.archived, t.group, groupMap)) direct.set(ref, true);
			if (t.parentRef != null) parentOf.set(ref, t.parentRef);
		}
		var result:Map<String, Bool> = [];
		var isDirect = function(r:String) return direct.get(r) == true;
		var getParent = function(r:String) return parentOf.get(r);
		for (a in agents) {
			var ref = SessionLineage.agentRef(a.id);
			if (WorkspaceArchive.isRefOrAncestorArchived(ref, isDirect, getParent)) result.set(ref, true);
		}
		for (t in terminals) {
			var ref = SessionLineage.terminalRef(t.id);
			if (WorkspaceArchive.isRefOrAncestorArchived(ref, isDirect, getParent)) result.set(ref, true);
		}
		return result;
	}

	static function archivedRefsOfMirror(mirror:WorkspaceCatalogMirror):Map<String, Bool> {
		var groupMap = GroupFolders.byId(mirror.groupList());
		var direct:Map<String, Bool> = [];
		var parentOf:Map<String, String> = [];
		for (s in mirror.sessionList()) {
			var ref = SessionLineage.agentRef(s.id);
			if (WorkspaceArchive.isItemArchivedInMap(s.archived, s.group, groupMap)) direct.set(ref, true);
			if (s.parentRef != null) parentOf.set(ref, s.parentRef);
		}
		for (t in mirror.terminalList()) {
			var ref = SessionLineage.terminalRef(t.id);
			if (WorkspaceArchive.isItemArchivedInMap(t.archived, t.group, groupMap)) direct.set(ref, true);
			if (t.parentRef != null) parentOf.set(ref, t.parentRef);
		}
		var result:Map<String, Bool> = [];
		var isDirect = function(r:String) return direct.get(r) == true;
		var getParent = function(r:String) return parentOf.get(r);
		for (s in mirror.sessionList()) {
			var ref = SessionLineage.agentRef(s.id);
			if (WorkspaceArchive.isRefOrAncestorArchived(ref, isDirect, getParent)) result.set(ref, true);
		}
		for (t in mirror.terminalList()) {
			var ref = SessionLineage.terminalRef(t.id);
			if (WorkspaceArchive.isRefOrAncestorArchived(ref, isDirect, getParent)) result.set(ref, true);
		}
		return result;
	}

	static function buildItemList(agents:Array<AgentRecord>, terminals:Array<TerminalRecord>, groups:Array<WorkspaceGroup>):Array<DispatchListItem> {
		var archivedSet = archivedRefsOfRecords(agents, terminals, groups);
		var items:Array<DispatchListItem> = [];
		for (a in agents) {
			var ref = SessionLineage.agentRef(a.id);
			var effArchived = archivedSet.exists(ref);
			items.push({
				ref: ref,
				id: a.id,
				mode: "chat",
				provider: a.provider == null ? "codex" : a.provider,
				name: a.name,
				group: a.group,
				cwd: a.cwd,
				state: a.state,
				parentRef: a.parentRef,
				permissions: DispatchPermissions.ofAgentRecord(a),
				pendingApprovals: effArchived ? 0 : (a.state == WorkspaceCatalogProtocol.NEEDS_ATTENTION ? 1 : 0),
				archived: effArchived ? true : null
			});
		}
		for (t in terminals) {
			var ref = SessionLineage.terminalRef(t.id);
			var effArchived = archivedSet.exists(ref);
			items.push({
				ref: ref,
				id: t.id,
				mode: "terminal",
				provider: t.agentProvider == null ? "shell" : t.agentProvider,
				name: t.name,
				group: t.group,
				cwd: t.cwd,
				state: t.state,
				exitCode: t.exitCode,
				parentRef: t.parentRef,
				permissions: t.permissionMode,
				pendingApprovals: effArchived ? 0 : (t.state == "exited" && t.exitCode != 0 ? 1 : 0),
				archived: effArchived ? true : null
			});
		}
		return items;
	}

	static function filterByParent(items:Array<DispatchListItem>, parent:Null<String>, recursive:Bool):Array<DispatchListItem> {
		if (parent == null || parent == "") return items;
		if (!recursive) {
			return [for (item in items) if (item.parentRef == parent) item];
		}
		var childrenMap:Map<String, Array<String>> = [];
		for (item in items) {
			var p = item.parentRef;
			if (p == null) continue;
			var list = childrenMap.get(p);
			if (list == null) { list = []; childrenMap.set(p, list); }
			list.push(item.ref);
		}
		var desc = SessionLineage.descendants(parent, function(r) return childrenMap.exists(r) ? childrenMap.get(r) : []);
		var descSet = new Map<String, Bool>();
		for (d in desc) descSet.set(d, true);
		return [for (item in items) if (descSet.exists(item.ref)) item];
	}

	function nextChildId():String {
		idSerial++;
		return "disp-" + Sha256.encode(Std.string(Sys.time()) + ":" + Sys.getPid() + ":" + idSerial + ":" + Math.random()).substr(0, 12);
	}

	static function defaultChildName(provider:String, terminal:Bool):String {
		var base = switch provider {
			case "claude": "Claude Code";
			case "codex": "Codex";
			case "pi": "Pi";
			case "antigravity": "Antigravity";
			case "opencode": "OpenCode";
			default: "Agent";
		};
		return terminal ? base + " · Terminal" : base;
	}

	static function fromRpcError(error:RpcError):ControlError {
		return switch error {
			case Remote(code, message, _): new ControlError(code, message);
			case TimedOut(_): ControlError.retry("timeout", "workspace service timed out");
			case Disconnected(_): ControlError.retry("service_closed", "workspace service disconnected");
			default: new ControlError(error.code(), Std.string(error));
		};
	}

	static function okPayload(result:Dynamic):Dynamic
		return {ok: true, result: result};

	static function failPayload(error:ControlError):Dynamic
		return {ok: false, error: error.json()};
}
