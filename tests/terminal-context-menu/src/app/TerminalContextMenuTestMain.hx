package app;

import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import ui.TerminalContextActions;
import workspace.service.WorkspaceTerminalProtocol.TerminalRecord;

private class TerminalFixture implements ui.TerminalPanel {
	public var stops = 0;
	public var closes = 0;
	public function new() {}
	public function poll():Void {}
	public function terminate(force:Bool):Void stops++;
	public function close():Void closes++;
	public function status():String return "running";
	public function workspaceName():Null<String> return null;
	public function columns():Int return 80;
	public function rows():Int return 24;
	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot
		return new haxeon.ui.widgets.text.Text("fixture terminal").build(context);
}

@:access(ui.ExosuitApp)
@:access(ui.TerminalTabs)
@:access(ui.CommandMenu)
class TerminalContextMenuTestMain {
	static function require(value:Bool, message:String):Void { if (!value) throw message; }
	static function item(items:Array<MenuItem>, key:String):MenuItem {
		for (entry in items) if (entry.key == "terminal-" + key) return entry;
		throw "missing terminal action " + key;
	}
	static function action(app:ui.ExosuitApp, key:String):MenuItem {
		var menu:ui.CommandMenu = cast app.contextMenu;
		var entries:Array<MenuItem> = cast menu.customItems;
		return item(entries,key);
	}
	/**
		The app restores and saves the window session under PRAGTICAL_PORTABLE, else the user's own state folder. A
		session left there by an earlier run brings its terminals back and duplicates the ones this test adds, so run in a
		fresh folder unless the caller gave one (scripts/test.sh does).
	**/
	static function isolateState():Null<String> {
		var given = Sys.getEnv("PRAGTICAL_PORTABLE");
		if (given != null && given.length > 0) return null;
		var base = Sys.getEnv("TEMP");
		if (base == null || base.length == 0) base = Sys.getEnv("TMPDIR");
		if (base == null || base.length == 0) base = "/tmp";
		var folder = base + "/exosuit-terminal-context-menu-" + Std.int(Sys.time() * 1000) + "-" + Std.random(1000000);
		sys.FileSystem.createDirectory(folder);
		Sys.putEnv("PRAGTICAL_PORTABLE", folder);
		return folder;
	}

	static function removeState(folder:Null<String>):Void {
		if (folder == null || !sys.FileSystem.exists(folder)) return;
		for (name in sys.FileSystem.readDirectory(folder)) {
			var path = folder + "/" + name;
			if (sys.FileSystem.isDirectory(path)) removeState(path); else sys.FileSystem.deleteFile(path);
		}
		sys.FileSystem.deleteDirectory(folder);
	}

