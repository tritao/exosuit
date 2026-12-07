package workspace;

import jobs.JobHandle;
import jobs.JobScheduler;
import workspace.ProjectWatch.ProjectWatches;

class Project {
	public final root:String;
	public final name:String;
	public var tree(default, null):ProjectNode;
	public var settings(default, null):Null<config.Preferences>;
	public final diagnostics:Array<String> = [];
	final fileSystem:FileSystemService;
	final scheduler:JobScheduler;
	var ignored:Map<String, Bool> = [];
	var indexedFiles:Array<ProjectNode> = [];
	var snapshot:String = "";
	var scan:Null<ProjectScan>;
	var scanHandle:Null<JobHandle>;
	var scanGeneration:Int = 0;
	var indexComplete:Bool = false;
	var nextRescanAt:Float = 0.0;
	var changedSincePoll:Bool = false;
	var requestedExpanded:Map<String, Bool> = [];
	var releaseSettings:Null<Void->Void>;
	/** Where this project's change watch comes from (the workspace's), if anywhere. */
	final watches:Null<ProjectWatches>;
	/**
		While set and active, the project rescans when it reports a change instead of every few seconds. It watches the
		root and each link the scan follows (a recursive watch does not follow links), and leaves out the directories
		the scan ignores.
	**/
	var watch:Null<ProjectWatch>;
	/** The host's watch could not be opened or stopped: poll from then on. */
	var watchUnavailable:Bool = false;
	/** A change was reported (or a watch armed after the scan began) since the current scan started. */
	var changeReported:Bool = false;
	/** The links and the ignored directories the watch was told about, keyed by PathKey with the scan generation that last saw them. */
	final watchedLinks:Map<String, {path:String, generation:Int}> = [];
	final excludedDirectories:Map<String, Int> = [];

	public function new(path:String, fileSystem:FileSystemService, scheduler:JobScheduler, ?ignoredNames:Array<String>,
			?watches:ProjectWatches) {
		this.fileSystem = fileSystem;
		this.scheduler = scheduler;
		this.watches = watches;
		root = fileSystem.normalize(path);
		if (!fileSystem.exists(root) || !fileSystem.isDirectory(root)) throw 'project root is not a directory: "$root"';
		var separator = root.lastIndexOf("/");
		name = separator < 0 ? root : root.substring(separator + 1);
		tree = new ProjectNode(name, root, true, 0, true);
		requestedExpanded.set(root, true);
		setIgnored(ignoredNames == null ? [] : ignoredNames);
		if (scan != null) scan.step();
	}

	public function setIgnored(names:Array<String>):Void {
		ignored = [];
		for (name in [".git", ".hg", ".svn", ".devstack", ".pragtical", "build", "out", "node_modules"]) ignored.set(name, true);
		for (name in names) ignored.set(name, true);
		// The watch leaves out what was ignored before; a new one learns the new set from the scan.
		closeWatch();
		ensureWatch();
		startScan();
	}

	public function setSettings(service:config.Preferences):Void {
		if (releaseSettings != null) releaseSettings();
		settings = service;
		releaseSettings = service.subscribe(value -> setIgnored(value.excludedNames));
	}

	function startScan():Void {
		changeReported = false;
		scanGeneration++;
		var next = new ProjectScan(this, scanGeneration, fileSystem, ignored);
		scan = next;
		if (scanHandle == null) scanHandle = scheduler.schedule(next); else scanHandle = scheduler.replace(scanHandle, next);
	}

	public function publishScan(source:ProjectScan, finished:Bool):Void {
		if (source.generation != scanGeneration) return;
		// Only the first scan shows its progress. A rescan replaces the complete index and tree when it finishes, so
		// file lists and the explorer never shrink back to a partial scan.
		if (!finished && indexComplete) return;
		if (tree != source.tree) {
			tree = source.tree;
			applyExpanded(tree);
		}
		// The scan owns this append-only array; files() still returns a snapshot
		// to callers. Copying the entire index after every step is quadratic.
		indexedFiles = source.files;
		if (finished) {
			pruneWatchPaths(source.generation);
			applyExpanded(tree);
			changedSincePoll = source.snapshot != snapshot;
			snapshot = source.snapshot;
			indexComplete = true;
			// Polling rescans keep background scanning to about a fifth of one core, however large the project.
			var now = Sys.time();
			nextRescanAt = now + Math.max(2.0, 4.0 * (now - source.startedAt));
		}
	}

	public function scanFailed(generation:Int, path:String, detail:String):Void {
		if (generation == scanGeneration) diagnostics.push('Could not scan "$path": $detail');
	}

	/**
		`immediate` rescans as soon as the previous scan is done, for callers that just changed files themselves. A
		periodic poll rescans when the watch reported a change, or without a watch every few seconds; either way no
		sooner than `nextRescanAt`.
	**/
	public function pollChanges(directoryBudget:Int, immediate:Bool = true):Bool {
		if (settings != null) settings.reload();
		var changed = changedSincePoll;
		changedSincePoll = false;
		ensureWatch();
		var current = watch;
		if (current != null && !current.active()) {
			// It stopped reporting: catch up on what it may have missed, then poll.
			closeWatch();
			watchUnavailable = true;
			changeReported = true;
		}
		if (scan != null && scan.complete
			&& (immediate || (watch == null || changeReported) && Sys.time() >= nextRescanAt)) startScan();
		return changed;
	}

