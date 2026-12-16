package ui;

import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.sidebar.SidebarModel;

/** Window mode plus context-owned manual-region flags. All automatic layout edits are guarded. */
class WorkbenchLayoutModes {
	public var current(default, null):LayoutMode = LayoutMode.Editor;
	public var choice(default, null):String = "auto";
	public var leftChanged(default, null):Bool = false;
	public var bottomChanged(default, null):Bool = false;
	public var rightChanged(default, null):Bool = false;
	final dock:DockWorkspaceModel;
	final sidebar:SidebarModel;
	final regions:WorkbenchLayoutControls;
	final changed:Void->Void;
	final release:Void->Void;
	var preference:String = "auto";
	var serviceAvailable:Bool = false;
	var ready:Bool = false;
	var depth:Int = 0;
	var previous:Array<String> = [];
	var applied:String = "";
	public var beforeApply:Void->Void = function() {};
	public var afterApply:Void->Void = function() {};
	/**
		Whether the right panel can show the destinations a mode hides. By default, whenever it is registered; the app also
		says no where the panel cannot show or cannot follow the group's folder. Without it the rail keeps them.
	**/
	final contextPanelAvailable:Void->Bool;
	static final NONE_HIDDEN:Array<String> = [];
	/** The destinations the rail leaves out: the mode's own list or none, so it is never rebuilt (see syncRail). */
	var railHidden:Array<String> = NONE_HIDDEN;
	/** Set when something the rail depends on may have changed: the mode, the dock, the sidebar's destinations. */
	var railStale:Bool = true;
	/** The app's own inputs to contextPanelAvailable, as last passed to syncRail. */
	var railInputs:Int = -1;
	/** How often the rail was worked out again; a test seam for syncRail's steady state. */
	public var railComputations(default, null):Int = 0;
	public function new(dock:DockWorkspaceModel, sidebar:SidebarModel, regions:WorkbenchLayoutControls, changed:Void->Void,
			?contextPanelAvailable:Void->Bool) {
		this.dock = dock; this.sidebar = sidebar; this.regions = regions; this.changed = changed;
		this.contextPanelAvailable = contextPanelAvailable != null ? contextPanelAvailable : function() return dock.get("context-panel") != null;
		previous = signatures();
		release = dock.listen(observe);
	}
	public function dispose():Void release();
	public function suspend():Void depth++;
	/** Every dock change, suspended or not, already updated `previous` (observe), so the edits made meanwhile count as no one's. */
	public function resume():Void { if (depth > 0) depth--; }
	public function markLeft():Void { if (ready && depth == 0) leftChanged = true; }
	function signature(node:DockNode, region:String):String {
		return switch node {
			case Split(Horizontal, ratio, Panel("explorer"), _) if (region == "left"): "open:" + ratio;
			case Split(Horizontal, ratio, _, Panel("context-panel")) if (region == "right"): "open:" + ratio;
			case Split(Vertical, ratio, _, second) if (region == "bottom" && onlyTools(second)): "open:" + ratio;
			case Split(_, _, first, second): var found = signature(first, region); found == "" ? signature(second, region) : found;
			case _: "";
		};
	}
	static function onlyTools(node:DockNode):Bool {
		var ids = node.panelIds(); if (ids.length == 0) return false;
		for (id in ids) if (["problems", "build", "terminal"].indexOf(id) < 0) return false;
		return true;
	}
	function signatures():Array<String> return [
		(dock.isOpen("explorer") ? "1:" : "0:") + signature(dock.root, "left"),
		(regions.bottomOpen() ? "1:" : "0:") + signature(dock.root, "bottom"),
		(regions.rightOpen() ? "1:" : "0:") + signature(dock.root, "right")];
	function observe():Void {
		var next = signatures();
		if (ready && depth == 0 && previous.length == 3) {
			if (next[0] != previous[0]) leftChanged = true;
			if (next[1] != previous[1]) bottomChanged = true;
			if (next[2] != previous[2]) rightChanged = true;
		}
		previous = next;
		railStale = true;
	}
	public function start(setting:String):Void { preference = validChoice(setting) ? setting : "auto"; ready = true; reconcile(); }
	static function validChoice(value:String):Bool return value == "auto" || LayoutMode.find(value) != null;
	public function setPreference(value:String):Void {
		if (!validChoice(value) || preference == value) return;
		preference = value; choice = "auto"; if (ready) reconcile();
	}
	public function setServiceAvailable(value:Bool):Void {
		if (serviceAvailable == value) return;
		serviceAvailable = value; if (ready && choice == "auto" && preference == "auto") reconcile();
	}
	public function select(id:String):Void {
		if (LayoutMode.find(id) == null) return;
		choice = id; if (ready) reconcile();
	}
	public function automatic():Void { choice = "auto"; if (ready) reconcile(); }
	function reconcile():Void {
		var id = choice != "auto" ? choice : preference != "auto" ? preference : serviceAvailable ? "agents" : "editor";
		var mode = LayoutMode.find(id); if (mode == null) return;
		current = mode; apply(); changed();
	}
	/**
		Whether the current mode leaves a destination off the rail: only while the right panel is open and shows it instead,
		and only while something else stays on the rail, so the sidebar never ends up closed with nothing to reach.
	**/
	public function hides(destination:Null<String>):Bool
		return current.hides(destination) && contextPanelAvailable() && (regions.rightOpen() || regions.rightMinimized) && keepsAnother();
	function keepsAnother():Bool {
		for (mode in sidebar.modes) if (mode.visible && !current.hides(mode.id)) return true;
		return false;
	}
	/** The destinations the rail leaves out, as of the last apply or syncRail. Shared; do not change it. */
	public function hiddenOnRail():Array<String> return railHidden;
	/** Something the rail depends on changed outside this class, e.g. a destination was registered or shown. */
	public function invalidateRail():Void railStale = true;
	/**
		Follows changes to what the rail hides that happen outside a mode change, e.g. the window widening so the right
		panel shows again, or the panel closing: when the sidebar shows a destination that just left the rail, it switches
		to the mode's default. `inputs` packs the app's own inputs to contextPanelAvailable (phone layout, hidden panel,
		workspace access). Call once per frame update; it only works the rail out again when an input changed.
	**/
	public function syncRail(inputs:Int):Void {
		if (!ready || !railStale && inputs == railInputs) return;
		railStale = false;
		railInputs = inputs;
		if (!computeRail()) return;
		if (hides(sidebar.activeId)) {
			var next = railDefault();
			if (next != null) { suspend(); sidebar.select(next.id); resume(); }
		}
		changed();
	}
	/** Works out what the rail hides; true when that changed. */
	function computeRail():Bool {
		railComputations++;
		var hidden = current.hiddenDestinations.length > 0 && hides(current.hiddenDestinations[0]) ? current.hiddenDestinations : NONE_HIDDEN;
		if (hidden == railHidden) return false;
		railHidden = hidden;
		return true;
	}
	/** The destination the mode opens on the rail: its own default, else the first one it leaves on the rail. */
	function railDefault():Null<haxeon.ui.sidebar.SidebarModel.SidebarMode> {
		var own = sidebar.find(current.selectedSidebar);
		if (own != null && own.visible && !hides(own.id)) return own;
		for (mode in sidebar.modes) if (mode.visible && !hides(mode.id)) return mode;
		return null;
	}
	public function refreshContext():Void { if (ready) { apply(); changed(); } }
	public function refreshSidebar():Void { if (ready) { apply(); changed(); } }
	/**
		The order destinations were first seen in, which ties fall back to, as SidebarModel's own default order falls back
		to its registration sequence (internal now). The app applies the mode after each registration once it is ready;
		the ones registered before are seen in the sidebar's order then, their registration order unless the user moved
		them.
	**/
	final registered:Map<String, Int> = [];
	var registrations:Int = 0;
	function registration(id:String):Int {
		var known = registered.get(id);
		if (known != null) return known;
		registered.set(id, registrations);
		return registrations++;
	}
	/** The preset supplies the default order; a user's Activity Bar order still wins. */
	function orderSidebar():Void {
		for (mode in sidebar.modes) registration(mode.id);
		var order = current.sidebarOrder;
		sidebar.setDefaultOrder(function(a, b) {
			var ai = order.indexOf(a.id), bi = order.indexOf(b.id);
			if (ai < 0) ai = order.length + a.order; if (bi < 0) bi = order.length + b.order;
			return ai == bi ? registration(a.id) - registration(b.id) : ai - bi;
		});
	}
	function apply():Void {
		suspend(); beforeApply(); orderSidebar();
		// The right region first: whether it is open decides what the rail hides.
		if (!bottomChanged && regions.bottomOpen() != current.bottom) regions.toggleBottom();
		if (!rightChanged) {
			if (regions.rightOpen() != current.right) regions.toggleRight();
			else if (!current.right && regions.rightMinimized) regions.clearRightMinimized();
		}
		var selected = railDefault();
		if ((!leftChanged || hides(sidebar.activeId)) && selected != null) sidebar.select(selected.id);
		if (!leftChanged) {
			// With nothing left on the rail for the sidebar, e.g. Agents before its Workbench exists, the sidebar stays closed.
			var left = current.left && selected != null;
			sidebar.setVisible(left);
			if (left && !dock.isOpen("explorer")) dock.dock("explorer", dock.root.firstPanel(), haxeon.ui.docking.DockNode.DockDropZone.Left);
			else if (!left && dock.isOpen("explorer")) dock.close("explorer");
		}
		computeRail();
		railStale = false;
		applied = current.id; afterApply(); resume();
	}
	public function captureContext():String return "N\tlayout-mode\t1\t" + applied + "\t" + (leftChanged ? "1" : "0") + "\t" + (bottomChanged ? "1" : "0") + "\t" + (rightChanged ? "1" : "0");
	public function restoreContext(lines:Array<String>):Void {
		leftChanged = false; bottomChanged = false; rightChanged = false; applied = "";
		var legacy = false;
		for (line in lines) if (StringTools.startsWith(line, "D\tdock\t")) legacy = true;
		for (line in lines) {
			var f = line.split("\t");
			if (f.length != 7 || f[0] != "N" || f[1] != "layout-mode" || f[2] != "1" || f[3] != "" && LayoutMode.find(f[3]) == null) continue;
			var valid = true; for (i in 4...7) if (f[i] != "0" && f[i] != "1") valid = false;
			if (!valid) continue;
			applied = f[3]; leftChanged = f[4] == "1"; bottomChanged = f[5] == "1"; rightChanged = f[6] == "1";
			previous = signatures(); return;
		}
		// Infer deviations from the pre-mode defaults when migrating an older window.
		if (legacy) {
			leftChanged = !dock.isOpen("explorer") || sidebar.activeId != "files" || Math.abs(sidebar.width - 220) > 0.5;
			bottomChanged = !regions.bottomOpen(); rightChanged = regions.rightOpen();
			for (line in lines) {
				var f = line.split("\t");
				if ((f.length != 6 && f.length != 7) || f[0] != "L" || f[1] != "regions") continue;
				var below = Std.parseFloat(f[3]), right = Std.parseFloat(f[4]);
				if (Math.isFinite(below) && Math.abs(below - 0.72) > 0.00001) bottomChanged = true;
				if (Math.isFinite(right) && Math.abs(right - 0.75) > 0.00001) rightChanged = true;
			}
		}
		previous = signatures();
	}
	public function captureWindow():String return "M\tlayout-mode\t1\t" + choice;
	public function restoreWindow(lines:Array<String>):Void {
		for (line in lines) { var f = line.split("\t"); if (f.length == 4 && f[0] == "M" && f[1] == "layout-mode" && f[2] == "1" && validChoice(f[3])) choice = f[3]; }
	}
}
