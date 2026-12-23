package ui;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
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
import ui.WorkbenchRows.RowRollup;

/** Fixed-height session row: the name gets remaining space; status and optional child rollup keep compact slots. */
struct WorkbenchSessionLabel implements Component implements Equatable {
	public static final Kind = new StyleType("workbench-session-label");
	public static inline final ROW_HEIGHT:Float = 30;
	final name:String;
	final state:String;
	final status:String;
	final archived:Bool;
	final activity:Null<String>;
	final isTerminal:Bool;
	final indicatorKey:Null<String>;
	final rollupChildCount:Int;
	final rollupRunningChildren:Int;
	final rollupAttentionChildren:Int;

	public function new(name:String, state:String, status:String, archived:Bool = false, ?activity:Null<String>, isTerminal:Bool = false, ?indicatorKey:String, ?rollup:RowRollup) {
		this.name = name;
		this.state = state;
		this.status = status;
		this.archived = archived;
		this.activity = activity;
		this.isTerminal = isTerminal;
		this.indicatorKey = indicatorKey;
		this.rollupChildCount = rollup == null ? 0 : rollup.childCount;
		this.rollupRunningChildren = rollup == null ? 0 : rollup.runningChildren;
		this.rollupAttentionChildren = rollup == null ? 0 : rollup.attentionChildren;
	}

	public function kind():StyleType return Kind;

	public function body(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.stretch();
		style.height = LayoutAxis.fixed(ROW_HEIGHT);
		style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		style.childGap = 6;
		style.padding = new Insets(0, 0, context.pixels(context.theme.tokens.spacingLarge), 0);
		var statusStyle = new LayoutStyle();
		statusStyle.width = LayoutAxis.fixed(24);
		statusStyle.height = LayoutAxis.grow();
		statusStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.Center;
		statusStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
		var nameView:View = archived ? new MutedSessionText(name, false, ExosuitPalette.WORKBENCH_TEXT_SIZE)
			: new MiddleEllipsisText(name, false, TextStyleOverride.text(Length.px(ExosuitPalette.WORKBENCH_TEXT_SIZE)));
		var children:Array<Keyed> = [new Keyed("name", nameView)];
		var description = name + " · " + (archived ? "archived" : status);
		if (rollupChildCount > 0) {
			var badgeText = !archived && rollupRunningChildren > 0
				? rollupRunningChildren + "/" + rollupChildCount
				: Std.string(rollupChildCount);
			if (!archived && rollupAttentionChildren > 0) badgeText += "!";
			var badgeColor = archived ? context.theme.tokens.textSecondary
				: rollupAttentionChildren > 0 ? context.theme.tokens.warning
				: rollupRunningChildren > 0 ? context.theme.tokens.accent
				: context.theme.tokens.textSecondary;
			children.push(new Keyed("rollup", new RollupBadge(badgeText, badgeColor)));
			description += " · " + rollupChildCount + (rollupChildCount == 1 ? " child" : " children");
			if (!archived && rollupRunningChildren > 0) description += " (" + rollupRunningChildren + " running)";
			if (!archived && rollupAttentionChildren > 0) description += " (" + rollupAttentionChildren + " attention)";
		}
		if (archived) {
			children.push(new Keyed("archived", new MutedSessionText("archived", true, 12)));
			children.push(new Keyed("status", new Row([
				new Keyed("icon", new Icon(IconName.Cube, Length.px(14), context.theme.tokens.textSecondary))
			], statusStyle)));
		} else {
			var kind = isTerminal || state == "running" || state == "starting" || state == "exited" || state == "lost"
				? ActivityIndicator.forTerminalState(state, activity)
				: ActivityIndicator.forAgentState(state);
			var stableKey = indicatorKey != null && indicatorKey.length > 0 ? indicatorKey : "session-activity:" + name;
			children.push(new Keyed("status", new Row([
				new Keyed("indicator", new ActivityIndicator(stableKey, kind, 14.0))
			], statusStyle)));
		}
		var row = new Row(children, style);
		var tooltip = new TabTooltip("session-details", row, new Text(description),
			function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), fillAnchor: true,
			requirePointerMovement: true);
		var label = new haxeon.ui.core.RootModifier();
		label.semantics = new Semantics(AccessibilityRole.Text, description);
		return context.build(tooltip, label);
	}
}

private class MutedSessionText implements View {
	final value:String;
	final shrink:Bool;
	final size:Float;
	public function new(value:String, shrink:Bool, size:Float) {
		this.value = value; this.shrink = shrink; this.size = size;
	}
	public function build(context:BuildContext):ViewRoot {
		var node = new MiddleEllipsisText(value, shrink, TextStyleOverride.text(Length.px(size))).makeNode(context);
		node.textColor = context.theme.tokens.textSecondary;
		return node;
	}
}

private class RollupBadge implements View {
	final value:String;
	final color:haxeon.ui.Color;
	public function new(value:String, color:haxeon.ui.Color) {
		this.value = value; this.color = color;
	}
	public function build(context:BuildContext):ViewRoot {
		var node = new Text(value, null, null, TextStyleOverride.text(Length.px(ExosuitPalette.WORKBENCH_TEXT_SIZE - 1))).makeNode(context);
		node.textColor = color;
		return node;
	}
}
