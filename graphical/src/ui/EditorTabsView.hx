package ui;

import config.Settings;

import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup;

import haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement;

import haxeon.ui.Rect;
import haxeon.ui.Color;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextLayout;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.editor.TextDocument;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.State;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.theme.TextRole;
import haxeon.ui.widgets.controls.Tabs;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;

/** Editor headers keep their natural widths inside a horizontally scrollable rail. */
class EditorTabsView implements View {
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

	public function build(context:BuildContext):RenderNode {
		return context.withScope(new Key("editor-tab-icons"), function() {
			var visibleTooltip = context.resourceState(context.id("tab-tooltip-visible"),
				function():Null<String> return null, function(_) {});
			var hover = context.resourceState(context.id("tab-tooltip-hover"),
				function() return new TooltipHoverGroup(context.animations, function(key) visibleTooltip.update(key), tooltipDelay),
				function(value) value.dispose()).value;
			hover.delaySeconds = tooltipDelay;
			var atlas = context.resourceState(context.id("seti-atlas"), function() return new SetiIconAtlas(),
				function(value) value.dispose()).value;
			var state = context.state(context.id("tab-scroll-state"), new TabScrollState()).value;
			// The rail's width at the last layout. Labels are ellipsized to it here, so a resize the rail's onResolved writes
			// is a tracked change that rebuilds them in the same frame.
			var labelViewport = context.state(context.id("tab-label-viewport-width"), -1.0);
			var labelViewportWidth = labelViewport.value;
			tabs.headerRevision = function() {
				var revision = dark + ":" + tooltipDelay + ":" + decorationRevision + ":" + visibleTooltip.value + ":" + context.animations.revision + ":" +
					state.controller.offsetX + ":" + state.controller.viewportWidth + ":" + labelViewportWidth;
				for (item in tabs.items) {
					var filename = filenames.get(item.key);
					var tint = tabColors.get(item.key);
					revision += ":" + item.key.length + ":" + item.key + ":" + item.label.length + ":" + item.label +
						":" + item.enabled + ":" + item.icon + ":" + filename + ":" + tooltips.get(item.key) + ":" + (item.onClose != null) +
						":" + (tint == null ? "" : tint.red + "," + tint.green + "," + tint.blue + "," + tint.alpha);
				}
				return revision;
			};
			var previousHeaderBuilt = tabs.onTabHeaderBuilt;
			tabs.onTabHeaderBuilt = function(key, node) {
				if (previousHeaderBuilt != null) previousHeaderBuilt(key, node);
				var tint = tabColors.get(key);
				if (tint == null) return;
				node.walk(function(part) {
					if (part.layout.text != null && part.layout.text.length > 0)
						part.layout.textColor = tint;
				});
			};
			var memo = context.state(context.id("tab-labels"), new Map<String, String>()).value;
			var typography = context.resolveTextRole(TextRole.Button, new TextStyleOverride(null, context.theme.tokens.tabHeaderFontSize, null, TextWrap.None));
			var widths = context.state(context.id("tab-natural-widths"), new Map<String, Float>()).value;
			var naturalWidths:Array<Float> = [];
			var chrome = Math.max(0, tabs.items.length - 1) * 4.0;
			for (item in tabs.items) {
				var textStyle = typography.textStyle;
				var widthKey = item.label + ":" + textStyle.font + ":" + textStyle.fontSize + ":" + textStyle.letterSpacing;
				var width = widths.get(widthKey);
				if (width == null) {
					width = item.label.length * 8.0;
					if (context.fonts != null) {
						var layout = TextLayout.createStyled(context.fonts, item.label, 100000.0, textStyle, typography.paragraphStyle);
						width = layout.measure().width;
						layout.dispose();
					}
					if ([for (_ in widths.keys()) 1].length > 128) widths.clear();
					widths.set(widthKey, width);
				}
				naturalWidths.push(width);
				chrome += 20.0 + (filenames.get(item.key) != null ? 28.0 : item.icon != null ? 22.0 : 0.0) +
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
			for (index in 0...tabs.items.length) {
				var item = tabs.items[index];
				var filename = filenames.get(item.key);
				if (filename != null) item.iconView = new SetiFileIcon(atlas, filename, dark);
				var textStyle = typography.textStyle;
				var cacheKey = labelWidth + ":" + item.label + ":" + textStyle.font + ":" + textStyle.fontSize + ":" + textStyle.letterSpacing;
				var label = memo.get(cacheKey);
				if (label == null && context.fonts != null) {
					var layout = TextLayout.createStyled(context.fonts, item.label, 100000.0, textStyle, typography.paragraphStyle);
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
				var displayed = new haxeon.ui.widgets.controls.Tabs.TabItem(item.key, item.label, item.content, item.enabled, item.icon, label);
				displayed.onClose = item.onClose;
				displayed.iconView = item.iconView;
			displayed.badgeCount = item.badgeCount;
				tabs.items[index] = displayed;
			}
			tabs.transformHeaderStrip = function(strip, buildContext) return buildRail(strip, buildContext, state,
				labelViewport, hover, visibleTooltip.value);
			return tabs.build(context);
		});
	}
	function buildRail(strip:RenderNode, context:BuildContext, state:TabScrollState, labelViewport:State<Float>,
			hover:TooltipHoverGroup, visibleTooltip:Null<String>):RenderNode {
		strip.layout.style.width = LayoutAxis.fit();
		var headers = strip.children.copy();
		var active:Null<RenderNode> = null;
		var viewport:Null<RenderNode> = null;
		for (index in 0...headers.length) {
			var header = headers[index].detach();
			if (tabs.items[index].key == tabs.selectedKey) active = header;
			var textStyle = new LayoutStyle();
			var tooltip = new TabTooltip("tab-tooltip:" + tabs.items[index].key,
				new BuiltTabView(header), new Text(tooltips.exists(tabs.items[index].key) ? tooltips.get(tabs.items[index].key) : tabs.items[index].label, textStyle, null,
					TextStyleOverride.paragraph(TextWrap.WordCharacter)),
				function() return viewport == null ? new Rect(0, 0, context.viewportWidth, context.viewportHeight) : viewport.globalBounds(),
				tooltipDelay, Below, hover, visibleTooltip == "tab-tooltip:" + tabs.items[index].key);
			tooltip.startAtAnchorMiddle = true;
			var built = tooltip.build(context);
			strip.add(built);
		}
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(context.theme.tokens.tabHeaderHeight);
		var scroll = new ScrollView("editor-tab-scroll", new BuiltTabView(strip), style, ScrollAxis.Horizontal, state.controller);
		scroll.showScrollbar = false;
		scroll.onScroll = function(event) {
			if (event.deltaX == 0 && state.controller.scrollBy(event.deltaY, 0)) {
				event.preventDefault();
				event.stopPropagation();
			}
		};
		viewport = scroll.build(context);
		viewport.setStyleIdentity("scroll-view", "editor-tab-scroll");
		viewport.onResolved(function(_) {
			var width = viewport.globalBounds().width;
			if (Math.abs(labelViewport.value - width) < 0.01) return;
			labelViewport.update(width);
		});
		if (active != null) active.onResolved(function(_) {
			if (active == null || viewport.resolved == null || active.resolved == null) return;
			var bounds = viewport.globalBounds();
			if (state.selected == tabs.selectedKey && state.width == bounds.width) return;
			state.selected = tabs.selectedKey;
			state.width = bounds.width;
			var tab = active.globalBounds();
			var next = state.controller.offsetX;
			if (tab.x < bounds.x) next += tab.x - bounds.x;
			else if (tab.x + tab.width > bounds.x + bounds.width) next += tab.x + tab.width - bounds.x - bounds.width;
			if (state.controller.jumpTo(next, 0)) context.requestLayoutFeedback();
		});
		return viewport;
	}

}

private class BuiltTabView implements View {
	final node:RenderNode;
	public function new(node:RenderNode) this.node = node;
	public function build(context:BuildContext):RenderNode return node;
}

private class TabScrollState {
	public final controller = new ScrollController();
	public var selected:String = "";
	public var width:Float = -1;
	public function new() {}
}
