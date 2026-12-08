package controller;

import command.CommandContext;
import command.CommandRegistry;
import core.WorkbenchHost;
import editor.BufferPosition;
import editor.Document;
import language.LanguageServerLauncher;
import language.LanguageServiceClient;
import language.LanguageLocation;
import commandview.CommandViewProvider;
import commandview.CommandViewEntry;
import process.ProcessManager;
import workspace.Workspace;

/**
	User-facing ownership and commands for the optional Haxeon language server.

	A folder's server (Haxeon's LspMain, started directly by LanguageServerLauncher in a checkout) starts when a Haxe file of
	the folder is the active document, not for every one open in the background. The server types every document it is
	given and keeps what it typed until it exits (Haxeon's LspMain: about 840 MB for one Exosuit file, 2.5 GB for six; closing a document
	frees nothing), so it is given only the documents shown in an editor since it started, and edited ones: a restored
	session's background tabs cost nothing until they are looked at.

	It stops once no Haxe file of the folder has been open for IDLE_SECONDS, or none has been the active document for
	BACKGROUND_IDLE_SECONDS; the next Haxe file made active starts a fresh one, which types only what is shown from then on.
	One started with the Start command stays until Stop.
**/
class LanguageController {
	/** How long a folder's server is kept with no Haxe file of the folder open. */
	static inline final IDLE_SECONDS = 60.0;
	/** How long a folder's server is kept while its Haxe files are open but none of them is the active document. */
	static inline final BACKGROUND_IDLE_SECONDS = 600.0;

	public final available:Bool;
	public var onPresentationChanged:Void->Void = function() {};
	public var client(get, never):Null<LanguageServiceClient>;
	final sessions:Map<String, FolderLanguageSession> = [];
	var sessionCount:Int = 0;
	final suppressed:Map<String, Bool> = [];
	var suppressedCount:Int = 0;
	final failedRoots:Map<String, Bool> = [];
	var shuttingDown:Bool = false;
	final navigationBack:Array<LanguageLocation> = [];
	final navigationForward:Array<LanguageLocation> = [];
	var definitionRequest:Int = 0;
	var pendingDefinition:Null<Float->Void>;
	var definitionProgress:String = "";
	public var lastDefinitionTiming(default, null):Dynamic;

	final workspace:Workspace;
	final root:WorkbenchHost;
	final context:CommandContext;
	final commands:CommandRegistry;
	final processes:ProcessManager;
	final executable:String;
	final arguments:Array<String>;
	final settings:Null<Void->config.Settings>;
	final reportError:(String, String)->Void;
	final retiring:Array<FolderLanguageSession> = [];
	public var documentSettings:Null<Document->config.Settings>;

	public function new(workspace:Workspace, root:WorkbenchHost, context:CommandContext, commands:CommandRegistry, processes:ProcessManager,
			executable:String, reportError:(String, String)->Void, ?arguments:Array<String>, available:Bool = true, ?settings:Void->config.Settings) {
		this.available = available && processes.available;
		this.settings = settings;
		this.workspace = workspace;
		this.root = root;
		this.context = context;
		this.commands = commands;
		this.processes = processes;
		this.executable = executable;
		this.arguments = arguments == null ? [] : arguments.copy();
		this.reportError = reportError;
		if (this.available) installCommands();
	}

	function projectFor(document:Null<Document>):Null<workspace.Project> {
		if (document == null || document.path == null) return null;
		var selected:Null<workspace.Project> = null;
		for (project in workspace.projects)
			if (StringTools.startsWith(document.path, StringTools.endsWith(project.root, "/") ? project.root : project.root + "/") &&
				(selected == null || project.root.length > selected.root.length)) selected = project;
		return selected;
	}

	function selectedProject():Null<workspace.Project> {
		var document = activeDocument();
		return document == null ? workspace.activeProject : projectFor(document);
	}

	function get_client():Null<LanguageServiceClient> {
		var project = selectedProject();
		var entry = project == null ? null : sessions.get(project.root);
		return entry == null ? null : entry.service;
	}

