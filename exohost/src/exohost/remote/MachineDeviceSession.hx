package exohost.remote;

import haxe.io.Bytes;
import std.rpc.MessageTransport;
import std.rpc.RpcConnection;
import std.rpc.RpcHandshake;
import std.rpc.RpcPeerOptions;
import std.rpc.RpcError;
import workspace.service.MachineDirectoryProtocol;
import workspace.service.MachineDirectoryProtocol.MachineDirectory;
import workspace.service.MachineDirectoryProtocol.MachineStreamFrame;
import workspace.service.MachineDirectoryProtocol.MachineSessions;
import exohost.remote.DeferredReply;
import workspace.service.MachineDirectoryProtocol.MachineSessionEntry;
import workspace.service.MachineGrants;
import workspace.service.WorkspaceCatalogProtocol.WorkspaceRef;
import workspace.transport.ClockTimeSource;
import workspace.transport.NativeRpcTransport;
import workspace.transport.RpcCalls;
import workspace.transport.StreamMultiplexer;
import workspace.transport.StreamMultiplexer.MuxStream;
import workspace.service.WorkspaceErrorCodes;

/** What a device session asks of the machine it serves; MachineRemote implements it, tests fake it. */
interface MachineSessionHost {
	function machineId():String;
	/** The workspaces granted to `deviceId`, with their status. */
	function directory(deviceId:String):MachineDirectory;
	/** The device's capabilities in `workspace`, or null when not granted. */
	function grantsFor(deviceId:String, workspace:String):Null<Array<String>>;
	/** Changes whenever the view of any device may have changed. */
	function revision():Int;
	/**
		A connection to `workspace`'s service with the device's stream intro already sent, starting the service when it is
		idle and `start` is true. `done` gets the connection and the service it reached, or an error code
		(`unknown_workspace`, `workspace_unavailable`).
	**/
	/** The sessions of `deviceId`'s readable running workspaces, as exohost's `sessions` op answers (polled until `reply` is set). */
	function listSessions(deviceId:String):DeferredReply;
	function openService(deviceId:String, workspace:String, grants:Array<String>, start:Bool,
		done:(Null<MessageTransport>, Null<workspace.client.OpenedService>, Null<String>) -> Void):Void;
}

private typedef ServiceStream = {
	var device:MuxStream;
	var workspace:String;
	var grants:Array<String>;
	var pipe:MessageTransport;
	/** A message the other side refused; it is offered again before anything else moves that way. */
	var toService:Null<Bytes>;
	var toDevice:Null<Bytes>;
}

/** The device's channel, noting when the device was last heard. */
private class HeardTransport implements MessageTransport {
	public var heardAt(default, null):Float;

	final inner:MessageTransport;
	final clock:Void->Float;

	public function new(inner:MessageTransport, clock:Void->Float) {
		this.inner = inner;
		this.clock = clock;
		heardAt = clock();
	}

	public function isOpen():Bool
		return inner.isOpen();

	public function send(message:Bytes):Bool
		return inner.send(message);

	public function receive():Null<Bytes> {
		var message = inner.receive();
		if (message != null)
			heardAt = clock();
		return message;
	}

	public function close():Void
		inner.close();
}

/**
	A paired device's authenticated channel (ADR 0005 section 4). Stream frames run on it, split by the same
	`StreamMultiplexer` the device uses: stream 0 is the machine directory, an RPC connection with this process, and
	OPEN adds a stream that exohost forwards, message for message and unread, to a workspace service's local pipe. The service enforces the device's grants per request;
	exohost decides only which workspaces open. A grant that changes or goes closes that workspace's streams.

	An open socket does not mean a device is there: a phone that lost power, or an emulator that was killed (its network
	daemon outlives it and keeps the connection), leaves one the relay sees as healthy, and the streams behind it would
	hold their terminals' control for good. So a silent device is asked, and one that does not answer is let go. An app
	in the background answers nothing either: it is let go too, and connects again when it is shown.
**/
class MachineDeviceSession {
	static inline final MESSAGES_PER_POLL = 64;
	/** A device not heard for this long is asked whether it is there. */
	public static inline final SILENCE_MS = 25000.0;
	/** How long it then has to send anything at all. */
	public static inline final ANSWER_MS = 25000.0;
	/**
		Streams one device may hold in one workspace, open or opening. Each is a connection to the workspace's service, and
		the service has a bounded pool of them for all devices.
	**/
	public static inline final STREAMS_PER_WORKSPACE = 6;
	/** Safe payload budget for SESSIONS responses inside a 65487-byte stream frame (leaving headroom for RPC envelope). */
	static inline final SESSIONS_RESPONSE_BUDGET = MachineStreamFrame.MAX_PAYLOAD - 512;

