package workspace.runtime;

import haxe.Int64;
import haxe.io.Bytes;
import std.rpc.*;
import workspace.service.SessionLineage;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.service.TerminalReplayLog;
import workspace.service.TerminalSnapshotPages;
import workspace.service.WorkspaceTerminals;
import workspace.service.WorkspaceTerminalPersistence;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceArchive;
import workspace.service.WorkspaceErrorCodes;
import terminalsession.TerminalEvent;
import terminalsession.TerminalProfile;
import workspace.runtime.AgentTerminalResume;
import workspace.runtime.AgentTerminalIdentity;
import terminalkit.Emulator;

/** A view's SNAPSHOT that waits for the host's screen. */
private typedef WaitingSnapshot = {
  var connection:RpcConnection;
  var context:RpcContext<TerminalScreenSnapshot>;
  var token:Int;
  var history:Bool;
  var historyLimit:Int;
  var scope:String;
}

private class RuntimeTerminal {
  public final id:String;
  public final cwd:String;
  public var backend:Null<HostedPtyBackend>;
  public var columns:Int;
  public var rows:Int;
  public var state:String = "running";
  public var exitCode:Int = 0;
  /** Ephemeral activity state ("idle" | "busy" | "attention") for running terminals; null when not running. */
  public var activity:Null<String> = "idle";
  public var lastOutputAt:Float = 0.0;
  public final activityScanner:TerminalActivityScanner = new TerminalActivityScanner();
  public var hookState:Null<String> = null;
  public var hookLogSize:Int = 0;
  public var sessionLogSize:Int = 0;
  public var nextHookCheckAt:Float = 0.0;
  /** The output and sizes since the host's last screen, for views reading on (REPLAY); one further behind takes a snapshot. */
  public final replay:TerminalReplayLog;
  /** Views waiting for the host's screen, and the history part of the screen being received. */
  public final waiting:Array<WaitingSnapshot> = [];
  public var history:Null<Bytes> = null;
  /** When a view last read it (see WorkspaceTerminalManager.unloadEnded). */
  public var used:Float = Sys.time();
  public var start(get, never):Int64;
  public var end(get, never):Int64;
  /** Bound callback for `HostedPtyBackend.pollEvents`, allocated once per terminal instead of per `poll()` tick. */
  public final onEvent:TerminalEvent->Void;
  function get_start():Int64 return replay.startOffset;
  function get_end():Int64 return replay.endOffset;
  public function new(id:String, cwd:String, backend:Null<HostedPtyBackend>, columns:Int, rows:Int, journalBytes:Int,
      handleEvent:(RuntimeTerminal, TerminalEvent)->Void) {
    this.id = id;
    this.cwd = cwd;
    this.backend = backend;
    this.columns = columns;
    this.rows = rows;
    replay = new TerminalReplayLog(columns, rows, journalBytes);
    var self = this;
    onEvent = function(event:TerminalEvent):Void handleEvent(self, event);
  }
}

/**
  The service's terminals: their catalog records, and a relay between views and the terminal hosts that own the
  programs (TerminalHosts). The host's emulator is a terminal's only screen: a view's SNAPSHOT is answered with the
  screen the host sends when asked, and the output in between is kept in a short journal views read on from (REPLAY).
  An ended terminal, or one whose host is gone, shows the last screen its host kept. Closing RPC clients never ends a
  terminal, and neither does this service stopping: the next service adopts the hosts.
**/
class WorkspaceTerminalManager implements WorkspaceTerminals {
  /**
    Raw output each terminal's replay journal keeps for views catching up between reads. A view further behind takes a
    snapshot from the host instead, so the journal only needs to cover a burst.
  **/
  public static inline final REPLAY_BYTES = 2 * 1024 * 1024;
  /** An ended terminal no view has read for this long gives up its journal; its last screen stays in its host's folder. */
  public static inline final UNLOAD_SECONDS = 30.0;
  /** Seconds of PTY output quiet before a "busy" terminal transitions back to "idle". */
  public static inline final ACTIVITY_IDLE_SECONDS = 1.5;
  static inline final HOOK_CHECK_SECONDS = 0.25;
  /** UNLOAD_SECONDS; tests shorten it. */
  public var unloadSeconds:Float = UNLOAD_SECONDS;
  /** ACTIVITY_IDLE_SECONDS; tests may shorten or use `clock`. */
  public var activityIdleSeconds:Float = ACTIVITY_IDLE_SECONDS;
  /** Wall-clock seconds source; tests may override for deterministic timing. */
  public var clock:Void->Float = Sys.time;
  /**
    How often, and how many times, lost terminals are looked at again after the service starts or one is lost while it
    runs: a host that was slow to answer, or ran while no service did, is taken back. Later a view opening one does it.
  **/
  static inline final ADOPT_RETRY_SECONDS = 10.0;
  static inline final ADOPT_RETRIES = 6;
  /** Ended terminals whose runtime was let go, with the journal position a view of them may have reached. */
  final unloaded:Map<String, {cursor:Int64, offset:Int64}> = [];
  final workspace:String;
  final instance:String;
  final root:String;
  final terminals:Map<String, RuntimeTerminal> = [];
  final controllers:Map<String, RpcConnection> = [];
  /** Who holds each lease: the client process behind the connection, when it said so. */
  final controllerKeys:Map<String, String> = [];
  final watchers:Array<{connection:RpcConnection, id:String, stamp:String, controlStamp:String, paced:Bool, notified:Bool, notifiedAt:Float}> = [];
  /** A paced view that has not pulled this long after a CHANGED is told again (the notification may have been lost). */
  static inline final PACED_RENOTIFY_SECONDS = 5.0;
  static inline final ARCHIVED_MESSAGE = "Terminal is archived; unarchive it first";
  static inline final GROUP_ARCHIVED_MESSAGE = "Group is archived; unarchive it first";
  final snapshotPages = new TerminalSnapshotPages();
  final journalBytes:Int;
  final catalog:Map<String, TerminalRecord> = [];
  final persistence:Null<WorkspaceTerminalPersistence>;
  final groups:Void -> Array<WorkspaceGroup>;
  final hosts:TerminalHosts;
  var storageFailed:Bool = false;
  /** The first look at lost terminals waits a while: the constructor just adopted what runs. */
  var nextAdoptCheck:Float = Sys.time() + ADOPT_RETRY_SECONDS;
  var adoptChecksLeft:Int = ADOPT_RETRIES;
  /** Optional callback fired when a terminal is terminated or forgotten (for cascade-stopping descendants). */
  public var onTerminalClosed:Null<String -> Void> = null;
  /** Optional callback fired when a terminal is archived (for cascade-archiving descendants while preserving lineage). */
  public var onTerminalArchived:Null<String -> Void> = null;
  /** Optional predicate checking whether a terminal's `parentRef` ancestor chain is archived. */
  public var isParentArchived:Null<String -> Bool> = null;
  /** Optional callback fired when a terminal with `notifyParent == true` exits or fails: `(parentRef, childRef, name, state, exitCode)`. */
  public var onTerminalNotifyParent:Null<(String, String, String, String, Int) -> Void> = null;
  /** Workspace id & per-launch harness bundle for `exosuit-dispatch` identity and skill injection. */
  public var workspaceId:Null<String> = null;
  public var harnessBundle:Null<HarnessBundle> = null;

  public function new(
    workspace:String,
    instance:String,
    root:String,
    hosts:TerminalHosts,
    journalBytes:Int = REPLAY_BYTES,
    ? persistence:WorkspaceTerminalPersistence,
    ? groups:Void -> Array<WorkspaceGroup>
  ) {
    this.hosts = hosts;
    this.workspace = workspace;
    this.instance = instance;
    this.root = root;
    if (hosts == null || workspace == null || workspace.length == 0
      || workspace.length > 128 || instance == null || instance.length == 0 || instance.length > 128
      || root == null || root.length == 0 || root.length > 1024) throw "Invalid terminal workspace identity";
    if (journalBytes < 65536 || journalBytes > 16777216) throw "Invalid terminal journal size";
    this.journalBytes = journalBytes;
    this.persistence = persistence;
    // Without a group source the workspace has no groups: terminals sit in the workspace root.
    this.groups = groups == null ? function() return [] : groups;
    var initialGroups = this.groups();
    var stored = persistence == null ?[] : persistence.loadTerminals();
    for (record in stored) {
      // The service's start folder is the workspace's root for its terminals; a record keeps the one it was made under.
      record.workspaceRoot = root;
      if (!validRecord(record) || catalog.exists(record.id)) {
        ServiceLog.note('terminal record skipped, it is not valid: ${record == null ? "null" : record.id}');
        continue;
      }
      record.available = false;
      catalog.set(record.id, record);
      if (isArchived(record, initialGroups)) {
        // Archived terminals must never adopt a running host; end any stray host while preserving screen.bin.
        if (hosts.hostRuns(record.id)) hosts.end(record.id, "the terminal is archived");
        if (record.state == "running" || record.state == "starting" || record.state == "lost")
          updateRecord(record, "exited", 0, false);
      } else if (record.state == "running" || record.state == "starting" || record.state == "lost") {
        // A terminal whose host kept running while no service did: this generation takes it over.
        adoptRecord(record);
      }
    }
    // No host may be left running unseen: one whose terminal has no record is logged (exohost lists it; the user ends it).
    if (persistence != null) try hosts.sweep([for (id in catalog.keys()) id]) catch (_:Dynamic) {}
  }

