package workspace.transport;

import haxeon.rpc.MessageTransport;
import haxeon.rpc.RpcConnectAttempt;
import haxeon.rpc.RpcError;
import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;
import nativekit.ffi.NativeKitTypes.Result as NativeResult;
import haxeon.platform.event.EventPump;
import haxeon.platform.event.EventSubscription;
import haxeon.platform.event.PlatformEvent;

private class CompletedAttempt implements RpcConnectAttempt {
	public function new() {}

	public function cancel():Void {}
}

private class NativeAttempt implements RpcConnectAttempt {
	final transport:NativeKitByteStream;
	final remove:Void->Void;

	public var complete:Bool = false;

	public function new(transport:NativeKitByteStream, remove:Void->Void) {
		this.transport = transport;
		this.remove = remove;
	}

	public function cancel():Void {
		if (!complete) {
			complete = true;
			remove();
			transport.close();
		}
	}
}

private typedef Pending = {var attempt:NativeAttempt; var done:NativeKitByteStream->Null<String>->Void;}

/** Observes the shared NativeKit event pump; never steals another subsystem's events. */
class NativeRpcHub {
	/** The connect failure logged last, so a link retrying against a missing endpoint logs it once, not on every retry. */
	static var loggedConnectFailure:Null<String> = null;

	static function logConnectFailure(reason:String):Void {
		if (reason == loggedConnectFailure) return;
		loggedConnectFailure = reason;
		Sys.println('exosuit-transport: connect failed: $reason');
	}

	/**
		NK_TRANSPORT_ERROR_RECEIVE_OVERFLOW: more arrived than the stream's receive buffer holds while it was not read. A
		NativeKit stream reads its peer as fast as the peer writes and ends instead of making it wait.
	**/
	public static inline final RECEIVE_OVERFLOW = -208;

	final streams:Map<Int, NativeKitByteStream> = [];
	final pending:Map<Int, Pending> = [];
	/** A listener hands each accepted stream to `callback` framed as RPC messages, or to `bytes` raw. */
	final listeners:Map<Int, {owned:OwnedListenerHandle, ?callback:NativeRpcTransport->Void, ?bytes:NativeKitByteStream->Void, ?failed:Void->Void}> = [];
	final subscription:EventSubscription;
	var disposed:Bool = false;
	/** The most streams open at once; an accept beyond it is closed. exohost holds one per editor window and running service. */
	final maxStreams:Int;
	final maxListeners:Int;
	/** The largest message a framed stream of this hub sends or receives. */
	final maxMessageBytes:Int;

	public function new(events:EventPump, maxStreams:Int = 32, maxListeners:Int = 4, maxMessageBytes:Int = NativeRpcTransport.DEFAULT_MAX_MESSAGE_BYTES) {
		this.maxStreams = maxStreams;
		this.maxListeners = maxListeners;
		this.maxMessageBytes = maxMessageBytes;
		subscription = events.listen(onEvent);
	}

	// NativeKitTypes has its own Result, so std's is named in full here.
	public function connect(options:TransportOptions, done:std.Result<MessageTransport, RpcError>->Void):RpcConnectAttempt {
		return connectBytes(options, function(stream, error) {
			if (stream == null) {
				done(std.Result.Err(ConnectFailed(error == null ? "connect_failed" : error, true)));
				return;
			}
			done(std.Result.Ok(new NativeRpcTransport(stream, maxMessageBytes)));
		});
	}

	/** Opens a raw native byte stream for protocols which add their own framing. */
	public function connectBytes(options:TransportOptions, done:NativeKitByteStream->Null<String>->Void):RpcConnectAttempt {
		if (disposed || streamsCount() >= maxStreams)
			throw "RPC transport hub unavailable";
		var opened = NativeKit.nk_transport_connect(options);
		if (opened.status != NativeResult.Ok) {
			// The callers show their own message for connect_failed; the native reason goes to the log, once until it changes.
			logConnectFailure('(${(cast opened.status : Int)}): ${NativeKit.nk_last_error()}');
			done(null, "connect_failed");
			return new CompletedAttempt();
		}
		var stream = new NativeKitByteStream(opened.out_transport),
			key = opened.out_transport.borrow().rawValue,
			attempt = new NativeAttempt(stream, function() {
				streams.remove(key);
				pending.remove(key);
			});
		streams.set(key, stream);
		pending.set(key, {attempt: attempt, done: done});
		return attempt;
	}

	/** `failed` is called when the listener stops accepting (it accepts nothing more; `forget` it). */
	public function listen(options:TransportOptions, accepted:NativeRpcTransport->Void, ?failed:Void->Void):OwnedListenerHandle {
		var listener = startListener(options);
		listeners.set(listener.borrow().rawValue, {owned: listener, callback: accepted, failed: failed});
		return listener;
	}

	/** Listens for raw byte streams, for a protocol with its own framing (Pragtical control protocol v1). */
	public function listenBytes(options:TransportOptions, accepted:NativeKitByteStream->Void, ?failed:Void->Void):OwnedListenerHandle {
		var listener = startListener(options);
		listeners.set(listener.borrow().rawValue, {owned: listener, bytes: accepted, failed: failed});
		return listener;
	}

	function startListener(options:TransportOptions):OwnedListenerHandle {
		if (disposed || listenersCount() >= maxListeners)
			throw "RPC listener limit";
		return NativeKit.nk_transport_listen_checked(options);
	}

