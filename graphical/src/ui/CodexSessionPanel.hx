package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.Insets;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiKey;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.View;
import haxeon.ui.component.TrackedScope;
import std.reactive.Signal;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Stack;
import haxeon.ui.widgets.layout.Stack.StackChild;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.TextField;
import workspace.client.WorkspaceAgentClient;
import workspace.client.AgentCommandCompletion;
import workspace.client.CodexPermissions;
import workspace.service.WorkspaceAgentProtocol.AgentModel;
import workspace.service.WorkspaceAgentProtocol.AgentView;
import haxeon.ui.theme.ThemeTokens;
import workspace.service.WorkspaceAgentProtocol.AgentInputMessage;
import workspace.service.WorkspaceAgentProtocol.AgentNativeInput;
import syntax.SyntaxRegistry;

private typedef CodexRecoveryPresentation = {
  var label:String;
  var message:String;
  var retryLabel:Null<String>;
}

private typedef SessionTextContext = { var path:String; var text:String; }
private typedef LoadedMessageContent = { var token:String; var text:String; var partial:Bool; var byteLength:Int; }
private typedef SessionImageDraft = { var name:String; var id:String; var bytes:haxe.io.Bytes; var key:Int; var uploadedAt:Float; }

/**
  Conversation controls are a client projection; shared provider owns requests and turns.

  The session is built in a scope of its own. A change only this panel shows (typing, toggles, copy feedback, scrolling
  the transcript, an attachment or image preview finishing) calls `invalidate`, which re-runs that scope alone; one that
  something outside it shows too (a client action, the session list, focus elsewhere) calls `frame`, which rebuilds the
  window and the scope with it.
**/
class CodexSessionPanel implements View {
  static inline final MIN_ACTIVITY_HEIGHT:Float = 180;
  static inline final MIN_TOUCH_ACTIVITY_HEIGHT:Float = 80;
  // Reserve header, spacing, a one-line composer and a usable activity area.
  static inline final MIN_SESSION_HEIGHT:Float = 480;
  // On touch, AgentTranscript stays the sole vertical scroll view above a ~290dp keyboard.
  static inline final MIN_TOUCH_SESSION_HEIGHT:Float = 200;
  final getClient:Void -> Null<WorkspaceAgentClient>;
  final resource:String;
  final root:String;
  /** Rebuilds the window: for changes that reach outside the session scope. */
  final frame:Void -> Void;
  /** Read by the session scope; `invalidate` bumps it. */
  final changes = new Signal<Int>(0);
  /** The session scope's body, made once. */
  final sessionBody:SessionBody;
  final editorPalette:style.Theme;
  final syntaxes:SyntaxRegistry;
  final showMenu:(Array<MenuItem>, UiEvent, Void->Bool)->Void;
  final createReplacement:String->Void;
  final openLink:Null<String->Void>;
  final workspaceActions:Null<SessionWorkspaceActions>;
  final transcriptScroll = new ScrollController();
  final sessionScroll:SessionScroll;
  var requestAnchor:Null<ViewRoot> = null;
  var transcriptViewport:Null<ViewRoot> = null;
  var historyNodes:Map<String, ViewRoot> = [];

  /** Drop the render nodes kept for scrolling. They link the whole old tree and its handlers (GraphicalMain.liveRelease). */
  public function releaseRetained():Void {
    requestAnchor = null; transcriptViewport = null; historyNodes.clear();
    clearTranscriptCache();
  }

  /** Current lifecycle state of this agent session for tab activity indicators. */
  public function sessionState():String {
    var client = getClient();
    if (client == null) return "disconnected";
    var view = client.agentView(resource);
    if (view != null) return view.record.state;
    var catalog = client.agents();
    if (catalog != null) for (record in catalog.records) if (record.id == resource) return record.state;
    return "idle";
  }
  var historyAnchor:Null<{key:String, y:Float}> = null;
  /** The offset that puts `historyAnchor` back where it was, measured by its geometry callback and set by the next build. */
  var historyAnchorOffset:Null<Float> = null;
  /** Whether the transcript grew past the bottom it was following, so the next build scrolls to the new bottom. */
  var transcriptFollowPending = false;
  var historyReturnToLatest = false;
  var prompt = "";
  var promptRevision = 0;
  var selectedModel = "";
  var selectedEffort = "";
  var modelCatalogRequested = false;
  var diagnostics = false;
  var details = false;
  var expanded:Map<String, Bool> = [];
  var markdown:Map<String, CodexMarkdownView> = [];
  var diffs:Map<String, SessionDiffView> = [];
  var questionForms:Map<String, SessionQuestionForm> = [];
  var expandedRequestDetails:Map<String, Bool> = [];
  var copiedMessages:Map<String, String> = [];
  var promptFocusRequested = false;
  /** Whether the prompt takes keyboard focus by itself; a phone answers false so the keyboard does not pop up. */
  final autoFocusPrompt:Void->Bool;
  /** Whether PhoneShell already owns the session title and workspace navigation chrome. */
  final compactPhoneHeader:Void->Bool;
  var suggestionIndex = 0;
  var dismissSuggestions = false;
  var addingContext = false;
  var contextPath = "";
  var contextError:Null<String> = null;
  var contextLoading = false;
  var contextGeneration = 0;
  var contextRevision = 0;
  /** Matches `AgentImageStaging.TTL`: staged draft images expire on the host after 10 minutes. */
  public static inline final IMAGE_DRAFT_TTL_SECONDS:Float = 600.0;
  /** Safety margin before host TTL so drafts near expiry are not pruned mid-send. */
  static inline final IMAGE_DRAFT_EXPIRY_MARGIN_SECONDS:Float = 5.0;
  var clock:Void->Float = Sys.time;
  var hasClipboardImage:Null<Void->Bool> = null;
  var textContext:Array<SessionTextContext> = [];
  var imageDrafts:Array<SessionImageDraft> = [];
  var submittingImageIds:Map<String, Bool> = [];
  var submittingClient:Null<WorkspaceAgentClient> = null;
  var submittingThread:Null<String> = null;
  var submittingObservedBusy = false;
  var imageUploading = false;
  var pendingPasteCancel:Null<Void->Void> = null;
  var imageError:Null<String> = null;
  var imageGeneration = 0;
  static inline final LOADED_CONTENT_MAX_ENTRIES:Int = 16;
  static inline final LOADED_CONTENT_MAX_BYTES:Int = 4 * 1024 * 1024;
  var loadedContent:Map<String,LoadedMessageContent> = [];
  var contentOrder:Array<String> = [];
  var loadedContentTotalBytes:Int = 0;
  var contentErrors:Map<String,String> = [];
  var contentErrorTokens:Map<String,String> = [];
  var contentLoading:Null<String> = null;
  var lastTranscriptItems:Null<Array<workspace.service.WorkspaceAgentProtocol.AgentActivityItem>> = null;
  var lastTranscriptItemsLength:Int = -1;
  var lastTranscriptTurns:Array<String> = [];
  var lastTranscriptIds:Array<String> = [];
  var lastTranscriptKeys:Array<String> = [];
  var transcriptSeenGen:Map<String, Int> = [];
  var transcriptGen:Int = 0;
  var transcriptPruneCount:Int = 0;
  final transcriptPruneScratch:Array<String> = [];

  function clearTranscriptCache():Void {
    lastTranscriptItems = null;
    lastTranscriptItemsLength = -1;
    lastTranscriptTurns.truncate(0);
    lastTranscriptIds.truncate(0);
    lastTranscriptKeys.truncate(0);
    transcriptSeenGen.clear();
  }

  function storeLoadedContent(key:String, token:String, text:String, partial:Bool):Void {
    var byteLength = haxe.io.Bytes.ofString(text).length;
    var existing = loadedContent.get(key);
    if (existing != null) loadedContentTotalBytes -= existing.byteLength;
    loadedContent.set(key, {token:token, text:text, partial:partial, byteLength:byteLength});
    loadedContentTotalBytes += byteLength;
    contentOrder.remove(key);
    contentOrder.push(key);
    while (contentOrder.length > LOADED_CONTENT_MAX_ENTRIES || loadedContentTotalBytes > LOADED_CONTENT_MAX_BYTES) {
      var oldest = contentOrder.shift();
      if (oldest == null) break;
      var removed = loadedContent.get(oldest);
      if (removed != null) {
        loadedContentTotalBytes -= removed.byteLength;
        loadedContent.remove(oldest);
      }
    }
    if (loadedContentTotalBytes < 0) loadedContentTotalBytes = 0;
  }

  function removeLoadedContent(key:String):Void {
    var removed = loadedContent.get(key);
    if (removed != null) {
      loadedContentTotalBytes -= removed.byteLength;
      if (loadedContentTotalBytes < 0) loadedContentTotalBytes = 0;
      loadedContent.remove(key);
    }
    contentOrder.remove(key);
  }

  function toggleExpanded(key:String):Void {
    if (expanded.get(key) == true) expanded.remove(key);
    else expanded.set(key, true);
    invalidate();
  }

  function reconcileItemContentState(key:String, item:workspace.service.WorkspaceAgentProtocol.AgentActivityItem):Null<LoadedMessageContent> {
    var errorToken = contentErrorTokens.get(key);
    if (errorToken != null && errorToken != item.contentToken) {
      contentErrors.remove(key);
      contentErrorTokens.remove(key);
    }
    var content = loadedContent.get(key);
    if (content != null && content.token != item.contentToken) {
      removeLoadedContent(key);
      contentErrors.remove(key);
      contentErrorTokens.remove(key);
      content = null;
    }
    return content;
  }

  function pruneStaleMap<T>(map:Map<String, T>, gen:Int):Void {
    transcriptPruneScratch.truncate(0);
    for (k in map.keys()) {
      if (transcriptSeenGen.get(k) != gen) transcriptPruneScratch.push(k);
    }
    for (k in transcriptPruneScratch) map.remove(k);
    transcriptPruneScratch.truncate(0);
  }

  function pruneStaleExpanded(gen:Int):Void {
    transcriptPruneScratch.truncate(0);
    for (k in expanded.keys()) {
      if (transcriptSeenGen.get(k) != gen || expanded.get(k) != true) transcriptPruneScratch.push(k);
    }
    for (k in transcriptPruneScratch) expanded.remove(k);
    transcriptPruneScratch.truncate(0);
  }

  function syncTranscriptItems(items:Array<workspace.service.WorkspaceAgentProtocol.AgentActivityItem>):Void {
    var len = items.length;
    var changed = items != lastTranscriptItems || len != lastTranscriptItemsLength;
    if (!changed) {
      for (i in 0...len) {
        var item = items[i];
        if (lastTranscriptTurns[i] != item.turn || lastTranscriptIds[i] != item.id) {
          changed = true;
          break;
        }
      }
    }
    if (!changed) return;

    transcriptPruneCount++;
    if (transcriptGen == 0x7fffffff) {
      transcriptSeenGen.clear();
      transcriptGen = 0;
    }
    var gen = ++transcriptGen;
    var prevLen = lastTranscriptKeys.length;
    for (i in 0...len) {
      var item = items[i];
      var key:String;
      if (i < prevLen && lastTranscriptTurns[i] == item.turn && lastTranscriptIds[i] == item.id) {
        key = lastTranscriptKeys[i];
      } else {
        key = item.turn + ":" + item.id;
        if (i < prevLen) {
          lastTranscriptTurns[i] = item.turn;
          lastTranscriptIds[i] = item.id;
          lastTranscriptKeys[i] = key;
        } else {
          lastTranscriptTurns.push(item.turn);
          lastTranscriptIds.push(item.id);
          lastTranscriptKeys.push(key);
        }
      }
      transcriptSeenGen.set(key, gen);
    }
    if (len < prevLen) {
      lastTranscriptTurns.truncate(len);
      lastTranscriptIds.truncate(len);
      lastTranscriptKeys.truncate(len);
    }
    lastTranscriptItems = items;
    lastTranscriptItemsLength = len;

    pruneStaleExpanded(gen);
    pruneStaleMap(markdown, gen);
    pruneStaleMap(diffs, gen);
    pruneStaleMap(copiedMessages, gen);
    pruneStaleMap(contentErrors, gen);
    pruneStaleMap(contentErrorTokens, gen);
    pruneStaleMap(transcriptSeenGen, gen);
  }
  /** Cancels any in-flight async clipboard bitmap encode owned by this panel (e.g. on tab close or unmount). */
  public function cancelPendingPaste():Void {
    if (pendingPasteCancel != null) {
      imageGeneration++;
      imageUploading = false;
      var cancel = pendingPasteCancel;
      pendingPasteCancel = null;
      cancel();
    }
  }
  function syncSubmittingImages(client:WorkspaceAgentClient, thread:String):Void {
    if (!submittingImageIds.keys().hasNext()) return;
    if (submittingClient != client || submittingThread != thread) {
      submittingImageIds.clear();
      submittingClient = null;
      submittingThread = null;
      submittingObservedBusy = false;
      return;
    }
    if (client.agentBusy()) {
      submittingObservedBusy = true;
    } else if (submittingObservedBusy || client.agentError() != null) {
      submittingImageIds.clear();
      submittingClient = null;
      submittingThread = null;
      submittingObservedBusy = false;
    }
  }
  function pruneExpiredImageDrafts(client:WorkspaceAgentClient, id:String):Int {
    if (imageDrafts.length == 0) return 0;
    var now = clock(), expired = 0, index = imageDrafts.length - 1;
    while (index >= 0) {
      var draft = imageDrafts[index];
      if (!submittingImageIds.exists(draft.id) && now - draft.uploadedAt >= IMAGE_DRAFT_TTL_SECONDS - IMAGE_DRAFT_EXPIRY_MARGIN_SECONDS) {
        imageDrafts.splice(index, 1);
        contextRevision++;
        client.removeAgentImage(id, draft.id);
        expired++;
      }
      index--;
    }
    if (expired > 0) {
      imageError = expired == 1
        ? "An attached image expired after 10 minutes. Attach it again to send."
        : "Attached images expired after 10 minutes. Attach them again to send.";
    }
    return expired;
  }
  function imageSessionCurrent(client:WorkspaceAgentClient,id:String,thread:String):Bool {
    var current=getClient();
    if (current != client || current == null) return false;
    var catalog=current.agents(), view=current.agentView(id);
    return catalog != null && catalog.root == root && view != null && view.record.thread == thread;
  }
  function uploadImage(client:WorkspaceAgentClient,id:String,thread:String,name:String,bytes:haxe.io.Bytes,generation:Int):Void {
    var startedAt = clock();
    client.uploadAgentImage(id,bytes,function(upload,problem) {
      if (generation != imageGeneration || !imageSessionCurrent(client,id,thread)) {
        if (upload != null) client.removeAgentImage(id,upload);
        if (generation == imageGeneration) {imageUploading=false;imageError="Session changed while uploading the image";frame();}
        return;
      }
      imageUploading=false;
      if (problem != null || upload == null) imageError=problem == null ? "Image upload failed" : problem;
      else {imageDrafts.push({name:name,id:upload,bytes:bytes,key:generation,uploadedAt:startedAt});contextRevision++;imageError=null;}
      frame();
    });
  }
  function rememberHistoryAnchor():Void {
    historyAnchor = null; historyAnchorOffset = null;
    if (transcriptViewport == null || transcriptViewport.resolved == null) return;
    var viewport = transcriptViewport.globalBounds(), firstY = Math.POSITIVE_INFINITY;
    for (key => node in historyNodes) if (node.resolved != null) {
      var bounds = node.globalBounds();
      if (bounds.y + bounds.height > viewport.y && bounds.y < viewport.y + viewport.height && bounds.y < firstY) {
        firstY = bounds.y; historyAnchor = {key:key, y:bounds.y - viewport.y};
      }
    }
  }
  /**
    The build starts the load of the latest truncated message, and a frame request there would be a write during the
    build: the caller asks for the frame, and an answer that arrives before this returns is already in the build.
  **/
  function loadContent(client:WorkspaceAgentClient, session:String, item:workspace.service.WorkspaceAgentProtocol.AgentActivityItem, key:String):Void {
    if (contentLoading != null || item.contentToken == null) return;
    var token:String = cast item.contentToken;
    contentLoading = key; contentErrors.remove(key); contentErrorTokens.remove(key);
    var returned = false;
    client.loadAgentContent(session,item.turn,item.id,token,function(text,partial,error) {
      contentLoading = null;
      var current = client.agentView(session), valid = false;
      if (current != null && current.items != null) for (candidate in current.items)
        if (candidate.turn == item.turn && candidate.id == item.id && candidate.contentToken == token) valid=true;
      if (valid && text != null && error == null) {
        storeLoadedContent(key, token, text, partial);
      } else if (valid) { contentErrors.set(key,error == null ? "Message content is unavailable" : error); contentErrorTokens.set(key,token); }
      if (returned) invalidate();
    });
    returned = true;
  }

