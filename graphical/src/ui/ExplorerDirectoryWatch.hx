package ui;

import haxeon.platform.event.EventPump;
import haxeon.platform.system.FileWatch;
import haxeon.platform.system.FileWatchEvent;

/** Observes visited directories so stable explorers need no filesystem scans. */
class ExplorerDirectoryWatch {
	final model:DirectoryTreeModel;
	var watch:Null<FileWatch>;
	/** The directories registered, by `FileWatch.pathKey`, until the watch reports one lost. */
	final registered:Map<String, Bool> = [];

	public function new(model:DirectoryTreeModel, events:EventPump) {
		this.model = model;
		switch FileWatch.create(events, onEvent) {
			case Ok(created):
				watch = created;
				model.observeDirectory = addDirectory;
				for (path in model.visitedDirectories()) addDirectory(path);
				model.watchChanges = watch != null;
			case Err(_):
				// Platforms without file watching keep the polling fallback.
				dispose();
		}
	}

	function onEvent(event:FileWatchEvent):Void {
		switch event {
			case Changed(_, _) | Rescan: model.markChanged();
			case Lost(path):
				registered.remove(FileWatch.pathKey(path));
				model.markChanged();
			case Failed(_): dispose();
		}
	}

	function addDirectory(path:String):Void {
		var current = watch;
		if (current == null) return;
		var key = FileWatch.pathKey(path);
		if (registered.exists(key)) return;
		switch current.add(path, false) {
			case Ok(_):
				registered.set(key, true);
			case Err(_):
				// Unsupported paths retain the polling fallback.
				dispose();
				return;
		}
		// Rescan this listing after registration to close the initial-read/watch gap.
		model.refreshDirectory(path);
	}

	public function dispose():Void {
		model.watchChanges = false;
		model.observeDirectory = null;
		if (watch != null) watch.dispose();
		watch = null;
		registered.clear();
	}
}
