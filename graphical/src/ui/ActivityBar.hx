package ui;

import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;

import haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement;

import haxeon.ui.Rect;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.Point;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.sidebar.SidebarModel;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

/** Destinations come from the sidebar registry; selection and order stay in its model.
	Dragging an icon reorders the destinations; a secondary click asks for the rail's menu. */
class ActivityBar implements Stateful<ActivityBarState> {
	public static final Kind = StyleType("activity-bar");
	public static inline final WIDTH = 56.0;
	/** Style key prefix of a destination's button; the destination id follows it. */
	public static inline final BUTTON_KEY_PREFIX:String = "activity:";
	/** Opens the rail's menu for a destination, or for the rail itself when the id is null. */
	public var onContextMenu:Null<(Null<String>, UiEvent)->Void> = null;
	/** Moves a dragged destination before another one, or to the end for null; the sidebar model's own move by default. */
	public var onMove:Null<(String, Null<String>)->Void> = null;
	final model:SidebarModel;
	final icons:Map<String, IconName>;
	final activate:String->Void;
	final tooltipDelay:Float;
	final manage:UiEvent->Void;
	final manageOpen:Bool;
	/** Destinations the layout mode leaves out; the user's own visibility stays in the model. */
	public var hiddenIds:Array<String> = [];
	public function new(model:SidebarModel, icons:Map<String, IconName>, activate:String->Void, tooltipDelay:Float,
			manage:UiEvent->Void, manageOpen:Bool = false) {
		this.manage = manage;
		this.manageOpen = manageOpen;
		this.model = model; this.icons = icons; this.activate = activate; this.tooltipDelay = tooltipDelay;
	}
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):ActivityBarState
		return new ActivityBarState(context.animations, tooltipDelay);
	public function body(context:BuildContext, state:ActivityBarState):ViewRoot {
		var visibleTooltip = state.visibleTooltip;
		var hover = state.hover;
		hover.delaySeconds = tooltipDelay;
		var drag = state.drag;
		drag.bind();
		drag.items.clear();
		var order:Array<String> = [];
		for (mode in model.modes) if (mode.visible && hiddenIds.indexOf(mode.id) < 0) order.push(mode.id);
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(WIDTH);
		style.height = LayoutAxis.grow();
		style.padding = new Insets(0, 8, 0, 8);
		style.childGap = 6;
		style.background = context.theme.tokens.surfaceRaised;
		var items:Array<Keyed> = [];
		for (mode in model.modes) {
			if (!mode.visible || hiddenIds.indexOf(mode.id) >= 0) continue;
			var id = mode.id;
			var index = order.indexOf(id);
			var marker = drag.insertion < 0 ? DropMarker.None : drag.insertion == index ? DropMarker.Above :
				drag.insertion == order.length && index == order.length - 1 ? DropMarker.Below : DropMarker.None;
			var buttonStyle = new LayoutStyle();
			buttonStyle.width = LayoutAxis.fixed(40);
			buttonStyle.height = LayoutAxis.fixed(40);
			var icon = icons.get(id);
			var button = new Button("", buttonStyle, function() activate(id), enabled: true, variant: ButtonVariant.Navigation,
				selected: model.visible && model.activeId == id, classes: [ExosuitPalette.ChromeActionClass],
				leadingIcon: icon == null ? IconName.FolderOpen : icon, iconSize: Length.px(20),
				accessibilityLabel: mode.label, styleId: BUTTON_KEY_PREFIX + id);
			items.push(new Keyed(id, new ActivityBarItem(new TabTooltip("activity-tooltip:" + id, button,
				new Text(mode.label, null, null, TextStyleOverride.paragraph(TextWrap.None)),
				function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), tooltipDelay, Right,
				hover, visibleTooltip.value == "activity-tooltip:" + id), button.selected, marker,
				function(node) drag.items.set(id, node))));
		}
		items.push(new Keyed("space", new haxeon.ui.widgets.layout.Spacer()));
		var manageStyle = new LayoutStyle();
		manageStyle.width = LayoutAxis.fixed(40);
		manageStyle.height = LayoutAxis.fixed(40);
		var gear = new Button("", manageStyle, enabled: true, variant: ButtonVariant.Navigation, selected: manageOpen,
			classes: [ExosuitPalette.ChromeActionClass], leadingIcon: IconName.Settings, iconSize: Length.px(22),
			accessibilityLabel: "Manage", onClickEvent: function(event) { hover.cancel(); manage(event); },
			styleId: "activity-manage");
		items.push(new Keyed("manage", new ActivityBarItem(new TabTooltip("activity-tooltip:manage", gear,
			new Text("Manage"),
			function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), tooltipDelay, Right,
			hover, visibleTooltip.value == "activity-tooltip:manage"), manageOpen, DropMarker.None, null)));
		var move:(String, Null<String>)->Void = function(id, before) { model.moveMode(id, before); };
		var moved = onMove;
		if (moved != null) move = moved;
		var rail = new RootModifier();
		drag.attach(rail, order, model, move, context, onContextMenu, hover.cancel);
		rail.add(WorkbenchBoundary.rightLine(context));
		return context.build(new Column(items, style, styleId: "activity-bar"), rail);
	}
}

