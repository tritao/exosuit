package terminalkit;

import terminalkit.ffi.TerminalKit;
import terminalkit.ffi.TerminalKitTypes;
import haxe.io.Bytes;
import haxe.io.BytesOutput;

/** Headless terminal emulator. Close it when the session ends. */
class Emulator {
    /** Foreground attribute bit; selection never changes underlying terminal colours. */
    public static inline final SELECTED:Int = 64;
    final handle:TerminalHandle;
    var closed:Bool = false;

    private function new(handle:TerminalHandle) this.handle = handle;

    public static function open(columns:Int, rows:Int, scrollbackLimit:Int = 10000,
            term:String = "xterm-256color", recordCheckpoints:Bool = true):Emulator {
        var opened = TerminalKit.terminalkit_open(columns, rows, scrollbackLimit, term);
        if (opened.status != 1 || opened.out_kit == null)
            throw "Terminal emulator open failed";
        if (!recordCheckpoints) TerminalKit.terminalkit_disable_checkpoints(opened.out_kit);
        return new Emulator(opened.out_kit);
    }

    public function feed(bytes:haxe.io.Bytes):Int
        return TerminalKit.terminalkit_feed(live(), bytes, bytes.length);

    /** Feed a slice of caller storage without allocating a temporary Bytes. */
    public function feedRange(bytes:haxe.io.Bytes, offset:Int, length:Int):Int {
        if (offset < 0 || length < 0 || offset > bytes.length || length > bytes.length - offset)
            throw "Terminal feed range is outside the buffer";
        return TerminalKit.terminalkit_feed_range(live(), bytes, bytes.length, offset, length);
    }

    public function feedString(text:String):Int
        return feed(haxe.io.Bytes.ofString(text));

    public function resize(columns:Int, rows:Int):Void
        TerminalKit.terminalkit_resize(live(), columns, rows);

    public function columns():Int return TerminalKit.terminalkit_columns(live());
    public function rows():Int return TerminalKit.terminalkit_rows(live());
    public function title():String return TerminalKit.terminalkit_title(live());
    public function synchronizedOutputGeneration():Int
        return TerminalKit.terminalkit_synchronized_output_generation(live());
    public function synchronizedOutput():Bool
        return TerminalKit.terminalkit_synchronized_output(live()) != 0;
    public function alternateScreen():Bool
        return TerminalKit.terminalkit_alternate_screen(live()) != 0;
    public function focusReporting():Bool
        return TerminalKit.terminalkit_focus_reporting(live()) != 0;
    public function mouseMode():Int return TerminalKit.terminalkit_mouse_mode(live());
    /** The DEC private modes that change what input the application expects, as one comparable string. */
    public function inputModes():String {
        var modes = TerminalKit.terminalkit_modes(live());
        return "cursorKeys=" + modes.cursor_keys + " keypad=" + modes.keypad + " mouse=" + modes.mouse_tracking
            + " encoding=" + modes.mouse_encoding + " paste=" + modes.paste + " focus=" + modes.focus;
    }
    /** Whether the application asked for keys as Win32 key events (the Windows pseudoconsole does). */
    public function win32InputMode():Bool
        return TerminalKit.terminalkit_win32_input_mode(live()) != 0;
    /** Active Kitty keyboard enhancement flags (`CSI > Ps u`), 0 when inactive. */
    public function keyboardFlags():Int
        return TerminalKit.terminalkit_keyboard_flags(live());

    /** Scrollback position counts lines above the live viewport. */
    public function scrollback(position:Int):{current:Int, total:Int} {
        var result = TerminalKit.terminalkit_scrollback(live(), position);
        return {current: result.current, total: result.total};
    }

    /** Rebuilds the cached grid only after new output. Returns changed-row count. */
    public function snapshot():Int return TerminalKit.terminalkit_snapshot(live());
    public function rowChanged(row:Int):Bool
        return TerminalKit.terminalkit_row_changed(live(), row) != 0;
    public function rowId(row:Int):haxe.Int64
        return TerminalKit.terminalkit_row_id(live(), row);

    /** Rendered text, widths and colors from the last snapshot, independent of viewport position. */
    public function rowHash(row:Int):haxe.Int64
        return TerminalKit.terminalkit_row_hash(live(), row);

    /** Copies one rendered row into Haxe-owned UTF-8 storage. */
    public function rowText(row:Int):String {
        var copied = TerminalKit.terminalkit_row_text_copy(live(), row);
        if (copied.status != 0) throw "Terminal row copy failed";
        return copied.buffer.toString();
    }

