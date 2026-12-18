package ui;

import haxeon.ui.widgets.collections.TreeView.TreeController;

/**
	Safe `TreeController` wrappers for callers that may run before a `TreeView` has mounted its first frame, while its
	sidebar is hidden, or while a row is not yet visible.
**/
class WorkbenchTreeSafe {
	public static function select(tree:TreeController, key:Null<String>, notify:Bool = true):Bool {
		try {
			tree.select(key, notify);
			return true;
		} catch (_:Dynamic) {
			return false;
		}
	}

	public static function scrollTo(tree:TreeController, key:String):Bool {
		try {
			tree.scrollTo(key);
			return true;
		} catch (_:Dynamic) {
			return false;
		}
	}

	public static function scrollIntoView(tree:TreeController, key:String):Bool {
		try {
			tree.scrollIntoView(key);
			return true;
		} catch (_:Dynamic) {
			return false;
		}
	}

	public static function isExpanded(tree:TreeController, key:String):Bool {
		try {
			return tree.isExpanded(key);
		} catch (_:Dynamic) {
			return false;
		}
	}

	public static function setExpanded(tree:TreeController, key:String, expanded:Bool):Bool {
		try {
			return tree.setExpanded(key, expanded);
		} catch (_:Dynamic) {
			return false;
		}
	}

	public static function collapseAll(tree:TreeController, keepRootsExpanded:Bool = false):Bool {
		try {
			return tree.collapseAll(keepRootsExpanded);
		} catch (_:Dynamic) {
			return false;
		}
	}

	public static function selectedKeys(tree:TreeController):Array<String> {
		try {
			return tree.selectedKeys();
		} catch (_:Dynamic) {
			return [];
		}
	}
}
