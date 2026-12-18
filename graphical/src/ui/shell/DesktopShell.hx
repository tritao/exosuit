package ui.shell;

import haxeon.ui.core.View;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.docking.DockWorkspace.DockPanelContent;
import haxeon.ui.docking.DockWorkspace;
import haxeon.ui.widgets.layout.AppShell;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import ui.ActivityBar;
import ui.CommandMenu;
import ui.EditorTabDrag.WorkspaceOuterDropOverlay;
import ui.ExosuitApp;
import ui.UiEditorTab;
import ui.UiEditorTabs;
import ui.UiEditorPane;
import ui.WorkbenchSurface;
import ui.shell.Shell;

/**
	Today's window (ADR 0007): the activity rail, the dock with its tab strips, the title bar and the status bar, and the
	ResponsiveLayout that makes the dock follow the window's width. The code moved here from ExosuitApp without a
	change in behaviour; it still reads the application's dock, sidebar and layout state (ExosuitApp allows this class
	to), which the core keeps because documents, terminals and sessions live in the dock's panes.
**/
class DesktopShell implements Shell {
	final app:ExosuitApp;

	public function new(app:ExosuitApp)
		this.app = app;

	public function kind():ShellKind return Desktop;

	/**
		The tab with this id: its key, or the id of the agent session or terminal it shows (a terminal's resource id, as
		the phone shell names it; its view id is accepted too).
	**/
	function find(id:String):Null<{item:UiEditorTab, pane:UiEditorPane}> {
		for (pane in app.host.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			var terminal = UiEditorTabs.terminal(item);
			if (UiEditorTabs.key(item) == id || agent != null && (agent.resource == id || agent.id == id)
				|| terminal != null && (terminal.resourceId == id || terminal.id == id)) return {item: item, pane: pane};
		}
		return null;
	}

	function findPanelTerminal(id:String):Null<ui.UiTerminalTab> {
		for (terminal in app.host.panelTerminals)
			if (!terminal.disposed && (terminal.resourceId == id || terminal.id == id)) return terminal;
		return null;
	}

	/** A sidebar destination (files, search, workbench...) shows in the sidebar; any other id is an open tab or panel terminal. */
	public function open(view:ShellView):Void
		focus(view.id);

	public function focus(id:String):Void {
		var target = id == "machines" && app.sidebar.find("remote-access") != null ? "remote-access"
			: id == "sessions" && app.sidebar.find("workbench") != null ? "workbench" : id;
		if (app.sidebar.find(target) != null) {
			app.showSidebarMode(target);
			return;
		}
		var found = find(id);
		if (found != null) {
			app.host.activateEditorTab(UiEditorTabs.key(found.item), found.pane.id);
			app.requestFrame();
			return;
		}
		var panelTerminal = findPanelTerminal(id);
		if (panelTerminal != null) {
			var idx = app.host.panelTerminals.indexOf(panelTerminal);
			if (idx >= 0) {
				app.host.activePanelTerminalIndex = idx;
				app.dock.open("terminal");
				app.dock.activate("terminal");
				app.pendingTerminalFocus = true;
			}
		}
		app.requestFrame();
	}

	public function close(id:String):Void {
		var found = find(id);
		if (found != null) {
			app.host.closeTab(found.item, found.pane.id, false);
			app.requestFrame();
			return;
		}
		var panelTerminal = findPanelTerminal(id);
		if (panelTerminal != null) app.terminalTabs.closeTerminalView(panelTerminal);
		app.requestFrame();
	}

	/** The active tab of the active editor group; with none, the active panel terminal or sidebar destination shown. */
	public function focusedView():Null<String> {
		var tab = app.host.activeTab();
		if (tab != null) {
			var agent = UiEditorTabs.agent(tab);
			if (agent != null) return agent.resource;
			var terminal = UiEditorTabs.terminal(tab);
			return terminal != null ? terminal.resourceId : UiEditorTabs.key(tab);
		}
		var panelTerminal = app.dock.isOpen("terminal") ? app.host.activePanelTerminal() : null;
		if (panelTerminal != null && !panelTerminal.disposed) return panelTerminal.resourceId;
		return app.sidebar.visible && app.sidebar.activeId != "" ? app.sidebar.activeId : null;
	}

	public function poll():Void {}

	/** The status bar shows the notice; it has no action there. */
	public function notice(text:String, ?actionLabel:String, ?action:Void->Void):Void {
		app.statusMessage = text;
		app.requestFrame();
	}