	public function semanticTokensFor(document:Document):Null<language.LanguageSemanticSnapshot> {
		var project = projectFor(document), entry = project == null ? null : sessions.get(project.root);
		return entry == null ? null : entry.service.semanticTokensFor(document);
	}

	public function sessionFor(path:String):Null<LanguageServiceClient> {
		var entry = sessions.get(path); return entry == null ? null : entry.service;
	}

	public function hasPendingWork():Bool {
		if (retiring.length > 0) return true;
		if (sessionCount == 0) return false;
		for (entry in sessions) if (entry.service.status != "disabled after repeated failures") return true;
		return false;
	}

	public function statusLabel():String {
		var service = client;
		if (definitionProgress != "") return definitionProgress;
		if (service == null) return "";
		// The window compares the label on every poll: the text is made again only when the status changed.
		if (service.status != labelledStatus) { labelledStatus = service.status; statusText = "Haxeon: " + service.status; }
		return statusText;
	}

	var labelledStatus:Null<String>;
	var statusText:String = "";

	function configuration(project:workspace.Project):config.Settings {
		var local = project.settings;
		return local != null ? local.current : settings == null ? new config.Settings() : settings();
	}

	function commandFor(value:config.Settings):Array<String>
		return settings == null && value.haxeonCommand.length == 0 ? [executable].concat(arguments) : config.LanguageServerCommand.current(value);

	/**
		What a session was started with, to restart it when that changes. `update` asks for every project on every poll, so
		the text is cached per project root and rebuilt only when that root's settings differ from the last ones; the
		environment variables are the process's own, which nothing in it sets.
	**/
	function configurationSignature(rootPath:String, value:config.Settings):String {
		var cached = signedConfigurations.get(rootPath);
		if (cached != null && value.haxeonVerbose == cached.verbose && sameStrings(value.haxeonCommand, cached.command))
			return cached.signature;
		var text = haxe.Json.stringify({command: value.haxeonCommand, verbose: value.haxeonVerbose,
			environment: value.haxeonCommand.length == 0 ? Sys.getEnv("HAXEON_LSP") : "",
			compilerRoot: value.haxeonCommand.length == 0 ? Sys.getEnv("HAXEON_ROOT") : ""});
		signedConfigurations.set(rootPath, new SignedConfiguration(value.haxeonCommand.copy(), value.haxeonVerbose, text));
		return text;
	}

	final signedConfigurations:Map<String, SignedConfiguration> = [];

	function putSession(path:String, entry:FolderLanguageSession):Void {
		if (!sessions.exists(path)) sessionCount++;
		sessions.set(path, entry);
	}

	function removeSession(path:String):Void {
		if (sessions.remove(path)) sessionCount--;
	}

	function suppressRoot(path:String):Void {
		if (!suppressed.exists(path)) suppressedCount++;
		suppressed.set(path, true);
	}

	function unsuppressRoot(path:String):Void {
		if (suppressed.remove(path)) suppressedCount--;
	}

	static function sameStrings(a:Array<String>, b:Array<String>):Bool {
		if (a.length != b.length) return false;
		for (index in 0...a.length) if (a[index] != b[index]) return false;
		return true;
	}

	function launch(project:workspace.Project, value:config.Settings, command:Array<String>, now:Float):Bool {
		// A root has at most one owned process, even during explicit restart.
		var index = retiring.length;
		while (index > 0) {
			index--; var old = retiring[index];
			if (old.path == project.root) { old.service.shutdown(); retiring.splice(index, 1); }
		}
		var service = new LanguageServiceClient(processes, workspace.documents, command[0], command.slice(1), project.root);
		service.launcher = LanguageServerLauncher.forCommand(command, Sys.systemName() == "Windows");
		service.verbose = value.haxeonVerbose;
		var entry = new FolderLanguageSession(project.root, service, configurationSignature(project.root, value));
		entry.activeAt = now;
		// The server keeps every document it typed until it exits: it gets those shown since it started, and edited ones.
		service.includesDocument = document -> {
			var owner = projectFor(document);
			return owner != null && owner.root == project.root && (entry.shown.exists(document.id) || document.dirty);
		};
		service.semanticTokensChanged = function() { if (sessions.get(project.root) == entry) onPresentationChanged(); };
		service.editsApplied = function() { if (sessions.get(project.root) == entry) onPresentationChanged(); };
		service.report = message -> {
			if (sessions.get(project.root) != entry) return;
			entry.failure = message;
			failedRoots.set(project.root, true);
			root.getProblems().replaceOwner(entry.owner + ":status", [feedback.Problem.scoped(entry.owner + ":status", "server",
				feedback.ProblemScope.Project(project.root), message, 1, "Language server")]);
			reportError("language", project.name + ": " + message);
		};
		putSession(project.root, entry);
		return service.start(now);
	}

