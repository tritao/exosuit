package workspace.transport;

import haxeon.rpc.RpcError;

/**
 * The text an RPC error carries. Haxeon's `RpcError` enum gives every case a `code()` and `mayHaveRun()` but no message;
 * this is the message it puts on the wire for the case (haxeon's `RpcProtocol.errorMessage`), so logs and the user see
 * the same text Exosuit's own errors, sent as `Remote(code, message, mayHaveRun)`, carry.
 */
class RpcFailures {
	/** `error`'s message: the reason or text its case holds, else its code. */
	public static function message(error:RpcError):String
		return switch error {
			case ConnectFailed(text, _), HandshakeFailed(text), AuthorizationFailed(text), MissingCapability(text),
				ProtocolViolation(text), Remote(_, text, _): text;
			default: error.code();
		};
}
