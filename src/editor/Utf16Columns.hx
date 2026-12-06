package editor;

/**
 * Converts within one line between UTF-16 columns, which `BufferPosition` and LSP positions count, and code points,
 * which the shared `TextDocument` counts. Haxeon's editor offers no UTF-16 offsets of its own.
 *
 * A line here is one paragraph's text as a `String`, whose `length` and `charCodeAt` count UTF-16 code units. An unpaired
 * surrogate is one code point, as the document reads it.
 */
class Utf16Columns {
	/** How many code points the first `column` UTF-16 code units of `line` hold. Throws when `column` is outside the line or splits a surrogate pair. */
	public static function codepointsBefore(line:String, column:Int):Int {
		if (column < 0 || column > line.length) throw "UTF-16 offset is outside the line";
		var count = 0, unit = 0;
		while (unit < column) {
			unit += unitsAt(line, unit);
			count++;
		}
		if (unit != column) throw "UTF-16 offset is not on a code-point boundary";
		return count;
	}

	/** How many UTF-16 code units the first `codepoints` code points of `line` take. Throws when `line` has fewer. */
	public static function unitsBefore(line:String, codepoints:Int):Int {
		if (codepoints < 0) throw "Code-point offset is outside the line";
		var unit = 0;
		for (_ in 0...codepoints) {
			if (unit >= line.length) throw "Code-point offset is outside the line";
			unit += unitsAt(line, unit);
		}
		return unit;
	}

	static inline function unitsAt(line:String, unit:Int):Int {
		var code = line.charCodeAt(unit);
		if (code < 0xD800 || code > 0xDBFF || unit + 1 >= line.length) return 1;
		var next = line.charCodeAt(unit + 1);
		return next >= 0xDC00 && next <= 0xDFFF ? 2 : 1;
	}
}