	/** Starts the selected folder's server; an `explicit` start (the Start command) is not stopped when idle. */
	public function start(explicit:Bool = true):Bool {
		if (!available) { reportError("language", "Language services are unavailable on this host"); return false; }
		var project = selectedProject();
		if (project == null) { reportError("language", "Open a workspace folder before starting Haxeon"); return false; }
		var value = configuration(project);
		if (!value.haxeonEnabled) { reportError("language", "Haxeon language services are disabled in settings"); return false; }
		unsuppressRoot(project.root);
		var existing = sessions.get(project.root);
		if (existing != null && (existing.service.ready || existing.service.status == "initializing" || existing.service.status == "starting")) {
			if (explicit) existing.explicit = true;
			return true;
		}
		if (existing != null) retire(existing, Sys.time());
		var started = launch(project, value, commandFor(value), Sys.time()), entry = sessions.get(project.root);
		if (entry != null) entry.explicit = explicit;
		return started;
	}

	function retire(entry:FolderLanguageSession, now:Float):Void {
		removeSession(entry.path);
		entry.service.stop(now);
		onPresentationChanged();
		if (entry.service.status != "stopped") retiring.push(entry);
		root.getPluginDecorations().removeOwner(entry.owner);
		root.getProblems().removeOwner(entry.owner);
		root.getProblems().removeOwner(entry.owner + ":status");
	}

	/** Whether any language server has a request in flight, is launching/retiring, or has input not yet written. */
	public function busy(?now:Float):Bool {
		var time = now == null ? Sys.time() : now;
		for (entry in retiring) if (entry.service.busy(time)) return true;
		if (sessionCount == 0) return false;
		for (session in sessions) if (session.service.busy(time)) return true;
		return false;
	}

	public function update(now:Float):Void {
		if (pendingDefinition != null) pendingDefinition(now);
		var index = retiring.length;
		while (index > 0) {
			index--; var previous = retiring[index]; previous.service.update(now);
			if (previous.service.status == "stopped") retiring.splice(index, 1);
		}
		if (!available || shuttingDown) return;
		// This runs on every poll: skip empty maps and allocate lists only when something actually went away.
		if (sessionCount > 0) {
			var removed:Null<Array<FolderLanguageSession>> = null;
			for (entry in sessions) {
				var present = false;
				for (project in workspace.projects) if (project.root == entry.path) present = true;
				if (!present) { if (removed == null) removed = []; removed.push(entry); }
			}
			if (removed != null) for (entry in removed) {
				retire(entry, now); unsuppressRoot(entry.path); failedRoots.remove(entry.path); signedConfigurations.remove(entry.path);
			}
		}
		if (suppressedCount > 0) {
			var expired:Null<Array<String>> = null;
			for (path in suppressed.keys()) {
				var present = false; for (project in workspace.projects) if (project.root == path) present = true;
				if (!present) { if (expired == null) expired = []; expired.push(path); }
			}
			if (expired != null) for (path in expired) { unsuppressRoot(path); signedConfigurations.remove(path); }
		}
		for (project in workspace.projects) {
			var value = configuration(project), entry = sessions.get(project.root);
			var reconfigure = false;
			if (entry != null) {
				var fingerprint = configurationSignature(project.root, value);
				reconfigure = entry.configuration != fingerprint;
				if (!value.haxeonEnabled || reconfigure) { retire(entry, now); entry = null; }
			}
			if (!value.haxeonEnabled || suppressed.exists(project.root)) continue;
			if (entry == null && settings != null) {
				var active = activeDocument();
				if (reconfigure || active != null && isHaxe(active.path) && projectFor(active) == project) {
					launch(project, value, commandFor(value), now); entry = sessions.get(project.root);
				}
			}
			if (entry != null) noteActive(entry, project, now);
			if (entry != null && settings != null && !entry.explicit && unused(entry, project, now)) { retire(entry, now); continue; }
			if (entry != null) {
				entry.service.preferredDocument = activeDocument();
				entry.service.update(now);
				if (entry.service.ready && failedRoots.remove(project.root)) root.getNotifications().publish("Haxeon ready: " + project.name);
				if (entry.service.ready && entry.failure.length > 0) { entry.failure = ""; root.getProblems().removeOwner(entry.owner + ":status"); }
				refreshDiagnostics(entry);
			}
		}
	}

