package ui.shell.phone;

import workspace.client.MachinesPanelSource;
import workspace.client.MachinesPanelSource.PairedMachineCard;
import workspace.sessions.SessionIndex.SessionEntry;

/** What the phone screens ask of PhoneShell: navigation, sheets and actions. Screens hold no state of their own. */
interface PhoneHost {
	function core():PhoneCore;
	function state():PhoneState;
	/** Opens the session full screen (pushes the terminal screen). */
	function openSession(entry:SessionEntry):Void;
	/** Quick session switcher sheet from inside a terminal/chat screen. */
	function switchSession(currentId:Null<String>):Void;
	/** Switcher sheet: machines' workspaces and "All workspaces". */
	function chooseScope():Void;
	function chooseGroups():Void;
	function chooseKinds():Void;
	function chooseWorkspaces():Void;
	function chooseSectioning(all:Bool):Void;
	/** The session long-press sheet: Rename, Restart, Stop, Move to group. */
	function sessionMenu(entry:SessionEntry):Void;
	/** The TerminalScreen overflow menu: Copy visible output, optional Reconnect, and terminal session operations. */
	function terminalMenu(title:String, entry:Null<SessionEntry>, pane:ui.TerminalPane):Void;
	/** The MachinesScreen card overflow sheet: All sessions, Retry connection, Forget machine (with confirm). */
	function machineMenu(devices:MachinesPanelSource, machine:PairedMachineCard):Void;
	/** The DocumentScreen overflow sheet: Wrap lines, Copy path, Copy contents, Refresh. */
	function documentMenu(title:String, path:Null<String>, readContents:Null<Void->String>, onRefresh:Null<Void->Void>):Void;
	function newSession():Void;
	/** Clears all active session list filters and search text. */
	function clearFilters():Void;
	/** Switches the bottom bar destination: "sessions", "files", "search", "machines". */
	function showTab(id:String):Void;
	function back():Void;
	function refresh():Void;
	function notice(text:String, ?actionLabel:String, ?action:Void->Void):Void;
	/** Takes the person to the Sessions screen scoped to a workspace (Machines cards). */
	function scopeTo(workspaceId:Null<String>):Void;
}
