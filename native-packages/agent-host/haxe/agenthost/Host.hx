package agenthost;

import agenthost.ffi.AgentHost;
import agenthost.ffi.AgentHostConstants;

/** High-level Haxe wrappers over the `agenthost` native FFI library. */
class Host {
	public static function isPrivateFile(path:String):Bool {
		if (path == null || path.length == 0)
			return false;
		return AgentHost.agenthost_is_private_file(path) != 0;
	}

	public static function setPrivateUmask():Void
		AgentHost.agenthost_set_private_umask();

	public static function installStopSignals():Void
		AgentHost.agenthost_install_stop_signals();

	public static function stopRequested():Bool
		return AgentHost.agenthost_stop_requested() != 0;

	public static function processAlive(pid:Int, ?expectedExecutable:String):Bool
		return AgentHost.agenthost_process_alive(pid, expectedExecutable == null ? "" : expectedExecutable) != 0;

	public static function openProcessIdentity(pid:Int, expectedExecutable:String):Null<ProcessIdentity> {
		if (expectedExecutable == null)
			return null;
		var opened = AgentHost.agenthost_process_open(pid, expectedExecutable);
		if (opened.status == AgentHostConstants.AGENTHOST_OK)
			return new ProcessIdentity(opened.out_handle);
		if (opened.status < 0)
			throw "Could not open manager process handle";
		return null;
	}
}