	static function main():Int {
		var isolatedState = isolateState();
		var record:TerminalRecord = {id:"fixture", name:"Terminal 1", group:"work", cwd:"/tmp", instance:"test",
			state:"running", exitCode:0, available:true, revision:haxe.Int64.ofInt(1)};
		var calls:Array<String> = [];
		var run = function(action:String) { calls.push(action); };
		var running = TerminalContextActions.build(record, true, true, false, run);
		require(item(running,"stop").enabled && item(running,"close").enabled && item(running,"close").label=="Close Terminal", "running terminal lacked close action");
		require(![for (entry in running) entry.key].contains("terminal-restart"), "running terminal offered restart");
		for (entry in TerminalContextActions.build(record, true, false, false, run))
			if (["terminal-open","terminal-editor","terminal-panel"].indexOf(entry.key) < 0)
				require(!entry.enabled, "read-only terminal offered a mutation");
		for (entry in TerminalContextActions.build(record, true, true, true, run)) require(!entry.enabled, "busy catalog offered an action");
		record.state = "starting";
		require(item(TerminalContextActions.build(record,true,true,false,run),"close").enabled, "starting terminal lacked close action");
		record.state = "exited";
		require(item(TerminalContextActions.build(record,true,true,false,run),"restart").enabled,"ended terminal lacked restart");
		for (entry in TerminalContextActions.build(record,true,false,false,run))
			require(entry.key != "terminal-restart","read-only terminal offered restart");
		require(!item(TerminalContextActions.build(record,true,true,true,run),"restart").enabled,"busy terminal offered restart");
		record.state = "lost"; record.available = false;
		var lost = TerminalContextActions.build(record,true,true,false,run);
		require(item(lost,"close").enabled && ![for (entry in lost) entry.key].contains("terminal-stop") && ![for (entry in lost) entry.key].contains("terminal-open"),
			"lost terminal actions confused attachment, process state, and removal");
		item(lost,"restart").onSelect.call();
		item(lost,"close").onSelect.call();
		require(calls.join(",") == "restart,close", "lost terminal removal did not reach its action");

		var catalog:workspace.service.WorkspaceTerminalProtocol.TerminalCatalog = {
			instance:"restarted-daemon", groups:[], terminals:[record], next:null
		};
		require(TerminalContextActions.isCurrent(record,catalog,"restarted-daemon"), "retained terminal from an earlier daemon could not be managed");
		require(!TerminalContextActions.isCurrent(record,catalog,"previous-daemon"), "stale menu survived a daemon replacement");

		var rootGroup:workspace.service.WorkspaceProtocol.WorkspaceGroup = {id:"root",name:"Root",cwd:"/tmp",revision:1};
		var childGroup:workspace.service.WorkspaceProtocol.WorkspaceGroup = {id:"child",name:"Child",cwd:null,parent:"root",revision:1};
		catalog.workspaceRoot = "/tmp"; catalog.groups = [rootGroup,childGroup];
		var agentCatalog:workspace.service.WorkspaceAgentProtocol.AgentCatalog = {instance:"restarted-daemon",root:"/tmp",records:[],status:"ready"};
		require(!ui.GroupContextActions.canParent("root","child",catalog.groups) && !ui.GroupContextActions.canParent("child","child",catalog.groups),
			"group move picker allowed a cycle");
		require(ui.GroupContextActions.canParent("child",null,catalog.groups), "group could not move to top level");
		require(!ui.GroupContextActions.empty("root",catalog,agentCatalog) && !ui.GroupContextActions.empty("work",catalog,agentCatalog),
			"group removal ignored a child or terminal");
		require(!ui.GroupContextActions.empty("child",catalog,null) && ui.GroupContextActions.empty("child",catalog,agentCatalog),
			"group removal did not require a complete empty projection");

		var fonts = haxeon.ui.FontCollection.create();
		fonts.add(testing.TestFonts.sans());
		TerminalRestartTests.run(fonts);
		try TerminalInputFailureTests.run(fonts) catch (e:Dynamic) { Sys.println("INPUT FAILURE TEST FAIL: " + Std.string(e) + haxe.CallStack.toString(haxe.CallStack.exceptionStack())); Sys.exit(1); }
		try { TerminalControlNoticeTests.run(fonts); TerminalControlNoticeTests.runInApp(fonts); TerminalControlNoticeTests.runTwoViews(); } catch (e:Dynamic) { Sys.println("NOTICE TEST FAIL: " + Std.string(e) + haxe.CallStack.toString(haxe.CallStack.exceptionStack())); Sys.exit(1); }
		var app = new ui.ExosuitApp(fonts, ui.ExosuitPalette.theme(false), null, null, null, null, false,
			function(_, _, _) return new TerminalFixture());
		var firstPanel = new TerminalFixture(), secondPanel = new TerminalFixture();
		var first = new ui.UiTerminalTab("first", "First", "/tmp", firstPanel);
		var second = new ui.UiTerminalTab("second", "Second", "/tmp", secondPanel);
		app.host.panelTerminals.push(first); app.host.panelTerminals.push(second);
		app.host.activePanelTerminalIndex = 1;
		app.terminalTabs.openTerminalPanel();
		var root = app.submit(new LayoutFrame(900,600));
		var header:haxeon.ui.core.RenderNode = null;
		root.walk(function(node) {
			if (node.semantics != null && node.semantics.role == haxeon.ui.semantics.Semantics.AccessibilityRole.Tab && node.semantics.label == "First") header = node;
		});
		require(header != null, "missing terminal tab header");
		var bounds = header.globalBounds();
		app.ui.pointerDown(bounds.x + bounds.width / 2,bounds.y + bounds.height / 2,1);
		app.ui.pointerUp(bounds.x + bounds.width / 2,bounds.y + bounds.height / 2,1);
		require(app.contextMenu != null, "terminal tab right-click did not open resource actions");
		var event = new UiEvent(UiEventKind.PointerDown, root.id,100,100,0,0,1);
		action(app,"rename").onSelect.call();
		app.host.commandView.textInput("Renamed");
		app.host.commandView.keyPressed(platform.Platform.KEY_ENTER,0);
		require(first.title == "Renamed" && second.title == "Second", "rename targeted the active terminal instead of the clicked terminal");
		app.terminalTabs.showTerminalContextMenu(first,event);
		action(app,"editor").onSelect.call();
		require(app.host.terminalPaneFor(first) != null && app.host.panelTerminals.indexOf(first) < 0 && firstPanel.closes == 0,
			"move to editor duplicated or closed the terminal");
		app.terminalTabs.showTerminalContextMenu(first,event);
		action(app,"panel").onSelect.call();
		require(app.host.terminalPaneFor(first) == null && app.host.panelTerminals.indexOf(first) >= 0 && firstPanel.closes == 0,
			"move to panel duplicated or closed the terminal");
		app.terminalTabs.showTerminalContextMenu(first,event);
		action(app,"stop").onSelect.call();
		require(firstPanel.stops == 1 && secondPanel.stops == 0, "stop targeted a different terminal");
		app.host.activePanelTerminalIndex = app.host.panelTerminals.indexOf(second);
		app.terminalTabs.showTerminalContextMenu(first,event);
		action(app,"close").onSelect.call();
		require(firstPanel.closes == 1 && firstPanel.stops == 2 && secondPanel.closes == 0 && app.host.panelTerminals.indexOf(first) < 0 && app.host.activePanelTerminal() == second,
			"closing a view affected a different terminal");
		TerminalCloseTests.run(app);
		testActiveTerminalCloseAndArchiveCommands(app);
		CopySessionGuidTests.run(app);
		testQuickOpenRecentTabSwitching(app);
		testCtrlKPWorkspaceSwitcher(app);
		testCopyActiveFilePath(app);
		testCloseToRightAndMarkdownPreview(app);
		app.dispose();
		fonts.dispose();
		Sys.println("PASS: terminal action permissions, lifecycle states, clicked targets, rename, placement, stop and close");
		removeState(isolatedState);
		return 0;
	}

