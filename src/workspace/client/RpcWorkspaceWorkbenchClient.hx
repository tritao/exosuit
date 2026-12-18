package workspace.client;

import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcError;
import workspace.client.WorkspaceAgentCreation.AgentCreationStatus;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceAgentProtocol.AgentImageUploadResult;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.RpcCalls;
import workspace.transport.RpcFailures;

private typedef PendingModelList = {
  var cursor:Null<String>;
  var done:Null<WorkspaceAgentProtocol.AgentModelsPage>->Null<String>->Void;
  var connection:RpcConnection;
  var deadline:Float;
  var next:Float;
}

/** Typed terminal and agent RPC resources shared by local and remote transports. */
class RpcWorkspaceWorkbenchClient implements WorkspaceWorkbenchClient implements WorkspaceAgentClient {
  final endpoint:WorkspaceRpcEndpoint;
  final clock:Void -> Float;
  /** The name the ConnectTimeline files this client's events under; the folder when unset. */
  public var timelineName:Null<Void -> String> = null;
  /** The id of the workspace this client follows, or null when it follows a folder's service; keys delivery uncertainty. */
  public var workspaceIdentity:Null<Void -> Null<String>> = null;
  /** Whether the underlying endpoint runs over a remote/relay link (uses cellular-safe timeouts and slower active polling). */
  public var isRemote:Null<Void -> Bool> = null;
  var disposed:Bool = false;
  var observedConnection:Null<RpcConnection>;
  var observedGeneration:Null<String>;

  var catalog:Null<WorkspaceTerminalProtocol.TerminalCatalog>;
  var catalogError:Null<String>;
  var catalogActionError:Null<String>;
  var catalogRevision:Int = 0;
  var catalogPending:Bool = false;
  var catalogMutation:Bool = false;
  var catalogKey:String = "";
  /** A terminal list read is asked for; it starts once the one in flight ends. */
  var terminalsWanted:Bool = false;
  var observedTerminalCreation:Int = 0;

  var agentCatalog:Null<WorkspaceAgentProtocol.AgentCatalog>;
  var agentViews:Map<String, WorkspaceAgentProtocol.AgentView> = [];
  var agentHistoryWindows:Map<String,AgentHistoryWindow> = [];
  var agentTokens:Map<String, Int> = [];
  var agentReadPending:Map<String, Bool> = [];
  var agentReadCount:Int = 0;
  var agentsError:Null<String>;
  var agentActionError:Null<String>;
  var creationError:Null<String>;
  var agentsPending:Bool = false;
  var agentsRequestToken:Int = 0;
  /** A session list read is asked for; it starts once the one in flight ends. */
  var agentsWanted:Bool = false;
  /** The `catalogPushes` value the lists were last read for; NEVER_READ reads them on the next poll. */
  var observedCatalog:Int = NEVER_READ;
  static inline final NEVER_READ = -2;
  /** Sessions shown in a tab (`showAgents`): their views are kept current. */
  var shownAgents:Map<String, Bool> = [];
  var shownAgentCount:Int = 0;
  var activeReadAt:Float = 0;
  /** True once WorkspaceAgentProtocol.WATCH succeeded on the current connection (disables active-turn timer polling). */
  var agentWatchActive:Bool = false;
  /** The RpcConnection on which WorkspaceAgentProtocol.CHANGED notification handler is registered. */
  var agentWatchConnection:Null<RpcConnection> = null;
  /** Sorted comma-joined ids last sent to WATCH on this connection, or null before sending / after failure. */
  var agentWatchSent:Null<String> = null;
  /** Monotonic token cancelling stale WATCH replies across connection/selection changes. */
  var agentWatchToken:Int = 0;
  /** Shown sessions awaiting a follow-up read (deferred due to concurrency/in-flight read/mutation, or scheduled after a transient error). */
  var agentReadDirty:Map<String, Bool> = [];
  /** Per-session earliest retry timestamp (ms) after a transient ACTION("read") failure. */
  var agentReadRetryAfter:Map<String, Float> = [];
  /** Per-session consecutive transient ACTION("read") failure count. */
  var agentReadRetryCount:Map<String, Int> = [];
  /** Sessions whose last ACTION("read") failed with a non-transient error; suppresses legacy timer polling until state changes. */
  var agentReadPermanentError:Map<String, Bool> = [];
  static inline final AGENT_READ_RETRY_MS = 2000.0;
  static inline final AGENT_READ_MAX_RETRY_MS = 16000.0;
  static inline final AGENT_READ_MAX_RETRIES = 5;
  /** Fallback active-turn poll interval for legacy services without WATCH/CHANGED push support. */
  static inline final ACTIVE_READ_MS = 200;
  static inline final REMOTE_ACTIVE_READ_MS = 1200;
  static inline final REMOTE_RPC_TIMEOUT_MS = 15000;
  var agentMutation:Bool = false;
  /** Sessions whose last prompt, queue or steer may have reached the service without a reply, by deliveryKey. In memory only. */
  final uncertainAgentDeliveries:Map<String,String> = [];
  /** Uncertain sessions whose conversation was read again since the connection changed. */
  final deliveryReviewReady:Map<String,Bool> = [];
  var pendingDelivery:Null<String>;
  var pendingDeliveryAction:Null<String>;
  var agentMutationId:Null<String>;
  var agentSelection:Int = 0;
  var agentsRevision:Int = 0;
  var pendingDiscovery:Null<WorkspaceAgentProtocol.AgentDiscoveryQuery>;
  var discovery:Null<WorkspaceAgentProtocol.AgentDiscovery>;
  var discoveryToken:Int = 0;
  var discoveryNext:Float = 0;
  var discoveryDeadline:Float = 0;
  var creation:Null<WorkspaceAgentCreation>;
  var pendingModels:Null<PendingModelList>;

  public function new(endpoint:WorkspaceRpcEndpoint, clock:Void -> Float) {
    this.endpoint = endpoint;
    this.clock = clock;
  }

  var replacing = false;

  function rpc():Null < RpcConnection > return disposed ? null : endpoint.rpcConnection();
  /** Puts a request this client sends by itself (not for a user action) in the ConnectTimeline, so an idle window can be seen to send none. */
  function markRead(what:String):Void {
    var name = timelineName, path = root();
    ConnectTimeline.mark("rpc", name == null ? (path == null ? "" : path) : name(), what);
  }
  function root():Null < String > return endpoint.rootPath();
  function instance():String return endpoint.serviceGeneration();
  function has(capability:String):Bool return endpoint.hasCapability(capability);
  function remoteLink():Bool return isRemote != null && isRemote();
  function rpcTimeoutMs(localMs:Int, remoteMs:Int = REMOTE_RPC_TIMEOUT_MS):Int return remoteLink() ? remoteMs : localMs;

  /** The owner is about to drop this connection on purpose and attach another; the next change is not an error. */
  public function expectReplacement():Void replacing = observedConnection != null;

  public function poll():Void {
    var current = rpc();
    var generation = current == null ? null : instance();
    if (current != observedConnection || generation != observedGeneration) {
      if (pendingModels != null) {
        var cancelled = pendingModels;
        pendingModels = null;
        cancelled.done(null, "Workspace connection changed");
      }
      // A connection the user replaced (another workspace, another service) is not one that was lost: nothing to report.
      var lost = observedConnection != null && !replacing;
      replacing = false;
      // The connection went away while a send was waiting for its reply: the service may have applied it.
      if (pendingDelivery != null) {
        uncertainAgentDeliveries.set(pendingDelivery, pendingDeliveryAction == null ? "prompt" : pendingDeliveryAction);
        pendingDelivery = null; pendingDeliveryAction = null;
      }
      deliveryReviewReady.clear();
      observedConnection = current;
      observedGeneration = generation;
      catalogActionError = null;
      catalog = null;
      catalogPending = false;
      catalogMutation = false;
      terminalsWanted = false;
      catalogKey = "";
      observedTerminalCreation = 0;
      catalogRevision++;
      agentsPending = false;
      agentsRequestToken++;
      agentMutation = false;
      dropCreation();
      pendingDiscovery = null;
      discovery = null;
      discoveryToken++;
      agentViews.clear();
      agentHistoryWindows.clear();
      agentTokens.clear();
      agentReadPending.clear();
      agentReadDirty.clear();
      agentReadRetryAfter.clear();
      agentReadRetryCount.clear();
      agentReadPermanentError.clear();
      agentReadCount = 0;
      agentMutationId = null;
      agentCatalog = null;
      agentActionError = null;
      creationError = null;
      agentsWanted = false;
      agentWatchActive = false;
      agentWatchSent = null;
      agentWatchToken++;
      if (current == null || agentWatchConnection != current) agentWatchConnection = null;
      observedCatalog = NEVER_READ;
      agentsRevision++;
      if (lost) {
        catalogError = "Workspace connection changed; refresh terminal sessions";
        agentsError = "Workspace connection changed; reconcile agents before retrying";
      }
    }
    if (current != null && agentWatchConnection != current) {
      agentWatchConnection = current;
      var watchedConnection = current;
      current.onNotification(WorkspaceAgentProtocol.CHANGED, WorkspaceAgentProtocol.decodeChange, function(change) {
        onAgentViewChanged(watchedConnection, change);
      });
    }
    var terminalEvents = current == null ? null : endpoint.terminalEvents();
    if (terminalEvents != null && terminalEvents.catalogRevision != observedTerminalCreation) {
      // A read in flight may predate the creation: the wanted read follows it.
      observedTerminalCreation = terminalEvents.catalogRevision;
      refreshTerminals(true);
    }
    var pushed = catalogPushes;
    var seen = pushed == null ? -1 : pushed();
    if (current != null && seen != observedCatalog) {
      // A new connection, or the service pushed a catalog change: read the lists again. Nothing else does.
      observedCatalog = seen;
      activeReadAt = 0;
      refreshTerminals(false);
      refreshAgents();
    }
    continueTerminals();
    continueAgents();
    readActiveViews();
    continueDiscovery();
    continueAgentCreate();
    continueModels();
  }

