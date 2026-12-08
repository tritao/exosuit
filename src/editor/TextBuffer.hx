package editor;

import haxeon.editor.TextDocument;

class TextBuffer {
	final lines:Array<String>;
	final changeListeners:Map<Int, BufferChangeListener> = [];
	var nextListenerId:Int = 1;
	public var stateId(default, null):Int = 0;
	var nextStateId:Int = 1;
	final undoStack:Array<BufferTransaction> = [];
	final redoStack:Array<BufferTransaction> = [];
	var historyGroupOpen:Bool = false;
	final transactionEdits:Array<BufferEdit> = [];
	var inTransaction:Bool = false;
	public var text(get, never):String;
	/** `lines` joined, kept until the next change: readers (save, search, SCM markers, language server, recovery) ask for
		the whole text per change, and joining a 10 MB buffer each time cost tens of milliseconds per keystroke. */
	var cachedText:Null<String> = null;
	/**
	 * The single EditorKit document backing this buffer, shared with
	 * a `TextField` given this `document:` so the UIKit editor renders and edits the exact
	 * same text. Every mutation applied through this buffer's own API (insert,
	 * replace, undo, redo, ...) mirrors into this document from the single
	 * `replaceRaw` choke point. A mutation that arrives the other way, as a
	 * widget-originated `TextEditTransaction` from `applyEditTransaction`, has
	 * already been applied to this document by the widget itself, so mirroring
	 * is suppressed for that one call to avoid a feedback loop.
	 */
	public var document(default, null):TextDocument;

	public function new(?text:String) {
		var initial = text == null ? "" : text;
		lines = splitLines(initial);
		document = new TextDocument(initial);
	}

	function get_text():String {
		if (cachedText == null) cachedText = lines.join("\n");
		return cachedText;
	}

	public function lineCount():Int
		return lines.length;

	public function line(index:Int):String
		return index < 0 || index >= lines.length ? "" : lines[index];

	/** Registers a listener and returns its idempotent owned subscription. */
	public function subscribe(listener:BufferChangeListener):BufferSubscription {
		var id = nextListenerId++;
		changeListeners.set(id, listener);
		return new BufferSubscription(this, id);
	}

	@:allow(editor.BufferSubscription)
	function releaseSubscription(id:Int):Void
		changeListeners.remove(id);

	public function insert(selection:BufferSelection, value:String, typing:Bool = false):Bool {
		if (value.length == 0 && !selection.hasSelection()) return false;
		return replace(selection, selection.start(), selection.end(), value, typing ? "typing" : "");
	}

	public function replaceRange(selection:BufferSelection, from:BufferPosition, to:BufferPosition, value:String):Bool
		return replace(selection, from, to, value);

	public function replaceAllText(value:String, ?selection:BufferSelection):Bool {
		var owner = selection == null ? new BufferSelection() : selection;
		return replace(owner, new BufferPosition(0, 0), endPosition(), value);
	}

