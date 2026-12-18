package ui;

import haxeon.ui.Canvas;
import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutPositioning;
import haxeon.ui.Point;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.docking.DockNode.DockDropZone;

/** What tab is currently being dragged across editor panes or out of the right tool panel. */
class EditorTabDragSource {
	public final paneId:String;
	public final tabKey:String;
	public final isToolTab:Bool;

	public function new(paneId:String, tabKey:String, isToolTab:Bool = false) {
		this.paneId = paneId;
		this.tabKey = tabKey;
		this.isToolTab = isToolTab;
	}
}

/** Where a dragged editor/terminal/chat or tool tab would land if released now. */
class EditorTabDropPreview {
	public final targetPaneId:String;
	public final targetTabKey:Null<String>;
	public final zone:DockDropZone;
	public final outer:Bool;

	public function new(targetPaneId:String, targetTabKey:Null<String>, zone:DockDropZone, outer:Bool = false) {
		this.targetPaneId = targetPaneId;
		this.targetTabKey = targetTabKey;
		this.zone = zone;
		this.outer = outer;
	}

	public function same(other:Null<EditorTabDropPreview>):Bool
		return other != null && targetPaneId == other.targetPaneId && targetTabKey == other.targetTabKey
			&& zone == other.zone && outer == other.outer;
}

/**
	Reactive drag-and-drop controller for editor, terminal, agent chat, and context tool tabs.

	Translates pointer geometry over tab strips, editor pane edges (Left/Right/Top/Bottom/Center), and outer workspace
	edges into live Visual Studio–style drop previews and commits via the host's model commands on release.
**/
class EditorTabDrag implements Observable {
	public static inline final OUTER_EDGE_BAND:Float = 22.0;

	public var dragging(default, null):Null<EditorTabDragSource> = null;
	public var preview(default, null):Null<EditorTabDropPreview> = null;

	@:unobservable var pointerId:Int = -1;
	@:unobservable var workspaceNode:Null<RenderNode> = null;
	@:unobservable final paneNodes:Map<String, RenderNode> = [];
	@:unobservable final paneTabCounts:Map<String, Int> = [];
	@:unobservable final tabHeaderNodes:Map<String, Map<String, RenderNode>> = [];

	@:unobservable public var onReorderTab:Null<(paneId:String, key:String, targetKey:String, after:Bool)->Void> = null;
	@:unobservable public var onMoveTabToPane:Null<(sourcePaneId:String, key:String, targetPaneId:String, targetTabKey:Null<String>, after:Bool)->Void> = null;
	@:unobservable public var onMoveTabToNewSplit:Null<(sourcePaneId:String, key:String, targetPaneId:String, zone:DockDropZone, outer:Bool)->Void> = null;
	@:unobservable public var onDockToolTab:Null<(toolKey:String, targetPaneId:String, zone:DockDropZone, outer:Bool)->Void> = null;
	@:unobservable public var onPreviewChanged:Null<Void->Void> = null;

	public function new() {}

	public function setWorkspaceNode(node:Null<RenderNode>):Void {
		workspaceNode = node;
	}

	public function registerPane(paneId:String, node:RenderNode, tabCount:Int):Void {
		paneNodes.set(paneId, node);
		paneTabCounts.set(paneId, tabCount);
	}

	public function prunePanes(livePaneIds:Array<String>):Void {
		var hasStale = false;
		for (id in paneNodes.keys()) if (livePaneIds.indexOf(id) < 0) { hasStale = true; break; }
		if (!hasStale) return;
		var stale:Array<String> = [];
		for (id in paneNodes.keys()) if (livePaneIds.indexOf(id) < 0) stale.push(id);
		for (id in stale) {
			paneNodes.remove(id);
			paneTabCounts.remove(id);
			tabHeaderNodes.remove(id);
		}
	}

	public function beginPaneHeaders(paneId:String):Void {
		var map = tabHeaderNodes.get(paneId);
		if (map == null) {
			map = [];
			tabHeaderNodes.set(paneId, map);
		} else {
			map.clear();
		}
	}

