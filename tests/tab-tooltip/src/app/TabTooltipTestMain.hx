package app;

import haxeon.ui.widgets.overlays.Tooltip.TooltipHoverDelay;
import ui.TabTooltip;
import haxeon.ui.Rect;
import haxeon.ui.animation.AnimationScheduler;
import config.Settings;

private class ExplorerInputModel implements haxeon.ui.widgets.collections.TreeView.TreeViewModel {
	public function new() {}
	public function rootCount():Int return 2;
	public function rootRange(start:Int, count:Int):Array<haxeon.ui.widgets.collections.TreeView.TreeRootMetadata>
		return [for (i in start...Std.int(Math.min(2, start + count))) new haxeon.ui.widgets.collections.TreeView.TreeRootMetadata("file" + i)];
	public function rootKeyAt(index:Int):String return "file" + index;
	public function childCount(key:String):Int return 0;
	public function childKeyAt(key:String, index:Int):String return "";
	public function initiallyExpanded(key:String):Bool return false;
	public function estimatedExtent():Float return 24;
	public function extentIsUniform():Bool return true;
	public function extentAt(key:String):Float return 24;
	public function buildItem(key:String):haxeon.ui.core.View return new haxeon.ui.widgets.text.Text(key);
	public function revision():Int return 0;
}

private class ToolbarTooltipFixture implements haxeon.ui.core.View {
	final offset:Float;
	public function new(offset:Float) this.offset = offset;
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var style = new haxeon.ui.LayoutStyle();
		style.width = haxeon.ui.LayoutAxis.fixed(24);
		style.height = haxeon.ui.LayoutAxis.fixed(24);
		var anchor = new haxeon.ui.widgets.controls.Button("+", style, function() {}, styleId: "fixture-toolbar-button");
		var tooltip = new haxeon.ui.widgets.overlays.Tooltip(anchor,
			new haxeon.ui.widgets.text.Text("New Codex"), offset, 36);
		var container = new haxeon.ui.LayoutStyle();
		container.width = haxeon.ui.LayoutAxis.grow();
		container.height = haxeon.ui.LayoutAxis.grow();
		container.padding = new haxeon.ui.Insets(80, 40, 0, 0);
		return new haxeon.ui.widgets.layout.Column(
			[new haxeon.ui.widgets.Keyed("tooltip", tooltip)], container).build(context);
	}
}

private class TooltipTypographyFixture implements haxeon.ui.core.View {
	final standard:Bool;
	public function new(standard:Bool) this.standard = standard;
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var anchorStyle = new haxeon.ui.LayoutStyle();
		anchorStyle.width = haxeon.ui.LayoutAxis.fixed(32); anchorStyle.height = haxeon.ui.LayoutAxis.fixed(32);
		var anchor = new haxeon.ui.widgets.controls.Button("+", anchorStyle, null, styleId: "typography-trigger");
		var content = new haxeon.ui.widgets.layout.Column([
			new haxeon.ui.widgets.Keyed("plain", new haxeon.ui.widgets.text.Text("Plain tooltip")),
			new haxeon.ui.widgets.Keyed("wrapped", new haxeon.ui.widgets.text.Text("Wrapped tooltip", null, null,
				haxeon.ui.core.TextStyleOverride.paragraph(haxeon.ui.TextStyle.TextWrap.WordCharacter))),
			new haxeon.ui.widgets.Keyed("rich", new haxeon.ui.widgets.text.Text("Rich tooltip", null, null,
				haxeon.ui.core.TextStyleOverride.text(haxeon.ui.Length.px(17))))
		]);
		var tooltip:haxeon.ui.core.View;
		if (standard) tooltip = new haxeon.ui.widgets.overlays.Tooltip(anchor, content, 0, 36);
		else tooltip = new TabTooltip("typography-tab-tooltip", anchor, content,
			function() return new Rect(0, 0, context.viewportWidth, context.viewportHeight), 0,
			Below, new haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup(context.animations, function(_) {}, 0), true);
		return new haxeon.ui.widgets.layout.Column([
			new haxeon.ui.widgets.Keyed("outside", new haxeon.ui.widgets.text.Text("Outside text")),
			new haxeon.ui.widgets.Keyed("tooltip", tooltip)
		]).build(context);
	}
}