	/** Applies non-overlapping replacements from the end of the document as one undo unit. */
	public function applyReplacements(selection:BufferSelection, replacements:Array<BufferReplacement>, ?cursorAfter:BufferPosition,
			?anchorAfter:BufferPosition, ?finalSelection:SelectionSnapshot):Bool {
		if (inTransaction || replacements.length == 0) return false;
		var selectionBefore = selection.snapshot();
		var ordered:Array<BufferReplacement> = [];
		for (replacement in replacements) {
			var from = positionAt(replacement.from.line, replacement.from.column), to = positionAt(replacement.to.line, replacement.to.column);
			if (to.before(from)) {
				var swap = from;
				from = to;
				to = swap;
			}
			ordered.push(new BufferReplacement(from, to, replacement.text));
		}
		ordered.sort(function(left, right) {
			var leftStart = positionAt(left.from.line, left.from.column), rightStart = positionAt(right.from.line, right.from.column);
			if (leftStart.line != rightStart.line) return rightStart.line - leftStart.line;
			return rightStart.column - leftStart.column;
		});
		for (index in 0...ordered.length - 1) {
			var higherStart = positionAt(ordered[index].from.line, ordered[index].from.column),
				lowerEnd = positionAt(ordered[index + 1].to.line, ordered[index + 1].to.column);
			if (higherStart.before(lowerEnd)) return false;
		}
		breakHistoryGroup();
		transactionEdits.truncate(0);
		inTransaction = true;
		for (replacement in ordered)
			replace(selection, replacement.from, replacement.to, replacement.text);
		inTransaction = false;
		var completed = transactionEdits.copy();
		transactionEdits.truncate(0);
		if (completed.length == 0) return false;
		var transaction = new BufferTransaction(completed[0], "", selectionBefore, selection.snapshot());
		for (index in 1...completed.length) transaction.edits.push(completed[index]);
		if (finalSelection != null) {
			selection.restoreSnapshot(this, finalSelection, false);
			transaction.setSelectionAfter(selection.snapshot());
		} else if (cursorAfter != null && anchorAfter != null) {
			selection.restore(this, cursorAfter, anchorAfter, false);
			transaction.setFinalSelection(selection.cursor, selection.anchor);
			transaction.setSelectionAfter(selection.snapshot());
		}
		undoStack.push(transaction);
		redoStack.truncate(0);
		return true;
	}

	/** Values and optional UTF-16 caret offsets are supplied in document order. */
	public function replaceSelections(selection:BufferSelection, values:Array<String>, ?caretOffsets:Array<Int>):Bool {
		var ranges = selection.allRanges();
		return replaceSelectionRanges(selection, ranges, values, caretOffsets);
	}

	/** Deletes selected text or ranges from an optional navigation boundary, retaining one undo unit. */
	public function deleteSelections(selection:BufferSelection, backwards:Bool,
			?boundary:(BufferPosition, Int)->BufferPosition):Bool {
		var ranges:Array<BufferRange> = [];
		for (range in selection.allRanges()) {
			if (!range.isCollapsed()) ranges.push(range);
			else {
				var direction = backwards ? -1 : 1;
				var other = boundary == null ? graphemeOffset(range.cursor, direction) : boundary(range.cursor, direction);
				ranges.push(backwards ? new BufferRange(range.cursor, other) : new BufferRange(other, range.cursor));
			}
		}
		// Word ranges from nearby carets can overlap; delete their union once.
		if (boundary != null) {
			var expanded = new BufferSelection();
			expanded.setRanges(this, ranges, 0, false);
			ranges = expanded.allRanges();
		}
		return replaceSelectionRanges(selection, ranges, [""]);
	}

	/** Replaces explicit ranges while preserving the original selection for undo. */
	public function replaceSelectionRanges(selection:BufferSelection, ranges:Array<BufferRange>, values:Array<String>, ?caretOffsets:Array<Int>):Bool {
		if (values.length != 1 && values.length != ranges.length) return false;
		if (caretOffsets != null && caretOffsets.length != ranges.length) return false;
		var pending:Array<PendingSelectionEdit> = [];
		for (index in 0...ranges.length)
			pending.push(new PendingSelectionEdit(ranges[index], values.length == 1 ? values[0] : "", index == 0));
		pending.sort(function(left, right) {
			var leftStart = left.range.start(), rightStart = right.range.start();
			if (leftStart.line != rightStart.line) return leftStart.line - rightStart.line;
			return leftStart.column - rightStart.column;
		});
		if (values.length > 1) for (index in 0...pending.length) pending[index].value = values[index];
		var replacements:Array<BufferReplacement> = [], finalRanges:Array<BufferRange> = [], primary = 0;
		for (index in 0...pending.length) {
			var item = pending[index], caret = caretOffsets == null ? item.value.length : caretOffsets[index];
			if (caret < 0 || caret > item.value.length) return false;
			var position = advance(item.range.start(), item.value.substring(0, caret)), lower = index;
			while (lower > 0) {
				lower--;
				var prior = pending[lower], change = new BufferChange(prior.range.start(), textRange(prior.range.start(), prior.range.end()),
					prior.value, prior.range.end().line - prior.range.start().line, prior.value.split("\n").length - 1, 0, 0);
				position = change.transform(position);
			}
			if (item.primary) primary = finalRanges.length;
			finalRanges.push(new BufferRange(position, position));
			replacements.push(new BufferReplacement(item.range.start(), item.range.end(), item.value));
		}
		return applyReplacements(selection, replacements, null, null, new SelectionSnapshot(finalRanges, primary));
	}