	public function forget(listener:OwnedListenerHandle):Void {
		listeners.remove(listener.borrow().rawValue);
		listener.close();
	}

	function streamsCount():Int {
		var count = 0;
		for (_ in streams)
			count++;
		return count;
	}

	function listenersCount():Int {
		var count = 0;
		for (_ in listeners)
			count++;
		return count;
	}

	function onEvent(value:PlatformEvent):Void {
		switch value {
			case Raw(kind, source, _, result, _, _, data):
				var key = source.rawValue;
				if (kind == EventKind.TransportAccepted) {
					// All hubs observe the shared pump. Only the listener's owner may adopt its transport.
					var callback = listeners.get(key);
					if (callback == null) return;
					var payload:TransportAcceptedEvent = data;
					var handle = OwnedTransportHandle.adopt(payload.get_transport());
					if (streamsCount() >= maxStreams) {
						handle.close();
						return;
					}
					var byteStream = new NativeKitByteStream(handle);
					byteStream.markConnected();
					streams.set(handle.borrow().rawValue, byteStream);
					try {
						var raw = callback.bytes, framed = callback.callback;
						if (raw != null)
							raw(byteStream);
						else if (framed != null)
							framed(new NativeRpcTransport(byteStream, maxMessageBytes));
					} catch (error:Dynamic) {
						byteStream.close();
						throw error;
					}
					return;
				}
				if (kind == EventKind.TransportFailed) {
					var stopped = listeners.get(key);
					if (stopped != null) {
						var failed = stopped.failed;
						if (failed != null) failed();
						return;
					}
				}
				var byteStream = streams.get(key);
				if (byteStream == null)
					return;
				var connecting = pending.get(key);
				if (kind == EventKind.TransportConnected && !byteStream.terminal) {
					byteStream.markConnected();
					if (connecting != null && !connecting.attempt.complete) {
						pending.remove(key);
						connecting.attempt.complete = true;
						loggedConnectFailure = null;
						connecting.done(byteStream, null);
					}
				} else if (kind == EventKind.TransportFailed || kind == EventKind.TransportClosed) {
					pending.remove(key);
					// Why NativeKit ended the stream, for whoever logs the lost connection.
					var code:Int = cast result;
					if (byteStream.failure == null && code != 0)
						byteStream.failure = code == RECEIVE_OVERFLOW ? "receive_overflow" : "transport_error " + code;
					if (connecting != null && !connecting.attempt.complete) {
						pending.remove(key);
						connecting.attempt.complete = true;
						byteStream.close();
						logConnectFailure(byteStream.failure ?? "closed");
						connecting.done(null, "connect_failed");
					} else
						byteStream.close();
					streams.remove(key);
				}
			default:
		}
	}

	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		subscription.dispose();
		var callbacks = [for (item in pending) item];
		pending.clear();
		for (stream in streams)
			stream.close();
		streams.clear();
		for (listener in listeners)
			listener.owned.close();
		listeners.clear();
		for (item in callbacks)
			if (!item.attempt.complete) {
				item.attempt.complete = true;
				item.done(null, "connector_closed");
			}
	}

	public static function local(path:String):TransportOptions {
		var options = new TransportOptions();
		options.set_kind(TransportKind.Local);
		options.set_path(path);
		options.set_receive_buffer_size(1048576);
		options.set_send_buffer_size(1048576);
		options.set_timeout_ms(5000);
		return options;
	}

	public static function websocket(port:Int, path:String = "/workspace", listener:Bool = false):TransportOptions {
		if (port < 1 || port > 65535)
			throw "Invalid WebSocket port";
		var options = new TransportOptions();
		options.set_kind(TransportKind.Websocket);
		options.set_flags(listener ? TransportFlags.ReuseAddress | TransportFlags.NoDelay : TransportFlags.NoDelay);
		options.set_host("127.0.0.1");
		options.set_port(port);
		options.set_path(path);
		options.set_subprotocols("exosuit.rpc.v1");
		options.set_receive_buffer_size(1048576);
		options.set_send_buffer_size(1048576);
		options.set_timeout_ms(5000);
		return options;
	}

	/** Parses an absolute ws:// or wss:// endpoint into NativeKit options. */
	public static function websocketUrl(url:String, subprotocols:String = ""):TransportOptions {
		var pattern = ~/^(wss?):\/\/([A-Za-z0-9.-]+)(?::([0-9]{1,5}))?(\/[^#]*)?$/i;
		if (url == null || !pattern.match(url))
			throw "Invalid WebSocket URL";
		var secure = StringTools.startsWith(url.toLowerCase(), "wss://");
		var portText = pattern.matched(3);
		var port = portText == null || portText == "" ? (secure ? 443 : 80) : Std.parseInt(portText);
		if (port == null || port < 1 || port > 65535)
			throw "Invalid WebSocket port";
		var options = new TransportOptions();
		options.set_kind(TransportKind.Websocket);
		options.set_flags(secure ? TransportFlags.NoDelay | TransportFlags.Secure : TransportFlags.NoDelay);
		options.set_host(pattern.matched(2));
		options.set_port(port);
		var path = pattern.matched(4);
		options.set_path(path == null || path == "" ? "/" : path);
		options.set_subprotocols(subprotocols);
		options.set_receive_buffer_size(1048576);
		options.set_send_buffer_size(1048576);
		options.set_timeout_ms(10000);
		return options;
	}
}
