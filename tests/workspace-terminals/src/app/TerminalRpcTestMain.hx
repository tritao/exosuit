package app;

import haxeon.platform.app.Runtime;
import nativekit.ffi.NativeKit;
import platform.Platform;
import process.ProcessManager;
import workspace.client.WorkspaceLink;
import workspace.client.RpcTerminalBackend;
import terminalsession.TerminalSession;
import terminalkit.Emulator;
import haxe.io.Bytes;

class TerminalRpcTestMain {
  static function require(value:Bool, message:String):Void {
    if (!value) throw message;
  }
  static function text(emulator:Emulator):String {
    emulator.snapshot();
    var lines:Array<String> = [];
    for (row in 0...emulator.rows()) lines.push(emulator.rowText(row));
    return lines.join("\n");
  }
  static function marker(emulator:Emulator, prefix:String):String {
    emulator.snapshot();
    for (row in 0...emulator.rows()) {
      var line = emulator.rowText(row), at = line.indexOf(prefix);
      if (at >= 0) return StringTools.trim(line.substring(at + prefix.length));
    }
    return "";
  }
  static function contracts(root:String, runtime:Runtime, processes:ProcessManager):Void {
    TerminalCapabilitiesTests.run();
    TerminalSnapshotTests.run();
    TerminalSnapshotTests.service(root);
    TerminalReplayTests.run();
    TerminalResizeTests.run(root);
    TerminalThemeTests.run(root);
    TerminalAgentTests.run(root);
    TerminalHistoryTests.run(root);
    TerminalServiceTests.run(root);
    TerminalControlTests.run(root);
    TerminalHiddenTests.run(root);
    TerminalCatalogTests.run(root);
    TerminalActivityTests.run(root);
    ServesRootTests.run(root, runtime);
    WorkspaceLinksTests.run(runtime);
    TerminalCloseServiceTests.run(root);
    WorkspaceGroupTests.run(root);
    WorkspaceArchiveTests.run(root);
    WorkspaceFileTests.run(root);
  }
  static function main():Void {
    var args = Sys.args();
    var mode = args[0], root = args[1], launcher = args[2];
    // The tests' hosts run the terminal host program built beside the agent `launcher` names, as the service's do.
    TestTerminals.agentProgram = launcher;

    if (mode == "files-only") {
      var fileRuntime = Runtime.start();
      WorkspaceFileTests.run(root);
      fileRuntime.dispose();
      Sys.println("PASS: workspace file-service contract on the current filesystem");
      return;
    }

    var runtime = Runtime.start(), processes = new ProcessManager();
    TestTerminals.events = runtime.events;
    if (mode == "host-steal") {
      TerminalHostTests.steal(runtime, args[3]);
      processes.shutdown(); runtime.dispose(); return;
    }
    if (mode == "control") {
      try { TerminalControlTests.run(root); TerminalHiddenTests.run(root); } catch (failure:Dynamic) { TestTerminals.endAll(); throw failure; }
      TestTerminals.endAll();
      processes.shutdown(); runtime.dispose(); return;
    }
    if (mode == "flow") {
      try TerminalFlowTests.run(root) catch (failure:Dynamic) { TestTerminals.endAll(); throw failure; }
      TestTerminals.endAll();
      processes.shutdown(); runtime.dispose(); return;
    }
    if (mode == "contracts") {
      try contracts(root, runtime, processes) catch (failure:Dynamic) { TestTerminals.endAll(); throw failure; }
      TestTerminals.endAll();
      processes.shutdown();
      runtime.dispose();
      return;
    }
    var clock = function() return NativeKit.nk_time_seconds() * 1000;
    // The service of the root's test workspace, started the way exohost starts it (or the one already running).
    var direct = new testing.DirectService(launcher);
    var client = new WorkspaceLink(runtime.events, clock, direct.open, direct.forRoot(root));
    if (mode == "history-create" || mode == "history-restore") {
      TerminalHistoryTests.process(client,runtime,root,mode == "history-create");
      client.dispose(); processes.shutdown(); runtime.dispose(); return;
    }
    if (TerminalHostTests.handles(mode)) {
      TerminalHostTests.run(mode, args, runtime, client, clock);
      client.dispose(); processes.shutdown(); runtime.dispose(); return;
    }
    if(mode=="catalog") {
      TerminalCatalogClientTests.run(client,runtime);
      client.dispose();processes.shutdown();runtime.dispose();return;
    }
    var backend = new RpcTerminalBackend(function() return client, "test-terminal", root, mode == "create");
    var session = new TerminalSession(backend, Emulator.open(80, 24), false);
    var step = function() {
      runtime.events.wait(0.005);
      for (_ in 0...128) if (!runtime.events.poll()) break;
      client.poll();
      require(client.error == null, "Workspace failed: " + client.error);
      session.pollEvents();
    };
    var deadline = clock() + 15000;
    while (!backend.isAttached()) {
      require(clock() < deadline, "Terminal attach timed out");
      step();
    }
    require(backend.usesNotifications(), "Daemon did not negotiate event-driven terminal output");
    require(backend.name != null && backend.name != "", "Attachment did not expose the service terminal name");
    if (mode == "create") {
      session.write(TestShell.identify());
      while (marker(session.emulator, "DAEMON_PID:") == "") {
        require(clock() < deadline, "Shell output missing");
        step();
      }
      var pid = marker(session.emulator, "DAEMON_PID:");
      sys.io.File.saveContent(root + "/shell-pid", pid);
      session.write(TestShell.delayed());
      // Pump until queued input has been acknowledged before closing the client process.
      var flushUntil = clock() + 500;
      while (clock() < flushUntil) step();
      Sys.println("PASS: shell created through typed RPC, input delivered, editor process detaches");
    } else {
      while (marker(session.emulator,
        "DETACHED_OUTPUT") == "" && text(session.emulator).indexOf("DETACHED_OUTPUT") < 0) {
        require(clock() < deadline, "Disconnected output was not replayed");
        step();
      }
      var previous = sys.io.File.getContent(root + "/shell-pid");
      require(marker(session.emulator, "DAEMON_PID:") == previous, "Reattach replaced the shell");
      session.resize(96, 32);
      var resizeUntil = clock() + 300;
      while (clock() < resizeUntil) step();
      session.write(TestShell.reattached());
      while (marker(session.emulator, "REATTACHED_alive:") == "") {
        require(clock() < deadline, "Reattached shell did not respond");
        step();
      }
      require(
        marker(session.emulator, "REATTACHED_alive:") == previous,
        "Shell state/PID changed across editor processes"
      );
      while (text(session.emulator).indexOf("32 96") < 0) {
        require(clock() < deadline, "PTY resize not applied");
        step();
      }
      session.write(TestShell.line("exit 7"));
      while (session.status != "exited") {
        require(clock() < deadline, "Terminal exit was not delivered");
        step();
      }
      require(session.exitCode == 7, "Terminal exit code lost");
      Sys.println("PASS: same shell PID/state, detached output replay, resize and exit across editor processes");
    }
    session.close();
    client.dispose();
    processes.shutdown();
    runtime.dispose();

  }
}
