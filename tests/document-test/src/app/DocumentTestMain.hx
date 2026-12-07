package app;

import editor.TextBuffer;
import editor.Document;
import editor.BufferPosition;
import editor.EditorCoordinates;
import language.SemanticTokenCodec;
import editor.BufferSelection;
import editor.BufferReplacement;
import editor.EditorActions;
import syntax.HighlightToken;
import syntax.BuiltinSyntax;
import syntax.SyntaxRegistry;
import search.DocumentSearch;
import search.SearchOptions;
import editor.ExternalState;
import sys.io.File;
import haxe.io.Bytes;
import sys.FileSystem;
import workspace.FileSystemService;
import workspace.EditorFileSystem;
import workspace.FileStamp;
import core.DocumentManager;
import testing.CountingFileSystem;

class FailingFileSystem implements EditorFileSystem {
	final delegate = new FileSystemService();
	public function new() {}
	public function normalize(path:String):String return delegate.normalize(path);
	public function exists(path:String):Bool return delegate.exists(path);
	public function isDirectory(path:String):Bool return delegate.isDirectory(path);
	public function entries(path:String):Array<String> return delegate.entries(path);
	public function join(parent:String, name:String):String return delegate.join(parent, name);
	public function read(path:String):String return delegate.read(path);
	public function stamp(path:String):Null<FileStamp> return delegate.stamp(path);
	public function writeAtomic(path:String, content:String):Bool return false;
	public function createFile(path:String):Bool return delegate.createFile(path);
	public function createFolder(path:String):Bool return delegate.createFolder(path);
	public function rename(path:String, destination:String):Bool return delegate.rename(path, destination);
	public function deleteFile(path:String):Bool return delegate.deleteFile(path);
}

class DocumentTestMain {
	static function require(condition:Bool, message:String):Void {
		if (!condition)
			throw message;
	}

	static function editingPolicy(syntaxes:SyntaxRegistry):Void {
		for (column in 0...9) {
			var prefix = StringTools.rpad("", " ", column), buffer = new TextBuffer(prefix + "code"), selection = new BufferSelection(new BufferPosition(0, column));
			var next = column + 4 - column % 4;
			require(EditorActions.tab(buffer, selection, 4, true) && buffer.text == StringTools.rpad("", " ", next) + "code"
				&& selection.cursor.column == next, "Tab did not advance to the next indentation stop");
			require(EditorActions.backspace(buffer, selection, 4) && selection.cursor.column == next - 4,
				"Backspace did not return to the preceding indentation stop");
			require(buffer.undo(selection) && selection.cursor.column == next && buffer.undo(selection) && buffer.text == prefix + "code"
				&& selection.cursor.column == column, "Tab/Backspace history lost the original caret");
		}
		var block = new TextBuffer("      a\n        b"), blockAt = new BufferSelection(new BufferPosition(1, 9), new BufferPosition(0, 0));
		require(EditorActions.tab(block, blockAt, 4, true) && block.text == "          a\n            b"
			&& EditorActions.unindent(block, blockAt, 4) && block.text == "      a\n        b",
			"block Tab/Shift+Tab lost relative indentation on uneven stops");
		var mid = new TextBuffer("abcDEF"), at = new BufferSelection(new BufferPosition(0, 3));
		require(EditorActions.tab(mid, at, 4, true) && mid.text == "abc DEF" && at.cursor.column == 4, "Tab indented a line instead of inserting at its caret");
		var mixed = new TextBuffer("\t  code"), mixedAt = new BufferSelection(new BufferPosition(0, 3));
		require(EditorActions.backspace(mixed, mixedAt, 4) && mixed.text == "\tcode" && mixedAt.cursor.column == 1, "mixed-indent Backspace removed a whole level at an uneven stop");
		mixed = new TextBuffer("\t  code"); mixedAt = new BufferSelection(new BufferPosition(0, 3));
		require(EditorActions.unindent(mixed, mixedAt, 4) && mixed.text == "\tcode", "mixed-indent Shift+Tab did not preserve the preceding tab stop");
		var tabs = new TextBuffer("ab"), tabsAt = new BufferSelection(new BufferPosition(0, 1));
		require(EditorActions.tab(tabs, tabsAt, 4, false) && tabs.text == "a\tb" && tabsAt.cursor.column == 2, "hard Tab ignored the insertion caret");
		for (cluster in ["á", "👩‍💻", "🇵🇹", "👍🏽"]) {
			var unicode = new TextBuffer(cluster + "x"), unicodeAt = new BufferSelection(new BufferPosition(0, cluster.length));
			require(EditorActions.backspace(unicode, unicodeAt, 4) && unicode.text == "x" && unicodeAt.cursor.column == 0, "Backspace split a Unicode grapheme");
			require(unicode.undo(unicodeAt) && unicode.text == cluster + "x", "Unicode deletion undo lost text");
			unicodeAt.setCursor(unicode, new BufferPosition(0, 0));
			require(unicode.deleteForward(unicodeAt) && unicode.text == "x", "Delete split a Unicode grapheme");
		}
		var many = new TextBuffer("  a\n      b"), manyAt = new BufferSelection(new BufferPosition(1, 6));
		manyAt.addRange(many, new BufferPosition(0, 2), new BufferPosition(0, 2));
		require(EditorActions.tab(many, manyAt, 4, true) && many.text == "    a\n        b" && manyAt.cursor.line == 1
			&& manyAt.cursor.column == 8 && manyAt.rangeCount() == 2, "multi-caret Tab lost document order or the primary caret");
		require(many.undo(manyAt) && many.text == "  a\n      b" && manyAt.cursor.line == 1, "multi-caret Tab was not atomic");
		require(EditorActions.insertNewline(many, manyAt) && many.text == "  \n  a\n      \n      b" && manyAt.cursor.line == 3
			&& manyAt.cursor.column == 6, "multi-caret Enter used the wrong indentation or primary caret");
		require(many.undo(manyAt) && many.text == "  a\n      b" && manyAt.rangeCount() == 2, "multi-caret Enter undo lost selections");
		for (column in 0...5) {
			var whitespace = new TextBuffer("    code"), caret = new BufferSelection(new BufferPosition(0, column));
			require(EditorActions.insertNewline(whitespace, caret) && caret.cursor.line == 1 && caret.cursor.column == column
				&& whitespace.text == StringTools.rpad("", " ", column) + "\n    code", "Enter inside indentation duplicated whitespace or misplaced the caret");
		}
		for (source in ["    {}", "    []", "    ()"]) {
			var doc = new Document("Main.hx", source, syntaxes), caret = new BufferSelection(new BufferPosition(0, 5));
			require(EditorActions.insertNewline(doc.buffer, caret, 4, true, doc.highlighter)
				&& doc.buffer.text == source.substring(0, 5) + "\n        \n    " + source.substring(5)
				&& caret.cursor.line == 1 && caret.cursor.column == 8, "Enter inside a bracket pair did not place the caret on an indented middle line");
			require(doc.buffer.undo(caret) && doc.buffer.text == source && caret.cursor.column == 5, "bracket-pair Enter was not one undo unit");
		}
		var pairs = new Document("Main.hx", "{}\n  {}", syntaxes), pairCarets = new BufferSelection(new BufferPosition(1, 3));
		pairCarets.addRange(pairs.buffer, new BufferPosition(0, 1), new BufferPosition(0, 1));
		require(EditorActions.insertNewline(pairs.buffer, pairCarets, 4, true, pairs.highlighter)
			&& pairs.buffer.text == "{\n    \n}\n  {\n      \n  }" && pairCarets.cursor.line == 4 && pairCarets.cursor.column == 6,
			"multi-caret bracket Enter lost interior caret offsets or primary selection");
		require(pairs.buffer.undo(pairCarets) && pairs.buffer.text == "{}\n  {}" && pairCarets.rangeCount() == 2, "multi-bracket Enter was not atomic");
		for (source in ["    // {", "    var text = \"{"]) {
			var doc = new Document("Main.hx", source, syntaxes), caret = new BufferSelection(doc.buffer.endPosition());
			require(EditorActions.insertNewline(doc.buffer, caret, 4, true, doc.highlighter) && doc.buffer.text == source + "\n    "
				&& caret.cursor.column == 4, "Enter treated a string or comment bracket as code");
		}
		var joined = new TextBuffer("a\nb"), joinedAt = new BufferSelection(new BufferPosition(1, 0));
		require(EditorActions.backspace(joined, joinedAt, 4) && joined.text == "ab" && joinedAt.cursor.column == 1, "column-zero Backspace did not join lines");
		joinedAt.setCursor(joined, new BufferPosition(0, 0));
		require(!EditorActions.backspace(joined, joinedAt, 4), "Backspace at document start changed text");
	}

