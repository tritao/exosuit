package app;

import haxe.Int64;
import haxe.io.Bytes;
import haxeon.rpc.*;
import sys.FileSystem;
import workspace.client.SessionIndexSource;
import workspace.client.WorkspaceCatalogMirror;
import workspace.runtime.WorkspaceCatalogService;
import workspace.runtime.WorkspaceDirectories;
import workspace.service.WorkspaceAgentProtocol.AgentRecord;
import workspace.service.WorkspaceArchive;
import workspace.service.WorkspaceCatalogProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceService;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.storage.WorkspaceSqliteStore;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcCalls;
import workspace.transport.RpcFailures;

/**
	End-to-end headless tests for WorkspaceArchive, WorkspaceService archive persistence/replay,
	WorkspaceTerminalManager archive lifecycle enforcement, WorkspaceCatalogService attention/snapshot,
	and SessionIndexSource filtering.
**/
class WorkspaceArchiveTests {
	static function require(ok:Bool, message:String):Void {
		if (!ok) throw message;
	}

	static function pureHelperTests():Void {
		var groups:Array<WorkspaceGroup> = [
			{id: "active", name: "Active", cwd: null, revision: 1, parent: null, order: 0},
			{id: "archived-parent", name: "Archived Parent", cwd: null, revision: 1, parent: null, order: 1, archived: true},
			{id: "inherited-child", name: "Inherited Child", cwd: null, revision: 1, parent: "archived-parent", order: 0},
			{id: "explicit-grandchild", name: "Explicit Grandchild", cwd: null, revision: 1, parent: "inherited-child", order: 0, archived: true},
			{id: "cyc-a", name: "Cycle A", cwd: null, revision: 1, parent: "cyc-b", order: 0},
			{id: "cyc-b", name: "Cycle B", cwd: null, revision: 1, parent: "cyc-a", order: 0},
			{id: "cyc-c", name: "Cycle C", cwd: null, revision: 1, parent: "cyc-d", order: 0, archived: true},
			{id: "cyc-d", name: "Cycle D", cwd: null, revision: 1, parent: "cyc-c", order: 0}
		];
		require(!WorkspaceArchive.isGroupArchived(null, groups), "null group must not be archived");
		require(!WorkspaceArchive.isGroupArchived(WorkspaceProtocol.ROOT_GROUP, groups), "root group must not be archived");
		require(!WorkspaceArchive.isGroupArchived("active", groups), "active group must not be archived");
		require(WorkspaceArchive.isGroupArchived("archived-parent", groups), "archived parent must be archived");
		require(!WorkspaceArchive.hasArchivedAncestor("archived-parent", groups), "archived parent has no archived ancestor");
		require(WorkspaceArchive.isGroupArchived("inherited-child", groups), "child of archived parent must be effectively archived");
		require(WorkspaceArchive.hasArchivedAncestor("inherited-child", groups), "child of archived parent must report archived ancestor");
		require(WorkspaceArchive.isGroupArchived("explicit-grandchild", groups), "grandchild must be archived");
		require(WorkspaceArchive.hasArchivedAncestor("explicit-grandchild", groups), "grandchild has archived ancestor");
		require(!WorkspaceArchive.isGroupArchived("cyc-a", groups), "non-archived cycle must terminate and return false");
		require(WorkspaceArchive.isGroupArchived("cyc-d", groups), "archived cycle must terminate and return true");
		require(WorkspaceArchive.hasArchivedAncestor("cyc-d", groups), "cycle member with archived ancestor must detect it");
		require(WorkspaceArchive.isItemArchived(true, WorkspaceProtocol.ROOT_GROUP, groups), "explicitly archived root item must be archived");
		require(!WorkspaceArchive.isItemArchived(null, WorkspaceProtocol.ROOT_GROUP, groups), "active root item must not be archived");
		require(WorkspaceArchive.isItemArchived(null, "inherited-child", groups), "item under archived ancestor must be effectively archived");
		require(!WorkspaceArchive.isItemArchived(false, "active", groups), "active item in active group must not be archived");
	}