    /** Reads one styled row of the last snapshot into `into`, reusing its storage: no allocation per cell. */
    public function readRow(row:Int, into:CellRow):CellRow {
        var copied = TerminalKit.terminalkit_row_cells_copy(live(), row);
        if (copied.status != 0) throw "Terminal cell copy failed";
        into.load(copied.buffer, columns());
        return into;
    }

    /** One styled row as a Cell per column. Allocates per cell, for tests and comparisons; renderers use readRow. */
    public function rowCells(row:Int):Array<Cell> {
        var read = readRow(row, new CellRow());
        var cells:Array<Cell> = [];
        for (column in 0...read.length)
            cells.push({text: read.text(column), width: read.width(column), style: read.style(column)});
        return cells;
    }

    /** Returns pending encoded replies; the native direct-callback path avoids this copy. */
    public function takeReplies():haxe.io.Bytes {
        var copied = TerminalKit.terminalkit_take_replies(live());
        if (copied.status == -2) throw "Terminal reply queue overflowed";
        if (copied.status != 0) throw "Terminal reply copy failed";
        return copied.buffer;
    }

    /** Encodes paste using the application's current bracketed-paste mode. */
    public function paste(bytes:haxe.io.Bytes):Void {
        if (TerminalKit.terminalkit_paste(live(), bytes, bytes.length) != 0)
            throw "Terminal paste exceeds the pending input limit";
    }

    /** Encodes typed or committed text for the application's current input mode. */
    public function text(bytes:haxe.io.Bytes):Void {
        if (TerminalKit.terminalkit_input_text(live(), bytes, bytes.length) != 0)
            throw "Terminal text exceeds the pending input limit";
    }

    public function key(name:String, modifiers:Int = 0, unicode:Int = -1):Bool
        return TerminalKit.terminalkit_keyboard(live(), name, modifiers, unicode) != 0;

    public function mouse(x:Int, y:Int, button:Int, event:Int, modifiers:Int = 0):Bool
        return TerminalKit.terminalkit_mouse(live(), x, y, button, event, modifiers) != 0;

    private function selection(column:Int, row:Int, operation:Int):Void {
        if (TerminalKit.terminalkit_selection(live(), column, row, operation) != 0)
            throw "Invalid terminal selection";
    }

    public function selectionStart(column:Int, row:Int):Void selection(column, row, 1);
    public function selectionTarget(column:Int, row:Int):Void selection(column, row, 2);
    public function selectionWord(column:Int, row:Int):Void selection(column, row, 3);
    public function selectionLine(column:Int, row:Int):Void selection(column, row, 4);
    public function selectionExtend(column:Int, row:Int):Void selection(column, row, 5);
    public function selectionClear():Void selection(0, 0, 0);

    /** Copies the native selection directly into binding-owned UTF-8 storage. */
    public function selectionText():Null<String> {
        var copied = TerminalKit.terminalkit_selection_copy(live());
        if (copied.status == -2) return null;
        if (copied.status != 0) throw "Terminal selection copy failed";
        return copied.buffer.toString();
    }

    public function focus(focused:Bool):Void
        TerminalKit.terminalkit_focus(live(), focused ? 1 : 0);

    public function setDefaultColors(foreground:Int, background:Int):Void
        TerminalKit.terminalkit_set_default_colors(live(), foreground, background);

    public function checkpoint():haxe.io.Bytes {
        var size = haxe.Int64.toInt(TerminalKit.terminalkit_checkpoint_size(live()));
        if (size <= 0) throw "Terminal checkpoint unavailable";
        var bytes = haxe.io.Bytes.alloc(size);
        var saved = TerminalKit.terminalkit_checkpoint(live(), bytes, size);
        if (saved.status != 1 || saved.written != size)
            throw "Terminal checkpoint failed";
        return bytes;
    }

    public function restore(checkpoint:haxe.io.Bytes):Void {
        if (TerminalKit.terminalkit_restore(live(), checkpoint, checkpoint.length) != 1)
            throw "Terminal checkpoint restore failed";
    }

    /** Bounded rendered history, safe to replay into a fresh, ordinary terminal. */
    public function historySnapshot():Bytes {
        var copied = TerminalKit.terminalkit_history_copy(live());
        if (copied.status != 0) throw "Terminal history export failed";
        return copied.buffer;
    }

