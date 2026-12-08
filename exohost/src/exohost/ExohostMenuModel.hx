package exohost;

import exohost.ExohostGroup;
import exohost.ExohostInventory.ExohostProcess;

/** Where a menu is built: the native tray popup, or text for `exohost menu` and tests. Parents are submenu ids; 0 is the root. */
interface ExohostMenuSink {
	/** A command item; disabled (a label) when `action` is null. */
	function item(label:String, action:Null<Void->Void>, parent:Int):Void;
	function submenu(label:String, parent:Int):Int;
	function separator(parent:Int):Void;
	/** A checkbox item. */
	function check(label:String, checked:Bool, action:Void->Void, parent:Int):Void;
}

/** What the menu's commands do; the daemon supplies the real ones. */
typedef ExohostMenuHandlers = {
	var terminate:Array<ExohostProcess>->Void;
	var openViewer:Array<String>->Void;
	/** The full Quit: ends everything exosuit started, terminal hosts included. */
	var quit:Void->Void;
	/** The polite quit: ends everything but terminal hosts. */
	@:optional var quitKeepingTerminals:Void->Void;
	/** Start at login: whether it is on (the daemon's cached state, so opening the menu never waits for reg.exe), and its toggle. */
	@:optional var loginEnabled:Void->Bool;
	@:optional var toggleLogin:Void->Void;
	/** What is connected from outside (paired devices, remote access); only the daemon has it. */
	@:optional var remote:ExohostRemoteActions;
}

typedef ExohostRemoteActions = {
	/** A `remote-devices` reply: `devices`, `workspaces`, `pending`. */
	var devices:Void->Dynamic;
	var enabled:Void->Bool;
	var disconnect:String->Void;
	var revoke:String->Void;
	var off:Void->Void;
}

/**
	The tray menu: a title with counts, processes grouped by editor (terminal hosts, orphans, then processes
	exosuit did not start, last), remote access, then bulk actions. Bulk actions and per-process Terminate cover only
	exosuit's processes; one not started by exosuit is shown as a disabled label without Terminate (it can still be ended
	by pid from the CLI). Terminal hosts are ended by "Terminate all background processes", "End all terminals" (and its
	per-workspace entries), their own submenus and the full Quit, which says how many it ends; "Quit, keep terminals
	running" leaves them.
**/
class ExohostMenuModel {
	static inline var GROUP_LIMIT:Int = 30;

	public static function build(menu:ExohostMenuSink, inventory:ExohostInventory, handlers:ExohostMenuHandlers):Void {
		menu.item(inventory.summary(), null, 0);
		var group:Null<ExohostGroup> = null, shown = 0;
		for (process in inventory.processes) {
			if (group == null || !ExohostGroups.same(process.group, group)) {
				group = process.group;
				shown = 0;
				menu.separator(0);
				menu.item(inventory.groupLabel(process.group), null, 0);
			}
			if (shown++ >= GROUP_LIMIT) {
				if (shown == GROUP_LIMIT + 1)
					menu.item("    … more in the process viewer", null, 0);
				continue;
			}
			var target = process;
			if (process.source == Scanned) {
				menu.item("    " + ExohostReport.label(process), null, 0);
				continue;
			}
			var entry = menu.submenu("    " + ExohostReport.label(process), 0);
			var source = ExohostReport.sourceNote(process);
			if (source.length > 0)
				menu.item(source, null, entry);
			menu.item(ExohostKind.ExohostKinds.stopVerb(process.kind), function() handlers.terminate([target]), entry);
		}
		if (handlers.remote != null)
			remoteSection(menu, handlers.remote);
		menu.separator(0);
		var orphans = inventory.orphans();
		menu.item("Terminate orphaned processes (" + orphans.length + ")",
			orphans.length == 0 ? null : function() handlers.terminate(ExohostActions.orphans(inventory)), 0);
		var background = inventory.background();
		menu.item("Terminate all background processes (" + background.length + ")",
			background.length == 0 ? null : function() handlers.terminate(ExohostActions.background(inventory)), 0);
		// The orphan sweep never ends terminal hosts; "all background processes" above and the full Quit do. These end only them.
		var terminals = inventory.terminals();
		menu.item("End all terminals (" + terminals.length + ")",
			terminals.length == 0 ? null : function() handlers.terminate(ExohostActions.terminals(inventory)), 0);
		var workspaces = ExohostActions.terminalWorkspaces(inventory);
		if (workspaces.length > 1)
			for (workspace in workspaces) {
				var key = workspace.key;
				menu.item("    End terminals of " + workspace.label + " (" + workspace.count + ")",
					function() handlers.terminate(ExohostActions.terminals(inventory, key)), 0);
			}
		menu.item("Open process viewer…", function() handlers.openViewer(["watch"]), 0);
		if (ExohostLogin.supported()) {
			var enabled = false;
			try enabled = (handlers.loginEnabled != null ? handlers.loginEnabled : ExohostLogin.enabled)() catch (_:Dynamic) {}
			menu.check("Start at login", enabled, handlers.toggleLogin != null ? handlers.toggleLogin : function() {}, 0);
		}
		menu.separator(0);
		menu.item(terminals.length == 0 ? "Quit Exosuit and end everything" : "Quit Exosuit and end everything (" + terminals.length
			+ (terminals.length == 1 ? " terminal)" : " terminals)"), handlers.quit, 0);
		if (terminals.length > 0)
			menu.item("Quit, keep terminals running (" + terminals.length + ")", handlers.quitKeepingTerminals, 0);
	}

