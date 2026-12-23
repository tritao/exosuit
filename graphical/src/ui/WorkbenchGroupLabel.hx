package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import workspace.PathKey;

/** One-line group name and subdued directory; accessibility keeps the complete path and names the workspace. */
struct WorkbenchGroupLabel implements Component implements Equatable {
	public static final Kind = new StyleType("workbench-group-label");
	final name:String;
	final directory:Null<String>;
	final root:Null<String>;
	final workspaceName:Null<String>;
	/** Another editor window has this group focused (M19 Phase 8). */
	final anotherWindow:Bool;
	final archived:Bool;
	public function new(name:String, directory:Null<String>, root:Null<String>, ?workspaceName:String, anotherWindow:Bool = false, archived:Bool = false) {
		this.name = name; this.directory = directory; this.root = root; this.workspaceName = workspaceName; this.anotherWindow = anotherWindow; this.archived = archived;
	}
	public function kind():StyleType return Kind;
	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle(); style.width = LayoutAxis.stretch(); style.childGap = 6;
		style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center; style.clipHorizontal = true;
		var nameView:View = archived ? new MutedName(name)
			: new Text(name, null, null, haxeon.ui.core.TextStyleOverride.text(Length.px(ExosuitPalette.WORKBENCH_TEXT_SIZE)));
		var children = [
			new Keyed("icon", new Icon(IconName.FolderClosed, Length.px(14), archived ? context.theme.tokens.textSecondary : null)),
			new Keyed("name", nameView)
		];
		if (directory != null) children.push(new Keyed("directory", new MutedDirectory(shortDirectory(directory, root))));
		if (archived) children.push(new Keyed("archived", new MutedDirectory("archived")));
		if (anotherWindow) children.push(new Keyed("window", new MutedDirectory(WorkbenchMachineLabel.OTHER_WINDOW)));
		var row = new Row(children, style);
		var tipText = (directory == null ? name : name + "\n" + directory)
			+ (archived ? "\nArchived" : "")
			+ (anotherWindow ? "\n" + WorkbenchMachineLabel.OTHER_WINDOW_TIP : "");
		var tooltip = new haxeon.ui.widgets.overlays.Tooltip(row,
			new Text(tipText), 0, 28,
			fillAnchor: true, requirePointerMovement: true);
		var semanticLabel = "Group " + name + (workspaceName == null ? "" : " in workspace " + workspaceName)
			+ (directory == null ? "" : " · " + directory)
			+ (archived ? ", archived" : "")
			+ (anotherWindow ? ", " + WorkbenchMachineLabel.OTHER_WINDOW_TIP.toLowerCase() : "");
		var label = new haxeon.ui.core.RootModifier();
		label.semantics = new Semantics(AccessibilityRole.Text, semanticLabel);
		return context.build(tooltip, label);
	}

	/**
		The short form a group row shows: the workspace root's own name, `./sub/folder` below the root, else the last two
		folders. The service may run on another machine, so a Windows-style path compares the Windows way (any case,
		either separator) wherever this app runs.
	**/
	public static function shortDirectory(directory:String, root:Null<String>):String {
		var windows = PathKey.windowsStyle(directory) || root != null && PathKey.windowsStyle(root);
		var inside = root == null ? null : PathKey.relative(root, directory, windows);
		var separator = directory.indexOf("\\") >= 0 && directory.indexOf("/") < 0 ? "\\" : "/";
		var parts = directory.split(separator).filter(function(part) return part != "");
		if (inside == "") return parts.length > 0 ? parts[parts.length - 1] : directory;
		if (inside != null) return "./" + inside;
		return parts.length > 2 ? "…" + separator + parts[parts.length - 2] + separator + parts[parts.length - 1] : directory;
	}
}

private class MutedDirectory implements View {
	final value:String;
	public function new(value:String) this.value = value;
	public function build(context:BuildContext):ViewRoot {
		var node = new MiddleEllipsisText(value, true,
			new haxeon.ui.core.TextStyleOverride(null, Length.px(12))).makeNode(context);
		node.textColor = context.theme.tokens.textSecondary;
		return node;
	}
}

private class MutedName implements View {
	final value:String;
	public function new(value:String) this.value = value;
	public function build(context:BuildContext):ViewRoot {
		var node = new MiddleEllipsisText(value, false,
			haxeon.ui.core.TextStyleOverride.text(Length.px(ExosuitPalette.WORKBENCH_TEXT_SIZE))).makeNode(context);
		node.textColor = context.theme.tokens.textSecondary;
		return node;
	}
}
