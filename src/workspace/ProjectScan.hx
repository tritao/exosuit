package workspace;

import jobs.JobTask;
import core.LocalFiles.DirectoryEntry;
import sys.thread.Lock;
import sys.thread.Mutex;

private typedef DirectoryRead = {result:Null<{identity:String, entries:Array<DirectoryEntry>}>, error:Null<String>};
/** A directory for the reader: its path, and its identity when it follows from its parent's (null: resolve it). */
private typedef DirectoryRequest = {path:String, identity:Null<String>};

class ProjectScan implements JobTask {
	/** Directories the reader thread may list ahead of the one being merged. */
	static inline final READ_AHEAD = 64;

	public final generation:Int;
	public final tree:ProjectNode;
	public final files:Array<ProjectNode> = [];
	public var complete(default, null):Bool = false;
	/**
		What the scan found, as a short digest of every path in scan order: a rescan compares it with the last one to tell
		whether anything changed. Joining the paths instead made a string as long as the whole index (7.8 MB for a checkout
		with haxeon's sources) on every background rescan, and the project kept the last one.
	**/
	public var snapshot(default, null):String = "";
	public final startedAt:Float = Sys.time();
	final owner:Project;
	final fileSystem:FileSystemService;
	final ignored:Map<String, Bool>;
	final directories:Array<ProjectNode>;
	/**
		Each directory's identity (what `seen` keys, to visit a directory reached through a link once) when it is known
		without asking the file system, by index in `directories`; null for the root and for links, which the reader
		resolves. A plain directory's identity is its parent's and its name: resolving every directory's (FileSystemService
		.normalize, which on Windows asks the system for the on-disk spelling) was most of a background rescan's
		allocation.
	**/
	final identities:Array<Null<String>>;
	var pathCount:Int = 0;
	var digestFnv:Int = 0x811c9dc5;
	var digestDjb:Int = 5381;
	final seen:Map<String, Bool> = [];
	var cursor:Int = 0;
	var cancelled:Bool = false;
	var pendingDirectory:Null<ProjectNode>;
	var pendingEntries:Array<DirectoryEntry> = [];
	/** The identity of `pendingDirectory`, once read: its children's follow from it. */
	var pendingIdentity:Null<String>;
	var entryCursor:Int = 0;
	var directoryReadPending:Bool = false;
	// Directories are queued for the reader thread in scan order; the reader lists each once and leaves the result for
	// the scan step that merges that directory.
	var queued:Int = 0;
	final readRequest:Lock = new Lock();
	final readComplete:Lock = new Lock();
	final readState:Mutex = new Mutex();
	final readQueue:Array<DirectoryRequest> = [];
	final readResults:Map<String, DirectoryRead> = [];
	var readerStarted:Bool = false;
	var readerStopped:Bool = false;
	var readerUnavailable:Bool = false;
	var readerFailure:Null<String>;

	public function new(owner:Project, generation:Int, fileSystem:FileSystemService, ignored:Map<String, Bool>) {
		this.owner = owner;
		this.generation = generation;
		this.fileSystem = fileSystem;
		this.ignored = ignored;
		tree = new ProjectNode(owner.name, owner.root, true, 0, true);
		directories = [tree];
		identities = [null];
	}