	static function testCloseToRightAndMarkdownPreview(app:ui.ExosuitApp):Void {
		// Create 3 documents in the active pane: A, B (Markdown), C (keep C clean so Close All to the Right closes it immediately).
		var docA = app.application.documents.createUntitled();
		var docB = app.application.documents.createUntitled();
		docB.buffer.replaceAllText("# Heading\n\n---\n\n- [x] Done\n- [ ] Todo");
		docB.setPath(haxe.io.Path.join([Sys.getCwd(), "README.md"]));
		var docC = app.application.documents.createUntitled();
		app.host.openDocument(docA);
		app.host.openDocument(docB);
		app.host.openDocument(docC);
		var pane = app.host.activePane;
		var baseCount = pane.items.length;
		require(baseCount >= 3, "expected at least 3 open tabs");

		// Activate docB (middle tab): "Close All to the Right" must be valid and close docC only.
		app.host.activateTab(docB, pane.id);
		require(app.application.commands.isValid("root:close-to-right", app.application.context),
			"root:close-to-right should be valid when a tab exists to the right");
		// Command palette exposes Close All to the Right and Markdown preview commands.
		var paletteNames = [for (entry in app.paletteEntries()) entry.label];
		require(paletteNames.indexOf("Close All to the Right") >= 0, "Close All to the Right missing from command palette");
		require(paletteNames.indexOf("Markdown: Open Preview") >= 0, "Markdown: Open Preview missing from command palette");
		require(paletteNames.indexOf("Markdown: Open Preview to the Side") >= 0, "Markdown: Open Preview to the Side missing from command palette");

		// Execute Close All to the Right via command registry: docC closes, docA and docB remain.
		require(app.application.commands.perform("root:close-to-right", app.application.context),
			"root:close-to-right command failed");
		require(pane.items.length == baseCount - 1, "Close All to the Right did not close the rightmost tab");
		require(!app.application.commands.isValid("root:close-to-right", app.application.context),
			"root:close-to-right should be disabled on the rightmost tab");

		// Open Markdown Preview in the current pane via command palette command.
		require(app.application.commands.perform("markdown:open-preview", app.application.context),
			"markdown:open-preview command failed");
		var previewTab = app.activeMarkdownPreview();
		require(previewTab != null && previewTab.document == docB, "Markdown preview tab did not activate for docB");
		var preview:ui.UiMarkdownPreviewTab = cast previewTab;
		var revBefore = preview.revision.value;
		var endSel = new editor.BufferSelection(docB.buffer.endPosition(), docB.buffer.endPosition());
		docB.buffer.insert(endSel, "\n\nLive edit!");
		require(preview.revision.value > revBefore && preview.markdownText().indexOf("Live edit!") >= 0,
			"Markdown preview did not observe live buffer edit");
		app.submit(new haxeon.ui.LayoutFrame(900, 600));

		// Open Source jumps back to docB, and Open Preview to the Side splits into a second pane.
		require(app.application.commands.perform("markdown:open-source", app.application.context),
			"markdown:open-source command failed");
		require(app.host.activeDocument() == docB, "markdown:open-source did not focus source document");
		require(app.application.commands.perform("markdown:open-preview-to-side", app.application.context),
			"markdown:open-preview-to-side command failed");
		require(app.host.panes.length >= 2 && app.activeMarkdownPreview() != null,
			"markdown:open-preview-to-side did not open preview in a side pane");
		app.submit(new haxeon.ui.LayoutFrame(900, 600));
		MarkdownPreviewPerfProbe.run(app);
		Sys.println("PASS: Close All to the Right and Markdown Preview commands/live updates");
	}

