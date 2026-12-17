package app;

import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;

/** Regression tests ensuring side-by-side Markdown preview retains root/block scopes and virtualizes large documents. */
@:access(ui.ExosuitApp)
@:access(ui.UiWorkbenchHost)
class MarkdownPreviewPerfProbe {
	static function require(value:Bool, message:String):Void {
		if (!value) throw message;
	}

	static function largeMarkdown():String {
		var buf = new StringBuf();
		buf.add("# Large Preview Document\n\n");
		for (i in 0...80) {
			buf.add("## Section " + i + " — Details\n\n");
			buf.add("Paragraph " + i + " with `inline_code_" + i + "`, **bold emphasis**, *italic notes*, and a [link](src/Main.hx:" + i + ").\n\n");
			buf.add("- [x] Verified `item_" + i + "`\n");
			buf.add("- [ ] Pending **check** for section " + i + "\n\n");
			if (i % 5 == 0) {
				buf.add("```haxe\nclass Sample" + i + " {\n  public static function run():Int return " + i + ";\n}\n```\n\n");
			}
		}
		return buf.toString();
	}

	static function findByKeyPrefix(root:RenderNode, prefix:String):Null<RenderNode> {
		var found:Null<RenderNode> = null;
		root.walk(function(node) {
			if (found == null && node.styleKey != null && StringTools.startsWith(node.styleKey, prefix))
				found = node;
		});
		return found;
	}

	static function hasText(root:RenderNode, needle:String):Bool {
		var found = false;
		root.walk(function(node) {
			if (!found && node.semantics != null && node.semantics.label != null
				&& node.semantics.label.indexOf(needle) >= 0) found = true;
		});
		return found;
	}

	public static function run(app:ui.ExosuitApp):Void {
		var frame = new LayoutFrame(1440, 900);
		// Open a clean on-disk Markdown document so we also exercise dirty: false -> true header updates.
		var folder = Sys.getEnv("PRAGTICAL_PORTABLE");
		if (folder == null || folder.length == 0) folder = Sys.getCwd();
		var mdPath = haxe.io.Path.join([folder, "LARGE_PREVIEW.md"]);
		sys.io.File.saveContent(mdPath, largeMarkdown());
		var doc = app.application.documents.open(mdPath);
		require(!doc.dirty, "Opened Markdown fixture should start clean");
		app.host.openDocument(doc);
		app.submit(frame);

		require(app.application.commands.perform("markdown:open-preview-to-side", app.application.context),
			"markdown:open-preview-to-side failed");
		var root = app.submit(frame);
		var m = app.ui.frameMetrics;
		require(m != null && m.nodeCount < 1500,
			"Large Markdown preview materialized too many nodes (expected virtualized < 1500, got " + (m == null ? -1 : m.nodeCount) + ")");
		var page = findByKeyPrefix(root, "markdown-page:");
		require(page != null && hasText(page, "Large"), "Top heading missing from virtualized Markdown preview");
		var header = findByKeyPrefix(root, "markdown-preview-header:");
		require(header != null && !hasText(header, "(unsaved)"), "Clean document preview should not show (unsaved)");

		// Idle frame with no changes must reuse the submitted tree (ExosuitRoot is a retained Component).
		app.submit(frame);
		var idle = app.ui.frameMetrics;
		require(idle != null && idle.reusedSubmission, "Idle frame with side-by-side Markdown preview failed to reuse submission");

		// Live edit on a visible line must reflect in the rendered preview tree AND flip header to (unsaved).
		app.host.revealDocument(doc);
		app.submit(frame);
		var pos = new editor.BufferPosition(0, 2);
		var sel = new editor.BufferSelection(pos, pos);
		doc.buffer.insert(sel, "LiveEdited ");
		root = app.submit(frame);
		var edited = app.ui.frameMetrics;
		require(edited != null && edited.nodeCount < 1500,
			"Live-edited Markdown preview node count exceeded virtualized bound");
		var editedPage = findByKeyPrefix(root, "markdown-page:");
		require(editedPage != null && hasText(editedPage, "LiveEdited"),
			"Live edit on visible heading did not appear in rendered Markdown preview");
		var dirtyHeader = findByKeyPrefix(root, "markdown-preview-header:");
		require(dirtyHeader != null && hasText(dirtyHeader, "(unsaved)"),
			"Dirty transition did not update Markdown preview header to (unsaved)");

		// Theme toggle while preview is open must invalidate MarkdownPreviewView and update its background.
		var scrollBefore = findByKeyPrefix(root, "markdown-preview-scroll:");
		var bgBefore = scrollBefore == null || scrollBefore.style.background == null ? 0 : scrollBefore.style.background.toRgbaInt();
		var wasDark = app.darkPalette;
		app.setDarkTheme(!wasDark);
		root = app.submit(frame);
		var scrollAfter = findByKeyPrefix(root, "markdown-preview-scroll:");
		var bgAfter = scrollAfter == null || scrollAfter.style.background == null ? 0 : scrollAfter.style.background.toRgbaInt();
		require(bgBefore != bgAfter, "Theme toggle did not update retained Markdown preview background");
		app.setDarkTheme(wasDark);
		root = app.submit(frame);

		// Scrolling down recycles top blocks and positively materializes later sections.
		var scrollNode = findByKeyPrefix(root, "markdown-preview-scroll:");
		require(scrollNode != null, "Missing Markdown preview scroll container");
		var bounds = scrollNode.globalBounds();
		for (_ in 0...10) {
			app.ui.scroll(bounds.x + bounds.width / 2, bounds.y + 200.0, 0.0, 350.0);
			root = app.submit(frame);
		}
		var scrolled = app.ui.frameMetrics;
		require(scrolled != null && scrolled.nodeCount < 1500,
			"Scrolled Markdown preview node count exceeded virtualized bound: " + (scrolled == null ? -1 : scrolled.nodeCount));
		var scrolledPage = findByKeyPrefix(root, "markdown-page:");
		require(scrolledPage != null && !hasText(scrolledPage, "LiveEdited"),
			"Scrolled preview did not recycle off-screen top heading");
		var sawLaterSection = false;
		for (n in 8...45) if (hasText(scrolledPage, "inline_code_" + n)) { sawLaterSection = true; break; }
		require(sawLaterSection, "Scrolled preview did not materialize later sections");

		// Scrolling to the very bottom materializes the final section (Section 79).
		for (_ in 0...25) {
			app.ui.scroll(bounds.x + bounds.width / 2, bounds.y + 200.0, 0.0, 1500.0);
			root = app.submit(frame);
		}
		var bottomPage = findByKeyPrefix(root, "markdown-page:");
		require(bottomPage != null && hasText(bottomPage, "inline_code_79"),
			"Scrolling to bottom did not materialize final section (Section 79)");

		// Clearing the document to empty shows empty state, and inserting fresh Markdown renders again.
		doc.buffer.replaceAllText("");
		root = app.submit(frame);
		var emptyNode = findByKeyPrefix(root, "markdown-empty:");
		require(emptyNode != null && hasText(emptyNode, "Empty Markdown document"),
			"Clearing Markdown document did not show empty state");
		doc.buffer.replaceAllText("# Fresh Heading\n\nBack again.");
		root = app.submit(frame);
		var freshPage = findByKeyPrefix(root, "markdown-page:");
		require(freshPage != null && hasText(freshPage, "Fresh"),
			"Re-inserting Markdown after empty state did not render");
	}
}
