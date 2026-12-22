package app;

import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.semantics.Semantics.AccessibilityRole;

private class MachineFixture implements workspace.client.MachineRemoteAccess.MachineRemoteView {
	public var current:workspace.client.MachineRemoteAccess.MachineRemoteStatus = {enabled: true, connected: true, origin: "https://relay.example", error: null};
	public var list:workspace.client.MachineRemoteAccess.MachineRemoteDevices = {pending: [], devices: [], workspaces: []};
	public var refreshes = 0;
	public var invites = 0;
	public var nextInvitation:Null<workspace.client.MachineRemoteAccess.MachineInvitation>;
	public var approvedDevice:Null<String>;
	public var approved:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick> = [];
	public var rejectedDevice:Null<String>;
	public var grantedDevice:Null<String>;
	public var granted:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick> = [];
	public var revoked:Null<String>;
	public var enabledWith:Null<String>;
	public var disables = 0;

	public function new() {}

	public function status():Null<workspace.client.MachineRemoteAccess.MachineRemoteStatus> return current;
	public function devices():Null<workspace.client.MachineRemoteAccess.MachineRemoteDevices> return list;
	public function busy():Bool return false;
	public function error():Null<String> return null;
	public function refresh(force:Bool):Void { refreshes++; }

	public function enable(origin:String, done:Null<String>->Void):Void {
		enabledWith = origin;
		done(null);
	}

	public function disable(done:Null<String>->Void):Void {
		disables++;
		current = {enabled: false, connected: false, origin: null, error: null};
		done(null);
	}

	public function invite(ttlSeconds:Int, done:(Null<workspace.client.MachineRemoteAccess.MachineInvitation>, Null<String>) -> Void):Void {
		invites++;
		done(nextInvitation, nextInvitation == null ? "no_invitation" : null);
	}

	public function approve(deviceId:String, picks:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick>, done:Null<String>->Void):Void {
		approvedDevice = deviceId;
		approved = picks;
		done(null);
	}

	public function grant(deviceId:String, picks:Array<workspace.client.MachineRemoteAccess.MachineWorkspacePick>, done:Null<String>->Void):Void {
		grantedDevice = deviceId;
		granted = picks;
		done(null);
	}

	public function reject(deviceId:String, done:Null<String>->Void):Void {
		rejectedDevice = deviceId;
		done(null);
	}

	public function revoke(deviceId:String, done:Null<String>->Void):Void {
		revoked = deviceId;
		done(null);
	}
}

@:access(ui.RemoteAccessPanel)
class RemoteAccessPanelTestMain {
	static function require(value:Bool, message:String):Void {
		if (!value) throw message;
	}

	static function main():Int {
		try return check() catch (error:Dynamic) {
			Sys.println("FAIL: " + Std.string(error));
			return 1;
		}
	}

	static function find(root:RenderNode, label:String, ?role:AccessibilityRole):Null<RenderNode> {
		var target:Null<RenderNode> = null;
		root.walk(function(node) {
			if (target == null && node.semantics != null && node.semantics.label == label
				&& (role == null || node.semantics.role == role))
				target = node;
		});
		return target;
	}

	static function click(context:haxeon.ui.core.UiContext, target:Null<RenderNode>, description:String):Void {
		require(target != null, "No control labelled " + description);
		var hit = target;
		if (hit != null) require(context.events.targetEvent(UiEventKind.Activate, hit.id), "Could not activate " + description);
	}

