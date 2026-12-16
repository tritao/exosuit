package app;

import haxe.Int64;
import haxe.io.Bytes;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import std.wire.MessagePack;
import terminalsession.TerminalEvent;
import workspace.runtime.AgentTerminalIdentity;
import workspace.runtime.TerminalActivityScanner;
import workspace.runtime.WorkspaceCatalogService;
import workspace.runtime.WorkspaceTerminalManager;
import workspace.service.WorkspaceCatalogProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcCalls;

/**
  Tests terminal activity detection end-to-end:
  - TerminalActivityScanner BEL / OSC 9 / OSC 777 / OSC 0 / OSC 9;4 / chunk-split handling.
  - Wire encoding/decoding of TerminalRecord (@:id(16)), TerminalInfo (@:id(20)), CatalogTerminal (@:id(14)).
  - WorkspaceTerminalManager hysteresis (output -> "busy", quiet >1.5s -> "idle", BEL/OSC -> "attention",
    INPUT clears "attention", exited clears activity, and hook-driven activity.log overrides).
**/
@:access(workspace.runtime.WorkspaceTerminalManager)
class TerminalActivityTests {
  static function require(v:Bool, message:String):Void {
    if (!v) throw message;
  }

  static function scanText(scanner:TerminalActivityScanner, text:String):Bool {
    var bytes = Bytes.ofString(text);
    return scanner.scan(bytes, bytes.length);
  }

  static function scannerContract():Void {
    var scanner = new TerminalActivityScanner();
    require(!scanText(scanner, "normal terminal output\r\n"), "plain output triggered attention");
    require(scanText(scanner, "done!\x07"), "standalone BEL did not trigger attention");
    require(!scanText(scanner, "\x1b]0;Window Title\x07"), "OSC 0 title terminated by BEL falsely triggered attention");
    require(!scanText(scanner, "\x1b]2;Tab Title\x07"), "OSC 2 title terminated by BEL falsely triggered attention");
    require(scanText(scanner, "\x1b]9;Waiting for input\x07"), "OSC 9 notification (BEL) did not trigger attention");
    require(scanText(scanner, "\x1b]9;Build finished\x1b\\"), "OSC 9 notification (ST) did not trigger attention");
    require(!scanText(scanner, "\x1b]9;4;1;50\x07"), "OSC 9;4 progress bar falsely triggered attention");
    require(!scanText(scanner, "\x1b]9;4;0\x07"), "OSC 9;4 progress reset falsely triggered attention");
    require(scanText(scanner, "\x1b]777;notify;Agent;Approval needed\x07"), "OSC 777 notification did not trigger attention");
    require(scanText(scanner, "\x1b]777;notify;Agent;Approval needed\x1b\\"), "OSC 777 notification (ST) did not trigger attention");

    // Chunk boundary split: OSC 9 split across two chunks.
    scanner.reset();
    require(!scanText(scanner, "\x1b]9;Need "), "partial OSC 9 triggered early");
    require(scanText(scanner, "approval\x07"), "split OSC 9 did not trigger on completion");

    // Chunk boundary split: OSC 0 split across two chunks must NOT treat terminating BEL as standalone BEL.
    scanner.reset();
    require(!scanText(scanner, "\x1b]0;Some Title"), "partial OSC 0 triggered");
    require(!scanText(scanner, "\x07more text"), "split OSC 0 BEL falsely triggered attention");

    // Empty OSC 9 without body should not trigger attention.
    scanner.reset();
    require(!scanText(scanner, "\x1b]9\x07"), "bodyless OSC 9 falsely triggered");
    require(!scanText(scanner, "\x1b]9;\x07"), "empty OSC 9 falsely triggered");

    // Regression: UTF-8 continuation byte 0x9C inside OSC 0 title (e.g. Claude Code's "✳" = E2 9C B3)
    // must NOT terminate the OSC early and turn its trailing BEL into a false-positive standalone BEL.
    scanner.reset();
    require(!scanText(scanner, "\x1b]0;✳ Claude Code\x07"), "UTF-8 0x9C inside OSC 0 title falsely triggered attention");
    require(!scanText(scanner, "\x1b]2;✓ Done ✳\x07"), "UTF-8 0x9C inside OSC 2 title falsely triggered attention");

    // Regression: padded/overflowed OSC codes must not silently truncate to 9 or 777.
    scanner.reset();
    require(!scanText(scanner, "\x1b]0000099;not osc 9\x07"), "padded OSC 99 falsely parsed as OSC 9");
    require(!scanText(scanner, "\x1b]99999999;overflow\x07"), "overflowed OSC code falsely triggered attention");
  }

