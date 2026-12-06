package ui;

import haxe.io.Bytes;
import terminalkit.CellRow;

/**
	A terminal row's display text, built from its cells' UTF-8 bytes in one reused buffer: one String per row, none per
	cell. A blank cell shows as a space; a wide glyph's continuation (width 0) is the caller's to skip.
**/
class TerminalRowText {
	var bytes:Bytes = Bytes.alloc(1024);
	var size:Int = 0;

	public function new() {}

	public function clear():Void size = 0;

	/** Appends the cell's text, with TerminalGlyphs stand-ins when `substitute`; returns its code point count. */
	public function addCell(cells:CellRow, column:Int, substitute:Bool):Int {
		var length = cells.textLength(column);
		if (length == 0) {
			reserve(1);
			bytes.set(size++, " ".code);
			return 1;
		}
		reserve(length);
		var start = size;
		cells.copyText(column, bytes, size);
		size += length;
		if (substitute) substituteGlyphs(start, size);
		return cells.codepoints(column);
	}

	public function toString():String return bytes.getString(0, size);

	/**
		Replaces TerminalGlyphs' code points in place. Each listed one and its stand-in take three UTF-8 bytes
		(U+0800..U+FFFF), so the text keeps its length.
	**/
	function substituteGlyphs(from:Int, to:Int):Void {
		var at = from;
		while (at + 2 < to) {
			if (bytes.get(at) != 0xe2) { at++; continue; }
			var code = ((bytes.get(at) & 0x0f) << 12) | ((bytes.get(at + 1) & 0x3f) << 6) | (bytes.get(at + 2) & 0x3f);
			if (code >= 0x23BF && code <= 0x23FA) {
				var standIn = TerminalGlyphs.standIn(code);
				if (standIn >= 0x800 && standIn < 0x10000) {
					bytes.set(at, 0xe0 | (standIn >> 12));
					bytes.set(at + 1, 0x80 | ((standIn >> 6) & 0x3f));
					bytes.set(at + 2, 0x80 | (standIn & 0x3f));
				}
			}
			at += 3;
		}
	}

	function reserve(extra:Int):Void {
		if (size + extra <= bytes.length) return;
		var capacity = bytes.length * 2;
		while (capacity < size + extra) capacity *= 2;
		var grown = Bytes.alloc(capacity);
		grown.blit(0, bytes, 0, size);
		bytes = grown;
	}
}
