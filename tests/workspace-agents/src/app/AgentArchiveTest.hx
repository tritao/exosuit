package app;

import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import process.ProcessManager;
import sys.FileSystem;
import workspace.provider.AgentMetadata;
import workspace.provider.AgentProviderFactory;
import workspace.provider.CodexProvider;
import workspace.provider.WorkspaceAgentService;
import workspace.runtime.WorkspaceDirectories;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceService;
import workspace.storage.WorkspaceSqliteStore;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcCalls;

/** Tests agent session archiving, unarchiving, group-level enforcement, and refusal of connect/prompt while archived. */
class AgentArchiveTest {
	static function require(ok:Bool, message:String):Void {
		if (!ok) throw message;
	}

	public static function run(root:String, executable:String, bridge:String, codexScript:Null<String>):Void {
		// Pure AgentMetadata.setArchived + rollback on storage failure.
		var rec:AgentRecord = {
			id: "m1", name: "Session", group: "work", cwd: root, thread: "th", state: "idle", turn: null, workspaceRoot: root
		};
		var saves = 0;
		AgentMetadata.setArchived(rec, true, function() saves++);
		require(rec.archived == true && saves == 1, "setArchived(true) did not save");
		AgentMetadata.setArchived(rec, true, function() saves++);
		require(saves == 1, "setArchived(true) was not idempotent");
		var threw = false;
		try AgentMetadata.setArchived(rec, false, function() throw "disk full") catch (_:Dynamic) threw = true;
		require(threw && rec.archived == true, "Failed save did not roll back archived flag");
		AgentMetadata.setArchived(rec, false, function() saves++);
		require(rec.archived == null && saves == 2, "setArchived(false) did not clear archived flag");

		// Live CodexProvider archive/unarchive + group enforcement test.
		var dir = root + "/agent-archive";
		if (!FileSystem.exists(dir)) FileSystem.createDirectory(dir);
		var clock = function() return Sys.time() * 1000;
		var processes = new ProcessManager();
		var groups:Array<WorkspaceGroup> = [
			{id: "work", name: "Work", cwd: dir, revision: 1, parent: null, order: 0},
			{id: "archived-grp", name: "Archived", cwd: dir, revision: 1, parent: null, order: 1, archived: true}
		];
		var seed = new WorkspaceService("w", "agent-arch", groups);
		var store = new WorkspaceSqliteStore(dir + "/agents.sqlite", "w", seed.snapshot(), dir);
		var codex = new CodexProvider("owner", new WorkspaceDirectories(dir), function() return groups, processes, clock, store, executable, bridge, codexScript);
		var provider = new WorkspaceAgentService("w", "owner", new WorkspaceDirectories(dir).root,
			AgentProviderFactory.built([codex]), store);
		var pair = MemoryTransport.pair(),
			client = new RpcConnection(pair.client, new ClockTimeSource(clock)),
			server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		provider.bind(server, [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL]);
		function pump():Void {
			client.poll(); server.poll(); provider.poll(); client.poll(); Sys.sleep(0.005);
		}
		function wait(done:Void->Bool):Void {
			var end = clock() + 20000;
			while (!done()) { require(clock() < end, "Timed out: " + provider.status); pump(); }
		}

		// Creating in an archived group must be refused.
		var createErr = "";
		var createDone = false;
		RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, {
			workspace: "w", instance: "owner", id: "blocked", name: "Codex", group: "archived-grp", thread: null
		}, 5000, function(_) throw "Created agent in archived group", function(e) { createErr = e.code(); createDone = true; });
		wait(function() return createDone);
		require(createErr == "group_archived", "CREATE in archived group returned: " + createErr);

