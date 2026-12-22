package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Child;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/**
	haxeon's TooltipOverlayHost, which lifts every tooltip out of its anchor to the end of the window's tree so a clipped
	container does not cut it off, and which also lets a tooltip go when a component that runs again alone no longer
	makes it.

	TooltipOverlayHost lifts what such a component makes in place of the tooltip with the same ID, but keeps a lifted tooltip
	the component dropped, or made again under another key (the status bar's message slot shows the notification's tooltip
	or the language's). That tooltip stays in the overlay, anchored to a node that left the tree, and the next layout fails:
	"A layout anchor must name a node before the anchored node" (tests/tab-tooltip, OverlayLiftFuzz). Here, after a component
	ran again, a lifted tooltip whose anchor is no longer in the window's tree leaves the overlay.
**/
struct LiftedTooltipHost implements Stateful<Array<LiftedTooltip>> implements Equatable {
	public static final Kind = new StyleType("lifted-tooltip-host");
	public final content:Child;

	public function new(content:View) this.content = new Child(content);
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):Array<LiftedTooltip> return [];

	public function body(context:BuildContext, lifted:Array<LiftedTooltip>):ViewRoot {
		// Retained anchors must recover their tooltip before being reused.
		for (entry in lifted) entry.anchor.add(entry.tip.detach());
		lifted.truncate(0);
		// An outer box stays the component root (with one immutable child) while the inner overlay box holds lifted tooltips,
		// so onPatched never mutates a component root's children under verifyComponentRoots / verifyRetentionEvery.
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		var outer = context.createNode(context.rootId("lifted-tooltip-frame"), LayoutVisualKind.Box, style);
		outer.hitTestSelf = false;
		var overlayStyle = new LayoutStyle();
		overlayStyle.width = LayoutAxis.grow();
		overlayStyle.height = LayoutAxis.grow();
		var root = context.createNode(context.id("lifted-tooltip-host"), LayoutVisualKind.Box, overlayStyle);
		root.hitTestSelf = false;
		outer.add(root);
		root.add(context.build(content.view));
		var tooltips:Array<RenderNode> = [];
		root.walk(function(node:RenderNode) if (node.styleType == "tooltip") tooltips.push(node));
		for (tip in tooltips) {
			lifted.push(new LiftedTooltip(tip, tip.parent));
			root.add(tip.detach());
		}
		// A component that runs again alone builds outside this view: what it made has its tooltips in their anchors, while
		// the ones lifted before stay in the overlay. Each one it made takes the place of the lifted one with its ID; a lifted
		// one whose anchor left the tree with the component's old body goes.
		context.onPatched = patched -> {
			var currentOuter = context.currentRoot(outer);
			var overlay = (currentOuter != outer && currentOuter.children.length > 0) ? currentOuter.children[0] : root;
			var made:Array<RenderNode> = [];
			patched.walk(function(node:RenderNode) if (node.styleType == "tooltip" && node.parent != overlay) made.push(node));
			for (tip in made) {
				var anchor = tip.parent;
				if (anchor == null) continue;
				var position = -1;
				for (index in 0...lifted.length) if (lifted[index].tip.id.value == tip.id.value) {
					position = index;
					break;
				}
				var entry = new LiftedTooltip(tip, anchor);
				if (position < 0) {
					lifted.push(entry);
					overlay.add(tip.detach());
					continue;
				}
				var previous = lifted[position].tip;
				lifted[position] = entry;
				tip.detach();
				if (previous.parent == overlay) previous.replaceWith(tip);
				else overlay.add(tip);
			}
			var kept = 0;
			for (entry in lifted) {
				if (inTree(entry.anchor, overlay)) {
					lifted[kept++] = entry;
					continue;
				}
				if (entry.tip.parent == overlay) entry.tip.detach();
			}
			lifted.truncate(kept);
		};
		return outer;
	}

	/** Whether `node` is `top` or below it. */
	static function inTree(node:RenderNode, top:RenderNode):Bool {
		var at:Null<RenderNode> = node;
		while (at != null) {
			if (at == top) return true;
			at = at.parent;
		}
		return false;
	}
}

/** A lifted tooltip and the node it was lifted from, which it returns to before the next full build. */
private class LiftedTooltip {
	public final tip:RenderNode;
	public final anchor:RenderNode;

	public function new(tip:RenderNode, anchor:RenderNode) {
		this.tip = tip;
		this.anchor = anchor;
	}
}
