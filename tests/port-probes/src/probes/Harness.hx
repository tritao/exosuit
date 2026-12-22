package probes;

import std.reactive.Signal;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Key;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.View;
import haxeon.ui.core.NodeId;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.style.StyleType;

/**
	The frame loop the port gives ExosuitApp (plan D1), headless: a `frameTick` signal that `view()` reads first, a
	`requestFrame()` that bumps it and asks the host for a frame, one `view` closure kept in a field, and a constant cache key.
	`hostFrames` counts what would reach the host: `requestFrame()`/`scheduleFrame()` calls and the context's own
	`onAnimationFrameRequested` (self-updating builds, render scopes, text bindings).
**/
class Harness {
	public static inline var ROOT_KEY = "root";

	public final ui:UiContext;
	public final frameTick = new Signal<Int>(0);
	public final frame:LayoutFrame;
	/** What the root view builds; called inside the root build. */
	public var body:BuildContext->Array<View>;
	public var rootBuilds(default, null):Int = 0;
	public var hostFrames(default, null):Int = 0;
	/** Frames the context asked for by itself (`onAnimationFrameRequested`). */
	public var selfFrames(default, null):Int = 0;
	public var root(default, null):Null<RenderNode>;
	final view:Void->View;
	final keyedRoot:KeyedRoot;

	public function new(fonts:FontCollection, body:BuildContext->Array<View>, width:Float = 480, height:Float = 360) {
		ui = new UiContext(null, fonts);
		ui.buildContext.environment.reducedMotion = true;
		// The probes count root builds and keep stale trees on purpose (T1, T5, T19); the retention check
		// (HAXEON_UI_VERIFY_RETENTION, which test-windows.ps1 sets) would add builds and reject those trees.
		ui.verifyRetentionEvery = 0;
		this.body = body;
		frame = new LayoutFrame(width, height);
		var rootView = new RootView(this);
		view = function() {
			frameTick.value;
			return rootView;
		};
		keyedRoot = new KeyedRoot(ROOT_KEY, view);
		ui.onAnimationFrameRequested = function() {
			selfFrames++;
			hostFrames++;
		};
	}

	/** ExosuitApp.requestFrame after D1: bump the tick, schedule a host frame. */
	public function requestFrame():Void {
		frameTick.value = frameTick.value + 1;
		hostFrames++;
	}

	/** ExosuitApp.scheduleFrame (contract C2): a host frame, no tick. */
	public function scheduleFrame():Void hostFrames++;

	/**
		One host frame: the root component kept under the constant key, so the frame is reused while nothing its body
		read changed. haxeon removed `submitCached` (4904057d8); a `KeyedRoot` is what took its place there.
	**/
	public function submit():RenderNode {
		root = ui.submit(keyedRoot, frame);
		return root;
	}

	/** One host frame with a caller-chosen key (the pre-port string key): another key builds the root again. */
	public function submitKeyed(key:String):RenderNode {
		root = ui.submit(key == ROOT_KEY ? keyedRoot : new KeyedRoot(key, view), frame);
		return root;
	}

	@:allow(probes.RootView) function built():Void rootBuilds++;

	public function dispose():Void ui.dispose();

	// Tree queries.

	public static function hasText(root:RenderNode, value:String):Bool {
		var found = false;
		root.walk(function(node) {
			if (node.text == value && visibleChain(node)) found = true;
		});
		return found;
	}

	public static function textStartingWith(root:RenderNode, prefix:String):Null<String> {
		var found:Null<String> = null;
		root.walk(function(node) {
			var text = node.text;
			if (found == null && text != null && StringTools.startsWith(text, prefix) && visibleChain(node)) found = text;
		});
		return found;
	}

	public static function visibleChain(node:RenderNode):Bool {
		var current:Null<RenderNode> = node;
		while (current != null) {
			if (!current.style.visible) return false;
			current = current.parent;
		}
		return true;
	}

	public static function byRole(root:RenderNode, role:AccessibilityRole, ?label:String):Array<RenderNode> {
		var nodes:Array<RenderNode> = [];
		root.walk(function(node) {
			var semantics = node.semantics;
			if (semantics != null && semantics.role == role && (label == null || semantics.label == label)) nodes.push(node);
		});
		return nodes;
	}

	public static function first(root:RenderNode, role:AccessibilityRole, ?label:String):RenderNode {
		var nodes = byRole(root, role, label);
		if (nodes.length == 0) throw "No " + Std.string(role) + " node" + (label == null ? "" : " labelled " + label);
		return nodes[0];
	}

	public static function sameId(a:Null<NodeId>, b:Null<NodeId>):Bool
		return a == null ? b == null : b != null && a.equals(b);

	public function click(node:RenderNode):Void {
		var bounds = node.globalBounds();
		ui.pointerMove(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
		ui.pointerDown(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
		ui.pointerUp(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2, 0);
	}
}

/** A vertical box holding the harness body, built in the root scope. */
private class RootView implements View {
	final harness:Harness;

	public function new(harness:Harness) this.harness = harness;

	public function build(context:BuildContext):ViewRoot {
		harness.built();
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(harness.frame.width);
		style.height = LayoutAxis.fixed(harness.frame.height);
		style.direction = LayoutDirection.TopToBottom;
		var node = context.createNode(context.rootId("probe-root"), LayoutVisualKind.Box, style);
		var index = 0;
		for (child in harness.body(context)) {
			var key = "child-" + index++;
			node.add(context.buildKeyed(new Key(key), child));
		}
		return node;
	}
}

/**
	The probes' root component, whose one input is its key (as haxeon's tests/support KeyedRoot): submitted again with
	the last key it is kept while nothing its body read changed; another key builds its body again.
**/
private struct KeyedRoot implements Component implements Equatable {
	static final Kind = new StyleType("keyed-root");
	public final key:String;
	final make:Void->View;

	public function new(key:String, @:escaping make:Void->View) {
		this.key = key;
		this.make = make;
	}

	public function kind():StyleType
		return Kind;

	public function equals(other:KeyedRoot):Bool
		return key == other.key;

	public function body(context:BuildContext):ViewRoot
		return make().build(context);
}
