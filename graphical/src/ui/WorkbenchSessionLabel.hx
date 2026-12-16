package ui;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.semantics.Semantics;
import haxeon.ui.widgets.Icon;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;

/** Fixed-height session row: the name gets remaining space; status keeps its own 24px ActivityIndicator slot. */
class WorkbenchSessionLabel implements View {
	public static inline final ROW_HEIGHT:Float = 30;
	final name:String;
	final state:String;
	final status:String;
	final archived:Bool;
	final activity:Null<String>;
	final isTerminal:Bool;
	final indicatorKey:Null<String>;

	public function new(name:String, state:String, status:String, archived:Bool = false, ?activity:Null<String>, isTerminal:Bool = false, ?indicatorKey:String) {
		this.name = name;
		this.state = state;
		this.status = status;
		this.archived = archived;
		this.activity = activity;
		this.isTerminal = isTerminal;
		this.indicatorKey = indicatorKey;
	}

	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.stretch();
		style.height = LayoutAxis.fixed(ROW_HEIGHT);
		style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		style.childGap = 6;
		style.padding = new Insets(0, 0, context.theme.tokens.spacingLarge, 0);
		var statusStyle = new LayoutStyle();
		statusStyle.width = LayoutAxis.fixed(24);
		statusStyle.height = LayoutAxis.grow();
		statusStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
		statusStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		var nameView:View = archived ? new MutedSessionText("session-name", name, false, ExosuitPalette.WORKBENCH_TEXT_SIZE)
			: new MiddleEllipsisText("session-name", name, false, TextStyleOverride.text(ExosuitPalette.WORKBENCH_TEXT_SIZE));
		var children:Array<KeyedView> = [new KeyedView("name", nameView)];
		if (archived) {
			children.push(new KeyedView("archived", new MutedSessionText("session-archived", "archived", true, 12)));
			children.push(new KeyedView("status", new Row("session-status-slot", [
				new KeyedView("icon", new Icon("session-status", IconName.Cube, 14, context.theme.tokens.textSecondary))
			], statusStyle)));
		} else {
			var kind = isTerminal || state == "running" || state == "starting" || state == "exited" || state == "lost"
				? ActivityIndicator.forTerminalState(state, activity)
				: ActivityIndicator.forAgentState(state);
			var stableKey = indicatorKey != null && indicatorKey.length > 0 ? indicatorKey : "session-activity:" + name;
			children.push(new KeyedView("status", new Row("session-status-slot", [
				new KeyedView("indicator", new ActivityIndicator(stableKey, kind, 14.0))
			], statusStyle)));
		}
		var row = new Row("workbench-session-label", children, style);
		var description = name + " · " + (archived ? "archived" : status);
		var tooltip = new TabTooltip("session-details", row, new Text(description),
			function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), fillAnchor: true,
			requirePointerMovement: true);
		var label = new haxeon.ui.core.RootModifier();
		label.semantics = new Semantics(AccessibilityRole.Text, description);
		return context.build(tooltip, label);
	}
}

private class MutedSessionText implements View {
	final key:String;
	final value:String;
	final shrink:Bool;
	final size:Float;
	public function new(key:String, value:String, shrink:Bool, size:Float) {
		this.key = key; this.value = value; this.shrink = shrink; this.size = size;
	}
	public function body(context:BuildContext):ViewRoot {
		var node = new MiddleEllipsisText(key, value, shrink, TextStyleOverride.text(size)).makeNode(context);
		node.layout.textColor = context.theme.tokens.textSecondary;
		return node;
	}
}