  /**
    Takes over the running host of `record`'s terminal: the host sends its screen when the connection opens. With no
    host running the record says what is left: the program's exit from its last screen, or lost.
  **/
  function adoptRecord(record:TerminalRecord):Null<RuntimeTerminal> {
    var kept = hosts.adopt(record.id);
    if (kept != null) {
      ServiceLog.note('terminal kept by its host: "${record.name}" (${record.id}), from service generation ${record.instance}');
      var t = terminals.get(record.id);
      if (t == null) {
        t = new RuntimeTerminal(record.id, record.cwd, kept, 80, 24, journalBytes, handleTerminalEvent);
        var reached = unloaded.get(record.id);
        if (reached != null) t.replay.continueFrom(reached.cursor, reached.offset);
        unloaded.remove(record.id);
        terminals.set(record.id, t);
      } else t.backend = kept;
      t.state = "running";
      t.exitCode = 0;
      resetActivity(t, "idle");
      updateRecord(record, "running", 0, true);
      return t;
    }
    var last = hosts.lastScreen(record.id);
    if (last != null && last.exited) {
      if (record.state != "exited") ServiceLog.note('terminal "${record.name}" (${record.id}) ended while no service ran, exit code ${last.exitCode}');
      updateRecord(record, "exited", last.exitCode, false);
    } else if (record.state != "lost") {
      ServiceLog.note('terminal lost: "${record.name}" (${record.id}) was running in service generation ${record.instance}, and its host is gone');
      updateRecord(record, "lost", record.exitCode, false);
    }
    return null;
  }

  function updateRecord(record:TerminalRecord, state:String, exitCode:Int, adopted:Bool):Void {
    if (record.state == state && record.exitCode == exitCode && (!adopted || record.instance == instance)) return;
    var updated = copy(record);
    updated.state = state;
    updated.exitCode = exitCode;
    if (adopted) updated.instance = instance;
    updated.revision += 1;
    try save(updated) catch (_:Dynamic) {}
  }

  function isArchived(record:TerminalRecord, ?groupList:Array<WorkspaceGroup>):Bool
    return WorkspaceArchive.isItemArchived(record.archived, record.group, groupList == null ? groups() : groupList)
      || (isParentArchived != null && record.parentRef != null && isParentArchived(record.parentRef));

  /** Stops any live host/backend for an archived terminal while preserving its metadata, screen.bin and agent identity. */
  function stopArchivedRuntime(id:String, reason:String):Void {
    clearController(id);
    var t = terminals.get(id);
    var attached = false;
    if (t != null) {
      var backend = t.backend;
      if (backend != null) {
        attached = t.state == "running" || t.state == "starting";
        if (attached) {
          ServiceLog.note('terminal stopped because it was archived: ${id}');
          backend.kill();
        }
        backend.close();
        t.backend = null;
      }
      t.state = "exited";
      t.exitCode = 0;
      resetActivity(t, null);
      answerWaiting(t);
    }
    if (!attached && hosts.hostRuns(id)) hosts.end(id, reason);
  }

  /** Stops all running or lost terminals that are effectively archived under `groupList` (including via parentRef), preserving explicit child archive flags. */
  public function enforceArchived(?groupList:Array<WorkspaceGroup>):Void {
    var currentGroups = groupList == null ? groups() : groupList;
    var changed = false;
    var records = [for (r in catalog) r];
    for (record in records) {
      if (!isArchived(record, currentGroups)) continue;
      var t = terminals.get(record.id);
      var needsStop = record.state == "running" || record.state == "starting" || record.state == "lost"
        || (t != null && (t.state == "running" || t.state == "starting" || t.backend != null))
        || hosts.hostRuns(record.id);
      if (!needsStop) continue;
      stopArchivedRuntime(record.id, "the terminal or its group was archived");
      if (record.state != "exited") updateRecord(record, "exited", 0, false);
      changed = true;
    }
    if (changed) notifyChanges();
  }

  function knownGroup(id:String):Bool return WorkspaceProtocol.knownGroup(id, groups());
  function validName(name:String):Bool return WorkspaceTerminalProtocol.validName(name);
  static function validTheme(theme:Null<TerminalTheme>):Bool return theme == null
    || theme.foreground >= 0 && theme.foreground <= 0xffffff && theme.background >= 0 && theme.background <= 0xffffff;
  static function applyTheme(t:RuntimeTerminal, theme:Null<TerminalTheme>):Void {
    if (theme != null && t.state == "running" && t.backend != null) t.backend.theme(theme.foreground, theme.background);
  }
  static function validAgentProvider(provider:Null<String>):Bool return provider == null || ["codex", "claude", "pi", "antigravity", "opencode"].indexOf(provider) >= 0;
  function profile(record:TerminalRecord, launch:Null<AgentTerminalLaunch>, ?permissionMode:String):TerminalProfile {
    var env:Null<Map<String, String>> = null;
    var extra:Array<String> = launch == null ? [] : launch.arguments.copy();
    var bundle = harnessBundle;
    if (bundle != null) {
      var injected = bundle.forTerminal(record.agentProvider, workspaceId, record.id, permissionMode, record.model, record.effort);
      env = injected.env;
      if (injected.extraArgs.length > 0) extra = extra.concat(injected.extraArgs);
    } else if (workspaceId != null && workspaceId != "") {
      env = HarnessBundle.identityEnv(workspaceId, record.id, "terminal");
    }
    return record.agentProvider == null
      ? TerminalProfile.shell(record.cwd, env)
      : TerminalProfile.agent(record.agentProvider, record.cwd, extra, env);
  }
  /** How a provider terminal starts (which conversation it resumes); null for a shell. Records the choice in `record`. */
  function agentLaunch(record:TerminalRecord, restart:Bool):Null<AgentTerminalLaunch> {
    if (record.agentProvider == null) return null;
    var launch = AgentTerminalResume.plan(record, restart, AgentTerminalIdentity.folder(hosts.stateDirectory, record.id));
    record.agentSession = launch.session;
    return launch;
  }
  /** Starts the terminal's program in a host of its own; `prelude` is what its screen shows before the program starts. */
  function spawnBackend(record:TerminalRecord, columns:Int, rows:Int, agent:Null<AgentTerminalLaunch>, ?prelude:Bytes, ?permissionMode:String):HostedPtyBackend
    return hosts.spawn(record.id, profile(record, agent, permissionMode), columns, rows, record.name, prelude);
  function validRecord(r:TerminalRecord):Bool return r != null && validAgentProvider(r.agentProvider) && SessionLineage.validRef(r.parentRef) && r.id != null && r.id.length > 0
    && r.id.length <= 128 && validName(r.name) && knownGroup(r.group) && WorkspaceProtocol.validOrder(r.order) && r.cwd != null && r.cwd.length > 0 && r.cwd.length <= 1024 && r.instance != null
    && r.instance.length > 0 && r.instance.length <= 128 && r.revision > 0 && r.revision < Int64.make(
      0x7fffffff,
      0xffffffff
    ) &&[
      "starting",
      "running",
      "exited",
      "failed",
      "lost"
    ].indexOf(r.state) >= 0;
  /**
    A new terminal's place: after the terminals and groups already placed in `group`, so the tree lists it where it
    was made (a terminal with no place sorts by its id, a hash, among the others).
  **/
  function nextOrder(group:String, groupList:Array<WorkspaceGroup>):Int {
    var last = -1;
    for (record in catalog) if (record.group == group && record.order != null && record.order > last) last = record.order;
    for (g in groupList) if ((WorkspaceProtocol.isRoot(group) ? WorkspaceProtocol.isRoot(g.parent) : g.parent == group)
      && g.order != null && g.order > last) last = g.order;
    return last < 0 ? 0 : Std.int(Math.min(WorkspaceProtocol.MAX_ORDER, last + 1024));
  }
  function nextTerminalName():String {
    var used:Map<String, Bool> = [];
    for (record in catalog) used.set(record.name, true);
    var number = 1;
    while (used.exists("Terminal " + number)) number++;
    return "Terminal " + number;
  }

