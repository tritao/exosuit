package workspace;

/**
	A change watch over one project's directories, which a host that can watch the file system gives a project (the
	window's ui.ProjectDirectoryWatch). While it is active the project rescans when it reports a change instead of
	polling: a rescan lists every directory again and allocates tens of megabytes for a large checkout.
**/
interface ProjectWatch {
	/** Watches `path` and everything under it (the root, and each link the scan follows); false when it cannot. */
	function add(path:String):Bool;

	/** Leaves `path` and everything under it out (a directory the project ignores, such as a build folder). */
	function exclude(path:String):Void;

	/** Whether it still reports changes; once it stops, the project polls again. */
	function active():Bool;

	function dispose():Void;
}

/**
	Where a workspace's projects get their watches: the host sets `open` once it can watch, and each project opens its
	own the next time it polls. `open` calls `changed` with a changed path, or null when changes were lost.
**/
class ProjectWatches {
	public var open:Null<(root:String, changed:Null<String>->Void) -> Null<ProjectWatch>> = null;
	final live:Array<ProjectWatch> = [];

	public function new() {}

	/** Keeps `watch` (what `open` answered) to close it in `stop`. */
	public function opened(watch:Null<ProjectWatch>):Null<ProjectWatch> {
		if (watch != null) {
			for (other in live.copy()) if (!other.active()) live.remove(other);
			live.push(watch);
		}
		return watch;
	}

	/** Closes every watch opened and opens no more (the host is going away); the projects poll again. */
	public function stop():Void {
		open = null;
		for (watch in live) watch.dispose();
		live.truncate(0);
	}
}
