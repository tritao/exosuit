package terminalkit;

import haxe.io.Bytes;

/**
    One styled row of the last snapshot, read in place from its packed native copy: per column a little-endian u64
    style, u32 width and u32 UTF-8 byte length, then the cell's UTF-8 bytes. Nothing is allocated per cell; reading
    the next row into the same CellRow reuses its column table. Empty text means a blank or a wide-glyph continuation.
**/
@:allow(terminalkit.Emulator)
class CellRow {
    /** Columns in the row. */
    public var length(default, null):Int = 0;
    var data:Bytes;
    /** Where each column's record starts in `data`; its text follows 16 bytes later. */
    final records:Array<Int> = [];

    public function new() {}

    function load(packed:Bytes, columns:Int):Void {
        if (packed == null) throw "Terminal cell data is missing";
        if (columns < 0) throw "Terminal cell column count is negative";
        // Validate the whole row before mutating records, data, or length so a throw leaves prior state intact.
        var offset = 0;
        for (_ in 0...columns) {
            if (offset + 16 > packed.length) throw "Terminal cell data is truncated";
            var size = packed.getInt32(offset + 12);
            if (size < 0 || size > packed.length - offset - 16) throw "Terminal cell text is truncated";
            offset += 16 + size;
        }
        if (offset != packed.length) throw "Terminal cell data has trailing bytes";
        offset = 0;
        for (column in 0...columns) {
            if (column < records.length) records[column] = offset;
            else records.push(offset);
            offset += 16 + packed.getInt32(offset + 12);
        }
        data = packed;
        length = columns;
    }

    /** Columns the cell covers: 0 for a wide glyph's continuation, 2 for a wide glyph. */
    public inline function width(column:Int):Int return data.getInt32(record(column) + 8);

    /** The style's low 32 bits: the packed foreground and attributes (Emulator.SELECTED among them). */
    public inline function foreground(column:Int):Int return data.getInt32(record(column));

    /** The style's high 32 bits: the packed background. */
    public inline function background(column:Int):Int return data.getInt32(record(column) + 4);

    public function style(column:Int):haxe.Int64 return haxe.Int64.make(background(column), foreground(column));

    /** UTF-8 bytes of the cell's text. */
    public inline function textLength(column:Int):Int return data.getInt32(record(column) + 12);

    /** Byte `index` of the cell's UTF-8 text. */
    public inline function textByte(column:Int, index:Int):Int return data.get(record(column) + 16 + index);

    /** True when the cell is blank or one ASCII character below DEL, so one code point that needs no grid position. */
    public function plainAscii(column:Int):Bool {
        var size = textLength(column);
        return size == 0 || (size == 1 && textByte(column, 0) < 127);
    }

    /** Code points in the cell's text, counted from its UTF-8 lead bytes. */
    public function codepoints(column:Int):Int {
        var start = record(column) + 16, count = 0;
        for (at in start...start + textLength(column)) if ((data.get(at) & 0xc0) != 0x80) count++;
        return count;
    }

    /** Copies the cell's UTF-8 text into `into` at `at`; `into` must have room. */
    public function copyText(column:Int, into:Bytes, at:Int):Void
        into.blit(at, data, record(column) + 16, textLength(column));

    /** Writes the cell's UTF-8 text to `output`. */
    public function writeText(column:Int, output:haxe.io.Output):Void
        output.writeFullBytes(data, record(column) + 16, textLength(column));

    /** The cell's text as a String. Allocates: the render path copies bytes with copyText instead. */
    public function text(column:Int):String return data.getString(record(column) + 16, textLength(column));

    inline function record(column:Int):Int {
        if (column < 0 || column >= length) throw "Terminal cell column is outside the row";
        return records[column];
    }
}
