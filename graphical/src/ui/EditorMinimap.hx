package ui;

import haxeon.ui.Image;
import haxeon.ui.Image.ImageFilter;
import haxeon.ui.Image.ImageFormat;

import haxeon.ui.Color;
import haxeon.ui.animation.Animation.DelayedAnimation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.Rect;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.text.TextEditorLayout;
import editor.Document;
import editor.MinimapModel;
import editor.MinimapGeometry;
import editor.MinimapDensity;
import editor.MinimapLineMap;

/** Fixed right-hand preview sharing the editor's resolved paragraph positions. */
class EditorMinimap implements Stateful<EditorMinimapState> {
	public static final Kind = new StyleType("editor-minimap");
	/** How long the preview may show the text from before an edit (see onPaint). */
	static inline final EDIT_REFRESH_SECONDS = 0.15;
	final document:Document;
	final scroll:ScrollController;
	final theme:style.Theme;
	final model:MinimapModel;
	final viewportGeometry:Null<editor.EditorViewportGeometry>;
	/** Workbench zoom factor, separate from the editor font size and layout coordinates. */
	public var applicationZoom:Float = 1.0;
	/** Optional layout placer when positioned over the editor pane. */
	public var placer:Null<haxeon.ui.LayoutPlacer> = null;
	var lineMap:Null<MinimapLineMap>;
	var positionRevision:Int = 0;
	var resolvedLayout:Null<TextEditorLayout>;
	var resolvedRevision:Int = -1;
	var dragging:Bool = false;
	var dragOffset:Float = 0;
	public var node(default, null):Null<RenderNode>;

	public function new(document:Document, scroll:ScrollController, theme:style.Theme, model:MinimapModel, ?viewportGeometry:editor.EditorViewportGeometry) {
		this.document = document;
		this.scroll = scroll;
		this.theme = theme;
		this.model = model;
		this.viewportGeometry = viewportGeometry;
	}

	public function resolveTextLayout(layout:TextEditorLayout):Void {
		if (resolvedLayout == layout && resolvedRevision == layout.visualRowsRevision) return;
		resolvedLayout = layout;
		resolvedRevision = layout.visualRowsRevision;
		lineMap = new MinimapLineMap(layout.visualRows());
		positionRevision++;
	}

	static function color(value:Int, alpha:Float = 1):Color
		return Color.fromBytes((value >>> 24) & 255, (value >>> 16) & 255, (value >>> 8) & 255, Std.int((value & 255) * alpha));

	function viewportGeometryLineHeight():Float return viewportGeometry == null ? 21 : viewportGeometry.lineHeight;

	function density():MinimapDensity {
		return MinimapDensity.resolve(applicationZoom);
	}

	function mapGeometry(height:Float):MinimapGeometry {
		return viewportGeometry == null ?
			new MinimapGeometry(height, scroll.contentHeight, scroll.viewportHeight, density().rowPitch, lineMap) :
			viewportGeometry.minimapGeometry(height, applicationZoom, lineMap);
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):EditorMinimapState
		return new EditorMinimapState();

