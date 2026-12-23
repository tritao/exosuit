package app;

import commandview.CommandView;
import commandview.CommandViewEntry;
import commandview.CommandViewProvider;
import haxeon.ui.FontCollection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import ui.QuickPickView;

class QuickPickerTestMain {
	static function check(value:Bool, message:String):Void if (!value) throw message;
	static function result(root:RenderNode, label:String):RenderNode {
		var found:RenderNode = null;
		root.walk(function(node) {
			if (node.semantics != null && node.semantics.role == AccessibilityRole.CollectionItem && node.semantics.label == label) found = node;
		});
		if (found == null) throw "Missing result " + label;
		return found;
	}
	static function descendantText(root:RenderNode, value:String):RenderNode {
		var found:RenderNode = null;
		root.walk(function(node) { if (node.text == value) found = node; });
		if (found == null) throw "Missing text " + value;
		return found;
	}
	static function commandHover(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		var model = new CommandView();
		var provider = new CommandViewProvider("> ", [
			new CommandViewEntry("First command", "", "first", "Ctrl+A"),
			new CommandViewEntry("Second command", "", "second", "Ctrl+Shift+B")
		], function(_) {}, function(_, _, _) {});
		model.open(provider);
		var changes = 0;
		var picker = new QuickPickView(model, provider, function() {}, function() changes++, function(_) {});
		var frame = new LayoutFrame(800, 600);
		var root = ui.submit(picker, frame);
		root = ui.submit(picker, frame);
		var row = result(root, "Second command");
		var bounds = row.globalBounds();
		ui.pointerMove(bounds.x + 10, bounds.y + bounds.height / 2);
		root = ui.submit(picker, frame);
		var plus = descendantText(result(root, "Second command"), "+").globalBounds();
		ui.pointerMove(plus.x + plus.width / 2, plus.y + plus.height / 2);
		root = ui.submit(picker, frame);
		var settledChanges = changes;
		for (_ in 0...8) root = ui.submit(picker, frame);
		check(changes == settledChanges, "Stationary shortcut hover kept rebuilding the picker");
		var label = descendantText(result(root, "Second command"), "Shift").globalBounds();
		ui.pointerMove(label.x + label.width / 2, label.y + label.height / 2);
		root = ui.submit(picker, frame);
		check(changes == settledChanges, "Moving between shortcut children changed row hover");
		var gearFound = false;
		result(root, "Second command").walk(function(node) {
			if (node.semantics != null && node.semantics.label == "Configure Keybinding") gearFound = true;
		});
		check(gearFound, "Hovering shortcut children hid the row action");
		ui.pointerMove(0, 590);
		root = ui.submit(picker, frame);
		gearFound = false;
		result(root, "Second command").walk(function(node) {
			if (node.semantics != null && node.semantics.label == "Configure Keybinding") gearFound = true;
		});
		check(!gearFound, "Leaving the command row retained its hover action");
		ui.dispose();
	}
	static function recentTabCycling(fonts:FontCollection):Void {
		var ui = new UiContext(null, fonts);
		var model = new CommandView();
		var entries:Array<CommandViewEntry> = [
			new CommandViewEntry("misc exosuit features", "Terminal · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\tt1", "terminal", "misc exosuit features terminal recent", "Open Tabs", 1),
			new CommandViewEntry("src/ui/ExosuitApp.hx", "exosuit · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\td2", "file", "src/ui/ExosuitApp.hx exosuit recent", "Open Tabs", 1),
			new CommandViewEntry("Claude Session", "Agent · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\ta3", "agent", "Claude Session agent chat recent", "Open Tabs", 1),
			new CommandViewEntry("src/ui/QuickPickView.hx", "exosuit · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\td4", "file", "src/ui/QuickPickView.hx exosuit recent", "Open Tabs", 1),
			new CommandViewEntry("README.md", "exosuit · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\td5", "file", "README.md exosuit recent", "Open Tabs", 1),
			new CommandViewEntry("Preview README.md", "Markdown Preview · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\tm6", "markdown", "Preview README.md markdown preview recent", "Open Tabs", 1),
			new CommandViewEntry("very long build terminal for exosuit release checks", "Terminal · Recent", controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\tt7", "terminal", "very long build terminal for exosuit release checks terminal recent", "Open Tabs", 1)
		];
		entries.push(new CommandViewEntry("src/exosuit-core.hx", "exosuit", "/ws/src/exosuit-core.hx"));
		for (i in 0...50) entries.push(new CommandViewEntry("other/file-" + i + ".hx", "exosuit", "/ws/other/file-" + i + ".hx"));
		var accepted = "";
		var provider = new CommandViewProvider("", entries, function(_) {}, function(entry, _, _) {
			accepted = entry == null ? "" : entry.value;
			model.close();
		});
		model.open(provider);
		var picker = new QuickPickView(model, provider, function() model.close(true), function() {});
		var frame = new LayoutFrame(800, 600);
		ui.submit(picker, frame);
		ui.submit(picker, frame);
		check(model.selected == 0, "Quick Open should select first open tab initially");
		// Repeated Ctrl+P cycles within all 7 open tabs without falling into the workspace files.
		for (expected in [1, 2, 3, 4, 5, 6, 0, 1]) {
			ui.key(UiEventKind.KeyDown, UiKey.P, UiModifier.Control);
			ui.submit(picker, frame);
			check(model.selected == expected, "Ctrl+P cycle expected index " + expected + ", got " + model.selected);
		}
		// Down arrow moves past all 7 open tabs into workspace files.
		for (_ in 0...6) {
			ui.key(UiEventKind.KeyDown, UiKey.Down);
			ui.submit(picker, frame);
		}
		check(model.selected == 7, "Down arrow did not step past all open tabs into workspace files: " + model.selected);

		// Typing a query matches BOTH open tab titles and workspace files, ranking matching tabs before files.
		ui.text(UiEventKind.TextInput, "exosuit");
		ui.submit(picker, frame);
		var tabMatches = 0;
		var fileMatches = 0;
		var seenFile = false;
		for (entry in model.results) {
			var isTab = StringTools.startsWith(entry.value, controller.WorkbenchController.RECENT_TAB_PREFIX);
			if (isTab) {
				check(!seenFile, "Matching open tab appeared after a workspace file: " + entry.label);
				tabMatches++;
			} else {
				seenFile = true;
				fileMatches++;
			}
		}
		check(tabMatches >= 3 && fileMatches >= 1, "Query 'exosuit' should match both open tabs and workspace files (tabs=" + tabMatches + ", files=" + fileMatches + ")");

		// Short query against a long non-file tab title still matches.
		model.setQuery("rel");
		ui.submit(picker, frame);
		var foundLongTerminal = false;
		for (entry in model.results) if (entry.value == controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\tt7") foundLongTerminal = true;
		check(foundLongTerminal, "Short query 'rel' failed to match long terminal tab title");

		// Enter activates a matching non-file tab (Agent session).
		model.setQuery("claude");
		ui.submit(picker, frame);
		check(model.results.length == 1 && model.results[0].value == controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\ta3",
			"Query 'claude' did not isolate the Claude Session agent tab");
		ui.key(UiEventKind.KeyDown, UiKey.Enter);
		check(accepted == controller.WorkbenchController.RECENT_TAB_PREFIX + "p1\ta3" && !model.active,
			"Enter did not activate matching agent tab: " + accepted);
		ui.dispose();
	}
	static function main():Int {
		var fonts = FontCollection.create(); fonts.addDefaultFonts();
		var ui = new UiContext(null, fonts);
		var model = new CommandView();
		var entries:Array<CommandViewEntry> = [];
		for (index in 0...50000) entries.push(new CommandViewEntry("folder/file-" + index + ".hx", "", Std.string(index)));
		var accepted = "";
		var provider = new CommandViewProvider("", entries, function(_) {}, function(entry, _, _) {
			accepted = entry == null ? "" : entry.value;
			model.close();
		});
		model.open(provider);
		var picker = new QuickPickView(model, provider, function() model.close(true), function() {});
		var frame = new LayoutFrame(800, 600);
		var root = ui.submit(picker, frame);
		var rows = 0;
		root.walk(function(node) { if (node.semantics != null && node.semantics.role == AccessibilityRole.CollectionItem) rows++; });
		check(rows > 1 && rows < 40, "File picker did not virtualize its results");
		ui.key(UiEventKind.KeyDown, UiKey.Up);
		root = ui.submit(picker, frame);
		root = ui.submit(picker, frame);
		check(model.selected == 49999, "File picker navigation did not reach the last result");
		var bounds = result(root, "folder/file-49999.hx").globalBounds();
		check(bounds.y >= 40 && bounds.y + bounds.height <= 430, "File picker did not reveal selection");
		ui.text(UiEventKind.TextInput, "file-49999");
		root = ui.submit(picker, new LayoutFrame(420, 300));
		root = ui.submit(picker, new LayoutFrame(420, 300));
		check(model.query == "file-49999" && model.results.length == 1, "File picker did not filter from its focused input");
		bounds = result(root, "folder/file-49999.hx").globalBounds();
		ui.pointerDown(bounds.x + 30, bounds.y + bounds.height / 2, 0);
		ui.pointerUp(bounds.x + 30, bounds.y + bounds.height / 2, 0);
		check(accepted == "49999" && !model.active, "Filtered file activation did not reach the app model");
		ui.dispose();
		commandHover(fonts);
		recentTabCycling(fonts);
		fonts.dispose();
		Sys.println("PASS: Exosuit picker virtualization, query/navigation, resize/reveal, activation, stable shortcut hover, and Ctrl+P recent-tab cycling");
		return 0;
	}
}
