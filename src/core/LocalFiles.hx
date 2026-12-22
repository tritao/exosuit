package core;

import haxe.io.Bytes;
import std.fs.Files;
import sys.FileSystem;

/**
	The runtime's no-replace atomic publish (native/runtime/fs.c): `content` goes to a temporary beside `path`, reaches the
	disk, and is linked (POSIX) or moved (Windows) into place only when nothing is there. std.fs keeps it internal and its
	public `Files.create` writes the final path in place, so it is bound here as Exosuit binds other runtime natives.
**/
@:hlNative("haxeon_runtime", "__fs_write_atomic")
extern function nativeWriteAtomic(root:Null<runtime.NativeHandle<"hx_fs_root">>, path:String,
	content:std.bytes.Bytes, replace:Bool):Bool;

/**
	What Exosuit read and wrote through haxeon's additions to `sys.FileSystem` and `sys.io.AtomicFile`, which haxeon took
	out of Haxe's names (its ADR 0007): the same calls, on `std.fs` and Haxe's own `FileSystem.stat`. Each throws where
	those did, and `metadata` answers null where it did.
**/
class LocalFiles {
	static final windows = Sys.systemName() == "Windows";

	/**
		`path` as an absolute path, spelled as on disk on Windows (backslashes, drive letter upper case, each name in its
		on-disk case), as HashLink's `sys.FileSystem.fullPath` answered before haxeon ran it on std.fs (491e56bac), where
		Windows only joins the working directory and keeps the caller's separators. Exosuit keys documents, roots and
		repositories by this spelling, so `c:/x` and `C:\X` must answer the same, and compares it with the paths other
		programs report (a Codex thread's cwd). Links and junctions are kept as written, as before: when the on-disk path
		differs by more than case (a link on the way, a mapped drive), only the drive letter and separators change.
	**/
	public static function fullPath(path:String):Null<String> {
		var found = FileSystem.fullPath(path);
		if (!windows || found == null) return found;
		var full = StringTools.replace(found, "/", "\\");
		switch Files.canonical(full) {
			case Ok(canonical):
				var onDisk = StringTools.replace(canonical.toString(), "/", "\\");
				if (comparable(onDisk) == comparable(full)) return onDisk;
			case Err(_):
		}
		var code = full.charCodeAt(0);
		return full.length >= 2 && full.charCodeAt(1) == ":".code && code >= "a".code && code <= "z".code
			? full.charAt(0).toUpperCase() + full.substr(1) : full;
	}

	static function comparable(path:String):String {
		var value = StringTools.replace(path, "/", "\\").toLowerCase();
		while (value.length > 3 && StringTools.endsWith(value, "\\")) value = value.substring(0, value.length - 1);
		return value;
	}

	/** Replaces the file `path`, or creates it, with `content`'s UTF-8 bytes in one step. Throws when it cannot. */
	public static function writeAtomic(path:String, content:String):Void
		switch Files.writeAtomic(path, Bytes.ofString(content)) {
			case Ok(_):
			case Err(error): throw 'Could not atomically write "$path": ${error.describe()}';
		}

	/** Replaces the file `path`, or creates it, with `content` in one step. Throws when it cannot. */
	public static function writeAtomicBytes(path:String, content:Bytes):Void
		switch Files.writeAtomic(path, content) {
			case Ok(_):
			case Err(error): throw 'Could not atomically write "$path": ${error.describe()}';
		}

	/**
		Creates the file `path` holding `content` unless something is there, in one step as sys.io.AtomicFile.create did:
		a reader or a crash sees no file or the whole one, never part of it. Throws when it cannot, or when one is there.
	**/
	public static function createBytes(path:String, content:Bytes):Void
		if (!nativeWriteAtomic(null, (path : std.fs.Path).toString(), content, false))
			throw FileSystem.exists(path) ? 'Could not create "$path": something is already there' : 'Could not create "$path"';

	/** `createBytes` with `content`'s UTF-8 bytes. */
	public static function create(path:String, content:String):Void
		createBytes(path, Bytes.ofString(content));

	/** Size and change times of `path`, enough to tell whether a file changed, or null when it is unavailable. */
	public static function metadata(path:String):Null<FileMetadata> {
		var stat = try FileSystem.stat(path) catch (_:Dynamic) null;
		return stat == null ? null : new FileMetadata(stat.size, Std.int(stat.mtime.getTime() / 1000),
			Std.int(stat.ctime.getTime() / 1000));
	}

	/**
		The entries of the directory `path` and whether each is a directory, following a symbolic link (or a junction on
		Windows), and whether it is one. Throws when it cannot be read.
	**/
	public static function readDirectoryEntries(path:String):Array<DirectoryEntry>
		return switch Files.list(path) {
			case Ok(entries): [for (entry in entries) switch entry.kind {
					case Directory: new DirectoryEntry(entry.name, true);
					case SymbolicLink: new DirectoryEntry(entry.name, FileSystem.isDirectory(path + "/" + entry.name), true);
					case _: new DirectoryEntry(entry.name, false);
				}];
			case Err(error): throw 'Could not read directory "$path": ${error.describe()}';
		}
}

/** What `LocalFiles.metadata` reads: enough to tell whether a file changed. */
class FileMetadata {
	/** The size, in bytes. */
	public final size:Int;

	/** Last modification time in Unix seconds. */
	public final modified:Int;

	/** Last metadata change time in Unix seconds. */
	public final changed:Int;

	public function new(size:Int, modified:Int, changed:Int) {
		this.size = size;
		this.modified = modified;
		this.changed = changed;
	}
}

/** One entry of a directory, as `LocalFiles.readDirectoryEntries` lists it. */
class DirectoryEntry {
	/** The entry's name, without the directory's path. */
	public final name:String;

	/** Whether the entry is a directory. */
	public final isDirectory:Bool;

	/** Whether the entry is a symbolic link or a junction (`isDirectory` says what it points to). */
	public final isLink:Bool;

	public function new(name:String, isDirectory:Bool, isLink:Bool = false) {
		this.name = name;
		this.isDirectory = isDirectory;
		this.isLink = isLink;
	}
}
