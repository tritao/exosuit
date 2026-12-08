package app;

import haxeon.rpc.*;
import workspace.runtime.WorkspaceTerminalManager;
import workspace.storage.WorkspaceSqliteStore;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceService;
import workspace.transport.RpcCalls;
import workspace.transport.ClockTimeSource;

private class FaultyTerminalStore implements workspace.service.WorkspaceTerminalPersistence {
  public final records:Array<TerminalRecord> = [];
  final failAt:Int;
  var writes:Int = 0;
  public function new(failAt:Int) this.failAt = failAt;
  public function loadTerminals():Array < TerminalRecord > return records;
  public function saveTerminal(r:TerminalRecord):Void {
    writes++;
    if (writes == failAt) throw "Injected metadata failure";
    if (records.length == 0) records.push(r);
    else records[0] = r;
  }
  public function removeTerminal(id:String):Void records.truncate(0);
}
class TerminalCatalogTests {
  static function require(v:Bool, message:String):Void {
    if (!v) throw message;
  }
  static function failures(root:String):Void {
    for (failAt in[1, 2]) {
      var clock = function() return Sys.time() * 1000;
      var store = new FaultyTerminalStore(failAt);
      var manager = TestTerminals.manager("w", "fault", root, 65536, store);
      var pair = MemoryTransport.pair(), client = new RpcConnection(pair.client, new ClockTimeSource(clock)), server = new RpcConnection(
        pair.server,
        new ClockTimeSource(clock)
      );
      manager.bind(
        server,
        [
          WorkspaceTerminalProtocol.READ,
          WorkspaceTerminalProtocol.CONTROL,
          WorkspaceTerminalProtocol.CATALOG
        ]
      );
      var failed = false;
      RpcCalls.call(client, WorkspaceTerminalProtocol.OPEN, {
        workspace: "w",
        instance: "fault",
        id: "fault-shell",
        create: true,
        columns: 80,
        rows: 24
      }, 1000, function(_) {
        throw "Uncommitted terminal published";
      }, function(e) {
        require(e.code() == "storage_failed" && e.mayHaveRun(), "Storage failure lost ambiguity");
        failed = true;
      }
      );
      client.poll();
      server.poll();
      client.poll();
      require(failed && manager.activeCount() == 0, "Metadata failure leaked active runtime");
      var error = "";
      RpcCalls.call(client, WorkspaceTerminalProtocol.LIST, {workspace: "w", instance: "fault", after: null}, 1000, function(_) {
        throw "Failed metadata remained trusted";
      }, function(e) error = e.code());
      client.poll();
      server.poll();
      client.poll();
      require(error == "storage_unavailable", "Catalog not fenced after storage failure");
      client.close();
      server.close();
      manager.dispose();
    }
  }
  public static function run(root:String):Void {
    failures(root);
    var clock = function() return Sys.time() * 1000;
    var groups:Array<WorkspaceGroup> = [{id: "work", name: "Work", cwd: root, revision: 1}, {
      id: "other",
      name: "Other",
      cwd: root,
      revision: 1
    }
    ];
    var seed:WorkspaceSnapshot = {epoch: "catalog", cursor: 0, groups: groups};
    var path = root + "/terminal-catalog.sqlite";
    var store = new WorkspaceSqliteStore(path, "w", seed);
    var service = new WorkspaceService("w", "ignored", groups, 256, 16, store);
    var manager = TestTerminals.manager(
      "w",
      "first",
      root,
      65536,
      store,
      function() return service.snapshot().groups,
      "catalog"
    );
    var pair = MemoryTransport.pair(), client = new RpcConnection(pair.client, new ClockTimeSource(clock)), server = new RpcConnection(
      pair.server,
      new ClockTimeSource(clock)
    );
    manager.bind(
      server,
      [
        WorkspaceTerminalProtocol.READ,
        WorkspaceTerminalProtocol.CONTROL,
        WorkspaceTerminalProtocol.CATALOG,
        WorkspaceProtocol.TREE
      ]
    );
    var step = function() {
      client.poll();
      server.poll();
      manager.poll();
      client.poll();
    };
    var done = false;
    var open:TerminalOpen = {
      workspace: "w",
      instance: "first",
      id: "catalog-shell",
      create: true,
      group: "work",
      columns: 80,
      rows: 24
    };
    RpcCalls.call(client, WorkspaceTerminalProtocol.OPEN, open, 1000, function(_) done = true, function(e) {
      throw e.code();
    }
    );
    step();
    step();
    require(done, "Catalog shell did not open");
    var record = manager.snapshot().terminals[0];
    require(record.available && record.state == "running" && record.group == "work", "Runtime metadata missing");
    done = false;
    var rename:TerminalRename = {
      workspace: "w",
      instance: "first",
      id: record.id,
      name: "Build shell",
      group: "other",
      expectedRevision: record.revision
    };
    RpcCalls.call(client, WorkspaceTerminalProtocol.RENAME, rename, 1000, function(r) {
      record = r;
      done = true;
    }, function(e) {
      throw e.code();
    }
    );
    step();
    step();
    require(done && record.name == "Build shell" && record.group == "other", "Session rename/group did not commit");
    done = false;
    RpcCalls.call(client, WorkspaceTerminalProtocol.OPEN, open, 1000, function(info) {
      require(info.name == record.name, "Reattachment returned a stale terminal name");
      done = true;
    }, function(e) throw e.code());
    step();
    step();
    require(done, "Renamed terminal did not reattach");
    var error = "";
    RpcCalls.call(client, WorkspaceTerminalProtocol.RENAME, rename, 1000, function(_) {
      throw "Stale rename accepted";
    }, function(e) error = e.code());
    step();
    step();
    require(error == "stale_revision", "Rename CAS ignored");
    RpcCalls.call(client, WorkspaceTerminalProtocol.FORGET, {
      workspace: "w",
      instance: "first",
      id: record.id,
      resourceInstance: record.instance,
      expectedRevision: record.revision
    }, 1000, function(_) {
      throw "Running record removed";
    }, function(e) error = e.code());
    step();
    step();
    require(error == "terminal_running", "Running session forgotten");
    // Drop the entire client connection: list is independent of attached tabs.
    client.close();
    server.close();
    pair = MemoryTransport.pair();
    client = new RpcConnection(pair.client, new ClockTimeSource(clock));
    server = new RpcConnection(pair.server, new ClockTimeSource(clock));
    manager.bind(server, [WorkspaceTerminalProtocol.READ, WorkspaceTerminalProtocol.CATALOG]);
    done = false;
    RpcCalls.call(client, WorkspaceTerminalProtocol.LIST, {workspace: "w", instance: "first", after: null}, 1000, function(list) {
      require(
        list.terminals.length == 1 && list.terminals[0].available && list.terminals[0].name == "Build shell",
        "Detached runtime vanished"
      );
      done = true;
    }, function(e) {
      throw e.code();
    }
    );
    step();
    step();
    require(done, "Read-only discovery missing");
    RpcCalls.call(client, WorkspaceTerminalProtocol.RENAME, rename, 1000, function(_) {
      throw "Read-only rename accepted";
    }, function(e) error = e.code());
    step();
    step();
    require(error == "unauthorized", "Metadata mutation grant ignored");
    RpcCalls.call(client, WorkspaceTerminalProtocol.FORGET, {
      workspace: "w",
      instance: "first",
      id: record.id,
      resourceInstance: record.instance,
      expectedRevision: record.revision
    }, 1000, function(_) {
      throw "Read-only forget accepted";
    }, function(e) error = e.code());
    step();
    step();
    require(error == "unauthorized", "Forget grant ignored");
    var startedBy = Sys.time() + 15;
    while (!TestTerminals.started(root, "catalog")) {
      require(Sys.time() < startedBy, "The catalog shell's host did not start");
      manager.poll();
      Sys.sleep(0.01);
    }
    client.close();
    server.close();
    manager.dispose();
    store.close();
    // A new daemon takes back the shell its host kept, with the record's name and group.
    store = new WorkspaceSqliteStore(path, "w", seed);
    manager = TestTerminals.manager("w", "second", root, 65536, store, function() return groups, "catalog");
    record = manager.snapshot().terminals[0];
    require(
      record.name == "Build shell" && record.group == "other" && record.state == "running" && record.instance == "second"
        && manager.activeCount() == 1,
      "The next service did not take back the shell its host kept, or lost its metadata"
    );
    pair = MemoryTransport.pair();
    client = new RpcConnection(pair.client, new ClockTimeSource(clock));
    server = new RpcConnection(pair.server, new ClockTimeSource(clock));
    manager.bind(
      server,
      [
        WorkspaceTerminalProtocol.READ,
        WorkspaceTerminalProtocol.CONTROL,
        WorkspaceTerminalProtocol.CATALOG,
        WorkspaceProtocol.TREE
      ]
    );
    open.instance = "second";
    done = false;
    RpcCalls.call(client, WorkspaceTerminalProtocol.OPEN, open, 1000, function(info) {
      require(info.state == "running", "The kept shell did not open as running");
      done = true;
    }, function(e) throw e.code());
    step();
    step();
    require(done, "The kept shell did not reattach");
    done = false;
    RpcCalls.call(client, WorkspaceTerminalProtocol.FORGET, {
      workspace: "w",
      instance: "second",
      id: record.id,
      resourceInstance: record.instance,
      expectedRevision: record.revision,
      terminate: true
    }, 1000, function(_) done = true, function(e) {
      throw e.code();
    }
    );
    step();
    step();
    require(
      done && manager.snapshot().terminals.length == 0 && store.loadTerminals().length == 0,
      "Forgotten metadata survived"
    );
    // Repeat removal after a lost acknowledgement is safe.
    done = false;
    RpcCalls.call(client, WorkspaceTerminalProtocol.FORGET, {
      workspace: "w",
      instance: "second",
      id: record.id,
      resourceInstance: record.instance,
      expectedRevision: record.revision
    }, 1000, function(_) done = true, function(e) {
      throw e.code();
    }
    );
    step();
    step();
    require(done, "Forget not idempotent");
    client.close();
    server.close();
    manager.dispose();
    store.close();
    // Metadata can outnumber runtime slots; discovery stays bounded per message.
    store = new WorkspaceSqliteStore(path, "w", seed);
    for (index in 0...20) store.saveTerminal({
      id: "page-" + index,
      name: "Saved " + index,
      group: "work",
      cwd: root,
      instance: "old",
      state: "exited",
      exitCode: 0,
      available: false,
      revision: 1
    }
    );
    manager = TestTerminals.manager("w", "third", root, 65536, store, function() return groups, "catalog");
    pair = MemoryTransport.pair();
    client = new RpcConnection(pair.client, new ClockTimeSource(clock));
    server = new RpcConnection(pair.server, new ClockTimeSource(clock));
    manager.bind(server, [WorkspaceTerminalProtocol.READ, WorkspaceTerminalProtocol.CATALOG]);
    var after:Null<String> = null, seen = 0, pages = 0;
    do {
      done = false;
      RpcCalls.call(client, WorkspaceTerminalProtocol.LIST,
        {workspace: "w", instance: "third", after: after}, 1000, function(page) {
        require(page.terminals.length <= WorkspaceTerminalProtocol.CATALOG_PAGE_LIMIT, "Catalog page exceeded budget");
        seen += page.terminals.length;
        pages++;
        after = page.next;
        done = true;
      }, function(e) {
        throw e.code();
      }
      );
      step();
      step();
      require(done, "Catalog page missing");
    } while (after != null);
    require(seen == 20 && pages == 4, "Catalog pagination lost or duplicated records");
    client.close();
    server.close();
    manager.dispose();
    store.close();
    Sys
      .println("PASS: terminal catalog discovery after detach, rename/group CAS, permissions, adoption by the next service and idempotent forget");
  }
}
