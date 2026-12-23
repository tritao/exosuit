package ui;

import workspace.client.RemoteMachine;
import workspace.client.RemoteMachines;
import haxeon.ui.GridTemplate;
import haxeon.ui.GridTemplate.GridTrack;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Length;
import haxeon.ui.LengthUnit;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Grid;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import workspace.client.WorkspaceCatalogMirror;
import workspace.service.MachineDirectoryProtocol;
import workspace.service.MachineDirectoryProtocol.MachineWorkspaceEntry;

/**
	A device's Remote view (the phone's, the browser's; ADR 0005 section 4): the machines this device is paired with and whether they are
	online, each machine's granted workspaces (the owner grants them on the machine; they appear here without pairing
	again), and each workspace's groups and sessions from its catalog. Tapping a workspace opens it as the attached
	workspace. Pairing another machine (URL, the code to compare) is below the list.
**/
class RemoteMachinesPanel implements View {
	/** Rows of groups and sessions shown per workspace before "and N more". */
	static inline final CATALOG_ROWS = 40;

	final remote:RemoteMachines;
	final requestFrame:Void->Void;
	var pairingUrl = "";

	public function new(remote:RemoteMachines, requestFrame:Void->Void) {
		this.remote = remote;
		this.requestFrame = requestFrame;
	}

