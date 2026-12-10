package devtools;

import std.fs.Files;

/** Same-user local endpoint. NativeKit requires a private parent directory on Unix. */
class DevToolsEndpoint {
	public static function create():String {
		if (Sys.systemName() == "Windows") return "\\\\.\\pipe\\exosuit-devtools-" + Sys.getPid();
		var base = Sys.getEnv("XDG_RUNTIME_DIR");
		if (base == null || base.length == 0) base = Sys.getEnv("TMPDIR");
		if (base == null || base.length == 0 || base.length > 50) base = "/tmp";
		var directory = base + "/exosuit-devtools-" + Sys.getPid();
		switch Files.createPrivateDirectory(directory) {
			case Ok(_):
			case Err(error): throw "Could not create a private DevTools socket directory: " + error.describe();
		}
		return directory + "/ui.sock";
	}

	public static function cleanup(path:String):Void {
		if (Sys.systemName() != "Windows") {
			try sys.FileSystem.deleteDirectory(haxe.io.Path.directory(path)) catch (_:Dynamic) {}
		}
	}
}