	/** The once-a-second external check reads a file only when its stamp changed, or when the stamp cannot vouch for
		what was read because the file was still changing then. */
	static function externalChecksReadOnlyChangedFiles(path:String, syntaxes:SyntaxRegistry):Void {
		File.saveContent(path, "one\n");
		Sys.sleep(2.1); // settles the file, so its stamp vouches for what is read next
		var files = new CountingFileSystem(), document = Document.open(path, syntaxes, files);
		require(document.checkExternal() == ExternalState.Current && document.checkExternal() == ExternalState.Current && files.reads == 1,
			"an unchanged file was read again");
		File.saveContent(path, "two\n");
		require(document.checkExternal() == ExternalState.Current && document.buffer.text == "two\n" && files.reads == 2,
			"an external edit was missed");
		// Read in the second it was written: the same-size rewrite below may leave the stamp as it was.
		File.saveContent(path, "TWO\n");
		require(document.checkExternal() == ExternalState.Current && document.buffer.text == "TWO\n" && files.reads == 3,
			"a same-second, same-size rewrite was missed");
		var selection = new BufferSelection();
		document.insert(selection, "saved ");
		require(document.save() && document.checkExternal() == ExternalState.Current && files.reads == 5,
			"a saved file was not read once to vouch for its stamp");
		FileSystem.deleteFile(path);
	}