  public function dispose():Void {
    if (disposed) return;
    disposed=true;
    if (pendingModels != null) {
      var cancelled = pendingModels;
      pendingModels = null;
      cancelled.done(null, "Workspace connection closed");
    }
    observedConnection = null;
    observedGeneration = null;
    pendingDiscovery = null;
    discovery = null;
    discoveryToken++;
    dropCreation();
    agentViews.clear();
    agentHistoryWindows.clear();
    agentTokens.clear();
    agentReadPending.clear();
    agentReadDirty.clear();
    agentReadRetryAfter.clear();
    agentReadRetryCount.clear();
    agentReadPermanentError.clear();
    agentReadCount = 0;
    agentMutationId = null;
    agentCatalog = null;
    agentWatchActive = false;
    agentWatchConnection = null;
    agentWatchSent = null;
    agentWatchToken++;
    catalog = null;
  }

  public function agentService():WorkspaceAgentClient return this;
  public function canReadAgents():Bool return rpc() != null && has(WorkspaceAgentProtocol.READ);
  public function canControlAgents():Bool return canReadAgents() && has(WorkspaceAgentProtocol.CONTROL);
  /** Workspace identity plus session id, so a reconnect or a new service for the same workspace keeps the flag. */
  function deliveryKey(id:String):String {
    var identity = workspaceIdentity == null ? null : workspaceIdentity();
    var scope = identity != null && identity.length > 0 ? "workspace:" + identity : "root:" + (root() == null ? "" : root());
    return scope.length + ":" + scope + id;
  }
  public function agentDeliveryUncertain(id:String):Bool return uncertainAgentDeliveries.exists(deliveryKey(id));
  public function agentDeliveryReviewReady(id:String):Bool return deliveryReviewReady.exists(deliveryKey(id));
  public function acknowledgeAgentDelivery(id:String):Bool {
    var key = deliveryKey(id);
    if (rpc() == null || !agentViews.exists(id) || !uncertainAgentDeliveries.exists(key) || !deliveryReviewReady.exists(key)) return false;
    uncertainAgentDeliveries.remove(key); deliveryReviewReady.remove(key); agentsRevision++; return true;
  }
  public function agentBusy():Bool return agentMutation;
  public function agentCreation():Null<AgentCreationStatus> return creation == null ? null : creation.status();
  public function agentRevision():Int return agentsRevision;
  public function agents():Null < WorkspaceAgentProtocol.AgentCatalog > return agentCatalog;
  public function agentError():Null < String > return creationError != null ? creationError : agentActionError == null ? agentsError : agentActionError;
  public function agentView(id:String):Null < WorkspaceAgentProtocol.AgentView > return agentViews.get(id);
  public function listModels(cursor:Null<String>, done:Null<WorkspaceAgentProtocol.AgentModelsPage>->Null<String>->Void):Void {
    var connection = rpc();
    if (connection == null || !canReadAgents()) {
      done(null, "Connect a workspace to load Codex models");
      return;
    }
    pendingModels = {cursor: cursor, done: done, connection: connection, deadline: clock() + 60000, next: 0};
    continueModels();
  }

  function continueModels():Void {
    var pending = pendingModels;
    if (pending == null || clock() < pending.next) return;
    if (clock() >= pending.deadline || rpc() != pending.connection) {
      pendingModels = null;
      pending.done(null, "Codex model catalog did not load");
      return;
    }
    pending.next = pending.deadline;
    RpcCalls.call(pending.connection, WorkspaceAgentProtocol.MODELS,
      {workspace: "workspace", instance: instance(), cursor: pending.cursor}, 20000,
      function(page) {
        if (pendingModels != pending) return;
        pendingModels = null;
        pending.done(page, null);
      }, function(error) {
        if (pendingModels != pending) return;
        if (error.code() == "provider_starting" && !error.mayHaveRun()) {
          pending.next = clock() + 500;
          return;
        }
        pendingModels = null;
        pending.done(null, RpcFailures.message(error));
      });
  }
  public function discoveredAgents():Null < WorkspaceAgentProtocol.AgentDiscovery > return discovery;

  /**
    The revision of the catalog watch on this client's connection (WorkspaceCatalogWatch.revision), set by the owner of
    the connection. The session and terminal lists are read when it moves (the service pushed a change), when the
    connection changes, and after this client's own actions; never on a timer. Unset, they are read once per connection.
  **/
  public var catalogPushes:Null<Void -> Int> = null;

  /** Reads the session list now, or as soon as the read in flight ends. */
  public function refreshAgents():Void {
    agentsWanted = true;
    continueAgents();
  }

  function continueAgents():Void {
    var connection = rpc();
    if (!agentsWanted || agentsPending || connection == null || !has(WorkspaceAgentProtocol.READ)) return;
    agentsWanted = false;
    agentsPending = true;
    var requestToken = ++agentsRequestToken;
    markRead("agents list");
    loadAgentPage(connection, requestToken, null, []);
  }

  /**
    The sessions shown in tabs now. Their views are read when first shown, when a list shows their record changed,
    and on push CHANGED hints (or every ACTIVE_READ_MS on legacy services without push); other sessions' views are not read.
  **/
  public function showAgents(ids:Array<String>):Void {
    if (ids.length == 0 && shownAgentCount == 0) return;
    if (ids.length == 1 && shownAgentCount == 1 && shownAgents.exists(ids[0])) return;
    var shown:Map<String, Bool> = [];
    var count = 0;
    var newlyShown:Null<Array<String>> = null;
    for (id in ids) {
      if (shown.exists(id)) continue;
      shown.set(id, true);
      count++;
      if (!shownAgents.exists(id) && listed(id)) {
        if (newlyShown == null) newlyShown = [];
        newlyShown.push(id);
      }
    }
    var changed = count != shownAgentCount || newlyShown != null;
    if (!changed) {
      for (id in shown.keys()) if (!shownAgents.exists(id)) { changed = true; break; }
    }
    if (!changed) return;
    shownAgents = shown;
    shownAgentCount = count;
    if (agentReadDirty.keys().hasNext()) {
      for (id in [for (k in agentReadDirty.keys()) k]) if (!shownAgents.exists(id)) agentReadDirty.remove(id);
    }
    if (agentReadRetryAfter.keys().hasNext()) {
      for (id in [for (k in agentReadRetryAfter.keys()) k]) if (!shownAgents.exists(id)) agentReadRetryAfter.remove(id);
    }
    if (agentReadRetryCount.keys().hasNext()) {
      for (id in [for (k in agentReadRetryCount.keys()) k]) if (!shownAgents.exists(id)) agentReadRetryCount.remove(id);
    }
    if (agentReadPermanentError.keys().hasNext()) {
      for (id in [for (k in agentReadPermanentError.keys()) k]) if (!shownAgents.exists(id)) agentReadPermanentError.remove(id);
    }
    syncAgentWatch();
    if (newlyShown != null) for (id in newlyShown) {
      agentReadRetryAfter.remove(id);
      agentReadRetryCount.remove(id);
      agentReadPermanentError.remove(id);
      agentAction(id, "read", "", null);
    }
  }

  /** True when push-based agent view updates are active on the current connection. */
  public function agentPushActive():Bool return agentWatchActive;

  function syncAgentWatch():Void {
    var connection = rpc();
    var catalog = agentCatalog;
    if (disposed || connection == null || !canReadAgents() || catalog == null || catalog.notifications != true) return;
    if (shownAgentCount == 0 && (agentWatchSent == null || agentWatchSent == "")) return;
    var ids:Array<String> = [for (id in shownAgents.keys()) if (id != null && id.length > 0 && id.length <= 128) id];
    ids.sort(Reflect.compare);
    if (ids.length > 32) ids.truncate(32);
    if (ids.length == 0 && (agentWatchSent == null || agentWatchSent == "")) return;
    var key = ids.join(",");
    if (key == agentWatchSent) return;
    agentWatchSent = key;
    var token = ++agentWatchToken;
    var generation = instance();
    var watchingAny = ids.length > 0;
    RpcCalls.call(connection, WorkspaceAgentProtocol.WATCH,
      {workspace: "workspace", instance: generation, ids: ids}, rpcTimeoutMs(3000),
      function(result) {
        if (disposed || rpc() != connection || instance() != generation || token != agentWatchToken) return;
        if (!watchingAny) {
          agentWatchActive = false;
        } else if (result != null && result.watching) {
          agentWatchActive = true;
        } else {
          agentWatchActive = false;
          agentWatchSent = null;
        }
      },
      function(_) {
        if (disposed || rpc() != connection || instance() != generation || token != agentWatchToken) return;
        agentWatchActive = false;
        agentWatchSent = null;
      });
  }

  function onAgentViewChanged(connection:RpcConnection, change:WorkspaceAgentProtocol.AgentViewChange):Void {
    if (disposed || rpc() != connection || change == null || change.instance != instance()) return;
    var id = change.id;
    if (id == null || !shownAgents.exists(id)) return;
    agentReadRetryAfter.remove(id);
    agentReadRetryCount.remove(id);
    agentReadPermanentError.remove(id);
    if (agentReadPending.exists(id) || (agentMutation && agentMutationId == id) || agentReadCount >= 4) {
      agentReadDirty.set(id, true);
      return;
    }
    agentReadDirty.remove(id);
    agentAction(id, "read", "", null);
  }

  static function isTransientAgentReadError(error:RpcError):Bool {
    return switch (error.code()) {
      case "disconnected", "timeout", "busy", "unavailable", "provider_starting", "temporary_error": true;
      default: false;
    };
  }

  function drainDirtyAgentReads(preferredId:String, ?skipId:String):Void {
    if (disposed || rpc() == null || !canReadAgents() || !agentReadDirty.keys().hasNext()) return;
    var now = clock();
    if (preferredId != "" && preferredId != skipId && agentReadDirty.exists(preferredId) && shownAgents.exists(preferredId)) {
      var retryAfter = agentReadRetryAfter.get(preferredId);
      if ((retryAfter == null || now >= retryAfter)
        && !agentReadPending.exists(preferredId) && !(agentMutation && agentMutationId == preferredId) && agentReadCount < 4) {
        agentReadDirty.remove(preferredId);
        agentReadRetryAfter.remove(preferredId);
        agentAction(preferredId, "read", "", null);
      }
    }
    if (agentReadCount >= 4) return;
    for (id in [for (k in agentReadDirty.keys()) k]) {
      if (agentReadCount >= 4) break;
      if (id == skipId) continue;
      if (!shownAgents.exists(id)) {
        agentReadDirty.remove(id);
        agentReadRetryAfter.remove(id);
        agentReadRetryCount.remove(id);
        agentReadPermanentError.remove(id);
        continue;
      }
      var retryAfter = agentReadRetryAfter.get(id);
      if (retryAfter != null && now < retryAfter) continue;
      if (!agentReadPending.exists(id) && !(agentMutation && agentMutationId == id)) {
        agentReadDirty.remove(id);
        agentReadRetryAfter.remove(id);
        agentAction(id, "read", "", null);
      }
    }
  }

