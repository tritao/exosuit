package ui;

/** One MRU entry in a context's tab activation history. */
typedef UiTabHistoryEntry = {
	var paneId:String;
	var key:String;
}

/** Live, window-owned view state. Documents and terminal sessions keep their identity. */
class UiContextLayout {
	public final panes:Array<UiEditorPane>;
	public final activePane:UiEditorPane;
	public final panelTerminals:Array<UiTerminalTab>;
	public final hiddenTerminals:Array<UiTerminalTab>;
	public var activePanelTerminalIndex:Int;
	public final chrome:Array<String>;
	public final tabHistory:Array<UiTabHistoryEntry>;
	public function new(panes:Array<UiEditorPane>, activePane:UiEditorPane, panelTerminals:Array<UiTerminalTab>,
		hiddenTerminals:Array<UiTerminalTab>, activePanelTerminalIndex:Int, chrome:Array<String>, ?tabHistory:Array<UiTabHistoryEntry>) {
		this.panes = panes.copy(); this.activePane = activePane;
		this.panelTerminals = panelTerminals.copy(); this.hiddenTerminals = hiddenTerminals.copy();
		this.activePanelTerminalIndex = activePanelTerminalIndex; this.chrome = chrome;
		this.tabHistory = tabHistory == null ? [] : tabHistory.copy();
	}
}
