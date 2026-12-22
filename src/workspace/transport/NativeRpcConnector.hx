package workspace.transport;

import std.rpc.RpcConnector;
import std.rpc.RpcConnectAttempt;
import std.rpc.MessageTransport;
import std.rpc.RpcError;
import nativekit.ffi.NativeKitTypes;

/** Local same-user transport. WebSocket authentication is a separate preflight. */
class NativeRpcConnector implements RpcConnector {
	final hub:NativeRpcHub;
	final options:TransportOptions;

	public function new(hub:NativeRpcHub, options:TransportOptions) {
		this.hub = hub;
		this.options = options;
	}

	public function connect(done:std.Result<MessageTransport, RpcError>->Void):RpcConnectAttempt
		return hub.connect(options, done);
}
