package ui;

import config.Settings;

import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;

import haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement;

import haxeon.ui.Rect;
import haxeon.ui.Color;

import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.editor.TextDocument;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.controls.Tabs.TabItem;
import haxeon.ui.widgets.text.Text;
import std.reactive.Signal;

/**
	Editor tabs: haxeon's Tabs, whose strip scrolls horizontally and keeps the active tab in view, with labels shortened
	to share the rail's width, file icons, decoration tints and a tooltip per tab. Tabs descriptions are read-only, so
	this describes the strip again from the caller's, with its own items and an onTabHeaderBuilt that tints each header
	and hangs its tooltip there.
**/
class EditorTabsView implements Stateful<EditorTabsState> {
	public static final Kind = new StyleType("editor-tabs");
	static inline final LABEL_WIDTH = 180.0;
	final tabs:Tabs;
	final filenames:Map<String, String>;
	final dark:Bool;
	final tooltipDelay:Float;
	final tabColors:Map<String, Color>;
	final decorationRevision:Int;
	final tooltips:Map<String, String>;

	public function new(tabs:Tabs, filenames:Map<String, String>, dark:Bool, tooltipDelay:Float = Settings.DEFAULT_TOOLTIP_DELAY,
			?tabColors:Map<String, Color>, decorationRevision:Int = 0, ?tooltips:Map<String, String>) {
		this.tooltips = tooltips == null ? new Map() : tooltips;
		this.tabs = tabs;
		this.filenames = filenames;
		this.dark = dark;
		this.tooltipDelay = tooltipDelay;
		this.tabColors = tabColors == null ? new Map() : tabColors;
		this.decorationRevision = decorationRevision;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):EditorTabsState
		return new EditorTabsState(context, tooltipDelay);

	public function body(context:BuildContext, state:EditorTabsState):ViewRoot {
		var visibleTooltip = state.visibleTooltip;
		var hover = state.hover;
		hover.delaySeconds = tooltipDelay;
		var atlas = state.atlas;
		var rail = state.rail;
		// The rail's width at the last layout. Labels are ellipsized to it here; afterBuild writes a new width, which is a
		// tracked change that rebuilds them before the frame is published.
		var labelViewport = state.labelViewport;
		var labelViewportWidth = labelViewport.value;
		var memo = state.memo;
		var computed = context.resolveStyle(Text.roleTarget(TextRole.Button), null);
		var tabOverride = new TextStyleOverride(null, context.theme.tokens.tabHeaderFontSize, null, null, null, TextWrap.None);
		var resolvedTextStyle = tabOverride.applyText(computed.textStyle(), context.rootSize());
		var typography = {
			textStyle: resolvedTextStyle,
			paragraphStyle: tabOverride.applyParagraph(computed.paragraphStyle(), resolvedTextStyle.fontSize, context.rootSize())
		};
		var widths = state.widths;
		var naturalWidths:Array<Float> = [];
		var chrome = Math.max(0, tabs.items.length - 1) * 4.0;
		for (item in tabs.items) {
			var textStyle = typography.textStyle;
			var widthKey = item.label + ":" + textStyle.font + ":" + textStyle.fontSize + ":" + textStyle.letterSpacing;
			var width = widths.get(widthKey);
			if (width == null) {
				width = item.label.length * 8.0;
				if (context.fonts != null) {
					var layout = TextLayout.create(context.fonts, item.label, 100000.0, textStyle, typography.paragraphStyle);
					width = layout.measure().width;
					layout.dispose();
				}
				if ([for (_ in widths.keys()) 1].length > 128) widths.clear();
				widths.set(widthKey, width);
			}
			naturalWidths.push(width);
			chrome += 20.0 + (filenames.get(item.key) != null ? 28.0 : (item.icon != null || item.iconView != null) ? 22.0 : 0.0) +
				(item.onClose != null ? 28.0 : 0.0);
		}
		var available = (labelViewportWidth > 0 ? labelViewportWidth : context.viewportWidth) - chrome;
		var low = LABEL_WIDTH, high = Math.max(LABEL_WIDTH, available);
		// Share spare width among long titles; short titles keep their natural width.
		for (_ in 0...16) {
			var candidate = (low + high) / 2;
			var total = 0.0;
			for (width in naturalWidths) total += Math.min(width, candidate);
			if (total <= available) low = candidate; else high = candidate;
		}
		var labelWidth = Math.floor(low);
		var items:Array<TabItem> = [];
		for (item in tabs.items) {
			var filename = filenames.get(item.key);
			var iconView:Null<View> = filename != null ? new SetiFileIcon(atlas, filename, dark) : (item.iconView == null ? null : item.iconView.view);
			var textStyle = typography.textStyle;
			var cacheKey = labelWidth + ":" + item.label + ":" + textStyle.font + ":" + textStyle.fontSize + ":" + textStyle.letterSpacing;
			var label = memo.get(cacheKey);
			if (label == null && context.fonts != null) {
				var layout = TextLayout.create(context.fonts, item.label, 100000.0, textStyle, typography.paragraphStyle);
				label = item.label;
				if (layout.measure().width > labelWidth) {
					var document = new TextDocument(item.label);
					var low = 0, high = document.codepointCount;
					while (low < high) {
						var count = (low + high + 1) >> 1;
						var candidate = document.sliceCodepoints(0, count) + "…";
						layout.setText(candidate);
						if (layout.measure().width <= labelWidth) low = count; else high = count - 1;
					}
					label = document.sliceCodepoints(0, low) + "…";
				}
				layout.dispose();
				if ([for (_ in memo.keys()) 1].length > 128) memo.clear();
				memo.set(cacheKey, label);
			}
			items.push(new TabItem(item.key, item.label, item.content.view, item.enabled, item.icon, label, item.badgeCount, iconView,
				item.onClose == null ? null : item.onClose.call));
		}
		var visible = visibleTooltip.value;
		var headerBuilt = tabs.onTabHeaderBuilt == null ? null : tabs.onTabHeaderBuilt.call;
		var bounds = function() return rail.bounds == null ? new Rect(0, 0, context.viewportWidth, context.viewportHeight) : rail.bounds;
		var described = new Tabs(items, tabs.selectedKey,
			tabs.onChange == null ? null : tabs.onChange.call,
			tabs.style,
			tabs.onTabDragStart == null ? null : tabs.onTabDragStart.call,
			tabs.onTabDragMove == null ? null : tabs.onTabDragMove.call,
			tabs.onTabDragEnd == null ? null : tabs.onTabDragEnd.call,
			tabs.onTabDragCancel == null ? null : tabs.onTabDragCancel.call,
			tabs.selectionMode,
			function(key, header) {
				if (headerBuilt != null) headerBuilt(key, header);
				tint(key, header);
				hangTooltip(context, key, header, hover, visible, bounds);
			},
			tabs.onTabContextMenu == null ? null : tabs.onTabContextMenu.call,
			tabs.headerTrailing,
			tabs.keepPages,
			tabs.styleId);
		var root = context.build(described);
		context.afterBuild(function() {
			if (root.resolved == null) return;
			var area = root.globalBounds();
			rail.bounds = area;
			if (Math.abs(labelViewport.value - area.width) < 0.01) return;
			labelViewport.value = area.width;
		});
		return root;
	}

