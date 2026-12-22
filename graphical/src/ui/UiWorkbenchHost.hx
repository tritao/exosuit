package ui;

import build.BuildDiagnostic;
import build.BuildLog;
import commandview.CommandView;
import commandview.CommandViewProvider;
import completion.CompletionItem;
import config.Settings;
import core.FileActions;
import core.FocusManager;
import core.WelcomeActions;
import core.WorkbenchHost;
import editor.BufferPosition;
import editor.BufferSelection;
import editor.Document;
import feedback.NotificationCenter;
import feedback.Problem;
import feedback.ProblemRegistry;
import language.SignatureHelp;
import platform.Platform;
import platform.TextInputArea;
import haxeon.ui.Rect;
import plugin.PluginDecorationRegistry;
import plugin.PluginGutterMarkerRegistry;
import plugin.PluginPanelRegistry;
import plugin.PluginResourceDecorationRegistry;
import plugin.PluginStatusRegistry;
import search.DocumentSearch;
import search.SearchMatch;
import style.Theme;
import view.View;
import view.LayoutKind;
import haxeon.ui.docking.DockWorkspaceModel;
import haxeon.ui.docking.DockNode.DockPanelDescriptor;
import haxeon.ui.docking.DockNode.DockDropZone;
import haxeon.ui.docking.DockNode;
import haxeon.ui.core.NodeId;
import workspace.ContextKey;
import workspace.Workspace;
import workspace.UnsupportedTextFile;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.View as NkView;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.overlays.Popup;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.Length;
import haxeon.ui.core.TextStyleOverride;

/**
 * UIKit workbench host owning document and terminal tabs in DockWorkspace
 * editor panes. Each document view owns its selection and scroll position;
 * terminal tabs retain their session while moving between panes and tools.
 * Command and language overlays come from this host's overlayView(), which ExosuitApp draws.
 */
class UiWorkbenchHost implements WorkbenchHost {
	final theme:Theme;
	final focus:FocusManager;
	final workspace:Workspace;
	final requestFrame:Void->Void;
	/**
		What the command view's query, results and selection changing ask for: the window draws the overlay again. ExosuitApp
		builds the overlay in a scope of its own and runs only that scope (a keystroke or a Down in the palette was a full root
		build); opening and closing it still ask for a full frame.
	**/
	public var overlayChanged:Void->Void;
	/** How many times a command view was opened: a picker that replaces an open one builds the overlay's scope anew. */
	public var commandViewOpens(default, null):Int = 0;
	final dockActions:DockActions;
	final defaultDockLayout:DockNode;
	var contextKey:String = ContextKey.make(ContextKey.DEFAULT_MACHINE, "workspace", "");
	public var layoutContextKey(get, never):String;
	function get_layoutContextKey():String return contextKey;
	/**
		How many inactive contexts keep their views attached; older ones are rebuilt from their snapshot. A soft
		limit: a context with a live terminal, agent or diff cannot be rebuilt and stays attached beyond it.
	**/
	public var warmLimit:Int = 4;
	/** Inactive contexts, most recently left first. */
	final contextUse:Array<String> = [];
	/** Seconds the last `switchContext` took, and whether it rebuilt the target from a snapshot. */
	public var lastSwitchSeconds(default, null):Float = 0;
	public var lastSwitchCold(default, null):Bool = false;
	public var coldSwitches(default, null):Int = 0;
	final contextLayouts:Map<String, UiContextLayout> = [];
	final pendingContextLayouts:Map<String, Array<String>> = [];
	final contextDocumentRefs:Map<String, Document> = [];
	final evictedSelections:Map<String, editor.SelectionSnapshot> = [];
	var contextResolver:Null<(String, String)->Null<Document>>;
	var defaultContextLines:Array<String> = [];
	public var beforeContextRestore:Void->Void = function() {};
	public var beforeContextDetach:Void->Void = function() {};
	public var afterContextRestore:Void->Void = function() {};
	public var captureWindowLayout:Void->Array<String> = function() return [];
	public var restoreWindowLayout:Array<String>->Void = function(_) {};

	final problems:ProblemRegistry = new ProblemRegistry();
	final pluginDecorations:PluginDecorationRegistry = new PluginDecorationRegistry();
	final pluginGutterMarkers:PluginGutterMarkerRegistry = new PluginGutterMarkerRegistry();
	final pluginResourceDecorations:PluginResourceDecorationRegistry = new PluginResourceDecorationRegistry();
	final pluginStatusItems:PluginStatusRegistry = new PluginStatusRegistry();
	final pluginPanels:PluginPanelRegistry = new PluginPanelRegistry();
	final notifications:NotificationCenter = new NotificationCenter();
	public final panes:Array<UiEditorPane> = [];
	final sideBySidePairs:Array<ScmSideBySidePair> = [];
	public var activePane(default, null):UiEditorPane;
	var notifiedActiveIdentity:Null<String>;
	var nextPaneId:Int = 1;
	var nextScmDiffPairId:Int = 1;
	var pendingEditorFocus:Bool = false;
	var tabList(get, never):Array<UiDocumentView>;
	function get_tabList():Array<UiDocumentView> return activePane.tabs;
	public var tabs(get, never):Array<UiDocumentView>;
	public var activeIndex(get, set):Int;
	function get_activeIndex():Int return activePane.activeIndex;
	function set_activeIndex(value:Int):Int {
		activePane.activeIndex = value;
		notifyActiveTabChanged();
		return value;
	}
	public var fileActions(default, null):Null<FileActions>;
	public var welcomeActions(default, null):Null<WelcomeActions>;
	public var restoreTerminal:Null<(String, String, String, Bool, String, String)->Null<UiTerminalTab>>;
	public var onActiveTabChanged:Null<UiEditorTab->Void>;
	/** Most-recently-active editor tabs for the current context (index 0 is current). */
	var tabHistory:Null<Array<UiContextLayout.UiTabHistoryEntry>>;
	static inline final TAB_HISTORY_LIMIT = 256;
	function history():Array<UiContextLayout.UiTabHistoryEntry> {
		if (tabHistory == null) tabHistory = [];
		return tabHistory;
	}
	public final panelTerminals:Array<UiTerminalTab> = [];
	public final hiddenTerminals:Array<UiTerminalTab> = [];
	public var activePanelTerminalIndex:Int = -1;

	public function activePanelTerminal():Null<UiTerminalTab>
		return activePanelTerminalIndex >= 0 && activePanelTerminalIndex < panelTerminals.length ?
			panelTerminals[activePanelTerminalIndex] : null;

 public function agentResourceIds():Array<String> {
  var result:Array<String> =[];
  for(pane in panes) for(item in pane.items) {var agent=UiEditorTabs.agent(item);if(agent!=null) result.push(agent.resource);}
  return result;
 }

    public function terminalEditorResourceIds():Array<String> {
        var result:Array<String> = [];
        for (pane in panes) for (item in pane.items) {
            var terminal = UiEditorTabs.terminal(item);
            if (terminal != null) result.push(terminal.resourceId);
        }
        return result;
    }

	public function allTerminalTabs():Array<UiTerminalTab> return collectTerminalTabs([]);

	/** `allTerminalTabs` written into `result`, emptied first: the terminals are polled on every turn, without new lists. */
	public function collectTerminalTabs(result:Array<UiTerminalTab>):Array<UiTerminalTab> {
		result.truncate(0);
		for (terminal in panelTerminals) result.push(terminal);
		for (terminal in hiddenTerminals) result.push(terminal);
		for (pane in panes) for (item in pane.items) {
			var terminal = UiEditorTabs.terminal(item);
			if (terminal != null) result.push(terminal);
		}
		for (state in contextLayouts) {
			for (terminal in state.panelTerminals) if (result.indexOf(terminal) < 0) result.push(terminal);
			for (terminal in state.hiddenTerminals) if (result.indexOf(terminal) < 0) result.push(terminal);
			for (pane in state.panes) for (item in pane.items) {
				var terminal = UiEditorTabs.terminal(item);
				if (terminal != null && result.indexOf(terminal) < 0) result.push(terminal);
			}
		}
		return result;
	}

