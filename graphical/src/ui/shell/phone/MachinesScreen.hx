package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentX;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDistribution;
import haxeon.ui.TextStyle.TextAlignment;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.TextField;
import workspace.client.MachinesPanelSource;
import workspace.client.MachinesPanelSource.PairedMachineCard;
import workspace.service.MachineDirectoryProtocol;

/**
	The machines this device is paired with (docs/phone-ui/mockups/Machines.dc.html): a bordered card per machine with its
	workspaces (tap: Sessions scoped to it), overflow menu for machine actions, dead pairings with hollow ring + Forget,
	and a bordered Pair a machine form card.
**/
class MachinesScreen extends PhoneUi implements View {
	final host:PhoneHost;
	final remote:() -> Null<MachinesPanelSource>;
	var pairingOpen = false;
	var pairingUrl = "";
	var lastDevices:Null<MachinesPanelSource> = null;
	var lastPairedKeys:Map<String, Bool> = [];
	var hasPairedSnapshot:Bool = false;
	var pairingWasActive:Bool = false;

	public function new(host:PhoneHost, remote:() -> Null<MachinesPanelSource>) {
		this.host = host;
		this.remote = remote;
	}

	public function openPairing():Void {
		pairingOpen = true;
	}

	/** Syncs pairing completion and deep-link prefill URL outside `body()`; returns true if screen state changed. */
	public function syncDevices():Bool {
		var devices = remote();
		var pairedList:Null<Array<PairedMachineCard>> = devices == null ? null : devices.pairedMachines();
		if (devices == null || pairedList == null) return false;
		var changed = false;
		if (devices != lastDevices) {
			lastDevices = devices;
			lastPairedKeys = [];
			hasPairedSnapshot = false;
			pairingWasActive = false;
		}
		var activeNow = devices.pairingActive();
		var hasNewPairing = false;
		if (hasPairedSnapshot) {
			for (m in pairedList) {
				if (!lastPairedKeys.exists(m.machineId + ":" + m.deviceId)) {
					hasNewPairing = true;
					break;
				}
			}
		}
		// Clear the URL only when a pairing actually succeeds (a new or replaced machine:device pairing appeared),
		// preserving it on failed or cancelled attempts.
		if (pairingWasActive && !activeNow && hasNewPairing && devices.panelError() == null) {
			if (pairingUrl.length > 0 || pairingOpen) changed = true;
			pairingUrl = "";
			pairingOpen = false;
		}
		lastPairedKeys = [for (m in pairedList) (m.machineId + ":" + m.deviceId) => true];
		hasPairedSnapshot = true;
		pairingWasActive = activeNow;

		var prefilled = devices.takePrefillUrl();
		if (prefilled != null && prefilled.length > 0) {
			pairingUrl = prefilled;
			pairingOpen = true;
			changed = true;
		}
		return changed;
	}