	/**
		Records the Haxe files of `project` shown in an editor, in any pane (looked at once a second): the server is given
		them and stays active while any of them remains visible (e.g. alongside a focused split terminal). The active one,
		when it is such a file, is recorded at once and keeps the server in use.
	**/
	function noteActive(entry:FolderLanguageSession, project:workspace.Project, now:Float):Void {
		if (now >= entry.visibleCheckAt) {
			entry.visibleCheckAt = now + 1;
			for (document in root.visibleDocuments())
				if (isHaxe(document.path) && projectFor(document) == project) {
					entry.activeAt = now;
					if (!entry.shown.exists(document.id)) entry.shown.set(document.id, true);
				}
		}
		var active = activeDocument();
		if (active == null || !isHaxe(active.path) || projectFor(active) != project) return;
		entry.activeAt = now;
		if (!entry.shown.exists(active.id)) entry.shown.set(active.id, true);
	}

	/**
		True once no Haxe file of `project` has been open for IDLE_SECONDS, or none has been the active document for
		BACKGROUND_IDLE_SECONDS; looked at once a second.
	**/
	function unused(entry:FolderLanguageSession, project:workspace.Project, now:Float):Bool {
		if (now < entry.idleCheckAt) return false;
		entry.idleCheckAt = now + 1;
		if (now - entry.activeAt >= BACKGROUND_IDLE_SECONDS) return true;
		for (document in workspace.documents.documents)
			if (isHaxe(document.path) && projectFor(document) == project) { entry.unusedSince = -1; return false; }
		if (entry.unusedSince < 0) entry.unusedSince = now;
		return now - entry.unusedSince >= IDLE_SECONDS;
	}

	/** A `.hx` path, compared in place: this runs every frame. */
	static function isHaxe(path:Null<String>):Bool
		return path != null && LanguageServiceClient.haxeSource(path);

	public function stop():Void {
		var project = selectedProject();
		if (project == null) return;
		suppressRoot(project.root);
		var entry = sessions.get(project.root);
		if (entry != null) retire(entry, Sys.time());
		if (pendingDefinition != null) pendingDefinition(Sys.time());
	}

	public function shutdown():Void {
		shuttingDown = true;
		if (pendingDefinition != null) pendingDefinition(Sys.time());
		var entries:Array<FolderLanguageSession> = [for (entry in sessions) entry];
		for (entry in entries) retire(entry, Sys.time());
		for (entry in retiring) entry.service.shutdown();
		retiring.truncate(0); suppressed.clear(); suppressedCount = 0; failedRoots.clear(); signedConfigurations.clear();
	}