	public function step():Bool {
		if (cancelled || complete) return true;
		var deadline = Sys.time() + 0.002;
		if (pendingDirectory == null) {
			if (cursor >= directories.length) {
				finish();
				return true;
			}
			var nextDirectory = directories[cursor++];
			pendingDirectory = nextDirectory;
			pendingIdentity = null;
			entryCursor = 0;
			pendingEntries = [];
			directoryReadPending = true;
			queueReads();
		}
		var node:ProjectNode = cast pendingDirectory;
		if (directoryReadPending) {
			if (readerUnavailable) {
				owner.scanFailed(generation, node.path, readerFailure);
				finish();
				return true;
			}
			var read = takeRead(node.path, deadline);
			if (read == null) return false;
			directoryReadPending = false;
			if (read.error != null) owner.scanFailed(generation, node.path, read.error);
			if (read.result != null && !seen.exists(read.result.identity)) {
				seen.set(read.result.identity, true);
				pendingIdentity = read.result.identity;
				pendingEntries = read.result.entries;
			}
		}
		var processed = 0;
		// A large directory must yield before the scheduler's time budget can
		// be checked. Never perform all of its file-status calls in one step.
		while (entryCursor < pendingEntries.length && processed < 16) {
			var entry = pendingEntries[entryCursor++];
			processed++;
			if (!ignored.exists(entry.name)) {
				var path = fileSystem.join(node.path, entry.name);
				var child = new ProjectNode(entry.name, path, entry.isDirectory, node.depth + 1);
				node.children.push(child);
				addToDigest(path);
				if (entry.isDirectory) {
					// Before the reader can list it, so a watch over the link misses nothing the scan reads.
					if (entry.isLink) owner.scanFoundLink(generation, path);
					directories.push(child);
					identities.push(entry.isLink ? null : childIdentity(cast pendingIdentity, entry.name));
				} else files.push(child);
			} else if (entry.isDirectory) owner.scanFoundIgnored(generation, fileSystem.join(node.path, entry.name));
			if (Sys.time() >= deadline) break;
		}
		owner.publishScan(this, false);
		if (entryCursor < pendingEntries.length) return false;
		node.loaded = true;
		pendingDirectory = null;
		pendingEntries = [];
		if (cursor >= directories.length) {
			finish();
			return true;
		}
		return false;
	}

	function finish():Void {
		stopReader();
		snapshot = pathCount + ":" + digestFnv + ":" + digestDjb;
		complete = true;
		owner.publishScan(this, true);
	}

	/** What `FileSystemService.normalize` answers for `name` in the directory `parent` names, when it is no link. */
	static function childIdentity(parent:String, name:String):String
		return StringTools.endsWith(parent, "/") ? parent + name : parent + "/" + name;

	/** Two 32-bit hashes (FNV-1a and djb2) of the paths and their separators, which a changed index changes. */
	function addToDigest(path:String):Void {
		var fnv = digestFnv, djb = digestDjb;
		for (i in 0...path.length) {
			var code = StringTools.fastCodeAt(path, i);
			fnv = (fnv ^ code) * 16777619;
			djb = ((djb << 5) + djb) ^ code;
		}
		digestFnv = (fnv ^ 10) * 16777619;
		digestDjb = ((djb << 5) + djb) ^ 10;
		pathCount++;
	}

	/** Hands the reader the directories found so far, up to READ_AHEAD past the one being merged. */
	function queueReads():Void {
		if (readerUnavailable) return;
		if (!readerStarted) {
			try {
				core.Threads.start("exo.scan.reader", directoryReaderLoop);
				readerStarted = true;
			} catch (error:Dynamic) {
				readerUnavailable = true;
				readerFailure = "Could not start project scan worker: " + Std.string(error);
				return;
			}
		}
		var limit = cursor - 1 + READ_AHEAD;
		if (queued >= directories.length || queued >= limit) return;
		readState.acquire();
		while (queued < directories.length && queued < limit) {
			readQueue.push({path: directories[queued].path, identity: identities[queued]});
			queued++;
		}
		readState.release();
		readRequest.release();
	}

	/** The reader's listing of `path`, waiting for it no later than `deadline`; null if it is not ready yet. */
	function takeRead(path:String, deadline:Float):Null<DirectoryRead> {
		while (true) {
			readState.acquire();
			var read = readResults.get(path);
			if (read != null) readResults.remove(path);
			readState.release();
			if (read != null) return read;
			var remaining = deadline - Sys.time();
			if (remaining <= 0 || !readComplete.wait(remaining)) return null;
		}
	}

	function directoryReaderLoop():Void {
		while (true) {
			readRequest.wait();
			while (true) {
				readState.acquire();
				var stop = readerStopped;
				var request = stop || readQueue.length == 0 ? null : readQueue.shift();
				readState.release();
				if (stop) return;
				if (request == null) break;
				var read:DirectoryRead = {result: null, error: null};
				try read.result = fileSystem.scanDirectory(request.path, request.identity)
				catch (failure:Dynamic) read.error = Std.string(failure);
				readState.acquire();
				readResults.set(request.path, read);
				readState.release();
				readComplete.release();
			}
		}
	}

	function stopReader():Void {
		readState.acquire();
		readerStopped = true;
		readQueue.truncate(0);
		readResults.clear();
		readState.release();
		if (readerStarted) readRequest.release();
	}

	public function cancel():Void {
		cancelled = true;
		stopReader();
	}
}