  static function paragraph(value:String):Text {
    var style = new LayoutStyle();
    style.width = LayoutAxis.grow();
    return new Text(value, style);
  }

  static function commandStatus(state:String):String return switch state {
    case "inProgress", "running": "Running";
    case "completed": "Completed";
    case "failed": "Failed";
    case "interrupted": "Interrupted";
    case "cancelled", "canceled": "Cancelled";
    case "pending": "Pending";
    case _: "Unknown";
  }

  static function quietButton(label:String, action:Void->Void, ?key:String, ?enabled:Bool, ?leadingIcon:IconName, ?iconSize:Float,
      ?accessibilityLabel:String, ?leadingView:View, ?ellipsizeLabel:Bool, ?onClickEvent:UiEvent->Void, ?width:LayoutAxis,
      ?height:LayoutAxis, ?padding:Insets, ?childGap:Float, touch:Bool = false):Button {
    // A button's style is final: callers give its size here rather than editing it afterwards.
    var compact = new LayoutStyle();
    compact.height = height == null ? LayoutAxis.fixed(touch ? 44 : 30) : height;
    compact.padding = padding == null ? new Insets(touch ? 12 : 8, 4, touch ? 12 : 8, 4) : padding;
    if (width != null) compact.width = width;
    else if (touch && label == "") compact.width = LayoutAxis.fixed(44);
    if (childGap != null) compact.childGap = childGap;
    return new Button(label, compact, action, key, enabled, ButtonVariant.Navigation, null, [ExosuitPalette.ViewportToolClass], leadingIcon, null,
      leadingView, null, null, ellipsizeLabel, iconSize, accessibilityLabel, onClickEvent);
  }

  static function touchButtonStyle(touch:Bool):Null<LayoutStyle> {
    if (!touch) return null;
    var style = new LayoutStyle();
    style.height = LayoutAxis.fixed(44.0);
    style.padding = new Insets(12, 0, 12, 0);
    return style;
  }

  /** Clamps request detail text to a concise 2-line summary for the sticky mobile approval bar. */
  static function twoLineSummary(detail:Null<String>):String {
    if (detail == null) return "";
    var raw = StringTools.trim(detail);
    if (raw.length == 0) return "";
    var lines = [for (line in raw.split("\n")) if (StringTools.trim(line).length > 0) StringTools.trim(line)];
    if (lines.length == 0) return "";
    var out = lines.length == 1 ? lines[0] : lines[0] + "\n" + lines[1];
    if (lines.length > 2 || out.length > 140) {
      if (out.length > 137) out = out.substr(0, 137);
      out += "…";
    }
    return out;
  }

  static function withTextContext(prompt:String, files:Array<SessionTextContext>):String {
    var result = prompt;
    for (file in files) result += "\n\n[Workspace text snapshot: " + file.path + "]\n" + file.text + "\n[End workspace text snapshot]";
    return result;
  }

  static function validContextText(value:String):Bool {
    var bytes = haxe.io.Bytes.ofString(value);
    for (index in 0...bytes.length) if (bytes.get(index) == 0) return false;
    return workspace.TextFileContent.validUtf8(bytes);
  }

  public function new(getClient:Void -> Null<WorkspaceAgentClient>, resource:String, root:String, frame:Void -> Void,
      editorPalette:style.Theme, syntaxes:SyntaxRegistry, showMenu:(Array<MenuItem>, UiEvent, Void->Bool)->Void, createReplacement:String->Void,
      ?openLink:String->Void, ?workspaceActions:SessionWorkspaceActions, ?autoFocusPrompt:Void->Bool, ?compactPhoneHeader:Void->Bool) {
    this.getClient = getClient;
    this.resource = resource;
    this.root = root;
    this.frame = frame;
    this.editorPalette = editorPalette;
    this.syntaxes = syntaxes;
    this.showMenu = showMenu;
    this.createReplacement = createReplacement;
    this.openLink = openLink;
    this.workspaceActions = workspaceActions;
    this.autoFocusPrompt = autoFocusPrompt == null ? function() return true : autoFocusPrompt;
    this.compactPhoneHeader = compactPhoneHeader == null ? function() return false : compactPhoneHeader;
    sessionScroll = new SessionScroll();
    var focusesPrompt = this.autoFocusPrompt;
    sessionScroll.touchHost = function() return !focusesPrompt();
    sessionBody = new SessionBody(this);
  }

  /** Re-runs the session scope only. For state that nothing outside this panel shows; UI thread, never inside a build. */
  public function invalidate():Void changes.value = changes.value + 1;

  static function findModel(models:Null<Array<AgentModel>>, slug:String):Null<AgentModel> {
    if (models != null && slug != null && slug != "") for (model in models) if (model.model == slug) return model;
    return null;
  }

  static function effortLabel(value:String):String {
    return switch (value) {
      case "xhigh": "Extra high effort";
      case "max": "Maximum effort";
      case "none": "No reasoning effort";
      case "minimal": "Minimal effort";
      default: (value.length == 0 ? value : value.substr(0, 1).toUpperCase() + value.substr(1) + " effort");
    };
  }

  /** Pi has the supervised / auto-accept / full-access permission modes. */
  static function usesSupervisedModes(provider:Null<String>):Bool {
    return provider == "pi";
  }

  /** ACP v1 providers use ACP session permission modes instead of Codex permission profiles. */
  static function isAcpProvider(provider:Null<String>):Bool {
    return provider == "antigravity" || provider == "opencode";
  }

  static function providerName(provider:Null<String>):String {
    return switch (provider) {
      case "claude": "Claude";
      case "pi": "Pi";
      case "antigravity": "Antigravity";
      case "opencode": "OpenCode";
      default: "Codex";
    };
  }

  static function piPermissionLabel(mode:String):String {
    return switch (mode) {
      case "supervised": "Supervised";
      case "acceptEdits": "Auto-accept edits";
      case "fullAccess": "Full access";
      default: "Supervised";
    };
  }

  static function acpPermissionModes(current:Null<String>, ?advertised:Null<Array<String>>):Array<String> {
    var modes = advertised != null && advertised.length > 0 ? advertised.copy() : ["default", "accept-edits", "auto", "plan"];
    if (current != null && current != "" && modes.indexOf(current) < 0) modes.push(current);
    return modes;
  }

  static function acpPermissionLabel(mode:Null<String>):String {
    return switch (mode) {
      case null, "", "default": "Default";
      case "accept-edits", "acceptEdits": "Accept edits";
      case "auto": "Auto";
      case "plan": "Plan";
      default:
        var words = StringTools.replace(StringTools.replace(mode, "_", " "), "-", " ").split(" ");
        var formatted = [for (w in words) if (w.length > 0) w.substr(0, 1).toUpperCase() + w.substr(1)];
        formatted.length == 0 ? mode : formatted.join(" ");
    };
  }

  static function recoveryPresentation(reason:Null<String>):CodexRecoveryPresentation {
    return switch (reason) {
      case "explicit-resume": {label: "Resume session", message: "Resume the saved conversation. Messages with uncertain delivery will not be resent. Recent activity is a shortened snapshot of the conversation.", retryLabel: "Resume session"};
      case "thread-unavailable": {label: "Thread unavailable", message: "Codex could not locate this thread in the current workspace’s history. Retrying will not create a replacement. Create a new session below, or attach the thread if it is still available. This saved session record will remain in Workbench.", retryLabel: null};
      case "active-writer": {label: "Open in another client", message: "Another Codex client currently owns this thread. Finish or close the session there, then check its availability here.", retryLabel: "Check availability"};
      case "workspace-mismatch": {label: "Different workspace", message: "This thread belongs to a different workspace. Switch to that workspace or attach a thread from the current one.", retryLabel: null};
      case "setup-required": {label: "Codex setup needed", message: "Codex needs setup before this session can reconnect. Check the installation and sign-in, then retry.", retryLabel: "Retry connection"};
      default: {label: "Connection interrupted", message: "Exosuit could not reach this Codex session. It will keep trying to reconnect; you can also retry now.", retryLabel: "Reconnect now"};
    }
  }

  function openPermissionsMenu(client:WorkspaceAgentClient, id:String, thread:String, event:UiEvent):Void {
    var initial = client.agentView(id);
    if (initial == null) return;
    var validMenu = function() {
      var currentClient = getClient();
      if (currentClient == null || currentClient != client || !currentClient.canControlAgents()
          || currentClient.agentBusy())
        return false;
      var currentCatalog = currentClient.agents();
      if (currentCatalog == null || currentCatalog.root != root) return false;
      var current = currentClient.agentView(id);
      return current != null && current.record.thread == thread
        && current.record.state != "creating" && current.record.state != "reconnect-failed"
        && current.connectionState != "reconnecting";
    };
    if (isAcpProvider(initial.record.provider)) {
      var currentMode = initial.record.permissionMode == null || initial.record.permissionMode == "" ? "default" : initial.record.permissionMode;
      var choices:Array<MenuItem> = [];
      for (mode in acpPermissionModes(currentMode, initial.permissionModes)) {
        var selectedMode = mode;
        choices.push(new MenuItem(mode, acpPermissionLabel(mode) + (currentMode == mode ? "  ✓" : ""), function() {
          if (validMenu()) client.agentAction(id, "permissions", selectedMode, null);
        }));
      }
      showMenu(choices, event, validMenu);
      return;
    }
    if (initial.record.provider == "claude" || usesSupervisedModes(initial.record.provider)) {
      var choices:Array<MenuItem> = [];
      var claudeModes = ["default", "acceptEdits", "auto", "plan"];
      if (initial.record.permissionMode == "bypassPermissions") claudeModes.push("bypassPermissions");
      for (mode in (usesSupervisedModes(initial.record.provider) ? ["supervised", "acceptEdits", "fullAccess"] : claudeModes)) {
        var selectedMode = mode;
        var label = usesSupervisedModes(initial.record.provider) ? piPermissionLabel(mode)
          : (mode == "bypassPermissions" ? "Bypass permissions" : mode);
        choices.push(new MenuItem(mode, label + (initial.record.permissionMode == mode ? "  ✓" : ""), function() {
          if (validMenu()) client.agentAction(id, "permissions", selectedMode, null);
        }));
      }
      showMenu(choices, event, validMenu);
      return;
    }
    var selectedLabel = CodexPermissions.labelForRecord(initial.record.permissionProfile,
      initial.record.sandboxPolicy, initial.record.approvalPolicy);
    var items:Array<MenuItem> = [];
    for (profile in CodexPermissions.profiles()) {
      var choice = profile;
      var selected = selectedLabel == profile.label;
      items.push(new MenuItem(profile.id, profile.label + (selected ? "  ✓" : ""), function() {
        if (validMenu()) client.agentAction(id, "permissions", choice.id, null);
      }));
    }
    showMenu(items, event, validMenu);
  }

  /** What the transcript holds, one "kind: text" line per item, and the session's state, for a test driver (automation only). */
  public function automationTranscript():{state:Null<String>, lines:Array<String>, error:Null<String>, prompt:String} {
    var client = getClient();
    var view = client == null ? null : client.agentView(resource);
    if (view == null) return {state: null, lines: [], error: client == null ? null : client.agentError(), prompt: prompt};
    var items = view.items == null ? [] : view.items;
    return {state: view.record.state, lines: [for (item in items) item.kind + ": " + item.text], error: view.error, prompt: prompt};
  }

  /** Resource ids of the tab a session that did not start keeps (see AgentTabs.showStartFailure); the service knows no such session. */
  public static inline final START_FAILED_PREFIX = "start-failed-";

  /** Set on the tab of a session that did not start: the tab shows why and offers Retry, and nothing is read from the service. */
  public var startFailure(default, set):Null<{message:String, retry:Void->Void}> = null;
  function set_startFailure(value:Null<{message:String, retry:Void->Void}>):Null<{message:String, retry:Void->Void}> {
    startFailure = value;
    invalidate();
    return value;
  }

  /**
    A window build describes the session scope again with a new body function, so the scope runs again with the window
    (haxeon main keeps the body of a scope described again with equal inputs, 29980765e): the client's agents and views,
    which the scope reads but does not track, change only with a window build (ExosuitApp asks for one when the client's
    agent revision moves). Between window builds `invalidate` re-runs the scope alone.
  **/
  public function build(context:BuildContext):ViewRoot {
    context.resourceState(context.id("session-panel-lifecycle-" + resource), function() return this, function(panel) panel.cancelPendingPaste());
    var sessionBody = this.sessionBody, changes = this.changes;
    return new TrackedScope("codex-session", function():View {
      changes.value;
      return sessionBody;
    }).build(context);
  }

  function buildStartFailure(context:BuildContext, failure:{message:String, retry:Void->Void}):ViewRoot {
    var style = new LayoutStyle();
    style.width = LayoutAxis.grow();
    style.height = LayoutAxis.grow();
    style.childGap = 10;
    return new Column("codex-start-failed", [
      new KeyedView("title", new Text("This session did not start")),
      new KeyedView("message", paragraph(failure.message)),
      new KeyedView("retry", new Button("Retry", null, failure.retry, "agent-start-retry", true))
    ], style).build(context);
  }

