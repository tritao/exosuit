package app;

import haxe.Int64;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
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
		var panel = new WorkbenchPanel(
			function() return client,
			function(_, _) return true,
			function(_, _) {},
			function(_, _, _) {},
			function(_, _) return [],
			function() {},
			function(_) {},
			function(items, _, _) lastMenu = items,
			function(_, _, _) {},
			function(_, _) {},
			function(_, _) {},
			function() return true
		);
		panel.onNotice = function(msg) notices.push(msg);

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
		fonts.add(testing.TestFonts.sans());
		var context = new UiContext(null, fonts);
		var frame = new haxeon.ui.LayoutFrame(320, 600);
		var root:RenderNode = null;
		function submit():Void {
			for (_ in 0...3) {
				panel.prepareBuild();
				root = context.submit(panel, frame);
			}
		}
		function row(key:String):haxeon.ui.Rect {
			var result:RenderNode = null;
			root.walk(function(node) { if (node.semantics != null && node.semantics.label == key) result = node; });
			require(result != null, "missing workbench row " + key);
			return result.globalBounds();
		}
		function hasRow(key:String):Bool {
			var found = false;
			root.walk(function(node) { if (node.semantics != null && node.semantics.label == key) found = true; });
			return found;
		}
		function lines():Int {
			var count = 0;
			root.walk(function(node) { if (node.styleKey == "workbench-insertion-line") count++; });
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

		// 3. Alt+Up nudges selected Beta above Alpha -> beta,alpha,gamma.
		panel.treeController.select("w:beta");
		submit();
		context.key(UiEventKind.KeyDown, UiKey.Up, UiModifier.Alt);
		submit();
		require(wsOrder() == "beta,alpha,gamma", "Alt+Up did not nudge workspace upward: " + wsOrder());

		// 4. Right-click Beta -> "Archive Workspace" hides Beta from tree when showArchived is false.
		var betaBounds = row("w:beta");
		lastMenu = [];
		context.pointerDown(120, betaBounds.y + betaBounds.height / 2, 1);
		context.pointerUp(120, betaBounds.y + betaBounds.height / 2, 1);
		submit();
		var archiveItem:Null<MenuItem> = null;
		for (item in lastMenu) if (item.key == "machine-workspace-archive") archiveItem = item;
		require(archiveItem != null && archiveItem.enabled, "active workspace menu missing Archive Workspace");
		archiveItem.onSelect();
		submit();
		require(!hasRow("w:beta"), "archived workspace stayed visible while Show archived is off");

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

		// Dragging archived Beta over Alpha must not reorder.
		var alphaBounds = row("w:alpha");
		var orderBefore = wsOrder();
		context.pointerDown(120, betaBounds.y + betaBounds.height / 2, 0);
		context.pointerMove(120, alphaBounds.y + 2);
		submit();
		require(lines() == 0, "archived workspace was allowed to drag");
		context.pointerUp(120, alphaBounds.y + 2, 0);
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
		require(unarchiveItem != null && unarchiveItem.enabled && !hasCreate,
			"archived workspace menu must offer Unarchive Workspace without create actions");
		unarchiveItem.onSelect();
		panel.setShowArchived(false);
		submit();
		require(hasRow("w:beta"), "unarchived workspace did not return when Show archived is off");

		// 7. Archiving the currently open workspace ("alpha") switches away cleanly.
		var alphaRect = row("w:alpha");
		lastMenu = [];
		context.pointerDown(120, alphaRect.y + alphaRect.height / 2, 1);
		context.pointerUp(120, alphaRect.y + alphaRect.height / 2, 1);
		submit();
		var archiveOpen:Null<MenuItem> = null;
		for (item in lastMenu) if (item.key == "machine-workspace-archive") archiveOpen = item;
		require(archiveOpen != null, "open workspace menu missing Archive Workspace");
		archiveOpen.onSelect();
		submit();
		require(view.openWorkspace != "alpha" && !hasRow("w:alpha"),
			"archiving the open workspace did not switch away and hide it");

		context.dispose();
		fonts.dispose();
		Sys.println("PASS: Workbench workspace drag-reorder, Alt+Up/Down nudge, and archive/unarchive");
	}
}
