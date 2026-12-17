package ui;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.collections.TreeView;

/** Keep preview clicks and file operations in the explorer's focus scope. */
class ExplorerTreeInput implements View {
	final tree:TreeView;
	final onFocus:Null<Void->Void>;
	final runCommand:Null<String->Void>;
	public function new(tree:TreeView, ?onFocus:Void->Void, ?runCommand:String->Void) {
		this.tree = tree;
		this.onFocus = onFocus;
		this.runCommand = runCommand;
	}
	public function build(context:BuildContext):ViewRoot {
		var input = new RootModifier();
		var built:Null<ViewRoot> = null;
		input.onRoot(function(root) built = root);
		// A tree item taking focus: the root sees it on the way down, as the items' own listeners did.
		input.on(UiEventKind.Focus, function(event) {
			var root = built;
			if (root == null || onFocus == null || event.target == root.id) return;
			var target = ViewRoots.find(root, event.target);
			if (target != null && target.role == AccessibilityRole.TreeItem) onFocus();
		}, UiEventPhase.Capture);
		input.on(UiEventKind.PointerDown, function(_) { if (onFocus != null) onFocus(); }, UiEventPhase.Capture);
		input.on(UiEventKind.KeyDown, function(event) {
			// Keys typed into a text field in the tree (the rename field, which takes focus at its root) stay its own.
			var root = built;
			var target = root == null || event.target == root.id ? null : ViewRoots.find(root, event.target);
			if (target != null && target.role == AccessibilityRole.TextField) return;
			if (!event.modifiers.isEmpty() || runCommand == null) return;
			var command = event.key == UiKey.Delete ? "file:delete" : event.key == UiKey.F2 ? "file:rename" : null;
			if (command == null) return;
			event.preventDefault();
			event.stopPropagation();
			runCommand(command);
		}, UiEventPhase.Capture);
		return context.build(tree, input);
	}
}
