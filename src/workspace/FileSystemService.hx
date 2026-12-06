package workspace;

import haxe.io.Bytes;
import sys.FileSystem;
import core.LocalFiles.DirectoryEntry;
import sys.io.File;

class FileSystemService implements EditorFileSystem {
	static final WINDOWS = Sys.systemName() == "Windows";

	public function new() {}

	public function normalize(path:String):String {
		// A Windows path may use either separator (a native dialog's are backslashes); the parent is found at the last of them.
		if (WINDOWS)
			path = StringTools.replace(path, "\\", "/");
		if (!FileSystem.exists(path)) {
			var separator = path.lastIndexOf("/"), parent = separator < 0 ? "." : path.substring(0, separator), name = path.substring(separator + 1);
			if (parent.length == 0) parent = "/";
			// "C:" alone is the drive's working directory, not its root.
			if (WINDOWS && parent.length == 2 && parent.charAt(1) == ":") parent += "/";
			if (name.length == 0 || name == "." || name == ".." || !FileSystem.isDirectory(parent)) throw 'Invalid destination "$path"';
			return join(normalize(parent), name);
		}
		var value = StringTools.replace(core.LocalFiles.fullPath(path), "\\", "/");
		while (value.length > 1 && StringTools.endsWith(value, "/")) value = value.substring(0, value.length - 1);
		return value;
	}

	public function exists(path:String):Bool
		return FileSystem.exists(path);

	public function isDirectory(path:String):Bool
		return FileSystem.isDirectory(path);

	public function entries(path:String):Array<String> {
		var values = FileSystem.readDirectory(path);
		if (values == null) throw 'Could not read directory "$path"';
		values.sort(Reflect.compare);
		return values;
	}

	/**
		Resolves directory identity and child kinds in one enumeration. `known` is the identity when the caller already
		has it (a plain directory's is its parent's and its name): resolving it is the costly part of a listing on Windows
		(`LocalFiles.fullPath` asks the system for the on-disk spelling).
	**/
	public function scanDirectory(path:String, ?known:String):{identity:String, entries:Array<DirectoryEntry>} {
		var identity = known != null ? known : normalize(path);
		var entries = core.LocalFiles.readDirectoryEntries(path);
		entries.sort(function(left, right) return Reflect.compare(left.name, right.name));
		return {identity: identity, entries: entries};
	}

	public function join(parent:String, name:String):String
		return parent + "/" + name;

	public function read(path:String):String
		return TextFileContent.decode(File.getBytes(path), path);

	public function stamp(path:String):Null<FileStamp> {
		var metadata = core.LocalFiles.metadata(path);
		return metadata == null ? null : new FileStamp(metadata.size, metadata.modified, metadata.changed);
	}

	public function readBytes(path:String):Bytes
		return File.getBytes(path);

	/**
		Reads `path` into the start of `into` without allocating its content: the byte count, or -1 when the file does not
		fit (`into` is full). Throws when it cannot be read. A workspace search reads every file of a folder with one buffer.
	**/
	public function readInto(path:String, into:Bytes):Int {
		var file = switch std.fs.FileHandle.open(path, std.fs.OpenMode.Read) {
			case Ok(opened): opened;
			case Err(error): throw 'Could not read "$path": ${error.describe()}';
		};
		var total = 0, failure:Null<String> = null;
		while (total < into.length) {
			switch file.read(into, total, into.length - total) {
				case Ok(0): break;
				case Ok(count): total += count;
				case Err(error): failure = 'Could not read "$path": ${Std.string(error)}'; break;
			}
		}
		file.dispose();
		if (failure != null) throw failure;
		return total == into.length ? -1 : total;
	}

	public function writeAtomic(path:String, content:String):Bool {
		try {
			core.LocalFiles.writeAtomic(path, content);
			return true;
		} catch (error:Dynamic) {
			return false;
		}
	}

	public function createFile(path:String):Bool {
		try {
			core.LocalFiles.create(path, "");
			return true;
		} catch (error:Dynamic) {
			return false;
		}
	}

	public function createFolder(path:String):Bool {
		if (exists(path)) return false;
		try FileSystem.createDirectory(path) catch (_:Dynamic) return false;
		return exists(path) && isDirectory(path);
	}

	public function rename(path:String, destination:String):Bool {
		if (!exists(path) || exists(destination)) return false;
		try {
			FileSystem.rename(path, destination);
			return exists(destination) && !exists(path);
		} catch (error:Dynamic) {
			return false;
		}
	}

	public function deleteFile(path:String):Bool {
		if (!exists(path) || isDirectory(path)) return false;
		// Answers false when it cannot, as rename does (haxeon's deleteFile throws then).
		try FileSystem.deleteFile(path) catch (_:Dynamic) return false;
		return !exists(path);
	}
}