  function buildSession(context:BuildContext):ViewRoot {
    var failure = startFailure;
    if (failure != null) return buildStartFailure(context, failure);
    if (StringTools.startsWith(resource, START_FAILED_PREFIX))
      return paragraph("This session did not start. Start a new one from the Workbench.").build(context);
    var client = getClient();
    var catalog = client == null ? null : client.agents();
    if (client == null || catalog == null
      || catalog.root != root) { clearTranscriptCache(); return paragraph("Connect to this agent’s workspace to view its session.").build(context); }
    var view = client.agentView(resource);
    if (view == null) { clearTranscriptCache(); return paragraph(client.agentError()
      == null ? "Loading Codex session…" : client.agentError()).build(context); }
    var id = view.record.id;
    var imageThread = view.record.thread;
    syncSubmittingImages(client, imageThread);
    pruneExpiredImageDrafts(client, id);
    // The service record is authoritative, including after rejection or an
    // external settings change. Do not present an unaccepted selection.
    selectedModel = view.record.preferredModel == null ? "" : view.record.preferredModel;
    selectedEffort = view.record.preferredEffort == null ? "" : view.record.preferredEffort;
    var control = client.canControlAgents() && !client.agentBusy();
    var tokens = context.theme.tokens;
    var working = view.record.state == "working";
    var connectionState = view.connectionState == null
      ? (view.record.state == "reconnecting" ? "reconnecting"
        : view.record.state == "disconnected" || view.record.state == "reconnect-failed" || view.record.state == "creating" || view.record.state == "uncertain"
          ? "disconnected" : "connected")
      : view.connectionState;
    var connectionReady = connectionState == "connected";
    var deliveryUncertain = client.agentDeliveryUncertain(id);
    // The service resumes a session whose process ended when a prompt arrives, so the prompt stays usable.
    var promptResumes = view.promptResumes == true && connectionState == "disconnected";
    var canSend = control && (connectionReady || promptResumes) && !working && view.requests.length == 0 && !deliveryUncertain;
    var activeTurn = working || view.record.state == "needs-attention";
    var turnInputActive = activeTurn && (view.supportsQueue == true || view.supportsSteering == true);
    var canQueue = control && connectionReady && view.supportsQueue == true && view.inputToken != null && !deliveryUncertain;
    var canSteer = control && connectionReady && view.supportsSteering == true && view.inputToken != null && view.inputBusy != true && !deliveryUncertain;
    var promptAnswersRequest = false;
    for (req in view.requests) {
      var structured = req.method == "item/tool/requestUserInput" && req.questions != null && req.questions.length > 0 && req.reviewable;
      var selectChoices = req.method == "item/tool/requestUserInput" && req.inputKind == "select" && req.options != null && req.options.length > 0;
      if (req.method == "item/tool/requestUserInput" && !structured && !selectChoices) {
        promptAnswersRequest = true;
        break;
      }
    }
    var recovery = recoveryPresentation(view.recoveryReason);
    var stateLabel = view.record.state == "reconnecting" ? "Reconnecting…"
      : view.record.state == "reconnect-failed" ? recovery.label : view.record.state;
    var effortModel = findModel(view.models, selectedModel == "" ? view.currentModel : selectedModel);
    var composedPrompt = withTextContext(prompt, textContext);
    var promptBytes = haxe.io.Bytes.ofString(composedPrompt).length;
    var submitLimit = turnInputActive ? 4096 : 8192;
    var imagesSupported = imageDrafts.length == 0 || view.supportsImageUpload == true;
    var submitAction = function(action:String) {
      syncSubmittingImages(client, imageThread);
      if (pruneExpiredImageDrafts(client, id) > 0) {
        invalidate();
        return;
      }
      var allowed = action == "queue" ? canQueue : action == "steer" ? canSteer : canSend;
      var limit = action == "queue" || action == "steer" ? 4096 : 8192;
      if (allowed && imagesSupported && !contextLoading && !imageUploading && promptBytes <= limit && (StringTools.trim(prompt) != "" || imageDrafts.length > 0)) {
        var sent = composedPrompt, draft = prompt;
        var submittedText = textContext.copy(), submittedImageDrafts = imageDrafts.copy();
        var submittedImages = [for (image in submittedImageDrafts) image.id];
        var settled = false;
        if (submittedImages.length > 0) {
          for (imageId in submittedImages) submittingImageIds.set(imageId, true);
          submittingClient = client;
          submittingThread = imageThread;
          submittingObservedBusy = false;
        }
        client.agentAction(id,action,sent,null,null,null,function() {
          settled = true;
          for (imageId in submittedImages) submittingImageIds.remove(imageId);
          if (!submittingImageIds.keys().hasNext()) {
            submittingClient = null;
            submittingThread = null;
            submittingObservedBusy = false;
          }
          if (prompt == draft) prompt = "";
          for (file in submittedText) if (textContext.remove(file)) contextRevision++;
          for (image in submittedImageDrafts) if (imageDrafts.remove(image)) {
            contextRevision++; client.removeAgentImage(id, image.id);
          }
          frame();
        }, null, submittedImages.length == 0 ? null : submittedImages);
        if (!settled && submittedImages.length > 0 && client.agentBusy()) submittingObservedBusy = true;
      }
    };
    var touch = !autoFocusPrompt() || context.environment.pointer == EnvironmentPointer.Coarse;
    var phoneHeader = compactPhoneHeader();
    var keyboardOpen = touch && context.textInput.isActive();
    var activePrimaryAction = view.supportsQueue == true ? "queue" : "steer";
    var submit = function() {if (!promptAnswersRequest) submitAction(turnInputActive ? activePrimaryAction : "prompt");};
    var inputStyle = new LayoutStyle();
    var lineCount = prompt.split("\n").length;
    var inputHeight = touch
      ? Math.min(110.0, Math.max(44.0, 44.0 + (lineCount - 1) * 20.0))
      : Math.min(160.0, 56.0 + (lineCount - 1) * 22.0);
    inputStyle.height = LayoutAxis.fixed(inputHeight);
    inputStyle.width = LayoutAxis.grow();
    inputStyle.padding = touch ? new Insets(8, 8, 8, 8) : new Insets(2, 8, 2, 8);
    inputStyle.background = tokens.surfaceRaised;
    var field = new TextField("codex-prompt", prompt, function(v) {
      prompt = v;
      promptRevision++;
      suggestionIndex = 0;dismissSuggestions = false;
      invalidate();
    }, inputStyle, providerName(view.record.provider) + " prompt", multiline:true,
      // Enter sends (Shift+Enter is the newline), so the on-screen keyboard's action key is Send.
      placeholder:"Message " + providerName(view.record.provider) + "…",
      enabled:client.canControlAgents() && (connectionReady || promptResumes), imeAction:5);
    var stop = new Button("Stop", null,
      function() client.agentAction(id, "stop", "", null), "codex-stop", control && connectionReady);
    var headerStyle = new LayoutStyle();
    headerStyle.width = LayoutAxis.grow();
    headerStyle.childGap = 12;
    headerStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
    var headerButtonStyle = new LayoutStyle();
    headerButtonStyle.height = LayoutAxis.fixed(touch ? 44 : 32);
    if (touch) headerButtonStyle.padding = new Insets(10, 0, 10, 0);
    var titleStyle = new LayoutStyle();
    titleStyle.width = LayoutAxis.grow();
    var heading = new Column("codex-session-heading", [
      new KeyedView("name", new Text(view.record.name, null, tokens.textPrimary, TextStyleOverride.text(18))),
      new KeyedView("status", new Text(providerName(view.record.provider) + " · " + (working ? "Working…" : stateLabel), null,
        working ? tokens.accent : tokens.textSecondary, TextStyleOverride.text(12)))
    ], titleStyle);
    var header:Array<KeyedView> = [new KeyedView("title", heading)];
    var canStopAttention = view.record.provider == "claude" || usesSupervisedModes(view.record.provider) || isAcpProvider(view.record.provider);
    var showStop = working || (canStopAttention && (view.record.state == "needs-attention" || view.requests.length > 0));
    if (!touch && showStop) header.push(new KeyedView("stop", stop));
    var permissionLabel = usesSupervisedModes(view.record.provider) ? piPermissionLabel(view.record.permissionMode)
      : isAcpProvider(view.record.provider) ? acpPermissionLabel(view.record.permissionMode)
      : view.record.provider == "claude" ? (view.record.permissionMode == null ? "default" : view.record.permissionMode)
      : CodexPermissions.labelForRecord(view.record.permissionProfile, view.record.sandboxPolicy, view.record.approvalPolicy);
    var permissionsEnabled = control && connectionState != "reconnecting"
      && view.record.state != "creating" && view.record.state != "reconnect-failed";
    var permissions = new Button((touch ? "" : "Permissions · ") + permissionLabel + "  ▾", headerButtonStyle, null, "codex-permissions", permissionsEnabled,
      ButtonVariant.Navigation, null, [ExosuitPalette.ChromeActionClass], null, null, new SessionLineIcon("lock", tokens.textSecondary), null, null, null, null,
      "Permissions · " + permissionLabel + "  ▾", function(event) {
        if (permissionsEnabled) openPermissionsMenu(client, id, view.record.thread, event);
      });
    header.push(new KeyedView("details", quietButton(details ? "Hide session details" : "Session details", function() {
      details = !details;
      invalidate();
    }, "codex-details", touch: touch)));
    var rows:Array<KeyedView> = [];
    var workspaceControls:Array<KeyedView> = [];
    var workspaceStrip = buildWorkspaceStrip(client, view, tokens, workspaceControls, touch);
    if (!phoneHeader) {
      rows.push(new KeyedView("header", new Row("codex-header", header, headerStyle)));
      var workspaceStyle = new LayoutStyle(); workspaceStyle.width = LayoutAxis.grow(); workspaceStyle.childGap = 8;
      workspaceStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
      rows.push(new KeyedView("workspace", new Row("agent-workspace-actions", workspaceControls, workspaceStyle)));
    } else {
      var phoneStatusStyle = new LayoutStyle();
      phoneStatusStyle.width = LayoutAxis.grow();
      phoneStatusStyle.childGap = 8;
      phoneStatusStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
      var statusLabelStyle = new LayoutStyle();
      statusLabelStyle.width = LayoutAxis.grow();
      var phoneStatus = new Text(providerName(view.record.provider) + " · " + (working ? "Working…" : stateLabel), statusLabelStyle,
        working ? tokens.accent : tokens.textSecondary, TextStyleOverride.text(12));
      var detailsToggle = quietButton(details ? "Hide details" : "Details", function() {
        details = !details;
        invalidate();
      }, "codex-details", null, null, null, details ? "Hide session details" : "Session details", touch: touch);
      var phoneStatusItems:Array<KeyedView> = [new KeyedView("status", phoneStatus)];
      if (!touch && showStop) phoneStatusItems.push(new KeyedView("stop", stop));
      phoneStatusItems.push(new KeyedView("details", detailsToggle));
      rows.push(new KeyedView("phone-status", new Row("codex-phone-status", phoneStatusItems, phoneStatusStyle)));
    }
    if (details) {
      rows.push(new KeyedView("directory", paragraph(view.record.cwd)));
      rows.push(new KeyedView("thread", paragraph((view.record.provider == "claude" ? "Claude session: " : isAcpProvider(view.record.provider) ? providerName(view.record.provider) + " session: " : "Thread: ") + view.record.thread)));
      rows.push(new KeyedView("connection", paragraph("Connection: " + connectionState)));
      rows.push(new KeyedView("diagnostics-toggle", new Button(diagnostics ? "Hide diagnostics" : "Show diagnostics", touchButtonStyle(touch), function() {
        diagnostics = !diagnostics;
        invalidate();
      })));
    }
    if (view.record.thread != "" && (view.record.state == "reconnect-failed" || connectionState == "disconnected")) {
      var recoveryStyle = new LayoutStyle();
      recoveryStyle.width = LayoutAxis.grow();
      recoveryStyle.childGap = 10;
      var recoveryControls = [new KeyedView("message", paragraph(promptResumes
        ? "This session's process ended; the conversation is kept. Send a message or press Resume session to continue it."
        : recovery.message))];
      if (view.recoveryReason == "thread-unavailable") {
        var create = new Button("Create new session", null,
          function() createReplacement(view.record.group), "codex-create-replacement", control);
        recoveryControls.push(new KeyedView("create-replacement", create));
      } else if (recovery.retryLabel != null) {
        var retry = new Button(recovery.retryLabel, null,
          function() client.agentAction(id, "connect", "", null), "codex-retry-connection", control);
        recoveryControls.push(new KeyedView("retry", retry));
      }
      rows.push(new KeyedView("recovery-error", new Row("codex-recovery-error", recoveryControls, recoveryStyle)));
    }
    var style = new LayoutStyle();
    style.height = LayoutAxis.grow(touch ? MIN_TOUCH_ACTIVITY_HEIGHT : MIN_ACTIVITY_HEIGHT);
    style.width = LayoutAxis.grow();
    var activity:Array<KeyedView> = [];
    var requestCards = buildRequestCards(client, view, tokens, control, connectionReady, touch);
    var history = client.agentHistory(id);
    if (history.detached || history.resetRequired) {
      activity.push(new KeyedView("history-window-note", paragraph(history.resetRequired
        ? "This history window changed. Return to the latest messages to continue."
        : "Showing an older history window; newer messages are outside this view.")));
      activity.push(new KeyedView("history-reset", quietButton("Return to latest messages", function() {
        historyAnchor = null; historyAnchorOffset = null; historyReturnToLatest = true; client.resetAgentHistory(id); frame();
      }, "agent-history-reset", touch: touch)));
    }
    if (history.error != null) activity.push(new KeyedView("history-error", paragraph(history.error)));
    if (history.hasOlder && !history.resetRequired) {
      var earlier = quietButton(history.loading ? "Loading earlier messages…" : history.error != null ? "Retry earlier messages" : "Load earlier messages", function() {
        client.loadOlderAgentItems(id, function(error) {
          if (error == null) rememberHistoryAnchor();
          frame();
        });
        frame();
      }, "agent-history-earlier", !history.loading, touch: touch);
      activity.push(new KeyedView("history-earlier", earlier));
    }
    appendTranscript(context, client, view, tokens, activity, touch);
    for (requestCard in requestCards) activity.push(requestCard);
    if (details && diagnostics) activity.push(new KeyedView("diagnostics", paragraph(view.activity)));
    if (working) {
      var workingStyle = new LayoutStyle();
      workingStyle.width = LayoutAxis.grow();
      workingStyle.padding = new Insets(16, 10, 16, 10);
      activity.push(new KeyedView("working", new Text("●  " + providerName(view.record.provider) + " is working…", workingStyle, tokens.accent)));
    }
    appendPendingInputs(activity, client, view, tokens, control, connectionReady, touch);

    var error = client.agentError() == null ? view.error : client.agentError();
    if ((view.record.state == "reconnect-failed" || connectionState == "disconnected")
      && error == view.error && !(details && diagnostics)) error = null;
    if (error != null) activity.push(new KeyedView("error", paragraph(error)));
    var activityStyle = new LayoutStyle();
    activityStyle.width = LayoutAxis.grow();
    activityStyle.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.Center;
    activityStyle.childGap = touch ? 8 : 12;
    activityStyle.padding = touch ? new Insets(0, 6, 0, 12) : new Insets(0, 12, 0, 16);
    if (!touch && view.requests.length > 0) {
      var requestCount = view.requests.length + (view.requestsOmitted == null ? 0 : view.requestsOmitted);
      var noticeStyle = new LayoutStyle(); noticeStyle.width = LayoutAxis.grow(); noticeStyle.childGap = 8;
      noticeStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center; noticeStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
      var noticeLabel = new LayoutStyle(); noticeLabel.width = LayoutAxis.grow();
      rows.push(new KeyedView("request-notice", new Row("agent-request-notice", [
        new KeyedView("label", new Text("Input needed · " + requestCount + (requestCount == 1 ? " request" : " requests"), noticeLabel, tokens.textSecondary)),
        new KeyedView("review", quietButton("Review request", function() {
          var anchor = requestAnchor, transcript = transcriptViewport;
          if (anchor == null || transcript == null || anchor.resolved == null || transcript.resolved == null) return;
          var target = anchor.globalBounds(), viewport = transcript.globalBounds();
          transcriptScroll.jumpTo(transcriptScroll.offsetX, transcriptScroll.offsetY + target.y - viewport.y - 4);
          invalidate();
        }, "agent-review-request"))
      ], noticeStyle)));
    }
    if (deliveryUncertain) {
      var reviewReady = client.agentDeliveryReviewReady(id);
      var review = quietButton("I checked the conversation", function() {
        if (client.acknowledgeAgentDelivery(id)) frame();
      }, "agent-delivery-review", reviewReady, touch: touch);
      var notice = new LayoutStyle(); notice.width = LayoutAxis.grow(); notice.childGap = 8; notice.padding = new Insets(8, 8, 8, 8);
      rows.push(new KeyedView("delivery-uncertain", new Column("agent-delivery-uncertain", [
        new KeyedView("message", paragraph(reviewReady
          ? "The last message may have been sent. Check the conversation before sending it again."
          : "The last message may have been sent. Refreshing the conversation before review…")),
        new KeyedView("review", review)
      ], notice)));
    }
    var followPending = transcriptFollowPending;
    transcriptFollowPending = false;
    var transcriptInnerStyle = new LayoutStyle();
    transcriptInnerStyle.width = LayoutAxis.grow();
    transcriptInnerStyle.height = LayoutAxis.grow();
    var transcriptView = new AgentTranscript(new Column("codex-items", activity, activityStyle), transcriptInnerStyle, transcriptScroll, invalidate,
      function(node) transcriptViewport = node, historyAnchor != null, historyReturnToLatest || followPending,
      function() historyReturnToLatest = false,
      function() { transcriptFollowPending = true; invalidate(); });
    var transcriptLayers:Array<StackChild> = [
      new StackChild("transcript", transcriptView, 0.0, 0.0, 0, LayoutAxis.grow(), LayoutAxis.grow())
    ];
    if (transcriptScroll.maxScrollY - transcriptScroll.offsetY > 2) {
      var jumpStyle = new LayoutStyle();
      jumpStyle.height = LayoutAxis.fixed(touch ? 44.0 : 32.0);
      jumpStyle.padding = new Insets(touch ? 14.0 : 12.0, 0.0, touch ? 14.0 : 12.0, 0.0);
      jumpStyle.radiusTopLeft = jumpStyle.radiusTopRight = jumpStyle.radiusBottomLeft = jumpStyle.radiusBottomRight = touch ? 22.0 : 16.0;
      var jumpBtn = new Button(touch ? "↓ Latest" : "Jump to latest", jumpStyle, function() {
        transcriptScroll.jumpTo(transcriptScroll.offsetX, transcriptScroll.maxScrollY);
        invalidate();
      }, "agent-jump-latest", true, touch ? ButtonVariant.Primary : ButtonVariant.Secondary, null, null, null, null, null, null, null, null, null, "Jump to latest");
      var jumpHolderStyle = new LayoutStyle();
      jumpHolderStyle.width = LayoutAxis.stretch();
      jumpHolderStyle.height = LayoutAxis.stretch();
      jumpHolderStyle.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.End;
      jumpHolderStyle.childDistribution = haxeon.ui.LayoutStyle.LayoutDistribution.End;
      jumpHolderStyle.padding = new Insets(0.0, 0.0, 12.0, 12.0);
      var passthrough = new RootModifier();
      passthrough.hitTestSelf = false;
      transcriptLayers.push(new StackChild("jump-latest",
        passthrough.modify(new Column("agent-jump-latest-holder", [new KeyedView("button", jumpBtn)], jumpHolderStyle)),
        0.0, 0.0, 5, LayoutAxis.grow(), LayoutAxis.grow()));
    }
    rows.push(new KeyedView("activity", new Stack("agent-transcript-stack", transcriptLayers, style)));
    // Sticky 1-tap Approval Bar pinned right above the composer in thumb reach on touch.
    if (touch && view.requests.length > 0) {
      var firstReq = view.requests[0];
      var requestCount = view.requests.length + (view.requestsOmitted == null ? 0 : view.requestsOmitted);
      var isApproval = firstReq.method == "item/commandExecution/requestApproval" || firstReq.method == "item/fileChange/requestApproval";
      var reqTitle = (firstReq.inputKind == "confirm" ? "Confirmation"
        : firstReq.method == "item/fileChange/requestApproval" ? "File change approval"
        : firstReq.method == "item/commandExecution/requestApproval" ? "Command approval"
        : "Input needed") + (requestCount > 1 ? " · " + requestCount + " pending" : "");
      var summary = twoLineSummary(firstReq.detail);
      var cardRows:Array<KeyedView> = [
        new KeyedView("title", new Text(reqTitle, null, tokens.accent, TextStyleOverride.text(13)))
      ];
      if (summary.length > 0) {
        var sumStyle = new LayoutStyle(); sumStyle.width = LayoutAxis.grow();
        cardRows.push(new KeyedView("summary", new Text(summary, sumStyle, tokens.textPrimary, TextStyleOverride.text(13))));
      }
      var splitBtnStyle = new LayoutStyle();
      splitBtnStyle.width = LayoutAxis.grow();
      splitBtnStyle.height = LayoutAxis.fixed(48.0);
      splitBtnStyle.radiusTopLeft = splitBtnStyle.radiusTopRight = splitBtnStyle.radiusBottomLeft = splitBtnStyle.radiusBottomRight = 8.0;
      if (isApproval) {
        var approveBtn = new Button(firstReq.inputKind == "confirm" ? "Confirm" : "Approve", splitBtnStyle,
          function() client.agentAction(id, "approve", "", firstReq.id), "sticky-approve-" + firstReq.id,
          control && firstReq.reviewable, ButtonVariant.Primary);
        var declineBtn = new Button(firstReq.inputKind == "confirm" ? "Cancel" : "Decline", splitBtnStyle,
          function() client.agentAction(id, "decline", "", firstReq.id), "sticky-decline-" + firstReq.id,
          control, ButtonVariant.Secondary);
        var splitRowStyle = new LayoutStyle(); splitRowStyle.width = LayoutAxis.grow(); splitRowStyle.childGap = 8;
        cardRows.push(new KeyedView("actions", new Row("sticky-approval-actions", [
          new KeyedView("decline", declineBtn),
          new KeyedView("approve", approveBtn)
        ], splitRowStyle)));
      } else {
        var reviewBtn = new Button("Review request", splitBtnStyle, function() {
          var anchor = requestAnchor, transcript = transcriptViewport;
          if (anchor == null || transcript == null || anchor.resolved == null || transcript.resolved == null) return;
          var target = anchor.globalBounds(), viewport = transcript.globalBounds();
          transcriptScroll.jumpTo(transcriptScroll.offsetX, transcriptScroll.offsetY + target.y - viewport.y - 4);
          invalidate();
        }, "agent-review-request", true, ButtonVariant.Primary);
        cardRows.push(new KeyedView("review", reviewBtn));
      }
      var stickyInner = new LayoutStyle();
      stickyInner.width = LayoutAxis.grow();
      stickyInner.padding = new Insets(12, 10, 12, 10);
      stickyInner.childGap = 8;
      stickyInner.background = tokens.surfaceRaised;
      stickyInner.radiusTopLeft = stickyInner.radiusTopRight = stickyInner.radiusBottomLeft = stickyInner.radiusBottomRight = 9;
      var stickyFrame = new LayoutStyle();
      stickyFrame.width = LayoutAxis.grow(0, 880);
      stickyFrame.padding = new Insets(1.5, 1.5, 1.5, 1.5);
      stickyFrame.background = tokens.accent;
      stickyFrame.radiusTopLeft = stickyFrame.radiusTopRight = stickyFrame.radiusBottomLeft = stickyFrame.radiusBottomRight = 10;
      rows.push(new KeyedView("sticky-approval", new Column("agent-sticky-approval-frame", [
        new KeyedView("card", new Column("agent-sticky-approval", cardRows, stickyInner))
      ], stickyFrame)));
    }
    var suggestions = (canSend || (canQueue && !promptAnswersRequest)) && !dismissSuggestions ? AgentCommandCompletion.matches(view.commands,prompt) : [];
    if (suggestionIndex >= suggestions.length) suggestionIndex = 0;
    var completionRows:Array<KeyedView> = [];
    function complete(index:Int):Void {
      if (index < 0 || index >= suggestions.length) return;
      prompt = AgentCommandCompletion.insert(suggestions[index]);
      promptRevision++;
      suggestionIndex = 0;dismissSuggestions = false;promptFocusRequested = false;
      invalidate();
    }
    for (index in 0...suggestions.length) {
      var choice = index;
      var label = AgentCommandCompletion.label(suggestions[index],StringTools.startsWith(prompt,"$"));
      completionRows.push(new KeyedView("suggestion-"+index,new Button((index == suggestionIndex ? "› " : "")+label,null,
        function() complete(choice),"agent-command-suggestion-"+index)));
    }
    var iconSize = touch ? 44.0 : 34.0;
    var sendPad = touch ? 14.0 : 9.0;
    var sendStyle = new LayoutStyle(); sendStyle.width = LayoutAxis.fixed(iconSize); sendStyle.height = LayoutAxis.fixed(iconSize);
    sendStyle.padding = new Insets(sendPad, sendPad, sendPad, sendPad);
    sendStyle.radiusTopLeft = sendStyle.radiusTopRight = sendStyle.radiusBottomLeft = sendStyle.radiusBottomRight = iconSize / 2.0;
    var sendAction = turnInputActive ? activePrimaryAction : "prompt";
    var sendAllowed = sendAction == "queue" ? canQueue : sendAction == "steer" ? canSteer : canSend;
    var sendLabel = sendAction == "queue" ? "Queue message" : sendAction == "steer" ? "Steer now" : "Send";
    var send = new Button("", sendStyle, function() submitAction(sendAction), "codex-send",
      sendAllowed && imagesSupported && !contextLoading && !imageUploading && promptBytes <= submitLimit && (StringTools.trim(prompt) != "" || imageDrafts.length > 0),
      ButtonVariant.Primary, null, null, IconName.ArrowUp, null, null, null, null, null, 16, sendLabel);
    var hint = new Text(deliveryUncertain ? "Sending is paused until you confirm the last message"
      : (turnInputActive
        ? (promptAnswersRequest ? "Answer the request, or use Queue / Steer"
          : (view.supportsQueue == true && view.supportsSteering == true ? "Enter to queue · Steer now to redirect · Shift+Enter for newline"
            : view.supportsSteering == true ? "Enter to steer · Shift+Enter for newline"
            : "Enter to queue · Shift+Enter for newline"))
        : "Enter to send · Shift+Enter for newline") + (view.commands == null ? "" : " · / commands · $ skills"), paragraph("").style, tokens.textSecondary);
    var footerControls:Array<KeyedView> = [];
    if (turnInputActive && view.supportsSteering == true && sendAction != "steer") {
      var steer = new Button("Steer now",null,function() submitAction("steer"),"agent-steer",
        canSteer && imagesSupported && !contextLoading && !imageUploading && promptBytes <= 4096 && (StringTools.trim(prompt) != "" || imageDrafts.length > 0));
      footerControls.push(new KeyedView("steer",steer));
    }
    footerControls.push(new KeyedView("send",send));
    var modelControls = buildModelControls(client, view, tokens, control, working, canSend, effortModel, touch);
    var modelControlsStyle = new LayoutStyle();
    modelControlsStyle.width = LayoutAxis.grow(); modelControlsStyle.childGap = 6;
    modelControlsStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
    modelControlsStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
    var showWorkspaceFooter = workspaceStrip != null && !keyboardOpen;
    var composerStyle = new LayoutStyle();
    composerStyle.width = LayoutAxis.grow();
    composerStyle.childGap = touch ? 6 : 8;
    composerStyle.padding = touch ? new Insets(8, 8, 8, 6) : new Insets(14, 12, 14, 12);
    composerStyle.background = tokens.surfaceRaised;
    composerStyle.radiusTopLeft = composerStyle.radiusTopRight = composerStyle.radiusBottomLeft = composerStyle.radiusBottomRight = 8;
    if (showWorkspaceFooter) composerStyle.radiusBottomLeft = composerStyle.radiusBottomRight = 0;
    // Capture on a stable parent so the field's own patch updates retain keyboard behavior.
    var promptStyle = new LayoutStyle();
    promptStyle.width = LayoutAxis.grow();
    // Decorated where it is built, inside the session: a scope's body must build its own root before any other node.
    // The prompt field (the decorated root itself, labelled "<provider> prompt") takes focus once it is laid out. Its
    // node is looked up only until that focus is asked for: the lookup walks the field's subtree.
    var focus = new RootModifier();
    var built:Null<ViewRoot> = null;
    focus.onRoot(function(root) built = root);
    focus.onResolved(function(_) {
      var root = built;
      if (root == null || promptFocusRequested || !autoFocusPrompt()) return;
      var child = ViewRoots.find(root, root.id);
      // A field built this frame is not focusable until the frame is published, so a requestFocus from here is
      // refused; the request after layout is applied by the publish.
      if (child != null && child.focusable && child.enabled) {
        promptFocusRequested = true;
        context.requestFocusAfterLayout(child.id);
      }
    });
    var promptField:View = focus.modify(field);
    var promptKeys = new RootModifier();
    var promptView = new RequestAnchor(new Column("codex-prompt-keys", [new KeyedView("field", promptField)], promptStyle), null, promptKeys);
    {
      promptKeys.on(UiEventKind.KeyDown, function(event) {
        if (event.key == UiKey.V && !(event.modifiers & (UiModifier.Control | UiModifier.Super)).isEmpty()
            && !event.modifiers.contains(UiModifier.Alt) && workspaceActions != null && workspaceActions.pasteImage != null
            && view.supportsImageUpload == true && control && connectionReady) {
          if (imageUploading || imageDrafts.length >= 2) {
            var clipboardHasImg = hasClipboardImage != null ? hasClipboardImage() : SessionClipboardImage.hasImage();
            if (clipboardHasImg) {
              event.preventDefault(); event.stopImmediatePropagation();
              imageError = imageUploading ? "Wait for the current image upload" : "Remove an image before pasting another";
              invalidate();
            }
            return;
          }
          var readClipboard:Void->{bytes:Null<haxe.io.Bytes>, error:Null<String>, ?pending:Null<((Null<haxe.io.Bytes>, Null<String>)->Void)->Void>, ?cancel:Null<Void->Void>} = cast workspaceActions.pasteImage;
          var pasted = readClipboard();
          var pendingPaste:Null<((Null<haxe.io.Bytes>, Null<String>)->Void)->Void> = pasted.pending;
          var cancelPaste:Null<Void->Void> = pasted.cancel;
          if (pasted.bytes != null || pasted.error != null || pendingPaste != null) {
            event.preventDefault(); event.stopImmediatePropagation();
            if (pasted.error != null) imageError = pasted.error;
            else if (pendingPaste != null) {
              var generation = ++imageGeneration;
              imageUploading = true; imageError = null;
              pendingPasteCancel = cancelPaste;
              pendingPaste(function(bytes, error) {
                if (pendingPasteCancel == cancelPaste) pendingPasteCancel = null;
                if (generation != imageGeneration) return;
                if (!imageSessionCurrent(client, id, imageThread)) {
                  imageUploading = false; imageError = "Session changed while pasting the image"; frame(); return;
                }
                if (error != null || bytes == null) {
                  imageUploading = false; imageError = error; frame(); return;
                }
                uploadImage(client, id, imageThread, "Pasted image.png", bytes, generation);
              });
            } else {
              var generation = ++imageGeneration;
              imageUploading = true; imageError = null;
              uploadImage(client,id,imageThread,"Pasted image.png",cast pasted.bytes,generation);
            }
            frame(); return;
          }
        }
        if (suggestions.length > 0 && (event.modifiers & (UiModifier.Shift | UiModifier.Control | UiModifier.Alt)).isEmpty()) {
          if (event.key == UiKey.Down || event.key == UiKey.Up) {
            event.preventDefault();event.stopImmediatePropagation();
            suggestionIndex = (suggestionIndex + (event.key == UiKey.Down ? 1 : suggestions.length-1)) % suggestions.length;
            invalidate();return;
          }
          if (event.key == UiKey.Tab || event.key == UiKey.Enter) {
            event.preventDefault();event.stopImmediatePropagation();complete(suggestionIndex);return;
          }
          if (event.key == UiKey.Escape) {
            event.preventDefault();event.stopImmediatePropagation();dismissSuggestions = true;invalidate();return;
          }
        }
        if (event.key == UiKey.Enter && !event.modifiers.contains(UiModifier.Shift)) {
          event.preventDefault();
          event.stopImmediatePropagation();
          submit();
        }
      }, haxeon.ui.core.UiEvent.UiEventPhase.Capture);
    }
    var composerFrame = new LayoutStyle();
    composerFrame.width = LayoutAxis.grow(0, 880);
    composerFrame.padding = new Insets(1, 1, 1, 1);
    composerFrame.childGap = showWorkspaceFooter ? 1 : 0;
    composerFrame.background = tokens.border;
    composerFrame.radiusTopLeft = composerFrame.radiusTopRight = composerFrame.radiusBottomLeft = composerFrame.radiusBottomRight = 8;
    var contextRows:Array<KeyedView> = [], contextActions:Array<KeyedView> = [];
    buildComposerContext(client, view, tokens, control, connectionReady, imagesSupported, imageThread, contextRows, contextActions, touch);
    if (promptBytes > submitLimit) contextRows.push(new KeyedView("limit", new Text("Message and included text exceed the " + submitLimit + " byte limit.", null, tokens.danger)));
    modelControls.push(new KeyedView("permissions", new SettingMenuButton(permissions, permissionLabel)));
    var composerBodyRows:Array<KeyedView>;
    if (touch) {
      // Compact 2-row thumb-zone composer:
      // Row 1: growing prompt input (44-110dp) + inline 44x44 circular Send/Stop button.
      var showInlineStop = working && !turnInputActive;
      var primaryBtn:View = showInlineStop
        ? new Button("", sendStyle, function() client.agentAction(id, "stop", "", null), "codex-stop", control && connectionReady,
            ButtonVariant.Secondary, null, null, IconName.Close, null, null, null, null, null, 16, "Stop")
        : send;
      var row1Style = new LayoutStyle();
      row1Style.width = LayoutAxis.grow();
      row1Style.childGap = 6;
      row1Style.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.End;
      var row1 = new Row("codex-touch-composer-row1", [
        new KeyedView("prompt", promptView),
        new KeyedView("primary", primaryBtn)
      ], row1Style);
      // Row 2: single non-wrapping 44dp strip ([+ Attach] + compact scrollable [Model] [Effort] [Mode] pills).
      var stripItems:Array<KeyedView> = [];
      for (action in contextActions) stripItems.push(action);
      if (turnInputActive && view.supportsSteering == true && sendAction != "steer") {
        var steerBtn = new Button("Steer", touchButtonStyle(true), function() submitAction("steer"), "agent-steer",
          canSteer && imagesSupported && !contextLoading && !imageUploading && promptBytes <= 4096 && (StringTools.trim(prompt) != "" || imageDrafts.length > 0));
        stripItems.push(new KeyedView("steer", steerBtn));
      }
      if (!showInlineStop && (turnInputActive || (canStopAttention && (view.record.state == "needs-attention" || view.requests.length > 0)))) {
        var stopStripStyle = new LayoutStyle();
        stopStripStyle.height = LayoutAxis.fixed(44.0);
        stopStripStyle.padding = new Insets(12, 0, 12, 0);
        var stripStop = new Button("Stop", stopStripStyle, function() client.agentAction(id, "stop", "", null),
          "codex-stop", control && connectionReady, ButtonVariant.Secondary);
        stripItems.push(new KeyedView("stop", stripStop));
      }
      for (mc in modelControls) stripItems.push(mc);
      var stripRowStyle = new LayoutStyle();
      stripRowStyle.width = LayoutAxis.fit();
      stripRowStyle.height = LayoutAxis.fixed(44.0);
      stripRowStyle.childGap = 6;
      stripRowStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
      var stripScrollStyle = new LayoutStyle();
      stripScrollStyle.width = LayoutAxis.grow();
      stripScrollStyle.height = LayoutAxis.fixed(44.0);
      var row2 = new ScrollView("codex-touch-controls-scroll",
        new Row("codex-model-controls", stripItems, stripRowStyle), stripScrollStyle, ScrollAxis.Horizontal, null, null, false);
      composerBodyRows = [
        new KeyedView("row1", row1),
        new KeyedView("context", new Column("agent-context", contextRows)),
        new KeyedView("suggestions", new Column("agent-command-suggestions", completionRows)),
        new KeyedView("commands-error", new Text(view.commandsError == null ? "" : view.commandsError)),
        new KeyedView("models", row2)
      ];
    } else {
      var spacerStyle = new LayoutStyle(); spacerStyle.width = LayoutAxis.grow();
      var trailing:Array<KeyedView> = [new KeyedView("spacer", new Column("composer-spacer", [], spacerStyle))];
      for (action in contextActions) trailing.push(action);
      for (action in footerControls) trailing.push(action);
      var trailingStyle = new LayoutStyle(); trailingStyle.width = LayoutAxis.grow(turnInputActive ? 170 : 110); trailingStyle.childGap = 6;
      trailingStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
      modelControls.push(new KeyedView("trailing", new Row("composer-trailing", trailing, trailingStyle)));
      composerBodyRows = [
        new KeyedView("prompt", promptView),
        new KeyedView("context", new Column("agent-context", contextRows)),
        new KeyedView("suggestions", new Column("agent-command-suggestions", completionRows)),
        new KeyedView("commands-error", new Text(view.commandsError == null ? "" : view.commandsError)),
        new KeyedView("models", new Row("codex-model-controls", modelControls, modelControlsStyle))
      ];
    }
    var composerChildren:Array<KeyedView> = [new KeyedView("content", new Column("codex-composer", composerBodyRows, composerStyle))];
    if (showWorkspaceFooter) composerChildren.push(workspaceStrip);
    rows.push(new KeyedView("composer", new Column("codex-composer-frame", composerChildren, composerFrame)));
    if (turnInputActive && !touch) rows.push(new KeyedView("composer-hint", hint));
    var viewport = new LayoutStyle();
    var minSessionHeight = touch ? MIN_TOUCH_SESSION_HEIGHT : (MIN_SESSION_HEIGHT + inputStyle.height.value - 56);
    viewport.height = LayoutAxis.grow(minSessionHeight);
    viewport.width = LayoutAxis.grow();
    viewport.childAlignX = haxeon.ui.LayoutStyle.LayoutAlignmentX.Center;
    viewport.background = tokens.surface;
    viewport.padding = touch ? new Insets(8, 6, 8, 8) : new Insets(20, 16, 20, 16);
    viewport.childGap = touch ? 6 : 12;
    // Preserve a usable activity viewport. When the header and composer cannot
    // fit, scroll the whole session rather than clipping its action controls.
    var scrollStyle = new LayoutStyle();
    scrollStyle.height = LayoutAxis.grow();
    scrollStyle.width = LayoutAxis.grow();
    scrollStyle.background = tokens.surface;
    var session = new ScrollView("codex-session-viewport", new Column("codex-session", rows, viewport), scrollStyle,
      haxeon.ui.widgets.scroll.ScrollView.ScrollAxis.Vertical, sessionScroll, fillViewport: true);
    return session.build(context);
  }

