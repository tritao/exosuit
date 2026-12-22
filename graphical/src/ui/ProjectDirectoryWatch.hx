package ui;

import haxeon.platform.event.EventPump;
import haxeon.platform.system.FileWatch;
import haxeon.platform.system.FileWatchEvent;
import workspace.ProjectWatch;

/**
	A project index's change watch (workspace.ProjectWatch) on a native file watch: the project rescans when something
	under its root or its links changes instead of every few seconds while the window is idle.
**/
class ProjectDirectoryWatch implements ProjectWatch {
	final watch:FileWatch;
	final changed:Null<String>->Void;
	var stopped:Bool = false;

	/** A watch reporting to `changed` on the event pump's thread, or null where the system cannot watch. */
	public static function open(events:EventPump, changed:Null<String>->Void):Null<ProjectWatch> {
		var created:Null<ProjectDirectoryWatch> = null;
		switch FileWatch.create(events, event -> if (created != null) created.onEvent(event)) {
			case Ok(watch): created = new ProjectDirectoryWatch(watch, changed);
			case Err(_):
		}
		return created;
	}

	function new(watch:FileWatch, changed:Null<String>->Void) {
		this.watch = watch;
		this.changed = changed;
	}

	public function add(path:String):Bool
		return !stopped && watch.add(path, true).isOk();

	public function exclude(path:String):Void
		if (!stopped) _ = watch.exclude(path);

	public function active():Bool
		return !stopped && !watch.isDisposed();

	public function dispose():Void {
		stopped = true;
		watch.dispose();
	}

	function onEvent(event:FileWatchEvent):Void {
		if (stopped) return;
		switch event {
			case Changed(path, _): changed(path);
			case Rescan | Lost(_): changed(null);
			case Failed(_):
				// The watch disposed itself; the project polls again and rescans once to catch up.
				stopped = true;
				changed(null);
		}
	}
}