  static function resetActivity(t:RuntimeTerminal, value:Null<String>):Void {
    t.activity = value;
    t.lastOutputAt = 0.0;
    t.hookState = null;
    t.hookLogSize = 0;
    t.sessionLogSize = 0;
    t.nextHookCheckAt = 0.0;
    t.activityScanner.reset();
  }

  /** Syncs `record.agentSession` from the terminal's `sessions.log` whenever the provider reports a new conversation id. */
  function syncReportedAgentSession(t:RuntimeTerminal, force:Bool = false):Void {
    if (storageFailed || hosts.stateDirectory == null) return;
    var rec = catalog.get(t.id);
    if (rec == null || rec.agentProvider == null) return;
    var reported = AgentTerminalIdentity.readReported(AgentTerminalIdentity.folder(hosts.stateDirectory, t.id), force ? -1 : t.sessionLogSize);
    if (reported == null) return;
    t.sessionLogSize = reported.size;
    var session = reported.session;
    if (session != null && session != rec.agentSession && AgentTerminalResume.valid(session)) {
      var updated = copy(rec);
      updated.agentSession = session;
      updated.revision += 1;
      try save(updated) catch (_:Dynamic) {}
    }
  }

  function liveActivity(id:String, state:String):Null<String> {
    if (state != "running") return null;
    var t = terminals.get(id);
    if (t == null) return "idle";
    return t.state == "running" ? t.activity : null;
  }

  function copy(r:TerminalRecord):TerminalRecord return {
    id: r.id,
    name: r.name,
    group: r.group,
    cwd: r.cwd,
    instance: r.instance,
    state: r.state,
    exitCode: r.exitCode,
    // Every retained record can open a read-only view of its last screen. Opening must never spawn a replacement.
    available: true,
    revision: r.revision,
    workspaceRoot: root,
    agentProvider: r.agentProvider,
    order: r.order,
    agentSession: r.agentSession,
    archived: WorkspaceProtocol.archivedFlag(r.archived),
    parentRef: r.parentRef,
    activity: liveActivity(r.id, r.state),
    notifyParent: r.notifyParent,
    permissionMode: r.permissionMode,
    model: r.model,
    effort: r.effort
  };
  function archivedError(id:String):Null<RpcError> {
    var record = catalog.get(id);
    return record != null && isArchived(record) ? Remote(WorkspaceErrorCodes.TERMINAL_ARCHIVED, ARCHIVED_MESSAGE, false) : null;
  }

  function save(r:TerminalRecord):Void {
    if (storageFailed) throw "Terminal metadata storage unavailable";
    r.available = false;
    r.activity = null;
    try {
      if (persistence != null) persistence.saveTerminal(r);
    } catch (e:Dynamic) {
      storageFailed = true;
      throw e;
    }
    catalog.set(r.id, r);
  }
  /**
    The terminal's runtime: the one this service holds, else one made for a recorded terminal (an ended one let go, or
    one lost). A lost terminal whose host runs is taken back here, when a view opens it.
  **/
  function loaded(id:String):Null<RuntimeTerminal> {
    var t = terminals.get(id);
    if (t != null) return t;
    var found = catalog.get(id);
    if (found == null) return null;
    if (isArchived(found)) {
      if (hosts.hostRuns(id)) hosts.end(id, "the terminal is archived");
      if (found.state == "running" || found.state == "starting" || found.state == "lost")
        updateRecord(found, "exited", 0, false);
    } else if (found.state == "lost" || found.state == "running" || found.state == "starting") {
      t = adoptRecord(found);
      if (t != null) return t;
    }
    // adoptRecord may have replaced the record (an exit read from the last screen).
    var record:TerminalRecord = catalog.get(id);
    var last = hosts.lastScreen(id);
    t = new RuntimeTerminal(id, record.cwd, null, last == null ? 80 : last.columns, last == null ? 24 : last.rows, journalBytes, handleTerminalEvent);
    var reached = unloaded.get(id);
    if (reached != null) t.replay.continueFrom(reached.cursor, reached.offset);
    unloaded.remove(id);
    t.state = record.state;
    t.exitCode = record.exitCode;
    resetActivity(t, record.state == "running" ? "idle" : null);
    terminals.set(id, t);
    return t;
  }
  /** Lets go of the journal of every ended terminal that no view read for UNLOAD_SECONDS. */
  function unloadEnded(now:Float):Void {
    var toUnload:Null<Array<String>> = null;
    for (id => t in terminals) {
      if (t.state == "running" || t.state == "starting" || !catalog.exists(id) || t.waiting.length > 0
          || now - t.used < unloadSeconds || snapshotPages.holds(id)) continue;
      if (toUnload == null) toUnload = [];
      toUnload.push(id);
    }
    if (toUnload != null) {
      for (id in toUnload) {
        var t = terminals.get(id);
        if (t == null) continue;
        unloaded.set(id, {cursor: t.replay.endCursor, offset: t.replay.endOffset});
        if (t.backend != null) { t.backend.close(); t.backend = null; }
        terminals.remove(id);
      }
    }
  }
  /**
    Looks again at the lost terminals every ADOPT_RETRY_SECONDS, ADOPT_RETRIES times: one whose host runs (it was slow
    to answer, or this service lost its connection) is taken back, as a view opening it would.
  **/
  function readopt(now:Float):Void {
    if (adoptChecksLeft <= 0 || now < nextAdoptCheck) return;
    adoptChecksLeft--;
    nextAdoptCheck = now + ADOPT_RETRY_SECONDS;
    var lost:Null<Array<TerminalRecord>> = null;
    for (r in catalog) if (r.state == "lost") {
      if (lost == null) lost = [];
      lost.push(r);
    }
    if (lost != null) {
      var currentGroups = groups();
      for (record in lost) {
        if (isArchived(record, currentGroups)) {
          if (hosts.hostRuns(record.id)) hosts.end(record.id, "the terminal is archived");
          updateRecord(record, "exited", 0, false);
        } else if (hosts.hostRuns(record.id)) adoptRecord(record);
      }
    }
  }

  public function snapshot():TerminalCatalog {
    var records = [for (r in catalog) copy(r)];
    records.sort(function(a, b) return Reflect.compare(a.id, b.id));
    return {instance: instance, groups: groups(), terminals: records, next: null, workspaceRoot: root, agentProviders:["codex","claude","pi","antigravity","opencode"]};
  }
  function controller(id:String):Null<RpcConnection> {
    var owner = controllers.get(id);
    if (owner != null && !owner.isOpen()) {
      clearController(id);
      return null;
    }
    return owner;
  }
  function setController(id:String, connection:RpcConnection, key:Null<String>):Void {
    var previous = controllers.exists(id) ? holderName(controllerKeys.get(id)) : "nobody";
    if (controllers.get(id) != connection)
      ServiceLog.note('terminal $id: control goes to ${holderName(key)}, from $previous');
    controllers.set(id, connection);
    if (key == null) controllerKeys.remove(id); else controllerKeys.set(id, key);
  }
  /** Names a lease holder in the log: local or remote, and a short digest, because the key itself regains a lease. */
  static function holderName(key:Null<String>):String {
    if (key == null) return "a client without a key";
    var slash = key.indexOf("/");
    return (slash > 0 ? key.substr(0, slash) : "unscoped") + " client " + haxe.crypto.Sha256.encode(key).substr(0, 8);
  }
  function clearController(id:String):Void {
    var owner = controllers.get(id);
    if (owner != null)
      ServiceLog.note('terminal $id: ${holderName(controllerKeys.get(id))} ${owner.isOpen() ? "released control" : "disconnected and lost control"}');
    controllers.remove(id);
    controllerKeys.remove(id);
  }
  /** A client process is named by its scope (local or remote peer) and the key it sends; no key means unknown. */
  static function clientKey(scope:String, key:Null<String>):Null<String>
    return key == null || key == "" || key.length > 128 ? null : scope + "/" + key;
  /** The lease is held by another connection of the same client process: a replaced or leaked attachment. */
  function sameClient(id:String, key:Null<String>):Bool
    return key != null && controllerKeys.get(id) == key;
  function info(t:RuntimeTerminal, viewer:RpcConnection):TerminalInfo {
    var owner = controller(t.id);
    var record = catalog.get(t.id);
    return {
    id: t.id,
    name: record == null ? null : record.name,
    cwd: t.cwd,
    state: t.state,
    exitCode: t.exitCode,
    columns: t.columns,
    rows: t.rows,
    start: t.start,
    end: t.end,
    controller: owner == viewer,
    notifications: true,
    restartable: true,
    historyAvailable: t.state == "running" || hosts.hasLastScreen(t.id),
    agentProvider: record == null ? null : record.agentProvider,
    controlled: owner != null,
    archived: record == null ? null : WorkspaceProtocol.archivedFlag(record.archived),
    parentRef: record == null ? null : record.parentRef,
    activity: t.state == "running" ? t.activity : null
    };
  }
  function error(code:String):RpcError return Remote(code, code, false);
  function valid(workspace:String, instance:String, id:String):Bool return workspace == this.workspace
    && instance == this.instance && id != null && id.length > 0 && id.length <= 128;
  function size(columns:Int, rows:Int):Bool return columns >= 1 && columns <= 512 && rows >= 1 && rows <= 256;