	/** Every open agent tab across the active panes and warm inactive contexts. */
	public function allAgentTabs():Array<UiAgentTab> {
		var result:Array<UiAgentTab> = [];
		for (pane in panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null && result.indexOf(agent) < 0) result.push(agent);
		}
		for (state in contextLayouts) for (pane in state.panes) for (item in pane.items) {
			var agent = UiEditorTabs.agent(item);
			if (agent != null && result.indexOf(agent) < 0) result.push(agent);
		}
		return result;
	}

	/** Removes a terminal tab from every warm inactive context layout so switching back cannot resurrect a disposed view. */
	public function detachTerminalFromContextLayouts(tab:UiTerminalTab):Void {
		for (state in contextLayouts) {
			var pIdx = state.panelTerminals.indexOf(tab);
			if (pIdx >= 0) {
				state.panelTerminals.splice(pIdx, 1);
				if (pIdx < state.activePanelTerminalIndex) state.activePanelTerminalIndex--;
				else if (pIdx == state.activePanelTerminalIndex) state.activePanelTerminalIndex = Std.int(Math.min(pIdx, state.panelTerminals.length - 1));
			}
			state.hiddenTerminals.remove(tab);
			for (pane in state.panes) for (item in pane.items.copy()) {
				if (UiEditorTabs.terminal(item) != tab) continue;
				var index = tabIndex(pane.items, item); pane.items.splice(index, 1);
				if (pane.activeIndex > index) pane.activeIndex--;
				else if (pane.activeIndex == index) pane.activeIndex = Std.int(Math.min(index, pane.items.length - 1));
			}
		}
	}

	public function terminalNumberInUse(number:Int):Bool {
		var id = "terminal-" + number, title = "Terminal " + number;
		for (terminal in allTerminalTabs()) if (!terminal.disposed && (terminal.id == id || terminal.title == title)) return true;
		for (lines in pendingContextLayouts) for (line in lines) {
			var fields = line.split("\t");
			if (fields.length >= 6 && fields[0] == "X" && (fields[3] == id || fields[4] == title)) return true;
			if (fields.length >= 5 && fields[0] == "Y" && (fields[2] == id || fields[3] == title)) return true;
		}
		return false;
	}

	public function deactivateDocumentFocus():Void focus.activate(null);

	public function focusExplorer():Void {
		pendingEditorFocus = false;
		focus.activate(null);
	}

	var problemActivationHandler:Problem->Void = function(problem) {};
	var buildDiagnosticHandler:BuildDiagnostic->Void = function(diagnostic) {};
	public var currentBuildTitle(default, null):String = "";
	public var currentBuildOutput(default, null):Null<BuildLog>;
	var selectedExplorerPath:Null<String>;

	public final commandView:CommandView = new CommandView();
	var commandPicker:Null<QuickPickView>;
	public var configureKeybinding:Null<String->Void>;

	static inline var LANG_NONE = 0;
	static inline var LANG_INFO = 1;
	static inline var LANG_COMPLETION = 2;
	static inline var LANG_SIGNATURE = 3;
	static inline var COMPLETION_ROW_HEIGHT = CompletionPopupContent.RowHeight;
	static inline var COMPLETION_ROW_GAP = CompletionPopupContent.RowGap;
	static inline var COMPLETION_PADDING = CompletionPopupContent.Padding;
	public var caretRectProvider:Null<Void->Null<Rect>>;
	var languageArea:Null<TextInputArea>;
	var languageDocumentId:Int = -1;
	var languageKind:Int = LANG_NONE;
	var languageInfoText:String = "";
	var languageItems:Array<CompletionItem> = [];
	var languageAccept:CompletionItem->Void = function(item) {};
	var languageSelected:Int = 0;
	final languageScroll = new haxeon.ui.widgets.scroll.ScrollController();
	var languageInput:Null<String->Void>;
	var languageKey:Null<(Int, Int)->Bool>;
	var languageSignature:Null<SignatureHelp>;
	final languageCapture:KeyCaptureView;

	public var zoomedPaneId(default, null):Null<String> = null;
	public var activateSearch:Void->Void = function() {};
	public var captureSidebar:Null<Void->String>;
	public var captureDockLayout:Null<Void->String>;
	public var captureExtraLayout:Null<Void->Array<String>>;
	public var restoreExtraLayout:Null<Array<String>->Void>;
	public var restoreSidebar:Null<Array<String>->Void>;
	public var workspaceSearchQuery(default, null):String = "";
	public var workspaceSearchResults(default, null):Array<SearchMatch> = [];
	var searchSelected:Int = -1;
	public var searchComplete(default, null):Bool = false;
	public var searchCapped(default, null):Bool = false;
	public var searchErrorCount(default, null):Int = 0;

	var scrollSettings:Settings;
	public var scrollbarVisibility(get, never):haxeon.ui.style.StyleEnvironment.ScrollbarVisibility;
	function get_scrollbarVisibility():haxeon.ui.style.StyleEnvironment.ScrollbarVisibility return switch scrollSettings.scrollbarVisibility {
		case "always": haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Always;
		case "hidden": haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Hidden;
		default: haxeon.ui.style.StyleEnvironment.ScrollbarVisibility.Auto;
	};

	public function new(theme:Theme, focus:FocusManager, workspace:Workspace, settings:Settings, requestFrame:Void->Void,
			dockActions:DockActions) {
		this.caretRectProvider = null;
		this.languageArea = null;
		this.theme = theme;
		scrollSettings = settings.copy();
		this.focus = focus;
		this.workspace = workspace;
		this.requestFrame = requestFrame;
		overlayChanged = requestFrame;
		commandView.onChanged = function() overlayChanged();
		this.dockActions = dockActions;
		defaultDockLayout = dockActions.model.defaultRoot.clone();
		activePane = new UiEditorPane("editor");
		panes.push(activePane);
		notifiedActiveIdentity = activeTabIdentity();
		// Completion owns its revision-checked input callback; informational popups
		// dismiss and forward committed text to the active editor.
		languageCapture = new KeyCaptureView(buildLanguagePopupContent(), handleLanguagePopupKey, function(text) {
			if (!handleLanguagePopupText(text)) { dismissLanguagePopup(); textInput(text); }
		}, function(event) {
			dismissLanguagePopup();
			if (activePane.focusTarget != null) dockActions.editorPreedit(activePane.focusTarget, event);
		});
	}

	function get_tabs():Array<UiDocumentView>
		return tabList;

	public function allViews():Array<UiDocumentView> {
		var result:Array<UiDocumentView> = [];
		for (pane in panes) for (view in pane.tabs) result.push(view);
		return result;
	}

	public function paneById(id:String):Null<UiEditorPane> {
		for (pane in panes) if (pane.id == id) return pane;
		return null;
	}

	public function dispose():Void {
		for (state in contextLayouts) {
			for (terminal in state.panelTerminals.concat(state.hiddenTerminals)) terminal.dispose();
			for (pane in state.panes) for (item in pane.items) UiEditorTabs.dispose(item);
		}
		contextLayouts.clear(); pendingContextLayouts.clear(); contextDocumentRefs.clear(); contextResolver = null;
		for (terminal in hiddenTerminals) terminal.dispose();
		hiddenTerminals.truncate(0);
		for (terminal in panelTerminals) terminal.dispose();
		panelTerminals.truncate(0);
		for (pane in panes) {
			for (item in pane.items) UiEditorTabs.dispose(item);
			pane.items.truncate(0);
			pane.activeIndex = -1;
		}
	}

	function createRegisteredEditorPane():UiEditorPane {
		var created = new UiEditorPane("editor-pane-" + nextPaneId++);
		dockActions.model.register(new DockPanelDescriptor(created.id, "Editor", false, true, null,
			haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content,
			new haxeon.ui.docking.DockNode.DockPanelGrouping("editors", false)));
		return created;
	}

	public function splitActive(kind:LayoutKind, ?newFirst:Bool):Bool {
		if (kind == LayoutKind.Leaf) return false;
		clearZoom();
		var first = newFirst == true;
		var sourcePane = activePane;
		var source = activeView();
		var sourceTab = activeTab();
		var created = createRegisteredEditorPane();
		var zone = kind == LayoutKind.Horizontal ?
			(first ? DockDropZone.Left : DockDropZone.Right) :
			(first ? DockDropZone.Top : DockDropZone.Bottom);
		if (!dockActions.model.dock(created.id, sourcePane.id, zone)) {
			dockActions.model.unregister(created.id);
			return false;
		}
		if (source != null) {
			var selection = new BufferSelection();
			selection.restoreSnapshot(source.document.buffer, source.selection.snapshot(), false);
			created.items.push(UiEditorTab.Document(new UiDocumentView(source.document, selection, scrollSettings)));
			created.activeIndex = 0;
		} else if (sourceTab != null && sourcePane.items.length > 1) {
			clearPreviewFlag(sourceTab);
			sourcePane.items.splice(sourcePane.activeIndex, 1);
			sourcePane.activeIndex = sourcePane.items.length == 0 ? -1 : Std.int(Math.min(sourcePane.activeIndex, sourcePane.items.length - 1));
			sourcePane.focusTarget = null;
			created.items.push(sourceTab);
			created.activeIndex = 0;
		}
		panes.push(created);
		activatePane(created);
		return true;
	}

	public function activeView():Null<UiDocumentView>
		return activePane.activeView();

	public function activeTab():Null<UiEditorTab> return activePane.activeTab();

	function activeTabIdentity():Null<String> {
		var tab = activeTab();
		return tab == null ? null : contextKey + "|" + activePane.id + "|" + UiEditorTabs.key(tab);
	}

	function recordActiveTabHistory():Void {
		var tab = activeTab();
		if (tab == null) return;
		var list = history();
		var key = UiEditorTabs.key(tab);
		var paneId = activePane.id;
		var i = list.length;
		while (i-- > 0) {
			if (list[i].key == key && list[i].paneId == paneId) list.splice(i, 1);
		}
		list.unshift({paneId: paneId, key: key});
		if (list.length > TAB_HISTORY_LIMIT) list.truncate(TAB_HISTORY_LIMIT);
	}

	function notifyActiveTabChanged():Void {
		recordActiveTabHistory();
		var identity = activeTabIdentity();
		if (identity == notifiedActiveIdentity) return;
		notifiedActiveIdentity = identity;
		if (onActiveTabChanged != null) onActiveTabChanged(activeTab());
	}

	/** Most recently active open tabs in the current workspace (excluding the currently active tab), for Quick Open (`Ctrl+P`).
		Pass `limit <= 0` for all open tabs, or a positive `limit` to cap the result. */
	public function recentOpenTabs(limit:Int = 0):Array<{paneId:String, key:String, tab:UiEditorTab}> {
		var result:Array<{paneId:String, key:String, tab:UiEditorTab}> = [];
		var unlimited = limit <= 0;
		var currentTab = activeTab();
		var currentKey = currentTab == null ? null : UiEditorTabs.key(currentTab);
		var currentPaneId = activePane.id;
		var seenKeys:Map<String, Bool> = [];
		inline function tryAdd(paneId:String, key:String, tab:UiEditorTab):Bool {
			if (!unlimited && result.length >= limit) return false;
			if (currentKey != null && key == currentKey && paneId == currentPaneId) return false;
			var unique = paneId + "\t" + key;
			if (seenKeys.exists(unique) || seenKeys.exists(key)) return false;
			seenKeys.set(unique, true);
			seenKeys.set(key, true);
			result.push({paneId: paneId, key: key, tab: tab});
			return true;
		}
		function findTabInPane(paneId:String, key:String):Null<UiEditorTab> {
			var pane = paneById(paneId);
			if (pane != null) for (item in pane.items) if (UiEditorTabs.key(item) == key) return item;
			return null;
		}
		for (entry in history()) {
			if (!unlimited && result.length >= limit) break;
			var tab = findTabInPane(entry.paneId, entry.key);
			if (tab != null) {
				tryAdd(entry.paneId, entry.key, tab);
				continue;
			}
			// Tab may have moved to another pane via drag/split.
			for (pane in panes) {
				var found = false;
				for (item in pane.items) if (UiEditorTabs.key(item) == entry.key) {
					tryAdd(pane.id, entry.key, item);
					found = true;
					break;
				}
				if (found) break;
			}
		}
		// Fallback for restored/background tabs not yet visited in this session: prefer active pane neighbors first.
		if (unlimited || result.length < limit) {
			var i = activePane.items.length;
			while (i-- > 0 && (unlimited || result.length < limit)) {
				var item = activePane.items[i];
				tryAdd(activePane.id, UiEditorTabs.key(item), item);
			}
			for (pane in panes) {
				if (pane == activePane || (!unlimited && result.length >= limit)) continue;
				var j = pane.items.length;
				while (j-- > 0 && (unlimited || result.length < limit)) {
					var item = pane.items[j];
					tryAdd(pane.id, UiEditorTabs.key(item), item);
				}
			}
		}
		return result;
	}

	/** Activates a tab identified by `(paneId, key)` (falling back to any pane holding `key` if moved). */
	public function activateRecentTab(paneId:String, key:String):Bool {
		var pane = paneById(paneId);
		if (pane != null) for (item in pane.items) if (UiEditorTabs.key(item) == key) {
			activateEditorTab(key, pane.id, true);
			return true;
		}
		for (candidate in panes) for (item in candidate.items) if (UiEditorTabs.key(item) == key) {
			activateEditorTab(key, candidate.id, true);
			return true;
		}
		return false;
	}
	public function canCloseActiveTab():Bool return activeTab() != null;

	public function terminalPaneFor(terminal:UiTerminalTab):Null<UiEditorPane> {
		for (pane in panes) for (item in pane.items)
			if (UiEditorTabs.terminal(item) == terminal) return pane;
		return null;
	}

	public function attachSettings(tab:UiSettingsTab):Void {
		for (pane in panes) for (item in pane.items) if (UiEditorTabs.settings(item) != null) {
			activateEditorTab(UiSettingsTab.KEY, pane.id); return;
		}
		activePane.items.push(UiEditorTab.Settings(tab));
		activateEditorTab(UiSettingsTab.KEY, activePane.id);
	}

	public function attachSmartLog(tab:UiSmartLogTab):Void {
		for (pane in panes) for (item in pane.items) if (UiEditorTabs.smartLog(item) != null) {
			activateEditorTab(UiSmartLogTab.KEY, pane.id); return;
		}
		activePane.items.push(UiEditorTab.SmartLog(tab));
		activateEditorTab(UiSmartLogTab.KEY, activePane.id);
	}

 public function attachAgent(agent:UiAgentTab):Void {
  for(pane in panes) for(item in pane.items) {var a=UiEditorTabs.agent(item);if(a!=null&&a.id==agent.id) {activateEditorTab("agent:"+a.id,pane.id);return;}}
  activePane.items.push(UiEditorTab.Agent(agent));activateEditorTab("agent:"+agent.id,activePane.id);
 }

 public function closeAgentTabs(resource:String, workspaceRoot:String):Void {
  for(state in contextLayouts) for(pane in state.panes) for(item in pane.items.copy()) {
   var agent=UiEditorTabs.agent(item);
   if(agent==null||agent.resource!=resource||agent.workspaceRoot!=workspaceRoot) continue;
   var index=tabIndex(pane.items,item);pane.items.splice(index,1);UiEditorTabs.dispose(item);
   if(pane.activeIndex>index) pane.activeIndex--;
   else if(pane.activeIndex==index) pane.activeIndex=Std.int(Math.min(index,pane.items.length-1));
  }
  var targets:Array<{var item:UiEditorTab; var paneId:String;}> = [];
  for(pane in panes) for(item in pane.items) {
   var agent=UiEditorTabs.agent(item);
   if(agent!=null&&agent.resource==resource&&agent.workspaceRoot==workspaceRoot) targets.push({item:item,paneId:pane.id});
  }
  for(target in targets) closeTab(target.item,target.paneId,true);
 }

 public var restoreAgent:Null<(String,String,String,String)->UiAgentTab>;

	public function attachTerminal(terminal:UiTerminalTab):Void {
        hiddenTerminals.remove(terminal);
        var panelIndex = panelTerminals.indexOf(terminal);
        if (panelIndex >= 0) {
            panelTerminals.splice(panelIndex, 1);
            if (panelIndex < activePanelTerminalIndex) activePanelTerminalIndex--;
            else activePanelTerminalIndex = Std.int(Math.min(activePanelTerminalIndex, panelTerminals.length - 1));
        }
		var pane = terminalPaneFor(terminal);
		if (pane == null) { pane = activePane; pane.items.push(UiEditorTab.Terminal(terminal)); }
		activateEditorTab("terminal:" + terminal.id, pane.id);
	}

	public function detachTerminal(terminal:UiTerminalTab):Bool {
		var pane = terminalPaneFor(terminal);
		if (pane == null) return false;
		for (index in 0...pane.items.length) if (UiEditorTabs.terminal(pane.items[index]) == terminal) {
			var wasActive = pane == activePane && pane.activeIndex == index;
			pane.items.splice(index, 1);
			if (pane.activeIndex > index) pane.activeIndex--;
			else if (pane.activeIndex == index) pane.activeIndex = Std.int(Math.min(index, pane.items.length - 1));
			if (pane == activePane) {
				focus.activate(activeView());
				if (wasActive) activeIndex = pane.activeIndex;
			}
			requestFrame();
			return true;
		}
		return false;
	}

	public function activateEditorTab(key:String, paneId:String, focusEditor:Bool = true):Void {
		var pane = paneById(paneId);
		if (pane == null) return;
		for (index in 0...pane.items.length) if (UiEditorTabs.key(pane.items[index]) == key) {
			activePane = pane;
			dockActions.model.activate(pane.id);
			setActiveIndex(index, focusEditor);
			if (focusEditor) pendingEditorFocus = true;
			return;
		}
	}

	public function activateWorkspaceFile(scope:String, root:String, path:String, makeSticky:Bool, focusEditor:Bool = true):Bool {
		var file = workspaceFile(scope, root, path);
		if (file == null) return false;
		if (makeSticky) file.preview = false;
		for (pane in panes) for (item in pane.items) if (UiEditorTabs.workspaceFile(item) == file) {
			activateEditorTab(file.id, pane.id, focusEditor);
			return true;
		}
		return false;
	}

	public function workspaceFile(scope:String, root:String, path:String):Null<UiWorkspaceFileTab> {
		for (pane in panes) for (item in pane.items) {
			var file = UiEditorTabs.workspaceFile(item);
			if (file != null && file.scope == scope && file.root == root && file.path == path) return file;
		}
		return null;
	}

	/**
		Keeps the workspace's file tabs on the folder they were opened from when root ids change. `rootFor` gets a tab's
		folder (its scope) and answers the root id that folder is served under now, `null` when it was detached (the tab
		closes), or `""` when nothing is known (the tab stays as it is).
	**/
	public function reconcileWorkspaceFiles(workspaceId:String, rootFor:String->Null<String>):Void {
		var closing:Array<{item:UiEditorTab, paneId:String}> = [];
		for (pane in panes) for (item in pane.items) {
			var file = UiEditorTabs.workspaceFile(item);
			if (file == null || file.workspace != workspaceId) continue;
			var id = rootFor(file.scope);
			if (id == null) closing.push({item: item, paneId: pane.id});
			else if (id.length > 0 && id != file.root) file.rekey(id);
		}
		for (target in closing) closeTab(target.item, target.paneId, true);
		if (closing.length > 0) requestFrame();
	}

	public function canOpenWorkspaceFile(scope:String, root:String, path:String, sizeBytes:Int):Bool {
		if (sizeBytes < 0 || sizeBytes > WorkspaceFileReader.MAX_PREVIEW_BYTES) return false;
		var count = 0, totalBytes = 0;
		for (pane in panes) for (item in pane.items) {
			var file = UiEditorTabs.workspaceFile(item);
			if (file == null || file.scope == scope && file.root == root && file.path == path) continue;
			count++;
			totalBytes += file.sizeBytes;
		}
		return count < MAX_WORKSPACE_FILE_TABS && totalBytes + sizeBytes <= MAX_WORKSPACE_FILE_BYTES;
	}

	static inline final MAX_WORKSPACE_FILE_TABS = 24;
	static inline final MAX_WORKSPACE_FILE_BYTES = 33554432;

	public function openWorkspaceFile(file:UiWorkspaceFileTab, preview:Bool, focusEditor:Bool = true):UiWorkspaceFileTab {
		for (pane in panes) for (index in 0...pane.items.length) {
			var existing = UiEditorTabs.workspaceFile(pane.items[index]);
			if (existing == null || existing.id != file.id) continue;
			file.preview = preview && existing.preview;
			if (!preview) file.preview = false;
			pane.items[index] = UiEditorTab.WorkspaceFile(file);
			activateEditorTab(file.id, pane.id, focusEditor);
			requestFrame();
			return file;
		}
		var insertion = removePreviewTab(activePane);
		file.preview = preview;
		activePane.items.insert(insertion, UiEditorTab.WorkspaceFile(file));
		setActiveIndex(insertion, focusEditor);
		return file;
	}

	/** Replaces a refreshed snapshot only while the exact old tab is still open. */
	public function replaceWorkspaceFileSnapshot(previous:UiWorkspaceFileTab, updated:UiWorkspaceFileTab):Bool {
		for (pane in panes) for (index in 0...pane.items.length) {
			var existing = UiEditorTabs.workspaceFile(pane.items[index]);
			if (existing == null || existing != previous) continue;
			updated.preview = existing.preview;
			pane.items[index] = UiEditorTab.WorkspaceFile(updated);
			requestFrame();
			return true;
		}
		return false;
	}

	public function hasWorkspaceFile(file:UiWorkspaceFileTab):Bool {
		for (pane in panes) for (item in pane.items)
			if (UiEditorTabs.workspaceFile(item) == file) return true;
		return false;
	}

	public function markWorkspaceFilesChanged(scope:String, root:String):Void {
		var changed = false;
		for (pane in panes) for (item in pane.items) {
			var file = UiEditorTabs.workspaceFile(item);
			if (file != null && file.scope == scope && file.root == root && !file.diskChanged) {
				file.diskChanged = true;
				changed = true;
			}
		}
		if (changed) requestFrame();
	}

	public function keepWorkspaceFile(file:UiWorkspaceFileTab):Void {
		file.preview = false;
		requestFrame();
	}

	function removePreviewTab(pane:UiEditorPane):Int {
		for (index in 0...pane.items.length) {
			var item = pane.items[index];
			var documentView = UiEditorTabs.document(item);
			if (documentView != null && documentView.preview) {
				if (documentView.document.dirty) { documentView.preview = false; continue; }
				pane.items.splice(index, 1);
				documentView.dispose();
				var shared = false;
				for (other in retainedViews()) if (other.document == documentView.document) shared = true;
				if (pendingDocument(documentView.document)) shared = true;
				if (!shared) workspace.documents.close(documentView.document, true);
				return index;
			}
			var unsupported = UiEditorTabs.unsupportedFile(item);
			if (unsupported != null && unsupported.preview) {
				pane.items.splice(index, 1); return index;
			}
			var image = UiEditorTabs.image(item);
			if (image != null && image.preview) {
				pane.items.splice(index, 1);
				image.dispose();
				return index;
			}
			var workspaceFile = UiEditorTabs.workspaceFile(item);
			if (workspaceFile != null && workspaceFile.preview) {
				pane.items.splice(index, 1);
				UiEditorTabs.dispose(item);
				return index;
			}
		}
		return pane.items.length;
	}

	public function switchActiveTab(delta:Int):Bool {
		if (activePane.items.length == 0) return false;
		var count = activePane.items.length;
		setActiveIndex((activeIndex + delta % count + count) % count);
		pendingEditorFocus = true;
		return true;
	}

	public function activeDocument():Null<Document> {
		var view = activeView();
		return view == null ? null : view.document;
	}

	function setActiveIndex(index:Int, focusEditor:Bool = true):Void {
		activeIndex = index;
		if (focusEditor) focus.activate(activeView());
		requestFrame();
	}

	/** Called by `ExosuitApp`'s `Tabs` widget when the user clicks a different tab. */
	public function activateTab(document:Document, ?paneId:String):Void {
		if (paneId != null) {
			var pane = paneById(paneId);
			if (pane == null) return;
			activePane = pane;
			dockActions.model.activate(pane.id);
		}
		for (index in 0...activePane.items.length) {
			var view = UiEditorTabs.document(activePane.items[index]);
			if (view != null && view.document == document) {
				setActiveIndex(index);
				return;
			}
		}
	}


	public function setSelectedExplorerPath(path:Null<String>):Void
		selectedExplorerPath = path;

	// -- core.WorkbenchHost: shared state --

	public function getTheme():Theme return theme;
	public function getProblems():ProblemRegistry return problems;
	public function getPluginDecorations():PluginDecorationRegistry return pluginDecorations;
	public function getPluginGutterMarkers():PluginGutterMarkerRegistry return pluginGutterMarkers;
	public function getResourceDecorations():PluginResourceDecorationRegistry return pluginResourceDecorations;
	public function getPluginStatusItems():PluginStatusRegistry return pluginStatusItems;
	public function getPluginPanels():PluginPanelRegistry return pluginPanels;
	public function getNotifications():NotificationCenter return notifications;
	public var moveExplorerSelection:Int->Bool = function(delta) return false;
	public var activateExplorerSelection:Void->Bool = function() return false;
	public function sidebarMove(delta:Int):Bool return moveExplorerSelection(delta);
	public function sidebarActivate():Bool return activateExplorerSelection();

	// -- core.WorkbenchHost: command-view / confirmations --

	public function openCommandView(provider:CommandViewProvider):Void {
		commandViewOpens++;
		commandView.open(provider);
		commandPicker = new QuickPickView(commandView, provider, function() {
			commandView.close(true);
			closeCommandView();
		}, function() overlayChanged(), configureKeybinding);
		requestFrame();
	}

	public function closeCommandView():Void {
		commandView.close();
		commandPicker = null;
		pendingEditorFocus = true;
		requestFrame();
	}

	public function isCommandViewActive():Bool return commandView.active;

	public function commandViewKeyPressed(key:Int, modifiers:Int):Bool {
		var handled = commandView.keyPressed(key, modifiers);
		if (handled) {
			if (!commandView.active) closeCommandView();
			else requestFrame();
		}
		return handled;
	}

	public function commandViewTextInput(text:String):Void {
		commandView.textInput(text);
		requestFrame();
	}

	// -- core.WorkbenchHost: focus & navigation requests --

	public function editorResolved(paneId:String, bounds:Rect, target:NodeId):Void {
		var pane = paneById(paneId);
		if (pane == null) return;
		pane.bounds = bounds;
		pane.focusTarget = target;
		if (pendingEditorFocus && pane == activePane) {
			pendingEditorFocus = false;
			dockActions.focusEditor(target);
		}
	}

	/** Updates a pane's outer layout bounds without disturbing its inner focus target (covers Agent, SmartLog, Welcome, etc.). */
	public function paneBoundsResolved(paneId:String, bounds:Rect):Void {
		var pane = paneById(paneId);
		if (pane != null) pane.bounds = bounds;
	}

	function activatePane(pane:UiEditorPane):Void {
		if (zoomedPaneId != null && zoomedPaneId != pane.id) zoomedPaneId = null;
		activePane = pane;
		dockActions.model.activate(pane.id);
		focus.activate(activeView());
		notifyActiveTabChanged();
		pendingEditorFocus = true;
		if (pane.focusTarget != null) dockActions.focusEditor(pane.focusTarget);
		requestFrame();
	}

	/** Focuses an editor pane by id without disturbing an already-active pane's inner widget focus. */
	public function focusPaneById(paneId:String):Bool {
		var pane = paneById(paneId);
		if (pane == null) return false;
		if (pane == activePane) {
			if (dockActions.model.activePanelId != pane.id) dockActions.model.activate(pane.id);
			return true;
		}
		activatePane(pane);
		return true;
	}

	/** Cycles focus across open editor split panes. */
	public function focusNextPane(delta:Int = 1):Bool {
		if (panes.length <= 1) return false;
		var idx = panes.indexOf(activePane);
		if (idx < 0) idx = 0;
		var next = ((idx + delta) % panes.length + panes.length) % panes.length;
		activatePane(panes[next]);
		return true;
	}

	/** Swaps the active editor pane with its spatial neighbor in `(horizontal, vertical)`. */
	public function swapPane(horizontal:Int, vertical:Int):Bool {
		var target = neighboringPane(horizontal, vertical);
		if (target == null) return false;
		clearZoom();
		if (!dockActions.model.swap(activePane.id, target.id)) return false;
		requestFrame();
		return true;
	}

	/** Rebalances split ratios among editor panes without resizing sidebars or tool panels. */
	public function equalizeSplits():Bool {
		if (!dockActions.model.equalize(function(id) return paneById(id) != null)) return false;
		requestFrame();
		return true;
	}

	/** Toggles maximizing the active editor pane across the dock workspace (tmux zoom). */
	public function toggleZoomPane():Bool {
		return setZoomPane(zoomedPaneId == null);
	}

	/** Explicitly sets or clears pane zoom for the active editor pane. */
	public function setZoomPane(zoomed:Bool):Bool {
		if (!zoomed) {
			if (zoomedPaneId == null) return false;
			zoomedPaneId = null;
			requestFrame();
			return true;
		}
		if (!dockActions.model.isOpen(activePane.id)) return false;
		if (zoomedPaneId == activePane.id) return false;
		zoomedPaneId = activePane.id;
		requestFrame();
		return true;
	}

	public function clearZoom():Void {
		zoomedPaneId = null;
	}

	/** Safely closes the active split pane by moving its remaining tabs into a surviving pane first. */
	public function collapseActivePane():Bool {
		if (panes.length <= 1) return false;
		var source = activePane;
		var target = neighboringPane(-1, 0);
		if (target == null) target = neighboringPane(1, 0);
		if (target == null) target = neighboringPane(0, -1);
		if (target == null) target = neighboringPane(0, 1);
		if (target == null) for (pane in panes) if (pane != source) { target = pane; break; }
		if (target == null) return false;
		clearZoom();
		var moving = source.items.copy();
		source.items.truncate(0);
		source.activeIndex = -1;
		for (item in moving) insertTransferredTab(item, target, null, true);
		panes.remove(source);
		dockActions.model.unregister(source.id);
		target.focusTarget = null;
		activatePane(target);
		return true;
	}

	function neighboringPane(horizontal:Int, vertical:Int):Null<UiEditorPane> {
		var source = activePane.bounds;
		if (source == null || (horizontal == 0 && vertical == 0)) return null;
		var best:Null<UiEditorPane> = null, bestScore:Float = Math.POSITIVE_INFINITY;
		for (pane in panes) {
			var bounds = pane.bounds;
			if (pane == activePane || bounds == null || !dockActions.model.isOpen(pane.id)) continue;
			var dx = bounds.x + bounds.width / 2.0 - source.x - source.width / 2.0;
			var dy = bounds.y + bounds.height / 2.0 - source.y - source.height / 2.0;
			if (horizontal < 0 && dx >= 0 || horizontal > 0 && dx <= 0 ||
				vertical < 0 && dy >= 0 || vertical > 0 && dy <= 0) continue;
			var primary = horizontal == 0 ? Math.abs(dy) : Math.abs(dx);
			var secondary = horizontal == 0 ? Math.abs(dx) : Math.abs(dy);
			var score = primary * 10000.0 + secondary;
			if (score < bestScore) { bestScore = score; best = pane; }
		}
		return best;
	}

	public function focusPane(horizontal:Int, vertical:Int):Bool {
		var target = neighboringPane(horizontal, vertical);
		if (target == null) return false;
		activatePane(target);
		return true;
	}

	static function clearPreviewFlag(item:UiEditorTab):Void {
		var movingUnsupported = UiEditorTabs.unsupportedFile(item);
		if (movingUnsupported != null) movingUnsupported.preview = false;
		var movingImage = UiEditorTabs.image(item);
		if (movingImage != null) movingImage.preview = false;
		var movingDocument = UiEditorTabs.document(item);
		if (movingDocument != null) movingDocument.preview = false;
		var movingWorkspaceFile = UiEditorTabs.workspaceFile(item);
		if (movingWorkspaceFile != null) movingWorkspaceFile.preview = false;
	}

	static function insertTransferredTab(moving:UiEditorTab, target:UiEditorPane, ?targetTabKey:String, after:Bool = true):Void {
		clearPreviewFlag(moving);
		var duplicate = -1;
		var documentView = UiEditorTabs.document(moving);
		if (documentView != null) for (index in 0...target.items.length) {
			var candidate = UiEditorTabs.document(target.items[index]);
			if (candidate != null && candidate.document == documentView.document && candidate.diffDocument == documentView.diffDocument) {
				candidate.preview = false; duplicate = index; break;
			}
		}
		var movingImage = UiEditorTabs.image(moving);
		if (duplicate < 0 && movingImage != null) for (index in 0...target.items.length) {
			var candidate = UiEditorTabs.image(target.items[index]);
			if (candidate != null && candidate.id == movingImage.id) { candidate.preview = false; duplicate = index; break; }
		}
		var movingUnsupported = UiEditorTabs.unsupportedFile(moving);
		if (duplicate < 0 && movingUnsupported != null) for (index in 0...target.items.length) {
			var candidate = UiEditorTabs.unsupportedFile(target.items[index]);
			if (candidate != null && candidate.file.path == movingUnsupported.file.path) { candidate.preview = false; duplicate = index; break; }
		}
		var movingMarkdown = UiEditorTabs.markdownPreview(moving);
		if (duplicate < 0 && movingMarkdown != null) for (index in 0...target.items.length) {
			var candidate = UiEditorTabs.markdownPreview(target.items[index]);
			if (candidate != null && candidate.id == movingMarkdown.id) { duplicate = index; break; }
		}
		var movingSettings = UiEditorTabs.settings(moving);
		if (duplicate < 0 && movingSettings != null) for (index in 0...target.items.length) {
			if (UiEditorTabs.settings(target.items[index]) != null) { duplicate = index; break; }
		}
		var movingSmartLog = UiEditorTabs.smartLog(moving);
		if (duplicate < 0 && movingSmartLog != null) for (index in 0...target.items.length) {
			if (UiEditorTabs.smartLog(target.items[index]) != null) { duplicate = index; break; }
		}
		if (duplicate >= 0) {
			UiEditorTabs.dispose(moving);
			target.activeIndex = duplicate;
			return;
		}
		var insertAt = target.items.length;
		if (targetTabKey != null) {
			for (index in 0...target.items.length) {
				if (UiEditorTabs.key(target.items[index]) == targetTabKey) {
					insertAt = after ? index + 1 : index;
					break;
				}
			}
		}
		target.items.insert(insertAt, moving);
		target.activeIndex = insertAt;
	}

	/** Moves any tab (document, terminal, agent chat, markdown, SmartLog, image, etc.) from `sourcePaneId` into `targetPaneId`, auto-collapsing empty secondary panes. */
	public function moveTabToPane(sourcePaneId:String, key:String, targetPaneId:String, ?targetTabKey:String, after:Bool = true):Bool {
		var source = paneById(sourcePaneId), target = paneById(targetPaneId);
		if (source == null || target == null || source == target) return false;
		var from = -1;
		for (index in 0...source.items.length) if (UiEditorTabs.key(source.items[index]) == key) { from = index; break; }
		if (from < 0) return false;
		var moving = source.items.splice(from, 1)[0];
		if (from < source.activeIndex) source.activeIndex--;
		else if (from == source.activeIndex) {
			source.activeIndex = source.items.length == 0 ? -1 : Std.int(Math.min(from, source.items.length - 1));
			source.focusTarget = null;
		}
		insertTransferredTab(moving, target, targetTabKey, after);
		target.focusTarget = null;
		if (source.items.length == 0 && panes.length > 1) closePane(source.id, true);
		activatePane(target);
		return true;
	}

	/** Moves a tab into a newly created split pane docked onto `targetPaneId` (or the outer workspace edge when `outer` is true). */
	public function moveTabToNewSplit(sourcePaneId:String, key:String, targetPaneId:String, zone:DockDropZone, outer:Bool = false):Bool {
		if (zone == null) return false;
		switch (zone) {
			case null: return false;
			case Left | Right | Top | Bottom:
			case Center | TabBefore | TabAfter: return false;
		}
		var source = paneById(sourcePaneId);
		if (source == null) return false;
		var from = -1;
		for (index in 0...source.items.length) if (UiEditorTabs.key(source.items[index]) == key) { from = index; break; }
		if (from < 0) return false;
		if (outer) {
			if (panes.length <= 1 && source.items.length <= 1) return false;
		} else {
			if (!dockActions.model.isOpen(targetPaneId)) return false;
			if (source.id == targetPaneId && source.items.length <= 1) return false;
		}
		clearZoom();
		var created = createRegisteredEditorPane();
		var docked = outer ? dockActions.model.dockOuter(created.id, zone) : dockActions.model.dock(created.id, targetPaneId, zone);
		if (!docked) {
			dockActions.model.unregister(created.id);
			return false;
		}
		panes.push(created);
		return moveTabToPane(source.id, key, created.id);
	}

	/** Moves the active tab into a newly created split in `zone` (or along the outer edge). */
	public function moveActiveTabToNewSplit(zone:DockDropZone, outer:Bool = false):Bool {
		var tab = activeTab();
		if (tab == null) return false;
		return moveTabToNewSplit(activePane.id, UiEditorTabs.key(tab), activePane.id, zone, outer);
	}

	public function moveActiveTab(horizontal:Int, vertical:Int):Bool {
		var target = neighboringPane(horizontal, vertical), moving = activeTab();
		if (target == null || moving == null) return false;
		return moveTabToPane(activePane.id, UiEditorTabs.key(moving), target.id);
	}

	/** Finds any open editor/terminal/agent tab by its stable key across all panes. */
	public function findTabByKey(key:String):Null<{pane:UiEditorPane, index:Int, item:UiEditorTab}> {
		for (pane in panes) for (index in 0...pane.items.length) {
			if (UiEditorTabs.key(pane.items[index]) == key) return {pane: pane, index: index, item: pane.items[index]};
		}
		return null;
	}

	/**
		Tiles `tabKeys` across split panes:
		- `"stack"` (default): `tabKeys[0]` on the left, up to `maxSplits - 1` children stacked vertically on the right;
		  any remaining children tab into the bottom-right pane.
		- `"grid"`: balanced 2x2 grid up to `maxSplits` splits; overflow children tab into the last pane.
	**/
	public function tileTabs(tabKeys:Array<String>, mode:String = "stack", maxSplits:Int = 4):Bool {
		var unique:Array<String> = [];
		for (key in tabKeys) if (unique.indexOf(key) < 0 && findTabByKey(key) != null) unique.push(key);
		if (unique.length < 2) return false;
		var cap = maxSplits < 2 ? 2 : (maxSplits > 8 ? 8 : maxSplits);
		clearZoom();
		var mainFound = findTabByKey(unique[0]);
		if (mainFound == null) return false;
		var mainPane = mainFound.pane;
		mainPane.activeIndex = mainFound.index;
		var children = unique.slice(1);
		// Respect cap across existing non-tiled panes that will survive.
		var survivingOtherPanes = 0;
		for (pane in panes) {
			if (pane == mainPane) continue;
			var hasUnrelated = false;
			for (item in pane.items) if (unique.indexOf(UiEditorTabs.key(item)) < 0) { hasUnrelated = true; break; }
			if (hasUnrelated) survivingOtherPanes++;
		}
		var effectiveCap = Std.int(Math.max(2, cap - survivingOtherPanes));
		var targetPanes:Array<UiEditorPane> = [];
		if (mode == "grid" && children.length >= 2 && effectiveCap >= 3) {
			var slots = Std.int(Math.min(unique.length, effectiveCap));
			var rightTop = createRegisteredEditorPane();
			if (!dockActions.model.dock(rightTop.id, mainPane.id, DockDropZone.Right)) {
				dockActions.model.unregister(rightTop.id);
				return false;
			}
			panes.push(rightTop);
			targetPanes.push(rightTop);
			if (slots >= 3) {
				var leftBottom = createRegisteredEditorPane();
				if (dockActions.model.dock(leftBottom.id, mainPane.id, DockDropZone.Bottom)) {
					panes.push(leftBottom);
					targetPanes.push(leftBottom);
				} else dockActions.model.unregister(leftBottom.id);
			}
			if (slots >= 4) {
				var rightBottom = createRegisteredEditorPane();
				if (dockActions.model.dock(rightBottom.id, rightTop.id, DockDropZone.Bottom)) {
					panes.push(rightBottom);
					targetPanes.push(rightBottom);
				} else dockActions.model.unregister(rightBottom.id);
			}
			var extra = slots - 4;
			var anchor = targetPanes[targetPanes.length - 1];
			while (extra-- > 0) {
				var nextPane = createRegisteredEditorPane();
				if (dockActions.model.dock(nextPane.id, anchor.id, DockDropZone.Bottom)) {
					panes.push(nextPane);
					targetPanes.push(nextPane);
					anchor = nextPane;
				} else {
					dockActions.model.unregister(nextPane.id);
					break;
				}
			}
		} else {
			var rightCount = Std.int(Math.min(children.length, effectiveCap - 1));
			var anchor = mainPane;
			for (i in 0...rightCount) {
				var created = createRegisteredEditorPane();
				var zone = i == 0 ? DockDropZone.Right : DockDropZone.Bottom;
				if (!dockActions.model.dock(created.id, anchor.id, zone)) {
					dockActions.model.unregister(created.id);
					if (i == 0) return false;
					break;
				}
				panes.push(created);
				targetPanes.push(created);
				anchor = created;
			}
		}
		if (targetPanes.length == 0) return false;
		for (i in 0...children.length) {
			var childKey = children[i];
			var dest = targetPanes[i < targetPanes.length ? i : targetPanes.length - 1];
			var located = findTabByKey(childKey);
			if (located == null) continue;
			if (located.pane != dest) {
				var src = located.pane;
				var moving = src.items.splice(located.index, 1)[0];
				if (located.index < src.activeIndex) src.activeIndex--;
				else if (located.index == src.activeIndex) {
					src.activeIndex = src.items.length == 0 ? -1 : Std.int(Math.min(located.index, src.items.length - 1));
					src.focusTarget = null;
				}
				insertTransferredTab(moving, dest, null, true);
				if (src.items.length == 0 && src != mainPane && targetPanes.indexOf(src) < 0 && panes.length > 1)
					closePane(src.id, true);
			}
		}
		// Ensure main tab is active in mainPane, and each child pane shows its first assigned child.
		var refreshedMain = findTabByKey(unique[0]);
		if (refreshedMain != null) refreshedMain.pane.activeIndex = refreshedMain.index;
		for (pane in targetPanes) if (pane.items.length > 0 && pane.activeIndex < 0) pane.activeIndex = 0;
		dockActions.model.equalize(function(id) return paneById(id) != null);
		activatePane(mainPane);
		return true;
	}

	/** Structured layout summary for `exosuit.layout.get` control RPCs. */
	public function paneLayoutSummary():Dynamic {
		var paneList:Array<Dynamic> = [];
		for (pane in panes) {
			var tabList:Array<Dynamic> = [];
			for (index in 0...pane.items.length) {
				var item = pane.items[index];
				tabList.push({
					key: UiEditorTabs.key(item),
					active: index == pane.activeIndex
				});
			}
			paneList.push({
				id: pane.id,
				active: pane == activePane,
				tabs: tabList
			});
		}
		return {
			activePaneId: activePane.id,
			zoomedPaneId: zoomedPaneId,
			openPanels: dockActions.model.root.panelIds(),
			panes: paneList,
			dock: dockActions.model.snapshotJson()
		};
	}

	/** A tab dragged onto another tab of its pane takes that tab's place; the others keep their order. */
	public function moveEditorTab(paneId:String, key:String, targetKey:String, ?after:Bool):Bool {
		var pane = paneById(paneId);
		if (pane == null || key == targetKey) return false;
		var from = -1, to = -1;
		for (index in 0...pane.items.length) {
			var itemKey = UiEditorTabs.key(pane.items[index]);
			if (itemKey == key) from = index;
			if (itemKey == targetKey) to = index;
		}
		if (from < 0 || to < 0) return false;
		var active = pane.activeIndex < 0 ? null : pane.items[pane.activeIndex];
		var moving = pane.items.splice(from, 1)[0];
		var insertAt = to;
		if (after != null) {
			var updatedTarget = -1;
			for (index in 0...pane.items.length) if (UiEditorTabs.key(pane.items[index]) == targetKey) { updatedTarget = index; break; }
			if (updatedTarget >= 0) insertAt = after ? updatedTarget + 1 : updatedTarget;
		}
		pane.items.insert(insertAt, moving);
		if (active != null) {
			pane.activeIndex = tabIndex(pane.items, active);
			if (pane == activePane) activeIndex = pane.activeIndex;
		}
		requestFrame();
		return true;
	}

	public function reorderActiveTab(delta:Int):Bool {
		if (activeIndex < 0) return false;
		var target = activeIndex + delta;
		if (target < 0 || target >= activePane.items.length) return false;
		var view = activePane.items.splice(activeIndex, 1)[0];
		var unsupported = UiEditorTabs.unsupportedFile(view);
		if (unsupported != null) unsupported.preview = false;
		var image = UiEditorTabs.image(view);
		if (image != null) image.preview = false;
		var documentView = UiEditorTabs.document(view);
		if (documentView != null) documentView.preview = false;
		var workspaceFile = UiEditorTabs.workspaceFile(view);
		if (workspaceFile != null) workspaceFile.preview = false;
		activePane.items.insert(target, view);
		activeIndex = target;
		requestFrame();
		return true;
	}

	public function toggleSidebar():Bool {
		if (dockActions == null) return false;
		requestFrame();
		return dockActions.toggleSidebar();
	}

	public function showProjectSidebar():Void {
		if (dockActions != null) dockActions.activateExplorer();
	}

	public function searchMove(delta:Int):Bool {
		if (workspaceSearchResults.length == 0) return false;
		searchSelected = ((searchSelected + delta) % workspaceSearchResults.length + workspaceSearchResults.length) % workspaceSearchResults.length;
		return true;
	}

	public function searchActivate():Bool {
		if (searchSelected < 0 || searchSelected >= workspaceSearchResults.length) return true;
		return activateSearchResult(searchSelected);
	}

	public function activateSearchResult(index:Int):Bool {
		if (index < 0 || index >= workspaceSearchResults.length) return false;
		searchSelected = index;
		var match = workspaceSearchResults[index];
		var document = workspace.documents.open(match.path);
		if (!DocumentSearch.valid(document, match)) return false;
		var view = openDocument(document);
		view.selectRange(new BufferPosition(match.line, match.column), new BufferPosition(match.line, match.column + match.length));
		view.cursorChanged(); requestFrame();
		return true;
	}

	public function focusedFilePath():Null<String> return selectedExplorerPath;

	/** The last editor pane remains available even when its tabs are empty. */
	public function canCloseActivePane():Bool return panes.length > 1;

	// -- core.WorkbenchHost: open/activate document & active-editor input --

	public function visibleDocuments():Array<Document> {
		var result:Array<Document> = [];
		for (pane in panes) {
			var view = pane.activeView();
			if (view != null) result.push(view.document);
		}
		return result;
	}

	public function openDocument(document:Document):View return openDocumentTab(document, false);

	/** Opens or refreshes the stable, read-only editor tab for a comparison. */
	public function openScmDiff(repositoryId:String, path:String, reference:String, baseRevision:String,
		oldText:String, currentText:String, ?liveDocument:Document):UiDocumentView {
		var identity = "scm-diff:" + repositoryId + ":" + path + ":" + reference;
		for (pane in panes) for (index in 0...pane.items.length) {
			var existing = UiEditorTabs.document(pane.items[index]);
			if (existing == null || existing.sideBySideDiff || existing.diffDocument == null || existing.diffDocument.id != identity) continue;
			existing.diffDocument.update(baseRevision, oldText, currentText);
			activateTab(existing.document, pane.id);
			return existing;
		}
		var title = haxe.io.Path.withoutDirectory(path);
		var document = new Document(null, "", workspace.syntaxes, workspace.fileSystem, null, title);
		var view = new UiDocumentView(document, new BufferSelection(), scrollSettings);
		var diff = new scm.ScmDiffDocument(workspace.jobs, repositoryId, path, reference,
			baseRevision, oldText, currentText, liveDocument);
		view.readOnly = true;
		view.diffDocument = diff;
		var owner = "scm-diff-lines:" + document.id;
		diff.onChanged = function() {
			if (view.diffDocument != diff) return;
			document.buffer.replaceAllText(diff.text);
			pluginDecorations.removeOwner(owner);
			for (line in diff.addedLines)
				pluginDecorations.add(owner, "added:" + line, document, line, 0, 0, 0x3B8C5A40, plugin.PluginDecorationKind.WholeLineBackground);
			for (line in diff.removedLines)
				pluginDecorations.add(owner, "removed:" + line, document, line, 0, 0, 0xD73A4940, plugin.PluginDecorationKind.WholeLineBackground);
			requestFrame();
		};
		view.onDispose = function() {
			diff.dispose();
			pluginDecorations.removeOwner(owner);
			document.dispose();
		};
		activePane.items.push(UiEditorTab.Document(view));
		setActiveIndex(activePane.items.length - 1);
		return view;
	}

	/** Opens a line-aligned, synchronized two-pane comparison. */
	public function openScmSideBySide(repositoryId:String, path:String, reference:String, baseRevision:String,
		oldText:String, currentText:String, ?liveDocument:Document):Void {
		var identity = contextKey + ":scm-diff:" + repositoryId + ":" + path + ":" + reference;
		for (pair in sideBySidePairs) if (pair.identity == identity) {
			pair.diff.update(baseRevision, oldText, currentText);
			activateTab(pair.after.document, pair.rightPaneId);
			return;
		}
		var title = haxe.io.Path.withoutDirectory(path), diff = new scm.ScmDiffDocument(workspace.jobs,
			repositoryId, path, reference, baseRevision, oldText, currentText, liveDocument);
		var beforeDocument = new Document(null, oldText == null ? "" : oldText, workspace.syntaxes,
			workspace.fileSystem, null, title + " (base)");
		var afterDocument = new Document(null, currentText == null ? "" : currentText, workspace.syntaxes,
			workspace.fileSystem, null, title + " (working)");
		var beforeView = new UiDocumentView(beforeDocument, new BufferSelection(), scrollSettings);
		var pairToken = Std.string(nextScmDiffPairId++);
		beforeView.readOnly = true;
		beforeView.diffDocument = diff;
		beforeView.sideBySideDiff = true;
		beforeView.sideBySideLabel = "before-" + pairToken;
		var beforeTab = UiEditorTab.Document(beforeView);
		activePane.items.push(beforeTab);
		setActiveIndex(activePane.items.length - 1);
		if (!splitActive(LayoutKind.Horizontal)) {
			var beforeIndex = tabIndex(activePane.items, beforeTab);
			if (beforeIndex >= 0) activePane.items.splice(beforeIndex, 1);
			beforeView.dispose();
			afterDocument.dispose();
			diff.dispose();
			return;
		}
		var rightPane = activePane, duplicate = activeTab();
		var afterView = new UiDocumentView(afterDocument, new BufferSelection(), scrollSettings);
		afterView.readOnly = true;
		afterView.diffDocument = diff;
		afterView.sideBySideDiff = true;
		afterView.sideBySideLabel = "after-" + pairToken;
		rightPane.items.push(UiEditorTab.Document(afterView));
		// Keep the new group populated while removing the split's duplicated tab.
		if (duplicate != null) closeTab(duplicate, rightPane.id, true);
		setActiveIndex(rightPane.items.length - 1);
		var pair = new ScmSideBySidePair(identity, beforeView, afterView, rightPane.id, diff);
		sideBySidePairs.push(pair);
		var beforeOwner = "scm-side-diff-before:" + beforeDocument.id;
		var afterOwner = "scm-side-diff-after:" + afterDocument.id;
		var disposedViews = 0;
		function updatePair():Void {
			beforeDocument.buffer.replaceAllText(diff.alignedOldText);
			afterDocument.buffer.replaceAllText(diff.alignedCurrentText);
			pluginDecorations.removeOwner(beforeOwner);
			pluginDecorations.removeOwner(afterOwner);
			for (line in diff.alignedOldChangedLines)
				pluginDecorations.add(beforeOwner, "removed:" + line, beforeDocument, line, 0, 0, 0xD73A4940,
					plugin.PluginDecorationKind.WholeLineBackground);
			for (line in diff.alignedCurrentChangedLines)
				pluginDecorations.add(afterOwner, "added:" + line, afterDocument, line, 0, 0, 0x3B8C5A40,
					plugin.PluginDecorationKind.WholeLineBackground);
			requestFrame();
		}
		diff.onChanged = updatePair;
		beforeView.onDispose = function() {
			pluginDecorations.removeOwner(beforeOwner);
			beforeDocument.dispose();
			disposedViews++;
			if (disposedViews == 2) { diff.dispose(); sideBySidePairs.remove(pair); }
		};
		afterView.onDispose = function() {
			pluginDecorations.removeOwner(afterOwner);
			afterDocument.dispose();
			disposedViews++;
			if (disposedViews == 2) { diff.dispose(); sideBySidePairs.remove(pair); }
		};
		updatePair();
		requestFrame();
	}

	/** Mirrors vertical scrolling so equal line positions stay aligned in paired diff panes. */
	public function syncSideBySidePanes():Bool {
		// Every poll: without a side-by-side pair there is nothing to copy or walk.
		if (sideBySidePairs.length == 0) return false;
		var changed = false;
		for (pair in sideBySidePairs.copy()) {
			var beforeOpen = false, afterOpen = false;
			for (pane in panes) for (item in pane.items) {
				var view = UiEditorTabs.document(item);
				if (view == pair.before) beforeOpen = true;
				if (view == pair.after) afterOpen = true;
			}
			if (!beforeOpen || !afterOpen) continue;
			var beforeY = pair.before.scrollController.offsetY, afterY = pair.after.scrollController.offsetY;
			var beforeMoved = Math.abs(beforeY - pair.lastBeforeY) > 0.5;
			var afterMoved = Math.abs(afterY - pair.lastAfterY) > 0.5;
			var activeBefore = false;
			for (item in activePane.items) if (UiEditorTabs.document(item) == pair.before) activeBefore = true;
			if (beforeMoved && (!afterMoved || activeBefore))
				changed = pair.after.scrollController.jumpTo(pair.after.scrollController.offsetX, beforeY) || changed;
			else if (afterMoved)
				changed = pair.before.scrollController.jumpTo(pair.before.scrollController.offsetX, afterY) || changed;
			pair.lastBeforeY = pair.before.scrollController.offsetY;
			pair.lastAfterY = pair.after.scrollController.offsetY;
		}
		return changed;
	}

	public function moveActiveDiffHunk(direction:Int):Bool {
		var view = activeView(), diff = view == null ? null : view.diffDocument;
		if (view == null || diff == null) return false;
		var line = diff.hunkLine(view.selection.cursor.line, direction);
		if (line < 0) return false;
		view.selection.setCursor(view.document.buffer, new BufferPosition(line, 0));
		view.cursorChanged();
		requestFrame();
		return true;
	}

	public function canMoveActiveGutterMarker():Bool {
		var view = activeView();
		return view != null && view.diffDocument == null && pluginGutterMarkers.forDocument(view.document).length > 0;
	}

	public function selectGutterMarker(marker:plugin.PluginGutterMarker):Bool {
		if (marker == null || !revealDocument(marker.document)) return false;
		var view = activeView();
		if (view == null || view.document != marker.document) return false;
		view.selection.setCursor(view.document.buffer, new BufferPosition(marker.startLine, 0));
		view.cursorChanged();
		requestFrame();
		return true;
	}

	public function moveActiveGutterMarker(direction:Int):Bool {
		var view = activeView();
		if (view == null || view.diffDocument != null) return false;
		var markers = pluginGutterMarkers.forDocument(view.document);
		if (markers.length == 0) return false;
		var current = view.selection.cursor.line, target = -1;
		if (direction >= 0) {
			for (marker in markers) if (marker.startLine > current) { target = marker.startLine; break; }
			if (target < 0) target = markers[0].startLine;
		} else {
			var index = markers.length - 1;
			while (index >= 0 && target < 0) {
				if (markers[index].startLine < current) target = markers[index].startLine;
				index--;
			}
			if (target < 0) target = markers[markers.length - 1].startLine;
		}
		view.selection.setCursor(view.document.buffer, new BufferPosition(target, 0));
		view.cursorChanged();
		requestFrame();
		return true;
	}

	public function openDiffSourceAtLine():Bool {
		var view = activeView(), diff = view == null ? null : view.diffDocument;
		if (view == null || diff == null || diff.path.length == 0 || !workspace.fileSystem.exists(diff.path)) return false;
		var line = diff.sourceLine(view.selection.cursor.line);
		if (line < 0) return false;
		var source = workspace.documents.open(diff.path);
		var target = cast(openDocument(source), UiDocumentView);
		target.restoreCursor(line, 0);
		target.cursorChanged();
		requestFrame();
		return true;
	}

	public function revealDocument(document:Document):Bool {
		var candidates = [activePane];
		for (pane in panes) if (pane != activePane) candidates.push(pane);
		for (pane in candidates) for (item in pane.items) {
			var view = UiEditorTabs.document(item);
			if (view != null && view.document == document) {
				activateTab(document, pane.id);
				return true;
			}
		}
		return false;
	}

	public function captureCloseActiveTab(force:Bool):Void->Bool {
		var item = activeTab(), pane = activePane.id;
		return function() return item != null && closeTab(item, pane, force);
	}

	public function captureCloseTabsToRight(force:Bool):Void->Bool {
		var item = activeTab(), pane = activePane.id;
		return function() return item != null && closeTabsToRightOf(item, pane, force);
	}

	public function captureCloseActivePane(force:Bool):Void->Bool {
		var pane = activePane.id;
		return function() return closePane(pane, force);
	}

	public function focusActiveEditor():Void {
		pendingEditorFocus = true;
		focus.activate(activeView());
		if (activePane.focusTarget != null) dockActions.focusEditor(activePane.focusTarget);
	}

	public function openFile(path:String, preview:Bool = false, focusEditor:Bool = true):View {
		if (UiImageTab.supports(path)) return openImage(path, preview, focusEditor);
		var normalized = workspace.fileSystem.normalize(path);
		try return openDocumentTab(workspace.documents.open(normalized), preview, focusEditor)
		catch (error:Dynamic) {
			if (!Std.isOfType(error, UnsupportedTextFile)) throw error;
			return openUnsupportedFile(cast error, preview, focusEditor);
		}
	}

	public function openUnsupportedFile(file:UnsupportedTextFile, preview:Bool, focusEditor:Bool = true):UiUnsupportedFileTab {
		for (index in 0...activePane.items.length) {
			var existing = UiEditorTabs.unsupportedFile(activePane.items[index]);
			if (existing != null && existing.file.path == file.path) {
				if (!preview) existing.preview = false;
				setActiveIndex(index, focusEditor); return existing;
			}
		}
		var insertion = preview ? removePreviewTab(activePane) : activePane.items.length;
		var tab = new UiUnsupportedFileTab(file, preview);
		activePane.items.insert(insertion, UiEditorTab.UnsupportedFile(tab));
		setActiveIndex(insertion, focusEditor); return tab;
	}

	public function openImage(path:String, preview:Bool = false, focusEditor:Bool = true):UiImageTab {
		var normalized = workspace.fileSystem.normalize(path);
		for (index in 0...activePane.items.length) {
			var existing = UiEditorTabs.image(activePane.items[index]);
			if (existing != null && !existing.remote && existing.path == normalized) {
				if (!preview) existing.preview = false;
				setActiveIndex(index, focusEditor);
				return existing;
			}
		}
		// Decode before replacing a preview: failed opens leave the current tab intact.
		var image = new UiImageTab(normalized, preview);
		var insertion = preview ? removePreviewTab(activePane) : activePane.items.length;
		activePane.items.insert(insertion, UiEditorTab.Image(image));
		setActiveIndex(insertion, focusEditor);
		return image;
	}

	/** In-memory remote image; never resolve or persist the remote path locally. */
	public function activateRemoteImage(identity:String):Bool {
		for (index in 0...activePane.items.length) {
			var existing = UiEditorTabs.image(activePane.items[index]);
			if (existing != null && existing.remote && existing.id == identity) { setActiveIndex(index, true); return true; }
		}
		return false;
	}

	/** Cap retained remote decoded textures at 128 MiB across panes. */
	public function canOpenRemoteImage(width:Int, height:Int):Bool {
		if (width <= 0 || height <= 0 || width > 4096 || height > 4096) return false;
		var total:Float = width * 1.0 * height * 4;
		for (pane in panes) for (item in pane.items) {
			var image = UiEditorTabs.image(item);
			if (image != null && image.remote) total += image.image.width * 1.0 * image.image.height * 4;
		}
		return total <= 128.0 * 1024 * 1024;
	}

	public function openRemoteImage(identity:String, path:String, image:haxeon.ui.Image, sizeBytes:Int, ?sourceLabel:String = "remote"):UiImageTab {
		for (index in 0...activePane.items.length) {
			var existing = UiEditorTabs.image(activePane.items[index]);
			if (existing != null && existing.id == identity) {
				image.dispose(); setActiveIndex(index, true); return existing;
			}
		}
		if (!canOpenRemoteImage(image.width, image.height)) throw "Remote image memory limit reached; close an image and try again";
		var tab = new UiImageTab(path, true, image, sizeBytes, identity, sourceLabel);
		var insertion = removePreviewTab(activePane);
		activePane.items.insert(insertion, UiEditorTab.Image(tab));
		setActiveIndex(insertion, true); return tab;
	}

	public function keepImage(image:UiImageTab):Void {
		image.preview = false;
		requestFrame();
	}

	public function openPreview(document:Document):View return openDocumentTab(document, true);

	public function keepDocument(document:Document, ?paneId:String):Void {
		var pane = paneId == null ? activePane : paneById(paneId);
		if (pane == null) return;
		for (view in pane.tabs) if (view.document == document) view.preview = false;
		requestFrame();
	}

	function openDocumentTab(document:Document, preview:Bool, focusEditor:Bool = true):View {
		for (index in 0...activePane.items.length) {
			var existing = UiEditorTabs.document(activePane.items[index]);
			if (existing != null && existing.document == document) {
				if (!preview) existing.preview = false;
				setActiveIndex(index, focusEditor);
				return existing;
			}
		}
		var insertion = preview ? removePreviewTab(activePane) : activePane.items.length;
		var view = new UiDocumentView(document, new BufferSelection(), scrollSettings);
		view.preview = preview && !document.dirty;
		activePane.items.insert(insertion, UiEditorTab.Document(view));
		setActiveIndex(insertion, focusEditor);
		return view;
	}


	/** Tab labels are read live from `Document.title`/`.dirty` each frame by `ExosuitApp.editorPanel`; there is no cached title to refresh. */
	public function documentRenamed(document:Document):Void {}

	/** EditorPane imports the active view's primary selection on the next UI rebuild. */
	public function selectionChanged():Void {
		requestFrame();
	}

	public function cursorChanged():Void {
		var view = activeView();
		if (view != null) view.cursorChanged();
		requestFrame();
	}

	public function textInput(text:String):Void {
		var view = activeView();
		if (view != null) view.textInput(text);
	}

	public function setComposition(text:String, start:Int, length:Int):Void {}
	public function clearComposition():Void {}

	public function setDocumentSearchMatches(matches:Array<SearchMatch>):Void {
		var view = activeView();
		if (view != null) view.setSearchMatches(matches);
	}

	public function showSearchResults(query:String, results:Array<SearchMatch>):Void {
		if (workspaceSearchQuery != query) activateSearch();
		workspaceSearchQuery = query;
		workspaceSearchResults = results;
		requestFrame();
		searchSelected = results.length > 0 ? 0 : -1;
	}

	public function setWorkspaceSearchStatus(complete:Bool, capped:Bool, errorCount:Int):Void {
		searchComplete = complete;
		searchCapped = capped;
		searchErrorCount = errorCount;
		requestFrame();
	}

	public function documentsLostByClosingTab(item:UiEditorTab):Array<Document> {
		var view = UiEditorTabs.document(item);
		if (view == null || view.diffDocument != null) return [];
		for (other in retainedViews()) if (other != view && other.document == view.document) return [];
		if (pendingDocument(view.document)) return [];
		return [view.document];
	}

	public function documentsLostByClosingActiveTab():Array<Document> {
		var item = activeTab();
		return item == null ? [] : documentsLostByClosingTab(item);
	}

	static function tabsToRightOf(pane:UiEditorPane, item:UiEditorTab):Array<UiEditorTab> {
		var index = tabIndex(pane.items, item);
		if (index < 0 || index >= pane.items.length - 1) return [];
		return pane.items.slice(index + 1);
	}

	public function canCloseTabsToRightOf(item:UiEditorTab, paneId:String):Bool {
		var pane = paneById(paneId);
		return pane != null && tabsToRightOf(pane, item).length > 0;
	}

	public function canCloseTabsToRight():Bool {
		var item = activeTab();
		return item != null && canCloseTabsToRightOf(item, activePane.id);
	}

	public function documentsLostByClosingTabs(targets:Array<UiEditorTab>):Array<Document> {
		var result:Array<Document> = [];
		var closingViews:Array<UiDocumentView> = [];
		for (target in targets) {
			var view = UiEditorTabs.document(target);
			if (view != null && view.diffDocument == null) closingViews.push(view);
		}
		for (view in closingViews) {
			var shared = false;
			for (other in retainedViews()) if (closingViews.indexOf(other) < 0 && other.document == view.document) shared = true;
			if (pendingDocument(view.document)) shared = true;
			if (!shared && !result.contains(view.document)) result.push(view.document);
		}
		return result;
	}

	public function documentsLostByClosingTabsToRightOf(item:UiEditorTab, paneId:String):Array<Document> {
		var pane = paneById(paneId);
		return pane == null ? [] : documentsLostByClosingTabs(tabsToRightOf(pane, item));
	}

	public function documentsLostByClosingTabsToRight():Array<Document> {
		var item = activeTab();
		return item == null ? [] : documentsLostByClosingTabsToRightOf(item, activePane.id);
	}

	public function closeTabsToRightOf(item:UiEditorTab, paneId:String, force:Bool = false):Bool {
		var pane = paneById(paneId);
		if (pane == null) return false;
		var targets = tabsToRightOf(pane, item);
		if (targets.length == 0) return false;
		for (target in targets) {
			var settings = UiEditorTabs.settings(target);
			if (settings != null && !settings.allowClose && !settings.requestClose()) return false;
		}
		if (!force) for (document in documentsLostByClosingTabs(targets)) if (document.dirty) return false;
		var closedAny = false;
		var index = targets.length - 1;
		while (index >= 0) {
			var target = targets[index--];
			var agent = UiEditorTabs.agent(target);
			if (agent != null) agent.panel.cancelPendingPaste();
			if (closeTab(target, paneId, force)) closedAny = true;
		}
		return closedAny;
	}

	public function closeTabsToRight(force:Bool):Bool {
		var item = activeTab();
		return item != null && closeTabsToRightOf(item, activePane.id, force);
	}

	/**
		Where `item` is in `items`, or -1: the tab holding the same object, not an equal one. `UiEditorTab` declares no
		equality, so `indexOf` and `remove` do not take it.
	**/
	static function tabIndex(items:Array<UiEditorTab>, item:UiEditorTab):Int {
		for (index in 0...items.length) {
			var same = switch item {
				case Settings(value): UiEditorTabs.settings(items[index]) == value;
				case SmartLog(value): UiEditorTabs.smartLog(items[index]) == value;
				case Document(value): UiEditorTabs.document(items[index]) == value;
				case Image(value): UiEditorTabs.image(items[index]) == value;
				case MarkdownPreview(value): UiEditorTabs.markdownPreview(items[index]) == value;
				case UnsupportedFile(value): UiEditorTabs.unsupportedFile(items[index]) == value;
				case Terminal(value): UiEditorTabs.terminal(items[index]) == value;
				case Agent(value): UiEditorTabs.agent(items[index]) == value;
				case WorkspaceFile(value): UiEditorTabs.workspaceFile(items[index]) == value;
			};
			if (same) return index;
		}
		return -1;
	}

	static function removeTab(items:Array<UiEditorTab>, item:UiEditorTab):Void {
		var index = tabIndex(items, item);
		if (index >= 0) items.splice(index, 1);
	}

	/** Close by identity so confirmation cannot accidentally close a different active tab. */
	/** Opens or focuses a live Markdown preview tab in the active pane or in a side-by-side split pane. */
	public function openMarkdownPreview(tab:UiMarkdownPreviewTab, toSide:Bool = false):UiMarkdownPreviewTab {
		for (pane in panes) for (index in 0...pane.items.length) {
			var existing = UiEditorTabs.markdownPreview(pane.items[index]);
			if (existing != null && existing.id == tab.id) {
				tab.dispose();
				if (toSide && pane == activePane) {
					var target = sidePaneForPreview();
					if (target != null && target != pane) {
						var moving = pane.items[index];
						pane.items.splice(index, 1);
						if (pane.activeIndex >= pane.items.length) pane.activeIndex = pane.items.length - 1;
						target.items.push(moving);
						target.activeIndex = target.items.length - 1;
						activatePane(target);
						return existing;
					}
				}
				pane.activeIndex = index;
				activatePane(pane);
				return existing;
			}
		}
		var targetPane = toSide ? sidePaneForPreview() : activePane;
		if (targetPane == null) targetPane = activePane;
		var insertAt = targetPane == activePane && targetPane.activeIndex >= 0 ? targetPane.activeIndex + 1 : targetPane.items.length;
		targetPane.items.insert(insertAt, UiEditorTab.MarkdownPreview(tab));
		targetPane.activeIndex = insertAt;
		activatePane(targetPane);
		return tab;
	}

	function sidePaneForPreview():Null<UiEditorPane> {
		var right = neighboringPane(1, 0);
		if (right != null) return right;
		for (pane in panes) if (pane != activePane) return pane;
		var created = new UiEditorPane("editor-pane-" + nextPaneId++);
		dockActions.model.register(new DockPanelDescriptor(created.id, "Editor", false, true, null,
			haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content,
			new haxeon.ui.docking.DockNode.DockPanelGrouping("editors", false)));
		if (!dockActions.model.dock(created.id, activePane.id, DockDropZone.Right)) {
			dockActions.model.unregister(created.id);
			return null;
		}
		panes.push(created);
		return created;
	}

	public function closeTab(item:UiEditorTab, paneId:String, force:Bool = false):Bool {
		var pane = paneById(paneId);
		if (pane == null) return false;
		var index = tabIndex(pane.items, item);
		if (index < 0) return false;
		var settings = UiEditorTabs.settings(item);
		if (settings != null && !settings.allowClose && !settings.requestClose()) return false;
		var wasActive = pane == activePane && pane.activeIndex == index;
		var lost = documentsLostByClosingTab(item);
		if (!force) for (document in lost) if (document.dirty) return false;
		pane.items.splice(index, 1);
		rememberClosedTab(item, index);
        var terminal = UiEditorTabs.terminal(item);
        if (terminal != null && terminal.retainOnClose) hiddenTerminals.push(terminal);
        else if (terminal == null || allTerminalTabs().indexOf(terminal) < 0) UiEditorTabs.dispose(item);
		for (document in lost) workspace.documents.close(document, true);
		if (index < pane.activeIndex) pane.activeIndex--;
		else if (index == pane.activeIndex)
			pane.activeIndex = pane.items.length == 0 ? -1 : Std.int(Math.min(index, pane.items.length - 1));
		if (pane.items.length == 0 && panes.length > 1) return closePane(pane.id, true);
		if (pane == activePane) {
			focus.activate(activeView());
			if (wasActive) activeIndex = pane.activeIndex;
		}
		requestFrame();
		return true;
	}

	/** The files whose tabs were closed in each context, the last closed last, with the place each tab had. */
	final closedTabs:Map<String, Array<ClosedTab>> = new Map();

	function rememberClosedTab(item:UiEditorTab, index:Int):Void {
		var view = UiEditorTabs.document(item);
		if (view == null || !view.document.hasBackingPath()) return;
		var closed = closedTabs.get(contextKey);
		if (closed == null) { closed = []; closedTabs.set(contextKey, closed); }
		closed.push(new ClosedTab(view.document.requirePath(), index));
		if (closed.length > 20) closed.shift();
	}

	public function canReopenClosedTab():Bool {
		var closed = closedTabs.get(contextKey);
		return closed != null && closed.length > 0;
	}

	/** Opens the file whose tab was closed last in this context again, in the place it had, and remembers the one before it. */
	public function reopenClosedTab():Bool {
		var closed = closedTabs.get(contextKey);
		while (closed != null) {
			var last = closed.pop();
			if (last == null) break;
			if (!workspace.fileSystem.exists(last.path)) continue;
			var view = openFile(last.path);
			var from = -1;
			for (index in 0...activePane.items.length) if (UiEditorTabs.document(activePane.items[index]) == view) from = index;
			var to = Std.int(Math.min(last.index, activePane.items.length - 1));
			if (from >= 0 && from != to) {
				var item = activePane.items[from];
				activePane.items.splice(from, 1);
				activePane.items.insert(to, item);
				setActiveIndex(to, true);
			}
			requestFrame();
			return true;
		}
		return false;
	}

	public function closeDocument(document:Document):Bool {
		if (document.dirty) return false;
		for (state in contextLayouts) for (pane in state.panes) for (item in pane.items.copy()) {
			var view = UiEditorTabs.document(item);
			if (view == null || view.document != document) continue;
			var index = tabIndex(pane.items, item); pane.items.splice(index, 1); view.dispose();
			if (pane.activeIndex > index) pane.activeIndex--;
			else if (pane.activeIndex == index) pane.activeIndex = Std.int(Math.min(index, pane.items.length - 1));
		}
		for (key in pendingContextLayouts.keys()) {
			var lines = pendingContextLayouts.get(key);
			if (lines != null) pendingContextLayouts.set(key, [for (line in lines) {
				var fields = line.split("\t");
				if (fields.length != 9 || (fields[0] != "V" && fields[0] != "T") || contextDocumentRefs.get(fields[7] + ":" + fields[8]) != document) line;
			}]);
		}
		for (pane in panes.copy()) for (item in pane.items.copy()) {
			var view = UiEditorTabs.document(item);
			if (view != null && view.document == document) closeTab(item, pane.id);
			var preview = UiEditorTabs.markdownPreview(item);
			if (preview != null && preview.document == document) closeTab(item, pane.id, true);
		}
		return true;
	}

	public function closeActiveTab(force:Bool):Bool {
		var item = activeTab();
		return item != null && closeTab(item, activePane.id, force);
	}

	public function documentsLostByClosingActivePane():Array<Document> return documentsLostByClosingPane(activePane);

	function documentsLostByClosingPane(target:UiEditorPane):Array<Document> {
		var result:Array<Document> = [];
		if (!canCloseActivePane()) return result;
		for (view in target.tabs) {
			var shared = false;
			for (other in retainedViews()) if (target.tabs.indexOf(other) < 0 && other.document == view.document) shared = true;
			if (pendingDocument(view.document)) shared = true;
			if (!shared && !result.contains(view.document)) result.push(view.document);
		}
		return result;
	}

	public function closeActivePane(force:Bool):Bool return closePane(activePane.id, force);

	function closePane(id:String, force:Bool):Bool {
		var removed = paneById(id);
		if (removed == null || !canCloseActivePane()) return false;
		for (item in removed.items) {
			var settings = UiEditorTabs.settings(item);
			if (settings != null && !settings.allowClose && !settings.requestClose()) return false;
		}
		var lost = documentsLostByClosingPane(removed);
		if (!force) for (document in lost) if (document.dirty) return false;
		panes.remove(removed);
		if (zoomedPaneId == removed.id) zoomedPaneId = null;
		dockActions.model.unregister(removed.id);
		for (item in removed.items) {
			var terminal = UiEditorTabs.terminal(item);
			if (terminal == null || allTerminalTabs().indexOf(terminal) < 0) UiEditorTabs.dispose(item);
		}
		removed.items.truncate(0);
		for (document in lost) workspace.documents.close(document, true);
		if (activePane == removed) activatePane(panes[0]); else requestFrame();
		return true;
	}

	function layoutLines(?state:UiContextLayout):Array<String> {
		var panes = state == null ? this.panes : state.panes;
		var activePane = state == null ? this.activePane : state.activePane;
		var panelTerminals = state == null ? this.panelTerminals : state.panelTerminals;
		var activePanelTerminalIndex = state == null ? this.activePanelTerminalIndex : state.activePanelTerminalIndex;
		var result:Array<String> = state == null ? [] : state.chrome.copy();
		if (state == null) {
			var dockSnapshot = captureDockLayout == null ? dockActions.model.snapshotJson() : captureDockLayout();
			result.push("D\tdock\t1\t" + dockSnapshot);
			result.push("Q\t" + activePane.id);
			if (captureSidebar != null) result.push(captureSidebar());
			if (captureExtraLayout != null) for (line in captureExtraLayout()) result.push(line);
		}
		for (index in 0...panelTerminals.length) {
			var terminal = panelTerminals[index];
			if (!terminal.disposed && terminal.cwd.indexOf("\t") < 0 && terminal.cwd.indexOf("\n") < 0)
				result.push("Y\t" + (index == activePanelTerminalIndex ? "1" : "0") + "\t" +
					terminal.id + "\t" + terminal.title + "\t" + terminal.cwd + "\t" + (terminal.remote ? "1" : "0") + "\t" + ResourceViewIdentity.encode(terminal.resourceId, terminal.workspaceRoot));
		}
		for (pane in panes) {
			result.push("P\t" + pane.id);
			for (index in 0...pane.items.length) {
				var item = pane.items[index];
				var unsupported = UiEditorTabs.unsupportedFile(item);
				if (unsupported != null) {
					var path = unsupported.file.path;
					if (path.indexOf("\t") < 0 && path.indexOf("\n") < 0)
						result.push("B\t" + pane.id + "\t" + (index == pane.activeIndex ? "1" : "0") + "\t" + path);
					continue;
				}
				var image = UiEditorTabs.image(item);
				if (image != null) {
					if (!image.remote && image.path.indexOf("\t") < 0 && image.path.indexOf("\n") < 0)
						result.push("I\t" + pane.id + "\t" + (index == pane.activeIndex ? "1" : "0") + "\t" + image.path);
					continue;
				}
				var agent=UiEditorTabs.agent(item);
    if(agent!=null) {result.push("C\t"+pane.id+"\t"+(index==pane.activeIndex?"1":"0")+"\t"+ResourceViewIdentity.encode(agent.resource,agent.workspaceRoot)+"\t"+agent.id+"\t"+agent.title);continue;}
    var terminal = UiEditorTabs.terminal(item);
				if (terminal != null) {
					if (!terminal.disposed && terminal.cwd.indexOf("\t") < 0 && terminal.cwd.indexOf("\n") < 0)
						result.push("X\t" + pane.id + "\t" + (index == pane.activeIndex ? "1" : "0") + "\t" +
							terminal.id + "\t" + terminal.title + "\t" + terminal.cwd + "\t" + (terminal.remote ? "1" : "0") + "\t" + ResourceViewIdentity.encode(terminal.resourceId, terminal.workspaceRoot));
					continue;
				}
				var view = UiEditorTabs.document(item);
				if (view == null || view.diffDocument != null) continue;
				var document = view.document;
				var reference = document.dirty || !document.hasBackingPath() ? document.recoveryId : document.requirePath();
				var kind = document.dirty || !document.hasBackingPath() ? "R" : "P";
				if (reference.indexOf("\t") >= 0 || reference.indexOf("\n") >= 0) continue;
				var location = "\t" + view.cursorLine() + "\t" + view.cursorColumn() + "\t" + view.scrollX() + "\t" + view.scrollY() + "\t" + kind + "\t" + reference;
				result.push("V\t" + pane.id + "\t" + (index == pane.activeIndex ? "1" : "0") + location);
				// Older session readers retain every document through their flat tab format.
				result.push("T\t\t" + (view == activePane.activeView() ? "1" : "0") + location);
			}
		}
		result.push("A\t");
		return result;
	}

	public function renameContext(previous:String, next:String):Void {
		if (previous == next) return;
		var wasCurrent = contextKey == previous;
		var live = contextLayouts.get(previous), pending = pendingContextLayouts.get(previous);
		// Never overwrite: what already sits under `next` moves to a parked key, so no tabs are lost, and the
		// active context is never replaced.
		if (wasCurrent || live != null || pending != null) {
			if (contextKey == next) next = freeParkedKey(next);
			else parkContext(next);
		}
		if (wasCurrent) {
			for (view in allViews()) view.restoreScroll(view.scrollX(), view.scrollY());
			contextKey = next;
		}
		if (live != null) { contextLayouts.remove(previous); contextLayouts.set(next, live); }
		if (pending != null) { pendingContextLayouts.remove(previous); pendingContextLayouts.set(next, pending); }
		var used = contextUse.indexOf(previous);
		if (used >= 0) contextUse[used] = next;
		for (selectionKey in [for (k in evictedSelections.keys()) k]) if (StringTools.startsWith(selectionKey, previous + "|")) {
			evictedSelections.set(next + selectionKey.substr(previous.length), evictedSelections.get(selectionKey));
			evictedSelections.remove(selectionKey);
		}
	}

	/** Moves whatever is saved under `key` (not the active context) to `key#parked<n>`; it stays saved and listed. */
	function parkContext(key:String):Void {
		if (key == contextKey) return;
		var live = contextLayouts.get(key), pending = pendingContextLayouts.get(key);
		if (live == null && pending == null) return;
		renameContext(key, freeParkedKey(key));
		pruneContextBookkeeping();
	}

	function freeParkedKey(key:String):String {
		var n = 1;
		while (contextLayouts.exists(key + "#parked" + n) || pendingContextLayouts.exists(key + "#parked" + n)) n++;
		return key + "#parked" + n;
	}

	/**
		A context was closed: its views and snapshot go, and so do the bookkeeping entries only it needed. Dirty and
		untitled tabs never go: they move to the active context first. Returns how many moved.
	**/
	public function forgetContext(key:String):Int {
		if (key == contextKey) return 0;
		var rescued = mergeContext(key, true);
		var state = contextLayouts.get(key);
		contextLayouts.remove(key); pendingContextLayouts.remove(key); contextUse.remove(key);
		for (selectionKey in [for (k in evictedSelections.keys()) k]) if (StringTools.startsWith(selectionKey, key + "|")) evictedSelections.remove(selectionKey);
		if (state != null) {
			for (terminal in state.panelTerminals.concat(state.hiddenTerminals)) terminal.dispose();
			for (pane in state.panes) for (item in pane.items) UiEditorTabs.dispose(item);
		}
		pruneContextBookkeeping();
		return rescued;
	}

	/** The workspace was removed: all its contexts close, except the one on screen. Returns the unsaved tabs moved here. */
	public function forgetWorkspaceContexts(workspaceId:String):Int {
		var rescued = 0;
		for (key in knownContextKeys()) {
			var parsed = ContextKey.parse(key);
			if (parsed != null && parsed.workspace == workspaceId) rescued += forgetContext(key);
		}
		return rescued;
	}

	static function recovered(key:String):Bool return key.indexOf("#parked") >= 0;

	/** Layouts set aside by a machine-id rename collision; the quick switch offers them as "Recovered". */
	public function recoveredContextKeys():Array<String> {
		var keys = [for (key in knownContextKeys()) if (recovered(key) && key != contextKey) key];
		keys.sort(Reflect.compare);
		return keys;
	}

	/** "3 tabs, 1 unsaved" for a recovered layout. */
	public function recoveredSummary(key:String):String {
		var tabs = 0, unsaved = 0;
		var live = contextLayouts.get(key);
		if (live != null) {
			for (pane in live.panes) for (item in pane.items) {
				tabs++;
				var view = UiEditorTabs.document(item);
				if (view == null || view.document.dirty || !view.document.hasBackingPath()) unsaved++;
			}
		} else {
			var lines = pendingContextLayouts.get(key);
			var named:Array<String> = lines == null ? [] : tabRefs(lines);
			if (lines != null) for (line in lines) {
				var fields = line.split("\t");
				if (fields.length == 9 && (fields[0] == "V" || fields[0] == "T") && (fields[0] == "V" || named.indexOf("V:" + fields[7] + ":" + fields[8]) < 0)) { tabs++; if (fields[7] == "R") unsaved++; }
				else if (fields[0] == "X" || fields[0] == "C") { tabs++; unsaved++; }
			}
		}
		return tabs + (tabs == 1 ? " tab" : " tabs") + (unsaved > 0 ? ", " + unsaved + " unsaved" : "");
	}

	static function unsavedDocument(document:Document):Bool return document.dirty || !document.hasBackingPath();

	/** The documents named by V lines. A T line is the older flat form of a tab; it counts only when no V line names the same one. */
	static function tabRefs(lines:Array<String>):Array<String> {
		var result:Array<String> = [];
		for (line in lines) {
			var fields = line.split("\t");
			if (fields.length == 9 && fields[0] == "V") result.push("V:" + fields[7] + ":" + fields[8]);
		}
		return result;
	}

	/**
		Moves the tabs of `key` into the active context: with `dirtyOnly`, only dirty and untitled documents; otherwise
		everything that can move (live tabs and terminals as they are, snapshot tabs by reopening their documents).
		What moved leaves `key`; the entry goes once nothing of it is left, and a recovered entry with nothing
		unsaved goes either way. Returns the number of tabs moved.
	**/
	public function mergeContext(key:String, dirtyOnly:Bool):Int {
		if (key == contextKey) return 0;
		var moved = 0, first = -1;
		var live = contextLayouts.get(key);
		if (live != null) {
			var present:Map<String, Bool> = [];
			for (pane in panes) for (item in pane.items) present.set(UiEditorTabs.key(item), true);
			for (pane in live.panes) for (item in pane.items.copy()) {
				var view = UiEditorTabs.document(item);
				var wanted = dirtyOnly ? view != null && view.diffDocument == null && unsavedDocument(view.document) : view == null || view.diffDocument == null;
				if (!wanted) continue;
				removeTab(pane.items, item);
				// Already open here: by document for text, by tab id for files and images. A shell is never merged away.
				var duplicate = view != null ? hasDocumentTab(view.document) : UiEditorTabs.terminal(item) == null && present.exists(UiEditorTabs.key(item));
				if (duplicate) { UiEditorTabs.dispose(item); continue; }
				present.set(UiEditorTabs.key(item), true);
				activePane.items.push(item);
				if (first < 0) first = activePane.items.length - 1;
				moved++;
			}
			if (!dirtyOnly) {
				// Tabs left behind (diffs) go with the entry.
				for (pane in live.panes) for (item in pane.items) UiEditorTabs.dispose(item);
				for (terminal in live.panelTerminals) if (!terminal.disposed) panelTerminals.push(terminal);
				for (terminal in live.hiddenTerminals) if (!terminal.disposed) hiddenTerminals.push(terminal);
				contextLayouts.remove(key);
			}
		}
		var lines = pendingContextLayouts.get(key);
		if (lines != null) {
			var rest:Array<String> = [];
			var named = tabRefs(lines);
			for (line in lines) {
				var fields = line.split("\t");
				var isTab = fields.length == 9 && (fields[0] == "V" || fields[0] == "T");
				if (!isTab) { rest.push(line); continue; }
				// A T line next to a V line for the same document is the same tab; alone it is a tab of its own.
				if (fields[0] == "T" && named.indexOf("V:" + fields[7] + ":" + fields[8]) >= 0) continue;
				var document = resolveContextDocument(fields[7], fields[8]);
				if (document == null) { rest.push(line); continue; }
				if (dirtyOnly && !unsavedDocument(document)) continue;
				if (hasDocumentTab(document)) continue;
				var view = openDocumentTab(document, false, false);
				var column = Std.parseInt(fields[4]), row = Std.parseInt(fields[3]);
				if (row != null && column != null) view.restoreCursor(row, column);
				if (first < 0) first = activePane.items.length - 1;
				moved++;
			}
			var left = false;
			for (line in rest) if (line.length > 1 && line.charAt(1) == "\t" && "VTXCYIB".indexOf(line.charAt(0)) >= 0) left = true;
			if (!left) pendingContextLayouts.remove(key); else pendingContextLayouts.set(key, rest);
		}
		pruneContextBookkeeping();
		if (first >= 0) setActiveIndex(first, false);
		if (moved > 0) requestFrame();
		return moved;
	}

	function hasDocumentTab(document:Document):Bool {
		for (pane in panes) for (view in pane.tabs) if (view.document == document) return true;
		return false;
	}

	/** True when the layout still names something that cannot be recreated from files: unsaved text, shells or agents. */
	function holdsUnsaved(key:String):Bool {
		var live = contextLayouts.get(key);
		if (live != null) {
			if (live.panelTerminals.length > 0 || live.hiddenTerminals.length > 0) return true;
			for (pane in live.panes) for (item in pane.items) {
				var view = UiEditorTabs.document(item);
				if (view == null) { if (UiEditorTabs.unsupportedFile(item) == null && UiEditorTabs.image(item) == null && UiEditorTabs.smartLog(item) == null) return true; }
				else if (view.diffDocument == null && unsavedDocument(view.document)) return true;
			}
			return false;
		}
		var lines = pendingContextLayouts.get(key);
		if (lines == null) return false;
		for (line in lines) {
			var fields = line.split("\t");
			if (fields[0] == "X" || fields[0] == "C" || fields[0] == "Y") return true;
			if (fields.length == 9 && (fields[0] == "V" || fields[0] == "T") && fields[7] == "R") {
				var document = resolveContextDocument("R", fields[8]);
				if (document == null || unsavedDocument(document)) return true;
			}
		}
		return false;
	}

	/** Keeps `contextDocumentRefs` to documents some snapshot still names, and `contextUse` to contexts that hold data. */
	function pruneContextBookkeeping():Void {
		var named:Map<String, Bool> = [];
		for (layout in pendingContextLayouts) for (line in layout) {
			var fields = line.split("	");
			if (fields.length == 9 && (fields[0] == "V" || fields[0] == "T")) named.set(fields[7] + ":" + fields[8], true);
		}
		for (ref in [for (k in contextDocumentRefs.keys()) k]) {
			var document = contextDocumentRefs.get(ref);
			if (!named.exists(ref) || document == null || workspace.documents.documents.indexOf(document) < 0) contextDocumentRefs.remove(ref);
		}
		for (key in contextUse.copy()) if (!contextLayouts.exists(key) && !pendingContextLayouts.exists(key)) contextUse.remove(key);
		// A recovered layout with nothing unsaved in it has done its job.
		for (key in knownContextKeys()) if (recovered(key) && key != contextKey && !holdsUnsaved(key)) {
			var state = contextLayouts.get(key);
			contextLayouts.remove(key); pendingContextLayouts.remove(key); contextUse.remove(key);
			if (state != null) for (pane in state.panes) for (item in pane.items) UiEditorTabs.dispose(item);
		}
		// Selection ranges are kept only for contexts that are snapshotted.
		for (selectionKey in [for (k in evictedSelections.keys()) k]) {
			var cut = selectionKey.lastIndexOf("|");
			cut = cut > 0 ? selectionKey.lastIndexOf("|", cut - 1) : -1;
			if (cut < 0 || !pendingContextLayouts.exists(selectionKey.substr(0, cut))) evictedSelections.remove(selectionKey);
		}
	}

	/** The catalog named the machine: every saved context moves from the placeholder to its id. */
	public function renameMachine(machine:String):Void {
		var keys = [contextKey];
		for (key in contextLayouts.keys()) keys.push(key);
		for (key in pendingContextLayouts.keys()) if (keys.indexOf(key) < 0) keys.push(key);
		for (key in keys) {
			var next = ContextKey.withMachine(key, machine);
			if (next != key) renameContext(key, next);
		}
	}

	/** Contexts held in memory or snapshotted, for the quick switch. */
	public function knownContextKeys():Array<String> {
		var keys = [contextKey];
		for (key in contextUse) if (keys.indexOf(key) < 0) keys.push(key);
		for (key in contextLayouts.keys()) if (keys.indexOf(key) < 0) keys.push(key);
		for (key in pendingContextLayouts.keys()) if (keys.indexOf(key) < 0) keys.push(key);
		return keys;
	}

	public function contextIsWarm(key:String):Bool return key == contextKey || contextLayouts.exists(key);

	/**
		Inactive contexts beyond `warmLimit` give up their views. Only plain document tabs go: terminals, agents and
		diffs hold live sessions that a snapshot cannot rebuild, so a context with one stays attached. This runs
		synchronously right after the switch's first frame is requested, which is fine: disposing views is cheap and
		touches no network or document state.
	**/
	function trimWarmContexts():Void {
		var index = contextUse.length, evicted = false;
		while (contextLayouts.keys().hasNext() && countWarm() > warmLimit && index > 0) {
			index--;
			var key = contextUse[index], state = contextLayouts.get(key);
			if (state == null || !evictable(state)) continue;
			var lines = layoutLines(state);
			for (pane in state.panes) for (view in pane.tabs) {
				var document = view.document;
				var kind = document.dirty || !document.hasBackingPath() ? "R" : "P";
				contextDocumentRefs.set(kind + ":" + (kind == "R" ? document.recoveryId : document.requirePath()), document);
			}
			// The snapshot lines hold the caret and scroll; a range selection is kept beside them.
			for (pane in state.panes) for (view in pane.tabs) if (view.selection.hasSelection())
				evictedSelections.set(key + "|" + pane.id + "|" + view.document.id, view.selection.snapshot());
			pendingContextLayouts.set(key, lines);
			contextLayouts.remove(key);
			for (pane in state.panes) for (item in pane.items) UiEditorTabs.dispose(item);
			evicted = true;
		}
		if (evicted) pruneContextBookkeeping();
		if (devtools.SwitchTrace.enabled()) {
			var pinned = 0;
			for (state in contextLayouts) if (!evictable(state)) pinned++;
			devtools.SwitchTrace.mark("T", countWarm() + " " + pinned + " " + (evicted ? 1 : 0));
		}
	}

	function restoreEvictedSelections(key:String):Void {
		for (pane in panes) for (view in pane.tabs) {
			var selectionKey = key + "|" + pane.id + "|" + view.document.id, snapshot = evictedSelections.get(selectionKey);
			if (snapshot == null) continue;
			evictedSelections.remove(selectionKey);
			var x = view.scrollX(), y = view.scrollY();
			try {
				view.selection.restoreSnapshot(view.document.buffer, snapshot);
				view.restoreScroll(x, y);
			} catch (_:Dynamic) {}
		}
	}

	function countWarm():Int {
		var count = 0;
		for (_ in contextLayouts.keys()) count++;
		return count;
	}

	function evictable(state:UiContextLayout):Bool {
		if (state.panelTerminals.length > 0 || state.hiddenTerminals.length > 0) return false;
		for (pane in state.panes) for (item in pane.items) {
			var view = UiEditorTabs.document(item);
			if (view == null) { if (UiEditorTabs.smartLog(item) == null) return false; }
			else if (view.diffDocument != null) return false;
		}
		return true;
	}

	public function initializeContext(key:String):Void {
		contextKey = key;
		if (defaultContextLines.length == 0) defaultContextLines = [for (line in chromeLines(layoutLines())) if (StringTools.startsWith(line, "L\t")) line];
	}

	static function chromeLines(lines:Array<String>):Array<String> return [for (line in lines)
		if (StringTools.startsWith(line, "D\t") || StringTools.startsWith(line, "Q\t") ||
			StringTools.startsWith(line, "B\tsidebar\t") || StringTools.startsWith(line, "L\t") || StringTools.startsWith(line, "N\t")) line];

	public function sessionLines():Array<String> {
		var result = layoutLines();
		for (line in captureWindowLayout()) result.push(line);
		result.push(session.ContextLayoutStore.activeLine(contextKey));
		var keys = [for (key in contextLayouts.keys()) key];
		for (key in pendingContextLayouts.keys()) if (keys.indexOf(key) < 0) keys.push(key);
		keys.sort(Reflect.compare);
		for (key in keys) if (key != contextKey) {
			var state = contextLayouts.get(key);
			var lines = state == null ? serializePending(pendingContextLayouts.get(key)) : layoutLines(state);
			if (lines != null) result.push(session.ContextLayoutStore.layoutLine(key, lines));
		}
		return result;
	}

	function serializePending(lines:Null<Array<String>>):Null<Array<String>> {
		if (lines == null) return null;
		var result:Array<String> = [];
		for (line in lines) {
			var fields = line.split("\t");
			if (fields.length == 9 && (fields[0] == "V" || fields[0] == "T")) {
				var document = contextDocumentRefs.get(fields[7] + ":" + fields[8]);
				if (document != null) {
					fields[7] = document.dirty || !document.hasBackingPath() ? "R" : "P";
					fields[8] = fields[7] == "R" ? document.recoveryId : document.requirePath();
					line = fields.join("\t");
				}
			}
			result.push(line);
		}
		return result;
	}

	function registerContextPanes():Void {
		for (pane in panes) dockActions.model.register(new DockPanelDescriptor(pane.id, "Editor", false, true, null,
			haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content, new haxeon.ui.docking.DockNode.DockPanelGrouping("editors", false)));
	}

	function restoreChrome(lines:Array<String>):Void {
		clearZoom();
		dockActions.model.setDefaultLayout(fallbackDockLayout(defaultDockLayout, panes[0].id));
		for (line in lines) {
			var fields = line.split("\t");
			if (fields.length == 4 && fields[0] == "D" && fields[1] == "dock" && fields[2] == "1") dockActions.model.restoreJson(fields[3]);
		}
		if (restoreSidebar != null) restoreSidebar(lines);
		if (restoreExtraLayout != null) restoreExtraLayout(lines);
		for (pane in panes) if (!dockActions.model.isOpen(pane.id)) dockActions.model.open(pane.id);
	}

	/**
		Given the chrome lines of the context being left, the ones a context without a saved layout starts with, on top
		of the defaults. Null starts every such context from the defaults alone.
	**/
	public var firstContextLines:Null<Array<String>->Array<String>>;

	/** Set around a switch the user made from a sidebar row: the editor does not take the keyboard from the row. */
	public var keepFocusOnSwitch = false;

	/** A context switch detaches views, never closes their documents or shells. */
	public function switchContext(key:String):Void {
		if (key == contextKey) return;
		var started = Sys.time();
		contextUse.remove(contextKey); contextUse.unshift(contextKey);
		contextUse.remove(key);
		var leaving = chromeLines(layoutLines());
		contextLayouts.set(contextKey, new UiContextLayout(panes, activePane, panelTerminals, hiddenTerminals,
			activePanelTerminalIndex, leaving, history()));
		beforeContextDetach();
		clearZoom();
		focus.activate(null);
		dismissLanguagePopup();
		closeCommandView();
		for (pane in panes) dockActions.model.unregister(pane.id);
		panes.truncate(0); panelTerminals.truncate(0); hiddenTerminals.truncate(0); activePanelTerminalIndex = -1;
		history().truncate(0);
		contextKey = key;
		beforeContextRestore();
		var saved = contextLayouts.get(key);
		contextLayouts.remove(key);
		lastSwitchCold = saved == null;
		if (lastSwitchCold) coldSwitches++;
		if (saved != null) {
			for (pane in saved.panes) {
				for (item in pane.items.copy()) { var terminal = UiEditorTabs.terminal(item); if (terminal != null && terminal.disposed) removeTab(pane.items, item); }
				pane.activeIndex = Std.int(Math.min(pane.activeIndex, pane.items.length - 1));
				for (view in pane.tabs) view.restoreScroll(view.scrollX(), view.scrollY());
				panes.push(pane);
			}
			activePane = saved.activePane;
			for (terminal in saved.panelTerminals) if (!terminal.disposed) panelTerminals.push(terminal);
			for (terminal in saved.hiddenTerminals) if (!terminal.disposed) hiddenTerminals.push(terminal);
			activePanelTerminalIndex = saved.activePanelTerminalIndex;
			if (saved.tabHistory != null) for (entry in saved.tabHistory) history().push(entry);
			registerContextPanes(); restoreChrome(saved.chrome);
		} else {
			var lines = pendingContextLayouts.get(key);
			pendingContextLayouts.remove(key);
			// A context shown for the first time may keep some of the chrome the window has now (see firstContextLines).
			if (lines == null) lines = firstContextLines == null ? defaultContextLines : defaultContextLines.concat(firstContextLines(leaving));
			restoreLayoutLines(lines, resolveContextDocument);
			restoreEvictedSelections(key);
		}
		var editorFocused = !keepFocusOnSwitch && dockActions.model.activePanelId == activePane.id;
		pendingEditorFocus = editorFocused; focus.activate(editorFocused ? activeView() : null); notifyActiveTabChanged(); afterContextRestore(); requestFrame();
		// Eviction follows the switch: the new context's first frame never waits for another one's teardown.
		lastSwitchSeconds = Sys.time() - started;
		trimWarmContexts();
	}

	function resolveContextDocument(kind:String, reference:String):Null<Document> {
		var cached = contextDocumentRefs.get(kind + ":" + reference);
		if (cached != null && workspace.documents.documents.indexOf(cached) >= 0) return cached;
		for (document in workspace.documents.documents) if (kind == "R" && document.recoveryId == reference ||
			kind == "P" && document.hasBackingPath() && document.requirePath() == reference) return document;
		return contextResolver == null ? null : contextResolver(kind, reference);
	}

	public function restoreSessionLines(lines:Array<String>, ?resolver:(String, String)->Null<Document>):Void {
		restoreWindowLayout(lines);
		var stored = session.ContextLayoutStore.read(lines);
		contextResolver = resolver;
		for (key in stored.layouts.keys()) {
			var layout = stored.layouts.get(key);
			if (layout == null) continue;
			pendingContextLayouts.set(key, layout);
			// Hydrate documents now so Save All, recovery and rename also see inactive tabs.
			for (line in layout) {
				var fields = line.split("\t");
				if (fields.length != 9 || fields[0] != "V") continue;
				var document = resolveContextDocument(fields[7], fields[8]);
				if (document != null) contextDocumentRefs.set(fields[7] + ":" + fields[8], document);
			}
		}
		// The window that closed last saved its focused context in `lines`; a snapshot file for the same context is
		// that window's own copy or older, so it does not replace `lines`.
		var activeSaved = stored.activeKey == null || sameContextIgnoringMachine(stored.activeKey, contextKey);
		var selected = pendingContextLayouts.get(contextKey);
		pendingContextLayouts.remove(contextKey);
		if (activeSaved) {
			selected = lines;
			for (key in [for (k in pendingContextLayouts.keys()) k]) if (sameContextIgnoringMachine(key, contextKey)) pendingContextLayouts.remove(key);
		}
		if (selected == null) selected = defaultContextLines;
		restoreLayoutLines(selected, resolveContextDocument);
		normalizeMachines();
		pruneContextBookkeeping();
		afterContextRestore();
	}

	/** Saved keys under another machine id move to the current one (parking on a collision), so none linger. */
	function normalizeMachines():Void {
		var current = ContextKey.parse(contextKey);
		if (current == null) return;
		for (key in [for (k in pendingContextLayouts.keys()) k]) {
			var next = ContextKey.withMachine(key, current.machine);
			if (next != key) renameContext(key, next);
		}
	}

	/** The machine segment may still be the placeholder when a session saved under the real id is restored. */
	function sameContextIgnoringMachine(saved:String, current:String):Bool {
		if (saved == current) return true;
		var a = ContextKey.parse(saved), b = ContextKey.parse(current);
		return a != null && b != null && a.workspace == b.workspace && a.group == b.group;
	}

	function retainedViews():Array<UiDocumentView> {
		var result = allViews();
		for (state in contextLayouts) for (pane in state.panes) for (view in pane.tabs) result.push(view);
		return result;
	}

	function pendingDocument(document:Document):Bool {
		for (layout in pendingContextLayouts) for (line in layout) {
			var fields = line.split("\t");
			if (fields.length == 9 && fields[0] == "V" && contextDocumentRefs.get(fields[7] + ":" + fields[8]) == document) return true;
		}
		return false;
	}

	function validEditorPaneId(id:String):Bool {
		if (id == "editor") return true;
		if (!StringTools.startsWith(id, "editor-pane-")) return false;
		var suffix = id.substring(12), number = Std.parseInt(suffix);
		return number != null && number > 0 && Std.string(number) == suffix;
	}

	function fallbackDockLayout(node:DockNode, editorId:String):DockNode {
		return switch node {
			case DockNode.Panel(id): DockNode.Panel(id == "editor" ? editorId : id);
			case DockNode.Split(axis, ratio, first, second):
				DockNode.Split(axis, ratio, fallbackDockLayout(first, editorId), fallbackDockLayout(second, editorId));
			case DockNode.Tabs(ids, selected):
				DockNode.Tabs([for (id in ids) id == "editor" ? editorId : id], selected == "editor" ? editorId : selected);
			case DockNode.Empty: DockNode.Empty;
		};
	}

	function restoreLayoutLines(lines:Array<String>, ?resolver:(String, String) -> Null<Document>):Void {
		var retainedTerminals:Map<String, UiTerminalTab> = [];
		for (terminal in panelTerminals.concat(hiddenTerminals)) retainedTerminals.set(terminal.id, terminal);
		for (pane in panes) for (item in pane.items) {
			var terminal = UiEditorTabs.terminal(item); if (terminal != null) retainedTerminals.set(terminal.id, terminal);
		}
		hiddenTerminals.truncate(0);
		panelTerminals.truncate(0);
		activePanelTerminalIndex = -1;
		focus.activate(null);
		for (pane in panes) for (item in pane.items) {
			var image = UiEditorTabs.image(item);
			if (image != null) image.dispose();
		}
		for (view in allViews()) view.dispose();
		for (pane in panes) dockActions.model.unregister(pane.id);
		panes.truncate(0);
		var modern = false;
		var snapshot:Null<String> = null, selectedPane:Null<String> = null;
		for (raw in lines) {
			var fields = raw.split("\t");
			if (fields.length == 4 && fields[0] == "D" && fields[1] == "dock" && fields[2] == "1") snapshot = fields[3];
			if (fields.length == 2 && fields[0] == "Q") selectedPane = fields[1];
			if (fields.length != 2 || fields[0] != "P" || !validEditorPaneId(fields[1]) || paneById(fields[1]) != null) continue;
			modern = true;
			var pane = new UiEditorPane(fields[1]);
			panes.push(pane);
			dockActions.model.register(new DockPanelDescriptor(pane.id, "Editor", false, true, null, haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content, new haxeon.ui.docking.DockNode.DockPanelGrouping("editors", false)));
			if (pane.id != "editor") {
				var number = Std.parseInt(pane.id.substring(12));
				if (number != null && number >= nextPaneId) nextPaneId = number + 1;
			}
		}
		if (panes.length == 0) {
			var pane = new UiEditorPane("editor");
			panes.push(pane);
			dockActions.model.register(new DockPanelDescriptor(pane.id, "Editor", false, true, null, haxeon.ui.docking.DockNode.DockPanelHeaderMode.Content, new haxeon.ui.docking.DockNode.DockPanelGrouping("editors", false)));
		}
		activePane = panes[0];
		for (raw in lines) {
			var fields = raw.split("\t");
   if(fields[0]=="C" && fields.length==6) {
    var pane=paneById(fields[1]), reference=ResourceViewIdentity.decode(fields[3]), restore=restoreAgent;
    if(pane!=null&&reference!=null&&reference.workspaceRoot!=null&&restore!=null) {
     pane.items.push(UiEditorTab.Agent(restore(fields[4],reference.resource,reference.workspaceRoot,fields[5])));
     if(fields[2]=="1"||pane.activeIndex<0) pane.activeIndex=pane.items.length-1;
    }
    continue;
   }

			if ((fields.length == 5 || fields.length == 6 || fields.length == 7) && fields[0] == "Y") {
				var reference:Null<ResourceViewIdentity.ResourceReference> = fields.length == 7 ? ResourceViewIdentity.decode(fields[6]) : {resource: fields[2], workspaceRoot: fields[4]};
				if (reference == null) continue;
				var terminal = resolveTerminal(fields[2], fields[3], fields[4], fields.length >= 6 ? fields[5] == "1" : StringTools.startsWith(fields[2], "workspace-terminal-"), reference.resource, reference.workspaceRoot == null ? fields[4] : reference.workspaceRoot, retainedTerminals);
				if (terminal != null) {
					panelTerminals.push(terminal);
					if (fields[1] == "1" || activePanelTerminalIndex < 0) activePanelTerminalIndex = panelTerminals.length - 1;
				}
				continue;
			}
			if (modern && (fields.length == 6 || fields.length == 7 || fields.length == 8) && fields[0] == "X") {
				var pane = paneById(fields[1]);
				var reference:Null<ResourceViewIdentity.ResourceReference> = fields.length == 8 ? ResourceViewIdentity.decode(fields[7]) : {resource: fields[3], workspaceRoot: fields[5]};
				if (reference == null) continue;
				var terminal = pane == null ? null : resolveTerminal(fields[3], fields[4], fields[5], fields.length >= 7 ? fields[6] == "1" : StringTools.startsWith(fields[3], "workspace-terminal-"), reference.resource, reference.workspaceRoot == null ? fields[5] : reference.workspaceRoot, retainedTerminals);
				if (pane != null && terminal != null) {
					pane.items.push(UiEditorTab.Terminal(terminal));
					if (fields[2] == "1" || pane.activeIndex < 0) pane.activeIndex = pane.items.length - 1;
				}
				continue;
			}
			if (modern && fields.length == 4 && fields[0] == "B") {
				var pane = paneById(fields[1]);
				if (pane != null) try {
					workspace.fileSystem.read(fields[3]);
				} catch (error:Dynamic) {
					if (Std.isOfType(error, UnsupportedTextFile)) {
						pane.items.push(UiEditorTab.UnsupportedFile(new UiUnsupportedFileTab(cast error, false)));
						if (fields[2] == "1" || pane.activeIndex < 0) pane.activeIndex = pane.items.length - 1;
					}
				}
				continue;
			}
			if (modern && fields.length == 4 && fields[0] == "I") {
				var pane = paneById(fields[1]);
				if (pane != null && UiImageTab.supports(fields[3])) try {
					pane.items.push(UiEditorTab.Image(new UiImageTab(fields[3], false)));
					if (fields[2] == "1" || pane.activeIndex < 0) pane.activeIndex = pane.items.length - 1;
				} catch (_:Dynamic) {} // Missing or unreadable images do not block session restore.
				continue;
			}
			if (fields.length != 9 || fields[0] != (modern ? "V" : "T")) continue;
			var pane = modern ? paneById(fields[1]) : panes[0];
			if (pane == null) continue;
			var document = resolver == null ? null : resolver(fields[7], fields[8]);
			if (document == null) continue;
			var view = new UiDocumentView(document, new BufferSelection(), scrollSettings);
			var line = Std.parseInt(fields[3]), column = Std.parseInt(fields[4]);
			if (line != null && column != null) view.restoreCursor(line, column);
			var scrollX = Std.parseInt(fields[5]), scrollY = Std.parseInt(fields[6]);
			if (scrollX != null && scrollY != null) view.restoreScroll(scrollX, scrollY);
			pane.items.push(UiEditorTab.Document(view));
			if (fields[2] == "1" || pane.activeIndex < 0) pane.activeIndex = pane.items.length - 1;
		}
		for (terminal in retainedTerminals) terminal.dispose();
		dockActions.model.setDefaultLayout(fallbackDockLayout(defaultDockLayout, panes[0].id));
		var snapshotRestored = snapshot != null && dockActions.model.restoreJson(snapshot);
		if (restoreSidebar != null) restoreSidebar(lines);
		if (restoreExtraLayout != null) restoreExtraLayout(lines);
		// Invalid/older layouts still reopen every resolved pane and document.
		for (pane in panes) if (!dockActions.model.isOpen(pane.id)) dockActions.model.open(pane.id);
		var requested = selectedPane == null ? null : paneById(selectedPane);
		if (requested != null) activePane = requested;
		// Transient comparisons are not restored; their empty groups must not reserve editor space.
		for (pane in panes.copy()) if (pane.items.length == 0 && panes.length > 1) closePane(pane.id, true);
		if (!snapshotRestored) dockActions.model.activate(activePane.id);
		pendingEditorFocus = dockActions.model.activePanelId == activePane.id;
		focus.activate(pendingEditorFocus ? activeView() : null);
		notifyActiveTabChanged();
		requestFrame();
	}

	function resolveTerminal(id:String, title:String, cwd:String, remote:Bool, resource:String, workspaceRoot:String, retained:Map<String, UiTerminalTab>):Null<UiTerminalTab> {
		for (terminal in panelTerminals) if (terminal.id == id) return null;
		for (pane in panes) for (item in pane.items) { var terminal = UiEditorTabs.terminal(item); if (terminal != null && terminal.id == id) return null; }
		var existing = retained.get(id);
		if (existing != null) {
			retained.remove(id);
			if (!existing.disposed && existing.cwd == cwd && existing.workspaceRoot == workspaceRoot && existing.remote == remote && existing.resourceId == resource && existing.title == title) return existing;
			existing.dispose();
		}
		var create = restoreTerminal;
		return create == null ? null : create(id, title, cwd, remote, resource, workspaceRoot);
	}

	// -- core.WorkbenchHost: problem / build-output publishing --

	public function setProblemActivationHandler(handler:Problem->Void):Void problemActivationHandler = handler;
	public function activateProblem(problem:Problem):Void problemActivationHandler(problem);

	public function showProblems():Void {
		if (dockActions != null) dockActions.activateProblems();
	}

	public function setBuildDiagnosticHandler(handler:BuildDiagnostic->Void):Void buildDiagnosticHandler = handler;
	public function activateBuildDiagnostic(diagnostic:BuildDiagnostic):Void buildDiagnosticHandler(diagnostic);

	public function showBuildOutput(title:String, output:BuildLog):Void {
		currentBuildTitle = title;
		currentBuildOutput = output;
		if (dockActions != null) dockActions.activateBuild();
	}

	// -- core.WorkbenchHost: language popups --

	public function textInputArea():Null<TextInputArea> {
		if (activeView() == null || caretRectProvider == null) return null;
		var rect = caretRectProvider();
		return rect == null ? null : new TextInputArea(Std.int(Math.floor(rect.x)),
			Std.int(Math.floor(rect.y)), Std.int(Math.ceil(rect.width)), Std.int(Math.ceil(rect.height)));
	}

	public function openLanguageInformation(area:TextInputArea, text:String):Void {
		languageScroll.jumpTo(0.0, 0.0);
		languageInput = null;
		languageKey = null;
		languageAccept = function(item) {};
		languageArea = area;
		var active = activeDocument();
		languageDocumentId = active == null ? -1 : active.id;
		languageInfoText = text;
		languageItems = [];
		languageSignature = null;
		languageKind = text.length == 0 ? LANG_NONE : LANG_INFO;
		if (languageKind != LANG_NONE) languageCapture.resetFocus();
		requestFrame();
	}

	public function openLanguageCompletion(area:TextInputArea, items:Array<CompletionItem>, accept:CompletionItem->Void, ?input:String->Void, ?key:(Int, Int)->Bool):Void {
		languageInput = input;
		languageKey = key;
		languageArea = area;
		var active = activeDocument();
		languageDocumentId = active == null ? -1 : active.id;
		languageItems = items;
		languageAccept = accept;
		languageSelected = 0;
		languageScroll.jumpTo(0.0, 0.0);
		languageInfoText = "";
		languageSignature = null;
		languageKind = items.length == 0 ? LANG_NONE : LANG_COMPLETION;
		if (languageKind != LANG_NONE) languageCapture.resetFocus();
		requestFrame();
	}

	public function openLanguageSignature(area:TextInputArea, help:SignatureHelp):Void {
		languageScroll.jumpTo(0.0, 0.0);
		languageInput = null;
		languageKey = null;
		languageAccept = function(item) {};
		languageArea = area;
		var active = activeDocument();
		languageDocumentId = active == null ? -1 : active.id;
		languageSignature = help;
		languageItems = [];
		languageInfoText = "";
		languageKind = LANG_SIGNATURE;
		languageCapture.resetFocus();
		requestFrame();
	}

	public function handleLanguagePopupKey(key:Int, modifiers:Int):Bool {
		if (languageKind == LANG_NONE) return false;
		if (key == Platform.KEY_ESCAPE) {
			dismissLanguagePopup();
			return true;
		}
		if (languageKind != LANG_COMPLETION || languageItems.length == 0) return false;
		if (modifiers != 0 && (key == Platform.KEY_TAB || key == Platform.KEY_ENTER)) {
			dismissLanguagePopup();
			return false;
		}
		if (modifiers == 0 && (key == Platform.KEY_PAGE_UP || key == Platform.KEY_PAGE_DOWN)) {
			var page = Std.int(Math.max(1.0, languageScroll.viewportHeight / (COMPLETION_ROW_HEIGHT + COMPLETION_ROW_GAP)));
			languageSelected = Std.int(Math.max(0, Math.min(languageItems.length - 1,
				languageSelected + (key == Platform.KEY_PAGE_UP ? -page : page))));
			revealLanguageSelection(); requestFrame(); return true;
		}
		if (languageKey != null && languageKey(key, modifiers)) return true;
		if (key == Platform.KEY_DOWN) {
			languageSelected = (languageSelected + 1) % languageItems.length;
			revealLanguageSelection();
			requestFrame();
			return true;
		}
		if (key == Platform.KEY_UP) {
			languageSelected = (languageSelected + languageItems.length - 1) % languageItems.length;
			revealLanguageSelection();
			requestFrame();
			return true;
		}
		if ((key == Platform.KEY_ENTER || key == Platform.KEY_TAB) && modifiers == 0) {
			acceptLanguageItem(languageSelected);
			return true;
		}
		return false;
	}

	function revealLanguageSelection():Void {
		var top = COMPLETION_PADDING + languageSelected * (COMPLETION_ROW_HEIGHT + COMPLETION_ROW_GAP), bottom = top + COMPLETION_ROW_HEIGHT;
		if (top < languageScroll.offsetY) languageScroll.jumpTo(0.0, top);
		else if (bottom > languageScroll.offsetY + languageScroll.viewportHeight)
			languageScroll.jumpTo(0.0, bottom - languageScroll.viewportHeight);
	}

	public function dismissLanguagePopup():Void {
		if (languageKind != LANG_NONE && activePane.focusTarget != null) dockActions.focusEditor(activePane.focusTarget);
		languageItems = [];
		languageAccept = function(item) {};
		languageInput = null;
		languageKey = null;
		languageKind = LANG_NONE;
		languageArea = null;
		languageDocumentId = -1;
		requestFrame();
	}

	public function isLanguagePopupVisible():Bool return languageKind != LANG_NONE;

	public function handleLanguagePopupText(text:String):Bool {
		if (languageKind != LANG_COMPLETION || languageInput == null) return false;
		languageInput(text);
		return true;
	}

	// -- core.WorkbenchHost: settings & one-time wiring --

	/** Updates motion settings for existing and future document panes. */
	public function applySettings(settings:Settings):Bool {
		scrollSettings = settings.copy();
		for (view in retainedViews()) view.applyScrollSettings(scrollSettings);
		return true;
	}

	public function configureFileActions(actions:FileActions):Void fileActions = actions;
	public function configureWelcomeActions(actions:WelcomeActions):Void welcomeActions = actions;

	// -- Overlay presentation (uikit-specific; not part of core.WorkbenchHost) --

	/** The command-view or language-popup overlay to render this frame, or null for neither. Read during the build: writes nothing. */
	public function overlayView():Null<NkView> {
		if (commandView.active) return commandPicker;
		return languagePopupOnActiveDocument() ? languageCapture : null;
	}

	/**
		Closes a language popup whose document is no longer the active one. `ExosuitApp.submit` calls it before the build,
		which may not write the state that dismissing touches (the frame tick, the editor focus request).
	**/
	public function dismissStaleLanguagePopup():Void {
		if (!commandView.active && languageKind != LANG_NONE && !languagePopupOnActiveDocument()) dismissLanguagePopup();
	}

	function languagePopupOnActiveDocument():Bool {
		if (languageKind == LANG_NONE) return false;
		var active = activeDocument();
		return active != null && active.id == languageDocumentId;
	}


	function acceptLanguageItem(index:Int):Void {
		if (languageKind != LANG_COMPLETION || index < 0 || index >= languageItems.length) return;
		var item = languageItems[index], accept = languageAccept;
		dismissLanguagePopup();
		accept(item);
	}

	function languagePopup(content:NkView):NkView {
		var area = textInputArea();
		if (area == null) area = languageArea;
		// Popup places itself by an anchor rectangle given when it is described (haxeon 892c37c80), no longer by a provider
		// read after layout: the caret's rectangle now.
		var provider = caretRectProvider;
		var caret = provider == null ? null : provider();
		return new Popup(content, area == null ? 0.0 : area.x,
			area == null ? 0.0 : area.y + area.height, null, dismissLanguagePopup, anchor: caret, modal: false);
	}

	function buildLanguagePopupContent():NkView {
		return new OverlayBuilderView(function(context) {
			var rows:Array<NkView> = [];
			var panelStyle = new LayoutStyle();
			panelStyle.width = LayoutAxis.fixed(Math.max(1.0, Math.min(380.0, context.viewportWidth - 16.0)));
			panelStyle.padding = new Insets(10.0, COMPLETION_PADDING, 10.0, COMPLETION_PADDING);
			panelStyle.background = Color.rgba(0.11, 0.11, 0.13, 0.98);
			panelStyle.direction = LayoutDirection.TopToBottom;
			panelStyle.childGap = COMPLETION_ROW_GAP;
			switch languageKind {
				case LANG_COMPLETION:
					var content = new CompletionPopupContent(languageItems, languageSelected, languageScroll, function(index) {
						if (languageSelected != index) { languageSelected = index; requestFrame(); }
					}, acceptLanguageItem);
					return languagePopup(content);
				case LANG_SIGNATURE:
					var help = languageSignature;
					if (help != null) {
						rows.push(new Text(help.label, null, Color.rgba(1.0, 1.0, 1.0, 1.0), TextStyleOverride.text(Length.px(13.0))));
						if (help.documentation.length > 0)
							rows.push(new Text(help.documentation, null, Color.rgba(0.75, 0.75, 0.78, 1.0), TextStyleOverride.text(Length.px(12.0))));
					}
				default:
					rows.push(new Text(languageInfoText, null, Color.rgba(1.0, 1.0, 1.0, 1.0), TextStyleOverride.text(Length.px(13.0))));
			}
			var keyed:Array<Keyed> = [for (index in 0...rows.length) new Keyed("row" + index, rows[index])];
			var content = new Column(keyed, panelStyle);
			var area = textInputArea();
			if (area == null) area = languageArea;
			var scrollStyle = new LayoutStyle();
			scrollStyle.width = panelStyle.width;
			var maxHeight = Math.max(1.0, context.viewportHeight - 16.0);
			scrollStyle.height = LayoutAxis.fit(0.0, maxHeight);
			var scroll = new ScrollView(content, scrollStyle, haxeon.ui.widgets.scroll.ScrollView.ScrollAxis.Vertical, languageScroll);
			return languagePopup(scroll);
		});
	}
}

