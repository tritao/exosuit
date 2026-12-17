package ui;

import haxeon.ui.Color;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;

/** Paint a structural edge without changing layout or intercepting input. */
class WorkbenchBoundary implements View {
	final child:View;
	public function new(child:View) this.child = child;
	public function build(context:BuildContext):ViewRoot {
		var boundary = new haxeon.ui.core.RootModifier();
		boundary.add(bottomLine(context));
		return context.build(child, boundary);
	}
	public static function color(context:BuildContext):Color {
		var background = context.theme.tokens.surface;
		var dark = background.red + background.green + background.blue < 1.5;
		return ExosuitPalette.hex(dark ? style.WorkbenchColors.darkDivider : style.WorkbenchColors.lightDivider);
	}
	public static function top(context:BuildContext, node:RenderNode):Void node.add(line(context, 0));
	public static function bottom(context:BuildContext, node:RenderNode):Void node.add(line(context, 1));
	public static function right(context:BuildContext, node:RenderNode):Void node.add(line(context, 2));
	public static function left(context:BuildContext, node:RenderNode):Void node.add(line(context, 3));
	/** The edges as nodes, for a RootModifier to add to a root another view built. */
	public static function bottomLine(context:BuildContext):RenderNode return line(context, 1);
	public static function rightLine(context:BuildContext):RenderNode return line(context, 2);
	public static function leftLine(context:BuildContext):RenderNode return line(context, 3);
	static function line(context:BuildContext, edge:Int):RenderNode {
		var layout = new LayoutStyle();
		layout.positioning = haxeon.ui.LayoutStyle.LayoutPositioning.Absolute;
		layout.width = LayoutAxis.stretch();
		layout.height = LayoutAxis.stretch();
		layout.zIndex = 1;
		var line = new RenderNode(context.id("workbench-boundary-" + edge), haxeon.ui.core.RenderNode.LayoutVisualKind.Custom, layout);
		line.hitTestSelf = false;
		line.cachePolicy = haxeon.ui.core.RenderNode.CachePolicy.None;
		var ink = color(context);
		line.onPaint(function(canvas, geometry) {
			var density = context.environment.pixelDensity;
			var transform = geometry.transform;
			var vertical = edge == 2 || edge == 3;
			var scale = (vertical ? transform.a : transform.d) * density;
			if (scale == 0) return;
			var thickness = 1.0 / Math.abs(scale);
			var start = edge == 2 ? Math.max(0, geometry.width - thickness) :
				edge == 1 ? Math.max(0, geometry.height - thickness) : 0;
			// The edge's viewport position, as Transform2D.transformPoint maps it (its allocation-free form is internal).
			var x = vertical ? geometry.x + start : geometry.x, y = vertical ? geometry.y : geometry.y + start;
			var device = (vertical ? transform.a * x + transform.c * y + transform.tx :
				transform.b * x + transform.d * y + transform.ty) * density;
			start += (Math.round(device) - device) / scale;
			var epsilon = thickness * 0.001;
			var rect = vertical ? new Rect(start - epsilon, 0, thickness + 2 * epsilon, geometry.height) :
				new Rect(0, start - epsilon, geometry.width, thickness + 2 * epsilon);
			canvas.drawRectBorder(rect, 0, ink);
		});
		return line;
	}
}
