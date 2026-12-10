import workspace.client.RemoteViewSource;
import haxe.Json;
import sys.FileSystem;
import sys.io.File;
import ui.ExosuitApp;
import ui.UiEditorTabs;

/**
	Remembers the phone's last view (machine, workspace, and the terminal or session that was open) in the app's
	private files, and reopens it after a cold start. A target that is gone falls back to the machine list.

	Polled once per frame. While a saved view is waiting to be restored nothing is written, so a start that never
	reaches the target does not overwrite it; once the restore finished (or gave up) the view that is on screen is
	what gets saved, and leaving the workspace clears it.

	The saved view also says whether this phone controlled the terminal. A reopened terminal never takes control from
	another client by itself: when the phone held control before, its pane asks "Take control back?" (Take control /
	Not now) and the person decides. A phone that was an observer comes back as one, with no question.
**/
class PhoneLastView {
	/** Seconds a restore waits for the machine, its directory and the workspace catalog before giving up. */
	static inline final RESTORE_SECONDS = 40.0;

	final path:String;
	final remote:RemoteViewSource;
	final app:ExosuitApp;
	final clock:Void->Float;
	var pending:Null<{machine:String, workspace:String, kind:String, id:String, controlling:Bool}>;
	var startedAt = -1.0;
	var saved = "";
	var hasSavedScalars = false;
	var savedHasOpen = false;
	var savedMachine:Null<String> = null;
	var savedWorkspace:Null<String> = null;
	var savedKind = "";
	var savedId = "";
	var savedControlling = false;
	var terminalShown = false;
	var holdUntilOpen = false;
	/** Reused scratch list for terminal lookups so polling allocates no temporary arrays. */
	final terminalTabs:Array<ui.UiTerminalTab> = [];

	public function new(filesRoot:String, remote:RemoteViewSource, app:ExosuitApp, clock:Void->Float) {
		this.path = filesRoot + "/last-view.json";
		this.remote = remote;
		this.app = app;
		this.clock = clock;
		try {
			if (FileSystem.exists(path)) {
				var content = File.getContent(path);
				var value:Dynamic = Json.parse(content);
				if (value != null && value.machine != null && value.workspace != null) {
					var kind:String = value.kind == null ? "" : value.kind;
					var id:String = value.id == null ? "" : value.id;
					var controlling:Bool = value.controlling == true;
					pending = {machine: value.machine, workspace: value.workspace, kind: kind, id: id, controlling: controlling};
					saved = content;
					hasSavedScalars = true;
					savedHasOpen = true;
					savedMachine = value.machine;
					savedWorkspace = value.workspace;
					savedKind = kind;
					savedId = id;
					savedControlling = controlling;
				}
			}
		} catch (_:Dynamic) pending = null;
	}

	public function poll():Void {
		var phoneShell = app.isPhoneShell();
		var focused = phoneShell ? app.focusedShellView() : null;
		var focusedPane = focused != null ? terminalPane(focused) : null;
		releaseKeyboard(phoneShell, focusedPane);
		if (pending != null) restore();
		else save(phoneShell, focused, focusedPane);
	}

	/** Closing the terminal view must close the soft keyboard: the terminal's blur does not run when its view leaves the tree. */
	function releaseKeyboard(phoneShell:Bool, focusedPane:Null<ui.TerminalPane>):Void {
		var shown = false;
		if (phoneShell) {
			shown = focusedPane != null;
		} else {
			var tab = app.host.activeTab();
			shown = tab != null && UiEditorTabs.terminal(tab) != null && !app.sidebar.visible;
		}
		if (terminalShown && !shown) app.context().textInput.deactivate();
		terminalShown = shown;
	}

	function give_up():Void pending = null;

	/**
		An invitation link arrived (`AndroidExosuitFactory.prefillPairing`): the person came to pair, so a restore still
		waiting is given up for this start and the Remote panel stays on screen. Nothing is written until a workspace is open
		again, so the saved view is kept for the next start instead of being cleared by this one.
	**/
	public function yieldToPairing():Void {
		pending = null;
		holdUntilOpen = true;
	}

