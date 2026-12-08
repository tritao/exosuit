package exohost;

import nativekit.ffi.NativeKit;
import nativekit.ffi.NativeKitTypes;

/**
	Builds one native popup menu; item actions stay valid until the next menu is built. Ids continue from
	`firstId`, so a choice from an older menu never runs a newer menu's action.
**/
class ExohostMenu implements ExohostMenuModel.ExohostMenuSink {
	final menu:OwnedMenuHandle;
	final actions:Map<Int, Void->Void>;
	final parents:Map<Int, OwnedMenuItemHandle> = [];

	public var nextId(default, null):Int;

	public function new(menu:OwnedMenuHandle, actions:Map<Int, Void->Void>, firstId:Int = 1) {
		this.menu = menu;
		this.actions = actions;
		nextId = firstId;
	}

	public function item(label:String, action:Null<Void->Void>, parent:Int):Void {
		var options = new MenuItemOptions();
		options.set_kind(MenuItemKind.Command);
		options.set_label(label);
		if (action == null)
			options.set_flags(MenuItemFlags.Disabled);
		else {
			var id = nextId++;
			actions.set(id, action);
			options.set_command_id(haxe.Int64.ofInt(id));
		}
		add(options, parent);
	}

	public function submenu(label:String, parent:Int):Int {
		var options = new MenuItemOptions();
		options.set_kind(MenuItemKind.Submenu);
		options.set_label(label);
		var id = nextId++;
		parents.set(id, add(options, parent));
		return id;
	}

	public function check(label:String, checked:Bool, action:Void->Void, parent:Int):Void {
		var options = new MenuItemOptions();
		options.set_kind(MenuItemKind.Checkbox);
		options.set_label(label);
		if (checked)
			options.set_flags(MenuItemFlags.Checked);
		var id = nextId++;
		actions.set(id, action);
		options.set_command_id(haxe.Int64.ofInt(id));
		add(options, parent);
	}

	public function separator(parent:Int):Void {
		var options = new MenuItemOptions();
		options.set_kind(MenuItemKind.Separator);
		add(options, parent);
	}

	function add(options:MenuItemOptions, parent:Int):OwnedMenuItemHandle {
		var owner = parents.get(parent);
		return NativeKit.nk_menu_add_item_checked(menu.borrow(), owner == null ? MenuItemHandle.invalid() : owner.borrow(), options);
	}
}

/**
	Retains command actions for open/recent menus with monotonically increasing command ids so building a new menu
	while one is already open never clears the open menu's actions, while keeping memory bounded when menus are
	dismissed without choosing an item.
**/
class ExohostActionTable {
	static inline var MAX_MENUS:Int = 16;
	/** Wrap before 32-bit signed overflow while leaving room for one menu; 0 is reserved by Win32 TrackPopupMenuEx. */
	public static inline var WRAP_COMMAND:Int = 0x7fff0000;

	final menus:Array<Map<Int, Void->Void>> = [];
	public var nextCommand(default, null):Int = 1;

	public function new() {}

	/** Records a shown menu's action map and advances `nextCommand` (wrapping before 32-bit signed overflow). */
	public function push(actions:Map<Int, Void->Void>, nextId:Int):Void {
		nextCommand = (nextId <= 0 || nextId >= WRAP_COMMAND) ? 1 : nextId;
		if (menus.length >= MAX_MENUS)
			menus.shift();
		menus.push(actions);
	}

	/** Runs the action for `commandId` and drops that menu generation and any older ones. */
	public function activate(commandId:Int):Bool {
		for (index in 0...menus.length) {
			var action = menus[index].get(commandId);
			if (action != null) {
				menus.splice(0, index + 1);
				action();
				return true;
			}
		}
		return false;
	}

	public function clear():Void
		menus.truncate(0);
}

/**
	The Windows notification-area icon, or the macOS menu-bar item. A click asks for the menu; the daemon
	builds it from a fresh inventory each time, so it never shows stale processes.
**/
class ExohostTray {
	/** Win32 `NOTIFYICONDATAW.szTip` holds 128 UTF-16 code units including the trailing NUL. */
	public static inline var WINDOWS_TOOLTIP_MAX:Int = 127;

	final tray:OwnedTrayHandle;
	final actions:ExohostActionTable = new ExohostActionTable();
	var tooltip:String;

	public function new(tooltip:String, icon:Null<String>) {
		var fitted = formatTooltip(tooltip);
		this.tooltip = fitted;
		var options = new TrayOptions();
		options.set_tooltip(fitted);
		if (icon != null)
			options.set_icon(icon);
		tray = NativeKit.nk_tray_create_checked(options);
	}

	public function owns(source:Int):Bool
		return source == tray.rawValue;

	public function setTooltip(text:String):Void {
		var fitted = formatTooltip(text);
		if (fitted == tooltip)
			return;
		tooltip = fitted;
		NativeKit.nk_tray_set_tooltip(tray.borrow(), fitted);
	}

	/**
		Truncates `text` to at most `maxUnits` UTF-16 code units with a trailing ellipsis (`…`), avoiding splitting
		a UTF-16 surrogate pair. Used on Windows where `NOTIFYICONDATAW.szTip` is 128 WCHARs.
	**/
	public static function fitTooltip(text:String, maxUnits:Int = WINDOWS_TOOLTIP_MAX):String {
		if (text == null || maxUnits <= 0)
			return "";
		if (text.length <= maxUnits)
			return text;
		if (maxUnits == 1)
			return "\u2026";
		var cut = maxUnits - 1;
		var last = StringTools.fastCodeAt(text, cut - 1);
		if (last >= 0xD800 && last <= 0xDBFF)
			cut--;
		return text.substr(0, cut) + "\u2026";
	}

	static function formatTooltip(text:String):String
		return Sys.systemName() == "Windows" ? fitTooltip(text, WINDOWS_TOOLTIP_MAX) : text;

	/**
		Shows a menu built by `build` and returns at once; the choice arrives later as an event. On Windows NativeKit
		runs the popup on its own thread, so the daemon keeps relaying frames and answering the CLI while it is open;
		on macOS menus run on the main thread, so the daemon's loop pauses until the menu closes.
		Actions are only recorded when `nk_tray_show_menu` succeeds (`Result.Ok`), so a redundant show while a menu is
		already open never evicts the open menu's choices.
	**/
	public function show(build:ExohostMenuModel.ExohostMenuSink->Void):Bool {
		var pending:Map<Int, Void->Void> = [];
		var menu = NativeKit.nk_menu_create_checked(new MenuOptions());
		var shown = false;
		try {
			var sink = new ExohostMenu(menu, pending, actions.nextCommand);
			build(sink);
			if (NativeKit.nk_tray_show_menu(tray.borrow(), menu.borrow()) == Result.Ok) {
				actions.push(pending, sink.nextId);
				shown = true;
			}
		} catch (error:Dynamic) {
			menu.close();
			throw error;
		}
		menu.close();
		return shown;
	}

	/** Runs the action for a chosen command id. */
	public function activate(commandId:Int):Bool
		return actions.activate(commandId);

	public function dispose():Void {
		actions.clear();
		tray.close();
	}
}