private class NarrowTooltipFixture implements haxeon.ui.core.View {
	final placement:haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement;
	final midpoint:Bool;
	public function new(placement:haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement = Below, midpoint:Bool = false) {
		this.placement = placement; this.midpoint = midpoint;
	}
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var anchorStyle = new haxeon.ui.LayoutStyle();
		anchorStyle.width = haxeon.ui.LayoutAxis.fixed(24);
		anchorStyle.height = haxeon.ui.LayoutAxis.fixed(24);
		var group = new haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup(context.animations, function(_) {}, 0);
		var tooltip = new TabTooltip("narrow-tooltip", new haxeon.ui.widgets.text.Text("+", anchorStyle),
			new haxeon.ui.widgets.text.Text("Open", null, null,
				new haxeon.ui.core.TextStyleOverride(null, haxeon.ui.Length.px(13), null, null, null, haxeon.ui.TextStyle.TextWrap.WordCharacter)),
			function() return new Rect(0, 0, 800, 600), 0, placement, group, true, startAtAnchorMiddle: midpoint);
		return tooltip.build(context);
	}
}

private class ClippedToolbarFixture implements haxeon.ui.core.View {
	public function new() {}
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var style = new haxeon.ui.LayoutStyle();
		style.width = haxeon.ui.LayoutAxis.fixed(40);
		style.height = haxeon.ui.LayoutAxis.fixed(40);
		style.clipHorizontal = true;
		style.clipVertical = true;
		var root = new haxeon.ui.core.RenderNode(context.id("clipped-toolbar"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, style);
		root.add(new NarrowTooltipFixture().build(context));
		return root;
	}
}

private class EllipsisFixture implements haxeon.ui.core.View {
	public var width:Float;
	public var value:String;
	public var middle:Bool;
	public final label:haxeon.ui.widgets.text.MiddleEllipsisText;
	public function new(width:Float, value:String, middle:Bool, fontSize:Float) {
		this.width = width; this.value = value; this.middle = middle;
		label = new haxeon.ui.widgets.text.MiddleEllipsisText(value, middle,
			new haxeon.ui.core.TextStyleOverride(null, haxeon.ui.Length.px(fontSize), null, null, null, haxeon.ui.TextStyle.TextWrap.None));
	}
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var style = new haxeon.ui.LayoutStyle();
		style.width = haxeon.ui.LayoutAxis.fixed(width);
		return new haxeon.ui.widgets.layout.Row([new haxeon.ui.widgets.Keyed("label", label)], style).build(context);
	}
}

/**
	A UiContext's animation scheduler, advanced as a host frame advances it: AnimationScheduler's constructor and advance
	are internal to haxeon-ui on haxeon main (7cdeb7c1d), so a frame's deltaSeconds drives it.
**/
private class FrameClock {
	public final context:haxeon.ui.core.UiContext = new haxeon.ui.core.UiContext();
	public var scheduler(get, never):AnimationScheduler;
	final view:EmptyView = new EmptyView();
	public function new() {}
	function get_scheduler():AnimationScheduler return context.animations;
	public function advance(seconds:Float):Void {
		var frame = new haxeon.ui.LayoutFrame(1, 1);
		frame.deltaSeconds = seconds;
		context.submit(view, frame);
	}
	public function dispose():Void context.dispose();
}

private class EmptyView implements haxeon.ui.core.View {
	public function new() {}
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot
		return new haxeon.ui.core.RenderNode(context.id("frame-clock"), haxeon.ui.core.RenderNode.LayoutVisualKind.Box, new haxeon.ui.LayoutStyle());
}