	public function build(context:BuildContext):ViewRoot {
		var cards:Array<KeyedView> = [];
		var devices = remote();
		var pairedList:Null<Array<PairedMachineCard>> = devices == null ? null : devices.pairedMachines();
		if (devices == null || pairedList == null) cards.push(PhoneUi.kv("this-machine", thisMachine()));
		else for (machine in pairedList) {
			var key = machine.machineId + ":" + machine.deviceId;
			cards.push(PhoneUi.kv("m:" + key, machine.refusal != null ? deadPairing(devices, machine, key) : machineCard(devices, machine, key)));
		}
		if (devices != null) cards.push(PhoneUi.kv("pair", pairing(devices, context)));
		cards.push(PhoneUi.kv("end", PhoneUi.filler("end", 20)));
		var list = PhoneUi.column("machines-cards", cards, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, 16, 16, 16);
			s.childGap = 12;
			return s;
		});
		var viewport = new LayoutStyle();
		viewport.width = LayoutAxis.stretch();
		viewport.height = LayoutAxis.grow();
		return PhoneChrome.screen("machines-screen", [
			PhoneUi.kv("heading", PhoneChrome.heading("Machines")),
			PhoneUi.kv("rule", PhoneUi.rule("rule")),
			PhoneUi.kv("scroll", new ScrollView("machines-scroll", list, viewport))
		]).build(context);
	}

	static function card(key:String, children:Array<KeyedView>, ?pad:Insets, gap:Float = 0.0):View
		return PhoneUi.borderedColumn(key, children, PhoneUi.CARD_BORDER, 1.0, function(s) {
			s.width = LayoutAxis.stretch();
			s.background = PhoneUi.SURFACE;
			if (pad != null) s.padding = pad;
			if (gap > 0.0) s.childGap = gap;
			s = PhoneUi.radius(s, 14);
			s.clipHorizontal = true;
			s.clipVertical = true;
			return s;
		});

	static function cardHeader(key:String, name:String, online:Bool, ?onMenu:Void->Void):View {
		var parts:Array<KeyedView> = [
			PhoneUi.kv("dot", PhoneUi.dot("dot", online ? PhoneUi.ONLINE : PhoneUi.MUTED, 10.0)),
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(name, 28), 17, PhoneUi.TEXT, true)),
			PhoneUi.kv("state", PhoneUi.badge("state", online ? "Online" : "Offline",
				online ? PhoneUi.ONLINE_TINT : PhoneUi.CHIP,
				online ? PhoneUi.ONLINE_TEXT : PhoneUi.SECONDARY))
		];
		if (onMenu != null) {
			parts.push(PhoneUi.kv("menu", PhoneUi.tappableFit("card-menu",
				PhoneUi.tile("menu-tile", 44, 10, PhoneUi.SURFACE, PhoneUi.moreIcon("more", PhoneUi.SECONDARY)),
				onMenu, "Options for " + name, 10.0)));
		}
		return PhoneUi.row(key, parts, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, onMenu != null ? 8 : 14, onMenu != null ? 6 : 16, onMenu != null ? 8 : 14);
			s.childGap = 10;
			return s;
		});
	}

	function workspaceRow(key:String, name:String, detail:String, onTap:Void->Void):View {
		var line = PhoneUi.row("line", [
			PhoneUi.kv("icon", PhoneUi.icon("icon", IconName.FolderClosed, 19, PhoneUi.SECONDARY)),
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(name, 28), 15.5, PhoneUi.TEXT, true)),
			PhoneUi.kv("detail", PhoneUi.text(detail, 13, PhoneUi.SECONDARY)),
			PhoneUi.kv("chev", PhoneUi.icon("chev", IconName.ChevronRight, 16, PhoneUi.MUTED))
		], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.fit(54);
			s.padding = new Insets(16, 0, 14, 0);
			s.childGap = 12;
			s.background = PhoneUi.SURFACE;
			return s;
		});
		return PhoneUi.column(key, [
			PhoneUi.kv("rule", PhoneUi.rule("rule", PhoneUi.RULE_SOFT)),
			PhoneUi.kv("tap", PhoneUi.tappable("tap", line, onTap, null, name))
		], function(s) {
			s.width = LayoutAxis.stretch();
			return s;
		});
	}

	function countDetail(workspace:String, running:Bool):String {
		var count = host.core().sessionCount(workspace);
		return (running ? "running" : "idle") + (count > 0 ? " · " + count : "");
	}

	function thisMachine():View {
		var core = host.core();
		var rows = [PhoneUi.kv("head", cardHeader("head", core.machineName(), core.machineOnline()))];
		for (workspace in core.workspaces()) {
			var id = workspace.id;
			rows.push(PhoneUi.kv("w:" + id, workspaceRow("w", workspace.name, countDetail(id, core.workspaceRunning(id)), function() {
				host.scopeTo(id);
			})));
		}
		return card("card", rows);
	}

	static function touchButtonStyle(grow:Bool = false, stretch:Bool = false):LayoutStyle {
		var style = new LayoutStyle();
		style.width = stretch ? LayoutAxis.stretch() : grow ? LayoutAxis.grow() : LayoutAxis.fit();
		style.height = LayoutAxis.fixed(44.0);
		style.padding = new Insets(14, 0, 14, 0);
		style = PhoneUi.radius(style, 10.0);
		style.childDistribution = LayoutDistribution.Center;
		return style;
	}

	function machineCard(devices:MachinesPanelSource, machine:PairedMachineCard, key:String):View {
		var online = machine.online;
		var machineId = machine.machineId, deviceId = machine.deviceId;
		var rows:Array<KeyedView> = [
			PhoneUi.kv("head", cardHeader("head", machine.name, online, function() host.machineMenu(devices, machine)))
		];
		if (!online) {
			var why = machine.error;
			var msg = why == null || why == "" ? "Connecting…" : why;
			var retry = new Button("Retry", touchButtonStyle(), function() {
				devices.retryMachine(machineId, deviceId);
				host.refresh();
			}, "retry-" + key);
			var banner = PhoneUi.row("offline-banner", [
				PhoneUi.kv("t", PhoneUi.column("offline-txt", [PhoneUi.kv("m", PhoneUi.wrapText(msg, 13, PhoneUi.SECONDARY))], function(s) {
					s.width = LayoutAxis.grow(0.0);
					s.clipHorizontal = true;
					return s;
				})),
				PhoneUi.kv("retry", retry)
			], function(s) {
				s.width = LayoutAxis.stretch();
				s.padding = new Insets(16, 4, 14, 12);
				s.childGap = 10;
				return s;
			});
			rows.push(PhoneUi.kv("offline", banner));
		}
		var workspaces = machine.workspaces;
		if (workspaces != null) {
			if (workspaces.length == 0) {
				rows.push(PhoneUi.kv("empty-ws", PhoneUi.column("empty-ws", [
					PhoneUi.kv("rule", PhoneUi.rule("rule", PhoneUi.RULE_SOFT)),
					PhoneUi.kv("t", PhoneUi.column("msg", [
						PhoneUi.kv("label", PhoneUi.wrapText("No workspaces granted yet. Grant a workspace on this machine.", 13, PhoneUi.SECONDARY))
					], function(s) {
						s.width = LayoutAxis.stretch();
						s.padding = new Insets(16, 12, 16, 14);
						return s;
					}))
				], function(s) {
					s.width = LayoutAxis.stretch();
					return s;
				})));
			} else {
				for (entry in workspaces) {
					var id = entry.workspace;
					rows.push(PhoneUi.kv("w:" + id, workspaceRow("w", entry.name, countDetail(id, entry.status == MachineDirectoryProtocol.RUNNING), function() {
						devices.openMachineWorkspace(machineId, deviceId, id);
						host.scopeTo(id);
					})));
				}
			}
		}
		return card("card", rows);
	}

	function deadPairing(devices:MachinesPanelSource, machine:PairedMachineCard, key:String):View {
		var refusal = machine.refusal;
		var texts = PhoneUi.column("texts", [
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(machine.name, 28), 16, PhoneUi.TEXT, true)),
			PhoneUi.kv("why", PhoneUi.wrapText(refusal == null ? "Pairing revoked." : refusal, 13, PhoneUi.DANGER))
		], function(s) {
			s.width = LayoutAxis.grow(0.0);
			s.childGap = 2;
			s.clipHorizontal = true;
			return s;
		});
		var forget = new Button("Forget", touchButtonStyle(), function() {
			devices.forget(machine.machineId, machine.deviceId);
			host.refresh();
		}, "forget-" + key, true, ButtonVariant.Secondary);
		return PhoneUi.borderedRow("dead", [
			PhoneUi.kv("ring", PhoneUi.ringDot("ring", 10, PhoneUi.DANGER, PhoneUi.SURFACE, 2.0)),
			PhoneUi.kv("texts", texts),
			PhoneUi.kv("forget", forget)
		], PhoneUi.CARD_BORDER, 1.0, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(16, 14, 14, 14);
			s.childGap = 12;
			s.background = PhoneUi.SURFACE;
			s = PhoneUi.radius(s, 14);
			return s;
		});
	}

	static function errorBanner(message:String):View
		return PhoneUi.row("error-banner", [
			PhoneUi.kv("icon", PhoneUi.icon("err-i", IconName.AlertTriangle, 16, PhoneUi.DANGER)),
			PhoneUi.kv("txt", PhoneUi.column("err-txt", [PhoneUi.kv("m", PhoneUi.wrapText(message, 13, PhoneUi.DANGER))], function(s) {
				s.width = LayoutAxis.grow(0.0);
				s.clipHorizontal = true;
				return s;
			}))
		], function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(12, 10, 12, 10);
			s.childGap = 8;
			s.background = PhoneUi.DANGER_TINT;
			s = PhoneUi.radius(s, 10);
			return s;
		});

	/** "Pair a machine" and, once pressed, the bordered invitation card, verification code pill, and status/errors. */
	function pairing(devices:MachinesPanelSource, context:BuildContext):View {
		var pairingNow = devices.pairingActive();
		var code = devices.pairingCode();
		var keyChanged = devices.pairingMachineKeyChanged();
		var keyVerified = devices.pairingMachineKeyVerified();
		var open = pairingOpen || pairingNow || code != null;
		var outerRows:Array<KeyedView> = [];
		var status = devices.panelStatus(), error = devices.panelError();

		if (!open) {
			var fullButton = PhoneUi.borderedRow("pair-open-box", [
				PhoneUi.kv("plus", PhoneUi.icon("plus", IconName.Plus, 18, PhoneUi.ACCENT)),
				PhoneUi.kv("label", PhoneUi.text("Pair a machine", 16, PhoneUi.ACCENT))
			], PhoneUi.RULE, 1.5, function(s) {
				s.width = LayoutAxis.stretch();
				s.height = LayoutAxis.fixed(52.0);
				s.childGap = 8.0;
				s.background = PhoneUi.SURFACE;
				s = PhoneUi.radius(s, 14.0);
				s.childDistribution = LayoutDistribution.Center;
				return s;
			});
			outerRows.push(PhoneUi.kv("button", PhoneUi.tappable("pair-open", fullButton, function() {
				pairingOpen = true;
				host.refresh();
			}, null, "Pair a machine", 14.0)));
			// Surface Keystore/vault and pairing errors unconditionally even when the pairing form is collapsed (P0-12).
			if (status != "") outerRows.push(PhoneUi.kv("status", PhoneUi.wrapText(status, 13, PhoneUi.SECONDARY)));
			if (error != null) outerRows.push(PhoneUi.kv("error", errorBanner(error)));
		} else {
			var rows:Array<KeyedView> = [];
			if (code != null) {
				rows.push(PhoneUi.kv("title", PhoneUi.text("Verify pairing code", 17, PhoneUi.TEXT)));
				rows.push(PhoneUi.kv("instruction", PhoneUi.wrapText("Compare this code with the machine, then confirm.", 14, PhoneUi.SECONDARY)));
				var codeBox = PhoneUi.borderedColumn("code-box", [
					PhoneUi.kv("code", PhoneUi.monoText(code, 28, PhoneUi.TEXT, TextAlignment.Center, 2.5))
				], PhoneUi.RULE, 1.0, function(s) {
					s.width = LayoutAxis.stretch();
					s.padding = new Insets(16, 16, 16, 16);
					s.background = PhoneUi.GROUND;
					s = PhoneUi.radius(s, 12);
					s.childAlignX = LayoutAlignmentX.Center;
					return s;
				});
				rows.push(PhoneUi.kv("code-wrap", codeBox));
				rows.push(PhoneUi.kv("key-check", PhoneUi.wrapText(
					keyVerified ? "The machine's key matches the invitation."
						: "This invitation carries no machine key, so comparing the code is the only check.",
					13, keyVerified ? PhoneUi.SECONDARY : PhoneUi.ATTENTION_TEXT)));
				if (keyChanged)
					rows.push(PhoneUi.kv("changed", errorBanner("This machine has a different key than the one already paired. Continue only if you reset it yourself.")));
				if (!devices.pairingCodeConfirmed())
					rows.push(PhoneUi.kv("confirm", new Button(keyChanged ? "The code matches: replace the old pairing" : "The code matches", touchButtonStyle(false, true), function() {
						devices.confirmCode();
						host.refresh();
					}, "phone-pairing-confirm", true, ButtonVariant.Primary)));
			} else if (!pairingNow) {
				var fieldStyle = ui.TextFieldStyles.singleLine(LayoutAxis.grow(0.0));
				fieldStyle.height = LayoutAxis.fixed(44.0);
				fieldStyle.clipHorizontal = true;
				var address = new TextField("phone-pairing-url", pairingUrl, function(value) {
					pairingUrl = value;
					host.refresh();
				}, fieldStyle, label:"One-time pairing URL", placeholder:"wss://…/pair/…?secret=…", ellipsizeWhenUnfocused:true);
				var paste = new Button("Paste", touchButtonStyle(), function() {
					try context.clipboard.readText(function(answer) {
						var pasted = switch answer {
							case Ok(text): text;
							case Err(_): return;
						};
						var trimmed = StringTools.trim(pasted == null ? "" : pasted);
						if (trimmed.length > 0) pairingUrl = trimmed;
						host.refresh();
					}) catch (_:Dynamic) {}
				}, "phone-pairing-paste");
				var fieldRow = new Row("pairing-row", [PhoneUi.kv("field", address), PhoneUi.kv("paste", paste)], rowStyle());
				rows.push(PhoneUi.kv("title", PhoneUi.text("Pair a machine", 17, PhoneUi.TEXT)));
				var hint = status != "" ? status : "Paste the one-time pairing URL from Exosuit on your computer.";
				rows.push(PhoneUi.kv("label", PhoneUi.wrapText(hint, 13.5, PhoneUi.SECONDARY)));
				rows.push(PhoneUi.kv("url", fieldRow));
				var actionButtons:Array<KeyedView> = [
					PhoneUi.kv("go", new Button("Pair", touchButtonStyle(true), function() {
						// Keep pairingUrl intact if pairing fails so the user can inspect or edit it without re-pasting.
						devices.beginPairing(pairingUrl);
						host.refresh();
					}, "phone-pairing-start", StringTools.trim(pairingUrl).length > 0, ButtonVariant.Primary))
				];
				if (devices.pairedMachines().length > 0) {
					actionButtons.push(PhoneUi.kv("close", new Button("Cancel", touchButtonStyle(), function() {
						pairingOpen = false;
						host.refresh();
					}, "phone-pairing-close")));
				}
				rows.push(PhoneUi.kv("actions", new Row("pairing-actions", actionButtons, rowStyle())));
			} else {
				rows.push(PhoneUi.kv("title", PhoneUi.text("Pairing…", 17, PhoneUi.TEXT)));
			}
			if (status != "" && (pairingNow || code != null)) rows.push(PhoneUi.kv("status", PhoneUi.wrapText(status, 13, PhoneUi.SECONDARY)));
			if (error != null) rows.push(PhoneUi.kv("error", errorBanner(error)));
			if (pairingNow) rows.push(PhoneUi.kv("cancel", new Button("Cancel pairing", touchButtonStyle(false, true), function() {
				devices.cancelPairing();
				pairingOpen = false;
				host.refresh();
			}, "phone-pairing-cancel")));
			outerRows.push(PhoneUi.kv("card", card("pairing-card", rows, new Insets(16, 16, 16, 16), 12)));
		}

		return PhoneUi.column("pairing", outerRows, function(s) {
			s.width = LayoutAxis.stretch();
			s.childGap = 10;
			return s;
		});
	}

	static function rowStyle():LayoutStyle {
		var style = new LayoutStyle();
		style.width = LayoutAxis.stretch();
		style.childGap = 8;
		style.childAlignY = LayoutAlignmentY.Center;
		return style;
	}
}
