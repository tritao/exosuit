package app;

import haxe.Int64;
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import haxeon.ui.LayoutFrame;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import testing.TestEndpoint;
import ui.ExosuitApp;
import ui.TerminalContextActions;
import ui.UiEditorTab;
import ui.UiEditorTabs;
import workspace.client.RpcWorkspaceWorkbenchClient;
import workspace.client.SessionGuid;
import workspace.client.SessionIdDetector;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;

@:access(ui.ExosuitApp)
@:access(ui.AgentTabs)
@:access(ui.WorkbenchActions)
@:access(ui.CommandMenu)
class CopySessionGuidTests {
	static function require(ok:Bool, message:String):Void {
		if (!ok) throw message;
	}

	static function findMenuItem(items:Array<MenuItem>, key:String):Null<MenuItem> {
		for (item in items) if (item.key == key) return item;
		return null;
	}

	static function makeAgent(provider:Null<String>, thread:String):AgentRecord return {
		id: "a-" + (provider == null ? "default" : provider),
		name: "Session",
		group: "work",
		cwd: "/w",
		thread: thread,
		state: "idle",
		turn: null,
		workspaceRoot: "/w",
		provider: provider
	};

	static function makeTerminal(id:String, provider:Null<String>, session:Null<String>, state:String = "running"):TerminalRecord return {
		id: id,
		name: "Term " + id,
		group: "work",
		cwd: "/w",
		instance: "owner",
		state: state,
		exitCode: 0,
		available: true,
		revision: Int64.ofInt(1),
		workspaceRoot: "/w",
		agentProvider: provider,
		agentSession: session
	};