	public final deviceId:String;
	/** The session ended because the device stopped answering; the relay may still hold its socket. */
	public var unresponsive(default, null):Bool = false;
	final heard:HeardTransport;
	/** When the silent device was asked, or < 0. */
	var pingedAt:Float = -1.0;
	final mux:StreamMultiplexer;
	final host:MachineSessionHost;
	final clock:Void->Float;
	final streams:Map<Int, ServiceStream> = [];
	/** The workspace of each OPEN still in progress (one entry per OPEN). */
	final openingIn:Array<String> = [];
	var handshake:Null<RpcHandshake>;
	var connection:Null<RpcConnection>;
	var nextStream:Int = 1;
	var shownRevision:Int;
	var closed:Bool = false;
	/** SESSIONS requests waiting for their workspaces' services. */
	final asked:Array<{reply:DeferredReply, answer:MachineSessions->Void, fail:RpcError->Void}> = [];

	public function new(deviceId:String, secure:MessageTransport, host:MachineSessionHost, clock:Void->Float) {
		this.deviceId = deviceId;
		heard = new HeardTransport(secure, clock);
		this.mux = new StreamMultiplexer(heard);
		this.host = host;
		this.clock = clock;
		var options = new RpcPeerOptions(MachineDirectoryProtocol.APPLICATION,
			[MachineDirectoryProtocol.CAPABILITY, MachineDirectoryProtocol.PUSH_CAPABILITY], [], 30000,
			MachineStreamFrame.MAX_PAYLOAD, 16, 4 * MachineStreamFrame.MAX_PAYLOAD);
		handshake = RpcHandshake.server(mux.machineStream(), new ClockTimeSource(clock), options);
		shownRevision = host.revision();
	}

	public function isOpen():Bool
		return !closed && mux.isOpen();

	/** The number of service streams open now. */
	public function streamCount():Int {
		var count = 0;
		for (_ in streams)
			count++;
		return count;
	}

	/** The streams to `workspace`, open or opening. */
	function streamsIn(workspace:String):Int {
		var count = 0;
		for (stream in streams)
			if (stream.workspace == workspace)
				count++;
		for (opened in openingIn)
			if (opened == workspace)
				count++;
		return count;
	}

	public function poll():Void {
		if (closed)
			return;
		mux.poll();
		if (!mux.isOpen()) {
			close();
			return;
		}
		var pending = handshake;
		if (pending != null) {
			pending.poll();
			if (pending.isFinished()) {
				handshake = null;
				connection = pending.connection;
				if (connection == null) {
					close();
					return;
				}
				register(connection);
			}
		}
		var current = connection;
		if (current != null) {
			var processed = current.poll(32, MachineStreamFrame.MAX_PAYLOAD * 4);
			if (current.isOpen() && (processed >= 32 || (processed > 0 && current.bufferedBytes() > 0)))
				NativeRpcTransport.noteMore();
			if (!current.isOpen()) {
				close();
				return;
			}
		}
		pumpStreams();
		if (current != null && !answers(current)) {
			unresponsive = true;
			close();
			return;
		}
		checkGrants();
		answerSessions();
		var revision = host.revision();
		if (revision != shownRevision && current != null) {
			if (current.notify(MachineDirectoryProtocol.CHANGED, {revision: revision}, MachineDirectoryProtocol.encodeChange))
				shownRevision = revision;
		}
	}

	/** Asks a silent device whether it is there; false once it has not answered. Runs after this turn's messages were read. */
	function answers(current:RpcConnection):Bool {
		var now = clock();
		if (pingedAt >= 0.0 && heard.heardAt >= pingedAt)
			pingedAt = -1.0;
		if (pingedAt >= 0.0)
			return now - pingedAt < ANSWER_MS;
		if (now - heard.heardAt >= SILENCE_MS) {
			pingedAt = now;
			RpcCalls.call(current, MachineDirectoryProtocol.PING, {machine: null}, Std.int(ANSWER_MS), function(_) {}, function(_) {});
		}
		return true;
	}