private class ActivityBarState implements Disposable {
	public final visibleTooltip:Signal<Null<String>> = new Signal(null);
	public final hover:TooltipHoverGroup;
	public final drag:ActivityBarDrag;

	public function new(animations:AnimationScheduler, tooltipDelay:Float) {
		hover = new TooltipHoverGroup(animations, function(key) visibleTooltip.value = key, tooltipDelay);
		drag = new ActivityBarDrag();
	}

	public function dispose():Void {
		hover.dispose();
		drag.dispose();
	}
}

/** Where a drag would drop relative to an icon, shown as a line in the gap beside it. */
private enum DropMarker {
	None;
	Above;
	Below;
}

/** Full-width slot keeps the selection rail at the bar edge, outside the button. */
private class ActivityBarItem implements View {
	final child:View;
	final selected:Bool;
	final marker:DropMarker;
	final built:Null<ViewRoot->Void>;
	public function new(child:View, selected:Bool, marker:DropMarker, built:Null<ViewRoot->Void>) {
		this.child = child; this.selected = selected; this.marker = marker; this.built = built;
	}
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(ActivityBar.WIDTH);
		style.height = LayoutAxis.fixed(40);
		style.padding = new Insets(8, 0, 8, 0);
		style.clipToParent = false;
		var item = new RootModifier();
		item.hitTestSelf = false;
		if (selected) {
			var railStyle = new LayoutStyle();
			railStyle.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
			railStyle.width = LayoutAxis.fixed(2);
			railStyle.height = LayoutAxis.grow();
			railStyle.background = context.theme.tokens.accent;
			var rail = new RenderNode(context.id("activity-selection-rail"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, railStyle);
			rail.hitTestSelf = false;
			item.add(rail);
		}
		if (marker != DropMarker.None) {
			// Centered in the 6 px gap between items.
			var lineStyle = new LayoutStyle();
			lineStyle.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
			lineStyle.positionX = 8;
			lineStyle.positionY = marker == DropMarker.Above ? -4 : 42;
			lineStyle.width = LayoutAxis.fixed(40);
			lineStyle.height = LayoutAxis.fixed(2);
			lineStyle.background = context.theme.tokens.accent;
			lineStyle.clipToParent = false;
			var line = new RenderNode(context.id("activity-drop-line"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, lineStyle);
			line.hitTestSelf = false;
			item.add(line);
		}
		var node = context.build(new haxeon.ui.widgets.layout.Row([new Keyed("content", child)], style, styleId: "activity-item"), item);
		if (built != null) built(node);
		return node;
	}
}

/** Pointer gesture that reorders the rail; the sidebar model owns the order. */
private class ActivityBarDrag {
	public final items:Map<String, ViewRoot> = [];
	/** Visible index the dragged icon would land before, or -1 when the drop would not move it. */
	public var insertion(default, null):Int = -1;
	var order:Array<String> = [];
	final revision:Signal<Int> = new Signal(0);
	/** The repaint counter as the last build read it. */
	var painted:Int = 0;
	var source:Null<String>;
	var pointer:Int = -1;
	var startX:Float = 0.0;
	var startY:Float = 0.0;
	var dragging:Bool = false;
	var suppressClick:Bool = false;
	public function new() {}
	public function clear():Void {
		source = null; pointer = -1; dragging = false; insertion = -1;
	}
	public function dispose():Void {
		clear(); items.clear();
	}
	/**
		Reads the repaint counter so the rail's build depends on it: `repaint()` from a pointer or key handler then
		rebuilds the rail.
	**/
	public function bind():Void {
		painted = revision.value;
	}
	function repaint():Void {
		revision.value = painted + 1;
	}
	function itemAt(x:Float, y:Float):Null<String> {
		var point = new Point(x, y);
		for (id => node in items) {
			var resolved = node.resolved;
			if (resolved != null && resolved.hitTest(point.x, point.y)) return id;
		}
		return null;
	}
	/** The rail is a column: the icon lands before the first icon whose center is below the pointer. */
	function insertionAt(y:Float):Int {
		var from = source == null ? -1 : order.indexOf(source);
		if (from < 0) return -1;
		var index = 0;
		for (i in 0...order.length) {
			var node = items.get(order[i]);
			if (node == null || node.resolved == null) continue;
			var bounds = node.globalBounds();
			if (y > bounds.y + bounds.height / 2) index = i + 1;
		}
		return index == from || index == from + 1 ? -1 : index;
	}
	public function attach(root:RootModifier, order:Array<String>, model:SidebarModel, move:(String, Null<String>)->Void,
			context:BuildContext, menu:Null<(Null<String>, UiEvent)->Void>, started:Void->Void):Void {
		this.order = order;
		if (source != null && order.indexOf(source) < 0) clear();
		root.on(UiEventKind.PointerDown, function(event) {
			if (event.button == 1) {
				if (menu == null) return;
				clear();
				menu(itemAt(event.x, event.y), event);
				event.preventDefault(); event.stopPropagation();
				return;
			}
			if (event.button != 0) return;
			clear(); suppressClick = false;
			var id = itemAt(event.x, event.y);
			if (id == null || order.length < 2) return;
			// No pointer capture: the release still reaches the rail through the pressed button's path, and the
			// button's pressed state clears normally.
			source = id; pointer = event.pointerId; startX = event.x; startY = event.y;
		});
		root.on(UiEventKind.PointerMove, function(event) {
			if (source == null || pointer != event.pointerId) return;
			var dx = event.x - startX, dy = event.y - startY;
			if (!dragging && dx * dx + dy * dy < 36) return;
			if (!dragging) started();
			dragging = true; suppressClick = true;
			var next = insertionAt(event.y);
			event.preventDefault();
			if (next != insertion) { insertion = next; repaint(); }
		});
		root.on(UiEventKind.PointerUp, function(event) {
			if (event.button != 0 || source == null || pointer != event.pointerId) return;
			var from:String = source;
			var moved = dragging, target = dragging ? insertionAt(event.y) : -1;
			clear(); repaint();
			if (!moved) return;
			event.preventDefault();
			if (target >= 0) move(from, target < order.length ? order[target] : null);
		});
		root.on(UiEventKind.PointerCancel, function(event) {
			if (pointer != event.pointerId) return;
			clear(); repaint();
		});
		root.on(UiEventKind.KeyDown, function(event) {
			if (source != null && event.key == UiKey.Escape) {
				clear(); suppressClick = true; event.preventDefault(); repaint();
				return;
			}
			if (menu == null || !event.isContextMenuRequest()) return;
			// The focused button is inside its item's root; the manage item is not a mode and has no entry.
			var id:Null<String> = null;
			for (mode => item in items) if (item.contains(event.target)) id = mode;
			menu(id != null && model.find(id) != null ? id : null, event);
			event.preventDefault(); event.stopPropagation();
		}, UiEventPhase.Capture);
		root.on(UiEventKind.Click, function(event) {
			if (suppressClick) { event.preventDefault(); event.stopImmediatePropagation(); }
		}, UiEventPhase.Capture);
	}
}