  /** The workspace strip under the composer (worktree, branch, Git actions); pushes the Files / Review changes buttons to `controls`. */
  function buildWorkspaceStrip(client:WorkspaceAgentClient, view:AgentView, tokens:ThemeTokens, controls:Array<KeyedView>, touch:Bool = false):Null<KeyedView> {
    var actions = workspaceActions;
    if (actions == null) return null;
    var id = view.record.id;
    var stripItems:Array<KeyedView> = [];
    var stripTrailing:Array<KeyedView> = [];
    var hasBranch = false;
    var groupStyle = new LayoutStyle(); groupStyle.width = LayoutAxis.fit(); groupStyle.childGap = 4;
    var filesButton = quietButton("Files", actions.explore, "agent-open-files", null, IconName.FolderOpen, 14, touch: touch);
    var changesButton = quietButton("Review changes", actions.reviewChanges, "agent-review-changes", null, IconName.Activity, 14, touch: touch);
    var navigation = new KeyedView("navigation", new Row("agent-workspace-navigation", [
      new KeyedView("files", filesButton),
      new KeyedView("changes", changesButton)
    ], groupStyle));
    var repositoryItems:Array<MenuItem> = [];
    var initialThread = view.record.thread, initialCwd = view.record.cwd, initialProvider = view.record.provider;
    var menuValid = function() {
      var current = getClient();
      if (current == null || current != client) return false;
      var catalog = current.agents(), session = current.agentView(id);
      return catalog != null && catalog.root == root && session != null && session.record.thread == initialThread
        && session.record.cwd == initialCwd && session.record.provider == initialProvider;
    };
    if (actions.worktreeLabel != null && actions.selectWorktree != null && actions.canSelectWorktree != null) {
      var worktreeLabel:Void->String = cast actions.worktreeLabel;
      var label = worktreeLabel();
      var worktreeAction:Void->Void = cast actions.selectWorktree;
      var worktreeAvailable:Void->Bool = cast actions.canSelectWorktree;
      var worktree = quietButton(label + " ▾", function() { if (menuValid() && worktreeAvailable()) worktreeAction(); }, "agent-select-worktree",
        worktreeAvailable(), null, null, "Select worktree", new SessionLineIcon("worktree", tokens.textSecondary), true,
        width: LayoutAxis.grow(124, 220), touch: touch);
      stripItems.push(new KeyedView("worktree", new SessionDirectoryTooltip(worktree, view.record.cwd)));
    } else stripItems.push(new KeyedView("workspace-context", new MiddleEllipsisText("workspace-context", actions.context(), true,
      TextStyleOverride.text(12, null, tokens.textSecondary))));
    if (actions.branchLabel != null && actions.selectBranch != null && actions.canSelectBranch != null) {
      var branchLabel:Void->String = cast actions.branchLabel;
      var label = branchLabel();
      var branchAction:Void->Void = cast actions.selectBranch;
      var branchAvailable:Void->Bool = cast actions.canSelectBranch;
      var branch = quietButton(label + " ▾", function() { if (menuValid() && branchAvailable()) branchAction(); }, "agent-select-branch",
        branchAvailable(), null, null, "Select branch", new SessionLineIcon("branch", tokens.textSecondary), true,
        width: LayoutAxis.grow(112, 180), touch: touch);
      hasBranch = true;
      stripTrailing.push(new KeyedView("branch", new SettingMenuButton(branch, label)));
    }
    function repositoryAction(key:String, label:String, available:Null<Void->Bool>, action:Null<Void->Void>):Void {
      if (available == null || action == null) return;
      var permitted:Void->Bool = cast available, run:Void->Void = cast action;
      if (permitted()) repositoryItems.push(new MenuItem(key, label, function() {
        if (menuValid() && permitted()) run();
      }));
    }
    repositoryAction("worktree", "New worktree", actions.canCreateWorktree, actions.newWorktree);
    repositoryAction("commit", "Commit changes", actions.canCommitChanges, actions.commitChanges);
    repositoryAction("github", "Open GitHub", actions.canOpenGithub, actions.githubRepository);
    repositoryAction("pull-request", "Open pull request page", actions.canOpenPullRequest, actions.githubPullRequest);
    if (repositoryItems.length > 0) {
      var repository = quietButton("Git ▾", function() {}, "agent-repository-actions", null, null, null, "Repository actions", null, null,
        function(event) { if (menuValid()) showMenu(repositoryItems, event, menuValid); }, touch: touch);
      stripTrailing.push(new KeyedView("repository-actions", repository));
    }
    if (stripTrailing.length > 0) {
      var trailingSpace = new LayoutStyle(); trailingSpace.width = LayoutAxis.grow();
      stripTrailing.unshift(new KeyedView("spacer", new Column("workspace-strip-spacer", [], trailingSpace)));
      var trailingStyle = new LayoutStyle(); trailingStyle.width = LayoutAxis.grow(hasBranch ? 180 : 70); trailingStyle.childGap = 4;
      stripItems.push(new KeyedView("trailing", new Row("workspace-strip-trailing", stripTrailing, trailingStyle)));
    }
    controls.push(navigation);
    var stripStyle = new LayoutStyle(); stripStyle.width = LayoutAxis.grow(0, 880);
    stripStyle.padding = new Insets(10, 2, 10, 2); stripStyle.childGap = 4;
    stripStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
    stripStyle.background = tokens.surfaceRaised;
    stripStyle.radiusTopLeft = stripStyle.radiusTopRight = 0;
    stripStyle.radiusBottomLeft = stripStyle.radiusBottomRight = 7;
    stripStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
    return new KeyedView("workspace-strip", new Row("agent-workspace-strip", stripItems, stripStyle));
  }

