package editor;

import plugin.PluginDecoration;
import plugin.PluginDecorationKind;
import search.SearchMatch;
import style.Theme;

/** Converts current plugin and search ranges to the retained layout coordinate space. */
class DecorationPresentation {
	public static function ranges(document:Document, theme:Theme, plugins:Array<PluginDecoration>,
			matches:Array<SearchMatch>, start:Int, end:Int):Array<DecorationRange> {
		if (start < 0 || end < start || end > document.buffer.document.codepointCount)
			throw "Decoration presentation range is outside the document";
		var result:Array<DecorationRange> = [];
		// A decoration lies on one line, so only those on the lines the range touches can reach it; the rest are skipped
		// before their columns are converted, which is what costs.
		var text = document.buffer.document;
		var firstLine = text.paragraphIndexAtOffset(start), lastLine = text.paragraphIndexAtOffset(end);
		// One cursor per line: many matches on one long line convert their columns in one walk of it.
		var cursors = new Map<Int, Utf16LineCursor>();
		for (value in plugins)
			if (value.document == document && value.line >= firstLine && value.line <= lastLine)
				append(result, document, value.line, value.startColumn, value.endColumn,
					value.color, value.kind, start, end, cursors);
		for (match in matches)
			if ((match.document == null || match.document == document) &&
				(match.revision < 0 || match.revision == document.buffer.stateId) &&
				match.line >= firstLine && match.line <= lastLine)
				append(result, document, match.line, match.column, match.column + match.length,
					theme.searchMatch, Background, start, end, cursors);
		return result;
	}

	static function append(result:Array<DecorationRange>, document:Document, line:Int, from:Int, to:Int,
			color:Int, kind:PluginDecorationKind, start:Int, end:Int, cursors:Map<Int, Utf16LineCursor>):Void {
		var buffer = document.buffer;
		if (line < 0 || line >= buffer.lineCount()) return;
		var first = buffer.positionAt(line, from);
		var last = buffer.positionAt(line, to);
		if (last.before(first) || first.equals(last) && kind != WholeLineBackground) return;
		var text = buffer.document;
		var paragraph = text.paragraphRangeAtIndex(line);
		var columns = cursors.get(line);
		if (columns == null) cursors.set(line, columns = new Utf16LineCursor(buffer.line(line), paragraph.end - paragraph.start));
		var rangeStart = paragraph.start + columns.codepointsBefore(first.column);
		var rangeEnd = paragraph.start + columns.codepointsBefore(last.column);
		if (rangeStart == rangeEnd ? rangeStart >= start && rangeStart <= end : rangeStart < end && rangeEnd > start)
			result.push(new DecorationRange(rangeStart, rangeEnd, color, kind));
	}
}