	public function body(context:BuildContext, state:EditorMinimapState):ViewRoot {
		if (resolvedLayout == null) model.update(document);
		var layoutStyle = new LayoutStyle();
		layoutStyle.width = LayoutAxis.fixed(88);
		layoutStyle.height = LayoutAxis.grow();
		layoutStyle.background = color(theme.editorBackground);
		layoutStyle.clipHorizontal = true;
		layoutStyle.clipVertical = true;
		if (placer != null) {
			layoutStyle.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
			layoutStyle.zIndex = 10;
		}
		var built = context.createNode(context.rootId("editor-minimap"), LayoutVisualKind.Custom, layoutStyle);
		built.setStyleIdentity(new haxeon.ui.style.StyleIdentity(Kind, "editor-minimap:" + document.id));
		if (placer != null) built.placer = placer;
		node = built;
		built.focusable = true;
		// The overlay and the preview tile are painted from the scroll offset and the overlay's opacity, read when the node
		// paints. A scroll or fade invalidates this node's paint, as haxeon's PlotView does for its data, so it rebuilds
		// nothing and changes no layout.
		var repaint = function() RenderNode.latest(built).invalidatePaint();
		var visibility = state.visibility;
		// While building, the node is not submitted yet and paints the current opacity: only later changes repaint it.
		visibility.attach(context.animations, function() {});
		visibility.configure(context.environment.reducedMotion);
		visibility.attach(context.animations, repaint);
		built.on(UiEventKind.HoverEnter, function(_) visibility.setHovered(true));
		built.on(UiEventKind.HoverLeave, function(_) visibility.setHovered(false));
		built.on(UiEventKind.Focus, function(_) visibility.setFocused(true));
		built.on(UiEventKind.Blur, function(_) visibility.setFocused(false));
		built.on(UiEventKind.FocusLost, function(_) visibility.setFocused(false));
		built.on(UiEventKind.KeyDown, function(event) {
			var target = switch (event.key) {
				case UiKey.Up: scroll.offsetY - viewportGeometryLineHeight();
				case UiKey.Down: scroll.offsetY + viewportGeometryLineHeight();
				case UiKey.PageUp: scroll.offsetY - scroll.viewportHeight;
				case UiKey.PageDown: scroll.offsetY + scroll.viewportHeight;
				case UiKey.Home: 0.0;
				case UiKey.End: scroll.maxScrollY;
				default: return;
			};
			scroll.jumpTo(scroll.offsetX, target);
			repaint();
			event.preventDefault(); event.stopPropagation();
		});
		var painting = state.painting;
		built.onPaint(function(canvas, geometry) {
			if (geometry.width <= 0 || geometry.height <= 0) return;
			var height = geometry.height;
			var scale = density().rowPitch;
			var mapping = mapGeometry(height);
			var offset = mapping.previewOffset(scroll.offsetY);
			// Cache a page with a scroll margin, rather than compressing the whole file.
			var previewDensity = density();
			var tileStep = 256.0 / previewDensity.rasterScale;
			var tileTop = Math.floor(offset / tileStep) * tileStep;
			var tileHeight = Math.ceil((height + tileStep) * previewDensity.rasterScale) / previewDensity.rasterScale;
			var map = lineMap;
			// An edit that leaves the tile in place keeps the last bitmap for up to EDIT_REFRESH_SECONDS: rebuilding and
			// uploading the preview for every typed key cost about a millisecond of each keystroke's frame. The refresh
			// fires after the interval, on a frame of its own, so the preview catches up while the person types.
			var colors = [for (kind in 0...8) theme.tokenColor(kind)];
			var markHeight = previewDensity.markHeight;
			// Everything the bitmap depends on but the document and its rows (an edit moves rows: positionRevision): a
			// change to any of it (tile, scale, density, theme) rebuilds at once.
			var styleKey = tileTop + ":" + tileHeight + ":" + scale + ":" + markHeight + ":" + previewDensity.rasterScale + ":" + colors.join(",");
			var deferred = painting.image != null && painting.styleKey == styleKey
				&& painting.documentState != document.buffer.stateId && !painting.refreshDue;
			if (deferred) painting.refreshAfter(context.animations, EDIT_REFRESH_SECONDS, repaint);
			else if (map != null && map.rows.length > 0) {
				model.update(document, Std.int(Math.floor(tileTop / scale)),
					Std.int(Math.ceil((tileTop + tileHeight) / scale)), map.rows, positionRevision, theme);
			}

			var key = model.generation + ":" + positionRevision + ":" + styleKey;
			if (!deferred && painting.key != key) {
				painting.dispose();
				var positions = [for (row in model.rows) row.line * scale - tileTop];
				var bitmap = model.rasterize(colors, positions, tileHeight, tileHeight, markHeight, previewDensity.rasterScale);
				painting.image = Image.create(bitmap.width, bitmap.height, ImageFormat.Rgba8,
					bitmap.pixels, ImageFilter.Nearest);
				painting.key = key;
				painting.styleKey = styleKey;
			}
			if (!deferred) {
				painting.documentState = document.buffer.stateId;
				painting.cancelRefresh();
			}
			var previewImage = painting.image;
			if (previewImage != null) canvas.drawImage(previewImage, new Rect(4, tileTop - offset, geometry.width - 8, tileHeight));
			if (visibility.opacity > 0) {
				var top = mapping.thumbTop(scroll.offsetY);
				var visible = mapping.thumbHeightAt(scroll.offsetY);
				canvas.fillRectIfPositive(new Rect(0, top, geometry.width, Math.max(2, visible)), color(theme.scrollbar, 0.25 * visibility.opacity));
				canvas.fillRectIfPositive(new Rect(0, top, 2, Math.max(2, visible)), color(theme.scrollbar, 0.8 * visibility.opacity));
			}
		});
		var navigate = function(event:UiEvent) {
			var geometry = built.resolved;
			if (geometry == null) return;
			var mapping = mapGeometry(geometry.height);
			var target = mapping.scrollAt(event.localY - dragOffset);
			scroll.jumpTo(scroll.offsetX, target);
			repaint();
			event.preventDefault();
			event.stopPropagation();
		};
		built.on(UiEventKind.PointerDown, function(event) {
			var geometry = built.resolved;
			if (event.button != 0 || geometry == null) return;
			var mapping = mapGeometry(geometry.height);
			var top = mapping.thumbTop(scroll.offsetY);
			if (event.localY >= top && event.localY <= top + mapping.thumbHeightAt(scroll.offsetY))
				dragOffset = event.localY - top;
			else {
				dragOffset = mapping.thumbHeightAt(scroll.offsetY) / 2;
				navigate(event);
			}
			dragging = true;
			visibility.setDragging(true);
			event.capturePointer();
			event.preventDefault();
			event.stopPropagation();
		});
		built.on(UiEventKind.PointerMove, function(event) { if (dragging) navigate(event); });
		built.on(UiEventKind.PointerUp, function(event) { dragging = false; visibility.setDragging(false); event.releasePointer(); });
		built.on(UiEventKind.PointerCancel, function(_) { dragging = false; visibility.setDragging(false); });
		built.on(UiEventKind.Scroll, function(event) {
			scroll.scrollBy(0, event.deltaY);
			repaint();
			event.preventDefault();
			event.stopPropagation();
		});
		return built;
	}
}

