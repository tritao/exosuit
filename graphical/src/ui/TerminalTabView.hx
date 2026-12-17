package ui;

import haxeon.ui.Rect;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiEventPhase;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.core.WidgetId;

/** Mounts an owned terminal in either host without recreating its session. */
class TerminalTabView implements View {
	final terminal:UiTerminalTab;
	final activate:Void->Void;
	final resolved:Rect->WidgetId->Void;
	final contextMenu:Null<UiEvent->Void>;
	final commandFilter:Null<String->Bool>;

	public function new(terminal:UiTerminalTab, activate:Void->Void, resolved:Rect->WidgetId->Void,
			?contextMenu:UiEvent->Void, ?commandFilter:String->Bool) {
		this.terminal = terminal;
		this.activate = activate;
		this.resolved = resolved;
		this.contextMenu = contextMenu;
		this.commandFilter = commandFilter;
	}

	public function build(context:BuildContext):ViewRoot {
		// The filter belongs on the pane's focused root, which the pane builds and sets it on.
		var pane = Std.downcast(terminal.panel, TerminalPane);
		if (commandFilter != null && pane != null) pane.commandFilter = commandFilter;
		var tab = new haxeon.ui.core.RootModifier();
		tab.on(UiEventKind.Focus, function(_) activate(), UiEventPhase.Capture);
		tab.on(UiEventKind.PointerDown, function(event) {
			activate();
		}, UiEventPhase.Capture);
		tab.on(UiEventKind.PointerDown, function(event) {
			if (event.defaultPrevented) return;
			var menu = contextMenu;
			if (event.button == 1 && menu != null) { menu(event); event.preventDefault(); event.stopPropagation(); }
		});
		var built:Null<ViewRoot> = null;
		tab.onRoot(function(root) built = root);
		tab.onResolved(function(geometry) {
			var root = built;
			if (root != null) resolved(geometry.viewportBounds(), root.id);
		});
		return context.build(terminal.panel, tab);
	}
}
