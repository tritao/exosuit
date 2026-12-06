package ui;

/**
	Frames the window rendered per second, read once a second of wall time. The window renders only when something
	changes. A new reading is shown by one frame of its own, which the next reading leaves out: an idle window reads
	0 fps and, once that reading is shown, renders nothing at all.
**/
class FrameRateMeter {
	/** The latest reading; -1 before the first full second. */
	public var fps(default, null):Int = -1;

	var frames = 0;
	var since = -1.0;
	/** Frames rendered only to show a new reading, counted in `frames` but not in the next reading. */
	var ownFrames = 0;

	public function new() {}

	public function frameRendered():Void
		frames++;

	/**
		Takes a reading when a second has passed since the last one; true when it differs from the shown one, and the
		caller then renders a frame to show it.
	**/
	public function sample(now:Float):Bool {
		if (since < 0.0) {
			since = now;
			frames = 0;
			return false;
		}
		var elapsed = now - since;
		if (elapsed < 1.0) return false;
		var counted = frames - ownFrames;
		var reading = Math.round((counted < 0 ? 0 : counted) / elapsed);
		frames = 0;
		ownFrames = 0;
		since = now;
		if (reading == fps) return false;
		fps = reading;
		ownFrames = 1;
		return true;
	}

	public function label():String
		return fps < 0 ? "" : fps + " fps";
}
