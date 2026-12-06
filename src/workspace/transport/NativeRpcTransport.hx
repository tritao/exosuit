package workspace.transport;

import haxe.io.Bytes;
import haxeon.rpc.MessageTransport;
import std.wire.MessagePackFrame;
// HAXEON-BUG: MessagePackFrame defaults a parameter from MessagePackReader, which the compiler resolves in the importing module (C-handoffs.md).
import std.wire.MessagePackReader;
import std.wire.MessagePackFrameReader;
import nativekit.ffi.NativeKitTypes;

/** NativeKit exposes byte streams on local sockets and browser/native WebSockets.
 * Receive storage is borrowed only during feed; take transfers an assembled payload.
 * Send framing and NativeKit's asynchronous send queue each copy bytes. */
class NativeRpcTransport implements MessageTransport {
	public final handle:OwnedTransportHandle;
	public var connected:Bool = false;
	public var terminal:Bool = false;
	public var failure:Null<String>;

	final maxMessageBytes:Int;
	final stream:NativeKitByteStream;
	var reader:Null<MessagePackFrameReader>;
	var input:Null<Bytes> = Bytes.alloc(16384);
	var offset:Int = 0;
	var length:Int = 0;

	public static inline final DEFAULT_MAX_MESSAGE_BYTES = 262144;

	public function new(stream:NativeKitByteStream, maxMessageBytes:Int = DEFAULT_MAX_MESSAGE_BYTES) {
		this.stream = stream;
		this.handle = stream.handle;
		this.connected = stream.connected;
		this.maxMessageBytes = maxMessageBytes;
		reader = new MessagePackFrameReader(maxMessageBytes, maxMessageBytes, 1);
	}

	public function isOpen():Bool
		return connected && !terminal && stream.isOpen();

	/** Why the connection closed (or null when that is not known): this side's reading or framing, or the stream's. */
	public function failureReason():Null<String>
		return failure != null ? failure : stream.failure;

	/** The process at the other end of a local transport, from the OS rather than anything it sent; 0 when unknown. */
	public function peerProcess():Int
		return stream.peerProcess();

	public function send(message:Bytes):Bool {
		if (!isOpen())
			return false;
		if (message == null || message.length > maxMessageBytes)
			throw "RPC transport message limit";
		var bytes = MessagePackFrame.pack(message);
		var sent = stream.send(bytes);
		if (!sent && stream.failure != null) {
			failure = stream.failure;
			close();
		}
		return sent;
	}

	public function receive():Null<Bytes> {
		if (!isOpen())
			return null;
		var frames = reader, buffer = input;
		if (frames == null || buffer == null)
			return null;
		var ready = frames.take();
		if (ready != null)
			return ready;
		var budget = 32768;
		try {
			while (budget > 0) {
				if (offset == length) {
					var read = stream.receive(buffer);
					if (read == 0)
						return null;
					if (read < 0) {
						failure = stream.failure == null ? "disconnected" : stream.failure;
						close();
						return null;
					}
					length = read;
					offset = 0;
					if (length <= 0 || length > buffer.length) {
						failure = "invalid_transport_read";
						close();
						return null;
					}
				}
				var consumed = switch frames.feed(buffer, offset, length - offset, budget) {
					case Ok(count): count;
					case Err(_):
						failure = "invalid_frame";
						close();
						return null;
				}
				offset += consumed;
				budget -= consumed;
				ready = frames.take();
				if (ready != null)
					return ready;
				if (consumed == 0)
					return null;
			}
		} catch (_:Dynamic) {
			failure = "invalid_frame";
			close();
		}
		return null;
	}

	public function close():Void {
		if (terminal)
			return;
		terminal = true;
		connected = false;
		reader = null;
		input = null;
		offset = 0;
		length = 0;
		stream.close();
	}
}