	public static function run(app:ExosuitApp):Void {
		// 1. SessionGuid resolution for Agent Chat sessions across all providers.
		require(SessionGuid.fromAgent(null) == null, "null AgentRecord should resolve to null GUID");
		require(SessionGuid.fromAgent(makeAgent("codex", "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")) == "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
			"Codex chat thread GUID did not resolve");
		require(SessionGuid.fromAgent(makeAgent("claude", "11111111-2222-3333-4444-555555555555")) == "11111111-2222-3333-4444-555555555555",
			"Claude chat thread GUID did not resolve");
		require(SessionGuid.fromAgent(makeAgent("antigravity", "6995022c-b63e-4973-b66b-8fc23d073e7e")) == "6995022c-b63e-4973-b66b-8fc23d073e7e",
			"Antigravity chat thread GUID did not resolve");
		require(SessionGuid.fromAgent(makeAgent("opencode", "ses_2f8e9a1b-4c5d-6e7f-8a9b-0c1d2e3f4a5b")) == "ses_2f8e9a1b-4c5d-6e7f-8a9b-0c1d2e3f4a5b",
			"OpenCode chat thread GUID did not resolve");
		require(SessionGuid.fromAgent(makeAgent(null, "legacy-codex-thread-01")) == "legacy-codex-thread-01",
			"Legacy (null provider) Codex thread GUID did not resolve");
		require(SessionGuid.fromAgent(makeAgent("pi", "C:\\Users\\corbi\\.pi\\agent\\sessions\\proj\\2026-12-15T12-00-00-000Z_22222222-3333-4444-5555-666666666666.jsonl"))
			== "22222222-3333-4444-5555-666666666666", "Pi Windows session file path did not extract GUID");
		require(SessionGuid.fromAgent(makeAgent("pi", "/home/u/.pi/agent/sessions/proj/2026-12-15T12-00-00-000Z_33333333-4444-5555-6666-777777777777.jsonl"))
			== "33333333-4444-5555-6666-777777777777", "Pi POSIX session file path did not extract GUID");
		require(SessionGuid.fromAgent(makeAgent("pi", "/home/u/.pi/agent/sessions/proj/session-42.jsonl")) == "session-42",
			"Pi plain session file stem did not extract ID");
		require(SessionGuid.fromAgent(makeAgent("codex", "")) == null, "Empty chat thread should resolve to null");
		require(SessionGuid.fromAgent(makeAgent("codex", "   ")) == null, "Whitespace chat thread should resolve to null");
		require(SessionGuid.fromAgent(makeAgent("claude", "bad;rm -rf /")) == null, "Invalid chat thread should be rejected");

		// 2. SessionGuid resolution for agent-harness vs plain shell terminals.
		var plainShell = makeTerminal("t-shell", null, null);
		var plainWithStraySession = makeTerminal("t-shell-stray", null, "11111111-2222-3333-4444-555555555555");
		var agyReady = makeTerminal("t-agy", "antigravity", "6995022c-b63e-4973-b66b-8fc23d073e7e");
		var codexPending = makeTerminal("t-codex-new", "codex", null);
		var badAgentTerm = makeTerminal("t-bad", "claude", "bad;id");
		require(!SessionGuid.isAgentTerminal(null) && !SessionGuid.isAgentTerminal(plainShell), "Plain shell must not be treated as agent terminal");
		require(SessionGuid.fromTerminal(plainShell) == null && SessionGuid.fromTerminal(plainWithStraySession) == null,
			"Plain shell must never yield a session GUID");
		require(SessionGuid.isAgentTerminal(agyReady) && SessionGuid.fromTerminal(agyReady) == "6995022c-b63e-4973-b66b-8fc23d073e7e",
			"Agent terminal GUID did not resolve");
		require(SessionIdDetector.normalize(SessionGuid.fromTerminal(agyReady)) == "6995022c-b63e-4973-b66b-8fc23d073e7e",
			"Resolved terminal GUID must pass SessionIdDetector.normalize");
		require(SessionGuid.isAgentTerminal(codexPending) && SessionGuid.fromTerminal(codexPending) == null,
			"Unassigned agent terminal should resolve to null GUID");
		require(SessionGuid.isAgentTerminal(badAgentTerm) && SessionGuid.fromTerminal(badAgentTerm) == null,
			"Invalid agent terminal GUID should be rejected");

		// 3. TerminalContextActions.build menu rules.
		var calls:Array<String> = [];
		var runAction = function(action:String) calls.push(action);
		require(findMenuItem(TerminalContextActions.build(plainShell, true, true, false, runAction), "terminal-copy-guid") == null,
			"Plain shell terminal must not show Copy Session Guid");
		require(findMenuItem(TerminalContextActions.build(plainShell, true, true, false, runAction, true), "terminal-copy-guid") == null,
			"Archived plain shell terminal must not show Copy Session Guid");

		var agyMenu = TerminalContextActions.build(agyReady, true, true, false, runAction);
		var agyCopy = findMenuItem(agyMenu, "terminal-copy-guid");
		require(agyCopy != null && agyCopy.label == "Copy Session Guid" && agyCopy.enabled,
			"Agent-harness terminal with GUID must show enabled Copy Session Guid");
		if (agyCopy != null && agyCopy.onSelect != null) agyCopy.onSelect.call();
		require(calls.join(",") == "copy-guid", "Clicking terminal Copy Session Guid did not fire copy-guid action");

		// Read-only, busy, and archived agent terminals keep Copy Session Guid enabled when GUID is known.
		var roCopy = findMenuItem(TerminalContextActions.build(agyReady, true, false, false, runAction), "terminal-copy-guid");
		var busyCopy = findMenuItem(TerminalContextActions.build(agyReady, true, true, true, runAction), "terminal-copy-guid");
		var archCopy = findMenuItem(TerminalContextActions.build(agyReady, true, true, false, runAction, true), "terminal-copy-guid");
		require(roCopy != null && roCopy.enabled && busyCopy != null && busyCopy.enabled && archCopy != null && archCopy.enabled,
			"Copy Session Guid should stay enabled for read-only, busy, and archived agent terminals with a GUID");

		// Agent-harness terminal without a GUID yet shows disabled Copy Session Guid and does not invoke run.
		calls = [];
		var pendingCopy = findMenuItem(TerminalContextActions.build(codexPending, true, true, false, runAction), "terminal-copy-guid");
		require(pendingCopy != null && pendingCopy.label == "Copy Session Guid" && !pendingCopy.enabled,
			"Agent-harness terminal without GUID must show disabled Copy Session Guid");
		if (pendingCopy != null && pendingCopy.onSelect != null) pendingCopy.onSelect.call();
		require(calls.length == 0, "Disabled Copy Session Guid must not fire action");

		// 4. End-to-end ExosuitApp menu wiring + clipboard copy for Agent Chat tabs and catalog Terminals.
		var now = 1000.0;
		var clock = function() return now;
		var pair = MemoryTransport.pair();
		var connection = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var agentWithGuid = makeAgent("antigravity", "6995022c-b63e-4973-b66b-8fc23d073e7e");
		agentWithGuid.id = "a-ready";
		var agentWithoutGuid = makeAgent("codex", "");
		agentWithoutGuid.id = "a-pending";
		var terminalWithGuid = makeTerminal("t-agy", "antigravity", "11111111-2222-3333-4444-555555555555");
		var terminalPending = makeTerminal("t-codex", "codex", null);
		var terminalShell = makeTerminal("t-plain", null, null);
		server.register(WorkspaceAgentProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", root: "/w", records: [agentWithoutGuid, agentWithGuid], status: ""});
		});
		server.register(WorkspaceTerminalProtocol.LIST, function(_, ctx) {
			ctx.respond({
				instance: "owner", workspaceRoot: "/w", next: null,
				terminals: [terminalWithGuid, terminalPending, terminalShell],
				groups: [{id: "work", name: "Work", parent: null, cwd: "/w", revision: 1, order: 0}]
			});
		});
		var endpoint = new TestEndpoint(connection);
		endpoint.root = "/w";
		endpoint.generation = "owner";
		endpoint.events = false;
		var client = new RpcWorkspaceWorkbenchClient(endpoint, clock);
		function pump():Void {
			for (_ in 0...4) { client.poll(); server.poll(); connection.poll(); }
		}
		pump();
		client.refreshTerminals(true);
		client.refreshAgents();
		pump();

