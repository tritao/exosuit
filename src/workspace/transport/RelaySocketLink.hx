package workspace.transport;

import haxe.io.Bytes;

/**
	Owns the machine-side Worker socket and demultiplexes opaque device channels.
	Each logical channel is a MessageTransport; callers layer Noise before RPC.
*/
class RelaySocketLink {
	public static inline final MAX_WORKER_FRAME_BYTES:Int = 64 * 1024;
	public static inline final MAX_MESSAGE_BYTES:Int = MAX_WORKER_FRAME_BYTES - RelayFrameCodec.ENVELOPE_BYTES - std.wire.MessagePackFrame.HEADER_BYTES;
	public static inline final MAX_CHANNELS:Int = 8;
	public static inline final MAX_CHANNEL_QUEUE_BYTES:Int = 1048576;
	public static inline final MAX_CHANNEL_QUEUE_MESSAGES:Int = 256;
	static inline final PUMP_HIGH_WATER:Int = MAX_CHANNEL_QUEUE_MESSAGES >> 1;
	static inline final MAX_REJECTED:Int = 128;
	static inline final PUMP_BUDGET_BYTES:Int = 262144;

	public var onChannel:Null<RelayChannel->Void>;

	public var failure(default, null):Null<String>;

	final stream:RelayByteStream;
	final reader = new RelayFrameReader(MAX_MESSAGE_BYTES, 1048576, 32);
	final channels:Map<String, RelayChannel> = [];
	final pumpCounts:Map<String, Int> = [];
	final rejected:Map<String, Bool> = [];
	final rejectedOrder:Array<String> = [];
	var input:Null<Bytes> = Bytes.alloc(65536);
	var offset:Int = 0;
	var length:Int = 0;
	var terminal:Bool = false;
	var polling:Bool = false;

	public function new(stream:RelayByteStream) {
		if (stream == null || !stream.isOpen())
			throw "Relay socket must be connected";
		this.stream = stream;
	}

	public function isOpen():Bool
		return !terminal && stream.isOpen();

	/** Creates a channel for an already known, approved device route. */
	public function openChannel(channelId:String):RelayChannel {
		RelayFrameCodec.decodeChannelId(channelId);
		if (!isOpen() || rejected.exists(channelId))
			throw "Relay channel unavailable";
		var existing = channels.get(channelId);
		if (existing != null)
			return existing;
		if (channelCount() >= MAX_CHANNELS)
			throw "Relay channel limit";
		var channel = new RelayChannel(this, channelId, MAX_CHANNEL_QUEUE_BYTES, MAX_CHANNEL_QUEUE_MESSAGES);
		channels.set(channelId, channel);
		return channel;
	}

	/** Pumps socket bytes and dispatches any newly received device channels. */
	public function poll():Void {
		if (polling || !isOpen())
			return;
		polling = true;
		try {
			pump();
		} catch (_:Dynamic) {
			fail("invalid_relay_frame");
		}
		polling = false;
	}

	function pump():Void {
		var buffer = input;
		if (buffer == null)
			return;
		pumpCounts.clear();
		var budget = PUMP_BUDGET_BYTES;
		while (budget > 0) {
			if (offset == length) {
				var read = stream.receive(buffer);
				if (read == 0)
					return;
				if (read < 0) {
					var reason = stream.failureReason();
					fail(reason == null ? "relay_disconnected" : reason);
					return;
				}
				length = read;
				offset = 0;
			}
			var consumed = reader.feed(buffer, offset, length - offset, budget);
			offset += consumed;
			budget -= consumed;
			var highWater = dispatchFrames();
			if (!isOpen())
				return;
			if (highWater) {
				NativeRpcTransport.noteMore();
				return;
			}
			if (consumed == 0) {
				if (offset < length)
					NativeRpcTransport.noteMore();
				return;
			}
		}
		if (isOpen())
			NativeRpcTransport.noteMore();
	}

