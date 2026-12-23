package controller;

import command.CommandContext;
import command.Command;
import command.CommandRegistry;
import command.Keymap;
import commandview.CommandViewEntry;
import commandview.CommandViewProvider;
import completion.CompletionRegistry;
import core.WorkbenchHost;
import editor.Document;
import feedback.ErrorLog;
import feedback.Problem;
import platform.Platform;
import workspace.Workspace;

class WorkbenchController {
	final workspace:Workspace;
	final root:WorkbenchHost;
	final commands:CommandRegistry;
	final keymap:Keymap;
	final context:CommandContext;
	final completions:CompletionRegistry;
	final errors:ErrorLog;
	final search:SearchController;
	final openDocument:String->Void;
	public var openPath:String->Void = function(path) {};
	final recentCommands:Array<String> = [];
	/** Maximum number of recently active open tabs placed at the top of Quick Open (`Ctrl+P`). `0` means all open tabs. */
	public static inline final RECENT_TAB_LIMIT = 0;
	/** Non-path prefix identifying a recent-tab Quick Open entry (never collides with file paths). */
	public static inline final RECENT_TAB_PREFIX = "\x01tab:";

	/** Hosts can supply their full command catalog while sharing palette history and behavior. */
	public var commandPaletteSource:Null<commandview.CommandPaletteSource>;
	/** Hosts can supply MRU open tabs for Quick Open (`Ctrl+P`) tab swapping and cycling. */
	public var recentTabsSource:Null<commandview.RecentTabsSource>;
	/** The open file picker while the project index it lists is still growing. */
	var growingFileView:Null<{provider:CommandViewProvider, indexed:Int}>;
	/** Tracks the currently active Quick Open file provider so repeated `files:open` advances selection. */
	var activeFileProvider:Null<CommandViewProvider>;

	public function new(workspace:Workspace, root:WorkbenchHost, commands:CommandRegistry, keymap:Keymap, context:CommandContext,
		completions:CompletionRegistry, errors:ErrorLog, search:SearchController, openDocument:String->Void) {
		this.workspace = workspace;
		this.root = root;
		this.commands = commands;
		this.keymap = keymap;
		this.context = context;
		this.completions = completions;
		this.errors = errors;
		this.search = search;
		this.openDocument = openDocument;
		root.setProblemActivationHandler(activateProblem);
		installCommands();
	}

	public function keyPressed(key:Int, modifiers:Int):Bool {
		if (root.isCommandViewActive()) return root.commandViewKeyPressed(key, modifiers);
		if (root.handleLanguagePopupKey(key, modifiers)) return true;
		var handled = keymap.onKeyPressed(key, modifiers, context);
		if (handled) {
			root.selectionChanged();
			search.editorStateChanged();
		}
		return handled;
	}

	public function textInput(text:String):Void {
		if (root.handleLanguagePopupText(text)) { search.editorStateChanged(); return; }
		if (root.isLanguagePopupVisible()) root.dismissLanguagePopup();
		if (root.isCommandViewActive()) root.commandViewTextInput(text); else {
			root.textInput(text);
			search.editorStateChanged();
		}
	}

	public function setComposition(text:String, start:Int, length:Int):Void
		root.setComposition(text, start, length);

	public function clearComposition():Void
		root.clearComposition();

	public function openFileCommandView():Void {
		if (root.isCommandViewActive() && activeFileProvider != null) {
			root.commandViewKeyPressed(Platform.KEY_DOWN, 0);
			return;
		}
		var provider:CommandViewProvider = null;
		provider = new CommandViewProvider("", fileEntries(), function(query) {}, function(entry, query, backwards) {
			growingFileView = null;
			if (activeFileProvider == provider) activeFileProvider = null;
			if (entry != null) {
				if (StringTools.startsWith(entry.value, RECENT_TAB_PREFIX)) {
					var source = recentTabsSource;
					if (source != null) source.activate(entry.value.substring(RECENT_TAB_PREFIX.length));
				} else {
					openDocument(entry.value);
				}
			}
			root.closeCommandView();
		}, function() {
			growingFileView = null;
			if (activeFileProvider == provider) activeFileProvider = null;
		}, null, function(query, entry) {
			return entry == null ? query : entry.label;
		});
		activeFileProvider = provider;
		growingFileView = indexing() ? {provider: provider, indexed: indexedFileCount()} : null;
		root.openCommandView(provider);
	}

