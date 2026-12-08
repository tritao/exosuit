package ui;

import editor.BufferPosition;
import editor.BufferSubscription;
import haxeon.ui.widgets.scroll.ScrollController;
import editor.BufferSelection;
import editor.Document;
import editor.EditorActions;
import search.SearchMatch;
import view.View;

/**
 * The `view.View` UIKit hands back from `WorkbenchHost.openDocument` for one
 * open tab. It shares its `BufferSelection` with the `EditorPane` that
 * actually renders and edits the document (see `ExosuitApp.editorPanel`), so
 * `command.EditorCommands`/`controller.*` operations that go through
 * `command.CommandContext.requireView()` (undo, redo, select-all, indent,
 * line operations, ...) mutate the same buffer state the widget displays.
 *
 * EditorPane imports this view's primary selection through TextField's
 * controlled-selection API. Keyboard and pointer movement in the widget
 * report back to the same model after text edits synchronize the buffer.
 * Additional normalized selections render through the widget; text insertion,
 * clipboard operations and deletion are delegated to the buffer as one undo unit.
 *
 * Clipboard actions share the application clipboard bridge across keyboard, menu,
 * and palette dispatch. Pointer input remains owned by TextField.
 */
class UiDocumentView extends View {
	static var lineClipboardText:Null<String>;
	public var clipboard:Null<haxeon.ui.core.ClipboardService>;
	public var onStateChanged:Void->Void = function() {};
	public var isActive:Void->Bool = function() return true;
	var disposed:Bool = false;
	static var nextId:Int = 1;
	/** Open views: a highlighter that validated lines in the background redraws the views of its document. */
	static final open:Array<UiDocumentView> = [];

	/** Runs the scope of every open view whose document uses one of `highlighters` (their colours changed). */
	public static function recolor(highlighters:Array<syntax.Highlighter>):Void
		for (view in open.copy()) if (highlighters.indexOf(view.document.highlighter) >= 0) view.invalidate();
	/** Stable identity for this view, independent of the shared document. */
	public final id:Int;
	public final document:Document;
	public final selection:BufferSelection;
	public var editSettings:config.Settings = new config.Settings();
	/** A comparison tab shares editor navigation while refusing every text mutation. */
	public var readOnly:Bool = false;
	public var diffDocument:Null<scm.ScmDiffDocument>;
	public var sideBySideDiff:Bool = false;
	public var sideBySideLabel:Null<String>;
	public var onDispose:Void->Void = function() {};
	public var deletionBoundary:Null<(BufferPosition, Int)->BufferPosition> = null;
	/** Preview is view-local and permanently clears on the first buffer edit. */
	public var preview:Bool = false;
	public final scrollController:ScrollController = new ScrollController();
	/**
		What this view's editor pane shows, as a tracked source: the pane's scope (`ExosuitApp.documentContent`) reads it,
		and a bump runs that scope again alone. Before each frame `ExosuitApp.submit` bumps it (through RootChangeDetector)
		when the scroll offset, a queued reveal or the search marks changed; the pane bumps it through `invalidate` for its
		own pointer and modifier state (the definition underline).
	**/
	public final presentation = new std.reactive.Signal<Int>(0);
	/**
		This view's caret, selection and text, as a tracked source: its pane's scope reads it, and so does the status bar's
		scope (`ExosuitApp.statusBar`) while this is the active view. Before each frame `ExosuitApp.submit` bumps it (through
		RootChangeDetector) when the caret, the selection or the text changed, which runs those scopes again alone.
	**/
	public final editing = new std.reactive.Signal<Int>(0);
	final bufferSubscription:BufferSubscription;
	final matches:Array<SearchMatch> = [];
	var searchRevision:Int = 0;
	public var cursorRevealRevision(default, null):Int = 0;
	var cursorRevealPending:Bool = false;
	var restoredScroll:Null<{x:Int, y:Int}>;
	/** Apply only after text and viewport metrics agree; initial layout may report empty content. */
	public function applyRestoredScroll():Bool {
		var target = restoredScroll;
		if (target == null) return false;
		restoredScroll = null;
		return scrollController.jumpTo(target.x, target.y);
	}

	override public function cursorChanged():Void {
		cursorRevealPending = true;
		cursorRevealRevision++;
	}

	public function consumeCursorReveal():Bool {
		var pending = cursorRevealPending;
		cursorRevealPending = false;
		return pending;
	}