	public function registerTabHeader(paneId:String, tabKey:String, node:RenderNode):Void {
		var map = tabHeaderNodes.get(paneId);
		if (map == null) {
			map = [];
			tabHeaderNodes.set(paneId, map);
		}
		map.set(tabKey, node);
	}

	public function tabHeaderBounds(paneId:String, tabKey:String):Null<Rect> {
		var map = tabHeaderNodes.get(paneId);
		if (map == null) return null;
		var node = map.get(tabKey);
		if (node == null || !node.hasResolvedGeometry()) return null;
		return node.globalBounds();
	}

	public function begin(paneId:String, tabKey:String, nextPointerId:Int, x:Float, y:Float,
			isToolTab:Bool = false):Void {
		if (dragging != null) return;
		dragging = new EditorTabDragSource(paneId, tabKey, isToolTab);
		pointerId = nextPointerId;
		updatePreview(x, y);
	}

	public function move(paneId:String, tabKey:String, nextPointerId:Int, x:Float, y:Float):Void {
		var src = dragging;
		if (src == null || src.paneId != paneId || src.tabKey != tabKey || pointerId != nextPointerId) return;
		updatePreview(x, y);
	}

	public function end(paneId:String, tabKey:String, nextPointerId:Int, x:Float, y:Float):Void {
		var src = dragging;
		if (src == null || src.paneId != paneId || src.tabKey != tabKey || pointerId != nextPointerId) return;
		updatePreview(x, y);
		var target = preview;
		clear();
		if (target == null) return;
		if (src.isToolTab) {
			if (onDockToolTab != null) onDockToolTab(src.tabKey, target.targetPaneId, target.zone, target.outer);
			return;
		}
		if (target.outer) {
			if (onMoveTabToNewSplit != null)
				onMoveTabToNewSplit(src.paneId, src.tabKey, target.targetPaneId, target.zone, true);
			return;
		}
		switch (target.zone) {
			case null:
			case TabBefore | TabAfter:
				var after = target.zone == DockDropZone.TabAfter;
				if (target.targetPaneId == src.paneId) {
					if (target.targetTabKey != null && target.targetTabKey != src.tabKey && onReorderTab != null)
						onReorderTab(src.paneId, src.tabKey, target.targetTabKey, after);
				} else if (onMoveTabToPane != null) {
					onMoveTabToPane(src.paneId, src.tabKey, target.targetPaneId, target.targetTabKey, after);
				}
			case Center:
				if (target.targetPaneId != src.paneId && onMoveTabToPane != null)
					onMoveTabToPane(src.paneId, src.tabKey, target.targetPaneId, null, true);
			case Left | Right | Top | Bottom:
				if (onMoveTabToNewSplit != null)
					onMoveTabToNewSplit(src.paneId, src.tabKey, target.targetPaneId, target.zone, false);
		}
	}

	public function cancel(paneId:String, tabKey:String, nextPointerId:Int):Void {
		var src = dragging;
		if (src == null || src.paneId != paneId || src.tabKey != tabKey || pointerId != nextPointerId) return;
		clear();
	}

	public function clear():Void {
		var hadPreview = preview != null;
		dragging = null;
		pointerId = -1;
		preview = null;
		if (hadPreview && onPreviewChanged != null) onPreviewChanged();
	}

	function livePaneCount():Int {
		var count = 0;
		for (_ => node in paneNodes) if (isShown(node)) count++;
		return count;
	}

	function isShown(node:Null<RenderNode>):Bool {
		if (node == null || !node.hasResolvedGeometry()) return false;
		var root = workspaceNode;
		if (root == null) return true;
		var at:Null<RenderNode> = node;
		while (at != null && at != root) at = at.parent;
		return at == root;
	}

