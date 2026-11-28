package workspace.runtime;

import haxe.io.Bytes;
import haxeon.credentials.Credentials;

/** NativeKit-backed storage scoped to this application and the current OS user. */
class NativeWorkspaceCredentialStore implements WorkspaceCredentialStore {
	public function new() {}

	public function read(account:String):Null<Bytes>
		return Credentials.get(WorkspaceCredentialStores.SERVICE, account);

	public function write(account:String, secret:Bytes):Void
		Credentials.set(WorkspaceCredentialStores.SERVICE, account, secret);

	/** `read`, but an item the OS would have to ask the user for raises instead of asking. */
	public static function readWithoutAsking(account:String):Null<Bytes>
		return Credentials.getWithoutAsking(WorkspaceCredentialStores.SERVICE, account);
}