	static function testQuickOpenRecentTabSwitching(app:ui.ExosuitApp):Void {
		// Open 7 distinct documents plus an editor terminal tab (8 tabs total, > 5) and visit them in order.
		var docs:Array<editor.Document> = [];
		for (i in 0...7) {
			var doc = app.application.documents.createUntitled();
			doc.setPath(haxe.io.Path.join([Sys.getCwd(), "recent-tab-" + i + ".hx"]));
			app.host.openDocument(doc);
			docs.push(doc);
		}
		var termView = new TerminalFixture();
		var termTab = new ui.UiTerminalTab("qo-term-1", "Deploy Release Terminal", "/tmp", termView);
		app.host.attachTerminal(termTab);
		var pane = app.host.activePane;
		// Visit in order: docs[0], docs[1], termTab, docs[2], docs[3], docs[4], docs[5], docs[6] (active).
		app.host.activateTab(docs[0], pane.id);
		app.host.activateTab(docs[1], pane.id);
		app.host.activateEditorTab("terminal:" + termTab.id, pane.id);
		for (i in 2...7) app.host.activateTab(docs[i], pane.id);
		require(app.host.activeDocument() == docs[6], "expected docs[6] active before Quick Open");

		// All open tabs in the current workspace (not capped at 5) are returned in MRU descending order.
		var allRecent = app.host.recentOpenTabs(0);
		require(allRecent.length >= 7, "expected at least 7 open tabs in MRU list, got " + allRecent.length);
		var expectedOrder:Array<String> = [
			"doc:" + docs[5].id, "doc:" + docs[4].id, "doc:" + docs[3].id, "doc:" + docs[2].id,
			"terminal:" + termTab.id, "doc:" + docs[1].id, "doc:" + docs[0].id
		];
		for (i in 0...expectedOrder.length) {
			require(allRecent[i].key == expectedOrder[i],
				"open tab " + i + " out of MRU order: expected " + expectedOrder[i] + ", got " + allRecent[i].key);
		}

		// Quick Open places all open tabs BEFORE any workspace files.
		app.application.openFileCommandView();
		require(app.host.isCommandViewActive(), "Ctrl+P did not open Quick Open");
		var seenNonTab = false;
		var openTabCount = 0;
		for (entry in app.host.commandView.results) {
			var isTab = StringTools.startsWith(entry.value, controller.WorkbenchController.RECENT_TAB_PREFIX);
			if (isTab) {
				require(!seenNonTab, "open tab appeared after workspace files in Quick Open");
				openTabCount++;
			} else {
				seenNonTab = true;
			}
		}
		require(openTabCount >= 7, "Quick Open did not include all open tabs before files: " + openTabCount);
		app.host.commandView.close(true);

		// 1. Ctrl+P | Enter swaps to 1st previously active tab (docs[5]), and again swaps back to docs[6].
		app.application.openFileCommandView();
		app.host.commandViewKeyPressed(platform.Platform.KEY_ENTER, 0);
		require(app.host.activeDocument() == docs[5], "Ctrl+P | Enter did not swap to docs[5]");
		app.application.openFileCommandView();
		app.host.commandViewKeyPressed(platform.Platform.KEY_ENTER, 0);
		require(app.host.activeDocument() == docs[6], "Second Ctrl+P | Enter did not swap back to docs[6]");

		// 2. Ctrl+P | Down | Enter goes to 2nd oldest previous tab (docs[4]: current=docs[6], 1st=docs[5], 2nd=docs[4]).
		app.application.openFileCommandView();
		app.host.commandViewKeyPressed(platform.Platform.KEY_DOWN, 0);
		app.host.commandViewKeyPressed(platform.Platform.KEY_ENTER, 0);
		require(app.host.activeDocument() == docs[4], "Ctrl+P | Down | Enter did not switch to 2nd previous tab docs[4]");

		// 3. Repeated Ctrl+P in the UI cycles through open tabs without arrow keys, then Enter activates.
		// Current is docs[4]; MRU order starts with [docs[6], docs[5], docs[3], docs[2], termTab, docs[1], docs[0]].
		app.application.openFileCommandView();
		var frame = new haxeon.ui.LayoutFrame(900, 600);
		app.submit(frame);
		app.submit(frame);
		// Index 0 = docs[6]; 2x Ctrl+P -> index 2 = docs[3].
		app.ui.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, haxeon.ui.core.UiKey.P, haxeon.ui.core.UiEvent.UiModifier.Control);
		app.submit(frame);
		app.ui.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, haxeon.ui.core.UiKey.P, haxeon.ui.core.UiEvent.UiModifier.Control);
		app.submit(frame);
		app.ui.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown, haxeon.ui.core.UiKey.Enter);
		require(app.host.activeDocument() == docs[3], "Ctrl+P cycling without arrow keys did not activate docs[3]");

		// 4. Searching in Quick Open matches non-file tab titles (terminal) and activates them on Enter.
		app.application.openFileCommandView();
		app.host.commandView.setQuery("Deploy Release");
		require(app.host.commandView.results.length >= 1
			&& StringTools.startsWith(app.host.commandView.results[0].value, controller.WorkbenchController.RECENT_TAB_PREFIX)
			&& app.host.commandView.results[0].label == "Deploy Release Terminal",
			"Quick Open search did not match terminal tab title");
		app.host.commandViewKeyPressed(platform.Platform.KEY_ENTER, 0);
		require(ui.UiEditorTabs.terminal(app.host.activeTab()) == termTab,
			"Quick Open search + Enter did not activate the matching terminal tab");

		// 5. Searching for a document tab title activates the document tab.
		app.application.openFileCommandView();
		app.host.commandView.setQuery("recent-tab-0");
		require(app.host.commandView.results.length >= 1
			&& StringTools.startsWith(app.host.commandView.results[0].value, controller.WorkbenchController.RECENT_TAB_PREFIX),
			"Quick Open search did not match open document tab beyond the 5th MRU slot");
		app.host.commandViewKeyPressed(platform.Platform.KEY_ENTER, 0);
		require(app.host.activeDocument() == docs[0],
			"Quick Open search + Enter did not activate docs[0]");

		Sys.println("PASS: Ctrl+P Quick Open all-tabs MRU ordering, tab+file search, swap, Down-arrow selection, and Ctrl+P cycling");
	}

	static function testActiveTerminalCloseAndArchiveCommands(app:ui.ExosuitApp):Void {
		// Shortcut policy allows both terminal:close and terminal:archive.
		require(ui.TerminalShortcutPolicy.allows("terminal:close"), "terminal:close blocked by TerminalShortcutPolicy");
		require(ui.TerminalShortcutPolicy.allows("terminal:archive"), "terminal:archive blocked by TerminalShortcutPolicy");

		// 1. Local active terminal: terminal:close terminates and closes it; terminal:archive is disabled.
		var localPanel = new TerminalFixture();
		var localTab = new ui.UiTerminalTab("local-close-cmd", "Local Close", "/tmp", localPanel);
		app.host.attachTerminal(localTab);
		var localPaletteNames = [for (entry in app.paletteEntries()) entry.label];
		require(localPaletteNames.indexOf("Close Terminal") >= 0, "Close Terminal missing from command palette");
		require(app.application.commands.isValid("terminal:close", app.application.context),
			"terminal:close should be valid for an active local terminal");
		require(!app.application.commands.isValid("terminal:archive", app.application.context),
			"terminal:archive should be disabled for a local non-catalog terminal");
		require(app.application.commands.perform("terminal:close", app.application.context),
			"terminal:close command failed on local terminal");
		require(localTab.disposed && localPanel.stops == 1 && localPanel.closes == 1,
			"terminal:close did not terminate and dispose local terminal");

		// 2. Remote/workspace active terminals: terminal:archive archives and closes the tab; terminal:close forgets and closes the tab.
		var pair = std.rpc.MemoryTransport.pair(), clock = function() return Sys.time() * 1000;
		var connection = new std.rpc.RpcConnection(pair.client, new workspace.transport.ClockTimeSource(clock));
		var server = new std.rpc.RpcConnection(pair.server, new workspace.transport.ClockTimeSource(clock));
		var endpoint = new testing.TestEndpoint(connection);
		endpoint.root = "/tmp"; endpoint.generation = "owner"; endpoint.events = false;
		endpoint.grants = [
			workspace.service.WorkspaceTerminalProtocol.READ,
			workspace.service.WorkspaceTerminalProtocol.CONTROL,
			workspace.service.WorkspaceTerminalProtocol.CATALOG,
			workspace.service.WorkspaceProtocol.ARCHIVE
		];
		var client = new workspace.client.RpcWorkspaceWorkbenchClient(endpoint, clock);
		var recArchive:TerminalRecord = {id: "cmd-archive", name: "Archive Me", group: "work", cwd: "/tmp", workspaceRoot: "/tmp", instance: "owner",
			state: "running", exitCode: 0, available: true, revision: haxe.Int64.ofInt(1)};
		var recClose:TerminalRecord = {id: "cmd-close", name: "Close Me", group: "work", cwd: "/tmp", workspaceRoot: "/tmp", instance: "owner",
			state: "running", exitCode: 0, available: true, revision: haxe.Int64.ofInt(1)};
		var records = [recArchive, recClose];
		var archivedId = "";
		var closedId = "";
		server.register(workspace.service.WorkspaceTerminalProtocol.LIST, function(_, ctx) ctx.respond({
			instance: "owner", workspaceRoot: "/tmp", terminals: records, next: null,
			groups: [{id: "work", name: "Work", cwd: "/tmp", revision: 1}]
		}));
		server.register(workspace.service.WorkspaceTerminalProtocol.RENAME, function(q, ctx) {
			if (q.archived == true) {
				archivedId = q.id;
				recArchive.archived = true;
				recArchive.revision = haxe.Int64.ofInt(2);
			}
			ctx.respond(recArchive);
		});
		server.register(workspace.service.WorkspaceTerminalProtocol.FORGET, function(q, ctx) {
			closedId = q.id;
			records = records.filter(function(r) return r.id != q.id);
			ctx.respond({workspace: "workspace", instance: "owner", id: q.id});
		});
		function pump():Void { for (_ in 0...4) { server.poll(); connection.poll(); } }
		client.poll(); client.refreshTerminals(true); pump();
		app.attachWorkbench(client);

		var archView = new TerminalFixture();
		var archTab = new ui.UiTerminalTab("cmd-arch-tab", "Archive Me", "/tmp", archView, true, recArchive.id, "/tmp");
		archTab.retainOnClose = true;
		app.host.attachTerminal(archTab);
		var remotePaletteNames = [for (entry in app.paletteEntries()) entry.label];
		require(remotePaletteNames.indexOf("Close Terminal") >= 0, "Close Terminal missing from command palette for remote terminal");
		require(remotePaletteNames.indexOf("Archive Terminal") >= 0, "Archive Terminal missing from command palette for remote terminal");
		require(app.application.commands.isValid("terminal:archive", app.application.context),
			"terminal:archive should be valid for an active remote terminal");
		require(app.application.commands.perform("terminal:archive", app.application.context),
			"terminal:archive command failed");
		pump();
		require(archivedId == recArchive.id && archTab.disposed && archView.closes == 1,
			"terminal:archive did not archive and close the active remote terminal");

		var closeView = new TerminalFixture();
		var closeTab = new ui.UiTerminalTab("cmd-close-tab", "Close Me", "/tmp", closeView, true, recClose.id, "/tmp");
		closeTab.retainOnClose = true;
		app.host.attachTerminal(closeTab);
		require(app.application.commands.isValid("terminal:close", app.application.context),
			"terminal:close should be valid for an active remote terminal");
		require(app.application.commands.perform("terminal:close", app.application.context),
			"terminal:close command failed on remote terminal");
		pump();
		require(closedId == recClose.id && closeTab.disposed && closeView.closes == 1,
			"terminal:close did not forget and close the active remote terminal");

		app.detachWorkbench(client);
		client.dispose();
		connection.close();
		server.close();
		Sys.println("PASS: terminal:close and terminal:archive commands work for active local and workspace terminals");
	}

	static function testCtrlKPWorkspaceSwitcher(app:ui.ExosuitApp):Void {
		require(ui.TerminalShortcutPolicy.allows("workspace:switch"), "workspace:switch blocked by TerminalShortcutPolicy");
		var active = app.application.activeContext;
		var cwd = Sys.getCwd();
		// Seed 3 workspaces in MRU order: ws-current (active), ws-last (last active), ws-older.
		active.recent.truncate(0);
		active.updateWorkspace("ws-current", "Current WS", [cwd]);
		active.recent.push(new workspace.ContextInfo(active.machineId, "ws-last", "", "Last Active WS", "Last Active WS", cwd));
		active.recent.push(new workspace.ContextInfo(active.machineId, "ws-older", "", "Older WS", "Older WS", cwd));
		var frame = new haxeon.ui.LayoutFrame(900, 600);
		app.submit(frame);

		// 1. Ctrl+K then P opens the Workspace Switcher with current at index 0 and last active at index 1 pre-selected.
		app.ui.key(UiEventKind.KeyDown, haxeon.ui.core.UiKey.K, haxeon.ui.core.UiEvent.UiModifier.Control);
		require(app.pendingCtrlKChord && !app.host.isCommandViewActive(), "Ctrl+K did not arm chord");
		app.ui.key(UiEventKind.KeyDown, haxeon.ui.core.UiKey.P);
		// Trailing TextInput("p") right after Ctrl+K P must be swallowed.
		app.ui.text(UiEventKind.TextInput, "p");
		require(!app.pendingCtrlKChord && app.host.isCommandViewActive(), "Ctrl+K P did not open Workspace Switcher");
		require(app.host.commandView.query == "", "Ctrl+K P leaked 'p' into switcher query: " + app.host.commandView.query);
		var results = app.host.commandView.results;
		require(results.length >= 3 && results[0].value == "ws:ws-current" && results[1].value == "ws:ws-last" && results[2].value == "ws:ws-older",
			"Workspace switcher order wrong: " + [for (r in results) r.value].join(", "));
		// Previous most recently active workspace (index 1) must be selected immediately on open.
		var selIdx = app.host.commandView.selected;
		require(selIdx == 1 && results[selIdx].value == "ws:ws-last",
			"Ctrl+K P did not pre-select previous most recently active workspace (selected=" + selIdx + ")");
		// Down-arrow advances to index 2 (older workspace); Up-arrow returns to index 1.
		app.host.commandViewKeyPressed(platform.Platform.KEY_DOWN, 0);
		require(app.host.commandView.selected == 2 && results[app.host.commandView.selected].value == "ws:ws-older",
			"Ctrl+K P + Down did not select older workspace");
		app.host.closeCommandView();

		// 2. Ctrl+K then Ctrl+P also opens the Workspace Switcher with previous most recently active pre-selected.
		app.ui.key(UiEventKind.KeyDown, haxeon.ui.core.UiKey.K, haxeon.ui.core.UiEvent.UiModifier.Control);
		app.ui.key(UiEventKind.KeyDown, haxeon.ui.core.UiKey.P, haxeon.ui.core.UiEvent.UiModifier.Control);
		require(app.host.isCommandViewActive() && app.host.commandView.selected == 1
			&& app.host.commandView.results[1].value == "ws:ws-last",
			"Ctrl+K Ctrl+P did not open Workspace Switcher with last active pre-selected");
		app.host.closeCommandView();

		// 3. Single-workspace case keeps index 0 selected.
		active.recent.truncate(0);
		active.updateWorkspace("ws-current", "Current WS", [cwd]);
		app.contexts.openWorkspaceSwitcher();
		require(app.host.isCommandViewActive() && app.host.commandView.results.length == 1
			&& app.host.commandView.selected == 0 && app.host.commandView.results[0].value == "ws:ws-current",
			"Single-workspace switcher did not keep current workspace selected");
		app.host.closeCommandView();

		// 4. Ctrl+K then Escape cancels the chord without opening the switcher.
		app.ui.key(UiEventKind.KeyDown, haxeon.ui.core.UiKey.K, haxeon.ui.core.UiEvent.UiModifier.Control);
		app.ui.key(UiEventKind.KeyDown, haxeon.ui.core.UiKey.Escape);
		require(!app.pendingCtrlKChord && !app.host.isCommandViewActive(), "Ctrl+K Escape did not cancel chord cleanly");

		Sys.println("PASS: Ctrl+K P / Ctrl+K Ctrl+P workspace switcher lists workspaces in MRU order with last active pre-selected");
	}

	static function testCopyActiveFilePath(app:ui.ExosuitApp):Void {
		var copied:Array<String> = [];
		app.copyPathWriter = function(value) copied.push(value);

		// 1. Untitled document with no path: command is disabled.
		var untitled = app.application.documents.createUntitled();
		app.host.openDocument(untitled);
		require(!app.application.commands.isValid("file:copy-path", app.application.context),
			"file:copy-path should be disabled for an untitled document");

		// 2. File-backed document: command appears in palette, is enabled, and copies its path.
		var filePath = haxe.io.Path.join([Sys.getCwd(), "README.md"]);
		var doc = app.application.documents.createUntitled();
		doc.setPath(filePath);
		app.host.openDocument(doc);
		var paletteNames = [for (entry in app.paletteEntries()) entry.label];
		require(paletteNames.indexOf("Copy Path of Active File") >= 0, "Copy Path of Active File missing from command palette");
		require(app.application.commands.isValid("file:copy-path", app.application.context),
			"file:copy-path should be enabled for a file-backed document");
		require(app.application.commands.perform("file:copy-path", app.application.context),
			"file:copy-path command failed on document tab");
		require(copied.length == 1 && copied[0] == filePath, "file:copy-path copied wrong path: " + Std.string(copied));

		// 3. Markdown preview tab of a file-backed document: also copies the file path.
		require(app.application.commands.perform("markdown:open-preview", app.application.context),
			"markdown:open-preview failed");
		require(app.application.commands.isValid("file:copy-path", app.application.context),
			"file:copy-path should be enabled for a Markdown preview tab");
		require(app.application.commands.perform("file:copy-path", app.application.context),
			"file:copy-path command failed on Markdown preview tab");
		require(copied.length == 2 && copied[1] == filePath, "file:copy-path on preview copied wrong path: " + Std.string(copied));

		// 4. Terminal tab: command is disabled.
		var termTab = new ui.UiTerminalTab("copy-path-term", "Term", "/tmp", new TerminalFixture());
		app.host.attachTerminal(termTab);
		require(!app.application.commands.isValid("file:copy-path", app.application.context),
			"file:copy-path should be disabled for a terminal tab");
		app.terminalTabs.closeTerminalView(termTab);
		app.copyPathWriter = null;
		Sys.println("PASS: file:copy-path copies active file path for file view tabs and disables on untitled/terminal tabs");
	}
}
