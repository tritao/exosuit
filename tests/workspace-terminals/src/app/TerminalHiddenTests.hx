package app;

import haxe.io.Bytes;
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import terminalkit.Emulator;
import terminalsession.TerminalSession;
import testing.TestEndpoint;
import workspace.client.RpcTerminalBackend;
import workspace.runtime.WorkspaceTerminalManager;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;

/** One client program (the desktop or the phone) with one view of the terminal, as its shell opens it. */
private class Viewer {
  public final backend:RpcTerminalBackend;
  final session:TerminalSession;
  final endpoint:TestEndpoint;
  final manager:WorkspaceTerminalManager;
  final scope:String;
  var server:Null<RpcConnection> = null;

  public function new(manager:WorkspaceTerminalManager, root:String, scope:String, create:Bool) {
    this.manager = manager;
    this.scope = scope;
    endpoint = new TestEndpoint();
    endpoint.root = root;
    endpoint.generation = "instance";
    connect();
    backend = new RpcTerminalBackend(function() return endpoint, "hidden", root, create, null, null, true);
    session = new TerminalSession(backend, Emulator.open(80, 24), false);
  }
  /** A new connection to the service, as after a service restart or a network change. */
  public function connect():Void {
    disconnect();
    var pair = MemoryTransport.pair(1024 * 1024, 64), clock = function() return Sys.time() * 1000;
    var bound = new RpcConnection(pair.server, new ClockTimeSource(clock));
    server = bound;
    endpoint.connection = new RpcConnection(pair.client, new ClockTimeSource(clock));
    manager.bind(bound, [WorkspaceTerminalProtocol.READ, WorkspaceTerminalProtocol.CONTROL], scope);
  }
  /** The link is gone and no new one is there yet, as while a phone changes networks. */
  public function dropLink():Void {
    disconnect();
    endpoint.connection = null;
  }
  public function disconnect():Void {
    if (endpoint.connection != null) endpoint.connection.close();
    if (server != null) server.close();
  }
  public function step():Void {
    var bound = server;
    if (bound != null) bound.poll();
    if (endpoint.connection != null) endpoint.connection.poll();
    session.pollEvents();
  }
  /** The view's own turn only: what it asks the service for stays unanswered. */
  public function pollView():Void session.pollEvents();
  public function shows(text:String):Bool {
    var screen = session.emulator;
    screen.snapshot();
    return [for (row in 0...screen.rows()) screen.rowText(row)].join("").indexOf(text) >= 0;
  }
  public function close():Void { backend.close(); disconnect(); }
}

/** A phone keeps the terminals it left open. Hidden, they must not hold control or take it from who sees the terminal. */
class TerminalHiddenTests {
  static function require(value:Bool, message:String):Void if (!value) throw message;

  public static function run(root:String):Void {
    var manager = TestTerminals.manager("workspace", "instance", root, 65536);
    var viewers:Array<Viewer> = [];
    function step():Void { manager.poll(); for (viewer in viewers) viewer.step(); }
    function until(check:Void->Bool, message:String):Void {
      var deadline = Sys.time() + 8;
      while (!check()) { if (Sys.time() > deadline) throw message; step(); Sys.sleep(0.002); }
    }
    function pump(seconds:Float):Void {
      var end = Sys.time() + seconds;
      while (Sys.time() < end) { step(); Sys.sleep(0.002); }
    }
    var phone = new Viewer(manager, root, "remote", true);
    viewers.push(phone);
    until(phone.backend.isController, "The phone did not control the terminal it opened");
    var desktop = new Viewer(manager, root, "local", false);
    viewers.push(desktop);
    until(desktop.backend.isSynchronized, "The desktop did not attach");
    require(!desktop.backend.isController(), "The desktop took control from the phone's shown view");

    // The phone goes back to a list: its pane stays open, and the desktop gets the terminal without Take control.
    phone.backend.write(Bytes.ofString("\r"));
    phone.backend.setShown(false);
    until(desktop.backend.isController, "A terminal the phone left stayed locked on the desktop");
    require(!phone.backend.isController(), "The hidden view kept control");

    // The freed lease of a desktop that went away, and the phone's own reconnect, leave the hidden view an observer.
    desktop.disconnect();
    pump(0.3);
    require(!phone.backend.isController(), "The hidden view took a lease that fell free");
    phone.connect();
    until(function() return !phone.backend.isAttached(), "The phone did not notice its new connection");
    until(phone.backend.isSynchronized, "The hidden view did not attach again");
    pump(0.2);
    require(!phone.backend.isController(), "The hidden view took control by reconnecting");
    desktop.connect();
    until(function() return !desktop.backend.isAttached(), "The desktop did not notice its new connection");
    until(desktop.backend.isController, "The desktop came back read-only to a terminal nobody sees");

    // Shown again: no silent takeover, but a free lease is claimed.
    phone.backend.setShown(true);
    pump(0.2);
    require(desktop.backend.isController() && !phone.backend.isController(), "Showing the view again took control from the desktop");
    desktop.disconnect();
    until(phone.backend.isController, "The shown view did not claim the free lease");

    // Typed while the link was down, then left: the input is delivered first, and control goes back after it.
    phone.dropLink();
    until(function() return !phone.backend.isAttached(), "The phone did not notice its lost link");
    phone.backend.write(TestShell.joined("TYPED_", "OFFLINE"));
    phone.backend.setShown(false);
    phone.connect();
    until(function() return phone.shows("TYPED_OFFLINE"), "Input typed before the view was hidden was dropped");
    desktop.connect();
    until(desktop.backend.isController, "The hidden view kept control after delivering its input");
    desktop.disconnect();

    // Shown again and typed into while the hidden view's attach is still unanswered.
    phone.dropLink();
    until(function() return !phone.backend.isAttached(), "The hidden phone did not notice its lost link");
    phone.connect();
    phone.pollView();
    phone.backend.setShown(true);
    phone.backend.write(TestShell.joined("TYPED_", "ATTACHING"));
    until(function() return phone.shows("TYPED_ATTACHING"), "Input typed while the view attached was dropped");

    // Left and shown again at once: what is typed before the release is answered follows the new claim.
    phone.backend.setShown(false);
    phone.backend.setShown(true);
    phone.backend.write(TestShell.joined("TYPED_", "RETURNED"));
    until(function() return phone.shows("TYPED_RETURNED"), "Input typed while control was given back was dropped");

    // The person's own Release outlives leaving and coming back.
    phone.backend.activateControl();
    until(function() return !phone.backend.isController(), "Release did not give control back");
    phone.backend.setShown(false);
    phone.backend.setShown(true);
    pump(0.2);
    require(!phone.backend.isController(), "Coming back undid the person's Release");

    phone.backend.terminate(true);
    until(function() return manager.activeCount() == 0, "The terminal did not end");
    for (viewer in viewers) viewer.close();
    manager.dispose();
    Sys.println("PASS: a hidden view gives control back, takes none that falls free or by reconnecting, delivers what was typed, and claims only a free lease when shown");
  }
}
