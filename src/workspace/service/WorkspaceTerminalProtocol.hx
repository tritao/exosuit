package workspace.service;

import haxe.io.Bytes;
import haxe.Int64;
import haxeon.rpc.RpcMethod;
import std.wire.MessagePack;
import std.wire.WireError;

@:wire typedef TerminalTheme = {
@:id(1) var foreground:Int;
@:id(2) var background:Int;
}

@:wire typedef TerminalOpen = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var create:Bool;
@:id(5) var columns:Int;
@:id(6) var rows:Int;
@:optional @:id(7) var group:Null<String>;
@:optional @:id(8) var directory:Null<String>;
/** Opt in to connection-scoped change notifications. */
@:optional @:id(9) var watch:Null<Bool>;
@:optional @:id(10) var theme:Null<TerminalTheme>;
/** Fixed provider command, resolved on the workspace host; never shell text. */
@:optional @:id(11) var agentProvider:Null<String>;
/** Names the client process behind this connection. A later attachment from the same process replaces the one
    it left behind as the terminal controller; any other client has to ask for control. */
@:optional @:id(12) var clientKey:Null<String>;
/** With `watch`: the view promises to pull (REPLAY or SNAPSHOT) after every CHANGED. The service then keeps at most
    one CHANGED unanswered per terminal and view. Without it, every change is notified as before. */
@:optional @:id(13) var paced:Null<Bool>;
/** Optional parent session/terminal reference (`"a:<id>"` or `"t:<id>"`) for hierarchical dispatch lineage. */
@:optional @:id(15) var parentRef:Null<String>;
/** Optional explicit display name on create (defaults to auto-generated name). */
@:optional @:id(20) var name:Null<String>;
/** Optional permission level applied when launching an agent provider terminal. */
@:optional @:id(21) var permissionMode:Null<String>;
/** Opt-in: push exit/attention notifications to a Chat parent session. */
@:optional @:id(22) var notifyParent:Null<Bool>;
/** When true, open/watch without claiming the terminal's SET_CONTROL lease (for headless dispatch clients). */
@:optional @:id(23) var noControl:Null<Bool>;
/** Optional existing conversation/session GUID to resume immediately on first agent terminal start. */
@:optional @:id(24) var agentSession:Null<String>;
/** Optional model identifier applied when launching an agent provider terminal. */
@:optional @:id(25) var model:Null<String>;
/** Optional reasoning effort applied when launching an agent provider terminal. */
@:optional @:id(26) var effort:Null<String>;
}
@:wire typedef TerminalInfo = {@: id(1) var id: String;
@:id(2) var cwd:String;
@:id(3) var state:String;
@:id(4) var exitCode:Int;
@:id(5) var columns:Int;
@:id(6) var rows:Int;
@:id(7) var start:Int64;
@:id(8) var end:Int64;
@:optional @:id(9) var controller:Null<Bool>;
@:optional @:id(10) var controlled:Null<Bool>;
/** Service-owned display name; optional for older daemons. */
@:optional @:id(11) var name:Null<String>;
@:optional @:id(12) var notifications:Null<Bool>;
@:optional @:id(14) var restartable:Null<Bool>;
@:optional @:id(15) var historyAvailable:Null<Bool>;
@:optional @:id(16) var agentProvider:Null<String>;
/** The service honours `paced` for this view. Older services send nothing and notify every change. */
@:optional @:id(17) var paced:Null<Bool>;
@:optional @:id(18) var archived:Null<Bool>;
/** Parent session/terminal reference (`"a:<id>"` or `"t:<id>"`), when spawned as a dispatched child. */
@:optional @:id(19) var parentRef:Null<String>;
/** Ephemeral terminal activity ("busy", "idle", "attention") for running terminals; absent for ended terminals or older services. */
@:optional @:id(20) var activity:Null<String>;
}
/** Paged reads carry `token`: 0 takes a new snapshot, otherwise `offset` continues that one. Without it the whole
    snapshot comes in one reply, which a large grid's snapshot does not fit. */
@:wire typedef TerminalSnapshotQuery = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:optional @:id(4) var token:Null<Int>;
@:optional @:id(5) var offset:Null<Int>;
/** With `token` 0: also send the rendered history (the lines above the screen), ahead of the screen in the same pages. */
@:optional @:id(6) var history:Null<Bool>;
/** With `history`: send only its most recent rows, at most this many bytes, cut at a row start. Without it, or from an
    older service, the whole history (up to 16 MiB) comes. */