  /** Answers `request` with `history` and `screen`, the terminal as it is at the end of its journal. */
  function answerSnapshot(t:RuntimeTerminal, request:WaitingSnapshot, history:Bytes, screen:Bytes):Void {
    if (!request.connection.isOpen()) return;
    var data = screen, historyBytes = 0;
    if (request.token == 0 && request.history && history.length > 0) {
      // A view on a slow link asks for the recent rows only (TerminalSnapshotQuery.historyLimit).
      var part = request.historyLimit > 0 ? Emulator.recentHistory(history, request.historyLimit) : history;
      if (part == null) part = Bytes.alloc(0);
      data = Bytes.alloc(part.length + screen.length);
      data.blit(0, part, 0, part.length);
      data.blit(part.length, screen, 0, screen.length);
      historyBytes = part.length;
    }
    var current = info(t, request.connection);
    // The view goes on by replay from endCursor: output after this screen must start a new record, not grow the last one.
    t.replay.seal();
    // Older clients ask for the whole snapshot in one reply, which a large grid's does not fit.
    try request.context.respond(request.token < 0 ? {terminal: current, data: data, cursor: t.replay.endCursor}
      : snapshotPages.start(request.connection, t.id, data, current, t.replay.endCursor, Sys.time(), historyBytes,
        request.scope == "local" ? TerminalSnapshotPages.LOCAL_PAGE_BYTES : TerminalSnapshotPages.PAGE_BYTES))
    catch (failure:Dynamic) {
      ServiceLog.note('terminal ${t.id}: a screen could not be sent to a view (${Std.string(failure)})');
      request.context.fail(error("snapshot_unavailable"));
    }
  }

  /**
    What a restarted terminal's new host shows before its program starts: the earlier program's history and last
    screen, both in scrollback, then `note` in scrollback too. The old screen moves into scrollback before a fresh
    shell's startup code can clear it, and so does the note: a Windows ConPTY starts by clearing the visible page, which
    would erase a note left on it. The new program gets a blank page.
  **/
  static function restartPrelude(last:Null<TerminalHostProtocol.TerminalScreen>, columns:Int, rows:Int, note:String):Bytes {
    var boundary = new StringBuf();
    boundary.add('\033[${rows};1H');
    for (_ in 0...rows) boundary.add("\r\n");
    boundary.add("\033[H" + note);
    boundary.add('\033[${rows};1H\r\n\033[H');
    var separator = Bytes.ofString(boundary.toString());
    if (last == null || last.screen.length == 0) return separator;
    var emulator = Emulator.open(last.columns, last.rows, TerminalHostProtocol.SCROLLBACK_ROWS, "xterm-256color", false);
    try {
      // As a view applies a snapshot: the history, then the exact screen.
      emulator.feed(last.history);
      emulator.takeReplies();
      emulator.restoreScreenSnapshot(last.screen);
      if (emulator.columns() != columns || emulator.rows() != rows) emulator.resize(columns, rows);
      emulator.feed(separator);
      emulator.takeReplies();
      var prelude = emulator.historySnapshot();
      emulator.close();
      return prelude;
    } catch (failure:Dynamic) {
      emulator.close();
      ServiceLog.note('the last screen could not be carried into the restarted terminal: ${Std.string(failure)}');
      return separator;
    }
  }

  /**
    Answers a view's snapshot of a terminal no host shows: from the last screen its host kept, or a blank screen of its
    size when none was kept.
  **/
  function answerFromLastScreen(t:RuntimeTerminal, request:WaitingSnapshot):Void {
    var last = hosts.lastScreen(t.id);
    if (last != null && last.screen.length > 0) {
      answerSnapshot(t, request, last.history, last.screen);
      return;
    }
    try {
      var blank = Emulator.open(t.columns, t.rows, 0, "xterm-256color", false);
      var screen = blank.screenSnapshot();
      blank.close();
      answerSnapshot(t, request, Bytes.alloc(0), screen);
    } catch (failure:Dynamic) {
      ServiceLog.note('terminal ${t.id}: no screen could be made for a view (${Std.string(failure)})');
      request.context.fail(error("snapshot_unavailable"));
    }
  }

  /** Answers the views waiting for a terminal whose host will not send its screen any more. */
  function answerWaiting(t:RuntimeTerminal):Void {
    t.history = null;
    if (t.waiting.length == 0) return;
    var waiting = t.waiting.copy();
    t.waiting.truncate(0);
    for (request in waiting) answerFromLastScreen(t, request);
  }