  function listed(id:String):Bool {
    var catalog = agentCatalog;
    return catalog != null && Lambda.exists(catalog.records, function(record) return record.id == id);
  }

  /** After a list: reads the view of each shown session whose record changed, or that has no view (a reconnect clears them). */
  function readChangedViews(previous:Null<WorkspaceAgentProtocol.AgentCatalog>):Void {
    var catalog = agentCatalog;
    if (catalog == null) return;
    for (record in catalog.records) {
      if (!shownAgents.exists(record.id)) continue;
      var before = previous == null ? null : Lambda.find(previous.records, function(old) return old.id == record.id);
      if (agentViews.get(record.id) == null || before == null || !sameAgentRecord(before, record)) {
        agentReadRetryAfter.remove(record.id);
        agentReadRetryCount.remove(record.id);
        agentReadPermanentError.remove(record.id);
        agentAction(record.id, "read", "", null);
      }
    }
  }

  function readActiveViews():Void {
    if (shownAgentCount == 0) return;
    var now = clock();
    if (canReadAgents() && agentReadCount < 4 && agentReadDirty.keys().hasNext()) {
      var eligible = false;
      for (id in agentReadDirty.keys()) {
        if (agentReadPending.exists(id) || (agentMutation && agentMutationId == id)) continue;
        var retryAfter = agentReadRetryAfter.get(id);
        if (retryAfter == null || now >= retryAfter) {
          eligible = true;
          break;
        }
      }
      if (eligible) drainDirtyAgentReads("");
    }
    if (agentWatchActive) return;
    if (now < activeReadAt || !canReadAgents()) return;
    activeReadAt = now + (remoteLink() ? REMOTE_ACTIVE_READ_MS : ACTIVE_READ_MS);
    for (id in shownAgents.keys()) {
      if (agentReadCount >= 4) break;
      if (agentReadPending.exists(id) || (agentMutation && agentMutationId == id)
        || agentReadDirty.exists(id) || agentReadPermanentError.exists(id)) continue;
      var retryAfter = agentReadRetryAfter.get(id);
      if (retryAfter != null && now < retryAfter) continue;
      var view = agentViews.get(id);
      if (view != null) {
        var state = view.record.state;
        if (state == "working" || state == "creating" || state == "reconnecting") agentAction(id, "read", "", null);
      }
    }
  }

  function loadAgentPage(
    connection:RpcConnection,
    requestToken:Int,
    after:Null<String>,
    records:Array<WorkspaceAgentProtocol.AgentRecord>
  ):Void {
    RpcCalls.call(connection, WorkspaceAgentProtocol.LIST,
      {workspace: "workspace", instance: instance(), after: after}, rpcTimeoutMs(3000), function(value) {
      if (rpc() != connection || requestToken != agentsRequestToken) return;
      var workspaceRoot = root();
      if (workspaceRoot == null || value.root != workspaceRoot
        || value.instance != instance() || value.records.length > 6 || records.length + value.records.length > 32) {
        agentsPending = false;
        agentsError = "Invalid agent catalog";
        agentsRevision++;
        return;
      }
      var last = after;
      for (record in value.records) {
        if (record.workspaceRoot != workspaceRoot ||(last != null && Reflect.compare(record.id, last) <= 0)) {
          agentsPending = false;
          agentsError = "Invalid agent scope or page";
          agentsRevision++;
          return;
        }
        records.push(record);
        last = record.id;
      }
      if (value.next != null) {
        if (value.records.length == 0 || value.next != last) {
          agentsPending = false;
          agentsError = "Invalid agent cursor";
          agentsRevision++;
          return;
        }
        loadAgentPage(connection, requestToken, value.next, records);
        return;
      }
      agentsPending = false;
      value.records = records;
      // A list that holds nothing new must not redraw the window.
      var previous = agentCatalog;
      var changed = agentsError != null || previous == null
        || !sameAgentCatalog(previous, value);
      agentsError = null;
      agentCatalog = value;
      if (changed) agentsRevision++;
      syncAgentWatch();
      readChangedViews(previous);
    }, function(error) {
      if (rpc() == connection && requestToken == agentsRequestToken) {
        agentsPending = false;
        agentsError = RpcFailures.message(error);
        agentsRevision++;
      }
    }
    );
  }

  public function discoverAgents(group:String, cursor:Null<String>):Void {
    if (rpc() == null || !canControlAgents()) return;
    discoveryToken++;
    discovery = null;
    agentsError = null;
    agentsRevision++;
    pendingDiscovery = {workspace: "workspace", instance: instance(), group: group, cursor: cursor};
    discoveryDeadline = clock() + 60000;
    discoveryNext = 0;
    continueDiscovery();
  }

  function continueDiscovery():Void {
    var connection = rpc(), query = pendingDiscovery;
    if (connection == null || query == null || clock() < discoveryNext) return;
    if (clock() >= discoveryDeadline || query.instance != instance()) {
      pendingDiscovery = null;
      agentsError = "Codex thread discovery did not complete";
      agentsRevision++;
      return;
    }
    var token = discoveryToken;
    discoveryNext = discoveryDeadline;
    RpcCalls.call(connection, WorkspaceAgentProtocol.DISCOVER, query, 20000, function(value) {
      if (rpc() != connection || token != discoveryToken) return;
      pendingDiscovery = null;
      discovery = value;
      agentsError = null;
      agentsRevision++;
    }, function(error) {
      if (rpc() != connection || token != discoveryToken) return;
      if (error.code() == "provider_starting" && !error.mayHaveRun()) {
        discoveryNext = clock() + 500;
        return;
      }
      pendingDiscovery = null;
      agentsError = RpcFailures.message(error);
      agentsRevision++;
    }
    );
  }

  public function createAgent(group:String,thread:Null<String>,?created:AgentRecord->Void,?defaults:AgentSessionDefaults,?failed:String->Void):Void {
    var connection=rpc(),workspaceRoot=root();
    if(connection == null || workspaceRoot == null || !canControlAgents() || creation != null) {
      creationError=creation != null ? "A session is already being created. Wait for it to finish."
        : "Connect to a workspace with agent control permission before creating a session.";
      agentsRevision++;
      if(failed != null) failed(creationError);
      return;
    }
    agentsError=null;creationError=null;
    var providerName = switch (defaults == null ? null : defaults.provider) {
      case "claude": "Claude";
      case "pi": "Pi";
      case "antigravity": "Antigravity";
      case "opencode": "OpenCode";
      default: "Codex";
    };
    var query:AgentCreate={workspace:"workspace",instance:instance(),id:WorkspaceIds.create("agent"),group:group,
      name:providerName,
      provider:defaults == null ? null : defaults.provider,thread:thread,
      defaultModel:thread == null && defaults != null ? defaults.model : null,
      defaultEffort:thread == null && defaults != null ? defaults.effort : null,
      permissionProfile:thread == null && defaults != null ? defaults.permissionProfile : null,
      directory:defaults == null ? null : defaults.directory,
      parentRef:defaults == null ? null : defaults.parentRef};
    creation=new WorkspaceAgentCreation(query,connection,workspaceRoot,clock()+60000,created,failed);
    agentsRevision++;continueAgentCreate();
  }

  function failCreation(operation:WorkspaceAgentCreation,message:String):Void {
    if(creation != operation) return;
    creation=null;creationError=message;agentsRevision++;
    var report=operation.failed;
    if(report != null) report(message);
  }

  /** The connection that carried a session start is gone: the start is over, and the UI hears why. */
  function dropCreation():Void {
    var operation=creation;
    creation=null;
    var report=operation == null ? null : operation.failed;
    if(report != null) report("The connection to the workspace ended before the session started.");
  }

  function continueAgentCreate():Void {
    var operation=creation;
    if(operation == null) return;
    var connection=operation.connection,query=operation.query;
    if(rpc() != connection || query.instance != instance() || root() != operation.root) {
      failCreation(operation,"Workspace changed; reconcile sessions before retrying creation");return;
    }
    if(operation.inFlight || clock()<operation.next) return;
    if(clock()>=operation.deadline) {failCreation(operation,query.name+" session creation did not complete");return;}
    if(query.provider != null && query.provider != "codex") {
      if(agentCatalog == null) {operation.next=clock()+100;refreshAgents();return;}
      var supported=agentCatalog.providers;
      if(supported == null || !supported.contains(query.provider)) {
        failCreation(operation,"This workspace service does not support "+query.name+" sessions.");return;
      }
    }
    operation.inFlight=true;operation.phase="creating";agentsRevision++;
    RpcCalls.call(connection, WorkspaceAgentProtocol.CREATE,query,20000,function(record) {
      if(creation != operation || rpc() != connection || query.instance != instance() || root() != operation.root) return;
      var expected=query.provider == null ? "codex" : query.provider;
      var actual=record.provider == null ? "codex" : record.provider;
      if(record.workspaceRoot != operation.root || record.id != query.id || record.group != query.group || actual != expected) {
        failCreation(operation,"Invalid created agent resource; reconcile sessions before retrying");return;
      }
      creation=null;agentsError=null;creationError=null;
      // Fence catalog snapshots issued before this resource was reserved.
      agentsRequestToken++;agentsPending=false;
      if(agentCatalog != null) {
        agentCatalog.records=[for(r in agentCatalog.records) if(r.id != record.id) r];
        agentCatalog.records.push(record);
        agentCatalog.records.sort(function(a,b) return Reflect.compare(a.id,b.id));
      }
      agentsRevision++;
      // Open from the resource itself, never by looking it up in a mutable catalog.
      var completed=operation.completed;
      if(completed != null) completed(record);
      if(rpc() != connection || query.instance != instance()) return;
      agentAction(record.id,"read","",null);
      refreshAgents();
    },function(error) {
      if(creation != operation || rpc() != connection) return;
      operation.inFlight=false;
      if(error.code() == "provider_starting" && !error.mayHaveRun()) {
        operation.phase="starting-provider";operation.next=clock()+500;agentsRevision++;return;
      }
      failCreation(operation,RpcFailures.message(error));agentsWanted=true;
    });
  }