	/** A menu below the title bar. A multiple choice toggles the picked entry and reports the new selection. */
	public function choose(title:String, choices:Array<ShellChoice>, selected:Array<String>, multi:Bool,
			done:Array<String>->Void):Void {
		var items:Array<MenuItem> = [];
		for (choice in choices) {
			var picked = choice;
			var label = (selected.indexOf(picked.id) >= 0 ? "✓ " : "") + picked.label;
			items.push(new MenuItem(picked.id, label, function() {
				app.contextMenu = null;
				var result = [picked.id];
				if (multi) {
					result = selected.copy();
					if (!result.remove(picked.id)) result.push(picked.id);
				}
				done(result);
				app.requestFrame();
			}));
		}
		var x = Math.max(0, app.viewportWidth / 2 - 120), y = ExosuitApp.TOOLBAR_HEIGHT + 4;
		app.contextMenu = new CommandMenu(app.application.commands, app.application.context, [], x, y,
			function() return true, function() { app.contextMenu = null; app.requestFrame(); }, items, true);
		app.requestFrame();
	}

	/** The window's layout followed to its width, once per frame before the build (this was ExosuitApp.submit's). */
	public function fitWindow(widthChanged:Bool):Void {
		app.syncEditorDockContents();
		app.layoutModes.suspend();
		app.responsive.syncResponsiveDockLayout();
		app.keepSidebarFullHeight();
		if (widthChanged && !app.phoneLayoutActive && !app.sidebarCustomDocked && app.dock.isOpen("explorer")) {
			var mode = app.sidebar.selected();
			if (mode != null) app.dock.setPanelWidth("explorer", app.sidebar.width, app.workbenchAvailableWidth(),
				DockWorkspace.DividerExtent, DockWorkspace.MinimumHorizontalExtent);
		}
		app.responsive.syncResponsiveRightLayout();
		app.layoutModes.resume();
	}

	/** The dock, rail, title bar and status bar (this was the first half of ExosuitApp.view). */
	public function build():View {
		// Unfolding a foldable or resizing a touch device into DesktopShell must preserve terminal touch keys.
		if (app.touchPrimary()) {
			for (tab in app.host.allTerminalTabs()) {
				if (!tab.disposed) {
					var pane = Std.downcast(tab.panel, ui.TerminalPane);
					if (pane != null && !pane.touchKeys) pane.touchKeys = true;
				}
			}
		}
		var surfaceInset = app.phoneLayoutActive ? 0.0 : WorkbenchSurface.INSET * 2;
		// DockWorkspace's settings are final: given to its constructor by name.
		var workspaceView:View = new DockWorkspace("exosuit-workspace", app.dock, app.dockPanelContents,
			availableHeight: Math.max(0.0, app.viewportHeight - ExosuitApp.TOOLBAR_HEIGHT - ExosuitApp.STATUS_HEIGHT - surfaceInset),
			availableWidth: app.workbenchAvailableWidth(),
			headerActions: function(ids, _) {
				if (app.layoutControls.isToolGroup(ids)) return app.bottomPanelActions();
				if (app.isContextToolGroup(ids)) return app.contextToolGroupActions(ids);
				return null;
			},
			headerActionsRevision: Std.string(app.layoutControls.bottomMaximized),
			expandedGroup: app.layoutControls.expandedPanels(),
			hiddenPanels: app.responsiveRightHidden ? ["context-panel"] : [],
			zoomedPanel: app.host.zoomedPaneId);
		workspaceView = new WorkspaceOuterDropOverlay(workspaceView, app.editorTabDrag);
		var activityBar = new ActivityBar(app.sidebar, app.activityIcons, app.activateSidebarDestination,
			app.application.settings.current.tabTooltipDelay, app.showManageMenu,
			app.manageMenu != null && app.contextMenu == app.manageMenu);
		activityBar.onContextMenu = app.showActivityBarMenu;
		activityBar.onMove = app.activityMenu.move;
		activityBar.hiddenIds = app.layoutModes.hiddenOnRail();
		var workspaceItems:Array<KeyedView> = [
			new KeyedView("activity-bar", activityBar),
			new KeyedView("workspace:" + app.host.layoutContextKey,
				app.phoneLayoutActive ? workspaceView : new WorkbenchSurface(workspaceView))
		];
		if (app.rightPanelMinimizedVisible())
			workspaceItems.push(new KeyedView("right-panel-rail", app.rightPanelRail()));
		var workspace:View = new Row("workspace-with-activity-bar", workspaceItems, ExosuitApp.fillStyle());
		var body = new Column("exosuit-body", [
			new KeyedView("workspace", workspace),
			new KeyedView("status", app.statusBar())
		], ExosuitApp.fillStyle());
		var shellStyle = ExosuitApp.fillStyle();
		shellStyle.background = app.theme.tokens.surface;
		return new AppShell("exosuit-shell", body, app.topBar(), null, null, shellStyle);
	}

	public function dispose():Void {}
}