	function updatePreview(x:Float, y:Float):Void {
		var src = dragging;
		var next:Null<EditorTabDropPreview> = null;
		if (src != null) {
			var onOwnHeader = false;
			// 1. Tab headers across all open editor panes (reorder within pane or insert into another pane's strip).
			if (!src.isToolTab) {
				for (paneId => headers in tabHeaderNodes) {
					var paneNode = paneNodes.get(paneId);
					if (!isShown(paneNode)) continue;
					for (tabKey => headerNode in headers) {
						if (!isShown(headerNode)) continue;
						var b = headerNode.globalBounds();
						if (x >= b.x && x < b.x + b.width && y >= b.y - 10.0 && y < b.y + b.height + 10.0) {
							if (paneId == src.paneId && tabKey == src.tabKey) {
								onOwnHeader = true;
								next = null;
							} else {
								var zone = x < b.x + b.width * 0.5 ? DockDropZone.TabBefore : DockDropZone.TabAfter;
								next = new EditorTabDropPreview(paneId, tabKey, zone, false);
							}
							break;
						}
					}
					if (next != null || onOwnHeader) break;
				}
			}
			// 2. Outer workspace edge strip (full-height Left/Right, full-width Top/Bottom).
			if (next == null && !onOwnHeader) {
				var canOuter = src.isToolTab || livePaneCount() > 1 || (paneTabCounts.get(src.paneId) ?? 0) > 1;
				if (canOuter) {
					var outerZone = outerZoneAt(x, y);
					if (outerZone != null)
						next = new EditorTabDropPreview("outer", null, outerZone, true);
				}
			}
			// 3. Per-pane zones (25% edges to split, center to tab into another pane).
			if (next == null && !onOwnHeader) {
				var point = new Point(x, y);
				for (paneId => node in paneNodes) {
					if (!isShown(node) || !node.containsGlobalPoint(point)) continue;
					var bounds = node.globalBounds();
					var zone = paneZoneAt(bounds, x, y, src.isToolTab);
					if (!src.isToolTab && paneId == src.paneId) {
						if (zone == DockDropZone.Center || (paneTabCounts.get(src.paneId) ?? 0) <= 1) continue;
					}
					next = new EditorTabDropPreview(paneId, null, zone, false);
					break;
				}
			}
		}
		if ((preview == null && next != null) || (preview != null && !preview.same(next))) {
			preview = next;
			if (onPreviewChanged != null) onPreviewChanged();
		}
	}

	function outerZoneAt(x:Float, y:Float):Null<DockDropZone> {
		var root = workspaceNode;
		if (root == null || !root.hasResolvedGeometry() || !root.containsGlobalPoint(new Point(x, y)))
			return null;
		var b = root.globalBounds();
		if (b.width < OUTER_EDGE_BAND * 4.0 || b.height < OUTER_EDGE_BAND * 4.0) return null;
		var dl = x - b.x;
		var dr = (b.x + b.width) - x;
		var dt = y - b.y;
		var db = (b.y + b.height) - y;
		var best = OUTER_EDGE_BAND;
		var zone:Null<DockDropZone> = null;
		if (dl >= 0.0 && dl < best) { best = dl; zone = DockDropZone.Left; }
		if (dr >= 0.0 && dr < best) { best = dr; zone = DockDropZone.Right; }
		if (dt >= 0.0 && dt < best) { best = dt; zone = DockDropZone.Top; }
		if (db >= 0.0 && db < best) { zone = DockDropZone.Bottom; }
		return zone;
	}

	static function paneZoneAt(bounds:Rect, x:Float, y:Float, edgeOnly:Bool):DockDropZone {
		if (bounds.width <= 0.0 || bounds.height <= 0.0)
			return edgeOnly ? DockDropZone.Right : DockDropZone.Center;
		var nx = (x - bounds.x) / bounds.width;
		var ny = (y - bounds.y) / bounds.height;
		var edge = edgeOnly ? 0.5 : 0.25;
		var result = edgeOnly ? DockDropZone.Right : DockDropZone.Center;
		var distance = 1.0;
		if (nx < edge && nx < distance) { result = DockDropZone.Left; distance = nx; }
		if (nx > 1.0 - edge && (1.0 - nx) < distance) { result = DockDropZone.Right; distance = 1.0 - nx; }
		if (ny < edge && ny < distance) { result = DockDropZone.Top; distance = ny; }
		if (ny > 1.0 - edge && (1.0 - ny) < distance) { result = DockDropZone.Bottom; }
		return result;
	}