	public function deleteBackward(selection:BufferSelection):Bool {
		if (selection.hasSelection()) return replace(selection, selection.start(), selection.end(), "");
		var start = graphemeOffset(selection.cursor, -1);
		return start.equals(selection.cursor) ? false : replace(selection, start, selection.cursor, "");
	}

	public function deleteForward(selection:BufferSelection):Bool {
		if (selection.hasSelection()) return replace(selection, selection.start(), selection.end(), "");
		var end = graphemeOffset(selection.cursor, 1);
		return end.equals(selection.cursor) ? false : replace(selection, selection.cursor, end, "");
	}

	public function undo(selection:BufferSelection):Bool {
		if (undoStack.length == 0) return false;
		var transaction = undoStack.pop();
		if (transaction == null) return false;
		var index = transaction.edits.length;
		while (index > 0) {
			index--;
			var edit = transaction.edits[index];
			replaceRaw(edit.start, advance(edit.start, edit.inserted), edit.removed, edit.stateAfter, edit.stateBefore);
		}
		selection.restoreSnapshot(this, transaction.selectionBefore, false);
		stateId = transaction.stateBefore;
		redoStack.push(transaction);
		historyGroupOpen = false;
		return true;
	}

	public function redo(selection:BufferSelection):Bool {
		if (redoStack.length == 0) return false;
		var transaction = redoStack.pop();
		if (transaction == null) return false;
		for (edit in transaction.edits)
			replaceRaw(edit.start, advance(edit.start, edit.removed), edit.inserted, edit.stateBefore, edit.stateAfter);
		selection.restoreSnapshot(this, transaction.getSelectionAfter(), false);
		stateId = transaction.stateAfter;
		undoStack.push(transaction);
		historyGroupOpen = false;
		return true;
	}

	public function breakHistoryGroup():Void
		historyGroupOpen = false;

	public function positionAt(line:Int, column:Int):BufferPosition
		return sanitize(new BufferPosition(line, column));

	/** Headless grapheme fallback; graphical editing supplies the shaped layout boundaries. */
	public function graphemeOffset(position:BufferPosition, direction:Int):BufferPosition {
		var at = sanitize(position), value = line(at.line);
		if ((direction < 0 && at.column == 0) || (direction > 0 && at.column == value.length))
			return positionOffset(at, direction);
		var offsets = new haxeon.editor.TextOffsetMap(value);
		var point = Utf16Columns.codepointsBefore(value, at.column);
		var next:Int = direction < 0 ? offsets.previousGraphemeBoundary(point - 1) : offsets.nextGraphemeBoundary(point);
		return new BufferPosition(at.line, Utf16Columns.unitsBefore(value, next));
	}

	public function positionOffset(position:BufferPosition, offset:Int):BufferPosition {
		var result = sanitize(position), remaining = offset;
		while (remaining < 0) {
			if (result.column > 0) {
				var column = result.column - 1;
				if (column > 0 && isLowSurrogate(lines[result.line].charCodeAt(column))
					&& isHighSurrogate(lines[result.line].charCodeAt(column - 1))) column--;
				result = new BufferPosition(result.line, column);
				remaining++;
			} else if (result.line > 0) {
				result = new BufferPosition(result.line - 1, lines[result.line - 1].length);
				remaining++;
			} else break;
		}
		while (remaining > 0) {
			var value = lines[result.line];
			if (result.column < value.length) {
				var column = result.column + 1;
				if (column < value.length && isHighSurrogate(value.charCodeAt(result.column))
					&& isLowSurrogate(value.charCodeAt(column))) column++;
				result = new BufferPosition(result.line, column);
				remaining--;
			} else if (result.line + 1 < lines.length) {
				result = new BufferPosition(result.line + 1, 0);
				remaining--;
			} else break;
		}
		return result;
	}

