package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;

/** Decorative glyph; the containing tree item or tab owns the accessible filename. */
class SetiFileIcon implements Component {
	final atlas:SetiIconAtlas;
	final iconId:String;
	final dark:Bool;
	final compact:Bool;

	public function new(atlas:SetiIconAtlas, filename:String, dark:Bool, compact:Bool = false) {
		this.atlas = atlas;
		this.iconId = SetiIconData.iconId(filename);
		this.dark = dark;
		this.compact = compact;
	}

	public function scopeKey():String return "seti-file-icon:" + iconId;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is SetiFileIcon)) return false;
		var other:SetiFileIcon = cast previous;
		return atlas == other.atlas && iconId == other.iconId && dark == other.dark && compact == other.compact;
	}

	public function body(context:BuildContext):ViewRoot {
		var layout = atlas.layout(iconId, dark);
		var metrics = layout.measure();
		var style = new LayoutStyle();
		style.width = LayoutAxis.fixed(compact ? 16.0 : 20.0);
		style.height = LayoutAxis.fixed(compact ? 18.0 : 22.0);
		var node = context.createNode(context.rootId("seti-file-icon"), LayoutVisualKind.Custom, style);
		node.setStyleIdentity(new haxeon.ui.style.StyleIdentity(new haxeon.ui.style.StyleType("file-icon"), iconId, null, [new haxeon.ui.style.StyleClass("seti")]));
		node.hitTestSelf = false;
		node.onPaint(function(canvas, geometry) {
			canvas.drawText(layout, (geometry.width - metrics.width) / 2.0,
				(geometry.height - metrics.height) / 2.0);
		});
		return node;
	}
}