	/** Paired devices, each with its state and Disconnect now / Revoke pairing, then Turn remote access off. */
	static function remoteSection(menu:ExohostMenuSink, remote:ExohostRemoteActions):Void {
		var listing:Dynamic = null;
		try listing = remote.devices() catch (_:Dynamic) {}
		var devices:Array<Dynamic> = listing != null && Std.isOfType(Reflect.field(listing, "devices"), Array) ? Reflect.field(listing, "devices") : [];
		if (devices.length == 0 && !remote.enabled())
			return;
		menu.separator(0);
		menu.item("Paired devices (" + devices.length + ")", null, 0);
		var names = new Map<String, String>();
		var workspaces:Dynamic = listing == null ? null : Reflect.field(listing, "workspaces");
		if (Std.isOfType(workspaces, Array))
			for (entry in (workspaces : Array<Dynamic>))
				names.set(Std.string(entry.id), Std.string(entry.name));
		var live = 0;
		for (device in devices) {
			var id = Std.string(device.deviceId);
			var entry = menu.submenu("    " + StringTools.trim(ExohostReport.deviceLine(device, names)), 0);
			if (device.connected == true) {
				live++;
				menu.item("Disconnect now (it may reconnect)", function() remote.disconnect(id), entry);
			} else
				menu.item("Not connected", null, entry);
			menu.item("Revoke pairing (cut off for good)", device.revoked == true ? null : function() remote.revoke(id), entry);
		}
		menu.item("Turn remote access off (" + live + " connected)", remote.enabled() ? remote.off : null, 0);
	}
}

/** Renders a menu as indented text; disabled items in brackets. */
class ExohostTextMenu implements ExohostMenuSink {
	final lines:Array<String> = [];
	final depth:Map<Int, Int> = [0 => 0];
	var nextId:Int = 1;

	public function new() {}

	public function item(label:String, action:Null<Void->Void>, parent:Int):Void
		lines.push(indent(parent) + (action == null ? "[" + StringTools.trim(label) + "]" : StringTools.trim(label)));

	public function submenu(label:String, parent:Int):Int {
		var id = nextId++;
		depth.set(id, level(parent) + 1);
		lines.push(indent(parent) + StringTools.trim(label) + " >");
		return id;
	}

	public function separator(parent:Int):Void
		lines.push(indent(parent) + "----");

	public function check(label:String, checked:Bool, action:Void->Void, parent:Int):Void
		lines.push(indent(parent) + (checked ? "[x] " : "[ ] ") + StringTools.trim(label));

	function indent(parent:Int):String {
		var result = "";
		for (_ in 0...level(parent))
			result += "    ";
		return result;
	}

	function level(parent:Int):Int {
		var value = depth.get(parent);
		return value == null ? 0 : value;
	}

	public function toString():String
		return lines.join("\n");
}
