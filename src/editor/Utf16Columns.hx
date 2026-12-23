package editor;

import haxe.Exception;
import haxeon.editor.TextDocument;

/**
 * Converts within one line between UTF-16 columns, which `BufferPosition` and LSP positions count, and code points,
 * which the shared `TextDocument` counts.
 *
 * When a `TextDocument` is available, `documentCodepointsBefore` and `documentUnitsBefore` delegate to
 * `TextDocument`'s native O(log n) UTF-16 offset methods (`utf16OffsetForCodepoint`, `codepointOffsetForUtf16`).
 * When the caller already holds a single line as a `String` (whose `length` and `charCodeAt` count UTF-16 code units,
 * with an unpaired surrogate counted as one code point), `codepointsBefore` and `unitsBefore` convert directly without
 * materializing a document.
 */
class Utf16Columns {
	/**
	 * How many code points the first `column` UTF-16 code units of `line` in `document` hold, using
	 * `TextDocument`'s native O(log n) UTF-16 offset conversion. Throws when `column` is outside the line
	 * or splits a surrogate pair.
	 */
	public static function documentCodepointsBefore(document:TextDocument, line:Int, column:Int):Int {
		var range = document.paragraphRangeAtIndex(line);
		var lineUtf16Start = document.utf16OffsetForCodepoint(range.start);
		var lineUtf16End = document.utf16OffsetForCodepoint(range.end);
		if (column < 0 || column > lineUtf16End - lineUtf16Start)
			throw new Exception("UTF-16 offset is outside the line");
		if (column == 0)
			return 0;
		return document.codepointOffsetForUtf16(lineUtf16Start + column) - range.start;
	}

	/**
	 * How many UTF-16 code units the first `codepoints` code points of `line` in `document` take, using
	 * `TextDocument`'s native O(log n) UTF-16 offset conversion. Throws when `codepoints` is outside the line.
	 */
	public static function documentUnitsBefore(document:TextDocument, line:Int, codepoints:Int):Int {
		var range = document.paragraphRangeAtIndex(line);
		if (codepoints < 0 || codepoints > range.end - range.start)
			throw new Exception("Code-point offset is outside the line");
		if (codepoints == 0)
			return 0;
		return document.utf16OffsetForCodepoint(range.start + codepoints) - document.utf16OffsetForCodepoint(range.start);
	}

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