	function dispatchFrames():Bool {
		var highWater = false;
		var frame = reader.take();
		while (isOpen() && frame != null) {
			var current = frame;
			if (current.reset) {
				var channel = channels.get(current.channelId);
				if (channel != null) {
					channel.linkClosed("relay_device_reconnected");
					channels.remove(current.channelId);
				}
				pumpCounts.remove(current.channelId);
				if (rejected.remove(current.channelId))
					rejectedOrder.remove(current.channelId);
			} else if (!rejected.exists(current.channelId)) {
				var channel = channels.get(current.channelId);
				var newChannel = false;
				if (channel == null) {
					if (channelCount() >= MAX_CHANNELS) {
						// Isolate excess channel instead of tearing down the shared machine socket.
						rejectChannel(current.channelId);
						if (!isOpen())
							return false;
						frame = reader.take();
						continue;
					}
					channel = new RelayChannel(this, current.channelId, MAX_CHANNEL_QUEUE_BYTES, MAX_CHANNEL_QUEUE_MESSAGES);
					channels.set(current.channelId, channel);
					newChannel = true;
				}
				if (!channel.enqueue(current.payload)) {
					// Isolate slow/flooding device channel instead of killing all other devices.
					channel.linkClosed("relay_slow_consumer");
					channels.remove(current.channelId);
					pumpCounts.remove(current.channelId);
					rejectChannel(current.channelId);
					if (!isOpen())
						return false;
					frame = reader.take();
					continue;
				}
				var previous = pumpCounts.get(current.channelId);
				var count = (previous == null ? 0 : previous) + 1;
				pumpCounts.set(current.channelId, count);
				if (count >= PUMP_HIGH_WATER)
					highWater = true;
				var callback = onChannel;
				if (callback != null && newChannel) {
					callback(channel);
					if (!isOpen())
						return false;
				}
			}
			frame = reader.take();
		}
		return highWater;
	}

	public function send(channelId:String, message:Bytes):Bool {
		if (!isOpen())
			return false;
		if (!channels.exists(channelId) || rejected.exists(channelId))
			return false;
		return sendPacket(RelayFrameCodec.encode(channelId, message, MAX_MESSAGE_BYTES));
	}

	/**
		Ends a channel at both ends: the Worker closes the client's socket on it (disconnected_by_host), so a phone learns at
		once that the machine let go, then the channel closes here. Used when the machine gives up a pairing or disconnects a device.
	**/
	public function disconnectChannel(channelId:String):Void {
		var channel = channels.get(channelId);
		if (channel != null) {
			channel.close();
		} else if (isOpen()) {
			sendPacket(RelayFrameCodec.encodeClose(channelId));
		}
	}

	function sendPacket(packet:Bytes):Bool {
		var sent = stream.send(packet);
		var reason = stream.failureReason();
		if (!sent && reason != null)
			fail(reason);
		return sent;
	}

	function rejectChannel(channelId:String):Void {
		if (isOpen())
			sendPacket(RelayFrameCodec.encodeClose(channelId));
		if (!rejected.exists(channelId)) {
			if (rejectedOrder.length >= MAX_REJECTED) {
				var oldest = rejectedOrder.shift();
				if (oldest != null)
					rejected.remove(oldest);
			}
			rejected.set(channelId, true);
			rejectedOrder.push(channelId);
		}
	}

	@:allow(workspace.transport.RelayChannel)
	private function forgetChannel(channel:RelayChannel, reject:Bool):Void {
		channels.remove(channel.channelId);
		if (reject)
			rejectChannel(channel.channelId);
	}

	function channelCount():Int {
		var count = 0;
		for (_ in channels)
			count++;
		return count;
	}

	function rejectedCount():Int {
		var count = 0;
		for (_ in rejected)
			count++;
		return count;
	}

	function fail(reason:String):Void {
		if (terminal)
			return;
		terminal = true;
		failure = reason;
		stream.close();
		input = null;
		offset = length = 0;
		for (channel in channels)
			channel.linkClosed(reason);
		channels.clear();
		pumpCounts.clear();
	}

	public function close():Void
		fail("closed");
}