  public function bind(connection:RpcConnection, capabilities:Array<String>, ?scope:String):Void {
    if (scope == null) scope = "";
    var read = capabilities.indexOf(WorkspaceTerminalProtocol.READ) >= 0;
    var control = capabilities.indexOf(WorkspaceTerminalProtocol.CONTROL) >= 0;
    var catalogGrant = capabilities.indexOf(WorkspaceTerminalProtocol.CATALOG) >= 0;
    connection.register(WorkspaceTerminalProtocol.LIST, function(r, c) {
      if (!read || !catalogGrant) {
        c.fail(error("unauthorized"));
        return;
      }
      if (r.workspace != workspace || r.instance != instance) {
        c.fail(error("invalid_request"));
        return;
      }
      if (storageFailed) {
        c.fail(error("storage_unavailable"));
        return;
      }
      if (r.after != null && r.after.length > 128) {
        c.fail(error("invalid_request"));
        return;
      }
      var ids = [for (id in catalog.keys()) id];
      ids.sort(Reflect.compare);
      var records:Array<TerminalRecord> = [];
      var more = false;
      for (id in ids) if (r.after == null || Reflect.compare(id, r.after) > 0) {
        if (records.length == WorkspaceTerminalProtocol.CATALOG_PAGE_LIMIT) {
          more = true;
          break;
        }
        records.push(copy(catalog.get(id)));
      }
      c.respond({
        instance: instance,
        groups: groups(),
        terminals: records,
        next: more ? records[records.length - 1].id : null,
        workspaceRoot: root,
        agentProviders: ["codex","claude","pi","antigravity","opencode"]
      }
      );
    }
    );
    connection.register(WorkspaceTerminalProtocol.RENAME, function(r, c) {
      if (!control || !catalogGrant) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id) || !validName(r.name) || !knownGroup(r.group) || !WorkspaceProtocol.validOrder(r.order) || !SessionLineage.validPatch(r.parentRef)) {
        c.fail(error("invalid_request"));
        return;
      }
      var old = catalog.get(r.id);
      if (old == null) {
        c.fail(error("unknown_terminal"));
        return;
      }
      if (old.revision != r.expectedRevision || old.revision >= Int64.make(0x7fffffff, 0xfffffffe)) {
        c.fail(error("stale_revision"));
        return;
      }
      var nextParentRef = SessionLineage.applyPatch(old.parentRef, r.parentRef);
      if (r.archived == false && isParentArchived != null && nextParentRef != null && isParentArchived(nextParentRef)) {
        c.fail(Remote(WorkspaceErrorCodes.PARENT_ARCHIVED, "Parent session is archived; unarchive it first", false));
        return;
      }
      var wasArchived = isArchived(old);
      var updated = copy(old);
      updated.name = StringTools.trim(r.name);
      updated.group = r.group;
      if (r.order != null) updated.order = r.order;
      if (r.archived != null) updated.archived = WorkspaceProtocol.archivedFlag(r.archived);
      updated.parentRef = nextParentRef;
      var nowArchived = isArchived(updated);
      if (nowArchived && updated.state != "exited") {
        updated.state = "exited";
        updated.exitCode = 0;
      }
      updated.revision += 1;
      try {
        save(updated);
      } catch (_:Dynamic) {
        c.fail(Remote("storage_failed", "Terminal metadata requires recovery", true));
        return;
      }
      if (nowArchived) {
        try stopArchivedRuntime(updated.id, "the terminal was archived")
        catch (e:Dynamic) ServiceLog.note('terminal archive teardown failed for ${updated.id}: ' + Std.string(e));
        if (r.archived == true && old.archived != true && onTerminalArchived != null)
          try onTerminalArchived(updated.id)
          catch (e:Dynamic) ServiceLog.note('terminal cascade-archive callback failed for ${updated.id}: ' + Std.string(e));
        else if (!wasArchived && onTerminalClosed != null)
          try onTerminalClosed(updated.id)
          catch (e:Dynamic) ServiceLog.note('terminal cascade-stop callback failed for ${updated.id}: ' + Std.string(e));
      }
      notifyChanges();
      c.respond(copy(updated));
    }
    );
    connection.register(WorkspaceTerminalProtocol.FORGET, function(r, c) {
      if (!control || !catalogGrant) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id)) {
        c.fail(error("invalid_request"));
        return;
      }
      var existing = catalog.get(r.id);
      if (existing != null &&(existing.instance != r.resourceInstance || existing.revision != r.expectedRevision)) {
        c.fail(error("stale_revision"));
        return;
      }
      var t = terminals.get(r.id);
      if (t != null && t.state == "running" && r.terminate != true) {
        c.fail(error("terminal_running"));
        return;
      }
      try {
        if (storageFailed) throw "Terminal metadata storage unavailable";
        var attached = false;
        var runtime = t;
        if (runtime != null) {
          var backend = runtime.backend;
          if (backend != null) {
            attached = runtime.state == "running";
            if (attached) {
              ServiceLog.note('terminal closed by a client while running: ${r.id}');
              backend.kill();
            }
            backend.close();
            runtime.backend = null;
            runtime.state = "exited";
            resetActivity(runtime, null);
          }
        }
        if (persistence != null) persistence.removeTerminal(r.id);
        catalog.remove(r.id);
        unloaded.remove(r.id);
        // The record is gone, so must its host be, also one this service is not attached to (lost, or not answered yet).
        if (!attached) hosts.end(r.id, "the terminal was removed");
        hosts.forget(r.id);
        AgentTerminalIdentity.remove(AgentTerminalIdentity.folder(hosts.stateDirectory, r.id));
      } catch (_:Dynamic) {
        storageFailed = true;
        c.fail(Remote("storage_failed", "Terminal metadata requires recovery", true)
        );
        return;
      }
      if (t != null) {
        for (request in t.waiting) request.context.fail(error("unknown_terminal"));
        terminals.remove(r.id);
      }
      clearController(r.id);
      notifyChanges();
      if (onTerminalClosed != null) try onTerminalClosed(r.id) catch (e:Dynamic) ServiceLog.note('terminal cascade-stop callback failed for ${r.id}: ' + Std.string(e));
      c.respond({workspace: r.workspace, instance: r.instance, id: r.id}
      );
    }
    );
    // Input sequence is per authenticated connection, never a persisted global client counter.
    var inputSequence:Map<String, Int> = [];
    // Remembers the scoped client key for this connection so RESTART preserves lease ownership identity.
    var connectionClientKey:Null<String> = null;
    connection.register(WorkspaceTerminalProtocol.UNWATCH, function(r, c) {
      if (!read) { c.fail(error("unauthorized")); return; }
      if (!valid(r.workspace, r.instance, r.id)) { c.fail(error("invalid_request")); return; }
      var keep = 0;
      for (i in 0...watchers.length) {
        var watch = watchers[i];
        if (watch.connection != connection || watch.id != r.id) {
          if (keep != i) watchers[keep] = watch;
          keep++;
        }
      }
      if (keep < watchers.length) watchers.truncate(keep);
      c.respond(r);
    });
    connection.register(WorkspaceTerminalProtocol.OPEN, function(r, c) {
      if (!read ||(r.create && !control)) {
        c.fail(error("unauthorized"));
        return;
      }
      if ((r.group != null || r.directory != null) && capabilities.indexOf(WorkspaceProtocol.TREE) < 0) { c.fail(error("unsupported")); return; }
      if (!valid(r.workspace, r.instance, r.id) || !size(r.columns, r.rows) || !validTheme(r.theme) || !validAgentProvider(r.agentProvider)
          || !SessionLineage.validRef(r.parentRef) || (r.name != null && !validName(r.name))
          || (r.agentSession != null && (r.agentProvider == null || !AgentTerminalResume.valid(r.agentSession)))) {
        c.fail(error("invalid_request"));
        return;
      }
      var archOpen = archivedError(r.id);
      if (archOpen != null) { c.fail(archOpen); return; }
      var t = r.create ? terminals.get(r.id) : loaded(r.id);
      // The last screen of a failed start that a view loaded does not answer its Retry.
      if (r.create && t != null && t.state == "failed" && t.backend == null) {
        terminals.remove(r.id);
        t = null;
      }
      if (t == null) {
        if (!r.create) {
          c.fail(error("unknown_terminal"));
          return;
        }
        // A terminal whose start failed is started again from its record (the view's Retry); any other is not made twice.
        var failedStart = catalog.get(r.id);
        if (failedStart != null && failedStart.state != "failed") {
          c.fail(error("terminal_unavailable"));
          return;
        }
        if (storageFailed) {
          c.fail(error("storage_unavailable"));
          return;
        }
        var record:TerminalRecord;
        if (failedStart != null) {
          record = copy(failedStart);
          record.instance = instance;
          record.state = "starting";
          record.revision += 1;
        } else {
          var catalogCount = 0;
          for (_ in catalog) catalogCount++;
          if (catalogCount >= 256) {
            c.fail(error("catalog_limit"));
            return;
          }
          var groupList = groups();
          // Without a group the terminal goes to the workspace root.
          var selectedGroup = r.group != null ? r.group : WorkspaceProtocol.ROOT_GROUP;
          if (!knownGroup(selectedGroup)) { c.fail(error("unknown_group")); return; }
          if (WorkspaceArchive.isGroupArchived(selectedGroup, groupList)) {
            c.fail(Remote(WorkspaceErrorCodes.GROUP_ARCHIVED, GROUP_ARCHIVED_MESSAGE, false));
            return;
          }
          if (r.parentRef != null && isParentArchived != null && isParentArchived(r.parentRef)) {
            c.fail(Remote(WorkspaceErrorCodes.PARENT_ARCHIVED, "Parent session is archived; unarchive it first", false));
            return;
          }
          // The explicit directory, else the group's or nearest ancestor's folder, else the root (ADR 0006).
          var chosen = new WorkspaceDirectories(root).forSession(groupList, selectedGroup, r.directory);
          if (chosen.path == null) { c.fail(Remote("invalid_directory", chosen.error, false)); return; }
          var resolvedPerm = r.permissionMode != null && StringTools.trim(r.permissionMode) != ""
            ? StringTools.trim(r.permissionMode)
            : (r.agentProvider != null ? workspace.service.DispatchPermissions.DEFAULT_TIER : null);
          var resolvedModel = r.model != null && StringTools.trim(r.model) != "" ? StringTools.trim(r.model) : null;
          var resolvedEffort = r.effort != null && StringTools.trim(r.effort) != "" ? StringTools.trim(r.effort) : null;
          record = {
            id: r.id,
            name: r.name != null ? StringTools.trim(r.name) : r.agentProvider == null ? nextTerminalName() : (switch (r.agentProvider) {
              case "claude": "Claude Code";
              case "codex": "Codex";
              case "antigravity": "Antigravity";
              case "opencode": "OpenCode";
              default: "Pi";
            }) + " · Terminal",
            group: selectedGroup,
            cwd : chosen.path,
            workspaceRoot: root,
            instance : instance,
            state : "starting",
            exitCode : 0,
            available : false,
            revision : 1,
            agentProvider: r.agentProvider,
            agentSession: r.agentSession,
            order: nextOrder(selectedGroup, groupList),
            parentRef: r.parentRef,
            notifyParent: r.notifyParent,
            permissionMode: resolvedPerm,
            model: resolvedModel,
            effort: resolvedEffort
          };
        }
        var agent:Null<AgentTerminalLaunch> = null;
        try agent = agentLaunch(record, false) catch (_:Dynamic) {}
        try {
          save(record);
        } catch (_:Dynamic) {
          c.fail(Remote("storage_failed", "Terminal creation requires recovery", true)
          );
          return;
        }
        var created:RuntimeTerminal;
        try {
          created = new RuntimeTerminal(r.id, record.cwd, spawnBackend(record, r.columns, r.rows, agent, null, record.permissionMode), r.columns, r.rows, journalBytes, handleTerminalEvent);
        } catch (cause:Dynamic) {
          ServiceLog.note('terminal host could not start for ${r.id}: ${Std.string(cause)}');
          var failed = copy(record);
          failed.state = "failed";
          failed.revision += 1;
          try save(failed) catch (_:Dynamic) {
          }
          c.fail(Remote(storageFailed ? "storage_failed" : "terminal_spawn_failed", "Terminal creation failed: " + Std.string(cause), storageFailed)
          );
          return;
        }
        var running = copy(record);
        running.state = "running";
        running.revision += 1;
        try save(running) catch (_:Dynamic) {
          created.backend.kill();
          created.backend.close();
          c.fail(Remote("storage_failed", "Terminal creation requires recovery", true)
          );
          return;
        }
        t = created;
        terminals.set(r.id, created);
        ServiceLog.note('terminal started: "${running.name}" (${r.id})');
      }
      t.used = Sys.time();
      var openKey = clientKey(scope, r.clientKey);
      if (openKey != null) connectionClientKey = openKey;
      var previousOwner = controller(r.id);
      if (r.noControl != true && control && t.state == "running" && (previousOwner == null || previousOwner == connection || sameClient(r.id, openKey))) { setController(r.id, connection, openKey); inputSequence.remove(r.id); }
      var openingTheme:Null<TerminalTheme> = r.theme;
      if (openingTheme != null && controller(r.id) == connection)
        applyTheme(t, openingTheme);
      var paced = r.watch == true && r.paced == true;
      if (r.watch == true) {
        var watch = Lambda.find(watchers, function(w) return w.connection == connection && w.id == r.id);
        var currentStamp = changeStamp(t, connection);
        var currentControl = controlStamp(t, connection);
        if (watch == null) watchers.push({connection:connection, id:r.id, stamp:currentStamp, controlStamp:currentControl, paced:paced, notified:false, notifiedAt:0.0});
        else { watch.stamp = currentStamp; watch.controlStamp = currentControl; watch.paced = paced; watch.notified = false; }
      }
      if (controller(r.id) != previousOwner) notifyChanges();
      var opened = info(t, connection);
      // Only a watching view that asked is paced; the answer tells it the service keeps its side.
      if (paced) opened.paced = true;
      c.respond(opened);
    }
    );
    connection.register(WorkspaceTerminalProtocol.REPLAY, function(r, c) {
      if (!read) { c.fail(error("unauthorized")); return; }
      if (!valid(r.workspace, r.instance, r.id)) { c.fail(error("invalid_request")); return; }
      var t = terminals.get(r.id);
      // An ended terminal whose runtime was let go (unloadEnded): the view takes a snapshot, which loads it again.
      if (t == null && unloaded.exists(r.id) && catalog.exists(r.id)) { c.fail(error("replay_gap")); return; }
      if (t == null) { c.fail(error("unknown_terminal")); return; }
      t.used = Sys.time();
      acknowledge(connection, r.id);
      if (r.cursor < t.replay.startCursor) { c.fail(error("replay_gap")); return; }
      if (r.cursor < 0 || r.cursor > t.replay.endCursor) { c.fail(error("invalid_offset")); return; }
      var batch = t.replay.read(r.cursor);
      c.respond({terminal:info(t, connection), events:batch.events, next:batch.next, end:t.replay.endCursor});
    });
    connection.register(WorkspaceTerminalProtocol.SNAPSHOT, function(r, c) {
      if (!read) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id)) {
        c.fail(error("invalid_request"));
        return;
      }
      var t = loaded(r.id);
      if (t == null) {
        c.fail(error("unknown_terminal"));
        return;
      }
      t.used = Sys.time();
      acknowledge(connection, r.id);
      var token:Int = r.token == null ? -1 : r.token;
      if (token > 0) {
        var page = snapshotPages.next(connection, t.id, token, r.offset == null ? 0 : r.offset, Sys.time());
        if (page == null) c.fail(error("snapshot_expired"));
        else c.respond(page);
        return;
      }
      var request:WaitingSnapshot = {connection: connection, context: c, token: token, history: r.history == true,
        historyLimit: r.historyLimit == null ? 0 : r.historyLimit, scope: scope};
      var backend = t.backend;
      if (t.state != "running" || backend == null) {
        answerFromLastScreen(t, request);
        return;
      }
      // The host's screen, in order with its output: answered when it arrives (poll).
      t.waiting.push(request);
      backend.requestSnapshot();
    });
    connection.register(WorkspaceTerminalProtocol.SET_CONTROL, function(r, c) {
      if (!read || !control) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id)) {
        c.fail(error("invalid_request"));
        return;
      }
      var archCtrl = archivedError(r.id);
      if (archCtrl != null) { c.fail(archCtrl); return; }
      var t = loaded(r.id);
      if (t == null) {
        c.fail(error("unknown_terminal"));
        return;
      }
      if (t.state != "running") { c.respond(info(t, connection)); return; }
      var owner = controller(r.id);
      if (r.claim) {
        var claimKey = clientKey(scope, r.clientKey);
        if (claimKey != null) connectionClientKey = claimKey;
        if (owner == null || owner == connection || r.takeover || sameClient(r.id, claimKey)) { setController(r.id, connection, claimKey); inputSequence.remove(r.id); }
      } else if (owner == connection) {
        clearController(r.id);
      }
      if (controller(r.id) != owner) notifyChanges();
      c.respond(info(t, connection));
    }
    );
    connection.register(WorkspaceTerminalProtocol.INPUT, function(r, c) {
      if (!control) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id) || r.data == null || r.data.length > 65536 || r.sequence < 1) {
        c.fail(error("invalid_request"));
        return;
      }
      var archInput = archivedError(r.id);
      if (archInput != null) { c.fail(archInput); return; }
      var t = terminals.get(r.id);
      if (t == null || t.state != "running" || t.backend == null) {
        c.fail(error("terminal_not_running"));
        return;
      }
      if (r.dispatch != true) {
        if (controller(r.id) != connection) {
          c.fail(error("terminal_controlled"));
          return;
        }
        var previous = inputSequence.get(r.id);
        // A prior write in this controller lease threw: fence any already-pipelined INPUT calls behind it so a later
        // chunk cannot land in the PTY over a gap. Cleared when control is re-established (setController).
        if (previous == -1) {
          c.fail(Remote("input_failed", "Input delivery is uncertain", true));
          return;
        }
        // Numbering starts again whenever control is given (setController): a client numbers its input per view, and a
        // new view, a reconnect or a restarted terminal starts its own count. After the first input, each must follow on.
        if (previous != null && r.sequence != previous + 1) {
          c.fail(error("input_sequence"));
          return;
        }
        // Reserve before writing: an exception can have delivered a prefix. Never repeat input.
        inputSequence.set(r.id, r.sequence);
      }
      try {
        t.backend.write(r.data);
        if (t.activity == "attention") {
          t.activity = "idle";
          if (t.hookState == "waiting") t.hookState = null;
          notifyChanges();
        }
        c.respond(info(t, connection));
      } catch (_:Dynamic) {
        if (r.dispatch != true) inputSequence.set(r.id, -1);
        c.fail(Remote("input_failed", "Input delivery is uncertain", true)
        );
      }
    }
    );
    connection.register(WorkspaceTerminalProtocol.RESIZE, function(r, c) {
      if (!control) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id) || !size(r.columns, r.rows) || !validTheme(r.theme)) {
        c.fail(error("invalid_request"));
        return;
      }
      var archResize = archivedError(r.id);
      if (archResize != null) { c.fail(archResize); return; }
      var t = terminals.get(r.id);
      if (t == null) {
        c.fail(error("unknown_terminal"));
        return;
      }
      if (controller(r.id) != connection) {
        c.fail(error("terminal_controlled"));
        return;
      }
      try {
        var resizedTheme:Null<TerminalTheme> = r.theme;
        applyTheme(t, resizedTheme);
        if (t.columns != r.columns || t.rows != r.rows) {
          if (t.state == "running" && t.backend != null) t.backend.resize(r.columns, r.rows);
          t.replay.geometry(r.columns, r.rows);
          t.columns = r.columns;
          t.rows = r.rows;
        }
        c.respond(info(t, connection));
      } catch (_:Dynamic) {
        c.fail(error("resize_failed"));
      }
    }
    );
    connection.register(WorkspaceTerminalProtocol.TERMINATE, function(r, c) {
      if (!control) {
        c.fail(error("unauthorized"));
        return;
      }
      if (!valid(r.workspace, r.instance, r.id)) {
        c.fail(error("invalid_request"));
        return;
      }
      var t = loaded(r.id);
      if (t == null) {
        c.fail(error("unknown_terminal"));
        return;
      }
      var owner = controller(r.id);
      if (r.dispatch != true && owner != null && owner != connection) {
        c.fail(error("terminal_controlled"));
        return;
      }
      if (t.state == "running" && t.backend != null) {
        ServiceLog.note('terminal asked to end by a client: ${r.id}');
        t.backend.kill();
      }
      if (onTerminalClosed != null) try onTerminalClosed(r.id) catch (e:Dynamic) ServiceLog.note('terminal cascade-stop callback failed for ${r.id}: ' + Std.string(e));
      c.respond(info(t, connection));
    }
    );
    connection.register(WorkspaceTerminalProtocol.RESTART, function(r, c) {
      if (!read || !control) { c.fail(error("unauthorized")); return; }
      if (!valid(r.workspace, r.instance, r.id) || !validTheme(r.theme)) { c.fail(error("invalid_request")); return; }
      var record = catalog.get(r.id);
      if (record == null) { c.fail(error("unknown_terminal")); return; }
      var archRestart = archivedError(r.id);
      if (archRestart != null) { c.fail(archRestart); return; }
      var t = terminals.get(r.id);
      if (record.state == "running" || record.state == "starting" || t != null && t.state == "running") {
        c.fail(error("terminal_running")); return;
      }
      if (storageFailed) { c.fail(error("storage_unavailable")); return; }
      // The host of a program that ended may not have gone yet; it keeps nothing but the last screen it wrote.
      if (record.state == "exited" || t != null && t.state == "exited") hosts.endExited(r.id);
      // A host that still runs keeps its program: the terminal is taken back, never restarted over it.
      if (hosts.hostRuns(r.id)) {
        var kept = adoptRecord(record);
        if (kept == null) { c.fail(error("terminal_running")); return; }
        ServiceLog.note('terminal ${r.id}: Restart found its host running; the terminal was taken back instead');
        var adoptKey = connectionClientKey != null ? connectionClientKey : (controller(r.id) == connection ? controllerKeys.get(r.id) : null);
        { setController(r.id, connection, adoptKey); inputSequence.remove(r.id); }
        notifyChanges();
        c.respond(info(kept, connection));
        return;
      }
      try {
        if (t == null) t = loaded(r.id);
        if (t == null) throw "Unknown terminal";
        var starting = copy(record);
        var agent = agentLaunch(starting, true);
        var prelude = restartPrelude(hosts.lastScreen(r.id), t.columns, t.rows,
          agent == null ? "── Shell restarted ──" : agent.note);
        starting.instance = instance; starting.state = "starting"; starting.exitCode = 0; starting.revision += 1;
        save(starting);
        if (t.backend != null) t.backend.close();
        t.backend = spawnBackend(starting, t.columns, t.rows, agent, prelude, starting.permissionMode);
        // Views take the new host's screen: it starts from the prelude (which begins with a reset), and holds what the new
        // program writes before this service is attached to the host, which no output event carries. The journal skips one
        // so every view, also one that had read all of the ended program's output, finds a gap and asks for that screen.
        t.replay.continueFrom(t.replay.endCursor + 1, t.replay.endOffset);
        var restartingTheme:Null<TerminalTheme> = r.theme;
        t.state = "running"; t.exitCode = 0;
        resetActivity(t, "idle");
        applyTheme(t, restartingTheme);
        var running = copy(starting); running.state = "running"; running.revision += 1;
        save(running);
        var restartKey = connectionClientKey != null ? connectionClientKey : (controller(r.id) == connection ? controllerKeys.get(r.id) : null);
        { setController(r.id, connection, restartKey); inputSequence.remove(r.id); }
        notifyChanges();
        c.respond(info(t, connection));
      } catch (failure:Dynamic) {
        ServiceLog.note('terminal ${r.id} could not be restarted: ${Std.string(failure)}');
        if (t != null) {
          if (t.backend != null) t.backend.close();
          t.backend = null; t.state = "failed"; resetActivity(t, null);
          var current = catalog.get(r.id);
          var failed = copy(current == null ? record : current); failed.state = "failed"; failed.revision += 1;
          try save(failed) catch (_:Dynamic) {}
        }
        c.fail(Remote("terminal_restart_failed", "Could not restart shell; its last screen was kept", true));
      }
    });
  }
  // Replay remains authoritative. Invalidation is coalesced once per terminal per daemon tick.
  function controlStamp(t:RuntimeTerminal, connection:RpcConnection):String {
    var owner = controller(t.id);
    return (owner == connection) + ":" + (owner != null);
  }
  function changeStamp(t:RuntimeTerminal, connection:RpcConnection):String {
    var record = catalog.get(t.id);
    // endOffset too: output can grow the newest journal record without a new cursor (TerminalReplayLog.output).
    return Std.string(t.replay.endCursor) + ":" + Std.string(t.replay.endOffset) + ":" + Std.string(t.replay.startCursor) + ":" + t.state + ":" + t.exitCode + ":"
      + (t.state == "running" && t.activity != null ? t.activity : "") + ":"
      + controlStamp(t, connection) + ":"
      + (record == null ? "" : Std.string(record.revision));
  }
  /** A REPLAY or SNAPSHOT from a paced view answers its last CHANGED. */
  function acknowledge(connection:RpcConnection, id:String):Void {
    for (watch in watchers)
      if (watch.connection == connection && watch.id == id) watch.notified = false;
  }
  function notifyChanges():Void {
    if (watchers.length == 0) return;
    var now = clock();
    var toNotify:Null<Array<{connection:RpcConnection, id:String}>> = null;
    var keep = 0;
    for (i in 0...watchers.length) {
      var watch = watchers[i];
      var connection = watch.connection;
      if (!connection.isOpen()) continue;
      var t = terminals.get(watch.id);
      // Letting go of an ended terminal changes nothing a view shows: its watch stays, quiet.
      if (t == null && unloaded.exists(watch.id)) {
        if (keep != i) watchers[keep] = watch;
        keep++;
        continue;
      }
      var stamp = t == null ? "missing" : changeStamp(t, connection);
      if (stamp == watch.stamp) {
        if (keep != i) watchers[keep] = watch;
        keep++;
        continue;
      }
      var controlNow = t == null ? "missing" : controlStamp(t, connection);
      var controlChanged = controlNow != watch.controlStamp;
      // One unanswered CHANGED per view, except control ownership transitions which must repaint immediately.
      if (watch.paced && !controlChanged && watch.notified && now >= watch.notifiedAt && now - watch.notifiedAt < PACED_RENOTIFY_SECONDS) {
        if (keep != i) watchers[keep] = watch;
        keep++;
        continue;
      }
      watch.stamp = stamp;
      watch.controlStamp = controlNow;
      watch.notified = true;
      watch.notifiedAt = now;
      if (toNotify == null) toNotify = [];
      toNotify.push({connection: connection, id: watch.id});
      if (t != null) {
        if (keep != i) watchers[keep] = watch;
        keep++;
      }
    }
    if (keep < watchers.length) watchers.truncate(keep);
    if (toNotify != null) {
      for (item in toNotify)
        if (item.connection.isOpen())
          item.connection.notify(WorkspaceTerminalProtocol.CHANGED,
            {workspace:workspace, instance:instance, id:item.id}, WorkspaceTerminalProtocol.encodeChange);
    }
  }
  function handleTerminalEvent(t:RuntimeTerminal, event:TerminalEvent):Void {
    if (event.kind == "output") {
      t.replay.output(event.data, event.length);
      if (event.length > 0 && t.state == "running") {
        t.lastOutputAt = clock();
        if (t.activityScanner.scan(event.data, event.length)) {
          t.activity = "attention";
        } else if (t.activity != "attention") {
          t.activity = "busy";
        }
      }
    } else if (event.kind == "status") {
      t.state = event.state;
      t.exitCode = event.exitCode;
      if (t.state != "running") resetActivity(t, null);
    } else if (event.kind == "geometry") {
      // The size of the host's screen (see HostedPtyBackend.pollEvents).
      if (event.columns != t.columns || event.rows != t.rows) {
        t.replay.geometry(event.columns, event.rows);
        t.columns = event.columns;
        t.rows = event.rows;
      }
    } else if (event.kind == "reset") {
      // A new connection to the host: what came before is not continued by what follows. Views behind this point
      // find a gap and take the host's screen.
      t.replay.cut();
      t.activityScanner.reset();
    } else if (event.kind == "history") {
      t.history = event.data;
    } else if (event.kind == "snapshot") {
      var rawHistory = t.history;
      t.history = null;
      if (t.waiting.length > 0) {
        var history = rawHistory == null ? Bytes.alloc(0) : rawHistory;
        var waiting = t.waiting.copy();
        t.waiting.truncate(0);
        for (request in waiting) answerSnapshot(t, request, history, event.data);
      }
    }
  }
  public function poll():Void {
    var closedControllers:Null<Array<String>> = null;
    for (id => owner in controllers) {
      if (!owner.isOpen()) {
        if (closedControllers == null) closedControllers = [];
        closedControllers.push(id);
      }
    }
    if (closedControllers != null) for (id in closedControllers) clearController(id);
    var now = clock();
    snapshotPages.prune(now);
    for (t in terminals) {
      // A view that stopped waiting (its call expired or its connection closed) is not answered.
      if (t.waiting.length > 0) {
        var keep = 0;
        for (i in 0...t.waiting.length) {
          var request = t.waiting[i];
          if (request.connection.isOpen() && !request.context.isCancelled()) {
            if (keep != i) t.waiting[keep] = request;
            keep++;
          }
        }
        if (keep < t.waiting.length) t.waiting.truncate(keep);
      }
      var backend = t.backend;
      if (t.state != "running" || backend == null) continue;
      try backend.pollEvents(t.onEvent) catch (failure:Dynamic) {
        // The fault is this service's: the program is not ended for it. The host keeps it and it is taken back later.
        ServiceLog.note('terminal ${t.id}: reading from its host failed in this service (${Std.string(failure)}); the host keeps the program');
        t.state = "lost";
        resetActivity(t, null);
        adoptChecksLeft = ADOPT_RETRIES;
        nextAdoptCheck = clock() + ADOPT_RETRY_SECONDS;
      }
      if (t.state != "running") {
        syncReportedAgentSession(t, true);
        ServiceLog.note('terminal ended: ${t.id} is ${t.state}, exit code ${t.exitCode}');
        resetActivity(t, null);
        backend.close();
        t.backend = null;
        answerWaiting(t);
      } else {
        var rec = catalog.get(t.id);
        if (rec != null && rec.agentProvider != null && hosts.stateDirectory != null && now >= t.nextHookCheckAt) {
          t.nextHookCheckAt = now + HOOK_CHECK_SECONDS;
          var hook = AgentTerminalIdentity.readActivity(AgentTerminalIdentity.folder(hosts.stateDirectory, t.id), t.hookLogSize);
          if (hook != null) {
            t.hookLogSize = hook.size;
            t.hookState = hook.state;
            if (hook.state == "working") {
              t.activity = "busy";
              t.lastOutputAt = now;
            } else if (hook.state == "waiting") {
              t.activity = "attention";
            } else if (hook.state == "idle") {
              t.activity = "idle";
            }
          }
          syncReportedAgentSession(t);
        }
        if (t.activity == "busy" && t.hookState != "working" && now - t.lastOutputAt >= activityIdleSeconds) {
          t.activity = "idle";
        }
      }
      var record = catalog.get(t.id);
      if (record != null &&(record.state != t.state || record.exitCode != t.exitCode) && !storageFailed) {
        var previousState = record.state;
        var updated = copy(record);
        updated.state = t.state;
        updated.exitCode = t.exitCode;
        updated.revision += 1;
        try save(updated) catch (_:Dynamic) {
        }
        var onNotify = onTerminalNotifyParent;
        if (onNotify != null && updated.notifyParent == true && updated.parentRef != null
            && !isArchived(updated) && previousState == "running" && updated.state != "running") {
          try onNotify(updated.parentRef, SessionLineage.terminalRef(updated.id), updated.name, updated.state, updated.exitCode)
          catch (e:Dynamic) ServiceLog.note('terminal parent notification failed for ${updated.id}: ' + Std.string(e));
        }
      }
    }
    readopt(now);
    unloadEnded(now);
    hosts.poll();
    notifyChanges();
  }
  /** Running terminals. Their hosts keep them when this service stops, so they do not keep it running. */
  /**
    Seconds until a paced view with a held change is due for its safety-net renotify, or -1 when none is pending.
    A view that pulls normally (REPLAY or SNAPSHOT) wakes the event loop itself and runs before `poll`, so the loop
    only needs to wake at `notifiedAt + PACED_RENOTIFY_SECONDS` rather than spinning at 20 Hz meanwhile.
  **/
  public function nextRenotifyIn(now:Float):Float {
    var earliest:Float = -1.0;
    for (watch in watchers) {
      if (!watch.paced || !watch.notified || !watch.connection.isOpen()) continue;
      var t = terminals.get(watch.id);
      if (t == null && unloaded.exists(watch.id)) continue;
      var stamp = t == null ? "missing" : changeStamp(t, watch.connection);
      if (stamp == watch.stamp) continue;
      var controlNow = t == null ? "missing" : controlStamp(t, watch.connection);
      if (controlNow != watch.controlStamp) return 0.0;
      var remaining = now < watch.notifiedAt ? 0.0 : watch.notifiedAt + PACED_RENOTIFY_SECONDS - now;
      if (remaining < 0.0) remaining = 0.0;
      if (earliest < 0.0 || remaining < earliest) earliest = remaining;
    }
    for (t in terminals) {
      if (t.state != "running" || t.activity != "busy" || t.hookState == "working") continue;
      var idleIn = t.lastOutputAt + activityIdleSeconds - now;
      if (idleIn < 0.0) idleIn = 0.0;
      if (earliest < 0.0 || idleIn < earliest) earliest = idleIn;
    }
    return earliest;
  }
  /** Programmatically stops a running terminal (used for parent→child cascade stops). */
  public function stopTerminal(id:String):Bool {
    var t = terminals.get(id);
    if (t != null && t.state == "running" && t.backend != null) {
      ServiceLog.note('terminal cascade-stopped with parent: $id');
      try t.backend.kill() catch (_:Dynamic) {}
      return true;
    }
    var record = catalog.get(id);
    if (record != null && (record.state == "running" || record.state == "starting" || record.state == "lost")) {
      try hosts.end(id, "parent session stopped") catch (_:Dynamic) {}
      return true;
    }
    return false;
  }

  /** Programmatically archives and stops a terminal (used for parent→child cascade archives); retains parentRef. */
  public function archiveTerminal(id:String):Bool {
    var old = catalog.get(id);
    if (old == null || old.archived == true) return false;
    var updated = copy(old);
    updated.archived = true;
    if (updated.state != "exited") {
      updated.state = "exited";
      updated.exitCode = 0;
    }
    updated.revision += 1;
    try save(updated) catch (e:Dynamic) {
      ServiceLog.note('terminal cascade-archive save failed for ${updated.id}: ' + Std.string(e));
      return false;
    }
    try stopArchivedRuntime(updated.id, "parent session was archived")
    catch (e:Dynamic) ServiceLog.note('terminal cascade-archive teardown failed for ${updated.id}: ' + Std.string(e));
    notifyChanges();
    return true;
  }

  public function activeCount():Int {
    var active = 0;
    for (t in terminals) if (t.state == "running") active++;
    return active;
  }
  public function dispose():Void {
    for (t in terminals) {
      if (t.state == "running") ServiceLog.note('terminal kept running by its host while the service stops: ${t.id}');
      for (request in t.waiting) request.context.fail(error("snapshot_unavailable"));
      if (t.backend != null) t.backend.close();
    }
    hosts.dispose();
    terminals.clear();
    controllers.clear();
    controllerKeys.clear();
    watchers.truncate(0);
    snapshotPages.clear();
  }
}