		var prevClient = app.workbenchClient;
		var prevWriteClipboard = app.workbenchActions.writeClipboard;
		var copiedTexts:Array<String> = [];
		app.workbenchClient = client;
		app.workbenchActions.writeClipboard = function(text) copiedTexts.push(text);
		try {
			var root = app.submit(new LayoutFrame(900, 600));
			var event = new UiEvent(UiEventKind.PointerDown, root.id, 100, 100, 0, 0, 1);

			// Agent Chat tab with GUID -> right-click menu copies raw GUID to clipboard.
			var readyTab = app.agentTabs.makeAgentTab("view-a-ready", "a-ready", "/w", "Ready Agent");
			app.host.attachAgent(readyTab);
			var pane = app.host.activePane;
			var readyItem:Null<UiEditorTab> = null;
			for (it in pane.items) if (UiEditorTabs.agent(it) == readyTab) { readyItem = it; break; }
			require(readyItem != null, "Ready agent tab not attached to pane");
			if (readyItem == null) return;
			app.agentTabs.showAgentContextMenu(readyTab, readyItem, pane.id, event);
			var readyMenu = app.contextMenu;
			require(readyMenu != null, "Agent tab right-click menu did not open");
			if (readyMenu == null) return;
			var readyEntries:Array<MenuItem> = readyMenu.customItems;
			var readyCopy = findMenuItem(readyEntries, "agent-copy-guid");
			require(readyCopy != null && readyCopy.label == "Copy Session Guid" && readyCopy.enabled,
				"Ready agent tab lacked enabled Copy Session Guid");
			if (readyCopy != null && readyCopy.onSelect != null) readyCopy.onSelect.call();
			require(copiedTexts.join(",") == "6995022c-b63e-4973-b66b-8fc23d073e7e",
				"Agent tab Copy Session Guid wrote wrong clipboard value: " + copiedTexts.join(","));
			require(app.statusMessage == "Copied session GUID: 6995022c-b63e-4973-b66b-8fc23d073e7e",
				"Agent tab Copy Session Guid did not update statusMessage: " + app.statusMessage);

			// Agent Chat tab without GUID -> disabled Copy Session Guid.
			var pendingTab = app.agentTabs.makeAgentTab("view-a-pending", "a-pending", "/w", "Pending Agent");
			app.host.attachAgent(pendingTab);
			var pendingItem:Null<UiEditorTab> = null;
			for (it in pane.items) if (UiEditorTabs.agent(it) == pendingTab) { pendingItem = it; break; }
			require(pendingItem != null, "Pending agent tab not attached to pane");
			if (pendingItem == null) return;
			app.agentTabs.showAgentContextMenu(pendingTab, pendingItem, pane.id, event);
			var pendingMenu = app.contextMenu;
			require(pendingMenu != null, "Pending agent tab right-click menu did not open");
			if (pendingMenu == null) return;
			var pendingEntries:Array<MenuItem> = pendingMenu.customItems;
			var pendingAgentCopy = findMenuItem(pendingEntries, "agent-copy-guid");
			require(pendingAgentCopy != null && pendingAgentCopy.label == "Copy Session Guid" && !pendingAgentCopy.enabled,
				"Pending agent tab must disable Copy Session Guid");
			app.contextMenu = null;

			// Catalog terminal actions -> copies agent terminal GUID, disables pending, omits plain shell.
			var catItems = app.workbenchActions.catalogTerminalActions(client, terminalWithGuid);
			var catCopy = findMenuItem(catItems, "terminal-copy-guid");
			require(catCopy != null && catCopy.label == "Copy Session Guid" && catCopy.enabled,
				"Catalog agent terminal lacked enabled Copy Session Guid");
			if (catCopy != null && catCopy.onSelect != null) catCopy.onSelect.call();
			require(copiedTexts.join(",") == "6995022c-b63e-4973-b66b-8fc23d073e7e,11111111-2222-3333-4444-555555555555",
				"Catalog terminal Copy Session Guid wrote wrong clipboard value: " + copiedTexts.join(","));
			require(app.statusMessage == "Copied session GUID: 11111111-2222-3333-4444-555555555555",
				"Catalog terminal Copy Session Guid did not update statusMessage: " + app.statusMessage);
			require(!app.workbenchActions.copySessionGuid(null) && !app.workbenchActions.copySessionGuid("bad;id"),
				"copySessionGuid must reject null or invalid GUIDs");

			var catPending = findMenuItem(app.workbenchActions.catalogTerminalActions(client, terminalPending), "terminal-copy-guid");
			require(catPending != null && !catPending.enabled, "Pending catalog agent terminal must disable Copy Session Guid");
			require(findMenuItem(app.workbenchActions.catalogTerminalActions(client, terminalShell), "terminal-copy-guid") == null,
				"Plain shell catalog terminal must omit Copy Session Guid");

			// Clean up tabs we added.
			app.host.closeAgentTabs("a-ready", "/w");
			app.host.closeAgentTabs("a-pending", "/w");
		} catch (e:Dynamic) {
			app.workbenchClient = prevClient;
			app.workbenchActions.writeClipboard = prevWriteClipboard;
			client.dispose();
			connection.close();
			server.close();
			throw e;
		}
		app.workbenchClient = prevClient;
		app.workbenchActions.writeClipboard = prevWriteClipboard;
		client.dispose();
		connection.close();
		server.close();
		Sys.println("PASS: Copy Session Guid resolution, menu rules, and clipboard wiring for agent chat & terminal-harness sessions");
	}
}