	function installCommands():Void {
		commands.add("language:format-document", commandContext -> format(false), commandContext -> supports("format"), "Format Document");
		commands.add("language:format-selection", commandContext -> format(true), commandContext -> {
			var view = context.activeView(), selection = view == null ? null : view.getSelection();
			return supports("range-format") && selection != null && selection.rangeCount() == 1 && selection.hasSelection();
		}, "Format Selection");
		commands.add("language:haxeon-start", commandContext -> start());
		commands.add("language:haxeon-stop", commandContext -> stop(), commandContext -> client != null);
		commands.add("language:hover", commandContext -> hover(), commandContext -> supports("hover"));
		commands.add("language:complete", commandContext -> complete(), commandContext -> supports("completion"));
		commands.add("language:go-to-definition", commandContext -> definition(), commandContext -> activeDocument() != null);
		commands.add("language:go-to-type-definition", commandContext -> definition(true), commandContext -> activeDocument() != null, "Go to Type Definition");
		commands.add("navigation:go-back", _ -> navigateHistory(navigationBack, navigationForward), _ -> navigationBack.length > 0);
		commands.add("navigation:go-forward", _ -> navigateHistory(navigationForward, navigationBack), _ -> navigationForward.length > 0);
		commands.add("language:signature-help", commandContext -> signatureHelp(), commandContext -> supports("signature"));
		commands.add("language:document-symbols", commandContext -> symbols(), commandContext -> supports("symbols"));
		commands.add("language:find-references", commandContext -> references(), commandContext -> supports("references"));
		commands.add("language:rename-symbol", commandContext -> rename(), commandContext -> supports("rename"));
	}

	function format(ranged:Bool):Void {
		var service = client, document = activeDocument(), view = context.activeView();
		if (service == null || document == null || view == null) return;
		var selection = view.getSelection();
		if (selection == null) return;
		var project = projectFor(document), value = documentSettings != null ? documentSettings(document)
			: project != null ? configuration(project) : new config.Settings();
		if (!service.requestFormatting(document, selection, value.indentSize, value.insertSpaces, ranged, Sys.time(), result -> {
			if (!result.applied) reportError("language", result.error);
			else {
				view.cursorChanged();
				// Buffer edits do not request a frame; the formatted text arrives while the window may be idle.
				onPresentationChanged();
			}
		}, () -> client == service && context.activeView() == view)) reportError("language", "Formatting is unavailable for this document");
	}

	function hover():Void {
		var service = client, view = context.activeView(), document = activeDocument();
		if (service == null || view == null || document == null) return;
		service.requestHover(document, new BufferPosition(view.cursorLine(), view.cursorColumn()), Sys.time(), value -> {
			var area = root.textInputArea();
			if (value != null && area != null && context.activeView() == view && client == service) root.openLanguageInformation(area, value);
		});
	}

	function complete():Void {
		var service = client, view = context.activeView(), document = activeDocument();
		if (service == null || view == null || document == null) return;
		var position = new BufferPosition(view.cursorLine(), view.cursorColumn()), revision = document.buffer.stateId,
			from = wordStart(document, position);
		service.requestCompletion(document, position, Sys.time(), items -> {
			if (items.length == 0 || document.buffer.stateId != revision || context.activeView() != view) return;
			new completion.ActiveCompletion(root, view, document, from, position, items,
				() -> context.activeView() == view && client == service).show();
		});
	}

	function currentLocation():Null<LanguageLocation> {
		var view = context.activeView(), document = activeDocument();
		if (view == null || document == null || document.path == null) return null;
		var position = new BufferPosition(view.cursorLine(), view.cursorColumn());
		return new LanguageLocation(document.path, position, position);
	}

	function openLocation(location:LanguageLocation):Bool {
		try {
			var target = root.openDocument(workspace.documents.open(location.path));
			target.restoreCursor(location.from.line, location.from.column);
			target.cursorChanged();
			return true;
		} catch (error:Dynamic) {
			reportError("language", "Could not open definition: " + Std.string(error));
			return false;
		}
	}

	function navigateHistory(from:Array<LanguageLocation>, to:Array<LanguageLocation>):Void {
		if (from.length == 0) return;
		var origin = currentLocation(), destination = from[from.length - 1];
		if (!openLocation(destination)) return;
		from.pop();
		if (origin != null) to.push(origin);
		definitionRequest++;
	}

