package ui;

import haxeon.ui.core.View;
import haxeon.ui.widgets.collections.TreeView.TreeViewModel;

/**
	An explorer tree's row builder. A TreeView takes its item builder once, at construction (its settings are final), and
	the tree outlives the builds that know the icon atlas and the rename in progress: the tree is made with `build`, and
	ExplorerTreeView sets `current` on each of its builds. Before the first, rows are the model's own.
**/
class ExplorerItemBuilder {
	final model:TreeViewModel;
	public var current:Null<(String, Bool) -> View> = null;

	public function new(model:TreeViewModel) this.model = model;

	public function build(key:String, expanded:Bool):View {
		var builder = current;
		return builder == null ? model.buildItem(key) : builder(key, expanded);
	}
}