  public function deleteAgent(id:String, ?deleted:Void->Void):Void {
    var connection = rpc();
    if (connection == null || !canControlAgents() || agentMutation || id == null || id.length == 0 || id.length > 128) return;
    if (agentReadPending.exists(id)) {
      agentReadPending.remove(id);
      agentReadCount = Std.int(Math.max(0, agentReadCount - 1));
    }
    agentMutation = true;
    agentMutationId = id;
    var selected = ++agentSelection;
    agentTokens.set(id, selected);
    agentsError = null;
    agentActionError = null;
    RpcCalls.call(connection, WorkspaceAgentProtocol.ACTION, {
      workspace: "workspace",
      instance: instance(),
      id: id,
      action: "delete",
      text: "",
      request: null,
      model: null,
      effort: null
    }, 20000, function(value) {
      if (rpc() != connection || agentTokens.get(id) != selected) return;
      agentMutation = false;
      agentMutationId = null;
      if (value.record.id != id || value.record.workspaceRoot != root()) {
        agentActionError = "Invalid removed agent scope";
        agentsRevision++;
        drainDirtyAgentReads(id);
        return;
      }
      if (agentCatalog != null)
        agentCatalog.records = [for (record in agentCatalog.records) if (record.id != id) record];
      agentsRequestToken++;
      agentsPending = false;
      agentViews.remove(id);
      agentTokens.remove(id);
      agentReadDirty.remove(id);
      agentReadRetryAfter.remove(id);
      agentReadRetryCount.remove(id);
      agentReadPermanentError.remove(id);
      agentsRevision++;
      refreshAgents();
      if (deleted != null) deleted();
      drainDirtyAgentReads("");
    }, function(error) {
      if (rpc() != connection || agentTokens.get(id) != selected) return;
      if (error.code() == "unknown_agent") {
        agentMutation = false;
        agentMutationId = null;
        if (agentCatalog != null)
          agentCatalog.records = [for (record in agentCatalog.records) if (record.id != id) record];
        agentsRequestToken++;
        agentsPending = false;
        agentViews.remove(id);
        agentTokens.remove(id);
        agentReadDirty.remove(id);
        agentReadRetryAfter.remove(id);
        agentReadRetryCount.remove(id);
        agentReadPermanentError.remove(id);
        agentsRevision++;
        refreshAgents();
        if (deleted != null) deleted();
        drainDirtyAgentReads("");
        return;
      }
      agentMutation = false;
      agentMutationId = null;
      agentActionError = RpcFailures.message(error);
      agentsWanted = true;
      agentsRevision++;
      drainDirtyAgentReads(id);
    });
  }

  public function agentAction(id:String, action:String, text:String, request:Null<String>, ?model:String, ?effort:String, ?accepted:Void->Void, ?expectedNativeName:String, ?imageIds:Array<String>, ?order:Int):Void {
    var connection = rpc();
    if (connection == null ||(action == "read" ? !canReadAgents() : !canControlAgents())) return;
    if ((action == "move" && (agentCatalog == null || agentCatalog.canMove != true))
      || (action == "rename" && (agentCatalog == null || agentCatalog.canRename != true))) {
      agentActionError = "This workspace service cannot " + (action == "rename" ? "rename" : "move") + " agent sessions.";
      agentsRevision++;
      return;
    }
    if (action == "inspect-name" || action == "rename-native") {
      var catalog = agentCatalog;
      var record = catalog == null ? null : Lambda.find(catalog.records,function(record) return record.id==id);
      var kind = record == null || record.provider == null ? "codex" : record.provider;
      if (catalog == null || catalog.nativeRenameProviders == null || catalog.nativeRenameProviders.indexOf(kind)<0) {
        agentActionError = "Native session renaming is unavailable. Use Rename in Workbench, or update the workspace service and provider adapter.";
        agentsRevision++;return;
      }
    }
    if (request == null && (action == "queue" || action == "steer" || action == "clear-native-queue")) {
      var current = agentViews.get(id);
      request = current == null ? null : current.inputToken;
      if (request == null) {agentActionError = "Refresh this session before submitting a message";agentsRevision++;return;}
    }
    var deliveryAction = action == "prompt" || action == "queue" || action == "steer";
    if (deliveryAction && agentDeliveryUncertain(id)) return;
    var delivery = deliveryAction ? deliveryKey(id) : null;
    var mutate = action != "read";
    // These replace the catalog record, and their callers read it, so they are accepted once it is in place.
    var updatesRecord = action == "rename" || action == "move" || action == "inspect-name" || action == "rename-native"
      || action == "archive" || action == "unarchive";
    if (mutate) {
      if (agentMutation) return;
      agentReadPermanentError.remove(id);
    } else if (agentReadCount >= 4 || agentReadPending.exists(id) || (agentMutation && agentMutationId == id)) {
      if (shownAgents.exists(id)) {
        agentReadDirty.set(id, true);
        agentReadRetryAfter.remove(id);
        agentReadPermanentError.remove(id);
      }
      return;
    } else {
      agentReadPermanentError.remove(id);
    }
    if (mutate) {
      // User actions take priority over a background read for this session. The
      // token below makes the read response stale, and removing it here keeps
      // the bounded read count accurate when that response eventually arrives.
      if (agentReadPending.exists(id)) {
        cancelHistoryLoad(id,"History loading was interrupted by a session action.");
        agentReadPending.remove(id);
        agentReadCount = Std.int(Math.max(0, agentReadCount - 1));
      }
      agentMutation = true;
      agentMutationId = id;
    } else {
      agentReadPending.set(id, true);
      agentReadCount++;
      markRead("agent read");
    }
    var selected =++ agentSelection;
    agentTokens.set(id, selected);
    if (mutate) {
      agentsError = null;
      agentActionError = null;
    }
    var generation=instance();
    var query:AgentAction = {workspace:"workspace",instance:generation,id:id,action:action,text:text,request:request,
      model:model,effort:effort,expectedNativeName:expectedNativeName,imageIds:imageIds,order:order};
    if (delivery != null) { pendingDelivery = delivery; pendingDeliveryAction = action; }
    requestAgentView(connection,id,selected,generation,query,function(inputToken) {
      if (delivery != null && pendingDelivery == delivery) { pendingDelivery = null; pendingDeliveryAction = null; }
      if (mutate) {
        agentMutation=false; agentMutationId=null;
        // Keep assembly as a preemptible background read. New mutations invalidate it.
        if (!agentReadPending.exists(id)) { agentReadPending.set(id,true); agentReadCount++; }
      }
      var current=agentViews.get(id);
      if (current != null && inputToken != null) current.inputToken=inputToken;
      if (accepted != null && !updatesRecord) accepted();
      if (mutate) agentActionError=null; else agentsError=null;
      agentsRevision++;
    },function(value) {
      if (rpc()!=connection || instance()!=generation || agentTokens.get(id)!=selected) return;
      agentReadRetryAfter.remove(id);
      agentReadRetryCount.remove(id);
      agentReadPermanentError.remove(id);
      var catalog = agentCatalog;
      if (updatesRecord && catalog != null) {
        agentsRequestToken++; agentsPending=false; agentsWanted=true;
        for (index in 0...catalog.records.length) if (catalog.records[index].id == id) catalog.records[index]=value.record;
      }
      publishLatestAgentView(connection,id,selected,value);
      if (action == "read" && agentDeliveryUncertain(id)) { deliveryReviewReady.set(deliveryKey(id), true); agentsRevision++; }
      if (accepted != null && updatesRecord) accepted();
      drainDirtyAgentReads(id);
    },function(error,acknowledged) {
      if (rpc()!=connection || instance()!=generation || agentTokens.get(id)!=selected) return;
      if (delivery != null && pendingDelivery == delivery) {
        pendingDelivery = null; pendingDeliveryAction = null;
        if (!acknowledged && (error.mayHaveRun() || error.code() == "invalid_snapshot")) {
          uncertainAgentDeliveries.set(delivery, action); deliveryReviewReady.remove(delivery);
        }
      }
      // The service applied it but its view did not arrive: the edit happened, so its editor must not stay open.
      if (acknowledged && accepted != null && updatesRecord && action != "inspect-name") accepted();
      var errorsBefore=agentsError+"\n"+agentActionError;
      if (mutate) { agentMutation=false; agentMutationId=null; }
      finishAgentRead(id);
      if (acknowledged) {
        var message=mutate ? "Action completed, but the session view is unavailable. Refresh the session." : "Session view is unavailable. Refresh the session.";
        if (mutate) agentActionError=message; else agentsError=message;
      } else if (mutate) {
        if (error.code() == "provider_starting") { agentActionError=null; agentsError=RpcFailures.message(error); }
        else agentActionError=action == "permissions" && error.code() == "resolved"
          ? "This workspace service does not support permission changes." : RpcFailures.message(error);
      } else agentsError=RpcFailures.message(error);
      if (mutate || errorsBefore != agentsError+"\n"+agentActionError) agentsRevision++;
      if (mutate) {
        drainDirtyAgentReads(id);
      } else {
        if (shownAgents.exists(id) && isTransientAgentReadError(error)) {
          var prev = agentReadRetryCount.get(id);
          var attempts = (prev == null ? 0 : prev) + 1;
          if (attempts <= AGENT_READ_MAX_RETRIES) {
            var delay = Math.min(AGENT_READ_MAX_RETRY_MS, AGENT_READ_RETRY_MS * (1 << (attempts - 1)));
            agentReadRetryCount.set(id, attempts);
            agentReadRetryAfter.set(id, clock() + delay);
            agentReadDirty.set(id, true);
          } else {
            agentReadDirty.remove(id);
            if (agentWatchActive) {
              agentReadRetryAfter.remove(id);
              agentReadRetryCount.remove(id);
            } else {
              agentReadRetryAfter.set(id, clock() + AGENT_READ_MAX_RETRY_MS);
            }
          }
        } else {
          agentReadDirty.remove(id);
          agentReadRetryAfter.remove(id);
          agentReadRetryCount.remove(id);
          if (shownAgents.exists(id) && !isTransientAgentReadError(error)) {
            agentReadPermanentError.set(id, true);
          }
        }
        drainDirtyAgentReads("", id);
      }
    });
  }