		// Start provider & create sessions a1 and a2 (a2 keeps shared transport alive while a1 is archived).
		var created:Null<AgentRecord> = null;
		function tryCreate(id:String):String {
			var err = "", done = false;
			RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, {
				workspace: "w", instance: "owner", id: id, name: "Codex", group: "work", thread: null
			}, 20000, function(r) { created = r; done = true; }, function(e) { err = e.code(); done = true; });
			wait(function() return done);
			return err;
		}
		var firstErr = tryCreate("a1");
		if (firstErr == "provider_starting") {
			wait(function() return StringTools.startsWith(provider.status, "Codex connected"));
			firstErr = tryCreate("a1");
		}
		var a1 = created;
		if (firstErr != "" || a1 == null) throw "Failed to create agent session a1: " + firstErr;
		var a1Thread = a1.thread;
		created = null;
		require(tryCreate("a2") == "" && created != null, "Failed to create agent session a2");

		function act(kind:String, text:String = ""): {view:Null<AgentView>, code:String} {
			var view:Null<AgentView> = null, code = "", done = false;
			RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, {
				workspace: "w", instance: "owner", id: "a1", action: kind, text: text, request: null
			}, 10000, function(v) { view = v; done = true; }, function(e) { code = e.code(); done = true; });
			wait(function() return done);
			return {view: view, code: code};
		}

		// Archive idle a1 directly while a2 stays active: transitions idle->disconnected, persists, and hides from threadSession().
		var archived = act("archive");
		require(archived.code == "" && archived.view != null && archived.view.record.archived == true
			&& archived.view.record.state == "disconnected", "Archive action failed");
		var persisted = store.loadAgents();
		var savedA1 = Lambda.find(persisted, function(r) return r.id == "a1");
		require(savedA1 != null && savedA1.archived == true && savedA1.state == "disconnected",
			"Archived idle agent state/flag not persisted in SQLite");
		require(@:privateAccess codex.threadSession(a1Thread) == null,
			"threadSession() still matched archived session while shared transport stayed alive");
		require(@:privateAccess codex.threadSession(a1Thread, true) != null,
			"threadSession(includeArchived=true) lost archived session");
		require(act("connect").code == "agent_archived", "connect was not refused while archived");
		require(act("prompt", "hello").code == "agent_archived", "prompt was not refused while archived");
		var readWhileArchived = act("read");
		require(readWhileArchived.code == "" && readWhileArchived.view != null && readWhileArchived.view.record.archived == true,
			"read failed while archived");

		// Unarchive a1: clears archived flag, stays disconnected (never auto-reconnects even while a2 keeps shared proxy ready), then explicit connect succeeds.
		var unarchived = act("unarchive");
		require(unarchived.code == "" && unarchived.view != null && unarchived.view.record.archived != true,
			"Unarchive action failed");
		var persistedAfter = store.loadAgents();
		var savedA1After = Lambda.find(persistedAfter, function(r) return r.id == "a1");
		require(savedA1After != null && savedA1After.archived != true, "Unarchived agent not persisted");
		for (_ in 0...5) { provider.poll(); client.poll(); server.poll(); }
		var afterPoll = act("read");
		require(afterPoll.view != null && afterPoll.view.record.state == "disconnected",
			"Unarchiving a1 auto-reconnected while shared proxy stayed ready: " + (afterPoll.view == null ? "null" : afterPoll.view.record.state));
		var conn = act("connect");
		if (conn.code == "provider_starting") {
			wait(function() return StringTools.startsWith(provider.status, "Codex connected"));
			conn = act("connect");
		}
		require(conn.code == "", "connect failed after unarchive: " + conn.code);

		// Parent-archived guard on WorkspaceAgentService: create child a1-child under a1, verify onSessionArchived,
		// PARENT_ARCHIVED refusal on unarchive, AGENT_ARCHIVED refusal on prompt while parent is archived, and group archive preservation.
		var childCreated = false;
		RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, {
			workspace: "w", instance: "owner", id: "a1-child", group: "work", name: "Child", thread: null, provider: "codex", parentRef: "a:a1"
		}, 10000, function(_) childCreated = true, function(e) throw Std.string(e));
		wait(function() return childCreated);
		function actId(id:String, name:String, text:String = ""): {code:String, view:Null<AgentView>} {
			var done = false, code = "", view:Null<AgentView> = null;
			RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, {
				workspace: "w", instance: "owner", id: id, action: name, text: text, request: null
			}, 5000, function(v) { view = v; done = true; }, function(e) { code = e.code(); done = true; });
			wait(function() return done);
			return {code: code, view: view};
		}
		var archivedCallbacks:Array<String> = [];
		provider.onSessionArchived = function(id) archivedCallbacks.push(id);
		provider.isParentArchived = function(parentRef) {
			if (parentRef != "a:a1") return false;
			for (r in provider.records()) if (r.id == "a1") return r.archived == true;
			return false;
		};
		provider.isRefArchived = function(ref) {
			if (ref == "a:a1-child") {
				for (r in provider.records()) if (r.id == "a1") return r.archived == true;
			}
			return false;
		};
		var reArch = act("archive");
		require(reArch.code == "" && archivedCallbacks.indexOf("a1") >= 0, "onSessionArchived did not fire for a1");
		require(actId("a1-child", "unarchive").code == "parent_archived", "unarchive on child while parent archived was not refused with parent_archived");
		require(actId("a1-child", "prompt", "hello").code == "agent_archived", "prompt on child while parent archived was not refused with agent_archived");
		// Unarchive a1 back so group-archive check below runs on active a1/a2/a1-child.
		require(act("unarchive").code == "", "second unarchive of a1 failed");
		provider.isParentArchived = null;
		provider.isRefArchived = null;

		// Group archive enforcement: archiving group "work" detaches idle a1 & a2, persists disconnected, and stops shared proxy.
		groups[0].archived = true;
		provider.enforceArchived(groups);
		var afterGroupArch = act("read");
		require(afterGroupArch.view != null && afterGroupArch.view.record.state == "disconnected",
			"enforceArchived did not disconnect session in archived group");
		var persistedAfterGroup = store.loadAgents();
		var savedA2AfterGroup = Lambda.find(persistedAfterGroup, function(r) return r.id == "a2");
		require(savedA2AfterGroup != null && savedA2AfterGroup.state == "disconnected",
			"enforceArchived did not persist idle->disconnected transition for a2");
		var savedChildAfterGroup = Lambda.find(persistedAfterGroup, function(r) return r.id == "a1-child");
		require(savedChildAfterGroup != null && savedChildAfterGroup.archived != true,
			"enforceArchived stamped explicit archived=true on child session");
		require(act("connect").code == "agent_archived", "connect allowed while parent group archived");
		require(act("prompt", "hi").code == "agent_archived", "prompt allowed while parent group archived");

		provider.dispose();
		client.close();
		server.close();
		store.close();
		processes.shutdown();
		Sys.println("PASS: agent archive/unarchive, persistence, group enforcement, and refusal of connect/prompt while archived");
	}
}
