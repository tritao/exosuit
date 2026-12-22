package app;

import haxe.Int64;
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import std.rpc.RpcError;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiContext;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import testing.TestEndpoint;
import ui.TerminalContextActions;
import ui.WorkbenchDropRules;
import ui.WorkbenchOrder;
import ui.WorkbenchPanel;
import ui.WorkbenchRows;
import workspace.client.RpcWorkspaceWorkbenchClient;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;

/**
	Headless UI tests for Workbench archive interactions:
	- toggle button defaults hidden and toggles showArchived immediately
	- drag/drop and reorder refuse archived sources and archived group destinations
	- clicking an archived row selects it without opening/starting and emits a notice
	- header New Terminal / New Agent buttons disable for archived targets
	- multi-select archive/unarchive deduplicates via outermost and covers groups, terminals and agents
	- inherited-archived children show disabled "Archived with group"
**/
class ArchiveUiTest {
	static function require(ok:Bool, why:String):Void {
		if (!ok) throw why;
	}

	public static function run():Void {
		var now = 1000.0;
		var clock = function() return now;
		var pair = MemoryTransport.pair();
		var connection = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var groups:Array<WorkspaceGroup> = [
			{id: "g1", name: "Active", parent: null, cwd: null, revision: 1, order: 0},
			{id: "g2", name: "Folder", parent: null, cwd: null, revision: 1, order: 1024},
			{id: "g2-sub", name: "Sub", parent: "g2", cwd: null, revision: 1, order: 0}
		];
		var terminals:Array<TerminalRecord> = [
			{id: "t1", name: "T1", group: "g1", cwd: "/w", instance: "owner", state: "running", exitCode: 0, available: true, revision: Int64.ofInt(1), workspaceRoot: "/w", order: 0},
			{id: "t2", name: "T2", group: "g2-sub", cwd: "/w", instance: "owner", state: "running", exitCode: 0, available: true, revision: Int64.ofInt(1), workspaceRoot: "/w", order: 0}
		];
		var agents:Array<AgentRecord> = [
			{id: "a1", name: "A1", group: "g1", cwd: "/w", thread: "th1", state: "idle", turn: null, workspaceRoot: "/w", provider: "codex", order: 1024},
			{id: "a2", name: "A2", group: "g2", cwd: "/w", thread: "th2", state: "idle", turn: null, workspaceRoot: "/w", provider: "codex", order: 1024}
		];
		var archivedGroupWrites:Array<String> = [];
		var archivedTermWrites:Array<String> = [];
		var archivedAgentWrites:Array<String> = [];
		server.register(WorkspaceAgentProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", root: "/w", records: agents, status: "", canMove: true, canRename: true});
		});
		server.register(WorkspaceTerminalProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", workspaceRoot: "/w", next: null, terminals: terminals, groups: groups});
		});
		server.register(WorkspaceProtocol.GROUP, function(q, ctx) {
			for (g in groups) if (g.id == q.group) {
				g.archived = q.archived == true ? true : null;
				g.revision++;
				archivedGroupWrites.push(g.id + ":" + (g.archived == true));
				ctx.respond({epoch: "epoch", operation: q.operation, sequence: g.revision, group: g});
				return;
			}
			ctx.fail(Remote("unknown_group", "unknown", false));
		});
		server.register(WorkspaceTerminalProtocol.RENAME, function(q, ctx) {
			for (t in terminals) if (t.id == q.id) {
				if (q.archived != null) {
					t.archived = q.archived ? true : null;
					if (t.archived == true) t.state = "exited";
					archivedTermWrites.push(t.id + ":" + (t.archived == true));
				}
				t.revision = Int64.add(t.revision, Int64.ofInt(1));
				ctx.respond(t);
				return;
			}
			ctx.fail(Remote("unknown_terminal", "unknown", false));
		});
		var movedAgents:Array<String> = [];
		server.register(WorkspaceAgentProtocol.ACTION, function(q, ctx) {
			for (a in agents) if (a.id == q.id) {
				if (q.action == "archive" || q.action == "unarchive") {
					a.archived = q.action == "archive" ? true : null;
					if (a.archived == true) a.state = "disconnected";
					archivedAgentWrites.push(a.id + ":" + (a.archived == true));
				} else if (q.action == "move") {
					a.group = q.text;
					movedAgents.push(a.id + "->" + q.text);
				}
				ctx.respond({record: a, activity: "", requests: [], error: null});
				return;
			}
			ctx.fail(Remote("unknown_agent", "unknown", false));
		});

		var endpoint = new TestEndpoint(connection);
		endpoint.root = "/w"; endpoint.generation = "owner"; endpoint.events = false;
		var client = new RpcWorkspaceWorkbenchClient(endpoint, clock);
		function pump():Void {
			for (_ in 0...4) { client.poll(); server.poll(); connection.poll(); }
		}
		pump(); client.refreshTerminals(true); client.refreshAgents(); pump();

		var openedTerminals = 0, openedAgents = 0, focusedGroups = 0;
		var notices:Array<String> = [];
		var lastMenu:Array<MenuItem> = [];
		var panel = new WorkbenchPanel(
			function() return client,
			function(_, _) { openedTerminals++; return true; },
			function(_, _) {},
			function(c, g, act) {
				if (act == "archive" || act == "unarchive") {
					var cat = c.terminalCatalog();
					if (cat != null) c.changeGroup(cat.instance, g, g.name, g.parent, g.cwd, WorkspaceProtocol.order(g.order), false, null, act == "archive");
				}
			},
			function(c, t) {
				var cat = c.terminalCatalog();
				var grp = cat == null ? [] : cat.groups;
				var inh = workspace.service.WorkspaceArchive.isGroupArchived(t.group, grp);
				var arch = workspace.service.WorkspaceArchive.isItemArchived(t.archived, t.group, grp);
				return TerminalContextActions.build(t, true, true, false, function(_) {}, arch, inh, c.canArchive());
			},
			function() {},
			function(_) openedAgents++,
			function(items, _, _) lastMenu = items,
			function(_, _, _) {},
			function(_, _) {},
			function(_, _) {},
			function() return true
		);
		panel.focusGroup = function(_) focusedGroups++;
		panel.onNotice = function(m) notices.push(m);
		var view:ui.WorkbenchMachineView = {
			machine: {id: "m", name: "cube", workspaces: [{id: "ws", name: "Work", folders: ["/w"], scratch: null, revision: 1}]},
			error: null, openWorkspace: "ws", revision: 1, manages: true
		};
		panel.actions = new FakeWorkbenchActions(view, client);
		require(!panel.showArchived, "showArchived must default to false");

		var fonts = haxeon.ui.FontCollection.create();
		fonts.add(testing.TestFonts.sans());
		var ctx = new UiContext(null, fonts);
		var frame = new haxeon.ui.LayoutFrame(220, 420);
		function submit():Void {
			panel.prepareBuild();
			for (_ in 0...2) ctx.submit(panel, frame);
		}
		submit();

		var archivedGroupCallbacks:Array<String> = [];
		panel.onGroupArchived = function(_, gid) archivedGroupCallbacks.push(gid);
		// Multi-select g2 + its descendants (g2-sub, t2, a2) + t1 + a1 -> outermost deduplicates g2's children -> 3 items!
		var multi = ["g:ws|g2", "g:ws|g2-sub", "t:ws|t2", "a:ws|a2", "t:ws|t1", "a:ws|a1"];
		@:privateAccess panel.selectionMenu(multi, null);
		var archItem = Lambda.find(lastMenu, function(m) return m.key == "archive-selection");
		require(archItem != null && archItem.label == "Archive 3 Items", "Expected Archive 3 Items (outermost deduplication), got: " + (archItem == null ? "null" : archItem.label));
		if (archItem != null && archItem.onSelect != null) archItem.onSelect.call();
		// Pump batch steps until all 3 writes complete.
		for (_ in 0...10) { pump(); panel.prepareBuild(); }
		require(archivedGroupWrites.join(",") == "g2:true", "Group archive batch failed: " + archivedGroupWrites);
		require(archivedGroupCallbacks.join(",") == "g2", "onGroupArchived did not fire during multi-select group archive");
		require(archivedTermWrites.join(",") == "t1:true", "Terminal archive batch failed: " + archivedTermWrites);
		require(archivedAgentWrites.join(",") == "a1:true", "Agent archive batch failed: " + archivedAgentWrites);
		submit();

		// With showArchived == false, g2, t1, a1 are hidden (only g1 remains).
		require(panel.model.childCount("w:ws") == 1 && panel.model.childKeyAt("w:ws", 0) == "g:ws|g1", "Archived items still visible when hidden");
		require(panel.model.childCount("g:ws|g1") == 0, "Archived children of g1 still visible when hidden");

		// Header actions at default 220px width must include the Show Archived toggle button right before More.
		var headerRoot = ctx.submit(panel.headerActions(220), new haxeon.ui.LayoutFrame(220, 32));
		var toggleNode:Null<RenderNode> = null;
		headerRoot.walk(function(n) { if (n.styleId == "workbench-toggle-archived") toggleNode = n; });
		require(toggleNode != null, "Show/Hide Archived toggle button missing at 220px width");

		// Toggle showArchived ON: archived items immediately reappear.
		panel.toggleShowArchived();
		require(panel.showArchived, "toggleShowArchived did not flip state");
		submit();
		require(panel.model.childCount("w:ws") == 2, "Archived group did not reappear when showArchived=true");
		require(panel.model.childCount("g:ws|g1") == 2, "Archived items in g1 did not reappear when showArchived=true");

		// Drag/drop and reorder rules must reject archived rows and archived group destinations.
		var cat = client.terminalCatalog();
		var ag = client.agentService().agents();
		require(!WorkbenchDropRules.canDrop("g:ws|g1", "g:ws|g2", cat, ag, "w:ws"), "Allowed dropping into archived group");
		require(!WorkbenchDropRules.canDrop("t:ws|t1", "g:ws|g1", cat, ag, "w:ws"), "Allowed dragging archived terminal");
		require(!@:privateAccess panel.canDragRow("g:ws|g2"), "canDragRow allowed archived group");
		require(!@:privateAccess panel.canDragRow("t:ws|t1"), "canDragRow allowed archived terminal");
		require(!@:privateAccess panel.canDragRow("a:ws|a1"), "canDragRow allowed archived agent");
		var rows = panel.model.open();
		if (rows == null) throw "Expected open WorkbenchRows";
		require(WorkbenchOrder.plan(rows, cat, ag, ["g:ws|g1"], "g:ws|g2", true, function(_) return true) == null,
			"WorkbenchOrder allowed placing relative to archived anchor");

		// Clicking an archived row selects it without opening/starting and emits a notice.
		@:privateAccess panel.openRow("g:ws|g2");
		@:privateAccess panel.openRow("t:ws|t1");
		@:privateAccess panel.openRow("a:ws|a1");
		require(openedTerminals == 0 && openedAgents == 0 && focusedGroups == 0, "Clicking archived row opened or focused it");
		require(notices.length == 3 && notices[0].indexOf("is archived") >= 0 && notices[1].indexOf("is archived") >= 0
			&& notices[2].indexOf("is archived") >= 0, "Clicking archived rows did not emit archive notices: " + notices);

		// Header New Terminal / New Agent buttons must be disabled when an archived row is selected.
		panel.treeController.select("g:ws|g2", false);
		var headerArchived = ctx.submit(panel.headerActions(220), new haxeon.ui.LayoutFrame(220, 32));
		var newTermDisabled = false, newAgentDisabled = false;
		headerArchived.walk(function(n) {
			if (n.styleId == "workbench-new-terminal" && !n.enabled) newTermDisabled = true;
			if (n.styleId == "workbench-new-agent" && !n.enabled) newAgentDisabled = true;
		});
		require(newTermDisabled && newAgentDisabled, "Header create buttons were not disabled for archived group selection");

		// Inherited-archived children show disabled "Archived with group" in their context menus.
		var subMenu = @:privateAccess panel.rowItems("ws", rows.groups.get("g2-sub"), "g:ws|g2-sub", null);
		var subInh = Lambda.find(subMenu, function(m) return m.key == "group-archived-inherited");
		require(subInh != null && subInh.label == "Archived with group" && !subInh.enabled, "Inherited-archived subgroup menu wrong");
		var termSubMenu = @:privateAccess panel.rowItems("ws", rows.groups.get("g2-sub"), "t:ws|t2", null);
		var termInh = Lambda.find(termSubMenu, function(m) return m.key == "terminal-archived-inherited");
		require(termInh != null && termInh.label == "Archived with group" && !termInh.enabled, "Inherited-archived terminal menu wrong");
		var agentSubMenu = @:privateAccess panel.rowItems("ws", rows.groups.get("g2"), "a:ws|a2", null);
		var agentInh = Lambda.find(agentSubMenu, function(m) return m.key == "agent-archived-inherited");
		require(agentInh != null && agentInh.label == "Archived with group" && !agentInh.enabled, "Inherited-archived agent menu wrong");

		// Mixed selection of active parent group g1 + explicitly archived children t1 & a1:
		// archivableKeys(keys, false) must filter BEFORE outermost so active g1 does not mask t1/a1!
		@:privateAccess panel.selectionMenu(["g:ws|g1", "t:ws|t1", "a:ws|a1"], null);
		var mixedArch = Lambda.find(lastMenu, function(m) return m.key == "archive-selection");
		var mixedUnarch = Lambda.find(lastMenu, function(m) return m.key == "unarchive-selection");
		require(mixedArch != null && mixedArch.label == "Archive 1 Item",
			"Expected Archive 1 Item for active parent g1, got: " + (mixedArch == null ? "null" : mixedArch.label));
		require(mixedUnarch != null && mixedUnarch.label == "Unarchive 2 Items",
			"Expected Unarchive 2 Items for archived children under active parent g1, got: " + (mixedUnarch == null ? "null" : mixedUnarch.label));

		// Multi-select unarchive of explicitly archived items (g2, t1, a1).
		@:privateAccess panel.selectionMenu(["g:ws|g2", "t:ws|t1", "a:ws|a1"], null);
		var unarchItem = Lambda.find(lastMenu, function(m) return m.key == "unarchive-selection");
		require(unarchItem != null && unarchItem.label == "Unarchive 3 Items", "Expected Unarchive 3 Items, got: " + (unarchItem == null ? "null" : unarchItem.label));
		if (unarchItem != null && unarchItem.onSelect != null) unarchItem.onSelect.call();
		for (_ in 0...10) { pump(); panel.prepareBuild(); }
		require(archivedGroupWrites.join(",") == "g2:true,g2:false", "Group unarchive batch failed: " + archivedGroupWrites);
		require(archivedTermWrites.join(",") == "t1:true,t1:false", "Terminal unarchive batch failed: " + archivedTermWrites);
		require(archivedAgentWrites.join(",") == "a1:true,a1:false", "Agent unarchive batch failed: " + archivedAgentWrites);

		// Parent-inherited archive in WorkbenchRows & WorkbenchPanel: a child nested under an archived parent
		// cannot be unarchived independently and shows disabled "Archived with parent", and canWriteRow rejects archived siblings.
		agents[0].archived = true;
		agents.push({id: "a3-child", name: "Child", group: "g1", cwd: "/w", thread: "", state: "disconnected", turn: null, workspaceRoot: "/w", provider: "codex", order: 1, archived: true, parentRef: "a:a1"});
		now += 5000.0;
		client.refreshTerminals(true);
		client.agentService().refreshAgents();
		for (_ in 0...6) { pump(); submit(); }
		var lineageRows = panel.model.rows("ws");
		if (lineageRows == null) throw "Missing lineage rows";
		require(lineageRows.isItemInheritedArchivedKey("a:ws|a3-child"), "Child of archived parent must be inherited-archived");
		require(!@:privateAccess panel.canWriteRow("a:ws|a1"), "canWriteRow must reject archived rows");
		var childMenu = @:privateAccess panel.rowItems("ws", lineageRows.groups.get("g1"), "a:ws|a3-child", null);
		var childInh = Lambda.find(childMenu, function(m) return m.key == "agent-archived-inherited");
		require(childInh != null && childInh.label == "Archived with parent" && !childInh.enabled,
			"Child under archived parent did not show disabled Archived with parent: " + (childInh == null ? "null" : childInh.label));
		var unarchChild = @:privateAccess panel.archivableKeys(["a:ws|a3-child"], false);
		require(unarchChild.length == 0, "archivableKeys(false) allowed unarchiving child under archived parent: " + unarchChild);

		// Context-menu parent move (moveRowToGroup) must sync non-archived children even when pointerY is off the target row.
		agents[0].archived = null;
		agents[agents.length - 1].archived = null;
		now += 5000.0;
		client.agentService().refreshAgents();
		for (_ in 0...6) { pump(); submit(); }
		@:privateAccess panel.pointerY = 9999.0;
		require(panel.moveRowToGroup("a:ws|a1", "g2"), "moveRowToGroup rejected valid parent move with off-target pointerY");
		for (_ in 0...10) { pump(); submit(); }
		require(movedAgents.indexOf("a1->g2") >= 0 && movedAgents.indexOf("a3-child->g2") >= 0,
			"moveRowToGroup did not sync parent and child group: " + movedAgents);

		// Workbench right-click menu: Copy Session Guid on Agent Chat rows & agent-harness Terminal rows (omitted on plain shells).
		var copiedGuids:Array<String> = [];
		panel.copySessionGuid = function(guid) copiedGuids.push(guid);
		terminals.push({id: "t3-agent-guid", name: "Claude · Terminal", group: "g1", cwd: "/w", instance: "owner", state: "running", exitCode: 0,
			available: true, revision: Int64.ofInt(1), workspaceRoot: "/w", agentProvider: "claude", agentSession: "11111111-2222-3333-4444-555555555555", order: 2048});
		terminals.push({id: "t4-agent-pending", name: "Codex · Terminal", group: "g1", cwd: "/w", instance: "owner", state: "running", exitCode: 0,
			available: true, revision: Int64.ofInt(1), workspaceRoot: "/w", agentProvider: "codex", agentSession: null, order: 3072});
		now += 5000.0;
		client.refreshTerminals(true);
		client.agentService().refreshAgents();
		for (_ in 0...6) { pump(); submit(); }
		var guidRows = panel.model.rows("ws");
		if (guidRows == null) throw "Missing guid rows";
		var agentGuidMenu = @:privateAccess panel.rowItems("ws", guidRows.groups.get("g2"), "a:ws|a1", null);
		var agentGuidItem = Lambda.find(agentGuidMenu, function(m) return m.key == "copy-session-guid");
		require(agentGuidItem != null && agentGuidItem.label == "Copy Session Guid" && agentGuidItem.enabled,
			"Workbench agent row with GUID lacked enabled Copy Session Guid");
		if (agentGuidItem != null && agentGuidItem.onSelect != null) agentGuidItem.onSelect.call();
		require(copiedGuids.join(",") == "th1", "Workbench agent Copy Session Guid did not pass thread GUID: " + copiedGuids);
		var agentMissingMenu = @:privateAccess panel.rowItems("ws", guidRows.groups.get("g2"), "a:ws|a3-child", null);
		var agentMissingItem = Lambda.find(agentMissingMenu, function(m) return m.key == "copy-session-guid");
		require(agentMissingItem != null && agentMissingItem.label == "Copy Session Guid" && !agentMissingItem.enabled,
			"Workbench agent row without GUID must show disabled Copy Session Guid");
		var shellMenu = @:privateAccess panel.rowItems("ws", guidRows.groups.get("g1"), "t:ws|t1", null);
		require(Lambda.find(shellMenu, function(m) return m.key == "terminal-copy-guid") == null,
			"Workbench plain shell terminal row must omit Copy Session Guid");
		var agentTermMenu = @:privateAccess panel.rowItems("ws", guidRows.groups.get("g1"), "t:ws|t3-agent-guid", null);
		var agentTermItem = Lambda.find(agentTermMenu, function(m) return m.key == "terminal-copy-guid");
		require(agentTermItem != null && agentTermItem.label == "Copy Session Guid" && agentTermItem.enabled,
			"Workbench agent terminal row with GUID lacked enabled Copy Session Guid");
		var pendingTermMenu = @:privateAccess panel.rowItems("ws", guidRows.groups.get("g1"), "t:ws|t4-agent-pending", null);
		var pendingTermItem = Lambda.find(pendingTermMenu, function(m) return m.key == "terminal-copy-guid");
		require(pendingTermItem != null && pendingTermItem.label == "Copy Session Guid" && !pendingTermItem.enabled,
			"Workbench agent terminal row without GUID must show disabled Copy Session Guid");

		ctx.dispose(); fonts.dispose();
		client.dispose(); connection.close(); server.close();
		trace("PASS: workbench archive UI, toggle button, drag/drop guards, click notices, inherited menus, and multi-select batch archive/unarchive");
	}
}