	/** Moves messages between each device stream and its service's pipe, holding one that a side refused. */
	function pumpStreams():Void {
		for (id in [for (key in streams.keys()) key]) {
			var stream = streams.get(id);
			if (stream == null)
				continue;
			var toServiceCount = 0;
			while (toServiceCount < MESSAGES_PER_POLL) {
				var message = stream.toService != null ? stream.toService : stream.device.receive();
				if (message == null)
					break;
				stream.toService = stream.pipe.send(message) ? null : message;
				if (stream.toService != null)
					break;
				toServiceCount++;
			}
			if (toServiceCount == MESSAGES_PER_POLL && stream.device.isOpen() && stream.pipe.isOpen())
				NativeRpcTransport.noteMore();
			var toDeviceCount = 0;
			while (toDeviceCount < MESSAGES_PER_POLL) {
				var message = stream.toDevice != null ? stream.toDevice : stream.pipe.receive();
				if (message == null)
					break;
				if (message.length > StreamMultiplexer.MAX_MESSAGE_BYTES) {
					closeStream(id, true);
					break;
				}
				stream.toDevice = stream.device.send(message) ? null : message;
				if (stream.toDevice != null)
					break;
				toDeviceCount++;
			}
			if (toDeviceCount == MESSAGES_PER_POLL && streams.exists(id) && stream.pipe.isOpen() && stream.device.isOpen())
				NativeRpcTransport.noteMore();
			if (streams.exists(id) && (!stream.pipe.isOpen() || !stream.device.isOpen()))
				closeStream(id, true);
		}
	}

	/** Closes streams whose workspace is no longer granted, or granted something else. */
	function checkGrants():Void {
		for (id in [for (key in streams.keys()) key]) {
			var stream = streams.get(id);
			if (stream == null)
				continue;
			var current = host.grantsFor(deviceId, stream.workspace);
			if (current == null || !MachineGrants.same(current, stream.grants))
				closeStream(id, true);
		}
	}

	/** Ends a service stream: its pipe closes, and the device hears of it unless it closed the stream itself. */
	function closeStream(id:Int, tell:Bool):Void {
		var stream = streams.get(id);
		if (stream == null)
			return;
		streams.remove(id);
		stream.pipe.close();
		if (tell)
			stream.device.close();
	}

	function register(current:RpcConnection):Void {
		current.register(MachineDirectoryProtocol.DIRECTORY, function(request, context) {
			var wanted = request.machine;
			if (wanted != null && wanted != host.machineId()) {
				context.fail(Remote("machine_mismatch", "This is not that machine", false));
				return;
			}
			shownRevision = host.revision();
			try context.respond(host.directory(deviceId)) catch (_:Dynamic) {
				try context.fail(Remote("response_too_large", "Directory response exceeds frame limit", false)) catch (_:Dynamic) {}
			}
		});
		current.register(MachineDirectoryProtocol.SESSIONS, function(request, context) {
			var wanted = request.machine;
			if (wanted != null && wanted != host.machineId()) {
				context.fail(Remote("machine_mismatch", "This is not that machine", false));
				return;
			}
			asked.push({
				reply: host.listSessions(deviceId),
				answer: function(value) context.respond(value),
				fail: function(err) context.fail(err)
			});
		});
		current.register(MachineDirectoryProtocol.OPEN, function(request, context) {
			if (!MachineDirectoryProtocol.validOpen(request)) {
				context.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid workspace reference", false));
				return;
			}
			var ref:WorkspaceRef = request.ref;
			if (ref.machine != host.machineId()) {
				context.fail(Remote("machine_mismatch", "This is not that machine", false));
				return;
			}
			var grants = host.grantsFor(deviceId, ref.workspace);
			if (grants == null) {
				// The same answer as for a workspace that does not exist: a device cannot probe for ids.
				context.fail(Remote("unknown_workspace", "No such workspace", false));
				return;
			}
			if (streamCount() + openingIn.length >= MachineDirectoryProtocol.STREAM_LIMIT - 1
				|| streamsIn(ref.workspace) >= STREAMS_PER_WORKSPACE) {
				context.fail(Remote("too_many_streams", "Too many open workspaces", false));
				return;
			}
			var id = nextStream++;
			openingIn.push(ref.workspace);
			host.openService(deviceId, ref.workspace, grants, request.start != false, function(pipe, service, error) {
				openingIn.remove(ref.workspace);
				if (pipe == null || closed) {
					if (pipe != null)
						pipe.close();
					context.fail(Remote(error == null ? "workspace_unavailable" : error, "Could not open the workspace", false));
					return;
				}
				var now = host.grantsFor(deviceId, ref.workspace);
				if (now == null || !MachineGrants.same(now, grants)) {
					pipe.close();
					context.fail(Remote("unknown_workspace", "No such workspace", false));
					return;
				}
				var device = mux.open(id);
				if (device == null) {
					pipe.close();
					context.fail(Remote("too_many_streams", "Too many open workspaces", false));
					return;
				}
				streams.set(id, {device: device, workspace: ref.workspace, grants: grants, pipe: pipe, toService: null, toDevice: null});
				if (!context.respond({ref: ref, stream: id, grants: grants.copy(), generation: service == null ? null : service.generation,
					root: service == null ? null : service.root}))
					closeStream(id, true);
			});
		});
		current.register(MachineDirectoryProtocol.CLOSE, function(request, context) {
			closeStream(request.stream, false);
			context.respond({stream: request.stream});
		});
	}

