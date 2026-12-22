package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Insets;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import workspace.client.WorkspaceWorkbenchClient;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceAgentProtocol;

/** Discovery and explicit attachment stay pinned to the group chosen when the dialog opens. */
class AgentAttachPanel implements View {
	final client:WorkspaceWorkbenchClient;
	final group:WorkspaceGroup;
	final cwd:String;
	final owner:String;
	final done:Void->Void;
	final open:AgentRecord->Void;
	final requestFrame:Void->Void;
	var filter = "";
	var threadId = "";
	var last:Null<AgentDiscovery>;
	final threads:Array<AgentThread> = [];

	public function new(client:WorkspaceWorkbenchClient, group:WorkspaceGroup, cwd:String,
		done:Void->Void, open:AgentRecord->Void, requestFrame:Void->Void) {
		this.client = client; this.group = group; this.cwd = cwd;
		this.done = done; this.open = open; this.requestFrame = requestFrame;
		var catalog = client.terminalCatalog(); owner = catalog == null ? "" : catalog.instance;
		client.agentService().discoverAgents(group.id, null);
	}

	public function isCurrent():Bool {
		var catalog = client.terminalCatalog();
		if (catalog == null || catalog.instance != owner) return false;
		for (candidate in catalog.groups) if (candidate.id == group.id) return candidate.revision == group.revision;
		return false;
	}

	function attach(id:String):Void {
		if (!isCurrent() || client.agentService().agentCreation() != null) return;
		client.agentService().createAgent(group.id, id, function(resource) { done(); open(resource); });
		requestFrame();
	}

	public function build(context:BuildContext):ViewRoot {
		var service = client.agentService();
		var found = service.discoveredAgents();
		if (found != null && found != last) {
			last = found;
			for (thread in found.threads) if (thread.cwd == cwd) {
				var duplicate = false;
				for (existing in threads) if (existing.id == thread.id) duplicate = true;
				if (!duplicate) threads.push(thread);
			}
		}
		var enabled = isCurrent() && service.canControlAgents() && service.agentCreation() == null;
		var search = new TextField(filter, function(value) { filter = value; requestFrame(); },
			label:"Search Codex threads", placeholder:"Search threads in this directory", styleId:"codex-thread-search");
		var results:Array<Keyed> = [];
		for (thread in threads) if (filter == "" || thread.title.toLowerCase().indexOf(filter.toLowerCase()) >= 0) {
			var selected = thread;
			var buttonStyle = new LayoutStyle(); buttonStyle.width = LayoutAxis.stretch();
			var button = new Button(thread.title == "" ? "Untitled thread" : thread.title, buttonStyle,
				function() attach(selected.id), enabled: enabled, styleId: "attach-thread-" + thread.id);
			results.push(new Keyed(thread.id, button));
		}
		if (results.length == 0) results.push(new Keyed("empty", new Text(found == null && service.agentError() == null
			? "Finding threads…" : threads.length == 0 ? "No threads found in this directory." : "No matching threads.")));
		if (found != null && found.next != null) {
			var more = new Button("More threads", null, function() service.discoverAgents(group.id, found.next), enabled: enabled, styleId: "codex-more-threads");
			results.push(new Keyed("more", more));
		}
		var listStyle = new LayoutStyle(); listStyle.width = LayoutAxis.stretch(); listStyle.childGap = 4;
		var viewportStyle = new LayoutStyle(); viewportStyle.width = LayoutAxis.stretch(); viewportStyle.height = LayoutAxis.fixed(220);
		var id = new TextField(threadId, function(value) { threadId = value; requestFrame(); },
			label:"Existing Codex thread id", placeholder:"Or paste a thread ID", styleId:"workbench-attach-thread");
		var attachButton = new Button("Attach Codex thread", null, function() attach(StringTools.trim(threadId)),
			enabled: enabled && StringTools.trim(threadId) != "", styleId: "workbench-attach-codex");
		var rows:Array<Keyed> = [new Keyed("scope", new Text("Group: " + group.name)),
			new Keyed("directory", new Text(cwd, null, context.theme.tokens.textSecondary, null, haxeon.ui.theme.TextRole.Caption)),
			new Keyed("search", search), new Keyed("results", new ScrollView(
				new Column(results, listStyle, styleId: "codex-found-threads"), viewportStyle, styleId: "codex-thread-results")),
			new Keyed("id", id), new Keyed("attach", attachButton)];
		if (service.agentError() != null) {
			rows.push(new Keyed("error", new Text(service.agentError())));
			var retry = new Button("Retry discovery", null, function() service.discoverAgents(group.id, null), enabled: enabled, styleId: "codex-retry-discovery");
			rows.push(new Keyed("retry", retry));
		}
		var style = new LayoutStyle(); style.width = LayoutAxis.stretch(); style.childGap = 8;
		return new Column(rows, style, styleId: "codex-attach").build(context);
	}
}
