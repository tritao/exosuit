package app;

import haxeon.ui.core.RenderNode;

private class MachineFixture implements workspace.client.MachineRemoteAccess.MachineRemoteView {
 public var current:workspace.client.MachineRemoteAccess.MachineRemoteStatus = {enabled:true, connected:true, origin:"https://relay.example", error:null};
 public var list:workspace.client.MachineRemoteAccess.MachineRemoteDevices = {pending:[], devices:[], workspaces:[]};
 public var refreshes = 0;
 public var approved:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick> = [];
 public var granted:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick> = [];
 public var revoked:Null<String>;
 public function new() {}
 public function status():Null<workspace.client.MachineRemoteAccess.MachineRemoteStatus> return current;
 public function devices():Null<workspace.client.MachineRemoteAccess.MachineRemoteDevices> return list;
 public function busy():Bool return false;
 public function error():Null<String> return null;
 public function refresh(force:Bool):Void { refreshes++; }
 public var enabledWith:Null<String>;
 public var disables = 0;
 public function enable(origin:String, done:Null<String>->Void):Void { enabledWith = origin; done(null); }
 public function disable(done:Null<String>->Void):Void { disables++; current = {enabled:false, connected:false, origin:null, error:null}; done(null); }
 public function invite(ttlSeconds:Int, done:(Null<workspace.client.MachineRemoteAccess.MachineInvitation>, Null<String>) -> Void):Void {}
 public function approve(deviceId:String, picks:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick>, done:Null<String>->Void):Void { approved = picks; done(null); }
 public function grant(deviceId:String, picks:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick>, done:Null<String>->Void):Void { granted = picks; done(null); }
 public function reject(deviceId:String, done:Null<String>->Void):Void done(null);
 public function revoke(deviceId:String, done:Null<String>->Void):Void { revoked = deviceId; done(null); }
}