	/** Puts a link into the pairing field (a shared invitation); the person still presses Pair. */
	public function prefill(url:String):Void {
		pairingUrl = url;
		requestFrame();
	}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var rows:Array<Keyed> = [new Keyed("heading", new Text(remote.machines.length == 0 ? "Remote machines" : "Remote machines (" + remote.machines.length + ")"))];
		for (machine in remote.machines) machineRows(rows, machine, context);
		if (remote.authenticationCode != null) {
			rows.push(new Keyed("code-instruction", new Text("Compare this code with the machine, then confirm.")));
			rows.push(new Keyed("code", new Text(remote.authenticationCode, null, tokens.textPrimary, new TextStyleOverride(fontSize: Length.rem(1.75), wrap: TextWrap.None))));
			rows.push(new Keyed("key-check", remote.machineKeyVerified ? new Text("The machine's key matches the invitation.", null, tokens.textSecondary)
				: new Text("This invitation carries no machine key (it comes from an older desktop), so comparing the code is the only check.",
					null, tokens.textSecondary)));
			if (remote.machineKeyChanged)
				rows.push(new Keyed("key-changed", new Text("Warning: this phone is already paired with a machine of this id, and this one has a "
					+ "different key. Continue only if you reset or reinstalled that machine and created this invitation yourself. "
					+ "Confirming replaces the old pairing.", null, tokens.danger)));
			if (!remote.codeConfirmed) {
				var confirm = new Button(remote.machineKeyChanged ? "The code matches: replace the old pairing" : "The code matches", null,
					remote.confirmCode, enabled: true, variant: ButtonVariant.Primary, styleId: "phone-pairing-confirm");
				rows.push(new Keyed("confirm", confirm));
			}
		} else if (!remote.pairing) {
			var address = new TextField(pairingUrl, function(value) {
				pairingUrl = value;
				requestFrame();
			}, TextFieldStyles.singleLine(LayoutAxis.grow()), label:"One-time pairing URL", placeholder:"wss://…/v1/machines/…/pair/…?secret=…", ellipsizeWhenUnfocused:true, styleId:"phone-pairing-url");
			rows.push(new Keyed("url-label", new Text(remote.machines.length == 0 ? "Pair this device with a machine" : "Pair another machine", null, tokens.textSecondary)));
			// The field has no paste menu on a phone; this reads the host clipboard the way the terminal's Paste key does.
			var paste = new Button("Paste", null, function() {
				try context.clipboard.readText(function(answer) {
					// A read that failed or was cancelled leaves the field as it was.
					var text = switch answer {
						case Ok(value): value;
						case Err(_): return;
					};
					var trimmed = StringTools.trim(text == null ? "" : text);
					if (trimmed.length > 0) pairingUrl = trimmed;
					requestFrame();
				}) catch (_:Dynamic) {}
			}, styleId: "phone-pairing-paste");
			var addressRowStyle = new LayoutStyle {
				width = LayoutAxis.stretch(),
				columnGap = context.rem(0.5),
				childAlignY = LayoutAlignmentY.Center,
			};
			var addressTemplate = GridTemplate.of([GridTrack.fraction(1.0), GridTrack.fit()], unit: LengthUnit.Rem);
			rows.push(new Keyed("url", new Grid([new Keyed("field", address), new Keyed("paste", paste)], addressTemplate, addressRowStyle, styleId: "phone-pairing-url-row")));
			var pair = new Button("Pair", null, function() {
				if (remote.beginPairing(pairingUrl)) pairingUrl = "";
				requestFrame();
			}, enabled: pairingUrl.length > 0, variant: ButtonVariant.Primary, styleId: "phone-pairing-start");
			rows.push(new Keyed("pair", pair));
		}
		if (remote.pairing)
			rows.push(new Keyed("cancel", new Button("Cancel pairing", null, function() {
				remote.cancelPairing();
				requestFrame();
			}, styleId: "phone-pairing-cancel")));
		if (remote.status != "") rows.push(new Keyed("status", new Text(remote.status, null, tokens.textSecondary)));
		if (remote.error != null) rows.push(new Keyed("error", new Text(remote.error, null, tokens.danger)));
		var contentStyle = new LayoutStyle();
		contentStyle.width = LayoutAxis.stretch();
		contentStyle.childGap = context.rem(10.0 / 16.0);
		contentStyle.padding = new Insets(context.rem(0.75), context.rem(0.5), context.rem(0.75), context.rem(0.5));
		var viewportStyle = new LayoutStyle();
		viewportStyle.width = LayoutAxis.stretch();
		viewportStyle.height = LayoutAxis.grow();
		return new ScrollView(new Column(rows, contentStyle, styleId: "phone-remote-content"), viewportStyle, styleId: "phone-remote-scroll").build(context);
	}

	function machineRows(rows:Array<Keyed>, machine:RemoteMachine, context:BuildContext):Void {
		var tokens = context.theme.tokens;
		var key = machine.device.machineId + ":" + machine.device.deviceId;
		var refusal = machine.refusal();
		var online = machine.online();
		var state = refusal != null ? "needs attention" : online ? "online" : "offline";
		rows.push(new Keyed("machine:" + key, new Text((online ? "● " : "○ ") + machine.name() + " · " + state, null, online ? tokens.textPrimary : tokens.textSecondary)));
		if (refusal != null) rows.push(new Keyed("refusal:" + key, new Text(refusal, null, tokens.danger)));
		else if (!online) {
			var why = machine.machine.error;
			rows.push(new Keyed("offline:" + key, new Text(why == null ? "Connecting to the machine…" : "Cannot reach the machine (" + why + "). Retrying.", null, tokens.textSecondary)));
		}
		var directory = machine.machine.directory;
		if (directory != null) {
			if (directory.workspaces.length == 0)
				rows.push(new Keyed("none:" + key, new Text("Waiting for the owner to grant workspaces.", null, tokens.textSecondary)));
			for (entry in directory.workspaces) workspaceRows(rows, machine, entry, key);
		}
		rows.push(new Keyed("forget:" + key, new Button("Forget " + machine.name(), null, function() {
			remote.forget(machine.device.machineId, machine.device.deviceId);
			requestFrame();
		}, styleId: "phone-forget-" + machine.device.deviceId.substr(0, 8))));
	}

	function workspaceRows(rows:Array<Keyed>, machine:RemoteMachine, entry:MachineWorkspaceEntry, machineKey:String):Void {
		var key = machineKey + ":" + entry.workspace;
		var isOpen = remote.openMachine == machine && remote.openId == entry.workspace;
		var mirror = remote.mirrorOf(machine, entry.workspace);
		var count = mirror == null ? "" : " · " + mirror.sessionList().length + " sessions";
		var label = entry.name + " · " + (entry.status == MachineDirectoryProtocol.RUNNING ? "running" : "idle") + count + (isOpen ? " · open" : "");
		var button = new Button(label, null, function() {
			remote.openWorkspace(machine, entry.workspace);
			requestFrame();
		}, enabled: true, variant: isOpen ? ButtonVariant.Primary : null, styleId: "phone-workspace-" + entry.workspace.substr(0, 12));
		rows.push(new Keyed("workspace:" + key, button));
		if (mirror == null) return;
		var shown = 0, total = 0;
		var sessions = mirror.sessionList();
		var add = function(id:String, text:String):Void {
			total++;
			if (shown >= CATALOG_ROWS) return;
			shown++;
			rows.push(new Keyed(id, new Text(text)));
		};
		for (group in mirror.groupList()) {
			add("group:" + key + ":" + group.id, "▸ " + group.name);
			for (session in sessions) if (session.group == group.id) add("session:" + key + ":" + session.id, "    • " + session.name + " · " + session.state);
		}
		var groupIds = [for (group in mirror.groupList()) group.id];
		for (session in sessions) if (session.group == "" || groupIds.indexOf(session.group) < 0) add("session:" + key + ":" + session.id, "• " + session.name + " · " + session.state);
		if (total > shown) rows.push(new Keyed("more:" + key, new Text("and " + (total - shown) + " more")));
	}
}