	/** Lists files the index found since the file picker opened, so it never silently misses files still being indexed. */
	public function update():Void {
		var view = growingFileView;
		if (view == null) return;
		var indexed = indexedFileCount();
		if (indexed != view.indexed) {
			view.indexed = indexed;
			var entries = fileEntries();
			view.provider.entries.truncate(0);
			for (entry in entries) view.provider.entries.push(entry);
			view.provider.refresh();
		}
		if (!indexing()) growingFileView = null;
	}

	function indexing():Bool {
		for (project in workspace.projects) if (project.indexing()) return true;
		return false;
	}

	function indexedFileCount():Int {
		var count = 0;
		for (project in workspace.projects) count += project.fileCount();
		return count;
	}

	function fileEntries():Array<CommandViewEntry> {
		var entries:Array<CommandViewEntry> = [];
		var seen:Map<String, Bool> = [];
		// Merge overlapping indexes before ranking. The deepest project owns the
		// display path, independent of the order projects were opened.
		var projects = workspace.projects.copy();
		projects.sort(function(left, right) {
			var depth = right.root.length - left.root.length;
			return depth != 0 ? depth : Reflect.compare(left.root, right.root);
		});
		var recentSource = recentTabsSource;
		if (recentSource != null) {
			for (tab in recentSource.recentTabs(RECENT_TAB_LIMIT)) {
				var label = tab.label;
				var detail = tab.detail;
				var baseSearch = tab.searchText != null && tab.searchText.length > 0 ? tab.searchText : label + " " + detail;
				var search = baseSearch;
				if (tab.path != null && tab.path.length > 0) {
					var normalized = haxe.io.Path.normalize(StringTools.replace(tab.path, "\\", "/"));
					seen.set(normalized, true);
					var matched = false;
					for (project in projects) {
						var prefix = StringTools.endsWith(project.root, "/") ? project.root : project.root + "/";
						if (StringTools.startsWith(normalized, prefix)) {
							label = normalized.substring(prefix.length);
							var projectLabel = fileProjectLabel(project, projects);
							detail = detail.length > 0 ? projectLabel + " · " + detail : projectLabel;
							search = normalized + " " + projectLabel + " " + baseSearch;
							matched = true;
							break;
						}
					}
					if (!matched) { label = normalized; search = normalized + " " + baseSearch; }
				}
				entries.push(new CommandViewEntry(label, detail, RECENT_TAB_PREFIX + tab.id, tab.kind, search, "Open Tabs", 1));
			}
		}
		for (project in projects) {
			var projectLabel = fileProjectLabel(project, projects);
			for (node in project.files()) {
				// Project roots are already resolved by FileSystemService. Normalize
				// separators/dot segments lexically here; do not stat every indexed file.
				var path = haxe.io.Path.normalize(StringTools.replace(node.path, "\\", "/"));
				if (seen.exists(path)) continue;
				seen.set(path, true);
				var prefix = StringTools.endsWith(project.root, "/") ? project.root : project.root + "/";
				var relative = StringTools.startsWith(path, prefix) ? path.substring(prefix.length) : node.name;
				entries.push(new CommandViewEntry(relative, projectLabel, path, null, path + " " + projectLabel));
			}
		}
		return entries;
	}

	/** Shortest root suffix that distinguishes projects with matching names. */
	static function fileProjectLabel(project:workspace.Project, projects:Array<workspace.Project>):String {
		var parts = project.root.split("/"), start = parts.length - 1;
		while (start >= 0) {
			var label = parts.slice(start).join("/");
			var ambiguous = false;
			for (other in projects) {
				if (other.root == project.root) continue;
				if (other.root == label || StringTools.endsWith(other.root, "/" + label)) {
					ambiguous = true;
					break;
				}
			}
			if (!ambiguous) return label.length == 0 ? project.root : label;
			start--;
		}
		return project.root;
	}

	public function openPathCommandView(directory:Bool):Void {
		root.openCommandView(new CommandViewProvider(directory ? "Open Project: " : "Open File: ", [], function(query) {},
			function(entry, path, backwards) {
				root.closeCommandView();
				if (path.length > 0) openPath(path);
			}));
	}

	public function openCommandView():Void {
		var source = commandPaletteSource;
		var available = source == null
			? [for (command in commands.availableCommands(context)) commandEntry(command, "Other Commands")]
			: source.entries();
		var entries:Array<CommandViewEntry> = [];
		for (name in recentCommands)
			for (command in available)
				if (command.value == name) entries.push(paletteEntry(command, "Recently Used"));
		for (command in available)
			if (recentCommands.indexOf(command.value) < 0) entries.push(paletteEntry(command, "Other Commands"));
		root.openCommandView(new CommandViewProvider("> ",
			entries,
			function(query) {}, function(entry, query, backwards) {
				root.closeCommandView();
				if (entry != null) {
					rememberCommand(entry.value);
					if (source == null) commands.perform(entry.value, context);
					else source.perform(entry.value);
				}
			}));
	}