	/** Paints a crisp Visual Studio–style drop preview rectangle + 5-zone compass indicator. */
	public static function paintDropPreview(canvas:Canvas, zone:DockDropZone, width:Float, height:Float,
			showCompass:Bool, outer:Bool = false):Void {
		if (zone == null) return;
		var rect = previewRect(zone, width, height, outer);
		canvas.fillRectIfPositive(rect, Color.rgba(0.18, 0.52, 0.95, 0.22));
		var border = 2.0;
		var accent = Color.rgba(0.26, 0.62, 1.0, 0.92);
		canvas.fillRectIfPositive(new Rect(rect.x, rect.y, rect.width, border), accent);
		canvas.fillRectIfPositive(new Rect(rect.x, Math.max(rect.y, rect.y + rect.height - border), rect.width, border), accent);
		canvas.fillRectIfPositive(new Rect(rect.x, rect.y, border, rect.height), accent);
		canvas.fillRectIfPositive(new Rect(Math.max(rect.x, rect.x + rect.width - border), rect.y, border, rect.height), accent);
		if (!showCompass || width < 140.0 || height < 120.0) return;
		// Compact centered Visual Studio–style 5-zone compass indicator.
		var cx = width * 0.5, cy = height * 0.5;
		var cell = 20.0, gap = 4.0;
		inline function drawBox(bx:Float, by:Float, active:Bool):Void {
			var bg = active ? Color.rgba(0.24, 0.58, 1.0, 0.92) : Color.rgba(0.12, 0.14, 0.18, 0.78);
			var rim = active ? Color.rgba(0.65, 0.85, 1.0, 1.0) : Color.rgba(0.45, 0.50, 0.58, 0.75);
			canvas.fillRectIfPositive(new Rect(bx, by, cell, cell), bg);
			canvas.fillRectIfPositive(new Rect(bx, by, cell, 1.0), rim);
			canvas.fillRectIfPositive(new Rect(bx, by + cell - 1.0, cell, 1.0), rim);
			canvas.fillRectIfPositive(new Rect(bx, by, 1.0, cell), rim);
			canvas.fillRectIfPositive(new Rect(bx + cell - 1.0, by, 1.0, cell), rim);
		}
		drawBox(cx - cell * 0.5, cy - cell * 0.5, zone == DockDropZone.Center);
		drawBox(cx - cell * 1.5 - gap, cy - cell * 0.5, zone == DockDropZone.Left);
		drawBox(cx + cell * 0.5 + gap, cy - cell * 0.5, zone == DockDropZone.Right);
		drawBox(cx - cell * 0.5, cy - cell * 1.5 - gap, zone == DockDropZone.Top);
		drawBox(cx - cell * 0.5, cy + cell * 0.5 + gap, zone == DockDropZone.Bottom);
	}

	static function previewRect(zone:DockDropZone, width:Float, height:Float, outer:Bool):Rect {
		var split = outer ? 0.25 : 0.5;
		return switch (zone) {
			case null: new Rect(0.0, 0.0, 0.0, 0.0);
			case Center: new Rect(width * 0.04, height * 0.04, width * 0.92, height * 0.92);
			case Left: new Rect(0.0, 0.0, width * split, height);
			case Right: new Rect(width * (1.0 - split), 0.0, width * split, height);
			case Top: new Rect(0.0, 0.0, width, height * split);
			case Bottom: new Rect(0.0, height * (1.0 - split), width, height * split);
			case TabBefore: new Rect(0.0, 0.0, Math.max(3.0, width * 0.08), height);
			case TabAfter: new Rect(Math.max(0.0, width * 0.92), 0.0, Math.max(3.0, width * 0.08), height);
		};
	}
}