    /**
        The most recent rows of a `historySnapshot`, at most `limit` bytes, still safe to replay: the export's reset
        prefix, then the rows from the first row start that fits, then its suffix (cursor and modes). Every exported
        row follows "\r\n" and begins with a complete SGR reset, so a cut there never splits UTF-8 or an escape.
        The whole history when it fits or is not in that format; null when not even the last row fits.
    **/
    public static function recentHistory(history:Bytes, limit:Int):Null<Bytes> {
        var prefix = Bytes.ofString("\033[3J\033c\033[?7l");
        if (history.length <= limit || history.length < prefix.length
            || history.sub(0, prefix.length).compare(prefix) != 0) return history;
        var from = history.length - (limit - prefix.length);
        if (from < prefix.length + 2) from = prefix.length + 2;
        for (at in from...history.length) {
            if (history.get(at - 2) != 13 || history.get(at - 1) != 10 || history.get(at) != 27) continue;
            var recent = Bytes.alloc(prefix.length + history.length - at);
            recent.blit(0, prefix, 0, prefix.length);
            recent.blit(prefix.length, history, at, history.length - at);
            return recent;
        }
        return null;
    }

    /** Compact active-screen state for bounded remote terminal recovery. */
    public function screenSnapshot():Bytes {
        snapshot();
        var position = cursor();
        var modes = TerminalKit.terminalkit_modes(live());
        var output = new BytesOutput();
        output.write(Bytes.ofString("PTSMVTS"));
        output.writeByte(0);
        writeU32(output, 3);
        writeU32(output, columns());
        writeU32(output, rows());
        // A wide character written in the last column leaves the cursor one past the grid's end (a pending
        // wrap). The restore accepts at most `columns`, the ordinary pending-wrap position.
        writeU32(output, position.column > columns() ? columns() : position.column);
        writeU32(output, position.row);
        writeU32(output, position.mode);
        writeU32(output, modes.cursor_keys);
        writeU32(output, modes.keypad);
        writeU32(output, modes.mouse_tracking);
        writeU32(output, modes.mouse_encoding);
        writeU32(output, modes.paste);
        writeU32(output, modes.focus);
        writeU32(output, alternateScreen() ? 1 : 0);
        writeU32(output, synchronizedOutput() ? 1 : 0);
        writeU32(output, win32InputMode() ? 1 : 0);
        writeU32(output, keyboardFlags());
        var size = 72;
        var cells = new CellRow();
        var space = Bytes.ofString(" ");
        for (row in 0...rows()) {
            readRow(row, cells);
            if (cells.length != columns()) throw "Terminal row width changed during snapshot";
            for (column in 0...cells.length) {
                var width = cells.width(column);
                var length = cells.textLength(column);
                var blank = width > 0 && length == 0;
                if (blank) length = 1;
                if (length > 3 * 1024 * 1024 - size - 16)
                    throw "Terminal screen snapshot exceeds limit";
                size += 16 + length;
                writeU32(output, width);
                writeU32(output, length);
                writeU32(output, cells.foreground(column));
                writeU32(output, cells.background(column));
                if (blank) output.write(space);
                else cells.writeText(column, output);
            }
        }
        return output.getBytes();
    }

    /** Restores a checked screen snapshot received from the workspace service. */
    public function restoreScreenSnapshot(snapshot:Bytes):Void {
        if (snapshot == null || snapshot.length < 64 || snapshot.length > 3 * 1024 * 1024)
            throw "Invalid terminal screen snapshot size";
        var restored = TerminalKit.terminalkit_restore_screen_snapshot(live(), snapshot, snapshot.length);
        if (restored != 1) throw "Terminal screen snapshot restore failed";
    }

    private static function writeU32(output:BytesOutput, value:Int):Void {
        output.writeByte(value & 255);
        output.writeByte((value >>> 8) & 255);
        output.writeByte((value >>> 16) & 255);
        output.writeByte((value >>> 24) & 255);
    }

    public function cursor():{column:Int, row:Int, mode:Int} {
        var got = TerminalKit.terminalkit_cursor(live());
        if (got.status != 1) throw "Terminal cursor unavailable";
        return {column: got.column, row: got.row, mode: got.mode};
    }

    public function close():Void {
        if (closed) return;
        TerminalKit.terminalkit_close(handle);
        closed = true;
    }

    private function live():TerminalHandle {
        if (closed) throw "Terminal emulator is closed";
        return handle;
    }
}