  /** The queued, steering and provider-pending inputs, appended at the bottom of the transcript `activity`. */
  function appendPendingInputs(activity:Array<KeyedView>, client:WorkspaceAgentClient, view:AgentView, tokens:ThemeTokens, control:Bool, connectionReady:Bool, touch:Bool = false):Void {
    var id = view.record.id;
    var providerLabel = providerName(view.record.provider);
    var pending = view.pendingInputs == null ? [] : view.pendingInputs;
    var nativePending = view.nativePending == null ? [] : view.nativePending;
    var queuedCount = 0;
    var pendingCards:Array<KeyedView> = [];
    for (input in pending) {
      if (input.state == "queued") queuedCount++;
      if (input.state == "steering" && nativePending.length > 0) continue;
      var entry = input;
      var title = (entry.kind == "queue" ? "Follow-up" : entry.kind == "steer" ? "Steering" : "Clear " + providerLabel + " queue") + " · " + entry.state;
      var message = title + "\n" + entry.text.substr(0,512);
      if (entry.text.length > 512) message += "\nPreview shortened. Use as draft to review the full message.";
      if (entry.error != null) message += "\n" + entry.error;
      if (entry.state == "uncertain") message += "\nDelivery is uncertain. Check " + providerLabel + "’s history before sending a new copy.";
      var controls:Array<KeyedView> = [];
      if (entry.state == "queued" || entry.state == "uncertain" || entry.state == "rejected") {
        var remove = quietButton(entry.state == "queued" ? "Remove queued message" : "Dismiss input",
          function() client.agentAction(id,"remove-input","",entry.id),"agent-remove-input-"+entry.id,control, touch: touch);
        controls.push(new KeyedView("remove",remove));
        if (entry.text != "") {
          var draft = quietButton("Use as draft",function() {prompt=entry.text;promptRevision++;promptFocusRequested=false;invalidate();},null,control, touch: touch);
          controls.push(new KeyedView("draft",draft));
        }
      }
      var cardStyle = new LayoutStyle();
      cardStyle.width = LayoutAxis.grow(0, 880);
      cardStyle.padding = new Insets(14, 10, 14, 10);
      cardStyle.childGap = 6;
      cardStyle.background = tokens.surfaceRaised;
      cardStyle.radiusTopLeft = cardStyle.radiusTopRight = cardStyle.radiusBottomLeft = cardStyle.radiusBottomRight = 6;
      var cardChildren:Array<KeyedView> = [new KeyedView("text", paragraph(message))];
      if (controls.length > 0) {
        var controlsStyle = new LayoutStyle();
        controlsStyle.width = LayoutAxis.grow();
        controlsStyle.childGap = 8;
        controlsStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
        cardChildren.push(new KeyedView("controls", new Row("controls", controls, controlsStyle)));
      }
      pendingCards.push(new KeyedView("pending-input-"+entry.id, new Column("pending-input-"+entry.id, cardChildren, cardStyle)));
    }
    if (view.supportsQueue == true && queuedCount > 0) {
      var queueControl = quietButton(view.queuePaused == true ? "Resume queued messages" : "Pause queued messages",
        function() client.agentAction(id,view.queuePaused == true ? "resume-queue" : "pause-queue","",null),"agent-queue-policy",
        control && (view.queuePaused != true || connectionReady), touch: touch);
      var queueBarStyle = new LayoutStyle();
      queueBarStyle.width = LayoutAxis.grow(0, 880);
      queueBarStyle.padding = new Insets(12, 8, 12, 8);
      queueBarStyle.childGap = 8;
      queueBarStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
      queueBarStyle.wrapMode = haxeon.ui.LayoutStyle.LayoutWrapMode.Wrap;
      queueBarStyle.background = tokens.surfaceRaised;
      queueBarStyle.radiusTopLeft = queueBarStyle.radiusTopRight = queueBarStyle.radiusBottomLeft = queueBarStyle.radiusBottomRight = 6;
      activity.push(new KeyedView("queue-state",new Row("agent-queue-state",[
        new KeyedView("label",paragraph(Std.string(queuedCount)+" queued follow-up(s)"+(view.queuePaused == true ? " · Paused" : ""))),
        new KeyedView("control",queueControl)
      ], queueBarStyle)));
    }
    for (card in pendingCards) activity.push(card);
    if (nativePending.length > 0) {
      var nativeStyle = new LayoutStyle();
      nativeStyle.width = LayoutAxis.grow(0, 880);
      nativeStyle.padding = new Insets(14, 10, 14, 10);
      nativeStyle.childGap = 6;
      nativeStyle.background = tokens.surfaceRaised;
      nativeStyle.radiusTopLeft = nativeStyle.radiusTopRight = nativeStyle.radiusBottomLeft = nativeStyle.radiusBottomRight = 6;
      var nativeRows:Array<KeyedView> = [];
      if (view.record.provider == "pi") {
        var clear = quietButton("Clear Pi pending messages",function() client.agentAction(id,"clear-native-queue","",null),"agent-clear-native-inputs",
          control && connectionReady && view.inputBusy != true, touch: touch);
        nativeRows.push(new KeyedView("native-clear",clear));
      }
      for (index in 0...nativePending.length) {
        var nativeInput = nativePending[index];
        nativeRows.push(new KeyedView("native-input-"+index,paragraph(providerLabel + " pending · "+(nativeInput.kind == "steer" ? "Steering" : "Follow-up")+"\n"+nativeInput.text+(nativeInput.truncated ? "\nPreview shortened" : ""))));
      }
      activity.push(new KeyedView("native-pending", new Column("agent-native-pending", nativeRows, nativeStyle)));
    }
  }