/** A Custom node sized fit(0, maxWidth) by fit(0, maxHeight), which hands on the constraints layout measures it with. */
private class ConstraintsProbe implements haxeon.ui.core.View {
	final maxWidth:Float;
	final maxHeight:Float;
	final capture:haxeon.ui.LayoutContent.LayoutMeasureConstraints->Void;
	public function new(maxWidth:Float, maxHeight:Float, capture:haxeon.ui.LayoutContent.LayoutMeasureConstraints->Void) {
		this.maxWidth = maxWidth; this.maxHeight = maxHeight; this.capture = capture;
	}
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot {
		var style = new haxeon.ui.LayoutStyle();
		style.width = haxeon.ui.LayoutAxis.fit(0, maxWidth);
		style.height = haxeon.ui.LayoutAxis.fit(0, maxHeight);
		var node = new haxeon.ui.core.RenderNode(context.id("constraints-probe:" + maxWidth + "x" + maxHeight),
			haxeon.ui.core.RenderNode.LayoutVisualKind.Custom, style);
		node.intrinsicContent = new haxeon.ui.LayoutContent.LayoutMeasuredContent(function(constraints) {
			capture(constraints);
			return new haxeon.ui.LayoutContent.LayoutMeasureResult(0, 0);
		});
		return node;
	}
}

@:access(haxeon.ui.widgets.WindowFrame)

class TabTooltipTestMain {
	static function require(value:Bool, message:String):Void { if (!value) throw message; }

