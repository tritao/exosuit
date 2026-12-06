package editor;

import haxeon.ui.Point;
import haxeon.ui.ResolvedLayoutItem;

/** Align source text with the fixed rail through their resolved transforms. */
class GutterGeometry {
	public static function sourceOriginY(source:ResolvedLayoutItem, rail:ResolvedLayoutItem):Float {
		var origin = source.localToViewport(new Point(0.0, 0.0));
		var local = rail.tryViewportToLocal(origin);
		return local == null ? 0.0 : local.y;
	}
}