	/** Whether a change watch tells this project when to rescan (it polls otherwise). */
	public function watching():Bool
		return watch != null;

	/** Opens the host's watch over the root, when there is one and this project has none yet. */
	function ensureWatch():Void {
		if (watch != null || watchUnavailable || watches == null) return;
		var open = watches.open;
		if (open == null) return;
		var opened = watches.opened(open(root, watchChanged));
		if (opened == null || !opened.add(root)) {
			if (opened != null) opened.dispose();
			watchUnavailable = true;
			return;
		}
		watch = opened;
		// Armed after a scan began: what changed before then is only found by scanning again.
		if (scan != null) changeReported = true;
	}

	function closeWatch():Void {
		if (watch != null) watch.dispose();
		watch = null;
		watchedLinks.clear();
		excludedDirectories.clear();
	}

	function watchChanged(path:Null<String>):Void {
		var current = watch;
		if (current == null) return;
		if (path != null && handleIgnoredChange(current, path)) return;
		changeReported = true;
	}

	/**
		Whether `path` (under the root or a watched link) is in a directory the scan ignores, or is one. When it is a
		newly created ignored directory not yet excluded from `current`, excludes it so it stops waking the watch.
	**/
	function handleIgnoredChange(current:ProjectWatch, path:String):Bool {
		// Relative to the innermost base the path is under: a link's own names count from the link.
		var base = root;
		var inside:Null<String> = PathKey.relative(root, path);
		for (link in watchedLinks) {
			var relative = PathKey.relative(link.path, path);
			if (relative != null && (inside == null || relative.length < inside.length)) {
				base = link.path;
				inside = relative;
			}
		}
		if (inside == null || inside == "") return false;
		var parts = inside.split("/");
		for (i in 0...parts.length) {
			if (!ignored.exists(parts[i])) continue;
			var suffix = parts.slice(0, i + 1).join("/");
			var dir = StringTools.endsWith(base, "/") ? base + suffix : fileSystem.join(base, suffix);
			var key = PathKey.of(dir);
			if (!excludedDirectories.exists(key) && (i < parts.length - 1 || fileSystem.exists(dir) && fileSystem.isDirectory(dir))) {
				excludedDirectories.set(key, scanGeneration);
				current.exclude(dir);
			}
			return true;
		}
		return false;
	}

	/** Drops links and ignored directories the completed scan no longer found. */
	function pruneWatchPaths(generation:Int):Void {
		for (key in [for (key in watchedLinks.keys()) key]) {
			var link = watchedLinks.get(key);
			if (link == null || link.generation != generation) watchedLinks.remove(key);
		}
		for (key in [for (key in excludedDirectories.keys()) key])
			if (excludedDirectories.get(key) != generation) excludedDirectories.remove(key);
	}

	/** The scan of `generation` follows the link `path`: watch what is under it too. */
	public function scanFoundLink(generation:Int, path:String):Void {
		var current = watch;
		if (current == null || generation != scanGeneration) return;
		var key = PathKey.of(path);
		var existing = watchedLinks.get(key);
		if (existing != null) {
			existing.generation = generation;
			return;
		}
		watchedLinks.set(key, {path: path, generation: generation});
		if (!current.add(path)) {
			closeWatch();
			watchUnavailable = true;
		}
	}

	/** The scan of `generation` skipped the ignored directory `path`: its changes need not wake the project. */
	public function scanFoundIgnored(generation:Int, path:String):Void {
		var current = watch;
		if (current == null || generation != scanGeneration) return;
		var key = PathKey.of(path);
		var known = excludedDirectories.exists(key);
		excludedDirectories.set(key, generation);
		if (known) return;
		current.exclude(path);
	}

	public function cancelIndex():Void {
		closeWatch();
		watchUnavailable = true;
		if (releaseSettings != null) releaseSettings();
		releaseSettings = null;
		if (scanHandle != null) scheduler.cancel(scanHandle);
		scan = null;
		scanHandle = null;
	}

	public function toggle(node:ProjectNode):Void {
		if (!node.directory) return;
		node.toggle();
		if (node.expanded) requestedExpanded.set(node.path, true); else requestedExpanded.remove(node.path);
	}

	public function visibleNodes():Array<ProjectNode> {
		var result:Array<ProjectNode> = [];
		appendVisible(tree, result);
		return result;
	}

	public function files():Array<ProjectNode> return indexedFiles.copy();
	public function fileCount():Int return indexedFiles.length;
	public function indexGeneration():Int return scanGeneration;
	/** True until the first scan completes; later rescans keep serving the last complete index. */
	public function indexing():Bool return !indexComplete;

	public function expandedPaths():Array<String> {
		var result:Array<String> = [];
		for (path in requestedExpanded.keys()) result.push(path);
		result.sort(Reflect.compare);
		return result;
	}

	public function restoreExpanded(paths:Array<String>):Void {
		for (path in paths) requestedExpanded.set(path, true);
		applyExpanded(tree);
	}

	function applyExpanded(node:ProjectNode):Void {
		if (node.directory && requestedExpanded.exists(node.path) && !node.expanded) node.toggle();
		for (child in node.children) applyExpanded(child);
	}

	function appendVisible(node:ProjectNode, result:Array<ProjectNode>):Void {
		result.push(node);
		if (node.directory && node.expanded)
			for (child in node.children) appendVisible(child, result);
	}
}