	static function catalogAndSessionIndexTests(root:String):Void {
		var groups:Array<WorkspaceGroup> = [
			{id: "active", name: "Active", cwd: root, revision: 1, parent: null, order: 0},
			{id: "arch", name: "Archived", cwd: root, revision: 1, parent: null, order: 1, archived: true},
			{id: "sub", name: "Sub", cwd: root, revision: 1, parent: "arch", order: 0}
		];
		var terminals:Array<TerminalRecord> = [
			{id: "t-active", name: "Active Term", group: "active", cwd: root, instance: "i", state: "exited", exitCode: 1, available: true, revision: Int64.ofInt(1)},
			{id: "t-arch-direct", name: "Archived Term", group: "active", cwd: root, instance: "i", state: "exited", exitCode: 1, available: true, revision: Int64.ofInt(1), archived: true},
			{id: "t-arch-group", name: "Inherited Term", group: "sub", cwd: root, instance: "i", state: "exited", exitCode: 1, available: true, revision: Int64.ofInt(1)}
		];
		var sessions:Array<AgentRecord> = [
			{id: "a-active", name: "Active Agent", group: "active", cwd: root, thread: "th1", state: "needs-attention", turn: null, workspaceRoot: root},
			{id: "a-arch-direct", name: "Archived Agent", group: "active", cwd: root, thread: "th2", state: "needs-attention", turn: null, workspaceRoot: root, archived: true},
			{id: "a-arch-group", name: "Inherited Agent", group: "sub", cwd: root, thread: "th3", state: "needs-attention", turn: null, workspaceRoot: root}
		];
		var reqs:Map<String, Int> = ["a-active" => 1, "a-arch-direct" => 2, "a-arch-group" => 3];
		var now = 1.0;
		var catalog = new WorkspaceCatalogService("w", "i",
			function() return {name: "W", folders: [root], scratch: null},
			function() return groups,
			function() return sessions,
			function() return reqs,
			function() return terminals,
			function() return now);
		var whole = catalog.whole({machine: "m", workspace: "w"});
		// Only active terminal (1) + active session (1 state + 1 req = 2) = 3 total attention.
		require(whole.attention == 3, "Archived items leaked into catalog attention: " + whole.attention);
		var archGroup = Lambda.find(whole.groups, function(g) return g.id == "arch");
		require(archGroup != null && archGroup.archived == true, "Catalog whole() lost group.archived");
		var archTerm = Lambda.find(whole.terminals, function(t) return t.id == "t-arch-direct");
		require(archTerm != null && archTerm.archived == true && archTerm.attention == 0, "Catalog lost terminal.archived or kept attention");
		var inheritedTerm = Lambda.find(whole.terminals, function(t) return t.id == "t-arch-group");
		require(inheritedTerm != null && inheritedTerm.archived != true && inheritedTerm.attention == 0, "Inherited archived terminal kept attention");
		var archSession = Lambda.find(whole.sessions, function(s) return s.id == "a-arch-direct");
		require(archSession != null && archSession.archived == true && archSession.attention == 0, "Catalog lost session.archived or kept attention");

		// Round-trip through snapshot encoding and SessionIndexSource: archived items must be excluded from SessionIndex.
		var decoded = WorkspaceCatalogProtocol.decodeSnapshot(WorkspaceCatalogProtocol.encodeSnapshot(whole));
		var mirror = new WorkspaceCatalogMirror();
		mirror.apply(decoded);
		var source = new SessionIndexSource();
		var entries = source.entriesOf("m", "w", "W", mirror);
		var ids = [for (e in entries) e.id];
		ids.sort(Reflect.compare);
		require(ids.join(",") == "a-active,t-active", "SessionIndexSource did not exclude archived items: " + ids.join(","));
	}