	/** Draws a decorated file's tab title in its decoration color. */
	function tint(key:String, header:RenderNode):Void {
		var tint = tabColors.get(key);
		if (tint == null) return;
		header.walk(function(part) {
			if (part.text != null && part.text.length > 0)
				part.textColor = tint;
		});
	}

	/**
		Hangs the tab's tooltip in its header, over the whole header and never hit, so the strip's button keeps its pointer
		events. The header's hover drives the shared group, which shows the tooltip, as a tooltip wrapped around the header
		did.
	**/
	function hangTooltip(context:BuildContext, key:String, header:RenderNode, hover:TooltipHoverGroup, visible:Null<String>,
			bounds:Void->Rect):Void {
		var tooltipKey = "tab-tooltip:" + key;
		header.on(UiEventKind.HoverEnter, function(event) {
			if (event.target.equals(header.id)) hover.enter(tooltipKey);
		});
		header.on(UiEventKind.HoverLeave, function(event) {
			if (event.target.equals(header.id)) hover.leave(tooltipKey);
		});
		header.on(UiEventKind.PointerDown, function(_) hover.cancel(), UiEventPhase.Capture);
		var tooltip = new TabTooltip(tooltipKey, new TabTooltipAnchor(),
			new Text(tooltips.exists(key) ? tooltips.get(key) : labelOf(key), new LayoutStyle(), null,
				TextStyleOverride.paragraph(TextWrap.WordCharacter)),
			bounds, tooltipDelay, Below, hover, visible == tooltipKey, startAtAnchorMiddle: true);
		var modifier = new RootModifier();
		modifier.positioning = LayoutPositioning.Absolute;
		modifier.positionX = 0;
		modifier.positionY = 0;
		modifier.width = LayoutAxis.grow();
		modifier.height = LayoutAxis.fixed(context.pixels(context.theme.tokens.tabHeaderHeight));
		modifier.clipToParent = false;
		modifier.hitTestSelf = false;
		header.add(context.buildKeyed(new Key(tooltipKey), tooltip, modifier));
	}

	function labelOf(key:String):String {
		for (item in tabs.items) if (item.key == key) return item.label;
		return key;
	}
}

private class EditorTabsState implements Disposable {
	public final visibleTooltip:Signal<Null<String>> = new Signal(null);
	public final hover:TooltipHoverGroup;
	public final atlas:SetiIconAtlas = new SetiIconAtlas();
	public final rail:TabRailState = new TabRailState();
	public final labelViewport:Signal<Float> = new Signal(-1.0);
	public final memo:Map<String, String> = new Map();
	public final widths:Map<String, Float> = new Map();

	public function new(context:BuildContext, tooltipDelay:Float) {
		hover = new TooltipHoverGroup(context.animations, function(key) visibleTooltip.value = key, tooltipDelay);
	}

	public function dispose():Void {
		hover.dispose();
		atlas.dispose();
	}
}

/** Where the rail was at the last layout: the area tab tooltips stay within. Read when they build; never tracked. */
private class TabRailState {
	public var bounds:Null<Rect> = null;
	public function new() {}
}

/** The box a tab's tooltip hangs from: the header's whole area, drawn over it and never hit. */
private class TabTooltipAnchor implements View {
	public function new() {}
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		var node = context.createNode(context.rootId("tab-tooltip-anchor"), LayoutVisualKind.Box, style);
		node.hitTestSelf = false;
		return node;
	}
}
