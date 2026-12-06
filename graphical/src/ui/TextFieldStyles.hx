package ui;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;

/**
 * Styles for haxeon TextFields. A style passed to a TextField replaces its default instead of merging with it, and the
 * default (TextField.defaultStyle) is private, so its single-line values are repeated here.
 */
class TextFieldStyles {
	/** TextField's default single-line style (height 40, padding 10/8, radius 5, clipped) with the given width. */
	public static function singleLine(width:LayoutAxis):LayoutStyle {
		var style = new LayoutStyle();
		style.width = width;
		style.height = LayoutAxis.fixed(40.0);
		style.padding = new Insets(10.0, 8.0, 10.0, 8.0);
		style.radiusTopLeft = style.radiusTopRight = 5.0;
		style.radiusBottomLeft = style.radiusBottomRight = 5.0;
		style.clipHorizontal = true;
		return style;
	}
}
