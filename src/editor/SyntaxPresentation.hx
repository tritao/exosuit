package editor;

import style.Theme;
import haxeon.editor.TextDocument;
import syntax.Highlighter;
import syntax.HighlightToken;

/** Adapts cached UTF-16 syntax tokens to visible Unicode codepoint ranges. */
class SyntaxPresentation {
	public static function foreground(document:Document, theme:Theme, start:Int, end:Int):Array<SyntaxColorRange> {
		return foregroundText(document.buffer.document, document.highlighter, theme, start, end);
	}

	/** Adapts a cached highlighter to visible codepoint ranges without requiring a saveable Document. */
	public static function foregroundText(text:TextDocument, highlighter:Highlighter, theme:Theme,
			start:Int, end:Int):Array<SyntaxColorRange> {
		if (text == null || highlighter == null || theme == null)
			throw "Syntax presentation requires a document, highlighter and theme";
		if (start < 0 || end < start || end > text.codepointCount)
			throw "Syntax presentation range is outside the document";
		var result:Array<SyntaxColorRange> = [];
		if (start == end) return result;
		var first = text.paragraphIndexAtOffset(start);
		var last = text.paragraphIndexAtOffset(end - 1);
		for (line in first...last + 1) {
			var paragraph = text.paragraphRangeAtIndex(line);
			var lineText = text.sliceCodepoints(paragraph.start, paragraph.end);
			var columns = new Utf16LineCursor(lineText, paragraph.end - paragraph.start);
			for (token in highlighter.line(line).tokens) {
				var color = theme.tokenColor(token.kind, token.scopes);
				if (token.kind == HighlightToken.NORMAL && color == theme.editorForeground) continue;
				// A token reaching past its line ends with it.
				var tokenEnd = Std.int(Math.min(lineText.length, token.start + token.length));
				var from = Std.int(Math.max(start,
					paragraph.start + columns.codepointsBefore(Std.int(Math.min(lineText.length, token.start)))));
				var to = Std.int(Math.min(end, paragraph.start + columns.codepointsBefore(tokenEnd)));
				if (from < to) {
					var previous = result.length == 0 ? null : result[result.length - 1];
					if (previous != null && previous.end == from && previous.color == color)
						result[result.length - 1] = new SyntaxColorRange(previous.start, to, color);
					else result.push(new SyntaxColorRange(from, to, color));
				}
			}
		}
		return result;
	}
}
