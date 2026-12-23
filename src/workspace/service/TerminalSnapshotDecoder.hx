package workspace.service;

import haxe.io.Bytes;

typedef DecodedScreen = {
	var columns:Int;
	var rows:Int;
	var cursorColumn:Int;
	var cursorRow:Int;
	var lines:Array<String>;
}

/**
	Pure-Haxe decoder for `terminalkit.Emulator.screenSnapshot()` (`PTSMVTS` v1/v2/v3 binary grid) and
	`historySnapshot()` VT escape streams. Allows `exohost` to read terminal screens and scrollback
	without linking native `terminalkit`.
**/
class TerminalSnapshotDecoder {
	static function readU32(bytes:Bytes, offset:Int):Int {
		return bytes.get(offset)
			| (bytes.get(offset + 1) << 8)
			| (bytes.get(offset + 2) << 16)
			| (bytes.get(offset + 3) << 24);
	}

	static function trimRight(line:String):String {
		var end = line.length;
		while (end > 0) {
			var c = StringTools.fastCodeAt(line, end - 1);
			if (c == 32 || c == 9 || c == 0) end--;
			else break;
		}
		return end == line.length ? line : line.substring(0, end);
	}

	/** Decodes a `PTSMVTS` screen snapshot (`Emulator.screenSnapshot`) into rendered plain-text lines. */
	public static function decodeScreen(bytes:Bytes, offset:Int = 0, ?length:Int):Null<DecodedScreen> {
		if (bytes == null) return null;
		var len = length == null ? bytes.length - offset : length;
		if (offset < 0 || len < 64 || offset + len > bytes.length) return null;
		if (bytes.getString(offset, 7) != "PTSMVTS" || bytes.get(offset + 7) != 0) return null;
		var version = readU32(bytes, offset + 8);
		if (version != 1 && version != 2 && version != 3) return null;
		var headerSize = version == 1 ? 64 : (version == 2 ? 68 : 72);
		if (len < headerSize) return null;
		var columns = readU32(bytes, offset + 12);
		var rows = readU32(bytes, offset + 16);
		var cursorColumn = readU32(bytes, offset + 20);
		var cursorRow = readU32(bytes, offset + 24);
		if (columns <= 0 || columns > 512 || rows <= 0 || rows > 256) return null;
		var pos = offset + headerSize;
		var end = offset + len;
		var lines:Array<String> = [];
		for (_ in 0...rows) {
			var buf = new StringBuf();
			for (_ in 0...columns) {
				if (pos + 16 > end) return null;
				var width = readU32(bytes, pos);
				var textLen = readU32(bytes, pos + 4);
				pos += 16;
				if (textLen < 0 || pos + textLen > end) return null;
				if (width > 0 && textLen > 0) {
					buf.add(bytes.getString(pos, textLen));
				}
				pos += textLen;
			}
			lines.push(trimRight(buf.toString()));
		}
		return {
			columns: columns,
			rows: rows,
			cursorColumn: cursorColumn,
			cursorRow: cursorRow,
			lines: lines
		};
	}

	/** Strips ANSI/VT escape sequences (CSI, OSC, DCS, 2-byte ESC) from `text`. */
	public static function stripAnsi(text:String):String {
		if (text == null || text.length == 0) return "";
		var out = new StringBuf();
		var i = 0;
		var n = text.length;
		while (i < n) {
			var c = StringTools.fastCodeAt(text, i);
			if (c == 27) { // ESC
				i++;
				if (i >= n) break;
				var next = StringTools.fastCodeAt(text, i);
				if (next == 91) { // '[' CSI
					i++;
					while (i < n) {
						var b = StringTools.fastCodeAt(text, i++);
						if (b >= 0x40 && b <= 0x7e) break;
					}
				} else if (next == 93 || next == 80 || next == 94 || next == 95) { // OSC / DCS / PM / APC
					i++;
					while (i < n) {
						var b = StringTools.fastCodeAt(text, i++);
						if (b == 7) break; // BEL
						if (b == 27 && i < n && StringTools.fastCodeAt(text, i) == 92) { // ST (ESC \)
							i++;
							break;
						}
					}
				} else if (next == 40 || next == 41 || next == 42 || next == 43) { // Charset designate
					i += 2;
				} else {
					i++;
				}
			} else if (c == 13) { // CR
				i++;
			} else if (c == 10 || c == 9 || c >= 32) {
				out.addChar(c);
				i++;
			} else {
				i++;
			}
		}
		return out.toString();
	}

	/** Decodes a `historySnapshot()` VT byte slice into trimmed scrollback lines. */
	public static function decodeHistory(bytes:Bytes, offset:Int = 0, ?length:Int):Array<String> {
		if (bytes == null) return [];
		var len = length == null ? bytes.length - offset : length;
		if (offset < 0 || len <= 0 || offset + len > bytes.length) return [];
		var stripped = stripAnsi(bytes.getString(offset, len));
		if (stripped.length == 0) return [];
		var rawLines = stripped.split("\n");
		var result:Array<String> = [];
		for (line in rawLines) result.push(trimRight(line));
		while (result.length > 0 && result[result.length - 1] == "") result.pop();
		return result;
	}

	/** Decodes a combined `TerminalScreenSnapshot` payload (`historyBytes` prefix + `PTSMVTS` screen). */
	public static function decodeSnapshotPayload(data:Bytes, historyBytes:Int):{scrollback:Array<String>, screen:Null<DecodedScreen>} {
		if (data == null || data.length == 0) return {scrollback: [], screen: null};
		var histLen = historyBytes > 0 && historyBytes <= data.length ? historyBytes : 0;
		var scrollback = histLen > 0 ? decodeHistory(data, 0, histLen) : [];
		var screen = decodeScreen(data, histLen, data.length - histLen);
		return {scrollback: scrollback, screen: screen};
	}
}
