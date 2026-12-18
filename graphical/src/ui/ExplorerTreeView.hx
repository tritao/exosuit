package ui;

import haxeon.platform.event.EventPump;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.widgets.collections.TreeView;

/** Owns the icon font for the lifetime of the mounted explorer tree. */
class ExplorerTreeView implements View {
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

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key("explorer-icons"), function() {
			if (events != null && Std.isOfType(model, DirectoryTreeModel)) {
				var localModel:DirectoryTreeModel = cast model;
				context.resourceState(context.id("directory-watch:" + model.rootIdentity()),
					function() return new ExplorerDirectoryWatch(localModel, events), function(value) value.dispose());
			}
			var atlas = context.resourceState(context.id("seti-atlas"), function() return new SetiIconAtlas(),
				function(value) value.dispose()).value;
			items.current = function(key, expanded) {
				if (rename == null || rename.path != key) return model.buildItemWithIcons(key, expanded, atlas, dark);
				var style = new haxeon.ui.LayoutStyle();
				style.width = haxeon.ui.LayoutAxis.grow();
				style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
				style.childGap = 2;
				var children:Array<haxeon.ui.widgets.KeyedView> = [];
				if (rename.directory) children.push(new haxeon.ui.widgets.KeyedView("icon",
					new haxeon.ui.widgets.Icon("folder-icon", expanded ? haxeon.ui.icons.IconName.FolderOpen : haxeon.ui.icons.IconName.FolderClosed,
						16, context.theme.tokens.textSecondary)));
				else children.push(new haxeon.ui.widgets.KeyedView("icon",
					new SetiFileIcon(atlas, haxe.io.Path.withoutDirectory(key), dark, true)));
				children.push(new haxeon.ui.widgets.KeyedView("name", rename));
				return new haxeon.ui.widgets.layout.Row("explorer-rename-row", children, style);
			};
			var scroll = tree.controller;
			var scrollKey = scroll == null ? "0:0:0:0"
				: scroll.offsetX + ":" + scroll.offsetY + ":" + scroll.viewportWidth + ":" + scroll.viewportHeight;
			return new RevisionScope("explorer-tree", function() return new ExplorerTreeInput(tree, onTreeFocus, runCommand),
				model.rootIdentity() + ":" + model.revision() + ":" + dark + ":" +
					(rename == null ? "" : rename.path + ":" + rename.revision) + ":" + scrollKey)
					.build(context);
		});
	}
}