/** Retained fade and bitmap state for one mounted minimap. */
private class EditorMinimapState implements Disposable {
	public final visibility = new MinimapViewportFade();
	public final painting = new MinimapPainting();
	public function new() {}
	public function dispose():Void {
		visibility.dispose();
		painting.release();
	}
}

/** One bounded bitmap; scrolling only repaints the viewport overlay. */
private class MinimapPainting implements DelayedAnimation {
	public var key:String = "";
	public var image:Null<Image>;
	/** What the bitmap was drawn with besides the text (tile, scale, density, colors), and the text (`TextBuffer.stateId`). */
	public var styleKey:String = "";
	public var documentState:Int = -1;
	/** Set when a deferred refresh fires: the next paint rebuilds the bitmap. */
	public var refreshDue = false;
	var refreshIn:Float = -1;
	var refresh:Null<Void->Void>;
	var scheduler:Null<AnimationScheduler>;
	public function new() {}

	/** Calls `repaint` once, `seconds` from now (an earlier request stands). */
	public function refreshAfter(clock:AnimationScheduler, seconds:Float, repaint:Void->Void):Void {
		refresh = repaint;
		if (scheduler == clock && refreshIn >= 0) return;
		if (scheduler != null && scheduler != clock) scheduler.remove(this);
		scheduler = clock;
		refreshIn = Math.max(0.0, seconds);
		clock.track(this);
	}

	public function delaySeconds():Float return refreshIn;

	public function advance(deltaSeconds:Float):Bool {
		if (refreshIn < 0) return false;
		refreshIn -= deltaSeconds;
		if (refreshIn > 0) return true;
		refreshIn = -1;
		scheduler = null;
		refreshDue = true;
		var repaint = refresh;
		if (repaint != null) repaint();
		return false;
	}

	/** Stops any pending deferred edit refresh (e.g. when a non-edit rebuild already refreshed the bitmap). */
	public function cancelRefresh():Void {
		if (scheduler != null) scheduler.remove(this);
		scheduler = null;
		refresh = null;
		refreshIn = -1;
		refreshDue = false;
	}

	public function dispose():Void {
		var retainedImage = image;
		if (retainedImage != null) retainedImage.dispose();
		image = null;
		key = "";
		styleKey = "";
	}

	/** Disposes the bitmap and stops a pending refresh. */
	public function release():Void {
		dispose();
		cancelRefresh();
	}
}
