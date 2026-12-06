package editor;

/**
 * Converts many columns of one line between UTF-16 code units and code points, as `Utf16Columns` does, without walking
 * the line from its start for each one. A line without surrogate pairs converts in constant time; otherwise the cursor
 * walks on from the last column it converted, so columns asked in increasing order (tokens, matches) cost one walk of the
 * line in all, and a column before the last one starts the walk over.
 */
class Utf16LineCursor {
	final line:String;
	final direct:Bool;
	var unit = 0;
	var count = 0;

	/**
	 * A cursor over `line`. `codepoints`, when the caller knows it (a paragraph's code-point length), is the line's code
	 * point count: when it equals `line.length` the line has no surrogate pairs and is not scanned at all.
	 */
	public function new(line:String, ?codepoints:Int) {
		this.line = line;
		direct = codepoints != null ? codepoints == line.length : !hasPairs(line);
	}

	/** How many code points the first `column` UTF-16 code units hold. Throws when `column` is outside the line or splits a surrogate pair. */
	public function codepointsBefore(column:Int):Int {
		if (column < 0 || column > line.length) throw "UTF-16 offset is outside the line";
		if (direct) return column;
		if (column < unit) {
			unit = 0;
			count = 0;
		}
		while (unit < column) {
			unit += unitsAt(unit);
			count++;
		}
		if (unit != column) throw "UTF-16 offset is not on a code-point boundary";
		return count;
	}

	/** How many UTF-16 code units the first `codepoints` code points take. Throws when the line has fewer. */
	public function unitsBefore(codepoints:Int):Int {
		if (codepoints < 0) throw "Code-point offset is outside the line";
		if (direct) {
			if (codepoints > line.length) throw "Code-point offset is outside the line";
			return codepoints;
		}
		if (codepoints < count) {
			unit = 0;
			count = 0;
		}
		while (count < codepoints) {
			if (unit >= line.length) throw "Code-point offset is outside the line";
			unit += unitsAt(unit);
			count++;
		}
		return unit;
	}

	inline function unitsAt(at:Int):Int {
		var code = line.charCodeAt(at);
		if (code < 0xD800 || code > 0xDBFF || at + 1 >= line.length) return 1;
		var next = line.charCodeAt(at + 1);
		return next >= 0xDC00 && next <= 0xDFFF ? 2 : 1;
	}

	static function hasPairs(line:String):Bool {
		for (at in 0...line.length - 1) {
			var code = line.charCodeAt(at);
			if (code >= 0xD800 && code <= 0xDBFF) {
				var next = line.charCodeAt(at + 1);
				if (next >= 0xDC00 && next <= 0xDFFF) return true;
			}
		}
		return false;
	}
}