  /** A card per request waiting for an answer (approvals, questions, choices), the first one anchored for "Review request". */
  function buildRequestCards(client:WorkspaceAgentClient, view:AgentView, tokens:ThemeTokens, control:Bool, connectionReady:Bool, touch:Bool = false):Array<KeyedView> {
    var id = view.record.id;
    var requestCards:Array<KeyedView> = [];
    requestAnchor = null;
    var retainedQuestions:Map<String, SessionQuestionForm> = [];
    var retainedRequestDetails:Map<String, Bool> = [];
    for (request in view.requests) {
      var r = request;
      var requestRows:Array<KeyedView> = [];
      var structured = r.method == "item/tool/requestUserInput" && r.questions != null && r.questions.length > 0 && r.reviewable;
      var detailExpanded = expandedRequestDetails.get(r.id) == true;
      if (detailExpanded) retainedRequestDetails.set(r.id, true);
      requestRows.push(new KeyedView(
        "request-" + r.id,
        paragraph((r.inputKind == "confirm" ? "Confirmation" : r.method == "item/tool/requestUserInput"
        ? "Input needed" : r.method == "item/fileChange/requestApproval" ? "File change approval" : r.method
        == "item/commandExecution/requestApproval" ? "Command approval" : "Additional request") + (structured ? "" : "\n" + r.detail))
      ));
      if (structured && r.detail != "") {
        requestRows.push(new KeyedView("request-detail-toggle", quietButton(detailExpanded ? "Hide request details" : "Request details", function() {
          expandedRequestDetails.set(r.id, !detailExpanded); invalidate();
        }, "request-detail-toggle-" + r.id, touch: touch)));
        if (detailExpanded) requestRows.push(new KeyedView("request-details", paragraph(r.detail)));
      }
      if (!r.reviewable) requestRows.push(new KeyedView(
        "full-" + r.id,
        paragraph("Full request exceeds this view. Review it in another compatible client.")
      ));
      if (r.method == "item/tool/requestUserInput") {
        var questions = r.questions;
        if (questions != null && questions.length > 0 && r.reviewable) {
          var form = questionForms.get(r.id);
          if (form == null) form = new SessionQuestionForm(r.id, questions, control && connectionReady, invalidate,
            function(json) {
              var current = getClient();
              if (current == null || !current.canControlAgents() || current.agentBusy()) return;
              var currentView = current.agentView(id), active = false;
              if (currentView != null && currentView.connectionState != "disconnected" && currentView.connectionState != "reconnecting")
                for (pending in currentView.requests) if (pending.id == r.id && pending.reviewable && pending.questions != null) active = true;
              if (active) current.agentAction(id, "answer-questions", json, r.id);
            }, view.record.provider, touch);
          else form.update(questions, control && connectionReady);
          retainedQuestions.set(r.id, form);
          requestRows.push(new KeyedView("question-form", form));
          if (r.inputKind != null || view.record.provider == "claude") {
            var cancelStyle:Null<LayoutStyle> = null;
            if (touch) { var s = new LayoutStyle(); s.height = LayoutAxis.fixed(44); cancelStyle = s; }
            var cancel = new Button("Cancel", cancelStyle, function() client.agentAction(id, "decline", "", r.id), null, control);
            requestRows.push(new KeyedView("cancel-" + r.id, cancel));
          }
        } else {
        var choices = r.inputKind == "select" && r.options != null && r.options.length > 0;
        if (choices) {
          var options:Array<String> = cast r.options;
          for (index in 0...options.length) {
            var option = options[index];
            var optionStyle = new LayoutStyle(); optionStyle.width = LayoutAxis.grow(); optionStyle.height = LayoutAxis.fixed(touch ? 44 : 36);
            optionStyle.padding = new Insets(10, 0, 10, 0);
            var choice = new Button(option, optionStyle, function() client.agentAction(id, "answer", option, r.id), "agent-choice-" + r.id + "-" + index,
              control && r.reviewable, null, null, null, null, null, null, null,
              new MiddleEllipsisText("choice-label", option, false, TextStyleOverride.text(14)), null, null, "Choose " + option);
            requestRows.push(new KeyedView("choice-" + index, choice));
          }
        } else {
        if (textContext.length > 0 || imageDrafts.length > 0) requestRows.push(new KeyedView("answer-context-note-" + r.id,
          paragraph("Answer uses prompt text only; attachments stay in the composer.")));
        var answerStyle:Null<LayoutStyle> = null;
        if (touch) { var s = new LayoutStyle(); s.height = LayoutAxis.fixed(44); answerStyle = s; }
        var answer = new Button(
          r.inputKind != null ? "Answer using prompt" : "Answer using prompt (id=value per line)",
          answerStyle,
          function() {
            var submitted = prompt, revision = promptRevision;
            client.agentAction(id, "answer", submitted, r.id, null, null, function() {
              if (promptRevision == revision && prompt == submitted) { prompt = ""; promptRevision++; }
              frame();
            });
          },
          "codex-answer-" + r.id,
          control && r.reviewable
        );
        requestRows.push(new KeyedView(
          "answer-" + r.id,
          answer
        ));
        }
        if (r.inputKind != null || view.record.provider == "claude") {
          var cancelStyle:Null<LayoutStyle> = null;
          if (touch) { var s = new LayoutStyle(); s.height = LayoutAxis.fixed(44); cancelStyle = s; }
          var cancel = new Button("Cancel", cancelStyle, function() client.agentAction(id, "decline", "", r.id), null, control);
          requestRows.push(new KeyedView("cancel-" + r.id, cancel));
        }
        }
      } else if (r.method == "item/commandExecution/requestApproval" || r.method == "item/fileChange/requestApproval") {
        var reqBtnStyle:Null<LayoutStyle> = null;
        if (touch) { var s = new LayoutStyle(); s.height = LayoutAxis.fixed(44); reqBtnStyle = s; }
        var approve = new Button(
          r.inputKind == "confirm" ? "Confirm" : "Approve once",
          reqBtnStyle,
          function() client.agentAction(id, "approve", "", r.id),
          "codex-approve-" + r.id,
          control && r.reviewable
        );
        var decline = new Button(
          r.inputKind == "confirm" ? "Cancel" : "Decline",
          reqBtnStyle,
          function() client.agentAction(id, "decline", "", r.id),
          "codex-decline-" + r.id,
          control
        );
        requestRows.push(new KeyedView(
          "approval-" + r.id,
          new Row(
            "codex-approval-" + r.id,
            [
              new KeyedView("approve", approve),
              new KeyedView("decline", decline)
            ]
          )
        ));
      } else requestRows.push(new KeyedView(
        "unsupported-" + r.id,
        paragraph("Answer this request in another compatible Codex client.")
      ));
      var requestStyle = new LayoutStyle();
      requestStyle.width = LayoutAxis.grow(0, 880);
      requestStyle.padding = new Insets(16, 14, 16, 14);
      requestStyle.childGap = 10;
      requestStyle.background = tokens.surfaceRaised;
      requestStyle.radiusTopLeft = requestStyle.radiusTopRight = requestStyle.radiusBottomLeft = requestStyle.radiusBottomRight = 10;
      var requestCard:View = new Column("agent-request-" + r.id, requestRows, requestStyle);
      if (requestCards.length == 0) requestCard = new RequestAnchor(requestCard, function(node) requestAnchor = node);
      requestCards.push(new KeyedView("request-card-" + r.id, requestCard));
    }
    questionForms = retainedQuestions;
    expandedRequestDetails = retainedRequestDetails;
    if (view.requestsOmitted != null && view.requestsOmitted > 0)
      requestCards.push(new KeyedView("requests-omitted", paragraph(view.requestsOmitted + " additional requests waiting. Resolve a displayed request to continue.")));
    return requestCards;
  }

