package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.Color;
import haxeon.ui.Path;
import haxeon.ui.Paint.SolidPaint;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/** Decorative brand mark; the adjacent EXOSUIT label owns the accessible name. */
struct BrandingIcon implements Stateful<BrandingPaths> implements Equatable {
	static final WidgetType = new StyleType("brand-icon");
	final background:Color;
	public function new(background:Color) { this.background = background; }
	public function kind():StyleType return WidgetType;
	public function createState(context:BuildContext):BrandingPaths
		return new BrandingPaths(background);
	public function updateState(state:BrandingPaths):Void
		state.setBackground(background);
	public function body(context:BuildContext, resources:BrandingPaths):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(22);
		style.height = LayoutAxis.fixed(22);
		var node = context.createNode(context.rootId("exosuit-brand-icon"), LayoutVisualKind.Custom, style);
		node.setStyleIdentity(new haxeon.ui.style.StyleIdentity(WidgetType, "exosuit-brand-icon"));
		node.hitTestSelf = false;
		node.onPaint(function(canvas, geometry) {
			canvas.withState(function(target) {
				target.scale(geometry.width / 48, geometry.height / 48);
				target.translate(-8, -9);
				target.fill(resources.shell, resources.blue);
				// The canvas currently exposes solid path fills. Match the titlebar
				// behind the code cutouts, preserving their native curved edges.
				target.fill(resources.cutouts, resources.background);
			});
		});
		return node;
	}
}

private class BrandingPaths implements Disposable {
	public final shell:Path;
	public final cutouts:Path;
	public final blue:SolidPaint;
	public var background(default, null):SolidPaint;
	var backgroundColor:Color;
	public function new(background:Color) {
		shell = BrandingIconData.createShell();
		cutouts = BrandingIconData.createCutouts();
		blue = SolidPaint.create(Color.rgba(75 / 255, 127 / 255, 242 / 255, 1));
		backgroundColor = background;
		this.background = SolidPaint.create(background);
	}
	public function setBackground(next:Color):Void {
		if (std.Equality.equals(backgroundColor, next)) return;
		var created = SolidPaint.create(next);
		var previous = background;
		background = created;
		backgroundColor = next;
		previous.dispose();
	}
	public function dispose():Void {
		shell.dispose(); cutouts.dispose(); blue.dispose(); background.dispose();
	}
}