  static function antigravityHookIsolationContract(root:String):Void {
    var dir = sys.FileSystem.fullPath(root) + "/agy-hook-isolation";
    var args = AgentTerminalIdentity.reporting("antigravity", dir, true);
    require(args.length == 2 && args[0] == "--add-dir", "antigravity reporting args missing");
    var hooksJson = sys.io.File.getContent(dir + "/.agents/hooks.json");
    var parsed:Dynamic = haxe.Json.parse(hooksJson);
    var group:Dynamic = Reflect.field(parsed, "exosuit-identity");
    require(group != null, "exosuit-identity hooks missing");
    function cmdOf(event:String):String {
      var list:Array<Dynamic> = Reflect.field(group, event);
      require(list != null && list.length == 1, "missing hook for " + event);
      return Std.string(Reflect.field(list[0], "command"));
    }
    require(cmdOf("SessionStart").indexOf("agy-identity") >= 0, "SessionStart should use agy-identity");
    require(cmdOf("Stop").indexOf("agy-identity") >= 0, "Stop should use agy-identity");
    for (evt in ["BeforeAgent", "BeforeTool", "Notification"]) {
      var cmd = cmdOf(evt);
      require(cmd.indexOf("agy-activity") >= 0 && cmd.indexOf("agy-identity") < 0,
        evt + " must use lightweight agy-activity script, not agy-identity: " + cmd);
    }
    var ext = Sys.systemName() == "Windows" ? ".ps1" : ".sh";
    var actScript = sys.io.File.getContent(dir + "/agy-activity" + ext);
    require(actScript.indexOf("sessions.log") < 0 && actScript.indexOf("activity.log") >= 0,
      "agy-activity script must only write activity.log, never sessions.log");
    AgentTerminalIdentity.remove(dir);
  }

  static function wireContract():Void {
    var rec:TerminalRecord = {
      id: "t-wire", name: "Shell", group: WorkspaceProtocol.ROOT_GROUP, cwd: "/tmp",
      instance: "i", state: "running", exitCode: 0, available: true, revision: Int64.ofInt(1),
      activity: "busy"
    };
    var decodedRec = MessagePack.decode<TerminalRecord>(MessagePack.encode(rec)).unwrap();
    require(decodedRec.activity == "busy", "TerminalRecord @:id(16) activity did not round-trip: " + decodedRec.activity);

    var info:TerminalInfo = {
      id: "t-wire", cwd: "/tmp", state: "running", exitCode: 0, columns: 80, rows: 24,
      start: Int64.ofInt(0), end: Int64.ofInt(0), activity: "attention"
    };
    var decodedInfo = MessagePack.decode<TerminalInfo>(MessagePack.encode(info)).unwrap();
    require(decodedInfo.activity == "attention", "TerminalInfo @:id(20) activity did not round-trip: " + decodedInfo.activity);

    var cat = WorkspaceCatalogProtocol.terminal(rec, 0);
    require(cat.activity == "busy", "WorkspaceCatalogProtocol.terminal did not copy activity");
    var decodedCat = MessagePack.decode<CatalogTerminal>(MessagePack.encode(cat)).unwrap();
    require(decodedCat.activity == "busy", "CatalogTerminal @:id(14) activity did not round-trip: " + decodedCat.activity);
  }