	public function characterCodeAt(position:BufferPosition):Int {
		var value = sanitize(position);
		if (value.column < lines[value.line].length) return lines[value.line].charCodeAt(value.column);
		return value.line + 1 < lines.length ? 10 : -1;
	}

	public function wordStartAt(position:BufferPosition):BufferPosition {
		var result = sanitize(position);
		if (!isWordCode(characterCodeAt(result))) return result;
		while (result.line != 0 || result.column != 0) {
			var previous = positionOffset(result, -1);
			if (!isWordCode(characterCodeAt(previous))) break;
			result = previous;
		}
		return result;
	}

	public function wordEndAt(position:BufferPosition):BufferPosition {
		var result = sanitize(position), end = endPosition();
		if (!isWordCode(characterCodeAt(result))) return positionOffset(result, 1);
		while (!result.equals(end) && isWordCode(characterCodeAt(result))) result = positionOffset(result, 1);
		return result;
	}

	public function textRange(from:BufferPosition, to:BufferPosition):String {
		var start = sanitize(from), end = sanitize(to);
		if (end.before(start)) {
			var swap = start;
			start = end;
			end = swap;
		}
		if (start.line == end.line) return lines[start.line].substring(start.column, end.column);
		var parts = [lines[start.line].substring(start.column)];
		for (lineIndex in start.line + 1...end.line) parts.push(lines[lineIndex]);
		parts.push(lines[end.line].substring(0, end.column));
		return parts.join("\n");
	}

	public function offsetOf(position:BufferPosition):Int {
		var value = sanitize(position), offset = value.column;
		for (lineIndex in 0...value.line) offset += lines[lineIndex].length + 1;
		return offset;
	}

	public function positionFromOffset(offset:Int):BufferPosition {
		var remaining = offset < 0 ? 0 : offset;
		for (lineIndex in 0...lines.length) {
			if (remaining <= lines[lineIndex].length) return sanitize(new BufferPosition(lineIndex, remaining));
			remaining -= lines[lineIndex].length + 1;
		}
		return endPosition();
	}

	function replace(selection:BufferSelection, from:BufferPosition, to:BufferPosition, value:String, group:String = "", mirrorDocument:Bool = true):Bool {
		var start = sanitize(from), end = sanitize(to);
		if (end.before(start)) {
			var swap = start;
			start = end;
			end = swap;
		}
		var removed = textRange(start, end), beforeCursor = selection.cursor, beforeAnchor = selection.anchor, beforeState = stateId,
			selectionBefore = selection.snapshot();
		if (removed == value) return false;
		var afterState = nextStateId++;
		replaceRaw(start, end, value, beforeState, afterState, mirrorDocument);
		selection.collapse(this, advance(start, value), false);
		stateId = afterState;
		var edit = new BufferEdit(start, removed, value, beforeCursor, beforeAnchor, selection.cursor, selection.anchor, beforeState, stateId);
		if (inTransaction) transactionEdits.push(edit);
		else {
			var previous = undoStack.length == 0 ? null : undoStack[undoStack.length - 1];
			if (historyGroupOpen && previous != null && previous.canAppend(edit, group)) {
				previous.edits.push(edit);
				previous.setSelectionAfter(selection.snapshot());
			} else undoStack.push(new BufferTransaction(edit, group, selectionBefore, selection.snapshot()));
		}
		historyGroupOpen = group.length > 0;
		if (!inTransaction) redoStack.truncate(0);
		return true;
	}

	function replaceRaw(from:BufferPosition, to:BufferPosition, value:String, stateBefore:Int, stateAfter:Int, mirrorDocument:Bool = true):Void {
		var removed = textRange(from, to);
		var startCodepoint = mirrorDocument ? codepointOffset(from) : 0;
		var endCodepoint = mirrorDocument ? codepointOffset(to) : 0;
		var replacement = splitLines(value), prefix = lines[from.line].substring(0, from.column), suffix = lines[to.line].substring(to.column);
		replacement[0] = prefix + replacement[0];
		replacement[replacement.length - 1] += suffix;
		cachedText = null;
		spliceLines(from.line, to.line - from.line + 1, replacement);
		if (mirrorDocument) document.replace(startCodepoint, endCodepoint, value);
		var change = new BufferChange(from, removed, value, to.line - from.line, replacement.length - 1, stateBefore, stateAfter);
		var listeners = [for (listener in changeListeners) listener];
		for (listener in listeners) listener(change);
	}