/** A closed document tab: its file and the place it had in its pane. */
private class ClosedTab {
	public final path:String;
	public final index:Int;
	public function new(path:String, index:Int) { this.path = path; this.index = index; }
}

private class ScmSideBySidePair {
	public final identity:String;
	public final before:UiDocumentView;
	public final after:UiDocumentView;
	public final rightPaneId:String;
	public final diff:scm.ScmDiffDocument;
	public var lastBeforeY:Float = 0.0;
	public var lastAfterY:Float = 0.0;
	public function new(identity:String, before:UiDocumentView, after:UiDocumentView, rightPaneId:String,
			diff:scm.ScmDiffDocument) {
		this.identity = identity;
		this.before = before;
		this.after = after;
		this.rightPaneId = rightPaneId;
		this.diff = diff;
	}
}

/** Rebuild an overlay with the current viewport and retained UI context each frame. */
private class OverlayBuilderView implements NkView {
	final factory:haxeon.ui.core.BuildContext->NkView;

	public function new(factory:haxeon.ui.core.BuildContext->NkView) {
		this.factory = factory;
	}

	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.ViewRoot
		return factory(context).build(context);
}

/**
 * uikit-side actions `UiWorkbenchHost` needs from `ExosuitApp`'s
 * `DockWorkspaceModel`, wired once when `ExosuitApp` builds this host
 * (mirroring how `core.Application` wires `FileActions`/`WelcomeActions`
 * into the host, just in the other direction).
 */
typedef DockActions = {
	model:DockWorkspaceModel,
	focusEditor:NodeId->Void,
	editorPreedit:(NodeId, haxeon.ui.core.UiEvent)->Void,
	toggleSidebar:Void->Bool,
	activateExplorer:Void->Void,
	activateProblems:Void->Void,
	activateBuild:Void->Void
}