	function paletteEntry(entry:CommandViewEntry, section:String):CommandViewEntry {
		return new CommandViewEntry(entry.label, entry.detail, entry.value, entry.trailing, entry.searchText, section);
	}

	function commandEntry(command:Command, section:String):CommandViewEntry {
		var shortcuts = keymap.shortcutsFor(command.name);
		return new CommandViewEntry(command.description, "", command.name, shortcuts.join(", "),
			command.description + " " + command.name + " " + shortcuts.join(" "), section);
	}

	function rememberCommand(name:String):Void {
		recentCommands.remove(name);
		recentCommands.unshift(name);
		if (recentCommands.length > 5) recentCommands.pop();
	}

	public function openCompletionCommandView():Void {
		var view = context.activeView(), document = activeDocument(), selection = activeSelection();
		if (view == null || document == null || selection == null) return;
		var result = completions.request(document, selection.cursor), revision = document.buffer.stateId,
			entries = [for (item in result.items) new CommandViewEntry(item.label, item.detail, item.insertText)];
		if (entries.length == 0) return;
		root.openCommandView(new CommandViewProvider("Complete: ", entries, function(query) {}, function(entry, query, backwards) {
			root.closeCommandView();
			if (entry == null || activeDocument() != document || document.buffer.stateId != revision
				|| !selection.cursor.equals(result.replaceTo)) return;
			if (view.replaceRange(result.replaceFrom, result.replaceTo, entry.value)) view.cursorChanged();
		}));
	}

	public function openGoToLine():Void {
		if (activeDocument() == null) return;
		root.openCommandView(new CommandViewProvider("Go to Line: ", [], function(query) {}, function(entry, query, backwards) {
			var fields = query.split(":"), line = fields.length > 0 ? Std.parseInt(fields[0]) ?? 0 : 0,
				column = fields.length > 1 ? Std.parseInt(fields[1]) ?? 0 : 1, view = context.activeView();
			if (view != null && line > 0 && column > 0) {
				view.restoreCursor(line - 1, column - 1);
				view.cursorChanged();
			}
			root.closeCommandView();
		}));
	}

	public function openErrorLog():Void {
		var entries:Array<CommandViewEntry> = [];
		for (error in errors.entries)
			entries.unshift(new CommandViewEntry(error.source, error.message, error.source + ": " + error.message));
		root.openCommandView(new CommandViewProvider("Errors: ", entries, function(query) {}, function(entry, query, backwards) {
			root.closeCommandView();
		}));
	}