  static function managerHysteresisContract(root:String):Void {
    var fakeNow:Float = 1000.0;
    var rpcClock = function() return fakeNow * 1000.0;
    var manager = TestTerminals.manager("w", "act", root, 65536, null, null, "activity-hysteresis");
    manager.clock = function() return fakeNow;

    var pair = MemoryTransport.pair();
    var client = new RpcConnection(pair.client, new ClockTimeSource(rpcClock));
    var server = new RpcConnection(pair.server, new ClockTimeSource(rpcClock));
    manager.bind(server, [
      WorkspaceTerminalProtocol.READ,
      WorkspaceTerminalProtocol.CONTROL,
      WorkspaceTerminalProtocol.CATALOG
    ]);

    function step():Void {
      client.poll();
      server.poll();
      manager.poll();
      client.poll();
    }

    var opened:Null<TerminalInfo> = null;
    RpcCalls.call(client, WorkspaceTerminalProtocol.OPEN, {
      workspace: "w", instance: "act", id: "t-act", create: true, columns: 80, rows: 24, watch: true
    }, 5000, function(v) opened = v, function(e) throw "OPEN failed: " + e.code());
    var until = Sys.time() + 10.0;
    while (opened == null && Sys.time() < until) { step(); Sys.sleep(0.01); }
    require(opened != null, "OPEN timed out");

    // Settle any initial shell startup output, then reset to a clean deterministic state.
    var foundRuntime = manager.terminals.get("t-act");
    if (foundRuntime == null) throw "runtime terminal missing";
    var runtime = foundRuntime;
    function sendOutput(text:String):Void {
      var bytes = Bytes.ofString(text);
      manager.handleTerminalEvent(runtime, TerminalEvent.output(runtime.end, bytes, bytes.length));
    }
    // Drain any initial shell startup banner so live PTY output doesn't race with deterministic clock assertions.
    var settleEnd = Sys.time() + 1.5;
    var lastEndOffset = runtime.end;
    var quietSince = Sys.time();
    while (Sys.time() < settleEnd && Sys.time() - quietSince < 0.25) {
      step();
      if (runtime.end != lastEndOffset) {
        lastEndOffset = runtime.end;
        quietSince = Sys.time();
      }
      Sys.sleep(0.01);
    }
    var liveBackend = runtime.backend;
    runtime.activity = "idle";
    runtime.lastOutputAt = 0.0;
    runtime.hookState = null;
    runtime.activityScanner.reset();

    function currentRecord():TerminalRecord {
      for (r in manager.snapshot().terminals) if (r.id == "t-act") return r;
      throw "t-act missing from snapshot";
    }

    // Track catalog watch notifications via WorkspaceCatalogService to ensure notifications fire only on transitions.
    var catalogService = new WorkspaceCatalogService("w", "act",
      function() return {name: "w", folders: [root], scratch: null},
      function() return [],
      function() return [],
      function() return new Map(),
      function() return manager.snapshot().terminals,
      function() return fakeNow);
    var catPair = MemoryTransport.pair();
    var catClient = new RpcConnection(catPair.client, new ClockTimeSource(rpcClock));
    var catServer = new RpcConnection(catPair.server, new ClockTimeSource(rpcClock));
    catalogService.bind(catServer, [WorkspaceCatalogProtocol.CAPABILITY, WorkspaceTerminalProtocol.READ]);
    var catalogHints = 0;
    catClient.onNotification(WorkspaceCatalogProtocol.CHANGED, WorkspaceCatalogProtocol.decodeChange, function(_) catalogHints++);
    var catReady = false;
    RpcCalls.call(catClient, WorkspaceCatalogProtocol.CATALOG, {
      ref: {machine: "m", workspace: "w"}, resume: null, watch: true
    }, 5000, function(_) catReady = true, function(e) throw "CATALOG failed: " + e.code());
    for (_ in 0...5) { catClient.poll(); catServer.poll(); catalogService.poll(); }
    require(catReady, "catalog watch not ready");
    catalogHints = 0;

    function pollCatalog():Void {
      fakeNow += 0.15;
      catalogService.poll();
      catServer.poll();
      catClient.poll();
    }

    require(currentRecord().activity == "idle", "initial activity should be idle, got " + currentRecord().activity);

    // 1. Output -> "busy"
    sendOutput("compiling...\r\n");
    require(currentRecord().activity == "busy", "output did not mark terminal busy");
    pollCatalog();
    require(catalogHints == 1, "idle->busy should emit 1 catalog hint, got " + catalogHints);

    // 2. Subsequent output chunks while already "busy" must NOT emit extra catalog hints.
    sendOutput("still compiling...\r\n");
    pollCatalog();
    require(catalogHints == 1, "busy->busy chunk emitted spurious catalog hint: " + catalogHints);

    // 3. Before 1.5s quiet threshold -> stays "busy".
    fakeNow = runtime.lastOutputAt + 1.0;
    manager.poll();
    require(currentRecord().activity == "busy", "terminal became idle too early at 1.0s");

    // 4. At exact >= 1.5s quiet boundary -> transitions back to "idle" (matches nextRenotifyIn() == 0.0).
    fakeNow = runtime.lastOutputAt + 1.5;
    require(manager.nextRenotifyIn(fakeNow) == 0.0, "nextRenotifyIn should be 0.0 at exact 1.5s boundary");
    manager.poll();
    require(currentRecord().activity == "idle", "terminal did not become idle at exact 1.5s quiet: " + currentRecord().activity);
    pollCatalog();
    require(catalogHints == 2, "busy->idle should emit catalog hint, got " + catalogHints);

    // 5. OSC 0 title with BEL -> "busy", NOT "attention".
    sendOutput("\x1b]0;shell title\x07");
    require(currentRecord().activity == "busy", "OSC 0 BEL should be busy, not " + currentRecord().activity);

    // 6. Standalone BEL -> "attention".
    sendOutput("prompt\x07");
    require(currentRecord().activity == "attention", "standalone BEL did not mark attention: " + currentRecord().activity);
    // Normal prompt redraw output while in "attention" keeps "attention" until INPUT.
    sendOutput(" > ");
    require(currentRecord().activity == "attention", "redraw cleared attention before INPUT");

    // 7. INPUT clears "attention" -> "idle" and returns updated TerminalInfo.
    // Send empty bytes so the live shell doesn't asynchronously echo output into step 8/9.
    var inputReply:Null<TerminalInfo> = null;
    RpcCalls.call(client, WorkspaceTerminalProtocol.INPUT, {
      workspace: "w", instance: "act", id: "t-act", sequence: 1, data: Bytes.alloc(0)
    }, 5000, function(v) inputReply = v, function(e) throw "INPUT failed: " + e.code());
    var inputUntil = Sys.time() + 5.0;
    while (inputReply == null && Sys.time() < inputUntil) {
      client.poll();
      server.poll();
      client.poll();
      Sys.sleep(0.005);
    }
    var reply = inputReply;
    if (reply == null) throw "INPUT reply missing";
    require(reply.activity == "idle", "INPUT did not clear attention in TerminalInfo: " + reply.activity);
    require(runtime.activity == "idle", "INPUT did not clear attention on runtime: " + runtime.activity);

    // 8. OSC 9 notification -> "attention".
    sendOutput("\x1b]9;Waiting for approval\x07");
    require(currentRecord().activity == "attention", "OSC 9 did not mark attention");

    // 9. Hook-driven activity.log overrides (working / waiting / idle).
    var rec = manager.catalog.get("t-act");
    rec.agentProvider = "claude";
    var identityDir = AgentTerminalIdentity.folder(manager.hosts.stateDirectory, "t-act");
    require(identityDir != null, "identity dir missing");
    var parentDir = haxe.io.Path.directory(identityDir);
    if (!sys.FileSystem.exists(parentDir)) sys.FileSystem.createDirectory(parentDir);
    if (!sys.FileSystem.exists(identityDir)) sys.FileSystem.createDirectory(identityDir);
    var actLog = identityDir + "/activity.log";
    sys.io.File.saveContent(actLog, "working\n");
    runtime.nextHookCheckAt = 0.0;
    fakeNow += 0.5;
    manager.poll();
    require(runtime.activity == "busy" && runtime.hookState == "working", "hook working did not set busy");
    // While hook reports "working", silent model thinking >1.5s stays "busy".
    fakeNow += 3.0;
    manager.poll();
    require(runtime.activity == "busy", "hook working should hold busy while thinking silently");
    sys.io.File.appendContent(actLog, "waiting\n");
    runtime.nextHookCheckAt = 0.0;
    fakeNow += 0.5;
    manager.poll();
    require(runtime.activity == "attention", "hook waiting did not set attention");
    sys.io.File.appendContent(actLog, "idle\n");
    runtime.nextHookCheckAt = 0.0;
    fakeNow += 0.5;
    manager.poll();
    require(runtime.activity == "idle", "hook idle did not set idle");

    // 10. Real TERMINATE transitions state to "exited" and clears activity to null.
    var termDone = false;
    RpcCalls.call(client, WorkspaceTerminalProtocol.TERMINATE, {
      workspace: "w", instance: "act", id: "t-act"
    }, 5000, function(_) termDone = true, function(e) throw "TERMINATE failed: " + e.code());
    var exitUntil = Sys.time() + 10.0;
    while ((!termDone || currentRecord().state == "running") && Sys.time() < exitUntil) {
      step();
      Sys.sleep(0.01);
    }
    require(termDone, "TERMINATE timed out");
    require(currentRecord().state == "exited", "terminal did not exit after TERMINATE: " + currentRecord().state);
    require(runtime.activity == null, "exited did not clear runtime activity");
    require(currentRecord().activity == null, "exited record should have null activity: " + currentRecord().activity);

    catClient.close();
    catServer.close();
    client.close();
    server.close();
    if (liveBackend != null) try liveBackend.kill() catch (_:Dynamic) {}
    manager.dispose();
  }

  public static function run(root:String):Void {
    scannerContract();
    wireContract();
    antigravityHookIsolationContract(root);
    managerHysteresisContract(root);
    Sys.println("PASS: terminal activity scanner, wire tags, antigravity hook isolation, hysteresis (busy/idle/attention/input/exited), and agent hook activity");
  }
}
