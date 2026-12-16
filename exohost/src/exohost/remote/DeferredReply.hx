package exohost.remote;

/** A reply a control request gets later, when the pairing step or dispatch wait completes. */
class DeferredReply {
	public var reply(default, null):Null<Dynamic> = null;
	public final started:Float = Sys.time();
	/** Optional override for how long the daemon keeps this reply waiting before timing out. */
	public var timeoutSeconds:Null<Float> = null;

	public function new(?timeoutSeconds:Float) {
		this.timeoutSeconds = timeoutSeconds;
	}

	public function resolve(value:Dynamic):Void
		reply = value;
}