	public static function run(root:String):Void {
		pureHelperTests();
		catalogAndSessionIndexTests(root);

		var dir = root + "/archive-service";
		if (!FileSystem.exists(dir)) FileSystem.createDirectory(dir);
		var dbPath = dir + "/catalog.sqlite";
		var stateName = "archive-lifecycle";
		var directories = new WorkspaceDirectories(dir);
		var seed = new WorkspaceService("w", "arch-epoch", [
			{id: "parent", name: "Parent", cwd: dir, revision: 1, parent: null, order: 0},
			{id: "child", name: "Child", cwd: null, revision: 1, parent: "parent", order: 0},
			{id: "grandchild", name: "Grandchild", cwd: null, revision: 1, parent: "child", order: 0, archived: true}
		]);
		var store = new WorkspaceSqliteStore(dbPath, "w", seed.snapshot(), dir);
		var service = new WorkspaceService("w", "arch-epoch", seed.snapshot().groups, 256, 16, store, directories.resolve);
		var clock = function() return Sys.time() * 1000;
		var pair = MemoryTransport.pair(),
			client = new RpcConnection(pair.client, new ClockTimeSource(clock)),
			server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var grants = [
			WorkspaceProtocol.READ,
			WorkspaceProtocol.WRITE,
			WorkspaceProtocol.TREE,
			WorkspaceProtocol.REMOVE,
			WorkspaceProtocol.ORDER,
			WorkspaceProtocol.ARCHIVE,
			WorkspaceTerminalProtocol.READ,
			WorkspaceTerminalProtocol.CONTROL,
			WorkspaceTerminalProtocol.CATALOG
		];
		service.bind(server, grants);
		var terminals = TestTerminals.manager("w", "gen1", dir, 65536, store, function() return service.snapshot().groups, stateName);
		service.onGroupChanged = function(allGroups) terminals.enforceArchived(allGroups);
		terminals.bind(server, grants);

		function pump():Void {
			client.poll();
			server.poll();
			terminals.poll();
			client.poll();
		}
		for (_ in 0...4) pump();

		var opCounter = 0;
		function updateGroup(id:String, name:String, parent:Null<String>, cwd:Null<String>, revision:Int, archived:Null<Bool>):RenameResult {
			opCounter++;
			var result:Null<RenameResult> = null, err = "";
			RpcCalls.call(client, WorkspaceProtocol.GROUP, {
				workspace: "w", epoch: "arch-epoch", operation: "arch-op-" + opCounter, group: id,
				expectedRevision: revision, name: name, action: "update", parent: parent, cwd: cwd, order: 0, archived: archived
			}, 2000, function(r) result = r, function(e) err = e.code());
			pump();
			require(result != null && err == "", "Group update failed for " + id + ": " + err);
			return result;
		}
		function openTerm(id:String, create:Bool, ?group:String, ?expectError:String):Null<TerminalInfo> {
			var info:Null<TerminalInfo> = null, err = "";
			RpcCalls.call(client, WorkspaceTerminalProtocol.OPEN, {
				workspace: "w", instance: "gen1", id: id, create: create, columns: 80, rows: 24, group: group
			}, 2000, function(i) info = i, function(e) err = e.code());
			pump();
			if (expectError != null) {
				require(err == expectError, "Expected OPEN error " + expectError + " for " + id + ", got: " + err);
				return null;
			}
			require(info != null && err == "", "OPEN failed for " + id + ": " + err);
			return info;
		}
		function renameTerm(rec:TerminalRecord, archived:Null<Bool>):TerminalRecord {
			var out:Null<TerminalRecord> = null, err = "";
			RpcCalls.call(client, WorkspaceTerminalProtocol.RENAME, {
				workspace: "w", instance: "gen1", id: rec.id, name: rec.name, group: rec.group,
				expectedRevision: rec.revision, archived: archived
			}, 2000, function(r) out = r, function(e) err = e.code());
			pump();
			require(out != null && err == "", "RENAME failed for " + rec.id + ": " + err);
			return out;
		}
		function findTerminal(id:String):TerminalRecord {
			var found = Lambda.find(terminals.snapshot().terminals, function(t) return t.id == id);
			require(found != null, "Missing terminal " + id);
			return found;
		}

		// Spawn running terminals in parent, child, and root.
		var t1 = openTerm("t1", true, "parent");
		var t2 = openTerm("t2", true, "child");
		var t3 = openTerm("t3", true, WorkspaceProtocol.ROOT_GROUP);
		if (t1 == null || t2 == null || t3 == null) throw "Spawned terminals returned null";
		require(t1.state == "running" && t2.state == "running" && t3.state == "running", "Spawned terminals did not start running");
		// Creating inside explicitly archived grandchild must be refused.
		openTerm("t-blocked", true, "grandchild", "group_archived");

		// Wait briefly for terminal hosts to write host.json so we exercise real host shutdown.
		var hostDeadline = clock() + 5000;
		while (!TestTerminals.started(dir, stateName) && clock() < hostDeadline) {
			Sys.sleep(0.02);
			pump();
		}

		// Direct terminal archive: stops running terminal t3 and preserves its record.
		var t3Archived = renameTerm(findTerminal("t3"), true);
		require(t3Archived.archived == true && t3Archived.state == "exited", "Archiving t3 did not mark archived & exited");
		require(findTerminal("t3").state == "exited", "t3 catalog state not exited after archive");

		// Verify OPEN, RESTART, INPUT, RESIZE, SET_CONTROL are all refused on archived t3.
		openTerm("t3", false, null, "terminal_archived");
		var errCode = "";
		RpcCalls.call(client, WorkspaceTerminalProtocol.RESTART, {workspace: "w", instance: "gen1", id: "t3"}, 2000,
			function(_) throw "RESTART succeeded on archived terminal", function(e) errCode = e.code());
		pump();
		require(errCode == "terminal_archived", "RESTART did not refuse archived terminal: " + errCode);
		errCode = "";
		RpcCalls.call(client, WorkspaceTerminalProtocol.INPUT, {workspace: "w", instance: "gen1", id: "t3", sequence: 1, data: Bytes.ofString("hi\n")}, 2000,
			function(_) throw "INPUT succeeded on archived terminal", function(e) errCode = e.code());
		pump();
		require(errCode == "terminal_archived", "INPUT did not refuse archived terminal: " + errCode);
		errCode = "";
		RpcCalls.call(client, WorkspaceTerminalProtocol.RESIZE, {workspace: "w", instance: "gen1", id: "t3", columns: 100, rows: 30}, 2000,
			function(_) throw "RESIZE succeeded on archived terminal", function(e) errCode = e.code());
		pump();
		require(errCode == "terminal_archived", "RESIZE did not refuse archived terminal: " + errCode);
		errCode = "";
		RpcCalls.call(client, WorkspaceTerminalProtocol.SET_CONTROL, {workspace: "w", instance: "gen1", id: "t3", claim: true, takeover: true}, 2000,
			function(_) throw "SET_CONTROL succeeded on archived terminal", function(e) errCode = e.code());
		pump();
		require(errCode == "terminal_archived", "SET_CONTROL did not refuse archived terminal: " + errCode);

		// Archive parent group: sets archived=true ONLY on parent, stops both t1 (in parent) and t2 (in child).
		var parentRes = updateGroup("parent", "Parent", null, dir, 1, true);
		require(parentRes.group.archived == true, "Parent group was not archived");
		// Updating an archived group while omitting `archived` (older client) must preserve archived=true and replay cleanly.
		var renamedWhileArchived = updateGroup("parent", "Parent Renamed", null, dir, parentRes.group.revision, null);
		require(renamedWhileArchived.group.archived == true && renamedWhileArchived.group.name == "Parent Renamed",
			"Updating archived group with archived=null silently unarchived it");
		var childSnap = Lambda.find(service.snapshot().groups, function(g) return g.id == "child");
		var grandSnap = Lambda.find(service.snapshot().groups, function(g) return g.id == "grandchild");
		require(childSnap != null && childSnap.archived != true, "Archiving parent mutated child explicit archived flag");
		require(grandSnap != null && grandSnap.archived == true, "Archiving parent lost grandchild explicit archived flag");
		require(findTerminal("t1").state == "exited" && findTerminal("t2").state == "exited", "Archiving parent did not stop descendant terminals");
		openTerm("t2", false, null, "terminal_archived");
		openTerm("t-in-child", true, "child", "group_archived");

		// Restart service + terminal manager from SQLite: verify operation replay (including archived=null update) & non-adoption.
		client.close(); server.close(); terminals.dispose(); store.close();
		var store2 = new WorkspaceSqliteStore(dbPath, "w", seed.snapshot(), dir);
		var service2 = new WorkspaceService("w", "arch-epoch", seed.snapshot().groups, 256, 16, store2, directories.resolve);
		var p2 = Lambda.find(service2.snapshot().groups, function(g) return g.id == "parent");
		var c2 = Lambda.find(service2.snapshot().groups, function(g) return g.id == "child");
		var g2 = Lambda.find(service2.snapshot().groups, function(g) return g.id == "grandchild");
		if (p2 == null || c2 == null || g2 == null) throw "SQLite restart missing groups";
		require(p2.archived == true && p2.name == "Parent Renamed" && c2.archived != true && g2.archived == true,
			"SQLite restart did not preserve exact archive flags across hierarchy");

		var pair2 = MemoryTransport.pair(),
			client2 = new RpcConnection(pair2.client, new ClockTimeSource(clock)),
			server2 = new RpcConnection(pair2.server, new ClockTimeSource(clock));
		service2.bind(server2, grants);
		var terminals2 = TestTerminals.manager("w", "gen2", dir, 65536, store2, function() return service2.snapshot().groups, stateName);
		service2.onGroupChanged = function(allGroups) terminals2.enforceArchived(allGroups);
		terminals2.bind(server2, grants);
		function pump2():Void { client2.poll(); server2.poll(); terminals2.poll(); client2.poll(); }
		for (_ in 0...4) pump2();
		require(terminals2.activeCount() == 0, "Restarted terminal manager adopted an archived terminal");
		var t3Reloaded = Lambda.find(terminals2.snapshot().terminals, function(t) return t.id == "t3");
		if (t3Reloaded == null) throw "Archived terminal missing after restart";
		require(t3Reloaded.archived == true && t3Reloaded.state == "exited", "Archived terminal did not survive restart as exited");

		// Unarchive t3: must remain exited (never auto-spawn), then RESTART brings it back to running.
		var t3Unarchived:Null<TerminalRecord> = null;
		RpcCalls.call(client2, WorkspaceTerminalProtocol.RENAME, {
			workspace: "w", instance: "gen2", id: "t3", name: t3Reloaded.name, group: t3Reloaded.group,
			expectedRevision: t3Reloaded.revision, archived: false
		}, 2000, function(r) t3Unarchived = r, function(e) throw RpcFailures.message(e));
		pump2();
		require(t3Unarchived != null && t3Unarchived.archived != true && t3Unarchived.state == "exited",
			"Unarchiving t3 did not leave it exited");
		require(terminals2.activeCount() == 0, "Unarchiving t3 auto-spawned a shell");

		var restarted:Null<TerminalInfo> = null;
		RpcCalls.call(client2, WorkspaceTerminalProtocol.RESTART, {workspace: "w", instance: "gen2", id: "t3"}, 5000,
			function(i) restarted = i, function(e) throw RpcFailures.message(e));
		pump2();
		require(restarted != null && restarted.state == "running", "Unarchived t3 could not be restarted");

		// Unarchive parent: parent and child become active, grandchild stays archived, t1 stays exited until restarted.
		var unarchParent:Null<RenameResult> = null;
		RpcCalls.call(client2, WorkspaceProtocol.GROUP, {
			workspace: "w", epoch: "arch-epoch", operation: "arch-op-unarchive-parent", group: "parent",
			expectedRevision: p2.revision, name: "Parent", action: "update", parent: null, cwd: dir, order: 0, archived: false
		}, 2000, function(r) unarchParent = r, function(e) throw RpcFailures.message(e));
		pump2();
		require(unarchParent != null && unarchParent.group.archived != true, "Parent unarchive failed");
		var afterGroups = service2.snapshot().groups;
		require(!WorkspaceArchive.isGroupArchived("parent", afterGroups)
			&& !WorkspaceArchive.isGroupArchived("child", afterGroups)
			&& WorkspaceArchive.isGroupArchived("grandchild", afterGroups),
			"Unarchiving parent did not preserve grandchild explicit archive flag");
		var t1After = Lambda.find(terminals2.snapshot().terminals, function(t) return t.id == "t1");
		require(t1After != null && t1After.state == "exited", "Unarchiving parent auto-started t1");

		// Cascade archive: archiving a parent terminal fires onTerminalArchived and archiveTerminal stops child while retaining parentRef.
		var childOpened:Null<TerminalInfo> = null;
		RpcCalls.call(client2, WorkspaceTerminalProtocol.OPEN, {
			workspace: "w", instance: "gen2", id: "t3-child", create: true, columns: 80, rows: 24,
			group: WorkspaceProtocol.ROOT_GROUP, parentRef: "t:t3"
		}, 5000, function(i) childOpened = i, function(e) throw RpcFailures.message(e));
		pump2();
		require(childOpened != null && childOpened.state == "running" && childOpened.parentRef == "t:t3", "Child terminal did not open with parentRef");
		var cascadeIds:Array<String> = [];
		terminals2.onTerminalArchived = function(id) {
			cascadeIds.push(id);
			if (id == "t3") terminals2.archiveTerminal("t3-child");
		};
		var t3Now = Lambda.find(terminals2.snapshot().terminals, function(t) return t.id == "t3");
		if (t3Now == null) throw "t3 missing before cascade archive";
		RpcCalls.call(client2, WorkspaceTerminalProtocol.RENAME, {
			workspace: "w", instance: "gen2", id: "t3", name: t3Now.name, group: t3Now.group,
			expectedRevision: t3Now.revision, archived: true
		}, 2000, function(_) {}, function(e) throw RpcFailures.message(e));
		pump2();
		require(cascadeIds.indexOf("t3") >= 0, "onTerminalArchived did not fire for t3");
		var childAfter = Lambda.find(terminals2.snapshot().terminals, function(t) return t.id == "t3-child");
		if (childAfter == null) throw "Cascade-archived child missing";
		require(childAfter.archived == true && childAfter.state == "exited" && childAfter.parentRef == "t:t3",
			"Cascade-archived child did not stop cleanly or lost parentRef: " + childAfter);
		// Refusal to unarchive child terminal while parent is archived.
		terminals2.isParentArchived = function(parentRef) {
			if (parentRef != "t:t3") return false;
			var p = Lambda.find(terminals2.snapshot().terminals, function(t) return t.id == "t3");
			return p != null && p.archived == true;
		};
		var unarchErr:Null<String> = null;
		RpcCalls.call(client2, WorkspaceTerminalProtocol.RENAME, {
			workspace: "w", instance: "gen2", id: "t3-child", name: childAfter.name, group: childAfter.group,
			expectedRevision: childAfter.revision, archived: false
		}, 2000, function(_) {}, function(e) unarchErr = e.code());
		pump2();
		require(unarchErr == "parent_archived", "Unarchiving child terminal while parent archived should fail with parent_archived, got: " + unarchErr);

		client2.close(); server2.close(); terminals2.dispose(); store2.close();
		Sys.println("PASS: archive helpers, SQLite persistence/replay, terminal lifecycle enforcement, catalog attention and SessionIndex filtering");
	}
}
