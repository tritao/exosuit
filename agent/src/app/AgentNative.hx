package app;

import agenthost.Host;
import agenthost.ProcessIdentity;
import std.fs.FileLock;
import std.fs.Files;
import std.random.SecureRandom;

typedef AgentLockHandle = FileLock;
typedef AgentProcessIdentityHandle = ProcessIdentity;

/** Narrow host primitives the workspace service and its terminal hosts use. */
class AgentNative {
	/** True while the process runs; with an executable, only if that is its image (a reused id is another process). */
	public static function processAlive(pid:Int, ?expectedExecutable:String):Bool
		return Host.processAlive(pid, expectedExecutable);

	public static function prepareDirectory(path:String):Bool {
		return switch Files.createPrivateDirectory(path) {
			case Ok(_): true;
			case Err(_): false;
		};
	}

	public static function privateFile(path:String):Bool
		return Host.isPrivateFile(path);

	public static function randomToken():String
		return SecureRandom.bytes(32).toHex();

	public static function acquireLock(path:String):Null<AgentLockHandle> {
		return switch FileLock.tryAcquire(path) {
			case Ok(lock): lock;
			case Err(error): throw 'Could not acquire file lock "$path": ${error.describe()}';
		};
	}

	public static function releaseLock(lock:AgentLockHandle):Void {
		if (lock != null)
			lock.release();
	}

	public static function setPrivateUmask():Void
		Host.setPrivateUmask();

	public static function installStopSignals():Void
		Host.installStopSignals();

	public static function stopRequested():Bool
		return Host.stopRequested();

	public static function openProcessIdentity(pid:Int, expectedExecutable:String):Null<AgentProcessIdentityHandle>
		return Host.openProcessIdentity(pid, expectedExecutable);

	public static function terminateProcess(handle:AgentProcessIdentityHandle):Bool
		return handle != null && handle.terminate();

	public static function closeProcessIdentity(handle:AgentProcessIdentityHandle):Void {
		if (handle != null)
			handle.close();
	}
}