	/**
	 * Replays one UIKit document-backed `TextField` edit transaction onto this
	 * buffer as a normal `BufferChange`/undo entry, notifying every buffer
	 * subscriber (plugins, LSP, search, recovery). The widget's shared
	 * `document` already holds the post-edit text, so this call does not
	 * mirror back into it.
	 */
	public function applyEditTransaction(selection:BufferSelection,
			transaction:haxeon.ui.widgets.text.TextEditorState.TextEditTransaction):Bool
		return applyDocumentEdit(selection, transaction.replacementStart, transaction.replacementEnd,
			transaction.replacementText);

	/**
	 * Replays one edit already applied to `document`: code points `start` to `end` replaced by `text` (null deletes).
	 * `applyEditTransaction` is this for a widget's transaction, which only the widget can make.
	 */
	public function applyDocumentEdit(selection:BufferSelection, start:Int, end:Int, text:Null<String>):Bool {
		if (end < start) {
			var swap = start;
			start = end;
			end = swap;
		}
		// `document` already holds the edit: the text before `start` is unchanged, so its paragraph index finds `start`; the
		// end is `end - start` code points further in this buffer's old lines. Counting from the first line instead walked
		// the whole text on every keystroke typed near the end of a large document (about 200 ms at 10 MB).
		var from = documentPosition(start);
		var to = from == null ? positionFromCodepointOffset(end) : advanceCodepoints(from, end - start);
		if (from == null) from = positionFromCodepointOffset(start);
		var value = text == null ? "" : text;
		// Suppress only this replay's mirror: subscriber edits are new operations
		// and must still update the shared document, even when they are nested.
		return replace(selection, from, to, value, "typing", false);
	}

	/** Replaces `count` lines at `at` with `replacement` with one move of the lines after them, not one shift per inserted
		line (a paste of 120k lines into a document's middle shifted its tail 120k times). */
	function spliceLines(at:Int, count:Int, replacement:Array<String>):Void {
		var oldLength = lines.length, delta = replacement.length - count;
		if (delta > 0) {
			lines.resize(oldLength + delta, "");
			var index = oldLength - 1;
			while (index >= at + count) {
				lines[index + delta] = lines[index];
				index--;
			}
		} else if (delta < 0) {
			for (index in at + count...oldLength) lines[index + delta] = lines[index];
			lines.truncate(oldLength + delta);
		}
		for (index in 0...replacement.length) lines[at + index] = replacement[index];
	}

	/** Converts a line/column position to a codepoint offset into `document`. Its paragraphs are this buffer's lines (both
		split at line feeds only), so the paragraph index gives the line's start without counting every code point before it,
		which walked the whole text on each keystroke near the end of a large document. */
	function codepointOffset(position:BufferPosition):Int {
		if (document.paragraphCount() == lines.length)
			return document.paragraphRangeAtIndex(position.line).start + codepointCountOf(lines[position.line].substring(0, position.column));
		var offset = 0;
		for (index in 0...position.line) offset += codepointCountOf(lines[index]) + 1;
		return offset + codepointCountOf(lines[position.line].substring(0, position.column));
	}

	/** The line/column of code point `offset` of `document`, from its paragraph index; null when the document has no such
		offset or its paragraph does not match a line here. Valid only for text the document and this buffer share. */
	function documentPosition(offset:Int):Null<BufferPosition> {
		if (offset < 0 || offset > document.codepointCount) return null;
		var line = document.paragraphIndexAtOffset(offset);
		if (line < 0 || line >= lines.length) return null;
		var local = offset - document.paragraphRangeAtIndex(line).start, value = lines[line], column = 0;
		while (local > 0 && column < value.length) {
			var code = value.charCodeAt(column);
			column += isHighSurrogate(code) && column + 1 < value.length && isLowSurrogate(value.charCodeAt(column + 1)) ? 2 : 1;
			local--;
		}
		return local == 0 ? sanitize(new BufferPosition(line, column)) : null;
	}

