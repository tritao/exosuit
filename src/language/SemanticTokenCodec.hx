package language;

import editor.Document;
import editor.EditorCoordinates;
import editor.Utf16LineCursor;

/** Decodes LSP relative UTF-16 tokens, rejecting malformed or overlapping data. */
class SemanticTokenCodec {
	public static function decode(document:Document, data:Dynamic, types:Array<String>, modifiers:Array<String>):Null<Array<LanguageSemanticToken>> {
		if (!Std.isOfType(data, Array)) return null;
		var values:Array<Dynamic> = cast data;
		if (values.length % 5 != 0) return null;
		var result:Array<LanguageSemanticToken> = [], line = 0, column = 0, previousEnd = 0;
		// The tokens come in line and column order, so one cursor per line converts all of a line's columns in one walk.
		var cursorLine = -1, columns:Utf16LineCursor = null, paragraph:haxeon.editor.TextRange = null;
		for (index in 0...Std.int(values.length / 5)) {
			var at = index * 5;
			for (part in 0...5) {
				if (!Std.isOfType(values[at + part], Int)) return null;
				var value:Int = values[at + part];
				if (value < 0) return null;
			}
			var deltaLine:Int = values[at], deltaColumn:Int = values[at + 1], length:Int = values[at + 2],
				type:Int = values[at + 3], mask:Int = values[at + 4];
			line += deltaLine;
			column = deltaLine == 0 ? column + deltaColumn : deltaColumn;
			if (line < 0 || column < 0 || length <= 0 || type >= types.length || line >= document.buffer.lineCount() ||
				column > document.buffer.line(line).length - length) return null;
			if (line != cursorLine) {
				cursorLine = line;
				paragraph = document.buffer.document.paragraphRangeAtIndex(line);
				columns = new Utf16LineCursor(document.buffer.line(line), paragraph.end - paragraph.start);
			}
			// A column inside a surrogate pair throws: such a token is malformed, as LspPositionCodec.decode refused it.
			var start = -1, end = -1;
			try {
				start = paragraph.start + columns.codepointsBefore(column);
				end = paragraph.start + columns.codepointsBefore(column + length);
			} catch (_:Dynamic) {
				return null;
			}
			if (start < previousEnd || end <= start || end > paragraph.end) return null;
			var flags:Array<String> = [];
			for (bit in 0...31) if ((mask & (1 << bit)) != 0) {
				if (bit >= modifiers.length) return null;
				flags.push(modifiers[bit]);
			}
			result.push(new LanguageSemanticToken(start, end, types[type], flags));
			previousEnd = end;
		}
		return result;
	}
}
