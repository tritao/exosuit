package app;

import haxe.Int64;
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import testing.TestEndpoint;
import ui.WorkbenchPanel;
import workspace.client.RpcWorkspaceWorkbenchClient;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;

/**
	Headless UI tests for Workbench workspace drag-reordering, Alt+Up/Down nudging, and workspace archiving/unarchiving.
**/
class WorkspaceReorderArchiveTest {
	static function require(ok:Bool, why:String):Void {
		if (!ok) throw why;
	}

	public static function run():Void {
		var now = 1000.0;
		var clock = function() return now;
		var pair = MemoryTransport.pair();
		var connection = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var groups:Array<WorkspaceGroup> = [{id: "g1", name: "Group 1", parent: null, cwd: null, revision: 1, order: 0}];
		var terminals:Array<TerminalRecord> = [{id: "t1", name: "T1", group: "g1", cwd: "/a", instance: "owner", state: "running",
			exitCode: 0, available: true, revision: Int64.ofInt(1), workspaceRoot: "/a", order: 0}];
		var agents:Array<AgentRecord> = [];
		server.register(WorkspaceAgentProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", root: "/a", records: agents, status: "", canMove: true, canRename: true});
		});
		server.register(WorkspaceTerminalProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", workspaceRoot: "/a", next: null, terminals: terminals, groups: groups});
		});
		var endpoint = new TestEndpoint(connection);
		endpoint.root = "/a"; endpoint.generation = "owner"; endpoint.events = false;
		var client = new RpcWorkspaceWorkbenchClient(endpoint, clock);
		function pump():Void { for (_ in 0...4) { client.poll(); server.poll(); connection.poll(); } }
		pump(); client.refreshTerminals(true); client.refreshAgents(); pump();

		var notices:Array<String> = [];
		var lastMenu:Array<MenuItem> = [];
		var childTerminals:Array<String> = [];
		var childAgents:Array<String> = [];
		var panel = new WorkbenchPanel(
			function() return client,
			function(_, _) return true,
			function(_, _) {},
			function(_, _, _) {},
			function(_, _) return [new MenuItem("terminal-open", "Open Terminal", function() {}), new MenuItem("terminal-rename", "Rename Terminal…", function() {})],
			function() {},
			function(_) {},
			function(items, _, _) lastMenu = items,
			function(_, _, _) {},
			function(_, _) {},
			function(_, _) {},
			function() return true
		);
		panel.onNotice = function(msg) notices.push(msg);
		panel.createChildTerminal = function(ws, grp, pref, _) childTerminals.push(ws + "|" + grp + "|" + pref);
		panel.createChildProvider = function(prov, grp, pref, _) childAgents.push(prov + "|" + grp + "|" + pref);

		var view:ui.WorkbenchMachineView = {
			machine: {id: "m", name: "cube", workspaces: [
				{id: "alpha", name: "Alpha", folders: ["/a"], scratch: null, revision: 1},
				{id: "beta", name: "Beta", folders: ["/b"], scratch: null, revision: 1},
				{id: "gamma", name: "Gamma", folders: ["/c"], scratch: null, revision: 1}
			]},
			error: null,
			openWorkspace: "alpha",
			revision: 1,
			manages: true
		};
		var actions = new FakeWorkbenchActions(view, client);
		panel.actions = actions;

		var fonts = haxeon.ui.FontCollection.create();
		defer fonts.dispose();
		fonts.add(testing.TestFonts.sans());
		var context = new UiContext(null, fonts);
		defer context.dispose();
		var frame = new haxeon.ui.LayoutFrame(320, 600);
		var root:Null<RenderNode> = null;
		function submit():Void {
			for (_ in 0...3) {
				panel.prepareBuild();
				root = context.submit(panel, frame);
			}
		}
		function row(key:String):haxeon.ui.Rect {
			var result:Null<RenderNode> = null;
			if (root != null) root.walk(function(node) { if (node.semantics != null && node.semantics.label == key) result = node; });
			require(result != null, "missing workbench row " + key);
			return result.globalBounds();
		}
		function hasRow(key:String):Bool {
			var found = false;
			if (root != null) root.walk(function(node) { if (node.semantics != null && node.semantics.label == key) found = true; });
			return found;
		}
		function lines():Int {
			var count = 0;
			if (root != null) root.walk(function(node) { if (node.styleId == "workbench-insertion-line") count++; });
			return count;
		}
		function wsOrder():String {
			var m = view.machine;
			return m == null ? "" : [for (w in m.workspaces) w.id].join(",");
		}

		submit();
		require(wsOrder() == "alpha,beta,gamma", "unexpected initial workspace order");

		// 1. Drag-reorder Gamma above Alpha: shows insertion line, reorders to gamma,alpha,beta, does NOT open Gamma.
		var from = row("w:gamma"), to = row("w:alpha");
		context.pointerDown(120, from.y + from.height / 2, 0);
		context.pointerMove(120, to.y + to.height * 0.2);
		submit();
		require(lines() == 1, "dragging a workspace did not show an insertion line");
		context.pointerUp(120, to.y + to.height * 0.2, 0);
		submit();
		require(wsOrder() == "gamma,alpha,beta", "drag-reordering Gamma above Alpha failed: " + wsOrder());
		require(actions.opened.length == 0, "drag-reordering a workspace also opened it");

		// 2. Drag-reorder Gamma below Beta (last workspace): moves Gamma to the end -> alpha,beta,gamma.
		from = row("w:gamma"); to = row("w:beta");
		context.pointerDown(120, from.y + from.height / 2, 0);
		context.pointerMove(120, to.y + to.height * 0.85);
		submit();
		require(lines() == 1, "dragging Gamma below Beta did not show an insertion line");
		context.pointerUp(120, to.y + to.height * 0.85, 0);
		submit();
		require(wsOrder() == "alpha,beta,gamma", "drag-reordering Gamma below Beta failed: " + wsOrder());

		// 2b. Dragging Gamma over Alpha's expanded child row targets the boundary after Alpha -> alpha,gamma,beta.
		var alphaChild = row("g:alpha|g1");
		from = row("w:gamma");
		context.pointerDown(120, from.y + from.height / 2, 0);
		context.pointerMove(120, alphaChild.y + alphaChild.height / 2);
		submit();
		require(lines() == 1, "dragging workspace over expanded child row did not show insertion line");
		context.pointerUp(120, alphaChild.y + alphaChild.height / 2, 0);
		submit();
		require(wsOrder() == "alpha,gamma,beta", "dragging Gamma over Alpha child failed: " + wsOrder());

		// 2c. Dragging Alpha past the bottom of the last active workspace (into empty space below Gamma) appends Alpha to the end.
		from = row("w:alpha");
		var lastWsRect = row("w:beta");
		context.pointerDown(120, from.y + from.height / 2, 0);
		context.pointerMove(120, lastWsRect.y + lastWsRect.height + 60);
		submit();
		require(lines() == 1, "dragging workspace past bottom of last workspace did not show insertion line");
		context.pointerUp(120, lastWsRect.y + lastWsRect.height + 60, 0);
		submit();
		require(wsOrder() == "gamma,beta,alpha", "dropping Alpha past last workspace failed: " + wsOrder());
		// Restore alpha,gamma,beta before Alt+Up/Down tests.
		from = row("w:alpha"); to = row("w:gamma");
		context.pointerDown(120, from.y + from.height / 2, 0);
		context.pointerMove(120, to.y + to.height * 0.2);
		context.pointerUp(120, to.y + to.height * 0.2, 0);
		submit();
		require(wsOrder() == "alpha,gamma,beta", "failed to restore alpha,gamma,beta: " + wsOrder());

		// 2d. Right-clicking terminal T1 offers Add Child Terminal, Add Child Agent, and Add Child Chat with parentRef t:t1.
		var t1Rect = row("t:alpha|t1");
		lastMenu = [];
		context.pointerDown(120, t1Rect.y + t1Rect.height / 2, 1);
		context.pointerUp(120, t1Rect.y + t1Rect.height / 2, 1);
		submit();
		var addTerm:Null<MenuItem> = null, addAgent:Null<MenuItem> = null, addChat:Null<MenuItem> = null;
		for (item in lastMenu) {
			if (item.key == "add-child-terminal") addTerm = item;
			else if (item.key == "add-child-agent") addAgent = item;
			else if (item.key == "add-child-chat") addChat = item;
		}
		require(addTerm != null && addTerm.enabled && addAgent != null && addAgent.enabled && addChat != null && addChat.enabled,
			"terminal context menu missing Add Child Terminal/Agent/Chat items");
		if (addTerm != null && addTerm.onSelect != null) addTerm.onSelect.call();
		if (addAgent != null && addAgent.onSelect != null) addAgent.onSelect.call();
		if (addChat != null && addChat.onSelect != null) addChat.onSelect.call();
		require(childTerminals.length == 1 && childTerminals[0] == "alpha|g1|t:t1", "Add Child Terminal did not pass parentRef t:t1: " + childTerminals.join(","));
		require(childAgents.length == 1 && childAgents[0] == "antigravity|g1|t:t1", "Add Child Agent did not pass parentRef t:t1: " + childAgents.join(","));
		require(actions.childChats.length == 1 && actions.childChats[0] == "antigravity|g1|t:t1", "Add Child Chat did not pass parentRef t:t1: " + actions.childChats.join(","));

		// 3. Alt+Up / Alt+Down nudge selected workspace and respect boundaries.
		panel.treeController.select("w:gamma");
		submit();
		context.key(UiEventKind.KeyDown, UiKey.Down, UiModifier.Alt);
		submit();
		require(wsOrder() == "alpha,beta,gamma", "Alt+Down did not nudge workspace downward: " + wsOrder());
		// Boundary no-op: Alt+Down on last workspace Gamma stays put.
		context.key(UiEventKind.KeyDown, UiKey.Down, UiModifier.Alt);
		submit();
		require(wsOrder() == "alpha,beta,gamma", "Alt+Down at bottom boundary changed order: " + wsOrder());
		panel.treeController.select("w:beta");
		submit();
		context.key(UiEventKind.KeyDown, UiKey.Up, UiModifier.Alt);
		submit();
		require(wsOrder() == "beta,alpha,gamma", "Alt+Up did not nudge workspace upward: " + wsOrder());
		// Boundary no-op: Alt+Up on first workspace Beta stays put.
		context.key(UiEventKind.KeyDown, UiKey.Up, UiModifier.Alt);
		submit();
		require(wsOrder() == "beta,alpha,gamma", "Alt+Up at top boundary changed order: " + wsOrder());
		// Move Beta back to middle (alpha,beta,gamma) before archiving it to test slot preservation.
		context.key(UiEventKind.KeyDown, UiKey.Down, UiModifier.Alt);
		submit();
		require(wsOrder() == "alpha,beta,gamma", "Alt+Down did not restore alpha,beta,gamma: " + wsOrder());

		// 4. Right-click Beta -> "Archive Workspace" hides Beta from tree when showArchived is false.
		var betaBounds = row("w:beta");
		lastMenu = [];
		context.pointerDown(120, betaBounds.y + betaBounds.height / 2, 1);
		context.pointerUp(120, betaBounds.y + betaBounds.height / 2, 1);
		submit();
		var archiveItem:Null<MenuItem> = null;
		for (item in lastMenu) if (item.key == "machine-workspace-archive") archiveItem = item;
		require(archiveItem != null && archiveItem.enabled && archiveItem.onSelect != null, "active workspace menu missing Archive Workspace");
		if (archiveItem != null && archiveItem.onSelect != null) archiveItem.onSelect.call();
		submit();
		require(!hasRow("w:beta"), "archived workspace stayed visible while Show archived is off");
		require(!panel.model.expandable("w:beta"), "archived workspace must not be expandable");

		// 4b. Reordering active workspaces preserves archived Beta's slot at index 1!
		var gammaRow = row("w:gamma");
		context.pointerDown(120, gammaRow.y + gammaRow.height / 2, 0);
		context.pointerUp(120, gammaRow.y + gammaRow.height / 2, 0);
		submit();
		context.key(UiEventKind.KeyDown, UiKey.Up, UiModifier.Alt);
		submit();
		require(wsOrder() == "gamma,beta,alpha", "reordering active workspaces relocated archived Beta: " + wsOrder());

		// 5. Toggling Show archived reveals Beta; clicking Beta selects it and emits notice without opening; dragging is refused.
		panel.setShowArchived(true);
		submit();
		require(hasRow("w:beta"), "archived workspace did not appear when Show archived is on");
		betaBounds = row("w:beta");
		var openedBefore = actions.opened.length;
		var noticesBefore = notices.length;
		context.pointerDown(120, betaBounds.y + betaBounds.height / 2, 0);
		context.pointerUp(120, betaBounds.y + betaBounds.height / 2, 0);
		submit();
		require(actions.opened.length == openedBefore, "clicking an archived workspace opened it");
		require(notices.length > noticesBefore && notices[notices.length - 1].indexOf("archived") >= 0,
			"clicking an archived workspace did not emit an archive notice");

		// Dragging archived Beta over Gamma must not reorder.
		var gammaBounds = row("w:gamma");
		var orderBefore = wsOrder();
		context.pointerDown(120, betaBounds.y + betaBounds.height / 2, 0);
		context.pointerMove(120, gammaBounds.y + 2);
		submit();
		require(lines() == 0, "archived workspace was allowed to drag");
		context.pointerUp(120, gammaBounds.y + 2, 0);
		submit();
		require(wsOrder() == orderBefore, "dragging archived workspace changed order");

		// 6. Right-click archived Beta -> offers Unarchive Workspace and no New Terminal/Agent actions; unarchiving restores it.
		lastMenu = [];
		context.pointerDown(120, betaBounds.y + betaBounds.height / 2, 1);
		context.pointerUp(120, betaBounds.y + betaBounds.height / 2, 1);
		submit();
		var unarchiveItem:Null<MenuItem> = null;
		var hasCreate = false;
		for (item in lastMenu) {
			if (item.key == "machine-workspace-unarchive") unarchiveItem = item;
			if (item.key == "new-terminal" || item.key == "new-agent") hasCreate = true;
		}
		require(unarchiveItem != null && unarchiveItem.enabled && unarchiveItem.onSelect != null && !hasCreate,
			"archived workspace menu must offer Unarchive Workspace without create actions");
		if (unarchiveItem != null && unarchiveItem.onSelect != null) unarchiveItem.onSelect.call();
		panel.setShowArchived(false);
		submit();
		require(hasRow("w:beta"), "unarchived workspace did not return when Show archived is off");

		// 7. Archiving the currently open workspace ("alpha") switches away cleanly and removes it from expandedWorkspaces.
		require(panel.expandedWorkspaceIds().indexOf("alpha") >= 0, "expected open workspace alpha in expandedWorkspaceIds");
		var alphaRect = row("w:alpha");
		lastMenu = [];
		context.pointerDown(120, alphaRect.y + alphaRect.height / 2, 1);
		context.pointerUp(120, alphaRect.y + alphaRect.height / 2, 1);
		submit();
		var archiveOpen:Null<MenuItem> = null;
		for (item in lastMenu) if (item.key == "machine-workspace-archive") archiveOpen = item;
		require(archiveOpen != null && archiveOpen.onSelect != null, "open workspace menu missing Archive Workspace");
		if (archiveOpen != null && archiveOpen.onSelect != null) archiveOpen.onSelect.call();
		submit();
		require(view.openWorkspace != "alpha" && !hasRow("w:alpha"),
			"archiving the open workspace did not switch away and hide it");
		require(panel.expandedWorkspaceIds().indexOf("alpha") < 0,
			"archived workspace alpha leaked in expandedWorkspaceIds");

		// 8. Archiving the remaining workspaces shows the "All workspaces archived" status row.
		var machine = view.machine;
		if (machine != null) for (ws in machine.workspaces.copy()) if (ws.archived != true) actions.archiveWorkspace(ws, true);
		submit();
		require(hasRow("s:all-workspaces-archived"), "archiving all workspaces did not show s:all-workspaces-archived status row");

		// 9. Narrow sidebar (< 195px) when all workspaces are archived (no live open workspace) must still open Show Archived from the Actions button.
		var headerFrame = new haxeon.ui.LayoutFrame(160, 40);
		var headerRoot = context.submit(panel.headerActions(160), headerFrame);
		var actionsBtn:Null<RenderNode> = null;
		headerRoot.walk(function(node) { if (node.semantics != null && node.semantics.label == "Workbench actions") actionsBtn = node; });
		require(actionsBtn != null, "narrow header missing Workbench actions button");
		lastMenu = [];
		var ab = actionsBtn.globalBounds();
		context.pointerDown(ab.x + ab.width / 2, ab.y + ab.height / 2, 0);
		context.pointerUp(ab.x + ab.width / 2, ab.y + ab.height / 2, 0);
		var showArchOverflow:Null<MenuItem> = null;
		for (item in lastMenu) if (item.key == "toggle-show-archived") showArchOverflow = item;
		require(showArchOverflow != null && showArchOverflow.enabled && showArchOverflow.onSelect != null,
			"narrow header Actions button failed to show Show Archived when all workspaces are archived");

		Sys.println("PASS: Workbench workspace drag-reorder, Alt+Up/Down nudge, archive/unarchive, and manual child creation");
	}
}