	function definition(type:Bool = false):Void {
		var label = type ? "Go to Type Definition" : "Go to Definition";
		definitionRequest++;
		var previous = client;
		if (previous != null) previous.cancelDefinition();
		pendingDefinition = null; definitionProgress = "";
		if (client == null) start(false);
		var service = client, view = context.activeView(), document = activeDocument();
		if (view == null || document == null) return;
		if (service == null || (service.ready && !(type ? service.typeDefinitionSupported : service.definitionSupported))) {
			root.getNotifications().publish(label + " is unavailable: " + (service == null ? "start the language server" : service.ready ? "server does not support this navigation" : service.status));
			return;
		}
		var revision = document.buffer.stateId, origin = currentLocation(), request = definitionRequest;
		var position = new BufferPosition(view.cursorLine(), view.cursorColumn());
		var valid = function() return request == definitionRequest && client == service && context.activeView() == view &&
			document.buffer.stateId == revision && view.cursorLine() == position.line && view.cursorColumn() == position.column;
		var navigate = function(location:LanguageLocation) {
			if (!valid()) { root.getNotifications().publish(label + " result changed; run it again"); return; }
			if (openLocation(location)) {
				if (origin != null) { navigationBack.push(origin); if (navigationBack.length > 100) navigationBack.shift(); }
				navigationForward.truncate(0);
			}
		};
		var started = Sys.time(), sent = false, settled = false, sentAt = started;
		var finish = function(outcome:String) {
			settled = true;
			lastDefinitionTiming = {outcome: outcome, readinessMs: (sentAt - started) * 1000, totalMs: (Sys.time() - started) * 1000};
			if (service.verbose) service.log(label + " timing: " + haxe.Json.stringify(lastDefinitionTiming));
			if (request == definitionRequest) { pendingDefinition = null; definitionProgress = ""; }
		};
		pendingDefinition = function(now) {
			if (!valid() || shuttingDown || service.status == "stopping" || service.status == "stopped" || service.status == "disabled after repeated failures") {
				finish("cancelled"); service.cancelDefinition(); return;
			}
			if (now - started >= 30) {
				finish("timeout"); service.cancelDefinition();
				root.getNotifications().publish(label + " timed out"); return;
			}
			if (now - started >= 0.2) definitionProgress = !service.ready ? "Initializing language server…" : sent ? (type ? "Finding type definition…" : "Finding definition…") : "Synchronizing document…";
			if (sent || !service.ready) return;
			if (!(type ? service.typeDefinitionSupported : service.definitionSupported)) { finish("unsupported"); root.getNotifications().publish("Server does not support this navigation"); return; }
			sentAt = now;
			var sendRequest = type ? service.requestTypeDefinition : service.requestDefinition;
			sent = sendRequest(document, position, now, locations -> {
				if (settled) return;
				finish("completed");
				if (!valid()) return;
				if (locations.length == 0) { root.getNotifications().publish(type ? "No type definition found" : "No definition found"); return; }
				if (locations.length == 1) { navigate(locations[0]); return; }
				var entries:Array<CommandViewEntry> = [];
				for (index in 0...locations.length) entries.push(new CommandViewEntry(locations[index].path, locationLabel(locations[index]), Std.string(index)));
				root.openCommandView(new CommandViewProvider(label + ": ", entries, _ -> {}, (entry, query, backwards) -> {
					if (entry == null) return;
					root.closeCommandView();
					var index = Std.parseInt(entry.value);
					if (index != null && index >= 0 && index < locations.length) navigate(locations[index]);
				}));
			}, error -> { if (settled) return; finish("failed"); if (valid()) root.getNotifications().publish(label + " failed: " + error); });
		};
		pendingDefinition(started);
	}

	function signatureHelp():Void {
		var service = client, view = context.activeView(), document = activeDocument();
		if (service == null || view == null || document == null) return;
		service.requestSignatureHelp(document, new BufferPosition(view.cursorLine(), view.cursorColumn()), Sys.time(), value -> {
			var area = root.textInputArea();
			if (value != null && area != null && context.activeView() == view && client == service) root.openLanguageSignature(area, value);
		});
	}