  /** The transcript's messages (and the content they keep loaded, expanded or copied), appended to `activity`. */
  function appendTranscript(context:BuildContext, client:WorkspaceAgentClient, view:AgentView, tokens:ThemeTokens, activity:Array<KeyedView>, touch:Bool = false):Void {
    var id = view.record.id;
    var items = view.items;
    historyNodes.clear();
    if (items == null) {
      clearTranscriptCache();
      var anchorOffset = historyAnchorOffset;
      historyAnchorOffset = null;
      // Set while building, so this build's layout places the transcript there.
      if (anchorOffset != null && historyAnchor != null) transcriptScroll.jumpTo(transcriptScroll.offsetX, anchorOffset);
      activity.push(new KeyedView(
        "legacy",
        paragraph(view.activity == "" ? "No activity yet" : view.activity)
      ));
    } else {
      var list:Array<workspace.service.WorkspaceAgentProtocol.AgentActivityItem> = cast items;
      syncTranscriptItems(list);
      if (historyAnchor != null && transcriptSeenGen.get(historyAnchor.key) != transcriptGen) historyAnchor = null;
      var anchorOffset = historyAnchorOffset;
      historyAnchorOffset = null;
      // Set while building, so this build's layout places the transcript there.
      if (anchorOffset != null && historyAnchor != null) transcriptScroll.jumpTo(transcriptScroll.offsetX, anchorOffset);
      if (list.length == 0) {
        var emptyStyle = new LayoutStyle();
        emptyStyle.width = LayoutAxis.grow();
        emptyStyle.padding = new Insets(20, 28, 20, 28);
        emptyStyle.childGap = 8;
        emptyStyle.background = tokens.surfaceRaised;
        emptyStyle.radiusTopLeft = emptyStyle.radiusTopRight = emptyStyle.radiusBottomLeft = emptyStyle.radiusBottomRight = 12;
        activity.push(new KeyedView("empty", new Column("codex-empty", [
          new KeyedView("title", new Text("Start a conversation", null, tokens.textPrimary, TextStyleOverride.text(18))),
          new KeyedView("description", new Text("Ask " + providerName(view.record.provider) + " a question or describe a task in this workspace.", null, tokens.textSecondary))
        ], emptyStyle)));
      }
      if (view.supportsMessageContent == true && contentLoading == null) {
        var latestIndex = list.length - 1;
        while (latestIndex >= 0) {
          var candidate = list[latestIndex];
          if ((candidate.kind == "agentMessage" || candidate.kind == "plan") && candidate.state == "completed") break;
          latestIndex--;
        }
        if (latestIndex >= 0) {
          var latest = list[latestIndex];
          if (latest.truncated && latest.contentToken != null) {
            var latestKey = lastTranscriptKeys[latestIndex];
            reconcileItemContentState(latestKey, latest);
            if (!loadedContent.exists(latestKey) && !contentErrors.exists(latestKey)) loadContent(client, id, latest, latestKey);
          }
        }
      }
      for (itemIndex in 0...list.length) {
        var item = list[itemIndex];
        var key = lastTranscriptKeys[itemIndex];
        var full = reconcileItemContentState(key, item);
        var displayText = full != null ? full.text : item.text;
        var copiedText = copiedMessages.get(key);
        if (copiedText != null && copiedText != displayText) {
          copiedMessages.remove(key);
          copiedText = null;
        }
        var reasoning = item.kind == "reasoning";
        var command = item.kind == "commandExecution";
        if (reasoning && item.state == "completed" && StringTools.trim(item.text + item.detail) == "" && !item.truncated) continue;
        var tool = item.kind != "agentMessage" && item.kind != "userMessage";
        var detail = item.detail;
        var message:Array<KeyedView> = [];
        if (command) {
          var summary = ~/\s+/g.replace(StringTools.trim(item.text), " ");
          var commandStyle = new LayoutStyle();
          commandStyle.width = LayoutAxis.grow();
          commandStyle.childGap = 8;
          commandStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
          var toggle=quietButton("",function() toggleExpanded(key),"command-toggle-"+key,null,
            expanded.get(key)==true ? IconName.ChevronDown : IconName.ChevronRight,16,expanded.get(key)==true ? "Hide details" : "Show details",
            null,null,null,LayoutAxis.fixed(touch ? 44 : 30), touch: touch);
          var status=commandStatus(item.state);
          message.push(new KeyedView("command-" + key, new Row("codex-command-" + key, [
            new KeyedView("summary", new MiddleEllipsisText("summary",
              item.title + (summary == "" ? "" : " · " + summary), false)),
            new KeyedView("status",new Text(status,null,item.state=="failed" ? tokens.danger : tokens.textSecondary,TextStyleOverride.text(12))),
            new KeyedView("toggle",toggle)
          ], commandStyle)));
        } else if (reasoning) message.push(new KeyedView("reasoning-" + key,
          quietButton((expanded.get(key) == true ? "Hide reasoning" : "Show reasoning") + (item.state == "completed" ? "" : " · " + item.state), function() {
            toggleExpanded(key);
          }, touch: touch)));
        else {
          var roleStyle = new LayoutStyle();
          roleStyle.width = LayoutAxis.grow();
          roleStyle.childGap = 8;
          var labelStyle = new LayoutStyle();
          labelStyle.width = LayoutAxis.grow();
          var role = item.kind == "userMessage" ? (item.title != null && item.title != "" ? item.title : "You")
            : item.kind == "agentMessage" ? providerName(view.record.provider)
            : item.title + " · " + item.state;
          var roleChildren:Array<KeyedView> = [new KeyedView("label", new Text(role, labelStyle,
            item.kind == "agentMessage" ? tokens.accent : tokens.textSecondary, TextStyleOverride.text(12)))];
          if ((!tool || item.kind == "plan") && displayText != "") {
            var copyText = displayText;
            var copied = copiedText == copyText;
            var copy = quietButton("", function() { context.clipboard.writeText(copyText); copiedMessages.set(key, copyText); invalidate(); }, "agent-copy-" + key,
              null, copied ? IconName.Check : IconName.Copy, 16,
              copied ? "Copied" : item.truncated && (full == null || full.partial) ? "Copy preview" : item.kind == "plan" ? "Copy plan" : "Copy message",
              touch: touch);
            roleChildren.push(new KeyedView("copy", copy));
          }
          message.push(new KeyedView("title-" + key, new Row("codex-message-heading-" + key, roleChildren, roleStyle)));
        }
        if (item.kind == "fileChange" && item.files != null && item.files.length > 0) {
          message.push(new KeyedView("files-" + key, new SessionChangeSummaryView(item.files, detail, openLink)));
        } else if (displayText != "" && ((!reasoning && !command) || expanded.get(key) == true)) {
          if (item.kind == "agentMessage" || item.kind == "plan") {
            var rendered = markdown.get(key);
            if (rendered == null) { rendered = new CodexMarkdownView(displayText, editorPalette, syntaxes, openLink,
              workspaceActions == null ? null : workspaceActions.resolveImage, invalidate,
              workspaceActions == null ? null : workspaceActions.previewArtifact,
              workspaceActions == null ? null : workspaceActions.loadImage, touch); markdown.set(key, rendered); }
            rendered.update(displayText);
            message.push(new KeyedView("text-" + key, rendered));
          } else message.push(new KeyedView("text-" + key, paragraph(item.text)));
        }
        if (item.kind == "userMessage" && item.images != null) for (index in 0...item.images.length) {
          var image=item.images[index], imageId=image.id, turn=item.turn, itemId=item.id;
          var imageKey="sent-image-"+key+"-"+index;
          var opener=workspaceActions == null ? null : workspaceActions.openMessageImage;
          if(imageId==null) message.push(new KeyedView(imageKey,new Text("Sent image is unavailable",null,tokens.textSecondary)));
          else {
           var retainedId:String=cast imageId;
           message.push(new KeyedView(imageKey,new SessionMessageImageView(imageKey,retainedId,
             function(done) client.loadAgentImage(id,turn,itemId,retainedId,done),
             opener == null ? null : function(bytes) opener(turn,itemId,retainedId,bytes),invalidate)));
          }
        }
        if (item.kind == "imageView" || item.kind == "imageGeneration") {
          var destination=workspace.client.SessionImageActivity.target(root,view.record.cwd,item.imagePath);
          if (destination == null) message.push(new KeyedView("native-image-unavailable-" + key,
            new Text(item.imagePath == null && item.state == "inProgress" ? "Image is not available yet"
              : "Image preview is unavailable in this workspace",null,tokens.textSecondary)));
          else {
            var resolve=workspaceActions == null ? null : workspaceActions.resolveImage;
            var load=workspaceActions == null ? null : workspaceActions.loadImage;
            message.push(new KeyedView("native-image-" + key,new SessionImageView("native-image-" + key,
              item.kind == "imageView" ? "Viewed image" : "Generated image",destination,resolve,openLink,invalidate,load)));
          }
        }
        if (detail != "" && reasoning && expanded.get(key) == true) message.push(new KeyedView("detail-" + key, paragraph(detail)));
        if (detail != "" && command && expanded.get(key) == true) message.push(new KeyedView("detail-" + key,
          new SessionToolOutputView("tool-output-" + key,detail,item.truncated,null,touch)));
        if ((detail != "" || (item.kind == "fileChange" && item.files != null && item.files.length > 0)) && !reasoning && !command) {
          message.push(new KeyedView("toggle-" + key,
            quietButton(expanded.get(key) == true ? "Hide details" : "Show details", function() {
            toggleExpanded(key);
          }, touch: touch)));
          if (expanded.get(key) == true) {
            if (item.kind == "fileChange") {
              var rendered = diffs.get(key);
              if (rendered == null) { rendered = new SessionDiffView(detail, openLink, item.files, null, touch); diffs.set(key, rendered); }
              rendered.update(detail, item.files);
              message.push(new KeyedView("detail-" + key, rendered));
            } else message.push(new KeyedView("detail-" + key, new SessionToolOutputView("tool-output-" + key,detail,item.truncated,null,touch)));
          }
        }
        if (item.truncated && (!command || expanded.get(key) == true)) {
          if ((item.kind == "agentMessage" || item.kind == "plan") && full != null && !full.partial) {}
          else if ((item.kind == "agentMessage" || item.kind == "plan") && full != null && full.partial)
            message.push(new KeyedView("truncated-" + key, paragraph("Response exceeds the 256 KiB display limit; showing its beginning.")));
          else {
            var contentError = contentErrors.get(key);
            message.push(new KeyedView("truncated-" + key, paragraph(contentError != null ? contentError : "This item is truncated in the current view.")));
            if ((item.kind == "agentMessage" || item.kind == "plan") && item.state == "completed" && view.supportsMessageContent == true && item.contentToken != null) {
              var contentLabel = item.kind == "plan" ? "plan" : "response";
              var load = quietButton(contentLoading == key ? "Loading " + contentLabel + "…" : contentError != null ? "Retry full " + contentLabel : "Load full " + contentLabel, function() { loadContent(client,id,item,key); invalidate(); },
                null, contentLoading == null, touch: touch);
              message.push(new KeyedView("load-content-" + key,load));
            }
          }
        }
        var messageStyle = new LayoutStyle();
        messageStyle.width = LayoutAxis.grow(0, 880);
        messageStyle.padding = tool ? new Insets(8, 3, 8, 3) : new Insets(16, 12, 16, 12);
        messageStyle.childGap = tool ? 4 : 8;
        messageStyle.background = item.kind == "userMessage" ? tokens.surfaceRaised : tokens.surface;
        messageStyle.radiusTopLeft = messageStyle.radiusTopRight = messageStyle.radiusBottomLeft = messageStyle.radiusBottomRight = 6;
        var anchored:Null<RootModifier> = null;
        if (historyAnchor != null && historyAnchor.key == key) {
          var restore = new RootModifier();
          var built:Null<ViewRoot> = null;
          restore.onRoot(function(root) built = root);
          restore.onResolved(function(_) {
            var anchor = historyAnchor, node = built, transcript = transcriptViewport;
            if (anchor == null || node == null || transcript == null || transcript.resolved == null) return;
            var delta = node.globalBounds().y - transcript.globalBounds().y - anchor.y;
            var target = Math.max(0.0, Math.min(transcriptScroll.maxScrollY, transcriptScroll.offsetY + delta));
            if (Math.abs(target - transcriptScroll.offsetY) <= 0.5) { historyAnchor = null; historyAnchorOffset = null; return; }
            // A geometry callback changes no layout (haxeon 0a8e039a9), and a layout it asks for is not kept: the offset
            // is set while the session scope builds again, which this rebuild does before the frame is published (as
            // ListView keeps its anchor), and this callback measures the new layout then.
            historyAnchorOffset = target;
            invalidate();
          });
          anchored = restore;
        }
        activity.push(new KeyedView("message-" + key, new RequestAnchor(new Column("codex-message-" + key, message, messageStyle),
          function(node) historyNodes.set(key, node), anchored)));
      }
    }
  }

  /** The composer's model and reasoning-effort choosers (and Pi's command refresh). */
  function buildModelControls(client:WorkspaceAgentClient, view:AgentView, tokens:ThemeTokens, control:Bool, working:Bool, canSend:Bool,
      effortModel:Null<AgentModel>, touch:Bool = false):Array<KeyedView> {
    var id = view.record.id;
    var settingThread = view.record.thread;
    var settingValid = function() {
      var current = getClient();
      if (current == null || current != client || !current.canControlAgents() || current.agentBusy()) return false;
      var currentCatalog = current.agents();
      if (currentCatalog == null || currentCatalog.root != root) return false;
      var latest = current.agentView(id);
      return latest != null && latest.record.thread == settingThread && latest.record.state != "working";
    };
    var modelControls:Array<KeyedView> = [];
    var moreModels:Null<Button> = null;
    if (view.models == null) {
      if ((selectedModel != "" || selectedEffort != "") && !modelCatalogRequested && !client.agentBusy()) {
        modelCatalogRequested = true;
        client.agentAction(id, "models", "", null);
      }
      var load = new Button("Choose model…", touchButtonStyle(touch), function() {
        modelCatalogRequested = true;
        client.agentAction(id, "models", "", null);
      }, "codex-models", control && !working);
      modelControls.push(new KeyedView("load", load));
    } else {
      var currentModel = findModel(view.models, view.currentModel);
      var currentModelLabel = currentModel != null ? currentModel.name : view.currentModel == null || view.currentModel == "" ? "Current model" : view.currentModel;
      var chosenModel = findModel(view.models, selectedModel);
      var modelLabel = chosenModel != null ? chosenModel.name : selectedModel != "" ? selectedModel : currentModelLabel;
      var chooser = quietButton(modelLabel + " ▾", function() {}, "codex-model", control && !working, null, null, "Conversation model",
        new SessionLineIcon("model", tokens.textSecondary), true, function(event) {
        var items:Array<MenuItem> = [];
        items.push(new MenuItem("current", currentModelLabel, function() {
          if (settingValid()) { client.agentAction(id, "model-settings", "", null, null, null); frame(); }
        }));
        for (model in view.models) {
          var choice = model;
          items.push(new MenuItem(choice.model, choice.name, function() {
            if (settingValid()) { client.agentAction(id, "model-settings", "", null, choice.model, null); frame(); }
          }));
        }
        showMenu(items, event, settingValid);
      }, width: touch ? LayoutAxis.fit(84) : LayoutAxis.fixed(145), height: touch ? LayoutAxis.fixed(44) : null, padding: new Insets(touch ? 8 : 4, 4, touch ? 8 : 4, 4), childGap: 4);
      modelControls.push(new KeyedView("chooser", new SettingMenuButton(chooser, modelLabel)));
      if (view.modelsNext != null)
        moreModels = new Button("More models", touchButtonStyle(touch), function() client.agentAction(id, "models", "", view.modelsNext), null, control && !working);
    }
    var defaultEffortLabel = selectedModel == "" && view.currentEffort != null
      ? "Keep current (" + view.currentEffort + ")" : "Model default";
    var availableEfforts:Array<String> = effortModel == null || effortModel.supportedEfforts == null
      ? [] : effortModel.supportedEfforts;
    var effortText = selectedEffort != "" ? effortLabel(selectedEffort)
      : (selectedModel == "" && view.currentEffort != null ? effortLabel(view.currentEffort) : "Model default");
    if (StringTools.endsWith(effortText, " effort")) effortText = effortText.substr(0, effortText.length - 7);
    var effortChooser = quietButton(effortText + " ▾", function() {}, "codex-effort", control && !working && effortModel != null && availableEfforts.length > 0,
      null, null, "Reasoning effort", new SessionLineIcon("reasoning", tokens.textSecondary), true, function(event) {
      var expectedModel = selectedModel;
      var expectedCurrentModel = view.currentModel;
      var effortValid = function() {
        if (!settingValid()) return false;
        var latest = client.agentView(id);
        return latest != null && (latest.record.preferredModel == null ? "" : latest.record.preferredModel) == expectedModel
          && (expectedModel != "" || latest.currentModel == expectedCurrentModel);
      };
      var items:Array<MenuItem> = [new MenuItem("model-default", defaultEffortLabel, function() {
        if (effortValid()) { client.agentAction(id, "model-settings", "", null, expectedModel == "" ? null : expectedModel, null); frame(); }
      })];
      for (effort in availableEfforts) {
        var choice = effort;
        items.push(new MenuItem("effort-" + choice, effortLabel(choice), function() {
          if (effortValid()) { client.agentAction(id, "model-settings", "", null, expectedModel == "" ? null : expectedModel, choice); frame(); }
        }));
      }
      showMenu(items, event, effortValid);
    }, width: touch ? LayoutAxis.fit(76) : LayoutAxis.fixed(90), height: touch ? LayoutAxis.fixed(44) : null, padding: new Insets(touch ? 8 : 4, 4, touch ? 8 : 4, 4), childGap: 4);
    modelControls.push(new KeyedView("effort", new SettingMenuButton(effortChooser, effortText)));
    if (moreModels != null) modelControls.push(new KeyedView("more", moreModels));
    if (view.record.provider == "pi") {
      var refresh = new Button(view.commandsLoading == true ? "Loading commands…" : "Refresh commands", touchButtonStyle(touch),
        function() client.agentAction(id,"commands","",null),"agent-refresh-commands",canSend && view.commandsLoading != true);
      modelControls.push(new KeyedView("commands",refresh));
    }
    return modelControls;
  }

