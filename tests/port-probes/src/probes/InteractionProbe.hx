package probes;

import haxeon.ui.FontCollection;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.View;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.sidebar.SidebarHost;
import haxeon.ui.sidebar.SidebarModel;
import haxeon.ui.sidebar.SidebarModel.SidebarModeOptions;
import haxeon.ui.widgets.text.Text;

/**
	Open point 7 (trap T19): does a hover or a focus change alone cause a root build? haxeon's SidebarHost lost
	`headerActionsVisible` (fb5e49925), which read the pane node's interaction states and `ui.focus.focusedId` as plain
	values in the build; its header actions are now given at construction and always show. ExosuitApp hides them itself
	(SidebarHoverRebuild asks for a build from the side bar's own hover and focus events), which this probe cannot reach,
	so it checks what that relies on: hover and focus alone build nothing, and the actions keep showing.
**/
class InteractionProbe {
	public static function run(fonts:FontCollection):Void {
		Report.guard(7, "sidebar header actions", () -> probe(fonts));
	}

	static function probe(fonts:FontCollection):Void {
		var sidebar = new SidebarModel();
		sidebar.register("files", function() return new Button("Inside", null, function() {}, "inside"),
			new SidebarModeOptions("Files"));
		var harness = new Harness(fonts, function(_:haxeon.ui.core.BuildContext):Array<View> {
			return [new SidebarHost("sidebar-modes", sidebar, function(_:String):Void {}, null, true,
				function(_:String):Null<View> return new Text("ACTIONS"))];
		});
		var root = harness.submit();
		Report.check(7, "header actions given at construction show from the first frame", actionsVisible(root),
			"visible=" + actionsVisible(root));

		var inside = Harness.first(root, AccessibilityRole.Button, "Inside");
		var bounds = inside.globalBounds();
		var builds = harness.rootBuilds;
		harness.ui.pointerMove(bounds.x + bounds.width / 2, bounds.y + bounds.height / 2);
		root = harness.submit();
		Report.check(7, "hovering the pane alone causes no root build (T19 holds), and the actions still show",
			actionsVisible(root) && harness.rootBuilds == builds,
			"visible=" + actionsVisible(root) + " rootBuilds+=" + (harness.rootBuilds - builds));
		harness.ui.pointerLeave();
		harness.requestFrame();
		root = harness.submit();
		Report.check(7, "leaving + requestFrame() keeps them", actionsVisible(root), "visible=" + actionsVisible(root));

		builds = harness.rootBuilds;
		harness.ui.focusWidget(Harness.first(root, AccessibilityRole.Button, "Inside").id);
		root = harness.submit();
		Report.check(7, "focusing a control in the pane alone causes no root build",
			actionsVisible(root) && harness.rootBuilds == builds,
			"visible=" + actionsVisible(root) + " rootBuilds+=" + (harness.rootBuilds - builds));
		harness.ui.clearFocus();
		harness.requestFrame();
		root = harness.submit();
		Report.check(7, "clearing focus + requestFrame() keeps them", actionsVisible(root), "visible=" + actionsVisible(root));
		harness.dispose();
	}

	static function actionsVisible(root:RenderNode):Bool return Harness.hasText(root, "ACTIONS");
}
