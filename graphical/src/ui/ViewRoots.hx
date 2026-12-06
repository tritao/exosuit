package ui;

import haxeon.ui.core.NodeInfo;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;
import haxeon.ui.semantics.Semantics.AccessibilityRole;

/** Reads of a root another view built, which haxeon hands out read-only (ViewRoot). */
class ViewRoots {
	/** The node `id` at or below `root`, or null. */
	public static function find(root:ViewRoot, id:WidgetId):Null<NodeInfo> {
		var found:Null<NodeInfo> = null;
		root.walk(function(node:NodeInfo) if (found == null && node.id == id) found = node);
		return found;
	}

	/** The first node, in tree order from `root`, with accessibility role `role`. */
	public static function firstWithRole(root:ViewRoot, role:AccessibilityRole):Null<WidgetId> {
		var found:Null<WidgetId> = null;
		root.walk(function(node:NodeInfo) if (found == null && node.role == role) found = node.id);
		return found;
	}

	/** The first node, in tree order from `root`, that takes focus and input. */
	public static function firstFocusable(root:ViewRoot):Null<WidgetId> {
		var found:Null<WidgetId> = null;
		root.walk(function(node:NodeInfo) if (found == null && node.focusable && node.enabled) found = node.id);
		return found;
	}
}