	/** The pane of an open workspace terminal, wherever it is shown: an editor tab, or the terminal panel when the Workbench
	    was not the sidebar's page as it opened. */
	function terminalPane(id:String):Null<ui.TerminalPane> {
		var found:Null<ui.TerminalPane> = null;
		for (tab in app.host.collectTerminalTabs(terminalTabs))
			if (tab.remote && !tab.disposed && tab.resourceId == id && Std.isOfType(tab.panel, ui.TerminalPane)) {
				found = cast tab.panel;
				break;
			}
		terminalTabs.truncate(0);
		return found;
	}

	function restore():Void {
		var wanted = pending;
		if (wanted == null) return;
		if (startedAt < 0) startedAt = clock();
		if (clock() - startedAt > RESTORE_SECONDS * 1000) return give_up();
		switch remote.reopen(wanted.machine, wanted.workspace) {
			case Gone: return give_up();
			case Waiting: return;
			case Open:
		}
		if (app.isPhoneShell()) app.restorePhoneWorkspace(wanted.workspace);
		if (wanted.kind == "") return give_up();
		var client = remote.workbenchService();
		if (wanted.kind == "terminal") {
			var catalog = client.terminalCatalog();
			if (catalog == null || !client.canReadTerminals()) return;
			for (record in catalog.terminals) if (record.id == wanted.id) {
				if (app.terminalTabs.openCatalogTerminal(client, record)) {
					// It opens as any terminal does. If another client took control while this phone was gone, the person is asked.
					var pane = wanted.controlling ? terminalPane(wanted.id) : null;
					if (pane != null) pane.offerControlBack();
					if (app.isPhoneShell()) app.focusView(wanted.id);
					give_up();
				}
				return;
			}
			give_up();
		} else if (wanted.kind == "agent") {
			var agents = client.agentService().agents();
			if (agents == null) return;
			for (record in agents.records) if (record.id == wanted.id) {
				app.agentTabs.openCodexAgent(record.id, client);
				if (app.isPhoneShell()) app.focusView(wanted.id);
				return give_up();
			}
			give_up();
		} else give_up();
	}

	function save(phoneShell:Bool, focused:Null<String>, focusedPane:Null<ui.TerminalPane>):Void {
		var open = remote.openView();
		if (holdUntilOpen) {
			if (open == null) return;
			holdUntilOpen = false;
		}
		var hasOpen = open != null;
		var machine:Null<String> = open != null ? open.machine : null;
		var workspace:Null<String> = open != null ? open.workspace : null;
		var kind = "", id = "", controlling = false;
		if (open != null) {
			if (phoneShell) {
				if (focused != null) {
					if (focusedPane != null) {
						kind = "terminal";
						id = focused;
						controlling = focusedPane.controlling() || focusedPane.controlOfferOpen();
					} else {
						for (editorPane in app.host.panes) for (item in editorPane.items) {
							var agent = UiEditorTabs.agent(item);
							if (agent != null && agent.resource == focused) {
								kind = "agent";
								id = agent.resource;
								break;
							}
						}
					}
				}
			} else {
				var tab = app.host.activeTab();
				if (tab != null) {
					var terminal = UiEditorTabs.terminal(tab);
					var agent = UiEditorTabs.agent(tab);
					if (terminal != null && terminal.remote) {
						kind = "terminal"; id = terminal.resourceId;
						// An unanswered question counts as control: a phone killed again before the answer asks again.
						if (Std.isOfType(terminal.panel, ui.TerminalPane)) {
							var pane:ui.TerminalPane = cast terminal.panel;
							controlling = pane.controlling() || pane.controlOfferOpen();
						}
					}
					else if (agent != null) { kind = "agent"; id = agent.resource; }
				}
			}
		}
		// Short-circuit before Json.stringify so idle frames allocate ZERO JSON/strings (P0-13/P0-23).
		if (hasSavedScalars && hasOpen == savedHasOpen && machine == savedMachine && workspace == savedWorkspace
			&& kind == savedKind && id == savedId && controlling == savedControlling) return;
		hasSavedScalars = true;
		savedHasOpen = hasOpen;
		savedMachine = machine;
		savedWorkspace = workspace;
		savedKind = kind;
		savedId = id;
		savedControlling = controlling;
		var text = hasOpen
			? Json.stringify({machine: machine, workspace: workspace, kind: kind, id: id, controlling: controlling})
			: "";
		if (text == saved) return;
		saved = text;
		try {
			if (text == "") { if (FileSystem.exists(path)) FileSystem.deleteFile(path); }
			else File.saveContent(path, text);
		} catch (_:Dynamic) {}
	}
}
