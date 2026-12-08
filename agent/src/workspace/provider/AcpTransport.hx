package workspace.provider;

import language.JsonRpcResponse;
import process.OwnedProcess;

/**
 * Minimal ACP JSON-RPC 2.0 client transport surface, enabling deterministic
 * in-memory mock transports in unit tests alongside the stdio `AcpTransport`.
 */
interface AcpClientTransport {
	public var notification:(String, Dynamic) -> Void;
	public var serverRequest:(Dynamic, String, Dynamic) -> Void;
	public var failure(default, null):Null<String>;
	public function request(method:String, params:Dynamic, now:Float, done:JsonRpcResponse->Void, ?onReject:String->Void):Void;
	public function notify(method:String, params:Dynamic):Bool;
	public function respond(id:Dynamic, result:Dynamic):Bool;
	public function reject(id:Dynamic, code:Int, message:String):Bool;
	public function poll(now:Float):Void;
	public function close(reason:String):Void;
}

/**
 * NDJSON JSON-RPC 2.0 over stdio for Agent Client Protocol (ACP v1) servers.
 * Built on `AgentLineTransport` for bounded framing, non-blocking chunked writes,
 * request deadlines, and clean exit/close handling with zero busy-spinning.
 */
class AcpTransport extends AgentLineTransport implements AcpClientTransport {
	public static inline final MAX_FRAME_BYTES:Int = 6 * 1024 * 1024;
	public static inline final MAX_QUEUE_BYTES:Int = 8 * 1024 * 1024;

	public function new(process:OwnedProcess, label:String = "ACP", timeout:Float = 60000.0) {
		super(process, label, MAX_FRAME_BYTES, MAX_QUEUE_BYTES, timeout);
	}

	/** `session/prompt` remains open for the full turn until the agent finishes or is cancelled. */
	override function deadline(method:String):Float
		return method == "session/prompt" ? Math.POSITIVE_INFINITY : timeout;

	override function envelope(id:Int, method:String, params:Dynamic):Dynamic
		return {jsonrpc: "2.0", id: id, method: method, params: params};

	override function exitReason():String
		return label + " CLI exited with status " + process.exitStatus();

	/** Sends a JSON-RPC 2.0 notification (no `id`), such as `session/cancel`. */
	public function notify(method:String, params:Dynamic):Bool
		return send({jsonrpc: "2.0", method: method, params: params});

	/** Answers a server->client JSON-RPC 2.0 request (e.g. `session/request_permission`). */
	public function respond(id:Dynamic, result:Dynamic):Bool
		return send({jsonrpc: "2.0", id: id, result: result});

	/** Rejects an unsupported or declined server->client JSON-RPC 2.0 request. */
	public function reject(id:Dynamic, code:Int, message:String):Bool
		return send({jsonrpc: "2.0", id: id, error: {code: code, message: message}});

	override function dispatch(v:Dynamic):Void {
		var method:Dynamic = Reflect.field(v, "method");
		var id:Dynamic = Reflect.field(v, "id");
		if (method != null) {
			if (!Std.isOfType(method, String)) throw "Invalid " + label + " method";
			if (id == null)
				notification(cast method, Reflect.field(v, "params"));
			else
				serverRequest(id, cast method, Reflect.field(v, "params"));
			return;
		}
		var reqId:Null<Int> = Std.isOfType(id, Int) ? cast id : AgentLineTransport.textId(id);
		if (reqId == null) throw "Invalid " + label + " response id";
		var err:Dynamic = Reflect.field(v, "error");
		var message:Null<String> = null;
		var code:Null<Int> = null;
		if (err != null) {
			var msg:Dynamic = Reflect.field(err, "message");
			message = Std.isOfType(msg, String) ? cast msg : Std.string(err);
			var rawCode:Dynamic = Reflect.field(err, "code");
			if (Std.isOfType(rawCode, Int)) {
				code = cast rawCode;
			} else if (Std.isOfType(rawCode, Float)) {
				var f:Float = cast rawCode;
				if (Math.isFinite(f) && Std.int(f) == f) code = Std.int(f);
			}
		}
		settle(reqId, Reflect.field(v, "result"), message, code);
	}
}