	function symbols():Void {
		var service = client, document = activeDocument(), view = context.activeView();
		if (service == null || document == null || view == null) return;
		var revision = document.buffer.stateId;
		service.requestSymbols(document, Sys.time(), items -> {
			if (client != service || context.activeView() != view || document.buffer.stateId != revision) return;
			var entries:Array<CommandViewEntry> = [], locations:Array<LanguageLocation> = [];
			for (item in items) {
				entries.push(new CommandViewEntry(item.name, item.detail, Std.string(locations.length), locationLabel(item.location)));
				locations.push(item.location);
			}
			openLocations("Document Symbols: ", entries, locations, service, document, revision);
		});
	}

	function references():Void {
		var service = client, document = activeDocument(), view = context.activeView();
		if (service == null || document == null || view == null) return;
		var revision = document.buffer.stateId;
		service.requestReferences(document, new BufferPosition(view.cursorLine(), view.cursorColumn()), Sys.time(), locations -> {
			if (client != service || context.activeView() != view || document.buffer.stateId != revision) return;
			var entries:Array<CommandViewEntry> = [];
			for (index in 0...locations.length) {
				var location = locations[index];
				entries.push(new CommandViewEntry(location.path, locationLabel(location), Std.string(index)));
			}
			openLocations("References: ", entries, locations, service, document, revision);
		});
	}

	function openLocations(prompt:String, entries:Array<CommandViewEntry>, locations:Array<LanguageLocation>, service:LanguageServiceClient,
			document:Document, revision:Int):Void {
		if (entries.length == 0) { root.getNotifications().publish("No " + prompt.toLowerCase().substring(0, prompt.length - 2) + " found"); return; }
		root.openCommandView(new CommandViewProvider(prompt, entries, query -> {}, (entry, query, backwards) -> {
			if (entry == null) return;
			root.closeCommandView();
			if (client != service || document.buffer.stateId != revision) { reportError("language", "Navigation result is stale; run the command again"); return; }
			var index = Std.parseInt(entry.value) ?? 0;
			if (index < 0 || index >= locations.length) return;
			var location = locations[index];
			try {
				var target = root.openDocument(workspace.documents.open(location.path));
				target.selectRange(location.from, location.to); target.cursorChanged();
			} catch (error:Dynamic) reportError("language", "Could not open language result: " + Std.string(error));
		}));
	}

	function rename():Void {
		var service = client, document = activeDocument(), view = context.activeView();
		if (service == null || document == null || view == null) return;
		var revision = document.buffer.stateId, position = new BufferPosition(view.cursorLine(), view.cursorColumn());
		root.openCommandView(new CommandViewProvider("Rename Symbol To: ", [], query -> {}, (entry, query, backwards) -> {
			var name = StringTools.trim(query);
			if (name.length == 0) return;
			root.closeCommandView();
			if (client != service || context.activeView() != view || document.buffer.stateId != revision) { reportError("language", "Rename cancelled: document changed while naming the symbol"); return; }
			if (!service.requestRename(document, position, name, Sys.time(), result -> {
				if (!result.applied) { reportError("language", result.error); return; }
				for (changed in result.documents) root.openDocument(changed);
				root.openDocument(document).cursorChanged();
				root.getNotifications().publish("Renamed symbol in " + result.documents.length + " document(s)");
			})) reportError("language", "Rename is unavailable for this document");
		}));
	}

	static function locationLabel(location:LanguageLocation):String return (location.from.line + 1) + ":" + (location.from.column + 1);