	static function check():Int {
		var fonts = haxeon.ui.FontCollection.create();
		fonts.add(testing.TestFonts.sans());
		var session = haxeon.ui.LayoutSession.create(), context = new haxeon.ui.core.UiContext(session, fonts, ui.ExosuitPalette.theme(false));
		context.diagnose(haxeon.ui.core.UiDiagnostics.parse(Sys.getEnv));

		function submit(panel:ui.RemoteAccessPanel):RenderNode {
			var root:RenderNode = null;
			for (_ in 0...3) root = context.submit(panel, new haxeon.ui.LayoutFrame(280, 1200));
			return root;
		}
		function labels(panel:ui.RemoteAccessPanel):String {
			var root = submit(panel);
			var values:Array<String> = [];
			root.walk(function(node) {
				if (node.semantics != null && node.semantics.label != null) values.push(node.semantics.label);
			});
			return values.join("\n");
		}
		function clickLabel(panel:ui.RemoteAccessPanel, label:String, ?role:AccessibilityRole):Void {
			click(context, find(submit(panel), label, role), label);
		}
		function pickOption(panel:ui.RemoteAccessPanel, selectLabel:String, optionLabel:String):Void {
			clickLabel(panel, selectLabel, AccessibilityRole.ComboBox);
			clickLabel(panel, optionLabel, AccessibilityRole.ListItem);
		}

		// Machine-level remote access: a device is granted workspaces through the real UI controls.
		var copiedUrl:Null<String> = null;
		var machineFixture = new MachineFixture();
		var machinePanel = new ui.RemoteAccessPanel(machineFixture, function() {}, function(value) {
			copiedUrl = value;
			return true;
		});
		machineFixture.list = {
			pending: [{deviceId: "phone", authenticationCode: "555 666", expiresInSeconds: 90}],
			devices: [{deviceId: "tablet", connected: false, revoked: false, workspaces: [{workspace: "wa", grants: [], preset: "read"}]}],
			workspaces: [{id: "wa", name: "Alpha"}, {id: "wb", name: "Beta"}]
		};

		var machineView = labels(machinePanel);
		require(machineFixture.refreshes > 0, "The panel must ask the machine for its devices");
		require(machineView.indexOf("Remote access ready") >= 0 && machineView.indexOf("Workspaces this device may use") >= 0
			&& machineView.indexOf("Access to Alpha") >= 0 && machineView.indexOf("Access to Beta") >= 0,
			"A pending device must list the machine workspaces to pick from");
		require(machineView.indexOf("Read project files") < 0, "Machine pairing picks workspaces and presets, not individual grants");
		require(machinePanel.pickList("phone", machineFixture.list.workspaces).length == 0,
			"A new device must get no workspace until one is picked");

		// Approve stays disabled until the user checks "I checked both codes".
		var unconfirmedApprove = find(submit(machinePanel), "Approve", AccessibilityRole.Button);
		require(unconfirmedApprove != null && !unconfirmedApprove.enabled, "Approve must stay disabled until code confirmation is checked");
		click(context, unconfirmedApprove, "Approve");
		require(machineFixture.approvedDevice == null && machineFixture.approved.length == 0,
			"Clicking disabled Approve before confirming codes must not approve");

		// Check the confirmation checkbox, choose Read only for Alpha through the Select widget, and click Approve.
		clickLabel(machinePanel, "I checked both codes", AccessibilityRole.Checkbox);
		pickOption(machinePanel, "Access to Alpha", "Read only");
		clickLabel(machinePanel, "Approve", AccessibilityRole.Button);
		require(machineFixture.approvedDevice == "phone" && machineFixture.approved.length == 1
			&& machineFixture.approved[0].workspace == "wa" && machineFixture.approved[0].preset == "read",
			"Clicking Approve must send only the picked workspace and preset");

		// Clicking Reject must invoke reject() for the pending device.
		clickLabel(machinePanel, "Reject", AccessibilityRole.Button);
		require(machineFixture.rejectedDevice == "phone", "Clicking Reject must reject the pending device");

		// With no pending requests, Create pairing invitation and Copy one-time pairing URL work via real clicks.
		machineFixture.list.pending = [];
		var socketUrl = "wss://relay.example/v1/machines/0123456789abcdef0123456789abcdef/pair/fedcba9876543210fedcba9876543210?secret=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
		var expectedInvitationUrl = socketUrl + "#mk=00112233445566778899aabbccddeeff";
		machineFixture.nextInvitation = {
			pairingSocketUrl: socketUrl,
			invitationUrl: expectedInvitationUrl,
			deviceId: "fedcba9876543210fedcba9876543210",
			expiresInSeconds: 300
		};
		clickLabel(machinePanel, "Create pairing invitation", AccessibilityRole.Button);
		require(machineFixture.invites == 1, "Clicking Create pairing invitation must request an invitation");
		clickLabel(machinePanel, "Copy one-time pairing URL", AccessibilityRole.Button);
		require(copiedUrl == expectedInvitationUrl,
			"Clicking Copy one-time pairing URL must copy the invitation URL");

		// Paired device: Edit workspaces -> pick Beta (Edit files) -> Save workspaces -> Revoke via real UI clicks.
		require(machineView.indexOf("Alpha (read only)") >= 0 && machineView.indexOf("Edit workspaces") >= 0,
			"A paired device must list its workspaces and offer editing");
		clickLabel(machinePanel, "Edit workspaces", AccessibilityRole.Button);
		require(labels(machinePanel).indexOf("Save workspaces") >= 0, "Clicking Edit workspaces must offer saving the workspaces");
		pickOption(machinePanel, "Access to Beta", "Edit files");
		clickLabel(machinePanel, "Save workspaces", AccessibilityRole.Button);
		require(machineFixture.grantedDevice == "tablet" && machineFixture.granted.length == 2
			&& machineFixture.granted[0].workspace == "wa" && machineFixture.granted[0].preset == "read"
			&& machineFixture.granted[1].workspace == "wb" && machineFixture.granted[1].preset == "edit",
			"Clicking Save workspaces must keep Alpha (read) and grant Beta (edit)");
		require(find(submit(machinePanel), "Edit workspaces", AccessibilityRole.Button) != null,
			"Saving workspaces must exit edit mode");

		clickLabel(machinePanel, "Revoke", AccessibilityRole.Button);
		require(machineFixture.revoked == "tablet", "Clicking Revoke must revoke the paired device");

		machineFixture.current = {enabled: false, connected: false, origin: null, error: null};
		require(labels(machinePanel).indexOf("Enable remote access") >= 0, "A machine without a relay must offer enabling it");

		// The relay URL is a setting: shown from it, typed over it, saved when used, and switchable.
		machineFixture.list = {pending: [], devices: [], workspaces: []};
		var saved = "";
		machineFixture.current = {enabled: false, connected: false, origin: null, error: null};
		var relayPanel = new ui.RemoteAccessPanel(machineFixture, function() {}, function(_) return false);
		relayPanel.relayUrlSetting = function() return saved;
		var savedValues:Array<String> = [];
		relayPanel.saveRelayUrl = function(origin) {
			savedValues.push(origin);
			saved = origin;
		};
		function relayText():String {
			var root = submit(relayPanel);
			var shown = "";
			root.walk(function(node) {
				if (node.styleId == "remote-relay-origin") {
					var semantics = node.semantics;
					var value = haxeon.ui.semantics.Semantics.LiveSemantics.readValue(node.liveSemantics, semantics != null ? semantics.value : null);
					if (value != null) shown = value;
					else if (node.text != null) shown = node.text;
				}
			});
			return shown;
		}
		require(relayText() == config.RelayUrl.DEFAULT && relayPanel.relayOrigin == config.RelayUrl.DEFAULT,
			"An empty setting shows the default relay");
		saved = "https://mine.example.workers.dev";
		require(relayText() == "https://mine.example.workers.dev" && relayPanel.relayOrigin == "https://mine.example.workers.dev",
			"A saved relay URL fills the field");
		relayPanel.relayOrigin = "ftp://nope";
		relayPanel.relayEdited = true;
		clickLabel(relayPanel, "Enable remote access", AccessibilityRole.Button);
		require(machineFixture.enabledWith == null && savedValues.length == 0 && relayPanel.actionError != null,
			"A bad relay URL is refused before anything is sent or saved");
		relayPanel.relayOrigin = "https://other.example.workers.dev/";
		relayPanel.relayEdited = true;
		clickLabel(relayPanel, "Enable remote access", AccessibilityRole.Button);
		require(machineFixture.enabledWith == "https://other.example.workers.dev" && savedValues.join(",") == "https://other.example.workers.dev",
			"Enabling sends the normalized relay and saves it");
		machineFixture.current = {enabled: true, connected: true, origin: "https://other.example.workers.dev", error: null};
		clickLabel(relayPanel, "Use a different relay", AccessibilityRole.Button);
		require(machineFixture.disables == 0, "Switching relay needs a confirmation");
		clickLabel(relayPanel, "Disconnect from this relay", AccessibilityRole.Button);
		require(machineFixture.disables == 1, "Confirming disconnects the machine from its relay");
		require(relayText() == "https://other.example.workers.dev" && relayPanel.relayOrigin == "https://other.example.workers.dev",
			"After disconnecting, the field offers the saved relay again");

		context.dispose();
		session.dispose();
		fonts.dispose();
		Sys.println("PASS: remote access setup, relay URL setting, invitation copy, approval, workspace grants and revocation via UI controls");
		return 0;
	}
}