	public function new(document:Document, selection:BufferSelection, ?settings:config.Settings) {
		super(document.title);
		id = nextId++;
		open.push(this);
		this.document = document;
		this.selection = selection;
		applyScrollSettings(settings == null ? new config.Settings() : settings);
		bufferSubscription = document.buffer.subscribe(function(change) {
			preview = false;
			this.selection.transform(document.buffer, change);
		});
	}

	/** Runs the pane's scope again. UI thread, outside a build (a handler, a callback, or `submit` before the build). */
	public function invalidate():Void
		presentation.value = presentation.value + 1;

	public function applyScrollSettings(settings:config.Settings):Void
		scrollController.configureAnimation(settings.scrollAnimationType == "smooth", settings.scrollAnimationDuration);

	override public function dispose():Void {
		if (disposed) return;
		disposed = true; open.remove(this); bufferSubscription.release(); scrollController.cancelAnimation(); onDispose();
	}

	override public function isDirty():Bool
		return !readOnly && document.dirty;

	override public function getDocument():Null<Document>
		return document;

	override public function getSelection():Null<BufferSelection>
		return selection;

	override public function selectAll():Void {
		selection.selectAll(document.buffer);
		// Bulk selection preserves the current viewport, including queued reveals.
		cursorRevealPending = false;
	}

	override public function undo():Void
		if (!readOnly) document.buffer.undo(selection);

	override public function redo():Void
		if (!readOnly) document.buffer.redo(selection);

	override public function backspace(tabWidth:Int = 0, indentSize:Int = 0):Void
		if (!readOnly) EditorActions.backspace(document.buffer, selection, tabWidth > 0 ? tabWidth : editSettings.tabWidth, deletionBoundary, indentSize > 0 ? indentSize : editSettings.indentSize);

	override public function deleteForward():Void
		if (!readOnly) document.buffer.deleteSelections(selection, false, deletionBoundary);

	override public function selectRange(from:BufferPosition, to:BufferPosition):Bool {
		selection.restore(document.buffer, to, from);
		return true;
	}

	override public function replaceRange(from:BufferPosition, to:BufferPosition, text:String):Bool
		return !readOnly && document.buffer.replaceRange(selection, from, to, text);

	override public function replaceAllText(text:String):Bool
		return !readOnly && document.buffer.replaceAllText(text, selection);

	override public function tab(tabWidth:Int, insertSpaces:Bool, indentSize:Int = 0):Bool
		return !readOnly && EditorActions.tab(document.buffer, selection, tabWidth, insertSpaces, indentSize);

	override public function indent(tabWidth:Int, insertSpaces:Bool, indentSize:Int = 0):Bool
		return !readOnly && EditorActions.indent(document.buffer, selection, tabWidth, insertSpaces, indentSize);

	override public function unindent(tabWidth:Int, indentSize:Int = 0):Bool
		return !readOnly && EditorActions.unindent(document.buffer, selection, tabWidth, indentSize);

	override public function insertNewline(tabWidth:Int = 0, insertSpaces:Bool = true, indentSize:Int = 0):Bool
		return !readOnly && EditorActions.insertNewline(document.buffer, selection, tabWidth > 0 ? tabWidth : editSettings.tabWidth,
			tabWidth > 0 ? insertSpaces : editSettings.insertSpaces, document.highlighter, indentSize > 0 ? indentSize : editSettings.indentSize, document.indentation.cache);

	override public function duplicateLines():Bool
		return !readOnly && EditorActions.duplicateLines(document.buffer, selection);

	override public function moveLines(direction:Int):Bool
		return !readOnly && EditorActions.moveLines(document.buffer, selection, direction);

	override public function deleteLines():Bool
		return !readOnly && EditorActions.deleteLines(document.buffer, selection);

	override public function joinLines():Bool
		return !readOnly && EditorActions.joinLines(document.buffer, selection);

	override public function toggleLineComment():Bool
		return !readOnly && EditorActions.toggleLineComment(document.buffer, selection, document.syntax);

	public function performEditorAction(action:TextEditorAction):Bool {
		if (readOnly) return switch action { case Copy: copy(); case _: false; };
		return switch action {
			case Copy: copy();
			case Cut: cut();
			case Paste: paste();
			case ClearSelection:
				if (selection.rangeCount() == 1 && !selection.hasSelection()) false;
				else { selection.collapse(document.buffer, selection.cursor); cursorRevealPending = false; onStateChanged(); true; }
			case InsertLineAbove: insertAdjacentLine(false);
			case InsertLineBelow: insertAdjacentLine(true);
		};
	}

