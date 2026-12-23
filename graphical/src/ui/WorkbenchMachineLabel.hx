package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import exohost.MachineCatalog.MachineWorkspace;
import ui.WorkbenchMachineView.WorkbenchWorkspaceState;

/** The Workbench tree's machine rows: a workspace, a status line, New Workspace…. */
struct WorkbenchMachineLabel implements Component implements Equatable {
	public static final Kind = new StyleType("workbench-machine-label");
	/** The marker of a workspace or group another editor window has focused, and its tooltip. */
	public static inline final OTHER_WINDOW = "another window";
	public static inline final OTHER_WINDOW_TIP = "Open in another window";

	final icon:Null<IconName>;
	final text:String;
	/** A workspace's folder, shown short beside its name as a group row shows its folder. */
	final directory:Null<String>;
	final detail:Null<String>;
	final description:String;
	final muted:Bool;
	final warning:Bool;

	function new(icon:Null<IconName>, text:String, detail:Null<String>, description:String, muted:Bool, warning:Bool, ?directory:String) {
		this.icon = icon; this.text = text; this.detail = detail; this.description = description; this.directory = directory;
		this.muted = muted; this.warning = warning;
	}

	/**
		A workspace row: its name, its folder (`folder`), and what it is doing. The open workspace says so; its
		accessibility label names its folders, or that it has none.
	**/
	public static function workspace(entry:MachineWorkspace, open:Bool, ?state:WorkbenchWorkspaceState, anotherWindow:Bool = false):WorkbenchMachineLabel {
		var archived = entry.archived == true;
		var folders = entry.folders.length == 0 ? "no folders attached" : entry.folders.join(", ");
		var marker = archived ? "archived" : open ? "this window" : stateMarker(state);
		var catalog = state == null ? null : state.catalog;
		// A stopped or archived workspace shows no live attention count.
		var attention = archived || catalog == null || open || state == null || !state.running ? 0 : catalog.attention;
		var shown = attention > 0 && marker != null ? marker + " · " + attention : marker;
		if (anotherWindow) shown = shown == null ? OTHER_WINDOW : shown + " · " + OTHER_WINDOW;
		var said = archived ? ", archived" : open ? ", open in this window" : marker == null ? "" : ", " + marker + (attention > 0 ? ", " + attention + " need attention" : "");
		if (anotherWindow) said += ", " + OTHER_WINDOW_TIP.toLowerCase();
		var directory = folder(entry);
		var description = "Workspace " + entry.name + said + " · " + folders;
		if (entry.folders.length == 0 && directory != null) description += " · " + directory;
		return new WorkbenchMachineLabel(open && !archived ? IconName.FolderOpen : IconName.FolderClosed, entry.name, shown, description, archived, false, directory);
	}

	/** The folder a workspace row shows: its first attached folder, else its scratch folder (the one its work runs in). */
	public static function folder(entry:MachineWorkspace):Null<String>
		return entry.folders.length > 0 ? entry.folders[0] : entry.scratch;

	/** What a workspace this window is not attached to is doing: idle (its service is not running), starting, running, or reconnecting. */
	public static function stateMarker(state:Null<WorkbenchWorkspaceState>):Null<String> {
		if (state == null) return null;
		if (state.starting) return "starting…";
		if (!state.running) return "idle";
		return state.live ? "running" : "reconnecting";
	}

	public static function newWorkspace():WorkbenchMachineLabel
		return new WorkbenchMachineLabel(IconName.Plus, "New Workspace…", null, "New Workspace…", false, false);

	public static function fromFolder():WorkbenchMachineLabel
		return new WorkbenchMachineLabel(IconName.FolderOpen, "Add Workspace from Folder…", null, "Add Workspace from Folder…", false, false);

	public static function status(message:String, warning:Bool = false):WorkbenchMachineLabel
		return new WorkbenchMachineLabel(warning ? IconName.AlertTriangle : null, message, null, message, true, warning);

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var style = new LayoutStyle(); style.width = LayoutAxis.stretch(); style.height = LayoutAxis.fixed(WorkbenchSessionLabel.ROW_HEIGHT);
		style.childGap = 6; style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center; style.clipHorizontal = true;
		var children:Array<Keyed> = [];
		var glyph = icon;
		if (glyph != null) children.push(new Keyed("icon", new Icon(glyph, Length.px(14),
			warning ? tokens.warning : muted ? tokens.textSecondary : null)));
		var label = new MiddleEllipsisText(text, false, TextStyleOverride.text(Length.px(ExosuitPalette.WORKBENCH_TEXT_SIZE)));
		children.push(new Keyed("text", muted ? new Muted(label.makeNode) : label));
		// The marker ("this window", "running") comes before the folder: a narrow side bar cuts the folder, which the
		// tooltip and the accessibility label still give whole, rather than the workspace's state.
		var note = detail;
		if (note != null) children.push(new Keyed("detail", new Muted(function(ctx) return new Text(note, null, null,
			new TextStyleOverride(fontSize: Length.px(12), wrap: haxeon.ui.TextStyle.TextWrap.None)).makeNode(ctx))));
		var folder = directory;
		if (folder != null)
			children.push(new Keyed("directory", new Muted(new MiddleEllipsisText(
				WorkbenchGroupLabel.shortDirectory(folder, null), true, new TextStyleOverride(null, Length.px(12))).makeNode)));
		var row = new Row(children, style);
		var tooltip = new haxeon.ui.widgets.overlays.Tooltip(row, new Text(description), 0, 28,
			fillAnchor: true, requirePointerMovement: true);
		var modifier = new haxeon.ui.core.RootModifier();
		modifier.semantics = new Semantics(AccessibilityRole.Text, description);
		return context.build(tooltip, modifier);
	}
}

/** A text in the secondary color: `make` is the text's own node factory (Text.makeNode, MiddleEllipsisText.makeNode). */
private class Muted implements View {
	final make:BuildContext->RenderNode;
	public function new(make:BuildContext->RenderNode) this.make = make;
	public function build(context:BuildContext):ViewRoot {
		var node = make(context);
		node.textColor = context.theme.tokens.textSecondary;
		return node;
	}
}
