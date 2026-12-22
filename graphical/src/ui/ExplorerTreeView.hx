package ui;

import haxeon.platform.event.EventPump;

import haxeon.ui.Length;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.collections.TreeView;

/** Owns the icon font for the lifetime of the mounted explorer tree. */
class ExplorerTreeView implements Stateful<ExplorerTreeViewState> {
	public static final Kind = StyleType("explorer-tree-view");

	final tree:TreeView;
	final items:ExplorerItemBuilder;
	final model:ExplorerTreeModel;
	final dark:Bool;
	final events:Null<EventPump>;
	final onTreeFocus:Null<Void->Void>;
	final runCommand:Null<String->Void>;
	final rename:Null<ExplorerRename>;

	/** `items` is the builder `tree` was made with (`itemBuilder: items.build`); each build points it at this build's rows. */
	public function new(tree:TreeView, items:ExplorerItemBuilder, model:ExplorerTreeModel, dark:Bool, ?events:EventPump,
		?rename:ExplorerRename, ?onTreeFocus:Void->Void, ?runCommand:String->Void) {
		this.tree = tree;
		this.items = items;
		this.model = model;
		this.dark = dark;
		this.events = events;
		this.rename = rename;
		this.onTreeFocus = onTreeFocus;
		this.runCommand = runCommand;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):ExplorerTreeViewState {
		var state = new ExplorerTreeViewState();
		state.syncWatch(model, events);
		return state;
	}

	public function updateState(state:ExplorerTreeViewState):Void
		state.syncWatch(model, events);

	public function body(context:BuildContext, state:ExplorerTreeViewState):ViewRoot {
		var atlas = state.atlas;
		items.current = function(key, expanded) {
			if (rename == null || rename.path != key) return model.buildItemWithIcons(key, expanded, atlas, dark);
			var style = new haxeon.ui.LayoutStyle();
			style.width = haxeon.ui.LayoutAxis.grow();
			style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
			style.childGap = 2;
			var children:Array<haxeon.ui.widgets.Keyed> = [];
			if (rename.directory) children.push(new haxeon.ui.widgets.Keyed("icon",
				new haxeon.ui.widgets.Icon(expanded ? haxeon.ui.icons.IconName.FolderOpen : haxeon.ui.icons.IconName.FolderClosed,
					Length.px(16), context.theme.tokens.textSecondary)));
			else children.push(new haxeon.ui.widgets.Keyed("icon",
				new SetiFileIcon(atlas, haxe.io.Path.withoutDirectory(key), dark, true)));
			children.push(new haxeon.ui.widgets.Keyed("name", rename));
			return new haxeon.ui.widgets.layout.Row(children, style, styleId: "explorer-rename-row");
		};
		var scroll = tree.controller == null ? null : tree.controller.value;
		var scrollKey = scroll == null ? "0:0:0:0"
			: scroll.offsetX + ":" + scroll.offsetY + ":" + scroll.viewportWidth + ":" + scroll.viewportHeight;
		return new RevisionScope("explorer-tree", function() return new ExplorerTreeInput(tree, onTreeFocus, runCommand),
			model.rootIdentity() + ":" + model.revision() + ":" + dark + ":" +
				(rename == null ? "" : rename.path + ":" + rename.revision) + ":" + scrollKey)
				.build(context);
	}
}

private class ExplorerTreeViewState implements Disposable {
	public final atlas:SetiIconAtlas = new SetiIconAtlas();
	var watch:Null<ExplorerDirectoryWatch> = null;
	var watchModel:Null<DirectoryTreeModel> = null;
	var watchIdentity:Null<String> = null;

	public function new() {}

	public function syncWatch(model:ExplorerTreeModel, events:Null<EventPump>):Void {
		if (events != null && Std.isOfType(model, DirectoryTreeModel)) {
			var localModel:DirectoryTreeModel = cast model;
			var identity = model.rootIdentity();
			if (watch == null || watchModel != localModel || watchIdentity != identity) {
				if (watch != null) watch.dispose();
				watch = new ExplorerDirectoryWatch(localModel, events);
				watchModel = localModel;
				watchIdentity = identity;
			}
		} else if (watch != null) {
			watch.dispose();
			watch = null;
			watchModel = null;
			watchIdentity = null;
		}
	}

	public function dispose():Void {
		if (watch != null) {
			watch.dispose();
			watch = null;
		}
		watchModel = null;
		watchIdentity = null;
		atlas.dispose();
	}
}
