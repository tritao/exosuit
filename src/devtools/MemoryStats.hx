package devtools;

/**
	The HashLink GC's counters, for measuring memory use from outside (docs/benchmarks/memory). The window answers them
	to `exosuitctl call exosuit.memory`; a workspace service writes them to `<EXOSUIT_MEMORY_STATS>/service-<pid>.json`
	every few seconds when that variable names a folder. Nothing runs unless asked.
**/
class MemoryStats {
	/** The counters now; `collect` runs a full collection first, so the counters show what is retained. */
	public static function sample(collect:Bool = false):Dynamic {
		if (collect) hl.Gc.major();
		var stats = hl.Gc.stats();
		return {
			pid: Sys.getPid(),
			at: Sys.time(),
			heapBytes: hl.Gc.heapBytes(),
			allocatedBytes: hl.Gc.totalAllocated(),
			allocations: stats.allocationCount,
			collections: hl.Gc.collections(),
			markMicros: hl.Gc.markMicros()
		};
	}

	/**
		The allocation census over an interval: `start` begins it (one stack sample per 16 KiB allocated), `dump` stops
		it and writes it to `path` (read with `haxeon heap allocations FILE`). Answers why it refused, or null: the path
		must be absolute and name no existing file, so a control call never writes relative to the window's folder or
		over a file.
	**/
	public static function census(action:String, path:Null<String>):Null<String> {
		switch action {
			case "start":
				hl.Gc.censusStart(16384);
				hl.Gc.censusReset();
			case "dump":
				if (path != null && !haxe.io.Path.isAbsolute(path)) return "census path must be absolute: " + path;
				if (path != null && sys.FileSystem.exists(path)) return "census path already exists: " + path;
				hl.Gc.censusStop();
				if (path != null) hl.Gc.censusDump(path);
			default:
				return "census is start or dump";
		}
		return null;
	}

	final directory:Null<String>;
	var directoryReady = false;
	var next:Float = 0;

	/** With `EXOSUIT_MEMORY_CENSUS_SECONDS` too: the length of each census window, which ends in its own dump. */
	final censusPeriod:Float;
	var censusEnd:Float = -1;
	var censusIndex = 0;

	/**
		A writer for the folder `EXOSUIT_MEMORY_STATS` names; a no-op without it. `EXOSUIT_MEMORY_CENSUS_SECONDS=N` also
		records the allocation census in windows of N seconds, each dumped to `service-<pid>-census-<k>.json` there.
	**/
	public function new() {
		var named = Sys.getEnv("EXOSUIT_MEMORY_STATS");
		directory = named == null || named.length == 0 ? null : named;
		var seconds = Std.parseFloat(Sys.getEnv("EXOSUIT_MEMORY_CENSUS_SECONDS") ?? "");
		censusPeriod = directory == null || Math.isNaN(seconds) || seconds <= 0 ? 0 : seconds;
	}

	function pollCensus(folder:String, now:Float):Void {
		if (censusPeriod <= 0) return;
		if (censusEnd < 0) {
			census("start", null);
			censusEnd = now + censusPeriod;
			return;
		}
		if (now < censusEnd) return;
		// With EXOSUIT_MEMORY_HEAP_CENSUS too, what is alive then (by type, owner and root path) goes to stderr.
		if ((Sys.getEnv("EXOSUIT_MEMORY_HEAP_CENSUS") ?? "") != "") hl.Gc.census("service-" + censusIndex);
		var target = folder;
		if (!haxe.io.Path.isAbsolute(target)) {
			try target = sys.FileSystem.fullPath(target) catch (_:Dynamic) {}
		}
		try census("dump", haxe.io.Path.join([target, "service-" + Sys.getPid() + "-census-" + censusIndex++ + ".json"])) catch (_:Dynamic) {}
		census("start", null);
		censusEnd = now + censusPeriod;
	}

	function ensureDirectory(folder:String):Bool {
		if (directoryReady) return true;
		try {
			if (!sys.FileSystem.exists(folder)) sys.FileSystem.createDirectory(folder);
			directoryReady = true;
			return true;
		} catch (_:Dynamic) {
			return false;
		}
	}

	/** Writes the counters once `period` seconds have passed since the last write; `force` writes now. */
	public function poll(now:Float, force:Bool = false, period:Float = 2.0):Void {
		var folder = directory;
		if (folder == null) return;
		var censusDue = censusPeriod > 0 && (censusEnd < 0 || now >= censusEnd);
		var statsDue = force || now >= next;
		if (!censusDue && !statsDue) return;
		if (!ensureDirectory(folder)) return;
		if (censusDue) pollCensus(folder, now);
		if (!statsDue) return;
		next = now + period;
		try {
			var path = folder + "/service-" + Sys.getPid() + ".json";
			sys.io.File.saveContent(path + ".tmp", haxe.Json.stringify(sample()));
			sys.FileSystem.rename(path + ".tmp", path);
		} catch (_:Dynamic) {
			directoryReady = false;
		}
	}
}