/**
	Wraps one editor pane so it registers drop geometry, updates resolved pane bounds for spatial navigation,
	shows active-split highlight when multiple splits exist, focuses the pane on pointer down, and hosts a
	component-isolated drag-to-split preview overlay (so drag hover never triggers full-app rebuilds).
**/
class EditorPaneDropWrapper implements View {
	final paneId:String;
	final child:View;
	final drag:EditorTabDrag;
	final tabCount:Int;
	final showActiveIndicator:Bool;
	final isActive:Bool;
	final onFocusPane:Void->Void;
	final onBoundsResolved:Null<Rect->Void>;

	public function new(paneId:String, child:View, drag:EditorTabDrag, tabCount:Int,
			showActiveIndicator:Bool, isActive:Bool, onFocusPane:Void->Void, ?onBoundsResolved:Rect->Void) {
		this.paneId = paneId;
		this.child = child;
		this.drag = drag;
		this.tabCount = tabCount;
		this.showActiveIndicator = showActiveIndicator;
		this.isActive = isActive;
		this.onFocusPane = onFocusPane;
		this.onBoundsResolved = onBoundsResolved;
	}

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		style.direction = LayoutDirection.TopToBottom;
		var root = context.createNode(context.rootId("editor-pane-drop:" + paneId), LayoutVisualKind.Box, style);
		var focusCb = onFocusPane;
		root.on(UiEventKind.PointerDown, function(_) {
			focusCb();
		}, UiEventPhase.Capture);
		if (showActiveIndicator) {
			var barStyle = new LayoutStyle();
			barStyle.width = LayoutAxis.grow();
			barStyle.height = LayoutAxis.fixed(2.0);
			barStyle.background = isActive ? context.theme.tokens.accent : Color.rgba(0, 0, 0, 0);
			var bar = context.createNode(context.id("active-split-bar:" + paneId), LayoutVisualKind.Box, barStyle);
			bar.hitTestSelf = false;
			root.add(bar);
		}
		var childModifier = new RootModifier();
		childModifier.width = LayoutAxis.grow();
		childModifier.height = LayoutAxis.grow();
		root.add(context.build(child, childModifier));
		drag.registerPane(paneId, root, tabCount);
		var boundsCb = onBoundsResolved;
		if (boundsCb != null) {
			context.afterBuild(function() {
				if (root.hasResolvedGeometry()) boundsCb(root.globalBounds());
			});
		}
		var overlayModifier = new RootModifier();
		overlayModifier.width = LayoutAxis.grow();
		overlayModifier.height = LayoutAxis.grow();
		overlayModifier.positioning = LayoutPositioning.Absolute;
		overlayModifier.zIndex = 6;
		overlayModifier.hitTestSelf = false;
		root.add(context.build(new EditorPaneDropOverlayComponent(paneId, drag, root), overlayModifier));
		return root;
	}
}

private class EditorPaneDropOverlayComponent implements Component {
	final paneId:String;
	final drag:EditorTabDrag;
	final paneRoot:RenderNode;

	public function new(paneId:String, drag:EditorTabDrag, paneRoot:RenderNode) {
		this.paneId = paneId;
		this.drag = drag;
		this.paneRoot = paneRoot;
	}

	public function scopeKey():String return "editor-drop-overlay-comp:" + paneId;

	public function inputsEqual(previous:View):Bool {
		var other:Null<EditorPaneDropOverlayComponent> = Std.downcast(previous, EditorPaneDropOverlayComponent);
		return other != null && paneId == other.paneId && drag == other.drag && paneRoot == other.paneRoot;
	}

	public function build(context:BuildContext):ViewRoot return context.mountComponent(this);

