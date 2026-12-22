package ui;

import haxeon.ui.core.UiEvent;
import haxeon.platform.app.PlatformClock;

/**
	Counts a primary-button click on the same key within half a second and 5 px of the last as a double click, for the
	editor's tab headers (a double click keeps a preview tab). haxeon keeps its own copy internal to TreeView.
**/
class PointerClickSequence {
	var previousKey:String = "";
	var previousTime:Float = -1.0;
	var previousX:Float = 0.0;
	var previousY:Float = 0.0;

	public function new() {}

	/** 2 when this click on `key` makes a double click, else 1. */
	public function register(key:String, event:UiEvent):Int {
		var now = event.timestamp >= 0 ? event.timestamp : PlatformClock.now();
		var dx = event.x - previousX, dy = event.y - previousY;
		var doubleClick = event.button == 0 && key == previousKey && previousTime >= 0
			&& now >= previousTime && now - previousTime <= 0.5 && dx * dx + dy * dy <= 25;
		previousKey = doubleClick || event.button != 0 ? "" : key;
		previousTime = now;
		previousX = event.x;
		previousY = event.y;
		return doubleClick ? 2 : 1;
	}
}