	/** M19 Phase 8: the same file open in two windows. Each window has its own Document on the path. A save in one is an
		external change for the other: a clean copy reloads, a dirty copy refuses to save over it until forced, and the
		first window then sees the second's forced save the same way. */
	static function sameFileInTwoWindows(path:String, syntaxes:SyntaxRegistry):Void {
		File.saveContent(path, "base
");
		Sys.sleep(2.1);
		var a = Document.open(path, syntaxes), b = Document.open(path, syntaxes), aSelection = new BufferSelection(), bSelection = new BufferSelection();
		a.insert(aSelection, "A ");
		require(a.save() && File.getContent(path) == "A base
", "window A could not save");
		var seen = b.checkExternal();
		require(seen == ExternalState.Current && b.buffer.text == "A base
" && !b.dirty,
			"window B did not reload A's save: " + Std.string(seen) + " " + haxe.Json.stringify(b.buffer.text) + " dirty=" + b.dirty);
		b.insert(bSelection, "B ");
		a.insert(aSelection, "again ");
		require(a.save() && File.getContent(path) == "A again base
", "window A's second save failed");
		require(b.checkExternal() == ExternalState.Changed && b.dirty, "window B, dirty, did not see A's save as a conflict");
		require(!b.save() && File.getContent(path) == "A again base
", "window B overwrote A's save without being asked");
		require(b.buffer.text == "B A base
" && b.dirty, "a refused save changed window B's buffer");
		require(b.save(true) && File.getContent(path) == "B A base
", "window B's explicit overwrite failed");
		require(b.checkExternal() == ExternalState.Current && !b.dirty, "window B stayed in conflict after its own save");
		a.insert(aSelection, "late ");
		require(a.checkExternal() == ExternalState.Changed && !a.save() && File.getContent(path) == "B A base
",
			"window A, dirty, overwrote B's save without being asked");
		FileSystem.deleteFile(path);
	}

	/** A file opened in the background is read on another thread and delivered by poll: one load and one document
		however many ask, a document already open at once, and a failure as an error. */
	static function backgroundOpens(path:String, syntaxes:SyntaxRegistry):Void {
		var text = new StringBuf();
		for (line in 0...20000) text.add("background line " + line + " é🙂\r\n");
		File.saveContent(path, "\u{FEFF}" + text.toString());
		var manager = new DocumentManager(syntaxes);
		var first:Null<Document> = null, second:Null<Document> = null, firstError:Null<Dynamic> = null;
		manager.openInBackground(path, (document, error) -> { first = document; firstError = error; });
		manager.openInBackground(path, (document, _) -> second = document);
		require(first == null && manager.loadingInBackground(), "a background open finished before poll delivered it");
		var deadline = Sys.time() + 20;
		while (first == null && firstError == null && Sys.time() < deadline) {
			manager.poll();
			Sys.sleep(0.005);
		}
		var opened = first;
		if (opened == null) throw "a background open was not delivered: " + Std.string(firstError);
		require(second == opened && manager.documents.length == 1 && !manager.loadingInBackground(),
			"two background opens of one file did not share its load and document");
		require(opened.buffer.lineCount() == 20001 && opened.buffer.line(19999) == "background line 19999 é🙂"
			&& opened.newlineLabel() == "CRLF" && opened.encodingLabel() == "UTF-8 with BOM" && !opened.dirty,
			"a background open lost the file's text, line endings or byte-order mark");
		var again:Null<Document> = null;
		manager.openInBackground(path, (document, _) -> again = document);
		require(again == opened, "a document already open was not passed at once");
		var missing:Null<Dynamic> = null, delivered = false;
		manager.openInBackground(path + ".missing", (document, error) -> { delivered = true; missing = error; });
		deadline = Sys.time() + 20;
		while (!delivered && Sys.time() < deadline) {
			manager.poll();
			Sys.sleep(0.005);
		}
		require(delivered && missing != null && manager.documents.length == 1, "a background open of a missing file did not fail");
		FileSystem.deleteFile(path);
	}

	static function main():Int {
		var syntaxes = new SyntaxRegistry();
		BuiltinSyntax.install(syntaxes);
		for (pair in [["haxeon", "Haxe"], ["haxe", "Haxe"], ["hx", "Haxe"], ["c", "C"], ["c++", "C++"],
			["cpp", "C++"], ["rust", "Rust"], ["rs", "Rust"], ["javascript", "JavaScript"], ["js", "JavaScript"],
			["typescript", "TypeScript"], ["ts", "TypeScript"], ["python", "Python"], ["py", "Python"]])
			require(syntaxes.findFence(pair[0]).name == pair[1], "fence language selection failed: " + pair[0]);
		require(syntaxes.findFence("HAXEON").name == "Haxe" && syntaxes.findFence("../file.hx") == syntaxes.plainText
			&& syntaxes.findFence("unknown") == syntaxes.plainText, "unsafe or unknown fence hint selected a syntax");
		var haxeOverride = new syntax.SyntaxDefinition("Plugin Haxe", [".hx"], true);
		syntaxes.add(haxeOverride, "haxe-override");
		require(syntaxes.find("snippet.hx") == haxeOverride && syntaxes.findFence("hx") == haxeOverride
			&& syntaxes.findFence("haxe") == haxeOverride && syntaxes.findFence("haxeon") == haxeOverride,
			"fence aliases ignored the newer extension syntax");
		syntaxes.removeOwner("haxe-override");
		require(syntaxes.findFence("haxeon").name == "Haxe" && syntaxes.findFence("hx").name == "Haxe",
			"removing override did not restore built-in alias resolution");
		var custom = new syntax.SyntaxDefinition("Custom", [".demo"], true);
		syntaxes.add(custom, "plugin-definition"); syntaxes.addFenceAlias("custom-alias", custom, "plugin-alias");
		syntaxes.addFenceExtensionAlias("demo-alias", "demo", "extension-alias");
		require(syntaxes.findFence("custom-alias") == custom && syntaxes.findFence("demo") == custom, "plugin fence selection failed");
		syntaxes.removeOwner("plugin-definition");
		require(syntaxes.findFence("custom-alias") == syntaxes.plainText && syntaxes.findFence("demo-alias") == syntaxes.plainText,
			"removed definition retained fence alias");
		var replacement = new syntax.SyntaxDefinition("Replacement", [".demo"], true);
		syntaxes.add(replacement, "replacement"); syntaxes.addFenceAlias("custom-alias", replacement, "replacement");
		syntaxes.removeOwner("plugin-alias");
		require(syntaxes.findFence("custom-alias") == replacement && syntaxes.findFence("demo-alias") == replacement,
			"removing stale alias owner removed a replacement");
		syntaxes.removeOwner("extension-alias");
		require(syntaxes.findFence("demo-alias") == syntaxes.plainText, "removed extension alias owner retained alias");
		syntaxes.removeOwner("replacement");
		editingPolicy(syntaxes);
		IndentationTests.run(syntaxes);
		require(syntaxes.find("script", "#!/usr/bin/env lua\n").name == "Lua" && syntaxes.find("data.json").name == "JSON"
			&& syntaxes.find("README.md").name == "Markdown" && syntaxes.find("main.c").name == "C"
			&& syntaxes.find("main.cpp").name == "C++" && syntaxes.find("build.sh").name == "Shell", "built-in syntax selection failed");
		var buffer = new TextBuffer("alpha\nbeta"), selection = new BufferSelection();
		var observedChanges = 0, secondObservedChanges = 0;
		var releaseFirst = buffer.subscribe(change -> {
			observedChanges++;
		});
		var releaseSecond = buffer.subscribe(change -> {
			secondObservedChanges++;
		});
		require(buffer.lineCount() == 2 && buffer.line(1) == "beta", "line indexing failed");
		selection.setCursor(buffer, new BufferPosition(0, 5));
		buffer.insert(selection, "!");
		require(observedChanges == 1 && secondObservedChanges == 1, "buffer change subscriptions did not fan out");
		releaseFirst.release();
		require(buffer.text == "alpha!\nbeta" && selection.cursor.equals(new BufferPosition(0, 6)), "insertion failed");
		selection.move(buffer, -5, true);
		require(selection.selectedText(buffer) == "lpha!", "selection failed");
		buffer.insert(selection, "L");
		require(buffer.text == "aL\nbeta" && !selection.hasSelection(), "selection replacement failed");
		buffer.deleteBackward(selection);
		require(buffer.text == "a\nbeta", "backspace failed");
		buffer.deleteForward(selection);
		require(observedChanges == 1 && secondObservedChanges == 4, "released buffer subscription was still invoked");
		require(buffer.text == "abeta", "forward delete failed");
		require(buffer.undo(selection) && buffer.text == "a\nbeta", "undo delete failed");
		require(buffer.undo(selection) && buffer.text == "aL\nbeta", "undo backspace failed");
		require(buffer.redo(selection) && buffer.text == "a\nbeta", "redo failed");
		selection.selectAll(buffer);
		buffer.insert(selection, "replacement");
		require(buffer.text == "replacement" && selection.cursor.equals(new BufferPosition(0, 11)), "select-all replacement failed");
		var vertical = new TextBuffer("abcdef\nxy\n123456"), verticalSelection = new BufferSelection();
		verticalSelection.setCursor(vertical, vertical.positionAt(0, 5));
		verticalSelection.moveVertical(vertical, 1);
		require(verticalSelection.cursor.equals(new BufferPosition(1, 2)), "vertical movement did not clamp to short line");
		verticalSelection.moveVertical(vertical, 1);
		require(verticalSelection.cursor.equals(new BufferPosition(2, 5)), "vertical movement did not preserve preferred column");
		verticalSelection.moveVertical(vertical, -1, true);
		require(verticalSelection.hasSelection() && verticalSelection.cursor.column == 2, "vertical selection failed");
		var multiline = new TextBuffer("one\ntwo\nthree"), multilineSelection = new BufferSelection(), cleanState = multiline.stateId;
		multilineSelection.setCursor(multiline, new BufferPosition(0, 2));
		multiline.insert(multilineSelection, "X\nY");
		require(multiline.lineCount() == 4 && multiline.line(0) == "onX" && multiline.line(1) == "Ye", "line splice insertion failed");
		require(multiline.undo(multilineSelection) && multiline.text == "one\ntwo\nthree" && multiline.stateId == cleanState, "range undo failed");
		require(multiline.redo(multilineSelection) && multiline.text == "onX\nYe\ntwo\nthree", "range redo failed");
		var unicode = new TextBuffer("A😀B"), unicodeSelection = new BufferSelection();
		require(unicode.positionAt(0, 2).column == 1 && unicode.positionFromOffset(2).column == 1,
			"position conversion accepted the middle of a surrogate pair");
		unicodeSelection.setCursor(unicode, new BufferPosition(0, 1));
		unicodeSelection.move(unicode, 1);
		require(unicodeSelection.cursor.column == 3, "cursor split a surrogate pair");
		unicode.deleteBackward(unicodeSelection);
		require(unicode.text == "AB" && unicodeSelection.cursor.column == 1, "backspace split a surrogate pair");
		// Astral code points: buffer and LSP columns count UTF-16 code units (an emoji is two), the shared document code
		// points. Exosuit converts between them itself (Utf16Columns); the editor package offers code points only.
		var astral = new Document("astral.txt", "a😀b\n😀😀c\n", syntaxes);
		require(EditorCoordinates.codepoint(astral, new BufferPosition(0, 3)) == 2
			&& EditorCoordinates.codepoint(astral, new BufferPosition(1, 4)) == 6
			&& EditorCoordinates.codepoint(astral, new BufferPosition(1, 5)) == 7
			&& EditorCoordinates.codepoint(astral, new BufferPosition(0, 2)) == 1, "UTF-16 column to code point failed on astral text");
		require(EditorCoordinates.position(astral, 2).equals(new BufferPosition(0, 3))
			&& EditorCoordinates.position(astral, 6).equals(new BufferPosition(1, 4))
			&& EditorCoordinates.position(astral, 8).equals(new BufferPosition(2, 0)), "code point to UTF-16 column failed on astral text");
		for (offset in 0...astral.buffer.document.codepointCount + 1)
			require(EditorCoordinates.codepoint(astral, EditorCoordinates.position(astral, offset)) == offset,
				"astral code point did not round-trip through a UTF-16 position");
		require(astral.buffer.graphemeOffset(new BufferPosition(0, 1), 1).equals(new BufferPosition(0, 3))
			&& astral.buffer.graphemeOffset(new BufferPosition(0, 3), -1).equals(new BufferPosition(0, 1)),
			"grapheme step split an astral code point");
		var astralTokens = SemanticTokenCodec.decode(astral, [0, 3, 1, 0, 0, 1, 2, 2, 0, 0], ["function"], []);
		require(astralTokens != null && astralTokens.length == 2 && astralTokens[0].start == 2 && astralTokens[0].end == 3
			&& astralTokens[1].start == 5 && astralTokens[1].end == 6, "LSP semantic tokens after an emoji landed on the wrong code points");
		require(SemanticTokenCodec.decode(astral, [1, 1, 1, 0, 0], ["function"], []) == null
			&& SemanticTokenCodec.decode(astral, [1, 0, 1, 0, 0], ["function"], []) == null,
			"an LSP semantic token splitting a surrogate pair was accepted");
		var combining = new TextBuffer("é"), combiningSelection = new BufferSelection();
		combiningSelection.setCursor(combining, new BufferPosition(0, 2));
		combiningSelection.move(combining, -1);
		require(combiningSelection.cursor.column == 1, "combining-mark scalar boundary policy changed");
		var navigation = new TextBuffer("one  two\nthree"), navigationSelection = new BufferSelection(new BufferPosition(0, 8));
		navigationSelection.moveWord(navigation, -1);
		require(navigationSelection.cursor.column == 5, "previous-word navigation failed");
		navigationSelection.moveWord(navigation, -1, true);
		require(navigationSelection.start().column == 0 && navigationSelection.end().column == 5, "word selection failed");
		navigationSelection.move(navigation, 1);
		require(!navigationSelection.hasSelection() && navigationSelection.cursor.column == 5,
			"right movement did not collapse selection to its end");
		navigationSelection.moveDocumentEnd(navigation);
		require(navigationSelection.cursor.line == 1 && navigationSelection.cursor.column == 5, "document-end navigation failed");
		navigationSelection.moveDocumentStart(navigation, true);
		require(navigationSelection.start().equals(new BufferPosition(0, 0)) && navigationSelection.end().equals(new BufferPosition(1, 5)),
			"document selection failed");
		var typing = new TextBuffer(), typingSelection = new BufferSelection();
		typing.insert(typingSelection, "a", true);
		typing.insert(typingSelection, "b", true);
		typing.insert(typingSelection, "c", true);
		require(typing.undo(typingSelection) && typing.text == "", "adjacent typing was not grouped into one undo");
		require(typing.redo(typingSelection) && typing.text == "abc", "typing-group redo failed");
		typing.undo(typingSelection);
		typing.insert(typingSelection, "x", true);
		require(!typing.redo(typingSelection), "new edit did not invalidate redo history");
		typing.insert(typingSelection, "y", true);
		typingSelection.move(typing, -1);
		typingSelection.move(typing, 1);
		typing.insert(typingSelection, "z", true);
		require(typing.undo(typingSelection) && typing.text == "xy", "cursor movement did not end the typing group");
		var transactional = new TextBuffer("abcdef"), transactionSelection = new BufferSelection(new BufferPosition(0, 3));
		require(transactional.applyReplacements(transactionSelection, [
			new BufferReplacement(new BufferPosition(0, 4), new BufferPosition(0, 5), "Y"),
			new BufferReplacement(new BufferPosition(0, 1), new BufferPosition(0, 2), "X")
		]) && transactional.text == "aXcdYf", "multi-replacement transaction failed");
		require(transactional.undo(transactionSelection) && transactional.text == "abcdef"
			&& transactionSelection.cursor.column == 3, "transaction undo did not restore text and initiating selection");
		require(transactional.redo(transactionSelection) && transactional.text == "aXcdYf", "transaction redo failed");
		var normalized = new BufferSelection();
		normalized.setRanges(transactional, [
			new editor.BufferRange(new BufferPosition(0, 0), new BufferPosition(0, 3)),
			new editor.BufferRange(new BufferPosition(0, 2), new BufferPosition(0, 5)),
			new editor.BufferRange(new BufferPosition(0, 6), new BufferPosition(0, 6))
		], 0);
		require(normalized.rangeCount() == 2 && normalized.cursor.column == 0 && normalized.anchor.column == 5,
			"overlapping reversed selections did not merge around a stable primary");
		var transactionState = transactional.stateId;
		require(!transactional.applyReplacements(transactionSelection, [
			new BufferReplacement(new BufferPosition(0, 1), new BufferPosition(0, 4), "bad"),
			new BufferReplacement(new BufferPosition(0, 3), new BufferPosition(0, 5), "overlap")
		]) && transactional.text == "aXcdYf" && transactional.stateId == transactionState,
			"overlapping transaction was partially applied");
		for (text in ["value", ""]) for (spaces in [true, false]) {
			var atStart = new TextBuffer(text), atStartSelection = new BufferSelection(), unit = spaces ? "  " : "\t";
			require(EditorActions.indent(atStart, atStartSelection, 2, spaces) && atStart.text == unit + text
				&& atStartSelection.cursor.column == unit.length && !atStartSelection.hasSelection(),
				"indent at column zero left the caret before the indentation");
			require(EditorActions.indent(atStart, atStartSelection, 2, spaces) && atStart.text == unit + unit + text
				&& atStartSelection.cursor.column == unit.length * 2, "repeated indent did not advance the caret");
			require(atStart.undo(atStartSelection) && atStartSelection.cursor.column == unit.length,
				"indent undo did not restore the caret");
			require(atStart.undo(atStartSelection) && atStart.text == text && atStartSelection.cursor.column == 0,
				"column-zero indent undo did not restore the original text and caret");
			require(atStart.redo(atStartSelection) && atStartSelection.cursor.column == unit.length,
				"column-zero indent redo did not restore the advanced caret");
		}
		var coding = new TextBuffer("one\n  two\nthree"), codingSelection = new BufferSelection();
		codingSelection.restore(coding, new BufferPosition(2, 5), new BufferPosition(0, 0));
		require(EditorActions.indent(coding, codingSelection, 2, true) && coding.text == "  one\n    two\n  three"
			&& codingSelection.cursor.line == 2 && codingSelection.cursor.column == 7 && codingSelection.anchor.column == 0,
			"selection indent lost content or reversed selection direction");
		require(coding.undo(codingSelection) && coding.text == "one\n  two\nthree" && codingSelection.cursor.column == 5,
			"selection indent was not one undo transaction");
		var trailing = new TextBuffer("a\n\nc\n"), trailingSelection = new BufferSelection();
		trailingSelection.restore(trailing, new BufferPosition(3, 0), new BufferPosition(0, 1));
		require(EditorActions.indent(trailing, trailingSelection, 2, true) && trailing.text == "  a\n  \n  c\n",
			"partial multiline indent changed the excluded trailing line or skipped a blank line");
		require(trailing.undo(trailingSelection) && trailing.text == "a\n\nc\n", "trailing-newline indent was not one undo transaction");
		codingSelection.restore(coding, new BufferPosition(2, 5), new BufferPosition(0, 0));
		require(EditorActions.unindent(coding, codingSelection, 2) && coding.text == "one\ntwo\nthree", "mixed unindent failed");
		var autoindent = new TextBuffer("  value"), autoindentSelection = new BufferSelection(autoindent.endPosition());
		require(EditorActions.insertNewline(autoindent, autoindentSelection) && autoindent.text == "  value\n  ", "autoindent failed");
		var lines = new TextBuffer("a\nb\nc"), lineSelection = new BufferSelection(new BufferPosition(1, 1));
		require(EditorActions.duplicateLines(lines, lineSelection) && lines.text == "a\nb\nb\nc" && lineSelection.cursor.line == 2,
			"line duplication failed");
		require(lines.undo(lineSelection) && lines.text == "a\nb\nc", "line duplication was not one undo transaction");
		require(EditorActions.moveLines(lines, lineSelection, -1) && lines.text == "b\na\nc" && lineSelection.cursor.line == 0,
			"move line up failed");
		lines.undo(lineSelection);
		require(EditorActions.moveLines(lines, lineSelection, 1) && lines.text == "a\nc\nb" && lineSelection.cursor.line == 2,
			"move line down failed");
		lines.undo(lineSelection);
		lineSelection.restore(lines, new BufferPosition(0, 0), new BufferPosition(2, 1));
		require(EditorActions.joinLines(lines, lineSelection) && lines.text == "a b c", "join lines failed");
		require(lines.undo(lineSelection) && lines.text == "a\nb\nc", "join lines was not one undo transaction");
		lineSelection.restore(lines, new BufferPosition(1, 1), new BufferPosition(1, 1));
		require(EditorActions.deleteLines(lines, lineSelection) && lines.text == "a\nc", "delete line failed");
		var commented = new TextBuffer("  value\nnext"), commentSelection = new BufferSelection(new BufferPosition(1, 4), new BufferPosition(0, 0)),
			haxeSyntax = syntaxes.find("Main.hx");
		require(EditorActions.toggleLineComment(commented, commentSelection, haxeSyntax)
			&& commented.text == "  // value\n// next", "line comment insertion failed");
		require(EditorActions.toggleLineComment(commented, commentSelection, haxeSyntax)
			&& commented.text == "  value\nnext", "line comment removal failed");
		var multiCoding = new TextBuffer("a\nb\nc"), multiCodingSelection = new BufferSelection(new BufferPosition(0, 1));
		multiCodingSelection.addRange(multiCoding, new BufferPosition(2, 1), new BufferPosition(2, 1));
		require(EditorActions.indent(multiCoding, multiCodingSelection, 2, true) && multiCoding.text == "  a\nb\n  c"
			&& multiCodingSelection.rangeCount() == 2, "multi-selection indentation failed");
		multiCoding.undo(multiCodingSelection);
		require(multiCoding.text == "a\nb\nc" && multiCodingSelection.rangeCount() == 2,
			"multi-selection indentation undo lost ranges");
		require(EditorActions.duplicateLines(multiCoding, multiCodingSelection) && multiCoding.text == "a\na\nb\nc\nc"
			&& multiCodingSelection.rangeCount() == 2, "multi-selection line duplication failed");
		multiCoding.undo(multiCodingSelection);
		require(EditorActions.deleteLines(multiCoding, multiCodingSelection) && multiCoding.text == "b",
			"multi-selection line deletion failed");
		require(multiCoding.undo(multiCodingSelection) && multiCoding.text == "a\nb\nc" && multiCodingSelection.rangeCount() == 2,
			"multi-selection line deletion undo failed");
		var wordDeletes = new TextBuffer("hello world"), wordSelections = new BufferSelection(new BufferPosition(0, 8));
		wordSelections.addRange(wordDeletes, new BufferPosition(0, 11), new BufferPosition(0, 11));
		require(wordDeletes.deleteSelections(wordSelections, true, function(position, direction) {
			var cursor = new BufferSelection(position);
			cursor.moveWord(wordDeletes, direction);
			return cursor.cursor;
		}) && wordDeletes.text == "hello ", "overlapping word deletion ranges were not merged");
		require(wordDeletes.undo(wordSelections) && wordDeletes.text == "hello world" && wordSelections.rangeCount() == 2,
			"word deletion undo did not restore text and original carets");
		require(wordDeletes.redo(wordSelections) && wordDeletes.text == "hello ", "word deletion redo failed");
		// --- editor.TextBuffer <-> haxeon.editor.TextDocument bridge ---
		// A TextField with a document: mutates the shared TextDocument itself (see
		// TextEditorState.applyTransaction) and hands the resulting
		// TextEditTransaction to TextBuffer.applyEditTransaction, whose replay
		// (applyDocumentEdit; only the widget can make a transaction) must fold
		// it into this buffer's own undo history without re-mirroring back
		// into the document it was already applied to.
		var bridged = new TextBuffer("hello world"), bridgedSelection = new BufferSelection();
		require(bridged.document.text == "hello world", "TextDocument was not seeded with the buffer's initial text");
		bridged.document.replace(6, 11, "haxeon"); // simulates the widget's own in-place edit
		require(bridged.applyDocumentEdit(bridgedSelection, 6, 11, "haxeon") && bridged.text == "hello haxeon"
			&& bridged.document.text == "hello haxeon", "widget-originated edit did not mirror into the buffer");
		require(bridgedSelection.cursor.equals(new BufferPosition(0, 12)),
			"widget-originated edit did not move the buffer selection to the replacement end");
		require(bridged.undo(bridgedSelection) && bridged.text == "hello world" && bridged.document.text == "hello world",
			"undoing a widget-originated edit did not restore the shared document");
		require(bridged.redo(bridgedSelection) && bridged.text == "hello haxeon" && bridged.document.text == "hello haxeon",
			"redoing a widget-originated edit did not restore the shared document");
		// A buffer-originated edit right after a widget-originated one must
		// still mirror forward (mirroring must be re-enabled afterward).
		bridgedSelection.setCursor(bridged, bridged.endPosition());
		bridged.insert(bridgedSelection, "!");
		require(bridged.text == "hello haxeon!" && bridged.document.text == "hello haxeon!",
			"a buffer-originated edit stopped mirroring into the document after a prior widget-originated edit");
		var bridgedChanges = 0, bridgedRelease = bridged.subscribe(change -> bridgedChanges++);
		bridged.document.replace(0, 0, "so ");
		require(bridged.applyDocumentEdit(bridgedSelection, 0, 0, "so ") && bridgedChanges == 1,
			"widget-originated edit did not notify buffer subscribers exactly once");
		bridgedRelease.release();
		require(bridged.undo(bridgedSelection) && bridged.text == "hello haxeon!" && bridged.document.text == "hello haxeon!",
			"undo did not roll back a widget-originated prefix edit in both the buffer and the document");
		// Unicode: a codepoint-offset transaction from the widget must land
		// on the correct line/column even across a surrogate pair.
		var unicodeBridge = new TextBuffer("A😀B"), unicodeBridgeSelection = new BufferSelection();
		unicodeBridge.document.replace(1, 2, "X");
		require(unicodeBridge.applyDocumentEdit(unicodeBridgeSelection, 1, 2, "X") && unicodeBridge.text == "AXB"
			&& unicodeBridge.document.text == "AXB", "widget-originated edit mishandled a surrogate pair codepoint offset");
		// Replay at every boundary across complete lines and surrogate pairs,
		// including line ends and the document end, then round-trip history.
		var replaySource = "A😀B\n\nC😀D";
		var replayCount = new TextBuffer(replaySource).document.codepointCount;
		for (offset in 0...replayCount + 1) {
			var replay = new TextBuffer(replaySource), replaySelection = new BufferSelection();
			var expected = replay.document.sliceCodepoints(0, offset) + "X" +
				replay.document.sliceCodepoints(offset, replayCount);
			replay.document.replace(offset, offset, "X");
			require(replay.applyDocumentEdit(replaySelection, offset, offset, "X") &&
				replay.text == expected && replay.document.text == expected,
				"widget replay at multiline Unicode boundary failed");
			require(replay.undo(replaySelection) && replay.text == replaySource && replay.document.text == replaySource,
				"multiline Unicode replay undo failed");
			require(replay.redo(replaySelection) && replay.text == expected && replay.document.text == expected,
				"multiline Unicode replay redo failed");
		}
		// Document-level: a widget-originated edit must flip dirty state and
		// undo must clear it again, exactly as a buffer-originated edit does.
		var nestedBridge = new TextBuffer("before");
		var nestedSelection = new BufferSelection();
		var nestedEdited = false;
		nestedBridge.subscribe(change -> {
			if (!nestedEdited) {
				nestedEdited = true;
				nestedBridge.replaceRange(nestedSelection, nestedBridge.endPosition(), nestedBridge.endPosition(), " // plugin");
			}
		});
		nestedBridge.document.replace(0, 6, "typed");
		nestedBridge.applyDocumentEdit(nestedSelection, 0, 6, "typed");
		require(nestedBridge.text == "typed // plugin" && nestedBridge.document.text == nestedBridge.text,
			"nested subscriber edit during widget replay did not update the shared document");
		var bridgedDocument = new Document("unused", "saved text", syntaxes), bridgedDocumentSelection = new BufferSelection();
		require(!bridgedDocument.dirty, "freshly constructed document was dirty before any edit");
		bridgedDocument.buffer.document.replace(0, 5, "typed");
		require(bridgedDocument.buffer.applyDocumentEdit(bridgedDocumentSelection, 0, 5, "typed")
			&& bridgedDocument.dirty && bridgedDocument.buffer.text == "typed text", "widget-originated edit did not dirty the owning document");
		bridgedDocument.undo(bridgedDocumentSelection);
		require(!bridgedDocument.dirty && bridgedDocument.buffer.text == "saved text" && bridgedDocument.buffer.document.text == "saved text",
			"undoing a widget-originated edit did not clear document dirty state");
		var document = new Document("unused", "clean", syntaxes), documentSelection = new BufferSelection();
		document.insert(documentSelection, " edit");
		require(document.dirty && document.buffer.text == " editclean", "document dirty state failed");
		document.undo(documentSelection);
		require(!document.dirty && document.buffer.text == "clean", "undo did not restore document savepoint");
		var searched = new Document("search.txt", "Alpha alpha alphabet\n😀 alpha", syntaxes), searchedSelection = new BufferSelection(),
			options = new SearchOptions();
		var matches = DocumentSearch.find(searched, "alpha", options);
		require(matches.length == 4 && matches[3].line == 1 && matches[3].column == 3, "case-insensitive Unicode search positions failed");
		options.caseSensitive = true;
		require(DocumentSearch.find(searched, "Alpha", options).length == 1, "case-sensitive search failed");
		options.caseSensitive = false;
		options.wholeWord = true;
		require(DocumentSearch.find(searched, "alpha", options).length == 3, "whole-word search failed");
		// Matches on later lines, several on one line, CRLF line ends, and a text with none.
		var lined = DocumentSearch.findText("lines.txt", "none here\r\nx Alpha y alpha\r\n\r\nalpha", "alpha", options);
		require(lined.length == 3 && lined[0].line == 1 && lined[0].column == 2 && lined[1].line == 1 && lined[1].column == 10
			&& lined[1].preview == "x Alpha y alpha" && lined[2].line == 3 && lined[2].column == 0 && lined[0].matchedText == "Alpha",
			"whole-text literal search positions failed");
		require(DocumentSearch.findText("none.txt", "beta\ngamma", "alpha", options).length == 0, "a text without the query matched");
		// The workspace search's byte prefilter: it may let a file through, never drop one with a match.
		var bytes = haxe.io.Bytes.ofString("x ALPHA y\n😀 Kelvin K");
		require(new search.SearchPattern("alpha", options).mayMatch(bytes, bytes.length), "prefilter dropped a case-folded match");
		var plain = haxe.io.Bytes.ofString("x ALPHA y
😀 alphabet");
		require(!new search.SearchPattern("beta", options).mayMatch(plain, plain.length), "prefilter passed a file without the query");
		require(new search.SearchPattern("beta", options).mayMatch(bytes, bytes.length), "prefilter dropped a file with the Kelvin sign");
		require(new search.SearchPattern("kelvin k", options).mayMatch(bytes, bytes.length), "prefilter dropped a Kelvin-sign match");
		require(DocumentSearch.findText("k.txt", "Kelvin K", "kelvin k", options).length == 1, "Kelvin sign did not fold to k");
		var fileBytes = sys.io.File.getBytes(Sys.programPath().split("\\").join("/").split("/tests/")[0] + "/src/search/SearchPattern.hx");
		require(new search.SearchPattern("textoffsetmap", options).mayMatch(fileBytes, fileBytes.length) == false
			&& new search.SearchPattern("searchpattern", options).mayMatch(fileBytes, fileBytes.length), "prefilter on a file read from disk failed");
		options.caseSensitive = true;
		require(new search.SearchPattern("😀 Kel", options).mayMatch(bytes, bytes.length), "prefilter dropped a non-ASCII match");
		require(!new search.SearchPattern("alpha", options).mayMatch(bytes, bytes.length), "case-sensitive prefilter folded case");
		require(!new search.SearchPattern("y\n😀 Kelvin K!", options).mayMatch(bytes, bytes.length), "prefilter passed a longer query");
		options.caseSensitive = false;
		require(DocumentSearch.replaceAll(searched, searchedSelection, "alpha", "beta", options) == 3, "replace-all count failed");
		require(searched.buffer.text == "beta beta alphabet\n😀 beta", "replace-all content failed");
		require(searched.buffer.undo(searchedSelection) && searched.buffer.text == "Alpha alpha alphabet\n😀 alpha", "replace-all was not one undo transaction");
		options.wholeWord = false;
		options.regularExpression = true;
		var regexMatches = DocumentSearch.find(searched, "(Alpha|alpha) (alpha)", options);
		require(regexMatches.length == 1 && regexMatches[0].captures.length == 3 && regexMatches[0].captures[2] == "alpha",
			"regular-expression captures failed");
		require(DocumentSearch.replaceAll(searched, searchedSelection, "(Alpha|alpha) (alpha)", "$2:$1", options) == 1
			&& searched.buffer.text == "alpha:Alpha alphabet\n😀 alpha", "capture replacement failed");
		searched.buffer.undo(searchedSelection);
		var zeroWidth = new Document("zero.txt", "aa", syntaxes);
		// Zero-width matches at 0, 1 and 2 (the end): each steps one character on.
		require(DocumentSearch.find(zeroWidth, "x*", options).length == 3, "zero-width regular-expression search did not terminate");
		// haxeon's linear-time engine refuses lookaround; the search reports it as an invalid pattern.
		var unsupported:Null<String> = null;
		try DocumentSearch.find(zeroWidth, "(?=a)", options) catch (error:Dynamic) unsupported = Std.string(error);
		require(unsupported == "search does not support lookahead", "unsupported regular expression was not reported: " + unsupported);
		var invalidPattern = false;
		try DocumentSearch.find(searched, "(", options) catch (error:Dynamic) invalidPattern = true;
		require(invalidPattern, "invalid regular expression was accepted");
		var source = new Document("Main.hx", "class Main {\n/* comment\nstill comment */ var value = 42;\n}", syntaxes);
		source.setPath("Main.txt");
		require(source.syntax.name == "Plain Text", "path change did not reselect syntax");
		source.setPath("Main.hx");
		var firstHighlight = source.highlighter.line(0), cachedHighlight = source.highlighter.line(0), comment = source.highlighter.line(1),
			continued = source.highlighter.line(2), stableTail = source.highlighter.line(3);
		require(firstHighlight == cachedHighlight && hasToken(firstHighlight.tokens, HighlightToken.KEYWORD), "highlight cache or keyword token failed");
		require(comment.stateAfter != 0 && hasToken(continued.tokens, HighlightToken.COMMENT), "multiline comment state failed");
		var sourceSelection = new BufferSelection();
		sourceSelection.setCursor(source.buffer, new BufferPosition(1, 0));
		sourceSelection.move(source.buffer, 2, true);
		source.insert(sourceSelection, "");
		var updated = source.highlighter.line(2);
		require(updated != continued && updated.stateBefore == 0, "edit did not invalidate downstream lexical state");
		require(source.highlighter.line(3) == stableTail, "unchanged converged highlight cache was discarded");
		var lua = new Document("fixture.lua", "local text = [[first\nsecond]]\nreturn text", syntaxes),
			markdown = new Document("fixture.md", "```haxe\nclass Main {}\n```\nafter", syntaxes),
			shell = new Document("fixture.sh", "value=\"first\nsecond\"\nif true; then", syntaxes);
		require(lua.highlighter.line(0).stateAfter != 0
			&& hasToken(lua.highlighter.line(1).tokens, HighlightToken.STRING)
			&& lua.highlighter.line(1).stateAfter == 0
			&& hasToken(lua.highlighter.line(2).tokens, HighlightToken.KEYWORD), "Lua long-string state did not converge");
		require(markdown.highlighter.line(0).stateAfter != 0
			&& hasToken(markdown.highlighter.line(1).tokens, HighlightToken.STRING)
			&& markdown.highlighter.line(2).stateAfter == 0, "Markdown fenced-code state did not converge");
		require(shell.highlighter.line(0).stateAfter != 0
			&& hasToken(shell.highlighter.line(1).tokens, HighlightToken.STRING)
			&& shell.highlighter.line(1).stateAfter == 0
			&& hasToken(shell.highlighter.line(2).tokens, HighlightToken.KEYWORD), "shell multiline quote state did not converge");
		var brackets = new Document("brackets.hx", "call(\"ignored )\", { value: [1, 2] }) // }", syntaxes),
			outer = brackets.matchingBrackets(new BufferPosition(0, 4)), inner = brackets.matchingBrackets(new BufferPosition(0, 27));
		require(outer != null && outer.first.column == 4 && outer.second.column == 35,
			"bracket matching counted a string or comment delimiter");
		require(inner != null && inner.first.column == 27 && inner.second.column == 32, "nested bracket matching failed");
		var detached = new Document("detached.hx", "class Detached {}", syntaxes);
		var detachedSelection = new BufferSelection(), detachedSyntax = detached.syntax;
		detached.insert(detachedSelection, "// unsaved\n");
		detached.detachBacking();
		require(detached.dirty && detached.path == null && detached.syntax == detachedSyntax,
			"detachment lost edits or syntax");
		require(detached.buffer.undo(detachedSelection) && !detached.dirty,
			"detachment replaced the saved undo point with synthetic edits");
		require(detached.buffer.redo(detachedSelection) && detached.dirty,
			"detachment lost redo history");
		var detachedClean = new Document("clean.hx", "", syntaxes);
		detachedClean.detachBacking();
		require(!detachedClean.dirty, "detaching a clean document fabricated edits");
		var recoveredEmpty = new DocumentManager(syntaxes).restoreRecovered("empty-deleted", "empty.hx (Deleted)", null, "");
		require(recoveredEmpty.dirty && recoveredEmpty.buffer.text == "",
			"empty pathless recovery lost its unsaved state");
		var arguments = Sys.args();
		if (arguments.length > 0) {
			sameFileInTwoWindows(arguments[0] + ".two-windows", syntaxes);
			var saveAsPath = arguments[0] + ".save-as";
			if (FileSystem.exists(saveAsPath)) FileSystem.deleteFile(saveAsPath);
			var manager = new DocumentManager(syntaxes), untitled = manager.createUntitled(), untitledSelection = new BufferSelection();
			untitled.insert(untitledSelection, "new document");
			require(manager.saveAs(untitled, saveAsPath) && untitled.path == StringTools.replace(FileSystem.fullPath(saveAsPath), "\\", "/") && !untitled.dirty
				&& File.getContent(saveAsPath) == "new document", "Save As did not assign identity after successful persistence");
			var another = manager.createUntitled(), anotherSelection = new BufferSelection();
			another.insert(anotherSelection, "collision");
			require(!manager.saveAs(another, saveAsPath) && another.path == null && another.dirty,
				"Save As collision changed an untitled document identity");
			FileSystem.deleteFile(saveAsPath);
			var saved = Document.open(arguments[0], syntaxes), savedSelection = new BufferSelection();
			saved.insert(savedSelection, "!");
			require(saved.save() && !saved.dirty && Document.open(arguments[0], syntaxes).buffer.text == "!saved by Haxeon\n", "atomic document save failed");
			File.saveContent(arguments[0], "external\n");
			require(saved.checkExternal() == ExternalState.Current && saved.buffer.text == "external\n", "clean external edit did not reload");
			saved.insert(savedSelection, "dirty ");
			File.saveContent(arguments[0], "other writer\n");
			require(saved.checkExternal() == ExternalState.Changed && !saved.save() && File.getContent(arguments[0]) == "other writer\n",
				"dirty external conflict overwrote disk");
			require(saved.save(true) && File.getContent(arguments[0]) == saved.buffer.text, "explicit conflict overwrite failed");
			externalChecksReadOnlyChangedFiles(arguments[0] + ".stamp", syntaxes);
			backgroundOpens(arguments[0] + ".background", syntaxes);
			var failing = new Document(arguments[0], File.getContent(arguments[0]), syntaxes, new FailingFileSystem()),
				failingSelection = new BufferSelection();
			failing.insert(failingSelection, "unsaved ");
			require(!failing.save() && failing.dirty && File.getContent(arguments[0]) == saved.buffer.text, "failed save changed disk or clean state");
			File.saveContent(arguments[0], "﻿first\r\nsecond\r\n");
			var formatted = Document.open(arguments[0], syntaxes), formattedSelection = new BufferSelection();
			var lastLine = formatted.buffer.lineCount() - 1;
			formattedSelection.setCursor(formatted.buffer, formatted.buffer.positionAt(lastLine, formatted.buffer.line(lastLine).length));
			formatted.insert(formattedSelection, "third\n");
			require(formatted.save() && File.getContent(arguments[0]) == "﻿first\r\nsecond\r\nthird\r\n", "BOM/CRLF format was not preserved");
			var invalidWriteFailed = false;
			try core.LocalFiles.writeAtomic(arguments[0] + "/missing/file.txt", "bad") catch (error:Dynamic) invalidWriteFailed = true;
			require(invalidWriteFailed, "invalid atomic destination was accepted");
			var exclusiveCreateFailed = false;
			try core.LocalFiles.create(arguments[0], "overwrite") catch (error:Dynamic) exclusiveCreateFailed = true;
			require(exclusiveCreateFailed && File.getContent(arguments[0]) == "﻿first\r\nsecond\r\nthird\r\n",
				"exclusive file creation overwrote an existing file");
			var binaryPath = arguments[0] + ".binary";
			if (FileSystem.exists(binaryPath)) FileSystem.deleteFile(binaryPath);
			var binary = Bytes.alloc(3);
			binary.set(0, 65);
			binary.set(1, 0);
			binary.set(2, 66);
			core.LocalFiles.createBytes(binaryPath, binary);
			var loaded = File.getBytes(binaryPath);
			require(loaded.length == 3 && loaded.get(0) == 65 && loaded.get(1) == 0 && loaded.get(2) == 66,
				"atomic byte publication did not preserve embedded NUL data");
			FileSystem.deleteFile(binaryPath);
		}
		{
			// Large pastes (track L, goal-1206b): a multi-line paste into the middle keeps the lines after it, the cached
			// text, the shared document and the widget-edit replay consistent; undo restores the original.
			var big = new TextBuffer("head\nmiddle\ntail\né\u{1F600} end"), at = new BufferSelection();
			var before = big.text;
			at.setCursor(big, new BufferPosition(1, 3));
			var pasted = [for (index in 0...3000) "line " + index].join("\n");
			require(big.insert(at, pasted), "large paste did not apply");
			var expected = "head\nmid" + pasted + "dle\ntail\né\u{1F600} end";
			require(big.text == expected && big.document.text == expected, "large paste lost or reordered lines");
			require(big.lineCount() == 3003 && big.line(3000) == "line 2999dle" && big.line(3002) == "é\u{1F600} end",
				"line index after a large paste is wrong");
			require(at.cursor.line == 3000 && at.cursor.column == 9, "caret after a large paste: " + at.cursor.line + ":" + at.cursor.column);
			// A widget edit near the end, in code points (the emoji is one): replayed onto the lines.
			var last = big.document.codepointCount;
			big.document.replace(last - 4, last - 3, "X");
			require(big.applyDocumentEdit(at, last - 4, last - 3, "X"), "document edit replay failed");
			require(big.line(3002) == "é\u{1F600}Xend" && big.text == big.document.text, "document edit replay landed wrong: " + big.line(3002));
			require(big.undo(at) && big.undo(at) && big.text == before && big.document.text == before, "undo of a large paste failed");
			var source = new Document("Big.hx", [for (index in 0...4000) "var v" + index + " = 1; /* c */"].join("\n"), syntaxes);
			require(hasToken(source.highlighter.line(3999).tokens, HighlightToken.KEYWORD) && source.highlighter.line(3999).stateBefore == 0, "far line was not tokenized");
			require(hasToken(source.highlighter.line(10).tokens, HighlightToken.KEYWORD), "near line was not tokenized");
			var commented = new Document("Open.hx", "class A {
/* opened near the top
" + [for (index in 0...4000) "var v" + index + " = 1;"].join("
"), syntaxes);
			require(!hasToken(commented.highlighter.line(4001).tokens, HighlightToken.COMMENT), "a far line was not answered alone");
			require(syntax.Highlighter.hasPendingValidation(), "a far line did not start the background validation");
			var turns = 0, revision = commented.highlighter.colorRevision;
			while (syntax.Highlighter.hasPendingValidation() && turns++ < 10000) syntax.Highlighter.validateInBackground(0.004);
			require(!syntax.Highlighter.hasPendingValidation() && commented.highlighter.colorRevision != revision && turns > 1,
				"background validation did not finish in slices: " + turns);
			require(hasToken(commented.highlighter.line(4001).tokens, HighlightToken.COMMENT), "background validation left the far line uncommented");
			var edit = new BufferSelection();
			edit.setCursor(source.buffer, new BufferPosition(5, 0));
			source.insert(edit, "/* open\n");
			require(hasToken(source.highlighter.line(6).tokens, HighlightToken.COMMENT), "edit did not retokenize the lines after it");
			// Single-line invalidation (removedLines == 0 && insertedLines == 0): O(1) slot clear preserves converged tail cache,
			// while state changes still propagate downstream; out-of-bounds line queries are guarded safely.
			var singleDoc = new Document("Single.hx", "class Single {\nvar a = 1;\nvar b = 2;\nvar c = 3;\n}", syntaxes);
			var beforeB = singleDoc.highlighter.line(2), beforeC = singleDoc.highlighter.line(3);
			var singleSel = new BufferSelection(new BufferPosition(1, 9));
			singleDoc.insert(singleSel, "0");
			require(singleDoc.highlighter.line(2) == beforeB && singleDoc.highlighter.line(3) == beforeC,
				"single-line edit that preserved lexical state discarded downstream highlight cache");
			singleSel.setCursor(singleDoc.buffer, new BufferPosition(1, 0));
			singleDoc.insert(singleSel, "/* ");
			require(hasToken(singleDoc.highlighter.line(2).tokens, HighlightToken.COMMENT)
				&& hasToken(singleDoc.highlighter.line(3).tokens, HighlightToken.COMMENT),
				"single-line edit that opened a block comment did not propagate downstream");
			require(singleDoc.highlighter.line(-1).text == "" && singleDoc.highlighter.line(singleDoc.buffer.lineCount()).text == "",
				"out-of-bounds Highlighter.line query was not guarded");
			// Synchronous catch-up via line() clears approximate entries, bumps colorRevision, and still notifies validateInBackground.
			var syncDoc = new Document("SyncCatchup.hx", "class S {\n/* unclosed\n"
				+ [for (index in 0...3998) "var v" + index + " = 1;"].join("\n"), syntaxes);
			var syncRev0 = syncDoc.highlighter.colorRevision;
			require(!hasToken(syncDoc.highlighter.line(3999).tokens, HighlightToken.COMMENT), "far line was not approximated first");
			syncDoc.highlighter.line(1500);
			syncDoc.highlighter.line(2800);
			var syncedLine = syncDoc.highlighter.line(3999);
			require(hasToken(syncedLine.tokens, HighlightToken.COMMENT) && syncDoc.highlighter.colorRevision > syncRev0,
				"synchronous line() catch-up did not bump colorRevision or replace approximate tokens");
			var syncRecolored = syntax.Highlighter.validateInBackground(0.004);
			require(syncRecolored.indexOf(syncDoc.highlighter) >= 0 && !syntax.Highlighter.hasPendingValidation(),
				"synchronous line() catch-up was not reported to views or leaked pending validation");
			// Mid-catchup: scrolling closer while a far catch-up target is pending recolors once validated lines pass the closer line.
			var midDoc = new Document("MidCatchup.hx", "class M {\n/* unclosed\n"
				+ [for (index in 0...5998) "var v" + index + " = 1;"].join("\n"), syntaxes);
			var midRev0 = midDoc.highlighter.colorRevision;
			require(!hasToken(midDoc.highlighter.line(5999).tokens, HighlightToken.COMMENT), "far target was not approximated");
			require(!hasToken(midDoc.highlighter.line(3000).tokens, HighlightToken.COMMENT), "closer scrolled line was not approximated");
			var midNotified = false, midTurns = 0;
			while (syntax.Highlighter.hasPendingValidation() && midTurns++ < 10000) {
				if (syntax.Highlighter.validateInBackground(0.004).indexOf(midDoc.highlighter) >= 0) midNotified = true;
			}
			require(midNotified && midDoc.highlighter.colorRevision > midRev0 && !syntax.Highlighter.hasPendingValidation()
				&& hasToken(midDoc.highlighter.line(3000).tokens, HighlightToken.COMMENT)
				&& hasToken(midDoc.highlighter.line(5999).tokens, HighlightToken.COMMENT),
				"mid-catchup background validation did not recolor approximated lines");
			// Reversed endpoints in applyDocumentEdit (end < start) are normalized cleanly.
			var reversed = new TextBuffer("abcdef"), reversedSel = new BufferSelection();
			reversed.document.replace(2, 5, "Z");
			require(reversed.applyDocumentEdit(reversedSel, 5, 2, "Z") && reversed.text == "abZf" && reversed.document.text == "abZf",
				"applyDocumentEdit with end < start did not normalize range");
		}
		Sys.println("PASS: Haxeon text buffer editing, selections, and history");
		return 0;
	}

	static function hasToken(tokens:Array<HighlightToken>, kind:Int):Bool {
		for (token in tokens)
			if (token.kind == kind) return true;
		return false;
	}
}