	public function body(context:BuildContext):ViewRoot {
		var p = drag.preview;
		var current = p != null && !p.outer && p.targetPaneId == paneId ? p : null;
		var overlayStyle = new LayoutStyle();
		overlayStyle.width = LayoutAxis.grow();
		overlayStyle.height = LayoutAxis.grow();
		overlayStyle.positioning = LayoutPositioning.Absolute;
		overlayStyle.zIndex = 6;
		var overlay = context.createNode(context.rootId("editor-drop-overlay:" + paneId),
			current == null ? LayoutVisualKind.Box : LayoutVisualKind.Custom, overlayStyle);
		overlay.hitTestSelf = false;
		if (current != null) {
			var dragRef = drag;
			var idRef = paneId;
			var rootRef = paneRoot;
			var zone = current.zone;
			var targetTabKey = current.targetTabKey;
			if (zone == DockDropZone.TabBefore || zone == DockDropZone.TabAfter) {
				overlay.onPaint(function(canvas, _) {
					if (targetTabKey == null || !rootRef.hasResolvedGeometry()) return;
					var headerBounds = dragRef.tabHeaderBounds(idRef, targetTabKey);
					if (headerBounds == null) return;
					var paneBounds = rootRef.globalBounds();
					var rx = (zone == DockDropZone.TabAfter ? headerBounds.x + headerBounds.width - 2.0 : headerBounds.x) - paneBounds.x;
					var ry = headerBounds.y - paneBounds.y;
					canvas.fillRectIfPositive(new Rect(rx, ry + 2.0, 2.5, Math.max(0.0, headerBounds.height - 4.0)),
						Color.rgba(0.26, 0.62, 1.0, 1.0));
				});
			} else {
				overlay.onPaint(function(canvas, geometry) {
					EditorTabDrag.paintDropPreview(canvas, zone, geometry.width, geometry.height, true, false);
				});
			}
		}
		return overlay;
	}
}

/** Wraps the workspace surface to track outer-edge drop geometry and paint full-window outer dock previews. */
class WorkspaceOuterDropOverlay implements View {
	final child:View;
	final drag:EditorTabDrag;

	public function new(child:View, drag:EditorTabDrag) {
		this.child = child;
		this.drag = drag;
	}

	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		var root = context.createNode(context.rootId("workspace-outer-drop"), LayoutVisualKind.Box, style);
		root.hitTestSelf = false;
		var childModifier = new RootModifier();
		childModifier.width = LayoutAxis.grow();
		childModifier.height = LayoutAxis.grow();
		root.add(context.build(child, childModifier));
		drag.setWorkspaceNode(root);
		var overlayModifier = new RootModifier();
		overlayModifier.width = LayoutAxis.grow();
		overlayModifier.height = LayoutAxis.grow();
		overlayModifier.positioning = LayoutPositioning.Absolute;
		overlayModifier.zIndex = 8;
		overlayModifier.hitTestSelf = false;
		root.add(context.build(new WorkspaceOuterDropOverlayComponent(drag), overlayModifier));
		return root;
	}
}

private class WorkspaceOuterDropOverlayComponent implements Component {
	final drag:EditorTabDrag;

	public function new(drag:EditorTabDrag) this.drag = drag;

	public function scopeKey():String return "workspace-outer-drop-comp";

	public function inputsEqual(previous:View):Bool {
		var other:Null<WorkspaceOuterDropOverlayComponent> = Std.downcast(previous, WorkspaceOuterDropOverlayComponent);
		return other != null && drag == other.drag;
	}

	public function build(context:BuildContext):ViewRoot return context.mountComponent(this);

	public function body(context:BuildContext):ViewRoot {
		var p = drag.preview;
		var activeZone:Null<DockDropZone> = p != null && p.outer ? p.zone : null;
		var overlayStyle = new LayoutStyle();
		overlayStyle.width = LayoutAxis.grow();
		overlayStyle.height = LayoutAxis.grow();
		overlayStyle.positioning = LayoutPositioning.Absolute;
		overlayStyle.zIndex = 8;
		var overlay = context.createNode(context.rootId("workspace-outer-drop-paint"),
			activeZone == null ? LayoutVisualKind.Box : LayoutVisualKind.Custom, overlayStyle);
		overlay.hitTestSelf = false;
		if (activeZone != null) {
			overlay.onPaint(function(canvas, geometry) {
				EditorTabDrag.paintDropPreview(canvas, activeZone, geometry.width, geometry.height, false, true);
			});
		}
		return overlay;
	}
}
