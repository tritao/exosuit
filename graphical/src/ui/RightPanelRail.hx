package ui;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.Rect;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;
import haxeon.ui.widgets.text.Text;

/**
	Slim vertical rail shown on the right edge while the right context panel is minimized.
	Offers a one-click Expand button plus quick-expand buttons for Files, Search, and Changes.
**/
class RightPanelRail implements View {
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

	public function build(context:BuildContext):ViewRoot {
		var visibleTooltip = context.resourceState(context.id("right-rail-tooltip-visible"),
			function():Null<String> return null, function(_) {});
		var hover = context.resourceState(context.id("right-rail-tooltip-hover"),
			function() return new TooltipHoverGroup(context.animations, function(key) visibleTooltip.update(key), tooltipDelay),
			function(value) value.dispose()).value;
		hover.delaySeconds = tooltipDelay;

		function railButton(key:String, label:String, icon:IconName, selected:Bool, action:Void->Void):View {
			var buttonStyle = new LayoutStyle();
			buttonStyle.width = LayoutAxis.fixed(BUTTON_SIZE);
			buttonStyle.height = LayoutAxis.fixed(BUTTON_SIZE);
			buttonStyle.padding = new Insets(6, 6, 6, 6);
			var button = new Button("", buttonStyle, function() { hover.cancel(); action(); }, key, true,
				ButtonVariant.Navigation, selected, [ExosuitPalette.ChromeActionClass], icon, null, null, null, null, null, 16, label);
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

		var items:Array<KeyedView> = [
			new KeyedView("expand", railButton("right-panel-expand", "Expand Right Panel", IconName.ArrowLeft, false, onExpand))
		];

		if (!remoteUnscoped) {
			items.push(new KeyedView("divider", new RightRailDivider()));
			function tabItem(target:ContextPanelTab, label:String, icon:IconName):KeyedView {
				var id = Std.string(target);
				return new KeyedView(id, railButton("right-rail:" + id, label, icon, activeTab == target,
					function() onSelectTab(target)));
			}
			items.push(tabItem(ContextPanelTab.Files, "Files", IconName.FolderOpen));
			items.push(tabItem(ContextPanelTab.Search, "Search", IconName.Search));
			items.push(tabItem(ContextPanelTab.Changes, "Changes", IconName.Hierarchy));
		}

		var rail = new RootModifier();
		rail.add(WorkbenchBoundary.leftLine(context));
		return context.build(new Column("right-panel-rail", items, style), rail);
	}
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
		return context.build(new Row("right-rail-item", [new KeyedView("content", child)], style), item);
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
