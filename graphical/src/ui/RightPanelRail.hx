package ui;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.Length;
import haxeon.ui.Rect;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

/**
	Slim vertical rail shown on the right edge while the right context panel is minimized.
	Offers a one-click Expand button plus quick-expand buttons for Files, Search, and Changes.
**/
class RightPanelRail implements Stateful<RightPanelRailState> {
	public static final Kind = StyleType("right-panel-rail");
	public static inline final WIDTH = 36.0;
	static inline final BUTTON_SIZE = 28.0;

	final activeTab:ContextPanelTab;
	final remoteUnscoped:Bool;
	final tooltipDelay:Float;
	final onExpand:Void->Void;
	final onSelectTab:ContextPanelTab->Void;

	public function new(activeTab:ContextPanelTab, remoteUnscoped:Bool, tooltipDelay:Float,
			onExpand:Void->Void, onSelectTab:ContextPanelTab->Void) {
		this.activeTab = activeTab;
		this.remoteUnscoped = remoteUnscoped;
		this.tooltipDelay = tooltipDelay;
		this.onExpand = onExpand;
		this.onSelectTab = onSelectTab;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):RightPanelRailState
		return new RightPanelRailState(context.animations, tooltipDelay);

	public function body(context:BuildContext, state:RightPanelRailState):ViewRoot {
		var visibleTooltip = state.visibleTooltip;
		var hover = state.hover;
		hover.delaySeconds = tooltipDelay;

		function railButton(key:String, label:String, icon:IconName, selected:Bool, action:Void->Void):View {
			var buttonStyle = new LayoutStyle();
			buttonStyle.width = LayoutAxis.fixed(BUTTON_SIZE);
			buttonStyle.height = LayoutAxis.fixed(BUTTON_SIZE);
			buttonStyle.padding = new Insets(6, 6, 6, 6);
			var button = new Button("", buttonStyle, function() { hover.cancel(); action(); }, enabled: true,
				variant: ButtonVariant.Navigation, selected: selected, classes: [ExosuitPalette.ChromeActionClass],
				leadingIcon: icon, iconSize: Length.px(16), accessibilityLabel: label, styleId: key);
			var tooltipKey = "right-rail-tooltip:" + key;
			var tipped = new TabTooltip(tooltipKey, button,
				new Text(label, null, null, TextStyleOverride.paragraph(TextWrap.None)),
				function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), tooltipDelay, Right,
				hover, visibleTooltip.value == tooltipKey);
			return new RightRailSlot(tipped, selected);
		}

		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(WIDTH);
		style.height = LayoutAxis.grow();
		style.padding = new Insets(0, 6, 0, 6);
		style.childGap = 4;
		style.childAlignX = LayoutAlignmentX.Center;
		style.background = context.theme.tokens.surfaceRaised;

		var items:Array<Keyed> = [
			new Keyed("expand", railButton("right-panel-expand", "Expand Right Panel", IconName.ArrowLeft, false, onExpand))
		];

		if (!remoteUnscoped) {
			items.push(new Keyed("divider", new RightRailDivider()));
			function tabItem(target:ContextPanelTab, label:String, icon:IconName):Keyed {
				var id = Std.string(target);
				return new Keyed(id, railButton("right-rail:" + id, label, icon, activeTab == target,
					function() onSelectTab(target)));
			}
			items.push(tabItem(ContextPanelTab.Files, "Files", IconName.FolderOpen));
			items.push(tabItem(ContextPanelTab.Search, "Search", IconName.Search));
			items.push(tabItem(ContextPanelTab.Changes, "Changes", IconName.Hierarchy));
		}

		var rail = new RootModifier();
		rail.add(WorkbenchBoundary.leftLine(context));
		return context.build(new Column(items, style, styleId: "right-panel-rail"), rail);
	}
}

private class RightPanelRailState implements Disposable {
	public final visibleTooltip:Signal<Null<String>> = new Signal(null);
	public final hover:TooltipHoverGroup;

	public function new(animations:AnimationScheduler, tooltipDelay:Float) {
		hover = new TooltipHoverGroup(animations, function(key) visibleTooltip.value = key, tooltipDelay);
	}

	public function dispose():Void hover.dispose();
}

/** Full-width slot keeps the active-tab indicator rail at the right edge, mirroring ActivityBarItem. */
private class RightRailSlot implements View {
	final child:View;
	final selected:Bool;

	public function new(child:View, selected:Bool) {
		this.child = child;
		this.selected = selected;
	}

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(RightPanelRail.WIDTH);
		style.height = LayoutAxis.fixed(28);
		style.padding = new Insets(4, 0, 4, 0);
		style.clipToParent = false;
		var item = new RootModifier();
		item.hitTestSelf = false;
		if (selected) {
			var accentStyle = new LayoutStyle();
			accentStyle.positioning = LayoutPositioning.Absolute;
			accentStyle.positionX = RightPanelRail.WIDTH - 2;
			accentStyle.width = LayoutAxis.fixed(2);
			accentStyle.height = LayoutAxis.grow();
			accentStyle.background = context.theme.tokens.accent;
			var accent = new RenderNode(context.id("right-rail-selection"), LayoutVisualKind.Box, accentStyle);
			accent.hitTestSelf = false;
			item.add(accent);
		}
		return context.build(new Row([new Keyed("content", child)], style, styleId: "right-rail-item"), item);
	}
}

private class RightRailDivider implements View {
	public function new() {}

	public function build(context:BuildContext):ViewRoot {
		var containerStyle = new LayoutStyle();
		containerStyle.width = LayoutAxis.fixed(RightPanelRail.WIDTH);
		containerStyle.height = LayoutAxis.fixed(5);
		containerStyle.padding = new Insets(8, 2, 8, 2);
		var lineStyle = new LayoutStyle();
		lineStyle.width = LayoutAxis.grow();
		lineStyle.height = LayoutAxis.fixed(1);
		lineStyle.background = WorkbenchBoundary.color(context);
		var container = new RenderNode(context.id("right-rail-divider-slot"), LayoutVisualKind.Box, containerStyle);
		container.hitTestSelf = false;
		var line = new RenderNode(context.id("right-rail-divider"), LayoutVisualKind.Box, lineStyle);
		line.hitTestSelf = false;
		container.add(line);
		return container;
	}
}