	/** Answers the SESSIONS requests whose services have all replied (or timed out), in exohost's `sessions` reply shape. */
	function answerSessions():Void {
		var at = asked.length;
		while (--at >= 0) {
			var item = asked[at];
			var reply:Dynamic = item.reply.reply;
			if (reply == null)
				continue;
			asked.splice(at, 1);
			var entries:Array<MachineSessionEntry> = [];
			for (entry in workspace.sessions.SessionIndex.fromJson(reply))
				entries.push({id: entry.id, name: entry.name, workspace: entry.workspaceId, workspaceName: entry.workspaceName,
					groupPath: entry.groupPath, groupNames: entry.groupNames, kind: (entry.kind : String), state: (entry.state : String),
					lastActive: entry.lastActive, last: entry.last});
			var unavailable:Array<String> = [];
			var listed:Dynamic = Reflect.field(reply, "unavailable");
			if (Std.isOfType(listed, Array))
				for (id in (listed : Array<Dynamic>))
					if (Std.isOfType(id, String))
						unavailable.push(id);
			var fitted = fitSessions(entries, unavailable, SESSIONS_RESPONSE_BUDGET);
			try {
				item.answer(fitted);
			} catch (_:Dynamic) {
				try item.fail(Remote("response_too_large", "Sessions response exceeds frame limit", false)) catch (_:Dynamic) {}
			}
		}
	}

	/** Bounds a SESSIONS reply to fit comfortably within `budget` bytes so encoding never throws. */
	public static function fitSessions(entries:Array<MachineSessionEntry>, unavailable:Array<String>, budget:Int):MachineSessions {
		var result:MachineSessions = {sessions: entries, unavailable: unavailable};
		if (MachineDirectoryProtocol.SESSIONS.encodeResponse(result).length <= budget)
			return result;
		// First trim `last` preview strings before dropping any session rows.
		for (maxLast in [64, 0]) {
			var trimmed:Array<MachineSessionEntry> = [for (entry in entries) entry.last.length <= maxLast ? entry : {
				id: entry.id, name: entry.name, workspace: entry.workspace, workspaceName: entry.workspaceName,
				groupPath: entry.groupPath, groupNames: entry.groupNames, kind: entry.kind, state: entry.state,
				lastActive: entry.lastActive, last: maxLast == 0 ? "" : entry.last.substr(0, maxLast)
			}];
			result = {sessions: trimmed, unavailable: unavailable};
			if (MachineDirectoryProtocol.SESSIONS.encodeResponse(result).length <= budget)
				return result;
			entries = trimmed;
		}
		// Keep the most recently active sessions first if we must drop entries to fit.
		var ordered = entries.copy();
		ordered.sort(function(a, b) return b.lastActive > a.lastActive ? 1 : b.lastActive < a.lastActive ? -1 : Reflect.compare(a.id, b.id));
		var low = 0, high = ordered.length;
		while (low < high) {
			var mid = Std.int((low + high + 1) / 2);
			var candidate:MachineSessions = {sessions: ordered.slice(0, mid), unavailable: unavailable};
			if (MachineDirectoryProtocol.SESSIONS.encodeResponse(candidate).length <= budget)
				low = mid;
			else
				high = mid - 1;
		}
		result = {sessions: ordered.slice(0, low), unavailable: unavailable};
		if (MachineDirectoryProtocol.SESSIONS.encodeResponse(result).length <= budget)
			return result;
		// Edge case: even `unavailable` alone is over budget.
		var keptUnavailable = unavailable.copy();
		while (keptUnavailable.length > 0 && MachineDirectoryProtocol.SESSIONS.encodeResponse({sessions: [], unavailable: keptUnavailable}).length > budget)
			keptUnavailable.pop();
		return {sessions: [], unavailable: keptUnavailable};
	}

	public function close():Void {
		if (closed)
			return;
		closed = true;
		for (id in [for (key in streams.keys()) key])
			closeStream(id, false);
		var current = connection;
		if (current != null)
			current.close();
		var pending = handshake;
		if (pending != null)
			pending.close();
		mux.close();
	}
}
