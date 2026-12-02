package workspace.runtime;

import haxe.io.Bytes;
import haxeon.credentials.Credentials;
import haxeon.platform.NativeKitError;

/** NativeKit-backed storage scoped to this application and the current OS user. */
class NativeWorkspaceCredentialStore implements WorkspaceCredentialStore {
	public function new() {}

	public function read(account:String):Null<Bytes>
		return answer(Credentials.get(WorkspaceCredentialStores.SERVICE, account), "read");

	public function write(account:String, secret:Bytes):Void
		answer(Credentials.set(WorkspaceCredentialStores.SERVICE, account, secret), "write");

	/** `read`, but an item the OS would have to ask the user for raises instead of asking. */
	public static function readWithoutAsking(account:String):Null<Bytes>
		return answer(Credentials.getWithoutAsking(WorkspaceCredentialStores.SERVICE, account), "read without asking");

	/** The store's answer, or an exception naming what failed: callers of this store treat a failure as one. */
	static function answer<T>(result:Result<T, NativeKitError>, operation:String):T
		return switch result {
			case Ok(value): value;
			case Err(error): throw new haxe.Exception('The credential store could not $operation: ${error.describe()}');
		}
}
