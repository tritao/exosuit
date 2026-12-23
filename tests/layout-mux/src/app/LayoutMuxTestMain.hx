package app;

import haxeon.ui.LayoutFrame;
import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockNode.DockDropZone;
import haxeon.ui.docking.DockNode.DockSplitAxis;
import ui.ExosuitApp;
import ui.ExosuitPalette;
import ui.TerminalShortcutPolicy;
import ui.UiEditorTabs;

@:access(ui.ExosuitApp)
class LayoutMuxTestMain {
	static function require(condition:Bool, message:String):Void {
		if (!condition) throw new Exception(message);
	}

	static function approx(a:Float, b:Float, eps:Float = 0.02):Bool
		return Math.abs(a - b) <= eps;

	static function main():Int {
		var fonts = haxeon.ui.FontCollection.create();
		defer fonts.dispose();
		fonts.add(testing.TestFonts.sans());
		var app = new ExosuitApp(fonts, ExosuitPalette.theme(true), null, null, null, null, true);
		defer app.dispose();
		app.formFactorOverride = "desktop";
		var frame = new LayoutFrame(1280, 800);

		function pump(frames:Int = 2):Void {
			for (_ in 0...frames) app.submit(frame);
		}

		// Open 5 untitled documents so we can exercise splitting, dragging, muxing, and tiling.
			var keys:Array<String> = [];
			for (i in 0...5) {
				app.application.newDocument();
				app.application.textInput("tab-" + i);
				var tab = app.host.activeTab();
				require(tab != null, "expected active tab after newDocument");
				keys.push(UiEditorTabs.key(tab));
			}
			pump(2);
			require(app.host.panes.length == 1, "expected 1 initial editor pane");
			require(!app.application.commands.isValid("layout:focus-next-pane", app.application.context),
				"layout:focus-next-pane should be disabled with 1 pane");
			require(!app.application.commands.isValid("layout:focus-previous-pane", app.application.context),
				"layout:focus-previous-pane should be disabled with 1 pane");
			require(TerminalShortcutPolicy.allows("layout:focus-next-pane"),
				"TerminalShortcutPolicy should allow layout:focus-next-pane");
			require(TerminalShortcutPolicy.allows("layout:focus-previous-pane"),
				"TerminalShortcutPolicy should allow layout:focus-previous-pane");

			// 1. Commands: split right, move tab to new split down, focus next/previous, swap, equalize, zoom, collapse.
			require(app.application.commands.perform("root:split-right", app.application.context), "root:split-right failed");
			pump(2);
			require(app.host.panes.length == 2, "root:split-right did not create 2nd pane");
			var pane1 = app.host.panes[0].id;
			var pane2 = app.host.panes[1].id;
			require(app.host.activePane.id == pane2, "split-right did not focus new pane");

			// Switch back to pane1 (which has 5 tabs) and move active tab into a new bottom split.
			require(app.application.commands.perform("layout:focus-next-pane", app.application.context), "layout:focus-next-pane failed");
			require(app.host.activePane.id == pane1, "focus-next-pane did not cycle back to pane 1");
			require(app.application.commands.perform("layout:move-tab-new-split-down", app.application.context), "move-tab-new-split-down failed");
			pump(2);
			require(app.host.panes.length == 3, "move-tab-new-split-down did not create 3rd pane");

			// Verify command palette exposes both Focus Next Pane and Focus Previous Pane.
			var palette = app.paletteEntries();
			var hasFocusNext = false;
			var hasFocusPrev = false;
			for (entry in palette) {
				if (entry.value == "exosuit.layout:focus-next-pane" && entry.label == "Layout: Focus Next Pane") hasFocusNext = true;
				if (entry.value == "exosuit.layout:focus-previous-pane" && entry.label == "Layout: Focus Previous Pane") hasFocusPrev = true;
			}
			require(hasFocusNext, "palette missing Layout: Focus Next Pane");
			require(hasFocusPrev, "palette missing Layout: Focus Previous Pane");

			// Cycle forward and backward across all 3 panes, including wrap-around.
			var p0 = app.host.panes[0].id;
			var p1 = app.host.panes[1].id;
			var p2 = app.host.panes[2].id;
			var startIdx = app.host.panes.indexOf(app.host.activePane);
			require(startIdx >= 0, "active pane not found in host.panes");
			var expectedNext1 = app.host.panes[(startIdx + 1) % 3].id;
			var expectedNext2 = app.host.panes[(startIdx + 2) % 3].id;
			var expectedStart = app.host.panes[startIdx].id;
			require(app.application.commands.perform("layout:focus-next-pane", app.application.context), "focus-next-pane #1 failed");
			require(app.host.activePane.id == expectedNext1, "focus-next-pane #1 landed on wrong pane");
			require(app.application.commands.perform("layout:focus-next-pane", app.application.context), "focus-next-pane #2 failed");
			require(app.host.activePane.id == expectedNext2, "focus-next-pane #2 landed on wrong pane");
			require(app.application.commands.perform("layout:focus-next-pane", app.application.context), "focus-next-pane #3 wrap failed");
			require(app.host.activePane.id == expectedStart, "focus-next-pane #3 did not wrap back to start");
			require(app.application.commands.perform("layout:focus-previous-pane", app.application.context), "focus-previous-pane #1 wrap failed");
			require(app.host.activePane.id == expectedNext2, "focus-previous-pane #1 did not wrap backward");
			require(app.application.commands.perform("layout:focus-previous-pane", app.application.context), "focus-previous-pane #2 failed");
			require(app.host.activePane.id == expectedNext1, "focus-previous-pane #2 landed on wrong pane");
			require(app.application.commands.perform("layout:focus-previous-pane", app.application.context), "focus-previous-pane #3 failed");
			require(app.host.activePane.id == expectedStart, "focus-previous-pane #3 did not return to start");
			require(p0 != p1 && p1 != p2 && p0 != p2, "expected 3 distinct pane IDs");

			// Swap panes and verify zoom toggle.
			var beforeSwapSnap = app.dock.snapshotJson();
			require(app.application.commands.perform("layout:swap-up", app.application.context), "layout:swap-up failed");
			pump(1);
			require(app.dock.snapshotJson() != beforeSwapSnap, "swap-up did not alter dock layout");

			require(app.application.commands.perform("layout:toggle-zoom-pane", app.application.context), "toggle-zoom-pane on failed");
			require(app.host.zoomedPaneId == app.host.activePane.id, "zoomedPaneId did not match active pane");
			pump(2);
			require(app.application.commands.perform("layout:toggle-zoom-pane", app.application.context), "toggle-zoom-pane off failed");
			require(app.host.zoomedPaneId == null, "toggle-zoom-pane did not clear zoom");
			pump(1);

			// Equalize must preserve explorer sidebar ratio while balancing editor splits.
			app.dock.open("explorer");
			app.dock.setRoot(DockNode.Split(DockSplitAxis.Horizontal, 0.21, DockNode.Panel("explorer"),
				app.dock.root.remove("explorer")));
			pump(1);
			app.host.equalizeSplits();
			pump(1);
			var explorerRatio = switch (app.dock.root) {
				case Split(Horizontal, r, Panel("explorer"), _): r;
				default: -1.0;
			};
			require(approx(explorerRatio, 0.21, 0.03), "equalizeSplits altered explorer sidebar ratio: " + explorerRatio);

			// Collapse panes safely without losing tabs.
			while (app.host.panes.length > 1) {
				require(app.application.commands.perform("layout:close-pane", app.application.context), "layout:close-pane failed");
				pump(1);
			}
			require(app.host.panes.length == 1, "collapse did not return to 1 pane");
			require(app.host.panes[0].items.length == 5, "collapse lost tabs: got " + app.host.panes[0].items.length);

			// 2. EditorTabDrag: dragging over own header does NOT split; drag to right edge splits;
			//    drag sole tab back -> auto-collapse empty secondary pane.
			pump(2);
			var mainPane = app.host.panes[0];
			require(mainPane.bounds != null, "pane bounds unresolved");
			var mainBounds:haxeon.ui.Rect = cast mainPane.bounds;
			require(mainBounds.width > 200 && mainBounds.height > 200, "pane bounds too small");
			var dragKey = keys[1];
			var ownHeaderRaw = app.editorTabDrag.tabHeaderBounds(mainPane.id, dragKey);
			require(ownHeaderRaw != null, "expected resolved tab header bounds");
			var ownHeader:haxeon.ui.Rect = cast ownHeaderRaw;
			app.editorTabDrag.begin(mainPane.id, dragKey, 10, ownHeader.x + ownHeader.width * 0.5, ownHeader.y + ownHeader.height * 0.5, false);
			app.editorTabDrag.move(mainPane.id, dragKey, 10, ownHeader.x + ownHeader.width * 0.5 + 2.0, ownHeader.y + ownHeader.height * 0.5);
			require(app.editorTabDrag.preview == null, "hovering own tab header must not preview a top split");
			app.editorTabDrag.end(mainPane.id, dragKey, 10, ownHeader.x + ownHeader.width * 0.5 + 2.0, ownHeader.y + ownHeader.height * 0.5);
			pump(1);
			require(app.host.panes.length == 1, "releasing drag on own tab header must not split pane");

			app.editorTabDrag.begin(mainPane.id, dragKey, 1, mainBounds.x + mainBounds.width * 0.5, mainBounds.y + 12.0, false);
			app.editorTabDrag.move(mainPane.id, dragKey, 1, mainBounds.x + mainBounds.width - 18.0, mainBounds.y + mainBounds.height * 0.5);
			require(app.editorTabDrag.preview != null && app.editorTabDrag.preview.zone == DockDropZone.Right,
				"expected Right split preview near pane right edge");
			app.editorTabDrag.end(mainPane.id, dragKey, 1, mainBounds.x + mainBounds.width - 18.0, mainBounds.y + mainBounds.height * 0.5);
			pump(2);
			require(app.host.panes.length == 2, "drag to right edge did not split pane");
			var rightPane = app.host.panes[1];
			require(rightPane.items.length == 1 && UiEditorTabs.key(rightPane.items[0]) == dragKey,
				"dragged tab did not land in new right split");
			require(!app.application.commands.isValid("layout:move-tab-new-split-right", app.application.context),
				"move-tab-new-split should be disabled on 1-tab active pane");

			// Drag sole tab of rightPane back onto mainPane center -> moves tab & auto-collapses rightPane!
			require(app.host.panes[0].bounds != null, "left pane bounds missing");
			var leftBounds:haxeon.ui.Rect = cast app.host.panes[0].bounds;
			app.editorTabDrag.begin(rightPane.id, dragKey, 2, leftBounds.x + leftBounds.width + 40.0, leftBounds.y + 12.0, false);
			app.editorTabDrag.move(rightPane.id, dragKey, 2, leftBounds.x + leftBounds.width * 0.5, leftBounds.y + leftBounds.height * 0.5);
			require(app.editorTabDrag.preview != null && app.editorTabDrag.preview.targetPaneId == mainPane.id
				&& app.editorTabDrag.preview.zone == DockDropZone.Center, "expected Center move preview on left pane");
			app.editorTabDrag.end(rightPane.id, dragKey, 2, leftBounds.x + leftBounds.width * 0.5, leftBounds.y + leftBounds.height * 0.5);
			pump(2);
			require(app.host.panes.length == 1, "moving sole tab out did not auto-collapse empty secondary pane");

			// 3. Standalone dockable tool panels + return to right panel + Workbench custom docking.
			require(app.dockToolPanel("files", null, DockDropZone.Left, true), "dockToolPanel files left failed");
			pump(2);
			require(app.dock.isOpen("tool-files"), "tool-files did not open");
			require(app.application.commands.perform("layout:return-context-panels", app.application.context),
				"layout:return-context-panels failed");
			pump(1);
			require(!app.dock.isOpen("tool-files"), "return-context-panels did not close tool-files");
			require(app.dockToolPanel("workbench", null, DockDropZone.Right, true), "dockToolPanel workbench right failed");
			pump(2);
			var explorerOnRight = switch (app.dock.root) {
				case Split(Horizontal, _, _, Panel("explorer")): true;
				default: false;
			};
			require(explorerOnRight, "explorer did not stay docked on outer right after frame pump");
			// Toggling right panel while Workbench is custom-docked on outer right must not yank explorer back to outer left.
			app.layoutControls.toggleRight();
			pump(1);
			var explorerStillNotOuterLeft = switch (app.dock.root) {
				case Split(Horizontal, _, Panel("explorer"), _): false;
				default: true;
			};
			require(explorerStillNotOuterLeft, "toggleRight yanked custom-docked explorer back to outer left");
			app.layoutControls.toggleRight();
			app.dockToolPanel("workbench", null, DockDropZone.Left, true);
			pump(1);

			// 4. Automated child tiling: stack mode (1 main + 3 stacked right + 5th tab overflow in 4th split).
			require(app.host.tileTabs(keys, "stack", 4), "tileTabs stack failed");
			pump(2);
			require(app.host.panes.length == 4, "stack mode with 5 tabs should cap at 4 splits, got " + app.host.panes.length);
			require(app.host.panes[3].items.length == 2, "5th tab should overflow into 4th split, got " + app.host.panes[3].items.length);
			for (pane in app.host.panes) {
				require(pane.bounds != null && pane.bounds.width > 40 && pane.bounds.height > 40,
					"tiled stack pane has degenerate bounds: " + pane.id);
			}

			// Collapse and verify grid mode (2x2 with 4 tabs).
			while (app.host.panes.length > 1) {
				require(app.host.collapseActivePane(), "collapse before grid failed");
				pump(1);
			}
			require(app.host.tileTabs(keys.slice(0, 4), "grid", 4), "tileTabs grid failed");
			pump(2);
			require(app.host.panes.length == 4, "grid mode with 4 tabs should produce 4 splits, got " + app.host.panes.length);
			for (pane in app.host.panes) {
				require(pane.bounds != null && pane.bounds.width > 40 && pane.bounds.height > 40,
					"tiled grid pane has degenerate bounds: " + pane.id);
			}

			// 5. Verify paneLayoutSummary() and SessionLineage.parseRef kind contract.
			var summary = app.host.paneLayoutSummary();
			var summaryPanes:Array<Dynamic> = summary.panes;
			require(summary.activePaneId == app.host.activePane.id && summaryPanes.length == 4,
				"paneLayoutSummary mismatch");
			var parsedTerm = workspace.service.SessionLineage.parseRef("t:abc");
			var parsedAgent = workspace.service.SessionLineage.parseRef("a:xyz");
			require(parsedTerm != null && parsedTerm.kind == "terminal" && parsedAgent != null && parsedAgent.kind == "agent",
				"SessionLineage.parseRef kind contract mismatch");

			Sys.println("PASS: universal splits, tab drag-to-split, auto-collapse, standalone tool docking, zoom, equalize, and stack/grid child tiling");
		return 0;
	}
}
