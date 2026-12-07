package app;

import haxe.io.Bytes;
import haxe.io.BytesOutput;
import terminalkit.CellRow;
import terminalkit.Emulator;
import ui.TerminalGlyphs;
import ui.TerminalRowText;

/**
	The terminal pane builds each row's text from CellRow bytes, with no String per cell. It must give what the
	per-cell Strings gave: the same row text, code point counts, grid decisions and colors, with and without the
	Android stand-ins, and the same screen snapshot.
**/
@:access(terminalkit.CellRow)
class TerminalRowTextTests {
	static function require(condition:Bool, message:String):Void {
		if (!condition) throw message;
	}

	public static function run():Void {
		var emulator = Emulator.open(40, 6, 8);
		emulator.feedString("漢字 wide CJK, ｶﾅ half-width\r\n");
		emulator.feedString("é ạ̈ combining marks\r\n");
		emulator.feedString("\x1b[1;31;44mbold red on blue\x1b[0m \x1b[38;5;123;48;2;10;20;30mrgb\x1b[7m inverse\x1b[0m\r\n");
		emulator.feedString("emoji 😀 👍🏽 ✻ ❯ and DEL-adjacent ~\r\n");
		emulator.feedString("⏵⏵ auto mode on ⏸ plan ⎿ Wrote 1 line");
		emulator.snapshot();
		var cells = new CellRow();
		var text = new TerminalRowText();
		var sawGrid = false, sawWide = false;
		for (substitute in [false, true]) for (row in 0...emulator.rows()) {
			var old = emulator.rowCells(row);
			emulator.readRow(row, cells);
			require(cells.length == old.length, "row " + row + " column count");
			var expected = new StringBuf();
			text.clear();
			for (column in 0...old.length) {
				var cell = old[column];
				var where = "row " + row + " column " + column;
				require(cells.width(column) == cell.width, where + " width");
				require(cells.text(column) == cell.text, where + " text");
				require(cells.foreground(column) == haxe.Int64.toInt(cell.style), where + " foreground");
				require(cells.background(column) == haxe.Int64.toInt(cell.style >>> 32), where + " background");
				if (cell.width == 0) { sawWide = true; continue; }
				// What TerminalPane.refreshRows did with a String per cell.
				var content = cell.text.length == 0 ? " " : cell.text;
				if (substitute) content = TerminalGlyphs.substitute(content);
				expected.add(content);
				var count = codepoints(content);
				var grid = count != 1 || content.charCodeAt(0) >= 127;
				if (grid) sawGrid = true;
				require(text.addCell(cells, column, substitute) == count, where + " code points");
				require(!cells.plainAscii(column) == grid, where + " grid decision");
			}
			var shown = text.toString();
			require(shown == expected.toString(), "row " + row + " text: " + shown + " != " + expected.toString());
		}
		require(sawGrid && sawWide, "sample screen has no wide or non-ASCII cells");
		text.clear();
		emulator.readRow(4, cells);
		for (column in 0...cells.length) if (cells.width(column) > 0) text.addCell(cells, column, true);
		require(StringTools.startsWith(text.toString(), "▶▶ auto mode on ∥ plan ╰ Wrote 1 line"), "stand-ins: " + text.toString());
		var snapshot = emulator.screenSnapshot();
		require(snapshot.compare(oldScreenSnapshot(emulator, snapshot)) == 0, "screen snapshot differs");
		emulator.close();

		// CellRow.load must validate before mutating records/data/length so a throw leaves prior state intact.
		var stable = new CellRow();
		var valid = new BytesOutput();
		valid.writeInt32(0);
		valid.writeInt32(0);
		valid.writeInt32(1);
		valid.writeInt32(1);
		valid.writeString("A");
		valid.writeInt32(0);
		valid.writeInt32(0);
		valid.writeInt32(1);
		valid.writeInt32(1);
		valid.writeString("B");
		var validBytes = valid.getBytes();
		stable.load(validBytes, 2);
		require(stable.length == 2 && stable.text(0) == "A" && stable.text(1) == "B", "valid CellRow load");
		var truncated = new BytesOutput();
		truncated.writeInt32(0);
		truncated.writeInt32(0);
		truncated.writeInt32(1);
		truncated.writeInt32(3);
		truncated.writeString("xyz");
		truncated.writeInt32(0);
		var threw = false;
		try stable.load(truncated.getBytes(), 2) catch (_:Dynamic) threw = true;
		require(threw, "truncated CellRow load did not throw");
		require(stable.length == 2 && stable.text(0) == "A" && stable.text(1) == "B", "CellRow mutated on truncated load");
		var trailing = new BytesOutput();
		trailing.write(validBytes);
		trailing.writeByte(0);
		threw = false;
		try stable.load(trailing.getBytes(), 2) catch (_:Dynamic) threw = true;
		require(threw, "trailing CellRow load did not throw");
		require(stable.length == 2 && stable.text(0) == "A" && stable.text(1) == "B", "CellRow mutated on trailing load");
		threw = false;
		try stable.load(validBytes, -1) catch (_:Dynamic) threw = true;
		require(threw, "negative-column CellRow load did not throw");
		require(stable.length == 2 && stable.text(0) == "A" && stable.text(1) == "B", "CellRow mutated on negative-column load");
	}

	/** The cells of a screen snapshot as Emulator.screenSnapshot wrote them from per-cell Strings, after its header. */
	static function oldScreenSnapshot(emulator:Emulator, snapshot:Bytes):Bytes {
		var output = new BytesOutput();
		output.writeFullBytes(snapshot, 0, 68);
		for (row in 0...emulator.rows()) for (cell in emulator.rowCells(row)) {
			var text = Bytes.ofString(cell.width > 0 && cell.text.length == 0 ? " " : cell.text);
			output.writeInt32(cell.width);
			output.writeInt32(text.length);
			output.writeInt32(haxe.Int64.toInt(cell.style));
			output.writeInt32(haxe.Int64.toInt(cell.style >>> 32));
			output.write(text);
		}
		return output.getBytes();
	}

	static function codepoints(value:String):Int {
		var bytes = Bytes.ofString(value);
		var count = 0;
		for (i in 0...bytes.length) if ((bytes.get(i) & 0xc0) != 0x80) count++;
		return count;
	}
}