	/** The position `count` code points after `position` in this buffer's lines (a line break counts one). */
	function advanceCodepoints(position:BufferPosition, count:Int):BufferPosition {
		var line = position.line, column = position.column, remaining = count;
		while (remaining > 0) {
			var value = lines[line];
			if (column < value.length) {
				var code = value.charCodeAt(column);
				column += isHighSurrogate(code) && column + 1 < value.length && isLowSurrogate(value.charCodeAt(column + 1)) ? 2 : 1;
			} else if (line + 1 < lines.length) {
				line++;
				column = 0;
			} else break;
			remaining--;
		}
		return sanitize(new BufferPosition(line, column));
	}

	/** Converts a codepoint offset into `document` back to a line/column position. */
	function positionFromCodepointOffset(offset:Int):BufferPosition {
		var remaining = offset < 0 ? 0 : offset;
		for (lineIndex in 0...lines.length) {
			var value = lines[lineIndex];
			var count = 0, column = 0;
			// Stop at the requested offset rather than counting the entire
			// line first. Earlier complete lines still contribute their length.
			while (count < remaining && column < value.length) {
				var code = value.charCodeAt(column);
				column += isHighSurrogate(code) && column + 1 < value.length &&
					isLowSurrogate(value.charCodeAt(column + 1)) ? 2 : 1;
				count++;
			}
			if (count == remaining) return sanitize(new BufferPosition(lineIndex, column));
			remaining -= count + 1;
		}
		return endPosition();
	}

	static function codepointCountOf(value:String):Int {
		var count = 0, index = 0;
		while (index < value.length) {
			var code = value.charCodeAt(index);
			index += isHighSurrogate(code) && index + 1 < value.length && isLowSurrogate(value.charCodeAt(index + 1)) ? 2 : 1;
			count++;
		}
		return count;
	}

	function advance(start:BufferPosition, value:String):BufferPosition {
		// Counts the line feeds instead of splitting `value` (a 10 MB paste was split again just to count its lines).
		var breaks = 0, last = -1, index = value.indexOf("\n");
		while (index >= 0) {
			breaks++;
			last = index;
			index = value.indexOf("\n", index + 1);
		}
		return breaks == 0 ? new BufferPosition(start.line, start.column + value.length) :
			new BufferPosition(start.line + breaks, value.length - last - 1);
	}

	function sanitize(position:BufferPosition):BufferPosition {
		var line = position.line < 0 ? 0 : position.line >= lines.length ? lines.length - 1 : position.line,
			column = position.column < 0 ? 0 : position.column > lines[line].length ? lines[line].length : position.column;
		if (column > 0 && column < lines[line].length && isLowSurrogate(lines[line].charCodeAt(column))
			&& isHighSurrogate(lines[line].charCodeAt(column - 1))) column--;
		return new BufferPosition(line, column);
	}

	public function endPosition():BufferPosition
		return new BufferPosition(lines.length - 1, lines[lines.length - 1].length);

	static function splitLines(value:String):Array<String> {
		var result = value.split("\n");
		return result.length == 0 ? [""] : result;
	}

	static function isHighSurrogate(code:Int):Bool
		return code >= 0xD800 && code <= 0xDBFF;

	static function isLowSurrogate(code:Int):Bool
		return code >= 0xDC00 && code <= 0xDFFF;

	static function isWordCode(code:Int):Bool
		return code >= 48 && code <= 57 || code >= 65 && code <= 90 || code >= 97 && code <= 122 || code == 95 || code >= 128;
}

typedef BufferChangeListener = BufferChange -> Void;

private class PendingSelectionEdit {
	public final range:BufferRange;
	public var value:String;
	public final primary:Bool;
	public function new(range:BufferRange, value:String, primary:Bool) {
		this.range = range;
		this.value = value;
		this.primary = primary;
	}
}
