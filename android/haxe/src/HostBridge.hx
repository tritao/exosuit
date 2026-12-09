import haxe.io.Bytes;

/**
	The channel between the Haxe module and the Android host (Kotlin) for things only the host can do. The host calls
	`UiBridge.commandJSON` to deliver and `UiBridge.takeHostRequest` to collect; both run on the Activity's UI thread.

	A request is one frame: kind, request id, payload bytes. For request-reply kinds the host answers with a `hostResult`
	command carrying the request id. The kinds are credential storage (KIND_SAVE_CREDENTIALS): the payload is the whole
	credential document, which the host encrypts under a key that never leaves the Android Keystore;
	KIND_CREDENTIALS_UNREADABLE (no payload): the document the host handed over could not be read, so the host must move
	that file aside instead of replacing it at the next save; and KIND_HAPTIC (fire-and-forget, 1-byte haptic kind, no
	reply): triggers native Android haptic feedback on the Activity's decorView.
**/
class HostBridge {
	public static inline final KIND_SAVE_CREDENTIALS = 1;
	public static inline final KIND_CREDENTIALS_UNREADABLE = 2;
	public static inline final KIND_HAPTIC = 3;

	static var next = 1;
	static final queue:Array<Bytes> = [];
	static final waiting:Map<Int, Bool->Void> = [];

	/** Asks the host to do `kind` with `payload`; `done` runs with the host's answer, on the UI thread. */
	public static function request(kind:Int, payload:Bytes, done:Bool->Void):Void {
		var id = next++;
		var frame = Bytes.alloc(5 + payload.length);
		frame.set(0, kind);
		frame.set(1, id >>> 24);
		frame.set(2, id >>> 16);
		frame.set(3, id >>> 8);
		frame.set(4, id);
		frame.blit(5, payload, 0, payload.length);
		waiting.set(id, done);
		queue.push(frame);
	}

	/** Fires a lightweight, non-blocking haptic pulse on the Android host without awaiting a reply. */
	public static function haptic(kind:Int):Void {
		var frame = Bytes.alloc(6);
		frame.set(0, KIND_HAPTIC);
		frame.set(1, 0);
		frame.set(2, 0);
		frame.set(3, 0);
		frame.set(4, 0);
		frame.set(5, kind & 0xff);
		queue.push(frame);
	}

	public static function peek():Null<Bytes>
		return queue.length == 0 ? null : queue[0];

	/** Removes the next frame for the host, or null. */
	public static function take():Null<Bytes>
		return queue.shift();

	public static function result(id:Int, ok:Bool):Void {
		var done = waiting.get(id);
		waiting.remove(id);
		if (done != null) done(ok);
	}
}
