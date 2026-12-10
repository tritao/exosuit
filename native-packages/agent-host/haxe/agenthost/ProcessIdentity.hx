package agenthost;

import agenthost.ffi.AgentHost;
import agenthost.ffi.AgentHostTypes.OwnedAgentProcessHandle;

/** An owned OS handle pinning a running process identity until `close()`. */
class ProcessIdentity {
	final owner:OwnedAgentProcessHandle;

	public function new(owner:OwnedAgentProcessHandle)
		this.owner = owner;

	public function terminate():Bool {
		if (owner.isClosed())
			return false;
		var result = AgentHost.agenthost_process_terminate(owner.borrow());
		if (result < 0)
			throw "Could not stop manager process";
		return result != 0;
	}

	public function close():Void {
		owner.close();
	}
}