  /** The composer's attachments: image and workspace-text actions to `actions`, drafts, progress and errors to `rows`. */
  function buildComposerContext(client:WorkspaceAgentClient, view:AgentView, tokens:ThemeTokens, control:Bool, connectionReady:Bool,
      imagesSupported:Bool, imageThread:String, contextRows:Array<KeyedView>, contextActions:Array<KeyedView>, touch:Bool = false):Void {
    var id = view.record.id;
    var actions = workspaceActions;
    var canImage = actions != null && actions.chooseImage != null && view.supportsImageUpload == true;
    var canReadContext = actions != null && actions.readContext != null;
    var triggerImage = function() {
      if (actions == null || actions.chooseImage == null || view.supportsImageUpload != true) return;
      var chooseImage:((Null<String>, Null<haxe.io.Bytes>, Null<String>)->Void)->Void = cast actions.chooseImage;
      if (imageUploading) {
        imageGeneration++; imageUploading = false;
        if (pendingPasteCancel != null) { var cancel = pendingPasteCancel; pendingPasteCancel = null; cancel(); }
        invalidate(); return;
      }
      var generation = ++imageGeneration;
      imageUploading = true; imageError = null; invalidate();
      chooseImage(function(name, bytes, error) {
        if (generation != imageGeneration) return;
        if (!imageSessionCurrent(client,id,imageThread)) {imageUploading=false;imageError="Session changed while choosing an image";invalidate();return;}
        if (error != null || bytes == null || name == null) {
          imageUploading = false; imageError = error; invalidate(); return;
        }
        uploadImage(client,id,imageThread,name,bytes,generation);
      });
    };
    var triggerTextContext = function() {
      addingContext = !addingContext; contextGeneration++; contextLoading = false; contextError = null; invalidate();
    };
    if (touch && (canImage || canReadContext)) {
      var attachEnabled = control && connectionReady && (canReadContext || imageUploading || imageDrafts.length < 2);
      var attachButton = quietButton("+ Attach", function() {
        if (canImage && !canReadContext) triggerImage();
        else if (canReadContext && !canImage) triggerTextContext();
      }, "agent-attach", attachEnabled, null, null, "Attach", null, false,
        canImage && canReadContext ? function(event) {
          var menuItems:Array<MenuItem> = [
            new MenuItem("attach-image", imageUploading ? "Cancel image upload" : "Add image", triggerImage, imageUploading || imageDrafts.length < 2),
            new MenuItem("attach-text", addingContext ? "Cancel adding text" : "Add workspace text", triggerTextContext, true)
          ];
          var attachValid = function() {
            var currentClient = getClient();
            if (currentClient == null || currentClient != client || !currentClient.canControlAgents() || currentClient.agentBusy())
              return false;
            var currentCatalog = currentClient.agents();
            if (currentCatalog == null || currentCatalog.root != root) return false;
            var latest = currentClient.agentView(id);
            if (latest == null || latest.record.thread != imageThread) return false;
            var latestConn = latest.connectionState == null
              ? (latest.record.state == "reconnecting" ? "reconnecting"
                : latest.record.state == "disconnected" || latest.record.state == "reconnect-failed" || latest.record.state == "creating" || latest.record.state == "uncertain"
                  ? "disconnected" : "connected")
              : latest.connectionState;
            return latestConn == "connected";
          };
          showMenu(menuItems, event, attachValid);
        } : null,
        width: LayoutAxis.fit(76), height: LayoutAxis.fixed(44), padding: new Insets(10, 4, 10, 4));
      contextActions.push(new KeyedView("attach", attachButton));
    } else if (canImage) {
      var imageAction = quietButton("", triggerImage, "agent-add-image", control && connectionReady && (imageUploading || imageDrafts.length < 2),
        imageUploading ? IconName.Close : null, 16,
        imageUploading ? "Cancel image upload" : imageError == null ? "Add image" : "Try image again",
        imageUploading ? null : new SessionLineIcon("attachment", tokens.textSecondary),
        width: LayoutAxis.fixed(34), height: LayoutAxis.fixed(34), padding: new Insets(9, 9, 9, 9));
      contextActions.push(new KeyedView("image-action", imageAction));
    }
    for (index in 0...imageDrafts.length) {
      var image = imageDrafts[index], imageIndex = index;
      var imageStyle = new LayoutStyle(); imageStyle.width = LayoutAxis.grow(); imageStyle.childGap = 8;
      imageStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
      var imageLabel = new MiddleEllipsisText("image-label-" + index, image.name + " · image attached", true,
        TextStyleOverride.text(12, null, tokens.textSecondary));
      var removeImage = quietButton("", function() {
        submittingImageIds.remove(image.id);
        imageDrafts.splice(imageIndex, 1); contextRevision++; client.removeAgentImage(id, image.id); frame();
      }, "agent-remove-image-" + index, null, IconName.Close, 14, "Remove image", width: LayoutAxis.fixed(touch ? 44 : 30), height: touch ? LayoutAxis.fixed(44) : null);
      contextRows.push(new KeyedView("image-" + image.key, new Row("agent-image-" + image.key, [
        new KeyedView("thumbnail", new SessionDraftThumbnail("draft-preview-" + image.key, image.name, image.bytes)),
        new KeyedView("name", imageLabel), new KeyedView("remove", removeImage)
      ], imageStyle)));
    }
    if (!imagesSupported) contextRows.push(new KeyedView("images-unavailable", new Text("Image input is unavailable; remove images or reconnect.", null, tokens.textSecondary)));
    if (imageUploading) contextRows.push(new KeyedView("image-progress", new Text("Adding image…", null, tokens.textSecondary)));
    if (imageError != null) contextRows.push(new KeyedView("image-error", new Text(imageError, null, tokens.danger)));
    if (actions != null && actions.readContext != null) {
      var readContext:(String, (Null<String>, Null<String>)->Void)->Void = cast actions.readContext;
      if (!touch) {
        var addContext = quietButton("", triggerTextContext, "agent-add-context", control && connectionReady, IconName.NewFile, 16, addingContext ? "Cancel adding text" : "Add workspace text",
          width: LayoutAxis.fixed(34), height: LayoutAxis.fixed(34), padding: new Insets(9, 9, 9, 9));
        contextActions.push(new KeyedView("add", addContext));
      }
      if (addingContext) {
        var pathStyle = new LayoutStyle(); pathStyle.width = LayoutAxis.grow(); pathStyle.height = LayoutAxis.fixed(touch ? 44 : 32);
        var pathField = new TextField("agent-context-path", contextPath, function(value) { contextPath = value; contextError = null; invalidate(); }, pathStyle,
          "Workspace text path", placeholder:"Path relative to session directory", enabled:!contextLoading);
        contextRows.push(new KeyedView("path", pathField));
        var load = quietButton(contextLoading ? "Reading…" : "Include text", function() {
          var path = StringTools.trim(contextPath);
          if (path == "" || ~/[\x00-\x1f\x7f]/.match(path)) { contextError = "Enter a valid workspace path."; invalidate(); return; }
          var generation = ++contextGeneration;
          contextLoading = true; contextError = null; invalidate();
          readContext(path, function(value, error) {
            if (generation != contextGeneration) return;
            contextLoading = false;
            if (error != null || value == null) contextError = error == null ? "Could not read workspace text" : error;
            else if (!validContextText(value))
              contextError = "Only UTF-8 text files can be included.";
            else if (textContext.length >= 2 || haxe.io.Bytes.ofString(value).length > 4096)
              contextError = "Add up to two text files of at most 4096 bytes each.";
            else {
              textContext.push({path:path, text:value}); contextRevision++; contextPath = ""; addingContext = false;
            }
            invalidate();
          });
        }, "agent-include-context", !contextLoading && StringTools.trim(contextPath) != "" && textContext.length < 2, touch: touch);
        contextRows.push(new KeyedView("load", load));
      }
    }
    for (index in 0...textContext.length) {
      var file = textContext[index], fileIndex = index;
      var fileStyle = new LayoutStyle(); fileStyle.width = LayoutAxis.grow(); fileStyle.childGap = 8;
      fileStyle.childAlignY = haxeon.ui.LayoutStyle.LayoutAlignmentY.Center;
      var pathLabel = new MiddleEllipsisText("context-file-label-" + index, file.path + " · included as text", true,
        TextStyleOverride.text(12, null, tokens.textSecondary));
      var removeText = quietButton("", function() {
        textContext.splice(fileIndex, 1); contextRevision++; invalidate();
      }, "agent-remove-context-" + index, null, IconName.Close, 14, "Remove", width: LayoutAxis.fixed(touch ? 44 : 30), height: touch ? LayoutAxis.fixed(44) : null);
      contextRows.push(new KeyedView("file-" + index, new Row("agent-context-file-" + index, [
        new KeyedView("path", pathLabel), new KeyedView("remove", removeText)
      ], fileStyle)));
    }
    if (contextError != null) contextRows.push(new KeyedView("error", new Text(contextError, null, tokens.danger)));
  }
}

/** The session scope's body: the panel's build, as one view object made once so the scope's body stays the same. */
@:access(ui.CodexSessionPanel)
private class SessionBody implements View {
  final panel:CodexSessionPanel;
  public function new(panel:CodexSessionPanel) this.panel = panel;
  public function build(context:BuildContext):ViewRoot return panel.buildSession(context);
}

/**
 * The whole session scrolls when header and composer do not fit. On a touch host (no automatic prompt focus) the keyboard
 * shrinks the viewport by a large step: the composer, the last row, is then scrolled into view instead of left below it.
 */
private class SessionScroll extends ScrollController {
  static inline final KEYBOARD_STEP:Float = 120;
  /**
   * Whether this is a touch host, set by the panel after construction: a subclass constructor stands for
   * ScrollController's, which does not let it keep a closure passed in.
   */
  public var touchHost:Void->Bool = function() return false;
  public function new() super();
  override function updateMetrics(viewportWidth:Float, viewportHeight:Float, contentWidth:Float, contentHeight:Float):Void {
    var shrank = hasMetrics && viewportHeight < this.viewportHeight - KEYBOARD_STEP && touchHost();
    super.updateMetrics(viewportWidth, viewportHeight, contentWidth, contentHeight);
    if (shrank) jumpTo(offsetX, maxScrollY);
  }
}

/** Show the session's full directory in a tooltip over the worktree menu button. */
private class SessionDirectoryTooltip implements View {
  final button:Button;
  final path:String;
  public function new(button:Button, path:String) { this.button = button; this.path = path; }
  public function build(context:BuildContext):ViewRoot {
    var tip = new TabTooltip("session-directory-tooltip", new SettingMenuButton(button, path), new Text(path),
      function() return new haxeon.ui.Rect(0, 0, context.viewportWidth, context.viewportHeight),
      config.Settings.DEFAULT_TOOLTIP_DELAY, haxeon.ui.widgets.overlays.Tooltip.TooltipPlacement.Above, fillAnchor: true);
    var width = new RootModifier();
    width.width = LayoutAxis.grow(124, 220);
    return context.build(tip, width);
  }
}

/** Expose the selected setting and menu affordance on the native button. */
private class SettingMenuButton implements View {
  final button:Button;
  final value:String;
  public function new(button:Button, value:String) { this.button = button; this.value = value; }
  public function build(context:BuildContext):ViewRoot {
    // The button's own description (Button: its accessible label, Activate, Selected when selected), with the value and
    // the popup it opens.
    var semantics = new haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Button,
      button.accessibilityLabel == null ? button.label : button.accessibilityLabel);
    semantics.actions = haxeon.ui.semantics.Semantics.AccessibilityAction.Activate;
    if (button.selected) semantics.states |= haxeon.ui.semantics.Semantics.AccessibilityState.Selected;
    semantics.value = value;
    semantics.states |= haxeon.ui.semantics.Semantics.AccessibilityState.HasPopup;
    var menu = new RootModifier();
    menu.semantics = semantics;
    return context.build(button, menu);
  }
}

/** Builds `child` with `modifier`, and hands its root to `capture` to read later (scroll targets). */
private class RequestAnchor implements View {
  final child:View;
  final capture:Null<ViewRoot->Void>;
  final modifier:Null<RootModifier>;
  public function new(child:View, capture:Null<ViewRoot->Void>, ?modifier:RootModifier) {
    this.child = child; this.capture = capture; this.modifier = modifier;
  }
  public function build(context:BuildContext):ViewRoot {
    var node = context.build(child, modifier);
    if (capture != null) capture(node);
    return node;
  }
}

/** History has its own scroll extent; its natural height must not push the composer out of the viewport. */
private class AgentTranscript implements View {
  final content:View;
  final style:LayoutStyle;
  final controller:ScrollController;
  /** Re-runs the session scope: the jump button and following depend on the scroll position. */
  final invalidate:Void->Void;
  final capture:ViewRoot->Void;
  final preserveAnchor:Bool;
  final forceFollow:Bool;
  final followed:Void->Void;
  /** Asks the next build to follow the bottom again, after the history grew past it. */
  final followAgain:Void->Void;
  public function new(content:View, style:LayoutStyle, controller:ScrollController, invalidate:Void->Void, capture:ViewRoot->Void, preserveAnchor:Bool, forceFollow:Bool, followed:Void->Void, followAgain:Void->Void) {this.content = content;this.style = style;this.controller = controller;this.invalidate = invalidate;this.capture = capture;this.preserveAnchor = preserveAnchor;this.forceFollow = forceFollow;this.followed = followed;this.followAgain = followAgain;}
  public function build(context:BuildContext):ViewRoot {
    // Follow new output only while the reader is already at the bottom.
    var follow = forceFollow || (!preserveAnchor && controller.maxScrollY - controller.offsetY <= 2);
    // Set while building, so this build's layout places the content there (the bottom the last layout measured).
    if (follow && controller.hasMetrics) controller.jumpTo(controller.offsetX, controller.maxScrollY);
    // The history's own root, read for its natural extent and followed once laid out.
    var history:Null<ViewRoot> = null;
    var measured = new RootModifier();
    measured.onRoot(function(root) history = root);
    measured.onResolved(function(_) {
      // A geometry callback changes no layout (haxeon 0a8e039a9), and a layout it asks for is not kept: when the history
      // grew past the bottom, the session scope builds again before the frame is published and follows it then.
      if (follow && controller.maxScrollY - controller.offsetY > 0.5) followAgain();
      else if (forceFollow) followed();
    });
    var scroll = new ScrollView("codex-activity",measured.modify(content),style, haxeon.ui.widgets.scroll.ScrollView.ScrollAxis.Vertical, controller,
      onScroll: function(_) invalidate(),
      contentExtentProvider: function(width,height) {
        var geometry = history == null ? null : history.resolved;
        return {width:width,height:geometry == null ? height : Math.max(geometry.height,geometry.contentBounds.y+geometry.contentBounds.height)};
      });
    var transcript = new RootModifier();
    transcript.on(UiEventKind.KeyDown, function(_) invalidate());
    transcript.on(UiEventKind.PointerUp, function(_) invalidate());
    var node = context.build(scroll, transcript);
    capture(node);
    return node;
  }
}