  public function uploadAgentImage(id:String, bytes:haxe.io.Bytes, done:(Null<String>, Null<String>)->Void):Void {
    var connection = rpc(), view = agentViews.get(id), generation = instance();
    if (connection == null || !canControlAgents() || view == null || view.supportsImageUpload != true
      || bytes == null || bytes.length == 0 || bytes.length > 2 * 1024 * 1024) { done(null, "Image upload is unavailable or the image exceeds 2 MiB."); return; }
    var upload:Null<String> = null, finished = false;
    function fail(message:String):Void {
      if (finished) return; finished = true;
      if (upload != null && rpc() == connection && instance() == generation) removeAgentImage(id, upload);
      done(null, message);
    }
    function send(operation:String, offset:Int, chunk:Null<haxe.io.Bytes>, success:AgentImageUploadResult->Void):Void {
      if (rpc() != connection || instance() != generation) { fail("Workspace connection changed; upload the image again."); return; }
      RpcCalls.call(connection, WorkspaceAgentProtocol.IMAGE_UPLOAD, {workspace:"workspace", instance:generation, session:id,
        operation:operation, upload:upload, size:bytes.length, offset:offset, bytes:chunk}, 20000,
        function(result) {
          if (finished) return;
          if (rpc() != connection || instance() != generation) { fail("Workspace connection changed; upload the image again."); return; }
          success(result);
        }, function(error) fail(error == null ? "Image upload failed; select the image to retry" : RpcFailures.message(error) + "; select the image to retry"));
    }
    var next:Int->Void = null;
    next = function(offset:Int) {
      if (offset == bytes.length) {
        send("finish", offset, null, function(result) {
          if (result == null || result.upload != upload || result.offset != bytes.length || !result.complete) { fail("Invalid image upload response"); return; }
          finished = true; done(upload, null);
        }); return;
      }
      var count = Std.int(Math.min(32768, bytes.length - offset));
      send("chunk", offset, bytes.sub(offset,count), function(result) {
        if (result == null || result.upload != upload || result.offset != offset + count || result.complete) { fail("Invalid image upload response"); return; }
        next(offset + count);
      });
    };
    send("begin", 0, null, function(result) {
      if (result == null || result.upload == null || result.upload.length == 0 || result.offset != 0 || result.complete) { fail("Invalid image upload response"); return; }
      upload = result.upload; next(0);
    });
  }

  public function loadAgentImage(id:String,turn:String,item:String,imageId:String,done:(Null<haxe.io.Bytes>,Null<String>)->Void):Void {
    var connection=rpc(),generation=instance();
    if (connection == null || !canReadAgents() || agentViews.get(id) == null || imageId == null || imageId == "") {done(null,"Sent image is unavailable");return;}
    var finished=false,total = -1,data:Null<haxe.io.Bytes>=null;
    function fail(message:String):Void {if (!finished) {finished=true;done(null,message);}}
    var next:Int->Void=null;
    next=function(offset:Int) {
      if (rpc()!=connection || instance()!=generation || agentViews.get(id)==null) {fail("Workspace connection changed; retry the image");return;}
      RpcCalls.call(connection, WorkspaceAgentProtocol.MESSAGE_IMAGE,{workspace:"workspace",instance:generation,session:id,turn:turn,item:item,token:imageId,offset:offset},20000,function(chunk) {
        if (finished) return;
        if (rpc()!=connection || instance()!=generation || agentViews.get(id)==null) {fail("Workspace connection changed; retry the image");return;}
        if (chunk == null || chunk.token != imageId || chunk.offset != offset || chunk.total <= 0 || chunk.total > 2*1024*1024
            || chunk.bytes == null || chunk.bytes.length <= 0 || chunk.bytes.length > 24*1024 || offset+chunk.bytes.length > chunk.total
            || chunk.partial || (total >= 0 && total != chunk.total)) {fail("Invalid sent image response");return;}
        if (data == null) {total=chunk.total;data=haxe.io.Bytes.alloc(total);}
        var target:haxe.io.Bytes=cast data;target.blit(offset,chunk.bytes,0,chunk.bytes.length);
        var end=offset+chunk.bytes.length;
        if (end==total) {finished=true;done(target,null);} else next(end);
      },function(_) fail("Sent image is no longer available"));
    };
    next(0);
  }