@:optional @:id(7) var historyLimit:Null<Int>;
}
/** `data` is the page at `offset` of a `total`-byte snapshot; older daemons send no `total` and the whole snapshot. */
@:wire typedef TerminalScreenSnapshot = {@: id(1) var terminal:TerminalInfo;
@:id(2) var data:Bytes;
@:optional @:id(3) var cursor:Null<Int64>;
@:optional @:id(4) var token:Null<Int>;
@:optional @:id(5) var offset:Null<Int>;
@:optional @:id(6) var total:Null<Int>;
/** The first `history` bytes of the paged data are the rendered history (Emulator.historySnapshot), to feed a view's
    emulator before the screen snapshot that follows them. Absent from services that send the screen alone. */
@:optional @:id(7) var history:Null<Int>;
}
/** Cursor counts immutable records, including resizes with no output between them. */
@:wire typedef TerminalReplayQuery = {
@:id(1) var workspace:String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var cursor:Int64;
}
@:wire typedef TerminalReplayEvent = {
@:id(1) var sequence:Int64;
@:id(2) var offset:Int64;
/** Empty data denotes geometry; output records have columns/rows zero. */
@:id(3) var data:Bytes;
@:id(4) var columns:Int;
@:id(5) var rows:Int;
}
@:wire typedef TerminalReplay = {
@:id(1) var terminal:TerminalInfo;
@:id(2) var events:Array<TerminalReplayEvent>;
@:id(3) var next:Int64;
@:id(4) var end:Int64;
}
@:wire typedef TerminalInput = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var sequence:Int;
@:id(5) var data:Bytes;
/** Programmatic dispatch input: writes without taking or breaking a human viewer's SET_CONTROL lease. */
@:optional @:id(20) var dispatch:Null<Bool>;
}
@:wire typedef TerminalResize = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var columns:Int;
@:id(5) var rows:Int;
@:optional @:id(6) var theme:Null<TerminalTheme>;
}
@:wire typedef TerminalTarget = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
}
@:wire typedef TerminalTerminate = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
/** Programmatic dispatch terminate: stops the terminal even when another viewer holds SET_CONTROL. */
@:optional @:id(20) var dispatch:Null<Bool>;
}
@:wire typedef TerminalRestart = {
@:id(1) var workspace:String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:optional @:id(4) var theme:Null<TerminalTheme>;
}
@:wire typedef TerminalControl = {@: id(1) var workspace:String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var claim:Bool;
@:id(5) var takeover:Bool;
@:optional @:id(6) var clientKey:Null<String>;
}
@:wire typedef TerminalCatalogQuery = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var after:Null<String>;
}
@:wire typedef TerminalRecord = {@: id(1) var id: String;
@:id(2) var name:String;
@:id(3) var group:String;
@:id(4) var cwd:String;
@:id(5) var instance:String;
@:id(6) var state:String;
@:id(7) var exitCode:Int;
/** Can open a live attachment or a read-only recovery view; not a process-alive flag. */
@:id(8) var available:Bool;
@:id(9) var revision:Int64;
@:optional @:id(10) var workspaceRoot:Null<String>;
@:optional @:id(11) var agentProvider:Null<String>;
/** Position among the siblings in its group (groups, sessions and terminals share one order); absent means not yet placed. */
@:optional @:id(12) var order:Null<Int>;
/** A provider terminal's conversation id (Claude Code's and Pi's session id, Codex's thread id), so a restart resumes it. */
@:optional @:id(13) var agentSession:Null<String>;
@:optional @:id(14) var archived:Null<Bool>;
/** Parent session/terminal reference (`"a:<id>"` or `"t:<id>"`) when spawned as a dispatched child. */
@:optional @:id(15) var parentRef:Null<String>;
/** Ephemeral terminal activity ("busy", "idle", "attention") for running terminals; absent for ended terminals or older services. */
@:optional @:id(16) var activity:Null<String>;
/** Opt-in: push exit/attention notifications to a Chat parent session. */
@:optional @:id(22) var notifyParent:Null<Bool>;
/** Persisted permission level for interactive provider terminals, preserved across restarts and inherited by children. */
@:optional @:id(23) var permissionMode:Null<String>;
/** Persisted model identifier for interactive provider terminals, preserved across restarts. */
@:optional @:id(24) var model:Null<String>;
/** Persisted reasoning effort for interactive provider terminals, preserved across restarts. */
@:optional @:id(25) var effort:Null<String>;
}
@:wire typedef TerminalCatalog = {@: id(1) var instance: String;
@:id(2) var groups:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>;
@:id(3) var terminals:Array<TerminalRecord>;
@:id(4) var next:Null<String>;
@:optional @:id(5) var workspaceRoot:Null<String>;
/** Providers supported by this daemon's interactive terminal launcher. */
@:optional @:id(6) var agentProviders:Null<Array<String>>;
}
@:wire typedef TerminalRename = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var name:String;
@:id(5) var group:String;
@:id(6) var expectedRevision:Int64;
/** Absent leaves the position unchanged. */
@:optional @:id(7) var order:Null<Int>;
/** Absent leaves the archive state unchanged; true archives and stops the terminal, false unarchives it. */
@:optional @:id(8) var archived:Null<Bool>;
/** Optional parent reference update (`"a:<id>"`, `"t:<id>"`, or `""` to detach). Absent leaves it unchanged. */
@:optional @:id(9) var parentRef:Null<String>;
}
@:wire typedef TerminalForget = {@: id(1) var workspace: String;
@:id(2) var instance:String;
@:id(3) var id:String;
@:id(4) var resourceInstance:String;
@:id(5) var expectedRevision:Int64;
/** Explicit resource close: stop a live process before removing metadata and history. */
@:optional @:id(6) var terminate:Null<Bool>;
}
/** Permanent method ids; output offsets count bytes. Input is never retried across connections. */
class WorkspaceTerminalProtocol {
  public static final RESTART = new RpcMethod<TerminalRestart, TerminalInfo>(156,
    function(v:TerminalRestart) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalRestart, WireError> return MessagePack.decode(b),
    function(v:TerminalInfo) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInfo, WireError> return MessagePack.decode(b));
  public static inline final CHANGED = 139;
  public static function encodeChange(value:TerminalTarget):Bytes return MessagePack.encode(value);
  public static function decodeChange(bytes:Bytes):Result<TerminalTarget, WireError> return MessagePack.decode(bytes);
  public static final UNWATCH = new RpcMethod<TerminalTarget, TerminalTarget>(155,
    encodeChange, decodeChange, encodeChange, decodeChange);
  public static inline final CATALOG_PAGE_LIMIT = 6;
  public static inline final CATALOG = "workspace.terminals.catalog";
  public static inline final READ = "workspace.terminals.read";
  public static inline final CONTROL = "workspace.terminals.control";
  public static final LIST = new RpcMethod<TerminalCatalogQuery, TerminalCatalog>(
    115,
    function(v:TerminalCatalogQuery) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalCatalogQuery, WireError> return MessagePack.decode(b),
    function(v:TerminalCatalog) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalCatalog, WireError> return MessagePack.decode(b)
  );
  public static final RENAME = new RpcMethod<TerminalRename, TerminalRecord>(
    116,
    function(v:TerminalRename) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalRename, WireError> return MessagePack.decode(b),
    function(v:TerminalRecord) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalRecord, WireError> return MessagePack.decode(b)
  );
  public static final FORGET = new RpcMethod<TerminalForget, TerminalTarget>(
    117,
    function(v:TerminalForget) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalForget, WireError> return MessagePack.decode(b),
    function(v:TerminalTarget) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalTarget, WireError> return MessagePack.decode(b)
  );
  public static final OPEN = new RpcMethod<TerminalOpen, TerminalInfo>(
    110,
    function(v:TerminalOpen) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalOpen, WireError> return MessagePack.decode(b),
    function(v:TerminalInfo) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInfo, WireError> return MessagePack.decode(b)
  );
  public static final INPUT = new RpcMethod<TerminalInput, TerminalInfo>(
    112,
    function(v:TerminalInput) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInput, WireError> return MessagePack.decode(b),
    function(v:TerminalInfo) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInfo, WireError> return MessagePack.decode(b)
  );
  public static final RESIZE = new RpcMethod<TerminalResize, TerminalInfo>(
    113,
    function(v:TerminalResize) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalResize, WireError> return MessagePack.decode(b),
    function(v:TerminalInfo) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInfo, WireError> return MessagePack.decode(b)
  );
  public static final TERMINATE = new RpcMethod<TerminalTerminate, TerminalInfo>(
    114,
    function(v:TerminalTerminate) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalTerminate, WireError> return MessagePack.decode(b),
    function(v:TerminalInfo) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInfo, WireError> return MessagePack.decode(b)
  );
  public static final SET_CONTROL = new RpcMethod<TerminalControl, TerminalInfo>(
    118,
    function(v:TerminalControl) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalControl, WireError> return MessagePack.decode(b),
    function(v:TerminalInfo) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalInfo, WireError> return MessagePack.decode(b)
  );
  public static final REPLAY = new RpcMethod<TerminalReplayQuery, TerminalReplay>(
    138,
    function(v:TerminalReplayQuery) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalReplayQuery, WireError> return MessagePack.decode(b),
    function(v:TerminalReplay) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalReplay, WireError> return MessagePack.decode(b)
  );
  public static final SNAPSHOT = new RpcMethod<TerminalSnapshotQuery, TerminalScreenSnapshot>(
    119,
    function(v:TerminalSnapshotQuery) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalSnapshotQuery, WireError> return MessagePack.decode(b),
    function(v:TerminalScreenSnapshot) return MessagePack.encode(v),
    function(b:Bytes):Result<TerminalScreenSnapshot, WireError> return MessagePack.decode(b)
  );

  /** Terminal names must be non-empty once trimmed, at most 128 chars, and free of control whitespace. */
  public static function validName(name:Null<String>):Bool
    return name != null && StringTools.trim(name).length > 0
      && name.length <= 128 && name.indexOf("\t") < 0 && name.indexOf("\n") < 0 && name.indexOf("\r") < 0;
}
