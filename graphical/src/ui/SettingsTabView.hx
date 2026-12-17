package ui;

import haxeon.ui.*;
import haxeon.ui.core.*;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.layout.Column;

/** Measure against the editor pane rather than the whole application window. */
class SettingsTabView implements View {
	final tab:UiSettingsTab;
	final refresh:Void->Void;
	final resolved:(Rect, WidgetId)->Void;
	public function new(tab:UiSettingsTab, refresh:Void->Void, resolved:(Rect, WidgetId)->Void) {
		this.tab = tab; this.refresh = refresh; this.resolved = resolved;
	}
	public function build(context:BuildContext):ViewRoot {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow(); style.height = LayoutAxis.grow(); style.padding = new Insets(16, 16, 16, 16);
		var target:Null<WidgetId> = null;
		var measure = new RootModifier();
		measure.onResolved(function(geometry) {
			var bounds = geometry.viewportBounds();
			var compact = bounds.width < 760;
			// The panel's layout is fixed when it is made: the next frame's SettingsTab.syncStore replaces it.
			if (tab.panel.wantedCompact != compact) { tab.panel.wantedCompact = compact; refresh(); }
			if (target != null) resolved(bounds, target);
		});
		var node = context.build(new Column("settings-tab-content", [new KeyedView("settings", tab.panel)], style), measure);
		target = ViewRoots.firstFocusable(node);
		return node;
	}
}
