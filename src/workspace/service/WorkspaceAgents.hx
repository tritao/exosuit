package workspace.service;

import haxeon.rpc.RpcConnection;

interface WorkspaceAgents {
	/** Serves the agents on `connection`; `maxMessageBytes` is its message bound, which an agent view is fitted to. */
	public function bind(connection:RpcConnection, capabilities:Array<String>, ?maxMessageBytes:Int):Void;
	public function poll():Void;
	public function activeCount():Int;
	public function dispose():Void;
}