	function refreshDiagnostics(entry:FolderLanguageSession):Void {
		var service = entry.service, owner = entry.owner;
		// Asked on every poll: the diagnostics are compared only when the service's changed or documents opened or closed.
		var count = workspace.documents.documents.length, ids = 0;
		for (document in workspace.documents.documents) ids += document.id;
		if (service.diagnosticsRevision == entry.diagnosticsRevision && count == entry.diagnosticsDocuments && ids == entry.diagnosticsIds)
			return;
		entry.diagnosticsRevision = service.diagnosticsRevision; entry.diagnosticsDocuments = count; entry.diagnosticsIds = ids;
		var parts:Array<String> = [];
		for (document in workspace.documents.documents) {
			for (value in service.diagnosticsFor(document))
				parts.push('${document.id}:${value.from.line}:${value.from.column}:${value.to.line}:${value.to.column}:${value.severity}:${value.message}');
		}
		var fingerprint = parts.join("\n");
		if (fingerprint == entry.diagnostics) return;
		entry.diagnostics = fingerprint;
		var problems = root.getProblems(), decorations = root.getPluginDecorations(), theme = root.getTheme();
		decorations.removeOwner(owner);
		var published:Array<feedback.Problem> = [];
		var identities:Map<String, Int> = [];
		for (document in workspace.documents.documents) {
			var values = service.diagnosticsFor(document);
			for (index in 0...values.length) {
				var value = values[index];
				var identity = document.path + ":" + value.from.line + ":" + value.from.column + ":" + value.message;
				var occurrence = identities.exists(identity) ? identities.get(identity) : 0;
				identities.set(identity, occurrence + 1);
				if (document.path != null) published.push(new feedback.Problem(owner, identity + ":" + occurrence, document.path,
					value.from.line, value.from.column, value.to.column, value.message, value.severity, null, "Language server"));
				for (line in value.from.line...value.to.line + 1) {
					var from = line == value.from.line ? value.from.column : 0;
					var to = line == value.to.line ? value.to.column : document.buffer.line(line).length;
					if (to <= from) continue;
					decorations.add(owner, document.id + ":" + index + ":" + line, document, line, from, to,
						value.severity == 2 ? theme.diagnosticWarning : theme.diagnosticError,
						plugin.PluginDecorationKind.WavyUnderline);
				}
			}
		}
		problems.replaceOwner(owner, published);
	}

	function supports(feature:String):Bool {
		var service = client, document = activeDocument();
		if (service == null || !service.ready || document == null || !service.accepts(document)) return false;
		return feature == "format" ? service.formattingSupported : feature == "range-format" ? service.rangeFormattingSupported : feature == "hover" ? service.hoverSupported : feature == "completion" ? service.completionSupported
			: feature == "signature" ? service.signatureHelpSupported : feature == "symbols" ? service.symbolsSupported
			: feature == "references" ? service.referencesSupported : feature == "rename" ? service.renameSupported : service.definitionSupported;
	}

	function activeDocument():Null<Document> {
		var view = context.activeView();
		return view == null ? null : view.getDocument();
	}

	static function wordStart(document:Document, position:BufferPosition):BufferPosition {
		var result = document.buffer.positionAt(position.line, position.column);
		while (result.column > 0) {
			var previous = document.buffer.positionOffset(result, -1), code = document.buffer.characterCodeAt(previous);
			if (!(code >= 48 && code <= 57 || code >= 65 && code <= 90 || code >= 97 && code <= 122 || code == 95 || code >= 128)) break;
			result = previous;
		}
		return result;
	}
}

private class FolderLanguageSession {
	public final path:String;
	public final owner:String;
	public final service:LanguageServiceClient;
	public final configuration:String;
	public var diagnostics:String = "";
	/** What `diagnostics` was last compared at: the service's diagnostics revision and the open documents' count and ids. */
	public var diagnosticsRevision:Int = -1;
	public var diagnosticsDocuments:Int = -1;
	public var diagnosticsIds:Int = 0;
	public var failure:String = "";
	/** Started by the Start command: kept while idle. */
	public var explicit:Bool = false;
	/** Since when no Haxe file of the folder is open (-1 while one is), and when to look again. */
	public var unusedSince:Float = -1;
	public var idleCheckAt:Float = 0;
	public var visibleCheckAt:Float = 0;
	/** When a Haxe file of the folder was last the active document. */
	public var activeAt:Float = 0;
	/** The documents (by id) shown as the active document since the server started: the ones it is given. */
	public final shown:Map<Int, Bool> = [];
	public function new(path:String, service:LanguageServiceClient, configuration:String) {
		this.path = path; this.service = service; this.configuration = configuration;
		owner = "language:haxeon:" + path;
	}
}

private class SignedConfiguration {
	public final command:Array<String>;
	public final verbose:Bool;
	public final signature:String;
	public function new(command:Array<String>, verbose:Bool, signature:String) {
		this.command = command; this.verbose = verbose; this.signature = signature;
	}
}