	function installCommands():Void {
		commands.add("files:open", context -> openFileCommandView());
		commands.add("commands:open", context -> openCommandView());
		commands.add("navigation:go-to-line", context -> openGoToLine(), hasDocument);
		commands.add("doc:complete-word", context -> openCompletionCommandView(), hasDocument);
		commands.add("layout:focus-left", context -> root.focusPane(-1, 0));
		commands.add("layout:focus-right", context -> root.focusPane(1, 0));
		commands.add("layout:focus-up", context -> root.focusPane(0, -1));
		commands.add("layout:focus-down", context -> root.focusPane(0, 1));
		commands.add("layout:move-tab-left", context -> root.moveActiveTab(-1, 0));
		commands.add("layout:move-tab-right", context -> root.moveActiveTab(1, 0));
		commands.add("layout:move-tab-up", context -> root.moveActiveTab(0, -1));
		commands.add("layout:move-tab-down", context -> root.moveActiveTab(0, 1));
		commands.add("layout:reorder-tab-left", context -> root.reorderActiveTab(-1));
		commands.add("layout:reorder-tab-right", context -> root.reorderActiveTab(1));
		commands.add("workbench:toggle-sidebar", context -> root.toggleSidebar());
		commands.add("workbench:show-errors", context -> openErrorLog());
		commands.add("workbench:show-problems", context -> openProblems());
		commands.add("workbench:clear-notifications", context -> root.getNotifications().clear());
		commands.addEditorAction("doc:duplicate-line", context -> context.requireView().duplicateLines(), hasDocument);
		commands.addEditorAction("doc:move-line-up", context -> context.requireView().moveLines(-1), hasDocument);
		commands.addEditorAction("doc:move-line-down", context -> context.requireView().moveLines(1), hasDocument);
		commands.addEditorAction("doc:delete-line", context -> context.requireView().deleteLines(), hasDocument);
		commands.addEditorAction("doc:join-lines", context -> context.requireView().joinLines(), hasDocument);
		commands.addEditorAction("doc:toggle-line-comment", context -> context.requireView().toggleLineComment(), hasDocument);
		commands.addEditorAction("doc:select-next-occurrence", context -> context.requireView().selectNextOccurrence(), hasDocument);
		keymap.addDirect(Platform.KEY_TAB, Platform.MOD_SHIFT, ["doc:unindent"]);
		keymap.addDirect(Platform.KEY_DOWN, Platform.MOD_ALT + Platform.MOD_SHIFT, ["doc:duplicate-line"]);
		keymap.addDirect(Platform.KEY_UP, Platform.MOD_ALT, ["doc:move-line-up"]);
		keymap.addDirect(Platform.KEY_DOWN, Platform.MOD_ALT, ["doc:move-line-down"]);
		keymap.addDirect(Platform.KEY_K, Platform.MOD_CTRL + Platform.MOD_SHIFT, ["doc:delete-line"]);
		keymap.addDirect(Platform.KEY_J, Platform.MOD_CTRL, ["doc:join-lines"]);
		keymap.addDirect(Platform.KEY_SLASH, Platform.MOD_CTRL, ["doc:toggle-line-comment"]);
		keymap.addDirect(Platform.KEY_D, Platform.MOD_CTRL, ["doc:select-next-occurrence"]);
		keymap.addDirect(Platform.KEY_P, Platform.MOD_CTRL, ["files:open"]);
		keymap.addDirect(Platform.KEY_P, Platform.MOD_CTRL + Platform.MOD_SHIFT, ["commands:open"]);
		keymap.addDirect(Platform.KEY_G, Platform.MOD_CTRL, ["navigation:go-to-line"]);
		keymap.addDirect(Platform.KEY_SPACE, Platform.MOD_CTRL, ["doc:complete-word"]);
		keymap.addDirect(Platform.KEY_LEFT, Platform.MOD_CTRL + Platform.MOD_ALT, ["layout:focus-left"]);
		keymap.addDirect(Platform.KEY_RIGHT, Platform.MOD_CTRL + Platform.MOD_ALT, ["layout:focus-right"]);
		keymap.addDirect(Platform.KEY_UP, Platform.MOD_CTRL + Platform.MOD_ALT, ["layout:focus-up"]);
		keymap.addDirect(Platform.KEY_DOWN, Platform.MOD_CTRL + Platform.MOD_ALT, ["layout:focus-down"]);
		keymap.addDirect(Platform.KEY_LEFT, Platform.MOD_CTRL + Platform.MOD_SHIFT + Platform.MOD_ALT, ["layout:move-tab-left"]);
		keymap.addDirect(Platform.KEY_RIGHT, Platform.MOD_CTRL + Platform.MOD_SHIFT + Platform.MOD_ALT, ["layout:move-tab-right"]);
		keymap.addDirect(Platform.KEY_UP, Platform.MOD_CTRL + Platform.MOD_SHIFT + Platform.MOD_ALT, ["layout:move-tab-up"]);
		keymap.addDirect(Platform.KEY_DOWN, Platform.MOD_CTRL + Platform.MOD_SHIFT + Platform.MOD_ALT, ["layout:move-tab-down"]);
		keymap.addDirect(Platform.KEY_PAGE_UP, Platform.MOD_CTRL, ["layout:reorder-tab-left"]);
		keymap.addDirect(Platform.KEY_PAGE_DOWN, Platform.MOD_CTRL, ["layout:reorder-tab-right"]);
		keymap.addDirect(Platform.KEY_B, Platform.MOD_CTRL, ["workbench:toggle-sidebar"]);
	}

	public function openProblems():Void root.showProblems();

	function activateProblem(problem:Problem):Void {
		var location = problem.location;
		if (location == null) {
			if (problem.actions.length > 0) commands.perform(problem.actions[0].command, context);
			return;
		}
		var view = root.openDocument(workspace.documents.open(location.path));
		view.selectRange(new editor.BufferPosition(location.line, location.column), new editor.BufferPosition(location.line, location.endColumn));
		view.cursorChanged();
	}

	function hasDocument(context:CommandContext):Bool
		return context.activeView() != null && context.activeView().getDocument() != null;

	function activeDocument():Null<Document> {
		var view = context.activeView();
		return view == null ? null : view.getDocument();
	}

	function activeSelection():Null<editor.BufferSelection> {
		var view = context.activeView();
		return view == null ? null : view.getSelection();
	}
}
