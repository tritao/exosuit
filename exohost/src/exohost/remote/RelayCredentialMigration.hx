package exohost.remote;

import haxe.Json;
import haxe.io.Bytes;
import sys.FileSystem;
import core.LocalFiles;
import sys.io.File;
import workspace.runtime.WorkspaceCredentialStore;

/** What `RelayCredentialMigration.run` did. */
enum RelayCredentialMigrationResult {
	/** Every account was moved into the store. */
	Moved;

	/** The keychain held none of the accounts: nothing was written. */
	Absent;

	/**
		Nothing was written: the keychain would have asked for an account, held only some of them, or this was tried
		before.
	**/
	NeedsReenable;
}

/**
	Moves a relay's secrets (its bearer and Noise key) from the macOS keychain older builds used into exohost's private
	file store, without ever asking the user (`WorkspaceCredentialStores.legacyKeychainReader`).

	It is tried once per account: `keychain-migration.json` in the credential folder records an account before its
	keychain item is read, so if macOS asked anyway it asks once, never on every start. Either every account moves or
	none does: a bearer without its Noise key would make exohost a different machine to its devices, and a relay id
	with only one of them would be kept (`MachineRemote.holds`) without being usable. When it cannot move
	them, remote access says to turn it off and on again (`MachineRemote.MIGRATION_FAILED`), which makes a new relay id
	and key; devices pair again. The keychain items are left as they are, since deleting them could ask too.
**/
class RelayCredentialMigration {
	public static inline final MARKER = "keychain-migration.json";
	static inline final MAX_BYTES = 65536;

	/** `marker` is the attempts file, `readKeychain` the reader that never asks (null: none, exception: it would ask). */
	public static function run(accounts:Array<String>, store:WorkspaceCredentialStore, readKeychain:String->Null<Bytes>,
			marker:String):RelayCredentialMigrationResult {
		var tried = attempted(marker);
		for (account in accounts)
			if (tried.indexOf(account) >= 0)
				return NeedsReenable;
		for (account in accounts)
			tried.push(account);
		core.LocalFiles.writeAtomic(marker, Json.stringify({version: 1, attempted: tried}) + "\n");
		var found:Array<{account:String, secret:Bytes}> = [];
		var asked = false;
		for (account in accounts) {
			var secret:Null<Bytes> = null;
			try secret = readKeychain(account) catch (_:Dynamic) asked = true;
			if (secret != null)
				found.push({account: account, secret: secret});
		}
		// All or none: a bearer without its Noise key (or a key without its bearer) would make exohost a different machine.
		var complete = !asked && found.length == accounts.length;
		try {
			if (complete)
				for (item in found)
					if (store.read(item.account) == null)
						store.write(item.account, item.secret);
		} catch (error:Dynamic) {
			for (item in found)
				wipe(item.secret);
			throw error;
		}
		for (item in found)
			wipe(item.secret);
		return complete ? Moved : !asked && found.length == 0 ? Absent : NeedsReenable;
	}

	/** The accounts tried before; a missing or unreadable file means none. */
	static function attempted(marker:String):Array<String> {
		var result:Array<String> = [];
		try {
			if (!FileSystem.exists(marker))
				return result;
			var info = core.LocalFiles.metadata(marker);
			if (info == null || info.size > MAX_BYTES)
				return result;
			var list:Dynamic = Reflect.field(Json.parse(File.getContent(marker)), "attempted");
			if (Std.isOfType(list, Array))
				for (item in (list : Array<Dynamic>))
					if (Std.isOfType(item, String))
						result.push(item);
		} catch (_:Dynamic) {}
		return result;
	}

	static function wipe(bytes:Bytes):Void {
		for (index in 0...bytes.length)
			bytes.set(index, 0);
	}
}
