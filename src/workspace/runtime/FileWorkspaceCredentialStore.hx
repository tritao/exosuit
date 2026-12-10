package workspace.runtime;

import haxe.crypto.Sha256;
import haxe.io.Bytes;
import haxe.io.Path;
import std.fs.FileLock;
import std.fs.Files;
import sys.FileSystem;

/**
	Secrets as one hex file per account in a directory: exohost's private `credentials` folder on macOS
	(`privateIn`), or a directory a test owns (`EXOSUIT_RELAY_TEST_CREDENTIALS_DIR`). `WorkspaceCredentialStores`
	picks it. A file is named by a hash of the account, and a new one is created with mode 0600.
**/
class FileWorkspaceCredentialStore implements WorkspaceCredentialStore {
	final directory:String;

	public function new(directory:String) {
		if (directory == null || directory.length == 0 || !FileSystem.isDirectory(directory))
			throw "The credential directory does not exist";
		this.directory = directory;
	}

	/**
		The store in `directory`, created with mode 0700 if missing. Refuses a directory others can read or that
		another account owns, so a secret is never written where it is not private.
	**/
	public static function privateIn(directory:String):FileWorkspaceCredentialStore {
		if (directory == null || directory.length == 0)
			throw "The credential folder is not set";
		// `Files.createPrivateDirectory` tightens an existing user-owned directory's mode; `privateIn` refuses one others can already read.
		if (Sys.systemName() != "Windows") {
			var info = try FileSystem.stat(directory) catch (_:Dynamic) null;
			if (info != null && (info.mode & 63) != 0)
				throw "The credential folder " + directory + " cannot be made readable only by this user";
		}
		switch Files.createPrivateDirectory(directory) {
			case Ok(_):
			case Err(_): throw "The credential folder " + directory + " cannot be made readable only by this user";
		}
		return new FileWorkspaceCredentialStore(directory);
	}

	public function read(account:String):Null<Bytes> {
		var path = pathFor(account);
		if (!FileSystem.exists(path))
			return null;
		var text = StringTools.trim(sys.io.File.getContent(path));
		return text.length == 0 ? null : fromHex(text);
	}

	public function write(account:String, secret:Bytes):Void {
		if (secret == null || secret.length == 0)
			throw "credential secret must contain at least one byte";
		var path = pathFor(account);
		if (Sys.systemName() != "Windows")
			preparePrivateFile(path);
		core.LocalFiles.writeAtomic(path, toHex(secret) +"\n");
	}

	/**
		Leaves `path` an empty or existing file with mode 0600, whose mode the atomic write then gives its replacement:
		`LocalFiles.writeAtomic` creates a new file 0666 less the umask (0644 in exohost and the editor) and keeps only an
		existing file's mode. A secret file another build left readable by others is removed and made again. On Windows a
		file is kept private by the user-only entries it inherits from the folder.
	**/
	static function preparePrivateFile(path:String):Void {
		switch FileLock.tryAcquire(path) {
			case Ok(lock):
				if (lock == null)
					throw "Could not create the credential file " + path;
				lock.release();
				return;
			case Err(_):
		}
		if (FileSystem.exists(path) && FileSystem.isDirectory(path))
			throw "The credential file " + path + " cannot be made readable only by this user";
		try FileSystem.deleteFile(path) catch (_:Dynamic) {}
		switch FileLock.tryAcquire(path) {
			case Ok(lock):
				if (lock == null)
					throw "Could not create the credential file " + path;
				lock.release();
			case Err(_):
				throw "The credential file " + path + " cannot be made readable only by this user";
		}
	}

	function pathFor(account:String):String
		return Path.join([directory, Sha256.encode("com.exosuit.workspace-relay\n" + account).substr(0, 32) + ".secret"]);

	static function toHex(bytes:Bytes):String {
		var digits = "0123456789abcdef";
		var out = new StringBuf();
		for (index in 0...bytes.length) {
			out.addChar(digits.charCodeAt(bytes.get(index) >> 4));
			out.addChar(digits.charCodeAt(bytes.get(index) & 15));
		}
		return out.toString();
	}

	static function fromHex(text:String):Bytes {
		if (text.length % 2 != 0)
			throw "Invalid credential file";
		var bytes = Bytes.alloc(text.length >> 1);
		for (index in 0...bytes.length) {
			var high = digit(text.charCodeAt(index * 2)), low = digit(text.charCodeAt(index * 2 + 1));
			if (high < 0 || low < 0)
				throw "Invalid credential file";
			bytes.set(index, high * 16 + low);
		}
		return bytes;
	}

	static function digit(code:Null<Int>):Int {
		if (code == null)
			return -1;
		if (code >= 48 && code <= 57)
			return code - 48;
		if (code >= 97 && code <= 102)
			return code - 87;
		return -1;
	}
}