	override public function copy():Bool {
		if (clipboard == null) return false;
		var payload = EditorActions.clipboardPayload(document.buffer, selection);
		clipboard.writeText(payload.text);
		lineClipboardText = payload.linewise ? payload.text : null;
		return true;
	}

	override public function cut():Bool {
		if (readOnly || clipboard == null) return false;
		var payload = EditorActions.clipboardPayload(document.buffer, selection);
		clipboard.writeText(payload.text);
		lineClipboardText = payload.linewise ? payload.text : null;
		if (EditorActions.cutClipboard(document.buffer, selection, payload.linewise)) { cursorChanged(); onStateChanged(); }
		return true;
	}

	override public function paste():Bool {
		if (readOnly || clipboard == null) return false;
		var revision = document.buffer.stateId, ranges = selection.snapshot().ranges;
		clipboard.readText(function(answer) {
			// Nothing pastes when the platform has no text for it, or refused.
			var text = switch answer {
				case Ok(text): text;
				case Err(_): return;
			};
			if (disposed || !isActive() || document.buffer.stateId != revision) return;
			var current = selection.allRanges();
			if (current.length != ranges.length) return;
			for (index in 0...ranges.length)
				if (!current[index].cursor.equals(ranges[index].cursor) || !current[index].anchor.equals(ranges[index].anchor)) return;
			if (text.length == 0) return;
			var linewise = text == lineClipboardText;
			for (range in current) if (!range.isCollapsed()) linewise = false;
			var value = text.indexOf("\r") < 0 ? text : StringTools.replace(StringTools.replace(text, "\r\n", "\n"), "\r", "\n");
			// The paste is split only to give each caret its own line; one caret never needs the 10 MB split.
			var lines = !linewise && selection.rangeCount() > 1 ? value.split("\n") : [value];
			var targetRanges = linewise ? [for (range in current) {
				var position = new BufferPosition(range.cursor.line, 0);
				new editor.BufferRange(position, position);
			}] : current;
			if (linewise) {
				var normalized = new BufferSelection();
				normalized.setRanges(document.buffer, targetRanges, 0, false);
				targetRanges = normalized.allRanges();
			}
			if (document.buffer.replaceSelectionRanges(selection, targetRanges,
				!linewise && selection.rangeCount() > 1 && lines.length == selection.rangeCount() ? lines : [value])) {
				cursorChanged(); onStateChanged();
			}
		});
		return true;
	}

	override public function insertAdjacentLine(below:Bool):Bool {
		if (readOnly) return false;
		var changed = EditorActions.insertAdjacentLine(document.buffer, selection, below);
		if (changed) { cursorChanged(); onStateChanged(); }
		return changed;
	}

	override public function selectNextOccurrence():Bool {
		var changed = EditorActions.selectNextOccurrence(document.buffer, selection);
		if (changed) { cursorChanged(); onStateChanged(); }
		return changed;
	}

	override public function textInput(text:String):Void {
		if (readOnly) return;
		if (selection.rangeCount() > 1) document.buffer.replaceSelections(selection, [text]);
		else document.buffer.insert(selection, text, text.indexOf("\n") < 0);
	}

	override public function cursorLine():Int
		return selection.cursor.line;

	override public function cursorColumn():Int
		return selection.cursor.column;

	override public function hasSelection():Bool
		return selection.hasSelection();

	override public function restoreCursor(line:Int, column:Int):Void
		selection.setCursor(document.buffer, new BufferPosition(line, column));

	override public function scrollX():Int return restoredScroll == null ? Std.int(scrollController.offsetX) : restoredScroll.x;
	override public function scrollY():Int return restoredScroll == null ? Std.int(scrollController.offsetY) : restoredScroll.y;
	override public function restoreScroll(x:Int, y:Int):Void {
		restoredScroll = {x: x, y: y};
		cursorRevealPending = false;
		scrollController.jumpTo(x, y);
	}

	override public function setSearchMatches(matches:Array<SearchMatch>):Void {
		searchRevision++;
		this.matches.truncate(0);
		for (match in matches) this.matches.push(match);
	}

	public function decorationSearchMatches():Array<SearchMatch> return matches.copy();
	public function searchDecorationRevision():Int return searchRevision;

	override public function searchMatchCount():Int
		return matches.length;
}
