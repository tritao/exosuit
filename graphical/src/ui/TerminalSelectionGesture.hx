package ui;

/**
 * Counts a terminal's clicks into word and line selection (double and triple click). A copy of the pointer policy
 * haxeon's text editor keeps internal (haxeon.ui.widgets.text.TextEditorState.SelectionGesture), so the terminal and
 * the editor answer the same clicks the same way.
 */
class TerminalSelectionGesture {
	/** The granularity of the current selection: 1 characters, 2 words, 3 lines. */
	public var granularity:Int = 1;
	var key = "";
	var time = -1.0;
	var x = 0.0;
	var y = 0.0;
	var count = 0;
	var armed = false;
	var pending = false;

	public function new() {}

	static function finite(value:Float):Bool return value == value && value - value == 0;

	/** Records a press on `key` (a row) and returns its click count, 1 to 3. */
	public function register(key:String, timestamp:Float, x:Float, y:Float):Int {
		if (!finite(timestamp) || !finite(x) || !finite(y)) {
			cancel();
			return 1;
		}
		var dx = x - this.x, dy = y - this.y;
		var same = armed && key == this.key && time >= 0 && timestamp >= time && timestamp - time <= 0.5
			&& dx * dx + dy * dy <= 36;
		count = same ? (count >= 3 ? 1 : count + 1) : 1;
		this.key = key;
		time = timestamp;
		this.x = x;
		this.y = y;
		armed = false;
		pending = true;
		return count;
	}

	/** Ends the press; a release that moved away does not arm the next click. */
	public function complete(x:Float, y:Float):Void {
		if (!pending || !finite(x) || !finite(y) || moved(x, y)) {
			cancel();
			return;
		}
		pending = false;
		armed = true;
	}

	function moved(x:Float, y:Float):Bool {
		var dx = x - this.x, dy = y - this.y;
		return dx * dx + dy * dy > 36;
	}

	/** Forgets the press once the pointer has moved away from it (a drag). */
	public function cancelIfMoved(x:Float, y:Float):Void {
		if (pending && moved(x, y)) cancel();
	}

	public function cancel():Void {
		time = -1;
		key = "";
		count = 0;
		armed = false;
		pending = false;
	}
}
