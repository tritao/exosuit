package ui;



import nativekit.ffi.NativeKitTypes;
import haxeon.ui.Path;


import sys.FileSystem;
import sys.io.File;
import workspace.service.WorkspaceFileProtocol.FileSearchMatch;
import workspace.transport.RpcFailures;

/**
	The window's agent session tabs: making a session's tab and the controls its panel uses (folder, branch, worktree,
	images, links, GitHub), and creating sessions with a provider. ExosuitApp owns one.
**/
@:allow(ui)
class AgentTabs {
	final app:ExosuitApp;

	public function new(app:ExosuitApp)
		this.app = app;

	final githubOrigins:Map<String, String> = [];
	final githubOriginsPending:Map<String, Bool> = [];
	final githubOriginsCheckedAt:Map<String, Float> = [];
	/** Last creation error message for PhoneCore to surface immediately (P0-9). */
	public var lastCreateError:Null<String> = null;
 public function resolveClient(root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<workspace.client.WorkspaceWorkbenchClient> {
  if (explicitClient != null) {
   var cat = explicitClient.agentService().agents();
   if (cat != null && cat.root == root) return explicitClient;
  }
  return app.workbenchClient;
 }
 function resolveAttachment(root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<workspace.client.WorkspaceAttachment> {
  var client = resolveClient(root, explicitClient);
  if (client != null && client != app.workbenchClient && Std.isOfType(client, workspace.client.WorkspaceAttachment))
   return cast client;
  return app.workspaceAttachment;
 }
 function makeAgentTab(id:String,resource:String,root:String,title:String,?explicitClient:workspace.client.WorkspaceWorkbenchClient):UiAgentTab {
  var artifactPreviewAvailable = Std.isOfType(app.hostContext, haxeon.ui.host.UiHostContext.DesktopUiHostContext) && SessionArtifactPreview.available();
  var resolveAgentService = function() {
   var client = resolveClient(root, explicitClient);
   return client == null ? null : client.agentService();
  };
  return new UiAgentTab(id,resource,root,title,new CodexSessionPanel(resolveAgentService,resource,root,app.requestFrame,app.editorPalette,app.application.syntaxes,app.workbenchActions.showWorkbenchMenu,
   function(group:String) {
    createProviderAgent(app.application.settings.current.defaultAgentProvider, group);
   }, function(destination) openSessionLink(resource, root, destination, explicitClient), {
    explore: function() {
     if (sessionRecord(resource, root, explicitClient) == null) return;
     if (app.isPhoneShell()) app.focusView("files");
     else app.showSidebarMode("files");
    },
    reviewChanges: function() {
     if (sessionRecord(resource, root, explicitClient) == null) return;
     if (app.isPhoneShell()) {
      if (app.sourceControl.sourceControlSource() == null) app.currentShell().notice("Source control review is not available on this connection.");
      else app.focusView("files");
     } else app.showSidebarMode("scm");
    },
    canCommitChanges: function() return sessionCommitRepository(resource, root, explicitClient) != null,
    commitChanges: function() {
     var repository = sessionCommitRepository(resource, root, explicitClient), source = app.sourceControl.sourceControlSource();
     if (repository == null || source == null) {
      if (app.isPhoneShell()) app.currentShell().notice("Commit is not available on this connection.");
      return;
     }
     app.sourceControl.rememberScmResource(source, repository, null, null);
     if (app.isPhoneShell()) {
      app.currentShell().notice("Commit changes from the desktop Source Control panel.");
     } else {
      app.showSidebarMode("scm");
      app.sourceControl.sourceControlPanel();
      if (app.sourceControl.sourceControlPanelValue != null) app.sourceControl.sourceControlPanelValue.focusCommitMessage();
     }
     app.requestFrame();
    },
    context: function() return sessionWorkspaceLabel(resource, root, explicitClient),
    resolveImage: function(destination) return resolveSessionImage(resource, root, destination, explicitClient),
    loadImage: function(destination, done) readSessionImage(resource, root, destination, done, explicitClient),
    openMessageImage: function(turn,item,imageId,bytes) openSentSessionImage(resource,root,turn,item,imageId,bytes,explicitClient),
    readContext: function(path, done) readSessionContext(resource, root, path, done, explicitClient),
    canCreateWorktree: function() return sessionWorktreeRepository(resource, root, explicitClient) != null,
    newWorktree: function() createSessionWorktree(resource, root, explicitClient),
    worktreeLabel: function() return sessionDirectoryLabel(resource, root, explicitClient),
    branchLabel: function() return sessionBranchLabel(resource, root, explicitClient),
    canSelectWorktree: function() return canSelectSessionDirectory(resource, root, explicitClient),
    selectWorktree: function() selectSessionDirectory(resource, root, explicitClient),
    canSelectBranch: function() return sessionBranchSelectable(resource, root, explicitClient),
    selectBranch: function() selectSessionBranch(resource, root, explicitClient),
    chooseImage: app.desktop == null ? null : function(done) chooseSessionImage(resource, root, done, explicitClient),
    pasteImage: app.desktop == null ? null : function() return SessionClipboardImage.read(),
    canOpenGithub: function() return sessionGithubOrigin(resource, root, explicitClient) != null,
    canOpenPullRequest: function() return sessionGithubOrigin(resource, root, explicitClient) != null && sessionGithubBranch(resource, root, explicitClient) != null,
    githubRepository: function() openSessionGithub(resource, root, false, explicitClient),
    githubPullRequest: function() openSessionGithub(resource, root, true, explicitClient),
    previewArtifact: artifactPreviewAvailable ? function(_, source) {
     var desktopHost:haxeon.ui.host.UiHostContext.DesktopUiHostContext = cast app.hostContext;
     if (!SessionArtifactPreview.open(desktopHost.window.rawValue, source))
      app.application.reportError("agent", "Static artifact preview is unavailable or the source exceeds 512 KiB");
    } : null
   }, function() return app.hostContext == null || !app.hostContext.touchPrimary, function() return app.isPhoneShell()));
 }
 function sessionGithubSource(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<{source:scm.ScmRemoteReader, repository:scm.ScmRepository}> {
  var record = sessionRecord(resource, root, explicitClient), source = record == null ? null : app.sourceControl.sessionSourceControlSource(record.cwd);
  if (record == null || source == null || !Std.isOfType(source, scm.ScmRemoteReader)) return null;
  var reader:scm.ScmRemoteReader = cast source, nearest:Null<scm.ScmRepository> = null;
  for (repository in source.repositories()) if (reader.canReadOrigin(repository.id)
    && workspace.client.SessionLinkTarget.relativeWithin(repository.root, record.cwd) != null
    && (nearest == null || repository.root.length > nearest.root.length)) nearest = repository;
  return nearest == null ? null : {source:reader, repository:nearest};
 }
 function sessionGithubOrigin(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<String> {
  var selected = sessionGithubSource(resource, root, explicitClient);
  if (selected == null) return null;
  // An origin belongs to the repository, not to the source viewing it, so switching groups neither refetches nor grows this.
  var key = root + ":" + selected.repository.id;
	  var checked = githubOriginsCheckedAt.get(key);
	  if (checked != null && Sys.time() - checked >= 30) { githubOrigins.remove(key); githubOriginsCheckedAt.remove(key); }
  if (!githubOrigins.exists(key) && !githubOriginsPending.exists(key)) {
   githubOriginsPending.set(key, true);
   // The session panel's build asks this, and a frame request there would be a write during the build; an answer that
   // arrives before origin() returns (a source that fails at once) is read below by that same build.
   var returned = false;
   selected.source.origin(selected.repository.id, function(result) {
    githubOriginsPending.remove(key);
    var current = sessionGithubSource(resource, root, explicitClient);
    if (current == null || current.source != selected.source || current.repository.id != selected.repository.id) return;
    githubOrigins.set(key, result.error == null && result.value != null ? result.value : "");
	   githubOriginsCheckedAt.set(key, Sys.time());
    if (returned) app.requestFrame();
   });
   returned = true;
  }
  var origin = githubOrigins.get(key);
  return origin == null || origin == "" ? null : origin;
 }
 function sessionGithubBranch(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<String> {
  var selected = sessionGithubSource(resource, root, explicitClient), source = app.sourceControl.sessionScmSource(resource, root, explicitClient);
  if (selected == null || source == null) return null;
  var snapshot = source.snapshot(selected.repository.id);
  return snapshot == null ? null : snapshot.head.branch;
 }
 function openSessionGithub(resource:String, root:String, pullRequest:Bool, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var selected = sessionGithubSource(resource, root, explicitClient), branch = pullRequest ? sessionGithubBranch(resource, root, explicitClient) : null;
  if (selected == null || (pullRequest && branch == null)) return;
  selected.source.origin(selected.repository.id, function(result) {
   var current = sessionGithubSource(resource, root, explicitClient);
   if (current == null || current.source != selected.source || current.repository.id != selected.repository.id
     || (pullRequest && branch != sessionGithubBranch(resource, root, explicitClient))) return;
   var url = result.error == null ? result.value : null;
   if (url == null) { app.application.reportError("source-control", "GitHub origin is unavailable"); return; }
   if (pullRequest) url = scm.GithubRemote.pullRequestPage(url, branch);
   if (url == null || nativekit.ffi.NativeKit.nk_shell_open_url(url) != Result.Ok)
    app.application.reportError("source-control", "Could not open GitHub");
  });
 }
 function chooseSessionImage(resource:String, root:String, done:(Null<String>, Null<haxe.io.Bytes>, Null<String>)->Void, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var dialogs = app.desktop, initial = sessionRecord(resource, root, explicitClient);
  if (dialogs == null || initial == null) { done(null, null, "Image selection is unavailable"); return; }
  dialogs.openFile(function(accepted, paths) {
   if (!accepted || paths == null || paths.length == 0) { done(null, null, null); return; }
   var current = sessionRecord(resource, root, explicitClient);
   if (current == null || current.thread != initial.thread || current.cwd != initial.cwd) { done(null, null, "Session changed while choosing an image"); return; }
   var path = paths[0];
   try {
    var metadata = core.LocalFiles.metadata(path);
    if (metadata == null || metadata.size <= 0 || metadata.size > 2 * 1024 * 1024 || sys.FileSystem.isDirectory(path)) {
     done(null, null, "Choose an image of at most 2 MiB"); return;
    }
    var bytes = sys.io.File.getBytes(path);
    if (bytes.length == 0 || bytes.length > 2 * 1024 * 1024) { done(null, null, "Image is too large"); return; }
    done(haxe.io.Path.withoutDirectory(path), bytes, null);
   } catch (_:Dynamic) done(null, null, "Could not read the selected image");
  }, "Choose an image");
 }
 function readSessionContext(resource:String, root:String, input:String, done:(Null<String>, Null<String>)->Void, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var record = sessionRecord(resource, root, explicitClient), attachment = resolveAttachment(root, explicitClient);
  var target = workspace.client.SessionLinkTarget.parse(input);
  if (record == null || target == null || target.line >= 0 || StringTools.startsWith(target.path, "/")
      || ~/^[A-Za-z]:/.match(target.path) || StringTools.startsWith(target.path, "\\")) {
   done(null, "Choose a relative file path in this workspace"); return;
  }
  var path = target.resolve(record.cwd);
  var localFiles = attachment == null || attachment.hasLocalFileAccess();
  if (!workspace.client.SessionFileScope.allows(root, record.cwd, path, localFiles, workspace.client.SessionLinkTarget.relativeWithin)) {
   done(null, "File is outside this workspace"); return;
  }
  function wanted():Bool {
   var current = sessionRecord(resource, root, explicitClient);
   return resolveAttachment(root, explicitClient) == attachment && current != null && current.cwd == record.cwd && current.thread == record.thread;
  }
  if (attachment != null && !attachment.hasLocalFileAccess()) {
   var client = attachment.fileClient(), scope = app.servedFolders.primaryScope(attachment);
   var relative = scope == null ? null : workspace.client.SessionLinkTarget.relativeWithin(scope, path);
   if (client == null || relative == null) { done(null, "Workspace file service is unavailable"); return; }
   var workspaceId = attachment.fileWorkspace();
   client.stat(workspaceId, "root", relative, function(stat) {
    if (!wanted()) { done(null, "Session changed while reading the file"); return; }
    if (stat == null || stat.workspace != workspaceId || stat.root != "root" || stat.path != relative || stat.entry == null
      || stat.entry.kind != "file" || stat.entry.revision == null || stat.entry.size == null
      || haxe.Int64.compare(stat.entry.size, haxe.Int64.ofInt(4096)) > 0 || haxe.Int64.compare(stat.entry.size, haxe.Int64.ofInt(0)) < 0) {
     done(null, "Choose a text file of at most 4096 bytes"); return;
    }
    WorkspaceFileReader.read(client, workspaceId, "root", relative, stat.entry.revision, function(result) {
     if (!wanted()) done(null, "Session changed while reading the file");
     else if (result.error != null || result.sizeBytes > 4096) done(null, result.error == null ? "File is too large" : result.error);
     else done(result.contents, null);
    }, wanted);
   }, function(error) done(null, error == null ? "Could not read workspace file" : RpcFailures.message(error)));
  } else try {
   var fs = app.application.workspace.fileSystem;
   if (!fs.exists(path) || fs.isDirectory(path)) { done(null, "File is unavailable"); return; }
   path = fs.normalize(path);
   if (!workspace.client.SessionFileScope.allows(root, record.cwd, path, true, app.sourceControl.scmRelativePath)) { done(null, "File is outside this workspace"); return; }
   var metadata = core.LocalFiles.metadata(path);
   if (metadata == null || metadata.size < 0 || metadata.size > 4096) { done(null, "Choose a text file of at most 4096 bytes"); return; }
   var bytes = sys.io.File.getBytes(path);
   if (bytes.length > 4096) { done(null, "File is too large"); return; }
   done(workspace.TextFileContent.decode(bytes, path), null);
  } catch (_:Dynamic) done(null, "Could not read a UTF-8 text file");
 }
 function sessionRecord(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<workspace.service.WorkspaceAgentProtocol.AgentRecord> {
  var workbench = resolveClient(root, explicitClient);
  var client = workbench == null ? null : workbench.agentService();
  var catalog = client == null ? null : client.agents();
  if (catalog == null || catalog.root != root) return null;
  var view = client.agentView(resource);
  return view == null ? null : view.record;
 }
 function agentRecord(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<workspace.service.WorkspaceAgentProtocol.AgentRecord> {
  var direct = sessionRecord(resource, root, explicitClient);
  if (direct != null) return direct;
  var workbench = resolveClient(root, explicitClient);
  var service = workbench == null ? null : workbench.agentService();
  var catalog = service == null ? null : service.agents();
  if (catalog != null && catalog.root == root)
   for (record in catalog.records) if (record.id == resource) return record;
  var target = app.terminalServiceTarget(root, null);
  var link = target == null ? null : app.linkOf(target.workspace);
  if (link != null) {
   var linkCatalog = link.agentService().agents();
   if (linkCatalog != null && linkCatalog.root == root)
    for (record in linkCatalog.records) if (record.id == resource) return record;
  }
  return null;
 }
 /** Right-click context menu for an open Agent Chat tab. */
 public function showAgentContextMenu(agent:UiAgentTab, item:UiEditorTab, paneId:String, event:haxeon.ui.core.UiEvent):Void {
  var record = agentRecord(agent.resource, agent.workspaceRoot);
  var guid = workspace.client.SessionGuid.fromAgent(record);
  var ref = workspace.service.SessionLineage.agentRef(agent.resource);
  var items:Array<haxeon.ui.widgets.overlays.Menu.MenuItem> = [
   new haxeon.ui.widgets.overlays.Menu.MenuItem("agent-copy-guid", "Copy Session Guid",
    function() { if (guid != null) app.workbenchActions.copySessionGuid(guid); }, guid != null)
  ];
  var panel = app.workbenchPanel;
  var client = resolveClient(agent.workspaceRoot);
  var wsId = client == null ? null : app.workbenchActions.workspaceIdOfClient(client);
  if (record != null && panel != null && client != null && wsId != null && !panel.model.isWorkspaceArchived(wsId)
    && !WorkbenchActions.isItemArchivedWithLineage(client, ref)) {
   var rowKey = WorkbenchRowKey.agent(wsId, record.id);
   var childItems = panel.childCreateItems(wsId, record.group, ref, record.cwd, rowKey, event, false);
   WorkbenchPanel.insertChildMenuItems(items, "", childItems);
  }
  app.appendSessionLayoutMenuItems(items, paneId, UiEditorTabs.key(item), ref);
  items.push(new haxeon.ui.widgets.overlays.Menu.MenuItem("agent-close", "Close Tab",
   function() { agent.panel.cancelPendingPaste(); app.host.closeTab(item, paneId, true); app.requestFrame(); }, true, null, true));
  items.push(new haxeon.ui.widgets.overlays.Menu.MenuItem("agent-close-to-right", "Close All to the Right",
   function() {
    app.application.files.requestCloseTab(
     app.host.documentsLostByClosingTabsToRightOf(item, paneId),
     function() return app.host.closeTabsToRightOf(item, paneId, true));
   }, app.host.canCloseTabsToRightOf(item, paneId)));
  app.workbenchActions.showWorkbenchMenu(items, event, function() return app.host.allAgentTabs().indexOf(agent) >= 0);
 }
 function sessionWorkspaceLabel(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):String {
  var record = sessionRecord(resource, root, explicitClient);
  if (record == null) return "Workspace disconnected";
  var label = record.cwd;
  var source = app.sourceControl.sessionSourceControlSource(record.cwd);
  if (source != null) {
   var nearest:Null<scm.ScmRepository> = null;
   for (repository in source.repositories())
    if (workspace.client.SessionLinkTarget.relativeWithin(repository.root, record.cwd) != null && (nearest == null || repository.root.length > nearest.root.length)) nearest = repository;
   var snapshot = nearest == null ? null : source.snapshot(nearest.id);
   if (snapshot != null && snapshot.head.branch != null) label += " · " + snapshot.head.branch;
  }
  return label;
 }
 function nearestSessionGitRepository(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<scm.ScmRepository> {
  var record = sessionRecord(resource, root, explicitClient), source = record == null ? null : app.sourceControl.sessionSourceControlSource(record.cwd);
  if (record == null || source == null || !source.connected()) return null;
  var nearest:Null<scm.ScmRepository> = null, local = app.sourceControl.sessionLocalFiles();
  for (repository in source.repositories()) if (repository.providerId == "git"
    && workspace.client.SessionFileScope.allowsRepository(root, record.cwd, repository.root, local, workspace.client.SessionLinkTarget.relativeWithin)
    && (nearest == null || repository.root.length > nearest.root.length)) nearest = repository;
  return nearest;
 }
 function sessionDirectoryLabel(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):String {
  var record = sessionRecord(resource, root, explicitClient);
  if (record == null) return "Directory unavailable";
  var path = StringTools.replace(record.cwd, "\\", "/");
  while (path.length > 1 && StringTools.endsWith(path, "/")) path = path.substr(0, path.length - 1);
  var name = path.substr(path.lastIndexOf("/") + 1);
  return name == "" ? path : name;
 }
 function sessionBranchLabel(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):String {
  var repository = nearestSessionGitRepository(resource, root, explicitClient), source = app.sourceControl.sessionScmSource(resource, root, explicitClient);
  if (repository == null || source == null) return "Branch unavailable";
  var snapshot = source.snapshot(repository.id);
  if (snapshot == null) return "Branch unavailable";
  if (snapshot.head.branch != null && snapshot.head.branch != "") return snapshot.head.branch;
  return snapshot.head.detachedCommit == null ? "Branch unavailable" : "Detached HEAD";
 }
 function sessionBranchSelectable(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Bool {
  var workbench = resolveClient(root, explicitClient);
  var client = workbench == null ? null : workbench.agentService();
  var view = client == null ? null : client.agentView(resource);
  var repository = nearestSessionGitRepository(resource, root, explicitClient);
  return sessionRecord(resource, root, explicitClient) != null && client != null && client.canControlAgents() && !client.agentBusy()
   && view != null && ["idle", "completed", "failed", "interrupted"].indexOf(view.record.state) >= 0
   && (view.connectionState == null || view.connectionState == "connected") && view.requests.length == 0
   && repository != null && app.sourceControl.canCheckoutScmRepository(repository, app.sourceControl.sessionScmSource(resource, root, explicitClient));
 }
 function selectSessionBranch(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  if (!sessionBranchSelectable(resource, root, explicitClient)) return;
  var client = resolveClient(root, explicitClient), source = app.sourceControl.sessionScmSource(resource, root, explicitClient), record = sessionRecord(resource, root, explicitClient);
  var repository = nearestSessionGitRepository(resource, root, explicitClient);
  var agents = client == null ? null : client.agentService(), catalog = agents == null ? null : agents.agents();
  var terminals = client == null ? null : client.terminalCatalog();
  if (client == null || source == null || record == null || repository == null || catalog == null || terminals == null
    || catalog.root != root || terminals.workspaceRoot != root) return;
  var instance = catalog.instance, terminalInstance = terminals.instance, repositoryId = repository.id;
  var thread = record.thread, cwd = record.cwd, group = record.group, provider = record.provider;
  function valid():Bool {
   var currentClient = resolveClient(root, explicitClient);
   var currentAgents = currentClient == null ? null : currentClient.agentService();
   var currentCatalog = currentAgents == null ? null : currentAgents.agents();
   var currentTerminals = currentClient == null ? null : currentClient.terminalCatalog();
   var current = sessionRecord(resource, root, explicitClient), selected = nearestSessionGitRepository(resource, root, explicitClient);
   return currentClient == client && currentAgents == agents && app.sourceControl.sessionScmSource(resource, root, explicitClient) == source
    && currentCatalog != null && currentCatalog.instance == instance && currentCatalog.root == root
    && currentTerminals != null && currentTerminals.instance == terminalInstance && currentTerminals.workspaceRoot == root
    && current != null && current.thread == thread && current.cwd == cwd && current.group == group && current.provider == provider
    && selected != null && selected.id == repositoryId && sessionBranchSelectable(resource, root, explicitClient);
  }
  if (valid()) app.scmBranches.open(repository, valid, source);
 }
 function canSelectSessionDirectory(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Bool {
  var client = resolveClient(root, explicitClient), record = sessionRecord(resource, root, explicitClient);
  var catalog = client == null ? null : client.terminalCatalog();
  if (client == null || record == null || catalog == null || catalog.workspaceRoot != root
   || !client.agentService().canControlAgents() || client.agentService().agentCreation() != null) return false;
  if (sessionWorktreeRepository(resource, root, explicitClient) != null) return true;
  for (candidate in catalog.groups)
   if (!workspace.service.WorkspaceArchive.isGroupArchived(candidate.id, catalog.groups)
    && SessionGroupDirectory.resolve(catalog.groups, root, candidate.id, record.provider) != null) return true;
  return false;
 }
 /** Starts a new session in an existing group; it never retargets this native thread. */
 function selectSessionDirectory(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  if (!canSelectSessionDirectory(resource, root, explicitClient)) return;
  var client = resolveClient(root, explicitClient), record = sessionRecord(resource, root, explicitClient);
  if (client == null || record == null) return;
  var catalog:Null<workspace.service.WorkspaceTerminalProtocol.TerminalCatalog> = client.terminalCatalog();
  if (catalog == null) return;
  var source = app.sourceControl.sessionSourceControlSource(record.cwd), owner = catalog.instance;
  var thread = record.thread, cwd = record.cwd, provider = record.provider, group = record.group;
  var entries:Array<commandview.CommandViewEntry> = [];
  var offered:Map<String,{cwd:String, stamp:String}> = [];
  if (sessionWorktreeRepository(resource, root, explicitClient) != null)
   entries.push(new commandview.CommandViewEntry("New worktree…", "Create a worktree and start a new session", "@new"));
  for (candidate in catalog.groups) {
   if (workspace.service.WorkspaceArchive.isGroupArchived(candidate.id, catalog.groups)) continue;
   var resolved = SessionGroupDirectory.resolve(catalog.groups, root, candidate.id, provider);
   if (resolved == null) continue;
   offered.set(candidate.id, resolved);
   entries.push(new commandview.CommandViewEntry("New session in " + candidate.name, resolved.cwd, "group:" + candidate.id));
  }
  if (entries.length == 0) return;
  app.host.openCommandView(new commandview.CommandViewProvider("New session directory: ", entries, function(_) {}, function(entry, _, _) {
   app.host.closeCommandView();
   var current = sessionRecord(resource, root, explicitClient), latest = client.terminalCatalog();
   if (entry == null || resolveClient(root, explicitClient) != client || current == null || app.sourceControl.sessionSourceControlSource(current.cwd) != source
     || current.thread != thread || current.cwd != cwd || current.provider != provider || current.group != group
     || latest == null || latest.instance != owner || latest.workspaceRoot != root || !canSelectSessionDirectory(resource, root, explicitClient)) return;
   if (entry.value == "@new") { if (sessionWorktreeRepository(resource, root, explicitClient) != null) createSessionWorktree(resource, root, explicitClient); return; }
   if (!StringTools.startsWith(entry.value, "group:")) return;
   var id = entry.value.substr(6);
   var candidate = offered.get(id);
   if (candidate != null) {
    var fresh = SessionGroupDirectory.resolve(latest.groups, root, id, provider);
    if (fresh != null && fresh.cwd == candidate.cwd && fresh.stamp == candidate.stamp) {
     createIntegratedAgent(provider == null ? "codex" : provider, id, null, client); return;
    }
   }
  }));
  app.requestFrame();
 }
 function sessionCommitRepository(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<scm.ScmRepository> {
  var record = sessionRecord(resource, root, explicitClient), source = record == null ? null : app.sourceControl.sessionSourceControlSource(record.cwd);
  if (record == null || source == null || !source.connected()) return null;
  var nearest:Null<scm.ScmRepository> = null, local = app.sourceControl.sessionLocalFiles();
  for (repository in source.repositories()) if (repository.providerId == "git" && source.canWrite(repository.id)
    && workspace.client.SessionFileScope.allowsRepository(root, record.cwd, repository.root, local, workspace.client.SessionLinkTarget.relativeWithin)
    && source.snapshot(repository.id) != null && (nearest == null || repository.root.length > nearest.root.length)) nearest = repository;
  return nearest;
 }
 function sessionWorktreeRepository(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<scm.ScmRepository> {
  var record = sessionRecord(resource, root, explicitClient), client = resolveClient(root, explicitClient);
  var source = record == null ? null : app.sourceControl.sessionSourceControlSource(record.cwd), local = app.sourceControl.sessionLocalFiles();
  if (record == null || source == null || client == null || !source.connected() || !client.canEditGroups()
    || client.terminalCatalogBusy() || !client.agentService().canControlAgents() || client.agentService().agentCreation() != null) return null;
  var nearest:Null<scm.ScmRepository> = null;
  for (repository in source.repositories()) {
   var features = source.features(repository.id);
   var container = scm.git.GitScmRepositoryHandle.worktreeContainer(repository.root);
   if (repository.providerId == "git" && features != null && features.worktrees && source.canWrite(repository.id)
     && workspace.client.SessionFileScope.allowsRepository(root, record.cwd, repository.root, local, workspace.client.SessionLinkTarget.relativeWithin)
     && workspace.client.SessionFileScope.allowsWorktreeDestination(root, container, local, workspace.client.SessionLinkTarget.relativeWithin)
     && source.snapshot(repository.id) != null && (nearest == null || repository.root.length > nearest.root.length)) nearest = repository;
  }
  return nearest;
 }
 function createSessionWorktree(resource:String, root:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var record = sessionRecord(resource, root, explicitClient), repository = sessionWorktreeRepository(resource, root, explicitClient), source = app.sourceControl.sessionScmSource(resource, root, explicitClient);
  var client = resolveClient(root, explicitClient), catalog = client == null ? null : client.terminalCatalog();
  if (record == null || repository == null || source == null || client == null || catalog == null) return;
  var owner = catalog.instance, provider = record.provider == null ? "codex" : record.provider;
  function valid():Bool {
   var current = client.terminalCatalog(), session = sessionRecord(resource, root, explicitClient);
   return resolveClient(root, explicitClient) == client && session != null && app.sourceControl.sessionSourceControlSource(session.cwd) == source
    && session.cwd == record.cwd && session.thread == record.thread && session.provider == record.provider && session.group == record.group
    && current != null && current.instance == owner;
  }
  app.host.openCommandView(new commandview.CommandViewProvider("New worktree branch: ", [], function(_) {}, function(_, branch, _) {
   app.host.closeCommandView();
   branch = StringTools.trim(branch);
   if (!valid()) return;
   if (branch.length == 0 || branch.length > 128 || branch.charAt(0) == "-" || ~/[\x00-\x20\x7f]/.match(branch)) {
    app.application.reportError("agent", "Enter a valid branch name of at most 128 characters"); return;
   }
   app.host.openCommandView(new commandview.CommandViewProvider("New worktree folder name: ", [], function(_) {}, function(_, directory, _) {
    app.host.closeCommandView(); directory = StringTools.trim(directory);
    if (!valid()) { app.application.reportError("agent", "Workspace changed before worktree creation"); return; }
    var current = source.snapshot(repository.id);
    var selected = sessionWorktreeRepository(resource, root, explicitClient);
    if (current == null || selected == null || selected.id != repository.id) { app.application.reportError("agent", "Repository is unavailable or changed"); return; }
    var destination = scm.git.GitScmRepositoryHandle.worktreePath(repository.root, directory);
    if (destination == null || !workspace.client.SessionFileScope.allowsWorktreeDestination(root, destination, app.sourceControl.sessionLocalFiles(), workspace.client.SessionLinkTarget.relativeWithin)) {
     app.application.reportError("agent", "Enter a valid worktree folder name"); return;
    }
    source.apply(repository.id, workspace.client.WorkspaceIds.create("worktree"), current.revision,
      scm.ScmOperation.CreateWorktree(directory, branch), function(result) {
       if (result.error != null) { app.application.reportError("agent", result.error.message); app.requestFrame(); return; }
       if (!valid()) { app.application.reportError("agent", "Worktree created at " + destination + "; workspace changed before a session group could be created"); app.requestFrame(); return; }
       var group:workspace.service.WorkspaceProtocol.WorkspaceGroup = {id:workspace.client.WorkspaceIds.create("group"), name:branch, cwd:destination, revision:0};
       client.changeGroup(owner, group, branch, null, destination, 0, true, function(created, error) {
        if (error != null || created == null) app.application.reportError("agent", "Worktree created at " + destination + "; could not create its session group: " + (error == null ? "unknown error" : error));
        else if (!valid()) app.application.reportError("agent", "Worktree and group created at " + destination + "; reconnect to start a session");
        else createIntegratedAgent(provider, created.id, null, client);
        app.requestFrame();
       });
      });
   }));
  }));
 }
 function resolveSessionImage(resource:String, root:String, destination:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Null<String> {
  var record = sessionRecord(resource, root, explicitClient), attachment = resolveAttachment(root, explicitClient);
  if (record == null || (attachment != null && !attachment.hasLocalFileAccess())) return null;
  var target = workspace.client.SessionLinkTarget.parse(destination);
  if (target == null || !UiImageTab.supports(target.path)) return null;
  var path = target.resolve(record.cwd);
  try {
   if (!app.application.workspace.fileSystem.exists(path) || app.application.workspace.fileSystem.isDirectory(path)) return null;
   path = app.application.workspace.fileSystem.normalize(path);
   if (!workspace.client.SessionFileScope.allows(root, record.cwd, path, true, app.sourceControl.scmRelativePath)) return null;
   var metadata = core.LocalFiles.metadata(path);
   return metadata != null && metadata.size <= 4 * 1024 * 1024 ? path : null;
  } catch (_:Dynamic) return null;
 }
 function openSentSessionImage(resource:String,root:String,turn:String,item:String,imageId:String,bytes:haxe.io.Bytes,?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  if(sessionRecord(resource,root,explicitClient)==null) {app.application.reportError("agent","Reconnect this session to open its image");return;}
  var image:Null<haxeon.ui.Image>=null;
  try {
   var dimensions=SessionImageProbe.dimensions(bytes);
   if(dimensions==null) throw "Unsupported or invalid sent image";
   var digest=haxe.crypto.Sha256.make(bytes), fingerprint="";
   for(index in 0...digest.length) fingerprint+=StringTools.hex(digest.get(index),2);
   var identity="sent-image:"+root.length+":"+root+resource.length+":"+resource+turn.length+":"+turn+item.length+":"+item+imageId.length+":"+imageId+":"+fingerprint;
   if(app.host.activateRemoteImage(identity)) {
    if (app.isPhoneShell()) app.openRemoteImageInShell(identity, "Sent image");
    app.requestFrame();return;
   }
   if(!app.host.canOpenRemoteImage(dimensions.width,dimensions.height)) throw "Image memory limit reached; close an image and try again";
   image=SessionImageProbe.decodeFull(bytes);
   if(image==null) throw "Unsupported or invalid sent image";
   app.host.openRemoteImage(identity,"Sent image",image,bytes.length,"session");image=null;
   if (app.isPhoneShell()) app.openRemoteImageInShell(identity, "Sent image");
  } catch(problem:Dynamic) {if(image!=null) image.dispose();app.application.reportError("agent",Std.string(problem));}
  app.requestFrame();
 }
 function readSessionImage(resource:String, root:String, destination:String, done:(Null<haxe.io.Bytes>, Null<String>)->Void, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var record = sessionRecord(resource, root, explicitClient), attachment = resolveAttachment(root, explicitClient);
  var target = workspace.client.SessionLinkTarget.parse(destination);
  if (attachment == null || attachment.hasLocalFileAccess()) {
   try {
    var local = resolveSessionImage(resource, root, destination, explicitClient);
    var bytes = local == null ? null : SessionImageProbe.readBounded(local);
    done(bytes, bytes == null ? "Image preview is unavailable for this location" : null);
   } catch (_:Dynamic) done(null, "Could not read workspace image");
   return;
  }
  if (record == null || attachment == null || attachment.hasLocalFileAccess() || target == null || target.line >= 0) {
   done(null, "Image preview is unavailable for this location"); return;
  }
  var cwd = record.cwd, thread = record.thread, path = target.resolve(cwd);
  var scope = app.servedFolders.primaryScope(attachment), client = attachment.fileClient();
  var relative = scope == null ? null : workspace.client.SessionLinkTarget.relativeWithin(scope, path);
  if (client == null || relative == null || workspace.client.SessionLinkTarget.relativeWithin(root, path) == null) {
   done(null, "Image is outside the connected workspace"); return;
  }
  var workspaceId = attachment.fileWorkspace();
  function wanted():Bool {
   var current = sessionRecord(resource, root, explicitClient);
   return resolveAttachment(root, explicitClient) == attachment && current != null && current.cwd == cwd && current.thread == thread
    && attachment.fileClient() == client && attachment.fileWorkspace() == workspaceId && app.servedFolders.primaryScope(attachment) == scope;
  }
  WorkspaceImageReader.read(client, workspaceId, "root", relative, done, wanted);
 }
 /** Route explicit file links to the owning workspace; external URLs require activation. */
 function openSessionLink(resource:String, root:String, destination:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var record = sessionRecord(resource, root, explicitClient);
  if (record == null) { app.application.reportError("agent", "Reconnect this session’s workspace to open its links"); return; }
  if (workspace.client.SessionLinkTarget.external(destination)) {
   try {
    if (nativekit.ffi.NativeKit.nk_shell_open_url(destination) != Result.Ok)
     app.application.reportError("agent", "Could not open link");
   } catch (error:Dynamic) app.application.reportError("agent", Std.string(error));
   return;
  }
  var target = workspace.client.SessionLinkTarget.parse(destination);
  if (target == null) return;
  var path = target.resolve(record.cwd);
  // A response is workspace content: never resolve a stale/remote host path locally.
  var attachment = resolveAttachment(root, explicitClient);
  var remote = attachment != null && !attachment.hasLocalFileAccess();
  // Locally the session's own folder counts too: a group folder may lie outside the workspace. A remote attachment's
  // file service shares only the workspace root.
  var allowed = remote
   ? workspace.client.SessionFileScope.allows(root, record.cwd, path, false, workspace.client.SessionLinkTarget.relativeWithin)
   : workspace.client.SessionFileScope.allows(root, record.cwd, path, true, app.sourceControl.scmRelativePath);
  if (!allowed) { app.application.reportError("agent", "This file link is outside the session’s workspace"); return; }
  if (remote) {
   var client = attachment.fileClient(), scope = app.servedFolders.primaryScope(attachment);
   if (client == null || scope == null) { app.application.reportError("agent", "Workspace file service is unavailable"); return; }
   var scopedPath = workspace.client.SessionLinkTarget.relativeWithin(scope, path);
   if (scopedPath == null) { app.application.reportError("agent", "This file is outside the connected file root"); return; }
   var workspaceId = attachment.fileWorkspace();
   if (UiImageTab.supports(scopedPath)) {
    readSessionImage(resource, root, destination, function(bytes, error) {
     if (error != null || bytes == null) { app.application.reportError("agent", error == null ? "Could not load workspace image" : error); app.requestFrame(); return; }
     var image:Null<haxeon.ui.Image> = null;
     try {
      var digest = haxe.crypto.Sha256.make(bytes), fingerprint = "";
      for (index in 0...digest.length) fingerprint += StringTools.hex(digest.get(index), 2);
      var identity = "remote-image:" + workspaceId.length + ":" + workspaceId + scope.length + ":" + scope
       + scopedPath.length + ":" + scopedPath + ":" + fingerprint;
      if (app.host.activateRemoteImage(identity)) {
       if (app.isPhoneShell()) app.openRemoteImageInShell(identity, scopedPath);
       app.requestFrame(); return;
      }
      var dimensions = SessionImageProbe.dimensions(bytes);
      if (dimensions == null) throw "Unsupported or invalid workspace image";
      if (!app.host.canOpenRemoteImage(dimensions.width, dimensions.height)) throw "Remote image memory limit reached; close an image and try again";
      image = SessionImageProbe.decodeFull(bytes);
      if (image == null) throw "Unsupported or invalid workspace image";
      app.host.openRemoteImage(identity, scopedPath, image, bytes.length);
      image = null;
      if (app.isPhoneShell()) app.openRemoteImageInShell(identity, scopedPath);
     } catch (error:Dynamic) { if (image != null) image.dispose(); app.application.reportError("agent", Std.string(error)); }
     app.requestFrame();
    }, explicitClient);
    return;
   }
   client.stat(workspaceId, "root", scopedPath, function(stat) {
    var current = sessionRecord(resource, root, explicitClient);
    if (resolveAttachment(root, explicitClient) != attachment || current == null || current.cwd != record.cwd || current.thread != record.thread) return;
    if (stat == null || stat.workspace != workspaceId || stat.root != "root" || stat.path != scopedPath
      || stat.entry == null || stat.entry.kind != "file" || stat.entry.revision == null) {
     app.application.reportError("agent", "The linked workspace file is no longer available"); app.requestFrame(); return;
    }
    var match:Null<FileSearchMatch> = target.line < 0 ? null : {path: scopedPath, kind: "file", revision: stat.entry.revision,
     line: target.line, column: target.column, length: 0, preview: ""};
    app.remoteFileTabs.openWorkspaceFileSnapshot(attachment, workspaceId, scope, "root", scope, scopedPath, stat.entry.revision,
     WorkspaceFileReader.previewSize(stat.entry.size), false, match);
    app.requestFrame();
   }, function(error) { if (resolveAttachment(root, explicitClient) == attachment) app.application.reportError("agent", error == null ? "Could not open workspace file" : RpcFailures.message(error)); app.requestFrame(); });
  } else {
   try {
    if (!app.application.workspace.fileSystem.exists(path) || app.application.workspace.fileSystem.isDirectory(path)) {
     app.application.reportError("agent", "The linked file is no longer available"); return;
    }
    app.host.openFile(path, true);
    var view = app.host.activeView();
    if (view != null && target.line >= 0) { view.restoreCursor(target.line, target.column); app.host.cursorChanged(); }
    app.host.focusActiveEditor();
    if (app.isPhoneShell()) app.openActiveTabInShell();
    app.requestFrame();
   } catch (error:Dynamic) app.application.reportError("agent", "Could not open file: " + Std.string(error));
  }
 }
 function canCreateAgentSession():Bool
  return canCreateSession(app.application.settings.current.agentSessionMode == "terminal");
 /** Whether a session can start now: as an agent terminal (`terminal`) or in the chat view. */
 function canCreateSession(terminal:Bool):Bool {
  var client = app.workbenchClient;
  if (client == null) return false;
  if (terminal) return client.canCreateGroupedTerminals() && !client.terminalCatalogBusy();
  return client.agentService().canControlAgents() && client.agentService().agentCreation() == null;
 }
 /** New Chat With…: a `provider` session in `group` of the open workspace, in the chat view even in terminal session mode. */
 function createProviderChat(provider:String, group:String):Void createProviderAgentIn(provider, group, sessionDirectory(group), true);
 /** Add Child Chat under `parentRef` (`a:<id>` or `t:<id>`), in the chat view even in terminal session mode. */
 public function createChildChat(provider:String, group:String, parentRef:String, ?directory:String):Void
  createProviderAgentIn(provider, group, directory != null ? directory : sessionDirectory(group), true, parentRef);
 /**
  New Agent Session: a `provider` session in `group` of the open workspace, at once and with no dialog (Workbench
  design Q7), in the folder the group gives it.
 **/
 public function createProviderAgent(provider:String, group:String):Void createProviderAgentIn(provider, group, sessionDirectory(group));
 /** Add Child Agent under `parentRef` (`a:<id>` or `t:<id>`), inheriting the parent's group and working directory. */
 public function createChildAgent(provider:String, group:String, parentRef:String, ?directory:String):Void
  createProviderAgentIn(provider, group, directory != null ? directory : sessionDirectory(group), false, parentRef);
 /**
  The folder to send for a new session or terminal in `group`: null lets the service resolve it, as it does from the
  group's folder, else the workspace's first. A service keeps the folder it started in, so one started in the scratch
  folder is sent the attached folder explicitly.
 **/
 function sessionDirectory(group:String):Null<String> {
  var catalog = app.workbenchClient == null ? null : app.workbenchClient.terminalCatalog();
  if (catalog == null || app.workbenchPanel == null) return null;
  var resolved = SessionFolderChooser.preview(catalog.groups, group, app.workbenchPanel.model.firstFolder(app.workbenchPanel.model.openWorkspace), catalog.workspaceRoot);
  return SessionFolderChooser.explicitFor(catalog.groups, group, resolved, catalog.workspaceRoot);
 }
 /** New Agent Session With… › Change Folder…: picks the folder, then starts a `provider` session there. */
 function chooseSessionFolder(provider:String, group:String):Void {
  var catalog = app.workbenchClient == null ? null : app.workbenchClient.terminalCatalog();
  var initial = catalog == null || app.workbenchPanel == null ? null
   : SessionFolderChooser.preview(catalog.groups, group, app.workbenchPanel.model.firstFolder(app.workbenchPanel.model.openWorkspace), catalog.workspaceRoot);
  app.workbenchActions.chooseFolder("Choose the Session's Folder", initial, function(folder) createProviderAgentIn(provider, group, folder));
 }
 /**
  `directory` is the folder chosen with Change Folder…, or the one `sessionDirectory` gives; null lets the service
  resolve it. `chat` starts it in the chat view whatever the session mode setting says.
 **/
 function createProviderAgentIn(provider:String, group:String, directory:Null<String>, chat:Bool = false, ?parentRef:String):Void {
  lastCreateError = null;
  // New Agent Session in the connect timeline; a terminal session ends at terminal-attached (it accepts input).
  workspace.client.ConnectTimeline.mark("new-agent-session", app.currentWorkspaceName(), provider);
  var terminal = !chat && app.application.settings.current.agentSessionMode == "terminal";
  if (!canCreateSession(terminal)) {
   lastCreateError = "Cannot create an agent session while the workspace is disconnected or another session operation is in progress.";
   app.application.reportError("agent", "Cannot create an agent session while the workspace is disconnected or another session operation is in progress. Wait and try again.");
   app.requestFrame(); return;
  }
  var catalog = app.workbenchClient == null ? null : app.workbenchClient.terminalCatalog();
  if (catalog != null && workspace.service.WorkspaceArchive.isGroupArchived(group, catalog.groups)) {
   lastCreateError = "Group is archived — unarchive it to start an agent session.";
   app.application.reportError("agent", lastCreateError);
   app.requestFrame(); return;
  }
  if (parentRef != null && app.workbenchClient != null && catalog != null && WorkbenchActions.isItemArchivedWithLineage(app.workbenchClient, parentRef)) {
   lastCreateError = "Parent session is archived — unarchive it to start a child session.";
   app.application.reportError("agent", lastCreateError);
   app.requestFrame(); return;
  }
  if (terminal) { createAgentTerminal(provider, group, directory, null, parentRef); return; }
  createIntegratedAgent(provider, group, directory, null, null, parentRef);
 }
 function createIntegratedAgent(provider:String, group:String, ?directory:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient, ?thread:String, ?parentRef:String):Void {
  var client = explicitClient != null ? explicitClient : app.workbenchClient;
  if(client == null || !client.agentService().canControlAgents() || client.agentService().agentCreation() != null) {
   app.application.reportError("agent", "The worktree group is ready; connect to start an integrated session");
   showStartFailure(provider,group,directory,"The workspace is not connected, or another session is being created.");
   return;
  }
  var defaults:workspace.client.AgentSessionDefaults={provider:provider,model:null,effort:null,
   permissionProfile:workspace.service.DispatchPermissions.forChatProvider(provider, workspace.service.DispatchPermissions.DEFAULT_TIER),
   directory:directory, parentRef:parentRef};
  if(provider == "codex") {
   var settings=app.application.settings.current,model=StringTools.trim(settings.codexDefaultModel);
   defaults.model=model == "" ? null : model;
   defaults.effort=settings.codexDefaultEffort == "model-default" ? null : settings.codexDefaultEffort;
   defaults.permissionProfile=settings.codexDefaultPermissions;
  }
  client.agentService().createAgent(group,thread,function(r) openCreatedAgent(r, client),defaults,function(message) showStartFailure(provider,group,directory,message));
 }
 /** Prompts for a conversation GUID, auto-detects its local harness, and resumes it as a Terminal or Chat session. */
 public function promptResumeSessionById(group:String):Void {
  app.host.openCommandView(new commandview.CommandViewProvider("Resume session ID (GUID): ", [], function(_) {}, function(_, raw, _) {
   var sessionId = workspace.client.SessionIdDetector.normalize(raw);
   if (sessionId == null) {
    app.application.reportError("agent", "Enter a valid conversation ID (letters, digits, ., _, -)");
    app.host.closeCommandView();
    app.requestFrame();
    return;
   }
   var detected = workspace.client.SessionIdDetector.detect(sessionId);
   var preferTerminal = app.application.settings.current.agentSessionMode == "terminal";
   var ordered:Array<String> = [];
   for (m in detected.matches) if (ordered.indexOf(m) < 0) ordered.push(m);
   for (p in WorkbenchActions.PROVIDERS) if (ordered.indexOf(p) < 0) ordered.push(p);
   var entries:Array<commandview.CommandViewEntry> = [];
   var modes = preferTerminal ? ["terminal", "chat"] : ["chat", "terminal"];
   for (p in ordered) {
    var isDetected = detected.matches.indexOf(p) >= 0;
    var label = providerLabel(p);
    for (m in modes) {
     var modeLabel = m == "terminal" ? "Terminal" : "Chat";
     var title = label + " · " + modeLabel + (isDetected ? " (detected)" : "");
     entries.push(new commandview.CommandViewEntry(title, isDetected ? "Found locally" : "", m + ":" + p));
    }
   }
   var shortId = sessionId.length > 14 ? sessionId.substr(0, 8) + "…" + sessionId.substr(sessionId.length - 4) : sessionId;
   app.host.openCommandView(new commandview.CommandViewProvider("Resume " + shortId + " as: ", entries, function(_) {}, function(entry, _, _) {
    app.host.closeCommandView();
    if (entry == null) { app.requestFrame(); return; }
    var sep = entry.value.indexOf(":");
    if (sep <= 0) { app.requestFrame(); return; }
    var mode = entry.value.substr(0, sep);
    var provider = entry.value.substr(sep + 1);
    resumeSessionById(provider, group, sessionId, mode == "chat");
   }));
  }));
 }
 /** Resumes an existing conversation `sessionId` in `group` as either a Chat or Terminal session. */
 public function resumeSessionById(provider:String, group:String, sessionId:String, chat:Bool):Void {
  var normalized = workspace.client.SessionIdDetector.normalize(sessionId);
  if (normalized == null) {
   app.application.reportError("agent", "Invalid conversation ID");
   app.requestFrame(); return;
  }
  var terminal = !chat;
  if (!canCreateSession(terminal)) {
   lastCreateError = "Cannot resume session while the workspace is disconnected or another session operation is in progress.";
   app.application.reportError("agent", lastCreateError);
   app.requestFrame(); return;
  }
  var catalog = app.workbenchClient == null ? null : app.workbenchClient.terminalCatalog();
  if (catalog != null && workspace.service.WorkspaceArchive.isGroupArchived(group, catalog.groups)) {
   lastCreateError = "Group is archived — unarchive it to resume a session.";
   app.application.reportError("agent", lastCreateError);
   app.requestFrame(); return;
  }
  var dir = sessionDirectory(group);
  if (terminal) { createAgentTerminal(provider, group, dir, normalized); return; }
  createIntegratedAgent(provider, group, dir, null, normalized);
 }
 var startFailures = 0;
 /**
  A session that did not start keeps a tab: the error, and Retry, which starts it again in place. Terminal sessions
  keep theirs the same way; a message in the status bar alone left nothing to come back to.
 **/
 public function showStartFailure(provider:String, group:String, directory:Null<String>, message:String):Void {
  var resource=CodexSessionPanel.START_FAILED_PREFIX+(++startFailures),root=currentRoot();
  var tab=makeAgentTab(ResourceViewIdentity.view(root,resource,"agent"),resource,root,"New "+providerLabel(provider)+" session");
  tab.panel.startFailure={message:message,retry:function() {
   app.host.closeAgentTabs(resource,root);
   createProviderAgentIn(provider,group,directory,true);
  }};
  app.host.attachAgent(tab);
  if(app.phoneLayoutActive && app.sidebar.visible) app.sidebar.setVisible(false);
  app.requestFrame();
 }
 function currentRoot():String {
  var client=app.workbenchClient,catalog=client == null ? null : client.terminalCatalog();
  return catalog == null ? "" : catalog.workspaceRoot;
 }
 static function providerLabel(provider:String):String return provider == "claude" ? "Claude" : provider == "pi" ? "Pi" : provider == "antigravity" ? "Antigravity" : provider == "opencode" ? "OpenCode" : "Codex";
 function createAgentTerminal(provider:String, group:String, ?directory:String, ?agentSession:String, ?parentRef:String):Void {
  var client = app.workbenchClient, catalog = client == null ? null : client.terminalCatalog();
  if (catalog == null || catalog.agentProviders == null || catalog.agentProviders.indexOf(provider) < 0) {
   lastCreateError = "This workspace service cannot start " + provider + " agent terminals.";
   app.application.reportError("agent", "This workspace service cannot start " + provider + " agent terminals"); return;
  }
  var terminal = app.terminalTabs.newTerminalTab(group, provider, directory, null, agentSession, parentRef);
  if (terminal != null) app.terminalTabs.showTerminalInEditor(terminal);
  else lastCreateError = "Could not start " + providerLabel(provider) + " terminal.";
 }
 function syncWorkbenchSessionSelection(tab:Null<UiEditorTab>):Void {
  var panel=app.workbenchPanel;
  if(panel == null) return;
  var agent=tab == null ? null : UiEditorTabs.agent(tab);
  var terminal=tab == null ? null : UiEditorTabs.terminal(tab);
  var shown=panel.model.openWorkspace;
  if(agent != null) panel.syncActiveSession(WorkbenchRowKey.agent(shown == null ? "" : shown,agent.resource));
  else if(terminal != null && terminal.remote) panel.syncActiveSession(app.terminalTabs.terminalRow(terminal));
  else panel.syncActiveSession(null);
 }
 /** Opens agent `record` in an editor tab and returns its tab key, or null if unavailable/archived/mismatched. */
 public function openAgentInEditor(record:workspace.service.WorkspaceAgentProtocol.AgentRecord, ?explicitClient:workspace.client.WorkspaceWorkbenchClient, skipArchiveCheck:Bool = false):Null<String> {
  var client = explicitClient != null ? explicitClient : app.workbenchClient;
  if (client == null) return null;
  var groups = client.terminalCatalog();
  if (groups != null && groups.workspaceRoot != record.workspaceRoot) return null;
  if (!skipArchiveCheck && groups != null && WorkbenchActions.isItemArchivedWithLineage(client, workspace.service.SessionLineage.agentRef(record.id))) return null;
  openCreatedAgent(record, client);
  var key = "agent:" + ResourceViewIdentity.view(record.workspaceRoot, record.id, "agent");
  return app.host.findTabByKey(key) != null ? key : null;
 }
 function openCreatedAgent(record:workspace.service.WorkspaceAgentProtocol.AgentRecord, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var client = explicitClient != null ? explicitClient : app.workbenchClient;
  if(client == null) return;
  var groups=client.terminalCatalog();
  if(groups != null && groups.workspaceRoot != record.workspaceRoot) return;
  if(groups != null && WorkbenchActions.isItemArchivedWithLineage(client, workspace.service.SessionLineage.agentRef(record.id))) return;
  if(groups != null) app.application.activeContext.openSessionGroup(record.group,groups.groups,record.workspaceRoot);
  var id=ResourceViewIdentity.view(record.workspaceRoot,record.id,"agent");
  app.host.attachAgent(makeAgentTab(id,record.id,record.workspaceRoot,record.name,client));
  // Its view is read only once the client knows it is shown; the list may not change again to say so.
  client.agentService().showAgents(UiEditorTabs.agentResources(app.host.panes,record.workspaceRoot));
  if (app.phoneLayoutActive && app.sidebar.visible) app.sidebar.setVisible(false);
  app.requestFrame();
 }
 public function openCodexAgent(resource:String, ?explicitClient:workspace.client.WorkspaceWorkbenchClient):Void {
  var client = explicitClient != null ? explicitClient : app.workbenchClient;
  var catalog = client == null ? null : client.agentService().agents();
  if(catalog == null) return;
  var groups = client.terminalCatalog();
  for(record in catalog.records) if(record.id == resource) {
   if(groups != null && WorkbenchActions.isItemArchivedWithLineage(client, workspace.service.SessionLineage.agentRef(record.id))) return;
   openCreatedAgent(record, client);return;
  }
 }
 /** Closes any open agent tabs (across active panes, warm contexts, and all linked workspaces) whose catalog record is now effectively archived. */
 function closeArchivedAgents():Void {
  var tabs = app.host.allAgentTabs();
  if(tabs.length == 0) return;
  var closedAny = false;
  function checkClient(client:Null<workspace.client.WorkspaceWorkbenchClient>):Void {
   if(client == null) return;
   var agents = client.agentService().agents();
   var groups = client.terminalCatalog();
   if(agents == null || agents.next != null || groups == null || groups.next != null || agents.root != groups.workspaceRoot) return;
   for(tab in tabs) {
    if(tab.workspaceRoot != agents.root) continue;
    for(record in agents.records) if(record.id == tab.resource) {
     if(WorkbenchActions.isItemArchivedWithLineage(client, workspace.service.SessionLineage.agentRef(record.id))) {
      app.host.closeAgentTabs(tab.resource, tab.workspaceRoot);
      closedAny = true;
     }
     break;
    }
   }
  }
  checkClient(app.workbenchClient);
  var held = app.links;
  if(held != null) for(id in held.heldIds()) {
   var link = held.get(id);
   if(link != null && link != app.workbenchClient) checkClient(link);
  }
  if(closedAny) app.requestFrame();
 }
}