	/** Constraints as layout gives them (LayoutMeasureConstraints' constructor is internal to haxeon-ui, f7577d520). */
	static function measureConstraints(context:haxeon.ui.core.UiContext, maxWidth:Float, maxHeight:Float):haxeon.ui.LayoutContent.LayoutMeasureConstraints {
		var captured:Null<haxeon.ui.LayoutContent.LayoutMeasureConstraints> = null;
		context.submit(new ConstraintsProbe(maxWidth, maxHeight, function(constraints) captured = constraints), new haxeon.ui.LayoutFrame(800, 600));
		var result = captured;
		if (result == null) throw "layout did not measure the constraints probe";
		require(result.minWidth == 0 && result.maxWidth == maxWidth && result.minHeight == 0 && result.maxHeight == maxHeight,
			"constraints probe measured with unexpected constraints");
		return result;
	}
	static function checkTooltipTypography(fonts:haxeon.ui.FontCollection):Void {
		for (dark in [false, true]) for (standard in [false, true]) for (size in [13.0, 15.0]) for (density in [1.0, 2.0]) {
			var theme = ui.ExosuitPalette.theme(dark);
			if (size != 13) theme.tokens.tooltipFontSize = haxeon.ui.Length.px(size);
			var context = new haxeon.ui.core.UiContext(null, fonts, theme);
			// The tooltip outline is the app's rule over haxeon's theme, which the context's theme refresh drops: as ExosuitApp.
			context.setStyleSheet(ui.ExosuitPalette.styleSheet(theme, dark));
			context.buildContext.environment.pixelDensity = density;
			var fixture = new haxeon.ui.widgets.overlays.Tooltip.TooltipOverlayHost(new TooltipTypographyFixture(standard));
			var root = context.submit(fixture, new haxeon.ui.LayoutFrame(320, 240));
			var anchor:haxeon.ui.core.RenderNode = null;
			root.walk(function(node) { if (node.styleId == "typography-trigger") anchor = node; });
			var bounds = anchor.globalBounds();
			context.pointerMove(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
			root = context.submit(fixture, new haxeon.ui.LayoutFrame(320, 240));
			var labels = 0;
			root.walk(function(node) {
				if (node.styleType == "tooltip") {
					var border = node.computedStyle.getColor(haxeon.ui.style.StyleProperty.BorderColor);
					require(border.red == theme.tokens.border.red && border.green == theme.tokens.border.green && border.blue == theme.tokens.border.blue,
						"tooltip border is not the subtle theme border");
				}
				if (node.text == null) return;
				var expected = switch node.text {
					case "Plain tooltip", "Wrapped tooltip": size;
					case "Rich tooltip": 17.0;
					case "Outside text": 16.0;
					case _: return;
				};
				require(node.textStyle.fontSize == expected, "tooltip typography lost inheritance or an explicit override: " + node.text + " actual=" + node.textStyle.fontSize + " expected=" + expected + " standard=" + standard);
				labels++;
			});
			require(labels == 4, "tooltip typography fixture lost labels");
			context.dispose();
		}
	}

	static function sharedControlTiming():Void {
		var clock=new FrameClock();
		var scheduler=clock.scheduler;
		var visible:Null<String>=null;
		var group=new haxeon.ui.widgets.overlays.Tooltip.TooltipHoverGroup(scheduler,function(key) visible=key,Settings.DEFAULT_TOOLTIP_DELAY);
		group.enter("terminal");clock.advance(0.4);
		require(visible==null,"Workbench control tooltip opened before the configured delay");
		group.leave("terminal");clock.advance(1);
		require(visible==null && scheduler.activeCount==0,"Passing over a control left a pending tooltip");
		group.enter("terminal");clock.advance(0.81);
		require(visible=="terminal","Deliberate hover did not reveal the control tooltip");
		group.leave("terminal");group.enter("agent");
		require(visible=="agent","Adjacent control restarted the delay after the group was warm");
		group.cancel();clock.advance(1);
		require(visible==null && scheduler.activeCount==0,"Click dismissal left a visible or pending tooltip");
		group.enter("actions");clock.advance(0.4);
		require(visible==null,"A click did not reset the group's initial delay");
		group.cancel();group.delaySeconds=1.2;
		group.enter("actions");clock.advance(0.9);
		require(visible==null,"Control tooltips ignored a customized delay");
		clock.advance(0.31);require(visible=="actions","Custom control tooltip delay never completed");
		group.cancel();group.delaySeconds=0;group.enter("terminal");
		require(visible=="terminal","Zero delay preference was not honored");
		group.cancel();group.delaySeconds=1.2;group.enter("agent");group.dispose();clock.advance(2);
		require(visible==null && scheduler.activeCount==0,"Unmounted controls left a hover timer running");
		clock.dispose();
	}

	static function main():Int {
		sharedControlTiming();
		// Every rim point has one resize direction, including the wider corner
		// arms; inset controls remain client space even close to a corner.
		for (size in [[900, 600], [32, 24], [8, 8]]) {
			var regions = haxeon.ui.widgets.WindowFrame.resizeRegions(size[0], size[1]);
			for (y in 0...size[1]) for (x in 0...size[0]) {
				var count = 0;
				for (region in regions) {
					require(region.x >= 0 && region.y >= 0 && region.x + region.width <= size[0] && region.y + region.height <= size[1],
						"resize region escaped a small window");
					if (x >= region.x && y >= region.y && x < region.x + region.width && y < region.y + region.height) count++;
				}
				var rim = x < Math.min(6, size[0] / 2) || x >= size[0] - Math.min(6, size[0] / 2)
					|| y < Math.min(6, size[1] / 2) || y >= size[1] - Math.min(6, size[1] / 2);
				require(count == (rim ? 1 : 0), "resize rim has gaps, overlaps, or covers interior controls");
			}
		}
		var corners = haxeon.ui.widgets.WindowFrame.resizeRegions(900, 600);
		for (point in [[18, 2], [2, 18]]) {
			var diagonal = false;
			for (region in corners) if (point[0] >= region.x && point[1] >= region.y && point[0] < region.x + region.width && point[1] < region.y + region.height)
				diagonal = region.kind == nativekit.ffi.NativeKitTypes.WindowDecorationRegionKind.ResizeNorthwest;
			require(diagonal, "expanded corner arm did not select diagonal resize");
		}
		var clock = new FrameClock();
		var scheduler = clock.scheduler;
		var visible = false;
		var reveals = 0;
		var delay = new TooltipHoverDelay(scheduler, function(value) { visible = value; if (value) reveals++; });
		delay.start(); clock.advance(0.4);
		require(!visible, "tooltip appeared before the delay");
		delay.cancel(); clock.advance(1);
		require(!visible && scheduler.activeCount == 0, "leaving a tab did not cancel its pending tooltip");
		delay.start(); clock.advance(0.4); delay.cancel(); delay.start(); clock.advance(0.5);
		require(!visible, "reentering reused the previous hover's elapsed time");
		clock.advance(0.31);
		require(visible && reveals == 1 && scheduler.activeCount == 0, "deliberate hover did not reveal exactly once");
		delay.cancel(); require(!visible, "click/leave did not hide visible tooltip");
		delay.durationSeconds = 0.2; delay.start(); clock.advance(0.21);
		require(visible, "configured delay was ignored");
		delay.cancel(); delay.start(); delay.dispose(); clock.advance(2); delay.start();
		require(!visible && scheduler.activeCount == 0 && reveals == 2, "removed tab retained or restarted its timer");
		clock.dispose();
		// Tooltip.place and placeRight are gone on haxeon main (892c37c80): a LayoutAnchor places the tooltip in the layout
		// solve, and the fixtures below check where it lands.
		var fonts = haxeon.ui.FontCollection.create();
		fonts.add(Sys.getCwd() + "/../../haxeon/packages/ui/assets/fonts/IBMPlexSans-Regular.ttf");
		checkTooltipTypography(fonts);
		// The window's tooltip host keeps every lifted tooltip's anchor before it while components run again alone and drop
		// tooltips; haxeon's TooltipOverlayHost keeps the dropped ones and the layout fails (LiftedTooltipHost).
		for (seed in 1...6) {
			var fuzz = OverlayLiftFuzz.run(fonts, 2000, seed);
			require(fuzz == null, "lifted tooltips, seed " + seed + ": " + fuzz);
		}
		var upstream = OverlayLiftFuzz.run(fonts, 2000, 1, true);
		require(upstream != null && upstream.indexOf("layout anchor must name a node before") >= 0,
			"the fuzz no longer finds TooltipOverlayHost's dropped tooltips; LiftedTooltipHost may be unneeded: " + upstream);
		var session = haxeon.ui.LayoutSession.create();
		var light = ui.ExosuitPalette.theme(false);
		var context = new haxeon.ui.core.UiContext(session, fonts, light);
		context.setStyleSheet(ui.ExosuitPalette.styleSheet(light, false));
		var fixture = new NarrowTooltipFixture();
		var root:haxeon.ui.core.RenderNode = null;
		for (_ in 0...4) root = context.submit(fixture, new haxeon.ui.LayoutFrame(800, 600));
		var open:haxeon.ui.core.RenderNode = null;
		root.walk(function(node) { if (node.text == "Open") open = node; });
		var paintedTooltip = false;
		root.walk(function(node) {
			if (node.styleType != "tooltip") return;
			require(node.visualKind == haxeon.ui.core.RenderNode.LayoutVisualKind.Custom,
				"tooltip surface cannot host its themed paint decorations");
			var decorations = node.computedStyle.getDecorations();
			require(decorations != null && decorations.decorations.length == 2
				&& decorations.decorations[1].kind == haxeon.ui.style.Decoration.DecorationKind.Border,
				"tooltip theme did not attach a painted border");
			var effects = node.computedStyle.getEffects(haxeon.ui.style.StyleProperty.Effects);
			require(effects != null && effects.effects.length == 1
				&& effects.effects[0].kind == haxeon.ui.style.VisualEffect.EffectKind.DropShadow,
				"tooltip theme did not attach a painted drop shadow");
			paintedTooltip = true;
		});
		require(paintedTooltip, "tooltip fixture did not build a styled tooltip");
		require(open != null && open.globalBounds().width > 25 && open.globalBounds().height < 25,
			"short tooltip wrapped to its narrow anchor: " + (open == null ? "missing" : open.globalBounds().width + " x " + open.globalBounds().height));
		var midpointRoot = context.submit(new haxeon.ui.widgets.overlays.Tooltip.TooltipOverlayHost(new NarrowTooltipFixture(Below, true)),
			new haxeon.ui.LayoutFrame(800, 600));
		var midpointTip:haxeon.ui.core.RenderNode = null;
		midpointRoot.walk(function(node) { if (node.styleType == "tooltip") midpointTip = node; });
		require(midpointTip != null && midpointTip.globalBounds().x == 12,
			"lifted tooltip did not resolve at the 24px anchor midpoint");
		var clippedRoot = context.submit(new ClippedToolbarFixture(), new haxeon.ui.LayoutFrame(800, 600));
		var escapedTip:haxeon.ui.core.RenderNode = null;
		clippedRoot.walk(function(node) { if (node.styleType == "tooltip") escapedTip = node; });
		require(escapedTip != null && escapedTip.globalBounds().width > 40,
			"toolbar tooltip did not cross its clipped ancestor");
		var escapedGeometry:haxeon.ui.ResolvedLayoutItem = cast escapedTip.resolved;
		require(escapedGeometry.clipBounds.width == 800 && escapedGeometry.clipBounds.height == 600,
			"unclipped tooltip inherited sidebar clipping instead of viewport clipping");

		var overlayFixture = new haxeon.ui.widgets.overlays.Tooltip.TooltipOverlayHost(new ClippedToolbarFixture());
		for (_ in 0...3) {
			var overlayRoot = context.submit(overlayFixture, new haxeon.ui.LayoutFrame(800, 600));
			var liftedTip:haxeon.ui.core.RenderNode = null;
			overlayRoot.walk(function(node) { if (node.styleType == "tooltip") liftedTip = node; });
			require(liftedTip != null && liftedTip.parent == overlayRoot,
				"tooltip remained inside the clipped toolbar stacking context");
			require(liftedTip.globalBounds().y >= 28 && liftedTip.globalBounds().x >= 6,
				"lifted tooltip lost its anchor placement");
		}

		for (offset in [-32.0, -200.0, 900.0]) {
			var toolbarFixture = new haxeon.ui.widgets.overlays.Tooltip.TooltipOverlayHost(new ToolbarTooltipFixture(offset));
			context.submit(toolbarFixture, new haxeon.ui.LayoutFrame(800, 600));
			context.pointerMove(90, 50);
			var toolbarRoot = context.submit(toolbarFixture, new haxeon.ui.LayoutFrame(800, 600));
			var toolbarTip:haxeon.ui.core.RenderNode = null;
			toolbarRoot.walk(function(node) { if (node.styleType == "tooltip") toolbarTip = node; });
			require(toolbarTip != null && toolbarTip.style.visible, "toolbar tooltip did not open on hover");
			var tipBounds = toolbarTip.globalBounds();
			require(tipBounds.x >= 6 && tipBounds.x + tipBounds.width <= 794 && tipBounds.y == 76,
				"lifted toolbar tooltip lost its anchor or escaped the window");
			if (offset == -32) require(tipBounds.x == 48, "toolbar tooltip used window coordinates for an anchor offset");
			context.pointerMove(790, 590);
		}

		var sideRoot = context.submit(new NarrowTooltipFixture(Right), new haxeon.ui.LayoutFrame(800, 600));
		var sideTip:haxeon.ui.core.RenderNode = null;
		sideRoot.walk(function(node) { if (node.styleType == "tooltip") sideTip = node; });
		require(sideTip != null && sideTip.globalBounds().x >= 32,
			"right tooltip resolved below its anchor: " + (sideTip == null ? "missing" : Std.string(sideTip.globalBounds().x)));
		for (fontSize in [11.0, 13.0, 13.5, 17.25]) {
			var style = new haxeon.ui.TextStyle(fontSize);
			var paragraph = new haxeon.ui.TextStyle.ParagraphStyle(haxeon.ui.TextStyle.TextWrap.None);
			var layout = haxeon.ui.TextLayout.create(fonts, "Open", 10000, style, paragraph);
			var fullWidth = layout.measure().width;
			for (middle in [false, true]) {
				for (available in [fullWidth + 0.5, fullWidth, fullWidth - 0.5, 1.0, 0.0]) {
					var ellipsis = new EllipsisFixture(available, "Open", middle, fontSize);
					for (_ in 0...4) root = context.submit(ellipsis, new haxeon.ui.LayoutFrame(800, 600));
					// Layout cuts the label's text at the width it gives it (haxeon main: LayoutNode.truncation), so the text shown
					// is the resolved geometry's, and the layout snaps the label's natural width: text that fits only exactly may
					// be cut. Any overflow, subpixel included, still is.
					var shown = "";
					var truncated = false;
					root.walk(function(node) {
						if (node.text == null) return;
						var geometry = node.resolved;
						truncated = geometry != null && geometry.shownText != null;
						shown = geometry == null || geometry.shownText == null ? node.text : geometry.shownText;
					});
					if (available < fullWidth) require(truncated, "ellipsis ignored subpixel overflow");
					if (available > fullWidth) require(!truncated, "ellipsis cut text that fits");
					layout.setText(shown);
					require(layout.measure().width <= available + 0.0001, "ellipsis itself exceeded available width");
					if (available <= 1) require(shown == "", "unfittable ellipsis must not paint a clipped marker");
				}
			}
			layout.dispose();
			var editor = new haxeon.ui.widgets.text.TextEditorLayout(fonts, "Open", 200.5, style, paragraph);
			var metrics = editor.measure();
			require(editor.hitTest(0, metrics.height + 40).offset == 4 && editor.hitTest(100, metrics.height + 40).offset == 4,
				"blank space below document must hit its end independently of x");
			require(editor.hitTest(0, metrics.height / 2).offset == 0,
				"document-end clamping changed hit testing inside the last line");
			var measured = editor.measureForConstraints(measureConstraints(context, 200.5, 100));
			require(measured.width == metrics.width && measured.height == metrics.height,
				"editor measurement changed fractional shaping geometry");
			var bounded = editor.measureForConstraints(measureConstraints(context, 10.5, 8.5));
			require(bounded.width <= 10.5 && bounded.height <= 8.5, "editor measurement exceeded hard constraints");
			editor.dispose();
		}
		var treeStyle = new haxeon.ui.LayoutStyle();
		treeStyle.width = haxeon.ui.LayoutAxis.fixed(200);
		treeStyle.height = haxeon.ui.LayoutAxis.fixed(150);
		var treeController = new haxeon.ui.widgets.collections.TreeView.TreeController();
		var tree = new haxeon.ui.widgets.collections.TreeView(new ExplorerInputModel(), treeStyle,
			onItemClicked: function(_, _) { /* Preview presentation preserves focus. */ },
			treeController: treeController);
		var treeFocused = false;
		var commands:Array<String> = [];
		var treeInput = new ui.ExplorerTreeInput(tree, function() { treeFocused = true; }, function(command) { commands.push(command); });
		var treeRoot = context.submit(treeInput, new haxeon.ui.LayoutFrame(800, 600));
		var row:haxeon.ui.core.RenderNode = null;
		treeRoot.walk(function(node) {
			if (node.semantics != null && node.semantics.role == haxeon.ui.semantics.Semantics.AccessibilityRole.TreeItem && node.semantics.label == "file0") row = node;
		});
		require(row != null, "missing explorer fixture row");
		var rowBounds = row.globalBounds();
		context.pointerDown(rowBounds.x + 50, rowBounds.y + 12, 0);
		context.pointerUp(rowBounds.x + 50, rowBounds.y + 12, 0);
		context.submit(treeInput, new haxeon.ui.LayoutFrame(800, 600));
		require(treeFocused, "preview click retained editor command focus");
		context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, haxeon.ui.core.UiKey.Delete);
		context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, haxeon.ui.core.UiKey.F2);
		require(commands.join(",") == "file:delete,file:rename", "explorer file operation keys escaped the tree");
		context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, haxeon.ui.core.UiKey.Down);
		require(treeController.selectedKey == "file1", "explorer arrow navigation lost keyboard focus");

		context.dispose(); session.dispose(); fonts.dispose();
		var settings = new Settings(); settings.tabTooltipDelay = 1.2;
		require(settings.copy().tabTooltipDelay == 1.2, "settings copy lost tooltip delay");
		trace("PASS: shared tooltip typography, inheritance and overrides; tooltip timing/placement, text fit and fractional measurement");
		return 0;
	}
}
