package app;

import haxeon.ui.docking.DockNode;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.docking.DockNode.DockPanelDescriptor;
import ui.WorkbenchLayoutControls;

class LayoutControlsTestMain {
	static function require(value:Bool, message:String):Void { if (!value) throw message; }
	static function model():DockWorkspaceModel {
		var model = new DockWorkspaceModel();
		for (id in ["explorer", "editor", "problems", "build", "terminal", "context-panel"])
			model.register(new DockPanelDescriptor(id, id));
		model.setDefaultLayout(Split(Horizontal, 0.22, Panel("explorer"), Split(Vertical, 0.72, Panel("editor"), Tabs(["problems", "build"], "build"))));
		return model;
	}
	static function main():Int {
		var first = model(), controls = new WorkbenchLayoutControls(first);
		controls.toggleRight(); require(controls.rightOpen(), "right toggle failed to open a dock region");
		first.setSplitRatio([1], 0.63);
		controls.toggleRight(); require(!controls.rightOpen(), "right toggle failed to close");
		controls.toggleBottom(); require(!controls.bottomOpen() && first.isOpen("editor") && first.isOpen("explorer"), "bottom toggle removed an unrelated region");
		var metadata = controls.capture(), snapshot = first.snapshotJson();
		var second = model(); require(second.restoreJson(snapshot), "dock snapshot restore failed");
		var restored = new WorkbenchLayoutControls(second); restored.restore([metadata]);
		restored.toggleRight();
		var ratio = switch second.root { case Split(Horizontal, _, _, Split(Horizontal, value, _, Panel("context-panel"))): value; case _: -1.0; };
		require(ratio == 0.63, "closed right panel forgot its resized ratio across restart");
		restored.minimizeRight();
		require(!restored.rightOpen() && restored.rightMinimized, "minimizeRight did not collapse right panel to minimized state");
		var minimizedMeta = restored.capture(), minimizedSnap = second.snapshotJson();
		require(session.WorkspaceSession.validLayout(minimizedMeta), "session codec rejected minimized right-panel metadata");
		var minSession = new session.WorkspaceSession(); minSession.layout.push(minimizedMeta);
		require(session.WorkspaceSession.decode(minSession.encode()).layout[0] == minimizedMeta, "session round-trip dropped minimized metadata");
		var third = model(); require(third.restoreJson(minimizedSnap), "minimized dock snapshot restore failed");
		var restoredMin = new WorkbenchLayoutControls(third); restoredMin.restore([minimizedMeta]);
		require(!restoredMin.rightOpen() && restoredMin.rightMinimized, "restart lost minimized right-panel state");
		restoredMin.restoreRight();
		var restoredRatio = switch third.root { case Split(Horizontal, _, _, Split(Horizontal, value, _, Panel("context-panel"))): value; case _: -1.0; };
		require(restoredMin.rightOpen() && !restoredMin.rightMinimized && restoredRatio == 0.63, "restoreRight did not reopen right panel at saved ratio");
		restoredMin.minimizeRight();
		restoredMin.toggleRight();
		require(restoredMin.rightOpen() && !restoredMin.rightMinimized, "toggleRight from minimized did not reopen and clear minimized");
		restoredMin.toggleRight();
		require(!restoredMin.rightOpen() && !restoredMin.rightMinimized, "toggleRight from open should hide rather than minimize");
		restoredMin.dispose();
		restored.restoreRight();
		require(restored.rightOpen() && !restored.rightMinimized, "restoreRight failed on main fixture");
		restored.toggleBottom();
		require(second.isOpen("problems") && second.isOpen("build") && second.isOpen("context-panel"), "bottom restore lost tabs or right region");
		var normalLayout = second.snapshotJson();
		restored.toggleBottomMaximized();
		require(restored.bottomMaximized && restored.expandedPanels() != null, "panel did not maximize");
		require(second.snapshotJson() == normalLayout, "maximization changed the saved dock layout");
		restored.toggleBottomMaximized();
		require(!restored.bottomMaximized && second.snapshotJson() == normalLayout, "restore lost the panel size");
		restored.toggleBottomMaximized(); restored.hideBottom(); restored.hideBottom();
		require(!restored.bottomMaximized && !restored.bottomOpen() && second.isOpen("editor"), "hide was not idempotent");
		restored.toggleBottom();
		require(second.isOpen("build") && second.isOpen("problems") && !restored.bottomMaximized, "reopen lost panel tabs");
		var before = restored.capture(); restored.restore(["L\tregions\t1\t0.2\t0.2\tinvalid-base64"]);
		require(restored.capture() == before, "corrupt optional region metadata changed layout");
		var windowSession = new session.WorkspaceSession(); windowSession.layout.push(metadata);
		require(session.WorkspaceSession.decode(windowSession.encode()).layout[0] == metadata, "session codec discarded region metadata");
		var key = session.ContextLayoutStore.key(workspace.ContextKind.Group, "same-id");
		var workspaceKey = session.ContextLayoutStore.key(workspace.ContextKind.Workspace, "same-id");
		require(key != workspaceKey, "workspace/group context keys collided");
		var payload = ["D\tdock\t1\t" + snapshot, "P\teditor", "V\teditor\t1\t4\t2\t0\t120\tR\tdirty-doc"];
		var record = session.ContextLayoutStore.layoutLine(key, payload);
		var store = session.ContextLayoutStore.read([session.ContextLayoutStore.activeLine(workspaceKey), record,
			"Z\tcontext\t1\tbad\tbroken", session.ContextLayoutStore.layoutLine("recursive", [record])]);
		var roundTrip = store.layouts.get(key);
		require(store.activeKey == workspaceKey && roundTrip != null && roundTrip.join("\n") == payload.join("\n") && !store.layouts.exists("recursive"), "context codec did not isolate valid and corrupt records");
		windowSession.groupId = "group-id"; windowSession.groupLabel = "Group label"; windowSession.groupDirectory = "/tmp/group";
		windowSession.layout.push(record);
		var decoded = session.WorkspaceSession.decode(windowSession.encode());
		require(decoded.groupId == "group-id" && decoded.groupDirectory == "/tmp/group" && decoded.layout[1] == record, "window session lost active scope or inactive context");
		controls.dispose(); restored.dispose();
		trace("PASS: dock-region toggles, closed-region size persistence, bottom tab restoration and defensive session metadata");
		return 0;
	}
}