  public function loadAgentContent(id:String, turn:String, item:String, token:String, done:(Null<String>, Bool, Null<String>)->Void):Void {
    var connection=rpc(), generation=instance(), view=agentViews.get(id);
    if (connection == null || !canReadAgents() || view == null || view.supportsMessageContent != true || token == null || token == "") {
      done(null,false,"Full message is unavailable"); return;
    }
    var finished=false, data:Null<haxe.io.Bytes> = null, total = -1, partial=false;
    function fail(message:String):Void { if (!finished) { finished=true; done(null,false,message); } }
    var next:Int->Void = null;
    next=function(offset:Int) {
      if (rpc()!=connection || instance()!=generation) { fail("Workspace connection changed; retry loading the message"); return; }
      RpcCalls.call(connection, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"workspace",instance:generation,session:id,turn:turn,item:item,token:token,offset:offset},20000,
        function(chunk) {
          if (finished) return;
          if (rpc()!=connection || instance()!=generation) { fail("Workspace connection changed; retry loading the message"); return; }
          if (chunk == null || chunk.token != token || chunk.offset != offset || chunk.total < 0 || chunk.total > 256*1024
            || chunk.bytes == null || chunk.bytes.length > 24*1024 || chunk.offset+chunk.bytes.length > chunk.total
            || (chunk.bytes.length == 0 && offset != chunk.total) || (total >= 0 && (chunk.total != total || chunk.partial != partial))) {
            fail("Invalid message content response"); return;
          }
          if (data == null) { total=chunk.total; partial=chunk.partial; data=haxe.io.Bytes.alloc(total); }
          var target:haxe.io.Bytes = cast data; target.blit(offset,chunk.bytes,0,chunk.bytes.length);
          var end=offset+chunk.bytes.length;
          if (end == total) {
            if (!workspace.TextFileContent.validUtf8(target)) { fail("Message content has invalid text encoding"); return; }
            finished=true; done(target.toString(),partial,null);
          } else next(end);
        },function(error) fail(error == null ? "Message content is unavailable" : RpcFailures.message(error)));
    };
    next(0);
  }

  public function removeAgentImage(id:String, upload:String):Void {
    var connection = rpc();
    if (connection == null || !canControlAgents() || upload == null || upload == "") return;
    RpcCalls.call(connection, WorkspaceAgentProtocol.IMAGE_UPLOAD, {workspace:"workspace", instance:instance(), session:id,
      operation:"remove", upload:upload, size:0, offset:0, bytes:null}, rpcTimeoutMs(5000), function(_) {}, function(_) {});
  }

  function finishAgentRead(id:String):Void {
    if (agentReadPending.exists(id)) {
      agentReadPending.remove(id);
      agentReadCount = Std.int(Math.max(0, agentReadCount - 1));
    }
  }

  /** One ACTION: the service answers with the session's view (one page). */
  function requestAgentView(connection:RpcConnection,id:String,selected:Int,generation:String,query:AgentAction,
      acknowledged:Null<String>->Void, success:AgentView->Void, failure:(RpcError,Bool)->Void):Void {
    var expectedRoot=root(), done=false, ack=false;
    function current():Bool return rpc()==connection && instance()==generation && root()==expectedRoot && agentTokens.get(id)==selected;
    function fail(message:String):Void {
      if (!done && current()) { done=true; failure(Remote("invalid_snapshot", message, false),ack); }
    }
    if (expectedRoot == null) { fail("Workspace is unavailable"); return; }
    RpcCalls.call(connection, WorkspaceAgentProtocol.ACTION,query,query.action == "rename-native" ? 60000 : 20000,function(view) {
      if (done || !current()) return;
      if (view == null || view.record == null || view.record.id != id || view.record.workspaceRoot != expectedRoot) { fail("Invalid agent view"); return; }
      ack=true; acknowledged(view.inputToken);
      if (!current()) return;
      done=true; success(view);
    },function(error) { if (!done && current()) {done=true; failure(error,false);} });
  }

  function historyWindow(id:String):AgentHistoryWindow {
    var state=agentHistoryWindows.get(id);
    if (state == null) {state=new AgentHistoryWindow(); agentHistoryWindows.set(id,state);}
    return state;
  }
  public function agentHistory(id:String):AgentHistoryState {
    var state=agentHistoryWindows.get(id);
    return state == null ? {loading:false,error:null,hasOlder:false,detached:false,resetRequired:false} : state.status();
  }
  function cancelHistoryLoad(id:String,reason:String):Void {
    var state=agentHistoryWindows.get(id); if (state == null || !state.loading) return;
    state.loading=false; state.error=reason;
    var done=state.pendingDone; state.pendingDone=null;
    if (done != null) done(reason);
  }
  function publishAgentView(id:String,value:AgentView):Void {
    var previous=agentViews.get(id); agentViews.set(id,value);
    if (previous == null || !sameAgentView(previous, value)) agentsRevision++;
  }

  /** Zero-allocation structural comparisons for agent views, catalogs and records. */
  public static function sameAgentView(a:AgentView, b:AgentView):Bool {
    if (a == b) return true;
    if (a == null || b == null) return false;
    if (a.historyEpoch != b.historyEpoch || a.itemsNext != b.itemsNext || a.inputToken != b.inputToken
      || a.connectionState != b.connectionState || a.recoveryReason != b.recoveryReason || a.error != b.error
      || a.currentModel != b.currentModel || a.currentEffort != b.currentEffort || a.modelsNext != b.modelsNext
      || a.commandsError != b.commandsError || a.commandsLoading != b.commandsLoading || a.queuePaused != b.queuePaused
      || a.inputBusy != b.inputBusy || a.supportsSteering != b.supportsSteering || a.supportsQueue != b.supportsQueue
      || a.supportsImageUpload != b.supportsImageUpload || a.supportsMessageContent != b.supportsMessageContent
      || a.itemsOmitted != b.itemsOmitted || a.requestsOmitted != b.requestsOmitted
      || a.historyOmitted != b.historyOmitted || a.promptResumes != b.promptResumes) return false;
    if (a.activity != b.activity) return false;
    if (!sameAgentRecord(a.record, b.record)) return false;
    if (!sameActivityItems(a.items, b.items)) return false;
    if (!sameRequests(a.requests, b.requests)) return false;
    if (!sameModels(a.models, b.models)) return false;
    if (!sameCommands(a.commands, b.commands)) return false;
    if (!sameInputMessages(a.pendingInputs, b.pendingInputs)) return false;
    if (!sameNativeInputs(a.nativePending, b.nativePending)) return false;
    if (!sameStrings(a.permissionModes, b.permissionModes)) return false;
    return true;
  }

  public static function sameAgentCatalog(a:AgentCatalog, b:AgentCatalog):Bool {
    if (a == b) return true;
    if (a == null || b == null) return false;
    if (a.instance != b.instance || a.root != b.root || a.status != b.status || a.next != b.next
      || a.canMove != b.canMove || a.canRename != b.canRename || a.notifications != b.notifications) return false;
    if (!sameStrings(a.providers, b.providers) || !sameStrings(a.nativeRenameProviders, b.nativeRenameProviders)) return false;
    var ra = a.records, rb = b.records;
    if (ra != rb) {
      if (ra == null || rb == null || ra.length != rb.length) return false;
      for (i in 0...ra.length) if (!sameAgentRecord(ra[i], rb[i])) return false;
    }
    return true;
  }

  public static function sameAgentRecord(a:AgentRecord, b:AgentRecord):Bool {
    if (a == b) return true;
    if (a == null || b == null) return false;
    if (a.id != b.id || a.name != b.name || a.group != b.group || a.cwd != b.cwd || a.thread != b.thread
      || a.state != b.state || a.turn != b.turn || a.workspaceRoot != b.workspaceRoot
      || a.sandboxPolicy != b.sandboxPolicy || a.approvalPolicy != b.approvalPolicy
      || a.permissionProfile != b.permissionProfile || a.preferredModel != b.preferredModel
      || a.preferredEffort != b.preferredEffort || a.provider != b.provider || a.permissionMode != b.permissionMode
      || a.nativeSessionRequired != b.nativeSessionRequired || a.inputSerial != b.inputSerial
      || a.queuePaused != b.queuePaused || a.order != b.order
      || WorkspaceProtocol.isArchived(a.archived) != WorkspaceProtocol.isArchived(b.archived)) return false;
    if (!sameNameMetadata(a.nameMetadata, b.nameMetadata)) return false;
    if (!sameInputMessages(a.inputMessages, b.inputMessages)) return false;
    if (!sameActivityItems(a.replay, b.replay)) return false;
    return true;
  }

  static function sameStrings(a:Null<Array<String>>, b:Null<Array<String>>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (i in 0...a.length) if (a[i] != b[i]) return false;
    return true;
  }

  static function sameNameMetadata(a:Null<AgentNameMetadata>, b:Null<AgentNameMetadata>):Bool {
    if (a == b) return true;
    if (a == null || b == null) return false;
    if (a.source != b.source || a.nativeName != b.nativeName) return false;
    var pa = a.pending, pb = b.pending;
    if (pa == pb) return true;
    if (pa == null || pb == null) return false;
    return pa.expected == pb.expected && pa.target == pb.target && pa.session == pb.session;
  }

  static function sameActivityItems(a:Null<Array<AgentActivityItem>>, b:Null<Array<AgentActivityItem>>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    // Compare newest items first so streaming updates short-circuit on the first entry.
    var i = a.length - 1;
    while (i >= 0) {
      if (!sameActivityItem(a[i], b[i])) return false;
      i--;
    }
    return true;
  }

  static function sameActivityItem(a:AgentActivityItem, b:AgentActivityItem):Bool {
    if (a == b) return true;
    if (a == null || b == null) return false;
    if (a.id != b.id || a.turn != b.turn || a.kind != b.kind || a.state != b.state || a.truncated != b.truncated
      || a.contentToken != b.contentToken || a.contentDigest != b.contentDigest || a.imagePath != b.imagePath
      || a.title != b.title || a.text != b.text || a.detail != b.detail) return false;
    var fa = a.files, fb = b.files;
    if (fa != fb) {
      if (fa == null || fb == null || fa.length != fb.length) return false;
      for (i in 0...fa.length) {
        var x = fa[i], y = fb[i];
        if (x != y && (x.path != y.path || x.kind != y.kind || x.offset != y.offset || x.length != y.length || x.truncated != y.truncated)) return false;
      }
    }
    var ia = a.images, ib = b.images;
    if (ia != ib) {
      if (ia == null || ib == null || ia.length != ib.length) return false;
      for (i in 0...ia.length) if (ia[i].id != ib[i].id) return false;
    }
    return true;
  }

  static function sameRequests(a:Array<AgentRequest>, b:Array<AgentRequest>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (i in 0...a.length) {
      var x = a[i], y = b[i];
      if (x == y) continue;
      if (x.id != y.id || x.method != y.method || x.detail != y.detail || x.reviewable != y.reviewable
        || x.inputKind != y.inputKind || !sameStrings(x.options, y.options)) return false;
      var qa = x.questions, qb = y.questions;
      if (qa != qb) {
        if (qa == null || qb == null || qa.length != qb.length) return false;
        for (j in 0...qa.length) {
          var q1 = qa[j], q2 = qb[j];
          if (q1 == q2) continue;
          if (q1 == null || q2 == null) return false;
          if (q1.id != q2.id || q1.header != q2.header || q1.question != q2.question
            || q1.multiple != q2.multiple || q1.secret != q2.secret || q1.allowOther != q2.allowOther) return false;
          var oa = q1.options, ob = q2.options;
          if (oa != ob) {
            if (oa == null || ob == null || oa.length != ob.length) return false;
            for (k in 0...oa.length)
              if (oa[k].label != ob[k].label || oa[k].description != ob[k].description) return false;
          }
        }
      }
    }
    return true;
  }

  static function sameModels(a:Null<Array<AgentModel>>, b:Null<Array<AgentModel>>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (i in 0...a.length) {
      var x = a[i], y = b[i];
      if (x != y && (x.model != y.model || x.name != y.name || x.defaultEffort != y.defaultEffort
        || !sameStrings(x.supportedEfforts, y.supportedEfforts))) return false;
    }
    return true;
  }

  static function sameCommands(a:Null<Array<AgentCommand>>, b:Null<Array<AgentCommand>>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (i in 0...a.length) {
      var x = a[i], y = b[i];
      if (x != y && (x.name != y.name || x.description != y.description || x.kind != y.kind
        || x.invocation != y.invocation || x.scope != y.scope)) return false;
    }
    return true;
  }

  static function sameInputMessages(a:Null<Array<AgentInputMessage>>, b:Null<Array<AgentInputMessage>>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (i in 0...a.length) {
      var x = a[i], y = b[i];
      if (x != y && (x.id != y.id || x.kind != y.kind || x.text != y.text || x.fingerprint != y.fingerprint
        || x.state != y.state || x.error != y.error || !sameStrings(x.imageIds, y.imageIds))) return false;
    }
    return true;
  }

  static function sameNativeInputs(a:Null<Array<AgentNativeInput>>, b:Null<Array<AgentNativeInput>>):Bool {
    if (a == b) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (i in 0...a.length) {
      var x = a[i], y = b[i];
      if (x != y && (x.kind != y.kind || x.text != y.text || x.truncated != y.truncated)) return false;
    }
    return true;
  }
  function publishLatestAgentView(connection:RpcConnection,id:String,selected:Int,value:AgentView):Void {
    var state=historyWindow(id), previous=agentViews.get(id);
    state.remember(value);
    // A window that holds only the latest page (no older page loaded, not detached) follows a history that changed
    // (a session reconnected after a restart reloads its conversation): there is nothing older to lose or reconcile.
    var onlyLatest=!state.seen.keys().hasNext() && !state.detached && !state.resetRequired;
    if (previous == null || previous.items == null || value.items == null
      || (onlyLatest && value.historyEpoch != null && state.epoch != value.historyEpoch)) {
      state.cursor=value.itemsNext; state.epoch=value.historyEpoch; state.seen=[]; state.detached=false; state.resetRequired=false; state.error=null;
      finishAgentRead(id); publishAgentView(id,value); return;
    }
    var old:Array<AgentActivityItem>=cast previous.items, fresh:Array<AgentActivityItem>=cast value.items;
    var same=AgentHistoryWindow.sameEpoch(state.epoch,value.historyEpoch);
    // A legacy first page can be reconciled only while no older cursor has been consumed.
    var legacySafe=state.epoch == null && value.historyEpoch == null && state.seen.keys().hasNext() == false;
    if (!same && !legacySafe) {
      state.resetRequired=true; state.error="Activity history changed. Reset to latest to continue.";
      value.items=old.copy(); value.itemsNext=state.cursor;
      finishAgentRead(id); publishAgentView(id,value); return;
    }
    if (state.resetRequired) {
      value.items=old.copy(); value.itemsNext=state.cursor;
      finishAgentRead(id); publishAgentView(id,value); return;
    }
    var watched:Null<Map<String,Bool>> = null;
    for (item in old) if (item.state == "inProgress") {
      if (watched == null) watched = [];
      watched.set(AgentHistoryWindow.key(item),true);
    }
    if (watched != null) {
      for (item in fresh) watched.remove(AgentHistoryWindow.key(item));
      if (watched.keys().hasNext()) {
        value.items=old.copy(); value.itemsNext=state.cursor; publishAgentView(id,value);
        bridgeAgentHistory(connection,id,selected,state,old,fresh,cast state.latest,watched,state.detached); return;
      }
    }
    if (state.detached) {
      var replacements:Map<String,AgentActivityItem>=[];
      for (item in fresh) replacements.set(AgentHistoryWindow.key(item),item);
      value.items=[for (item in old) replacements.exists(AgentHistoryWindow.key(item)) ? replacements.get(AgentHistoryWindow.key(item)) : item];
      value.itemsNext=state.cursor; finishAgentRead(id); publishAgentView(id,value); return;
    }
    var combined=AgentHistoryWindow.merge(old,fresh);
    if (combined == null && fresh.length > 0 && old.length > 0) {
      value.items=old.copy(); value.itemsNext=state.cursor; publishAgentView(id,value);
      bridgeAgentHistory(connection,id,selected,state,old,fresh,cast state.latest,[],false); return;
    }
    if (combined == null) combined=old.copy();
    if (!AgentHistoryWindow.within(combined)) {state.detached=true; value.items=old.copy();}
    else value.items=combined;
    if (state.cursor == null && state.seen.keys().hasNext() == false && old.length == 0) state.cursor=value.itemsNext;
    value.itemsNext=state.cursor; state.epoch=value.historyEpoch;
    finishAgentRead(id); publishAgentView(id,value);
  }
  function bridgeAgentHistory(connection:RpcConnection,id:String,selected:Int,state:AgentHistoryWindow,
      old:Array<AgentActivityItem>,fresh:Array<AgentActivityItem>,latest:AgentView,
      watched:Map<String,Bool>,detached:Bool):Void {
    var generation=instance(), cursor=latest.itemsNext, visited:Map<String,Bool>=[];
    state.loading=true; state.error=null; agentsRevision++;
    function fail(reason:String):Void {
      state.loading=false; state.resetRequired=true; state.error=reason;
      finishAgentRead(id); agentsRevision++;
      drainDirtyAgentReads(id);
    }
    var step:Void->Void=null;
    step=function() {
      if (rpc()!=connection || instance()!=generation || agentTokens.get(id)!=selected) return;
      if (cursor == null || visited.exists(cursor) || !AgentHistoryWindow.within(fresh)) { fail("History has a gap. Reset to latest to continue."); return; }
      var requested:String=cast cursor; visited.set(requested,true);
      var query:AgentAction={workspace:"workspace",instance:generation,id:id,action:"read",text:"",request:null,after:requested};
      requestAgentView(connection,id,selected,generation,query,function(_) {},function(page) {
        if (page.items == null || (state.epoch != null && page.historyEpoch != state.epoch)
            || (page.itemsNext != null && visited.exists(page.itemsNext))) { fail("History changed while connecting pages. Reset to latest."); return; }
        var pageItems:Array<AgentActivityItem>=cast page.items;
        for (item in pageItems) watched.remove(AgentHistoryWindow.key(item));
        fresh=AgentHistoryWindow.prepend(fresh,pageItems);
        if (!AgentHistoryWindow.within(fresh)) { fail("History has a gap. Reset to latest to continue."); return; }
        var merged=AgentHistoryWindow.merge(old,fresh);
        if (merged != null && !watched.keys().hasNext()) {
          var current=agentViews.get(id);
          if (current != null) {
            var updated=AgentHistoryWindow.copyView(current);
            if (detached || !AgentHistoryWindow.within(merged)) {
              var replacements:Map<String,AgentActivityItem>=[];
              for (item in fresh) replacements.set(AgentHistoryWindow.key(item),item);
              updated.items=[for (item in old) replacements.exists(AgentHistoryWindow.key(item)) ? replacements.get(AgentHistoryWindow.key(item)) : item];
              state.detached=true;
            } else updated.items=merged;
            updated.itemsNext=state.cursor; publishAgentView(id,updated);
          }
          state.loading=false; state.error=null; finishAgentRead(id); agentsRevision++; drainDirtyAgentReads(id); return;
        }
        cursor=page.itemsNext; step();
      },function(_,_) fail("History changed while connecting pages. Reset to latest."));
    };
    step();
  }
  public function loadOlderAgentItems(id:String,done:Null<String>->Void):Void {
    var state=agentHistoryWindows.get(id), connection=rpc(), current=agentViews.get(id);
    if (state == null || connection == null || current == null || state.cursor == null || state.loading || state.resetRequired
        || agentReadPending.exists(id) || (agentMutation && agentMutationId == id) || agentReadCount >= 4) {
      done("Older activity is unavailable right now."); return;
    }
    var requested:String=cast state.cursor, generation=instance(), selected=++agentSelection;
    agentTokens.set(id,selected); agentReadPending.set(id,true); agentReadCount++;
    state.loading=true; state.error=null; state.pendingDone=done; agentsRevision++;
    var query:AgentAction={workspace:"workspace",instance:generation,id:id,action:"read",text:"",request:null,after:requested};
    function fail(reason:String,reset:Bool):Void {
      state.loading=false; state.error=reason; state.resetRequired=reset;
      finishAgentRead(id); var callback=state.pendingDone; state.pendingDone=null; agentsRevision++;
      if (callback != null) callback(reason);
      drainDirtyAgentReads(id);
    }
    requestAgentView(connection,id,selected,generation,query,function(_) {},function(page) {
      if (page.items == null || (state.epoch != null && page.historyEpoch != state.epoch)
        || (page.itemsNext != null && (page.itemsNext == requested || state.seen.exists(page.itemsNext)))) {
        fail("History changed or returned an invalid cursor. Reset to latest.",true); return;
      }
      var old:Array<AgentActivityItem>=current.items == null ? [] : cast current.items;
      var older:Array<AgentActivityItem>=cast page.items;
      var merged=AgentHistoryWindow.prepend(old,older);
      if (merged.length == old.length && page.itemsNext != null) {fail("History page made no progress. Reset to latest.",true);return;}
      while (!AgentHistoryWindow.within(merged) && merged.length > older.length) { merged.pop(); state.detached=true; }
      if (!AgentHistoryWindow.within(merged)) {fail("This activity page exceeds the history window limit.",false);return;}
      state.seen.set(requested,true); state.cursor=page.itemsNext; state.loading=false; state.error=null;
      var updated=AgentHistoryWindow.copyView(current); updated.items=merged; updated.itemsNext=state.cursor;
      finishAgentRead(id); publishAgentView(id,updated);
      var callback=state.pendingDone; state.pendingDone=null; agentsRevision++;
      if (callback != null) callback(null);
      drainDirtyAgentReads(id);
    },function(error,_) fail(error.code() == "invalid_cursor" ? "History changed. Reset to latest." : RpcFailures.message(error),error.code() == "invalid_cursor"));
  }
  public function resetAgentHistory(id:String):Void {
    var state=agentHistoryWindows.get(id); if (state == null) return;
    if (state.loading) { agentTokens.set(id,++agentSelection); cancelHistoryLoad(id,"History loading was cancelled."); finishAgentRead(id); }
    var latest=state.reset(); if (latest != null) { publishAgentView(id,latest); agentsRevision++; }
    drainDirtyAgentReads(id);
  }

  public function canEditGroups():Bool return rpc() != null
    && endpoint.supportsWorkspaceGroups() && has(WorkspaceProtocol.TREE) && has(WorkspaceProtocol.WRITE);

  public function canRemoveGroups():Bool return canEditGroups() && has(WorkspaceProtocol.REMOVE);

  public function canReorder():Bool return rpc() != null && has(WorkspaceProtocol.ORDER);

  public function canArchive():Bool return rpc() != null && has(WorkspaceProtocol.ARCHIVE);

  public function canReadTerminals():Bool return rpc() != null && has(WorkspaceTerminalProtocol.READ);

  public function canControlTerminals():Bool return rpc() != null
    && has(WorkspaceTerminalProtocol.CONTROL) && has(WorkspaceTerminalProtocol.CATALOG);

  public function canCreateTerminals():Bool return canReadTerminals()
    && canControlTerminals();

  public function canCreateGroupedTerminals():Bool return canCreateTerminals()
    && endpoint.supportsWorkspaceGroups() && has(WorkspaceProtocol.TREE);

  public function terminalCatalog():Null < WorkspaceTerminalProtocol.TerminalCatalog > return catalog;
  public function terminalCatalogError():Null < String > return catalogActionError == null ? catalogError : catalogActionError;
  public function terminalCatalogRevision():Int return catalogRevision;
  public function terminalCatalogBusy():Bool return catalogMutation;

  /** Reads the terminal list now, or as soon as the read in flight ends; `force` clears the errors shown. */
  public function refreshTerminals(force:Bool):Void {
    if (root() == null) {
      if (force) {
        catalogError = "Workspace is not connected";
        catalogRevision++;
      }
      return;
    }
    if (force) {catalogError = null;catalogActionError = null;}
    terminalsWanted = true;
    continueTerminals();
  }

  function continueTerminals():Void {
    var connection = rpc();
    if (!terminalsWanted || catalogPending || connection == null) return;
    terminalsWanted = false;
    if (!has(WorkspaceTerminalProtocol.READ) || !has(WorkspaceTerminalProtocol.CATALOG)) {
      if (catalogError == null) {
        catalogError = "This workspace service does not allow terminal discovery";
        catalogRevision++;
      }
      return;
    }
    catalogPending = true;
    markRead("terminals list");
    loadTerminalPage(connection, null, []);
  }

  function loadTerminalPage(
    connection:RpcConnection,
    after:Null<String>,
    records:Array<WorkspaceTerminalProtocol.TerminalRecord>
  ):Void {
    RpcCalls.call(connection, WorkspaceTerminalProtocol.LIST,
      {workspace: "workspace", instance: instance(), after: after}, rpcTimeoutMs(2000), function(value) {
      if (rpc() != connection) return;
      var workspaceRoot = root();
      if (workspaceRoot == null) {
        catalogPending = false;
        catalogError = "Workspace disconnected";
        catalogRevision++;
        return;
      }
      if (value.workspaceRoot == null && !endpoint.supportsWorkspaceGroups()) {
        value.workspaceRoot = workspaceRoot;
        for (record in value.terminals) if (record.workspaceRoot == null
          && record.cwd == workspaceRoot) record.workspaceRoot = workspaceRoot;
      }
      if (value.instance != instance()
        || value.workspaceRoot != workspaceRoot || value.terminals.length > WorkspaceTerminalProtocol.CATALOG_PAGE_LIMIT
        || value.groups.length > 32 || records.length + value.terminals.length > 256) {
        catalogPending = false;
        catalogError = "Invalid terminal catalog";
        catalogRevision++;
        return;
      }
      var last = after;
      for (record in value.terminals) {
        if (record.workspaceRoot != workspaceRoot || record.id == null ||(last != null && Reflect.compare(
          record.id,
          last
        ) <= 0)) {
          catalogPending = false;
          catalogError = "Invalid terminal catalog page";
          catalogRevision++;
          return;
        }
        records.push(record);
        last = record.id;
      }
      if (value.next != null) {
        if (value.terminals.length == 0 || value.next != last) {
          catalogPending = false;
          catalogError = "Invalid terminal catalog cursor";
          catalogRevision++;
          return;
        }
        loadTerminalPage(connection, value.next, records);
        return;
      }
      catalogPending = false;
      value.terminals = records;
      var key = value.instance;
      for (group in value.groups) key += "|g:" + group.id + ":" + group.revision;
      for (record in records) key += "|t:" + record.id + ":" + record.revision + ":" + record.available + ":" + (record.activity == null ? "" : record.activity) + ":" + (record.agentSession == null ? "" : record.agentSession);
      if (catalog == null) {
        var name = timelineName;
        ConnectTimeline.mark("catalog-first-read", name == null ? workspaceRoot : name(), records.length + " terminals");
      }
      catalog = value;
      // A refresh that clears an error must redraw even when the catalog itself is unchanged.
      var errorCleared = catalogError != null;
      catalogError = null;
      if (key != catalogKey || errorCleared) {
        catalogKey = key;
        catalogRevision++;
      }
    }, function(error) {
      if (rpc() == connection) {
        catalogPending = false;
        catalogError = RpcFailures.message(error);
        catalogRevision++;
      }
    }
    );
  }

  function catalogReady():Bool {
    if (catalogMutation) return false;
    if (rpc() == null || !canControlTerminals()) {
      catalogError = "Workspace terminal catalog is not available";
      catalogRevision++;
      return false;
    }
    catalogError = null;catalogActionError = null;
    catalogMutation = true;
    catalogRevision++;
    return true;
  }

  function catalogCompleted(connection:RpcConnection):Void {
    if (rpc() != connection) return;
    catalogMutation = false;
    catalogRevision++;
    refreshTerminals(false);
  }

  function catalogFailed(connection:RpcConnection, error:RpcError):Void {
    if (rpc() != connection) return;
    catalogMutation = false;
    catalogActionError = error.mayHaveRun() ? "Session change may have completed; refresh before retrying"
      : error.code() == "stale_revision" ? "This session changed. Reload its name/group before saving." : RpcFailures.message(error);
    catalogRevision++;
    refreshTerminals(false);
  }

  public function renameTerminal(record:WorkspaceTerminalProtocol.TerminalRecord, name:String, group:String, ?order:Int, ?archived:Null<Bool>):Void {
    var connection = rpc();
    if (record.workspaceRoot != root() || connection == null || !catalogReady()) return;
    RpcCalls.call(connection,
      WorkspaceTerminalProtocol.RENAME,
      {
      workspace: "workspace",
      instance: instance(),
      id: record.id,
      name: name,
      group: group,
      expectedRevision: record.revision,
      order: order,
      archived: archived
    },
      rpcTimeoutMs(2000),
      function(_) catalogCompleted(connection),
      function(error) catalogFailed(
        connection,
        error
      )
    );
  }

  public function changeGroup(
    owner:String,
    group:WorkspaceProtocol.WorkspaceGroup,
    name:String,
    parent:Null<String>,
    cwd:Null<String>,
    order:Int,
    create:Bool,
    ?done:(Null<WorkspaceProtocol.WorkspaceGroup>, Null<String>)->Void,
    ?archived:Null<Bool>
  ):Void {
    var connection = rpc(), epoch = endpoint.workspaceEpoch();
    if (owner != instance()) {
      catalogError = "Workspace changed; reopen the group action";
      catalogRevision++;
      if (done != null) done(null, catalogError);
      return;
    }
    if (connection == null || epoch == null || !canEditGroups() || !catalogReady()) {
      if (done != null) done(null, "Workspace group editing is unavailable");
      return;
    }
    var nextArchived = archived != null ? WorkspaceProtocol.archivedFlag(archived) : WorkspaceProtocol.archivedFlag(group.archived);
    RpcCalls.call(connection,
      WorkspaceProtocol.GROUP,
      {
      workspace: "workspace",
      epoch: epoch,
      operation: WorkspaceIds.create("operation"),
      group: group.id,
      expectedRevision: create ? 0 : group.revision,
      name : name,
      action : create ? "create" : "update",
      parent : parent,
      cwd : cwd,
      order : order,
      archived : nextArchived
    },
      rpcTimeoutMs(2000),
      function(result) { catalogCompleted(connection); if (done != null) done(result.group, null); },
      function(error) { catalogFailed(connection, error); if (done != null) done(null, RpcFailures.message(error)); }
    );
  }

  public function removeGroup(owner:String, group:WorkspaceProtocol.WorkspaceGroup):Void {
    var connection = rpc(), epoch = endpoint.workspaceEpoch();
    if (owner != instance() || connection == null || epoch == null || !canRemoveGroups() || !catalogReady()) return;
    RpcCalls.call(connection, WorkspaceProtocol.GROUP, {
      workspace:"workspace", epoch:epoch, operation:WorkspaceIds.create("operation"), group:group.id,
      expectedRevision:group.revision, name:group.name, action:"delete", parent:group.parent, cwd:group.cwd, order:group.order,
      archived:WorkspaceProtocol.archivedFlag(group.archived)
    }, rpcTimeoutMs(2000), function(_) catalogCompleted(connection), function(error) catalogFailed(connection,error));
  }

  public function restartTerminal(record:TerminalRecord):Void {
    var connection = rpc(), snapshot = catalog;
    if (connection == null || snapshot == null || !canReadTerminals() || !canControlTerminals() || catalogMutation) return;
    if (record.workspaceRoot != root() || !Lambda.exists(snapshot.terminals, function(current)
      return current.id == record.id && current.instance == record.instance && haxe.Int64.compare(current.revision, record.revision) == 0)) {
      catalogActionError = "This terminal changed. Refresh before restarting it.";catalogRevision++;return;
    }
    if (record.state == "running" || record.state == "starting" || !catalogReady()) return;
    var owner = instance();
    WorkspaceTerminalRestart.request(connection,owner,record.id,null,
      function() return rpc() == connection && instance() == owner && root() == record.workspaceRoot && canReadTerminals() && canControlTerminals(),
      function(_) catalogCompleted(connection),function(error) {
        if (error.code() == "terminal_running") {catalogCompleted(connection);return;}
        catalogFailed(connection,Remote(error.code(), WorkspaceTerminalRestart.message(error), false));
      }, rpcTimeoutMs(5000));
  }

  public function stopTerminal(record:WorkspaceTerminalProtocol.TerminalRecord):Void {
    var connection = rpc();
    if (record.workspaceRoot != root() || connection == null || !catalogReady()) return;
    RpcCalls.call(connection,
      WorkspaceTerminalProtocol.TERMINATE,
      {workspace: "workspace", instance: instance(), id: record.id},
      rpcTimeoutMs(2000),
      function(_) catalogCompleted(connection),
      function(error) catalogFailed(
        connection,
        error
      )
    );
  }

  public function closeTerminal(record:TerminalRecord, ?closed:Void->Void):Void {
    var connection=rpc(),snapshot=catalog,owner=instance(),scope=root();
    if(connection==null || snapshot==null || !canControlTerminals() || catalogMutation) return;
    if(record.workspaceRoot!=scope || !Lambda.exists(snapshot.terminals,function(current)
      return current.id==record.id && current.instance==record.instance && haxe.Int64.compare(current.revision,record.revision)==0)) {
      catalogActionError="This terminal changed. Refresh before closing it.";catalogRevision++;return;
    }
    if(!catalogReady()) return;
    RpcCalls.call(connection, WorkspaceTerminalProtocol.FORGET,{
      workspace:"workspace",instance:owner,id:record.id,resourceInstance:record.instance,
      expectedRevision:record.revision,terminate:true
    },rpcTimeoutMs(5000),function(result) {
      if(rpc()!=connection || instance()!=owner || root()!=scope) return;
      if(result.id!=record.id || result.instance!=owner || result.workspace!="workspace") {
        catalogFailed(connection,Remote("invalid_response", "Terminal close could not be confirmed. Refresh before retrying.", false));return;
      }
      if(catalog!=null) catalog.terminals=[for(current in catalog.terminals) if(current.id!=record.id) current];
      catalogCompleted(connection);
      if(closed!=null) closed();
    },function(error) {
      var message=error.code()=="terminal_running" || error.code()=="unknown_method"
        ? "This workspace service cannot close running terminals."
        : error.mayHaveRun() || error.code()=="timeout" ? "Terminal close could not be confirmed. Refresh before retrying; its views have been kept open."
        : RpcFailures.message(error);
      catalogFailed(connection,Remote(error.code(), message, false));
    });
  }

  public function forgetTerminal(record:WorkspaceTerminalProtocol.TerminalRecord):Void {
    var connection = rpc();
    if (record.workspaceRoot != root() || connection == null || !catalogReady()) return;
    RpcCalls.call(connection,
      WorkspaceTerminalProtocol.FORGET,
      {
      workspace: "workspace",
      instance: instance(),
      id: record.id,
      resourceInstance: record.instance,
      expectedRevision: record.revision
    },
      rpcTimeoutMs(2000),
      function(_) catalogCompleted(connection),
      function(error) catalogFailed(
        connection,
        error
      )
    );
  }
}