@:access(ui.RemoteAccessPanel)
class RemoteAccessPanelTestMain {
 static function require(value:Bool, message:String):Void { if (!value) throw message; }
 static function main():Int {
  try return check() catch (error:Dynamic) { Sys.println("FAIL: " + Std.string(error)); return 1; }
 }
 static function check():Int {
  var fonts = haxeon.ui.FontCollection.create();
  fonts.add(Sys.getCwd() + "/../../haxeon/packages/ui/native/vendor/skribidi/example/data/IBMPlexSans-Regular.ttf");
  var session = haxeon.ui.LayoutSession.create(), context = new haxeon.ui.core.UiContext(session, fonts, ui.ExosuitPalette.theme(false));
  // Machine-level remote access: a device is granted workspaces, none by default.
  var machineFixture = new MachineFixture(), machinePanel = new ui.RemoteAccessPanel(machineFixture, function() {}, function(_) return false);
  machineFixture.list = {pending:[{deviceId:"phone", authenticationCode:"555 666", expiresInSeconds:90}],
   devices:[{deviceId:"tablet", connected:false, revoked:false, workspaces:[{workspace:"wa", grants:[], preset:"read"}]}],
   workspaces:[{id:"wa", name:"Alpha"}, {id:"wb", name:"Beta"}]};
  function machineLabels():String {
   var root:RenderNode = null;
   for (_ in 0...3) root = context.submit(machinePanel, new haxeon.ui.LayoutFrame(280, 700));
   var values:Array<String> = [];
   root.walk(function(node) { if (node.semantics != null && node.semantics.label != null) values.push(node.semantics.label); });
   return values.join("
");
  }
  var machineView = machineLabels();
  require(machineFixture.refreshes > 0, "The panel must ask the machine for its devices");
  require(machineView.indexOf("Remote access ready") >= 0 && machineView.indexOf("Workspaces this device may use") >= 0
   && machineView.indexOf("Access to Alpha") >= 0 && machineView.indexOf("Access to Beta") >= 0, "A pending device must list the machine workspaces to pick from");
  require(machineView.indexOf("Read project files") < 0, "Machine pairing picks workspaces and presets, not individual grants");
  require(machinePanel.pickList("phone", machineFixture.list.workspaces).length == 0, "A new device must get no workspace until one is picked");
  machinePanel.picksOf("phone", machineFixture.list.workspaces).set("wa", "read");
  var picked = machinePanel.pickList("phone", machineFixture.list.workspaces);
  require(picked.length == 1 && picked[0].workspace == "wa" && picked[0].preset == "read", "Picking Alpha must grant Alpha only");
  machineFixture.approve("phone", picked, function(_) {});
  require(machineFixture.approved.length == 1, "Approve must send the picks");
  require(machineView.indexOf("Alpha (read only)") >= 0 && machineView.indexOf("Edit workspaces") >= 0,
   "A paired device must list its workspaces and offer editing");
  machinePanel.editing.set("tablet", true);
  machinePanel.picksOf("tablet", machineFixture.list.workspaces).set("wb", "edit");
  var edited = machinePanel.pickList("tablet", machineFixture.list.workspaces);
  require(edited.length == 2 && edited[0].preset == "read" && edited[1].workspace == "wb" && edited[1].preset == "edit", "Editing must keep Alpha and add Beta");
  require(machineLabels().indexOf("Save workspaces") >= 0, "Editing must offer saving the workspaces");
  machineFixture.current = {enabled:false, connected:false, origin:null, error:null};
  require(machineLabels().indexOf("Enable remote access") >= 0, "A machine without a relay must offer enabling it");
  // The relay URL is a setting: shown from it, typed over it, saved when used, and switchable.
  machineFixture.list = {pending:[], devices:[], workspaces:[]};
  var saved = "";
  machineFixture.current = {enabled:false, connected:false, origin:null, error:null};
  var relayPanel = new ui.RemoteAccessPanel(machineFixture, function() {}, function(_) return false);
  relayPanel.relayUrlSetting = function() return saved;
  var savedValues:Array<String> = [];
  relayPanel.saveRelayUrl = function(origin) { savedValues.push(origin); saved = origin; };
  function relayText():String {
   var root:RenderNode = null;
   for (_ in 0...3) root = context.submit(relayPanel, new haxeon.ui.LayoutFrame(280, 700));
   var shown = "";
   root.walk(function(node) { if (node.styleKey == "remote-relay-origin") shown = node.layout.text; });
   return shown;
  }
  function press(label:String):Void {
   var root:RenderNode = null;
   for (_ in 0...3) root = context.submit(relayPanel, new haxeon.ui.LayoutFrame(280, 700));
   var target:Null<RenderNode> = null;
   root.walk(function(node) { if (target == null && node.semantics != null && node.semantics.label == label) target = node; });
   require(target != null, "No button labelled " + label);
   // The context's own dispatcher holds the tree just submitted (EventDispatcher's constructor is internal to haxeon-ui).
   var hit = target; if (hit != null) context.events.targetEvent(haxeon.ui.core.UiEvent.UiEventKind.Activate, hit.id);
  }
  relayText();
  require(relayPanel.relayOrigin == config.RelayUrl.DEFAULT, "An empty setting shows the default relay");
  saved = "https://mine.example.workers.dev";
  relayText();
  require(relayPanel.relayOrigin == "https://mine.example.workers.dev", "A saved relay URL fills the field");
  relayPanel.relayOrigin = "ftp://nope"; relayPanel.relayEdited = true;
  press("Enable remote access");
  require(machineFixture.enabledWith == null && savedValues.length == 0 && relayPanel.actionError != null, "A bad relay URL is refused before anything is sent or saved");
  relayPanel.relayOrigin = "https://other.example.workers.dev/"; relayPanel.relayEdited = true;
  press("Enable remote access");
  require(machineFixture.enabledWith == "https://other.example.workers.dev" && savedValues.join(",") == "https://other.example.workers.dev",
   "Enabling sends the normalized relay and saves it");
  machineFixture.current = {enabled:true, connected:true, origin:"https://other.example.workers.dev", error:null};
  press("Use a different relay");
  require(machineFixture.disables == 0, "Switching relay needs a confirmation");
  press("Disconnect from this relay");
  require(machineFixture.disables == 1, "Confirming disconnects the machine from its relay");
  relayText();
  require(relayPanel.relayOrigin == "https://other.example.workers.dev", "After disconnecting, the field offers the saved relay again");
  context.dispose(); session.dispose(); fonts.dispose();
  Sys.println("PASS: remote access setup, the relay URL setting, approval and machine workspace grants");
  return 0;
 }
}
