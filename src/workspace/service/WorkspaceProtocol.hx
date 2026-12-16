package workspace.service;

import haxe.io.Bytes;
import haxeon.rpc.RpcMethod;
import std.wire.MessagePack;
import std.wire.WireError;

@:wire typedef WorkspaceGroup = {
	@:id(1) var id:String;
	@:id(2) var name:String;
	@:id(3) var cwd:Null<String>;
	@:id(4) var revision:Int;
	@:optional @:id(5) var parent:Null<String>;
	@:optional @:id(6) var order:Int;
	@:optional @:id(7) var archived:Null<Bool>;
}

@:wire typedef WorkspaceQuery = {@:id(1) var workspace:String;}

/** Shared scoped request shapes keep wire schemas unique across workspace services. */
@:wire typedef WorkspaceRootRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
}

@:wire typedef WorkspaceRootWatchRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var epoch:Null<String>;
	@:id(4) var cursor:Int;
}

@:wire typedef WorkspaceRepositoryRequest = {
	@:id(1) var workspace:String;
	@:id(2) var repository:String;
}

@:wire typedef WorkspaceUnwatchResult = {@:id(1) var unwatched:Bool;}

@:wire typedef WorkspaceSnapshot = {
	@:id(1) var epoch:String;
	@:id(2) var cursor:Int;
	@:id(3) var groups:Array<WorkspaceGroup>;
}

@:wire typedef RenameGroup = {
	@:id(1) var workspace:String;
	@:id(2) var epoch:String;
	@:id(3) var operation:String;
	@:id(4) var group:String;
	@:id(5) var expectedRevision:Int;
	@:id(6) var name:String;
	@:optional @:id(7) var action:Null<String>;
	@:optional @:id(8) var parent:Null<String>;
	@:optional @:id(9) var cwd:Null<String>;
	@:optional @:id(10) var order:Int;
	@:optional @:id(11) var archived:Null<Bool>;
}

@:wire typedef RenameResult = {
	@:id(1) var epoch:String;
	@:id(2) var operation:String;
	@:id(3) var sequence:Int;
	@:id(4) var group:WorkspaceGroup;
	@:optional @:id(5) var deleted:Null<Bool>;
}

@:wire typedef WorkspaceIdentity = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var instance:String;
}

/** Permanent ids for the first workspace service methods; never reuse ids. */
class WorkspaceProtocol {
	public static inline final READ = "workspace.read";
	public static inline final TREE = "workspace.groups.tree";
	public static inline final REMOVE = "workspace.groups.remove";
	public static inline final WRITE = "workspace.groups.write";
	public static inline final IDENTITY_CAPABILITY = "workspace.identity";
	/**
		Offered by services that store the position of sessions and terminals (the `order` fields). Not a permission: a
		client re-orders only where it is negotiated, since an older service ignores the fields and the order would revert.
	**/
	public static inline final ORDER = "workspace.order";
	/**
		Offered by services that support archiving groups, terminals and agent sessions (the `archived` fields and
		agent `archive`/`unarchive` actions). Not a permission: clients archive only where negotiated.
	**/
	public static inline final ARCHIVE = "workspace.archive";
	/**
		The group of a session or terminal that sits directly under the workspace, in no named group. No group can have
		this id, since group ids are never empty, so the root needs no record and existing groups and items are unchanged.
	**/
	public static inline final ROOT_GROUP = "";

	/** Whether `group` is the workspace root rather than a named group. */
	public static inline function isRoot(group:Null<String>):Bool
		return group == ROOT_GROUP;

	/** Whether a session or terminal can be in `group`: one of `groups`, or the workspace root. */
	public static function knownGroup(group:Null<String>, groups:Array<WorkspaceGroup>):Bool {
		if (isRoot(group)) return true;
		for (candidate in groups) if (candidate.id == group) return true;
		return false;
	}

	/** The parent a group record takes to sit in `destination`: none (top level) for the workspace root. */
	public static function parentFor(destination:String):Null<String>
		return isRoot(destination) ? null : destination;
	public static final QUERY = new RpcMethod<WorkspaceQuery, WorkspaceSnapshot>(100, function(value:WorkspaceQuery) return MessagePack.encode(value),
		function(bytes:Bytes):Result<WorkspaceQuery, WireError> return MessagePack.decode(bytes), function(value:WorkspaceSnapshot) return MessagePack.encode(value),
		function(bytes:Bytes):Result<WorkspaceSnapshot, WireError> return MessagePack.decode(bytes));
	/**
		Creates, changes or deletes a group. Retired ids: 101 (a replayed group event watch; clients follow the catalog watch,
		WorkspaceCatalogProtocol), 102 (a rename-only form), 103 (an outcome lookup), and notification 200 (its events).
	**/
	public static final GROUP = new RpcMethod<RenameGroup, RenameResult>(105, function(value:RenameGroup) return MessagePack.encode(value),
		function(bytes:Bytes):Result<RenameGroup, WireError> return MessagePack.decode(bytes), function(value:RenameResult) return MessagePack.encode(value),
		function(bytes:Bytes):Result<RenameResult, WireError> return MessagePack.decode(bytes));

	public static final IDENTITY = new RpcMethod<WorkspaceQuery, WorkspaceIdentity>(104, function(value:WorkspaceQuery) return MessagePack.encode(value),
		function(bytes:Bytes):Result<WorkspaceQuery, WireError> return MessagePack.decode(bytes), function(value:WorkspaceIdentity) return MessagePack.encode(value),
		function(bytes:Bytes):Result<WorkspaceIdentity, WireError> return MessagePack.decode(bytes));

	public static function order(value:Null<Int>):Int return value == null ? 0 : value;

	public static inline function isArchived(value:Null<Bool>):Bool return value == true;

	public static inline function archivedFlag(value:Null<Bool>):Null<Bool> return value == true ? true : null;

	/** The largest position a group, session or terminal can hold. */
	public static inline final MAX_ORDER = 1000000000;

	/** Whether a service accepts `value` as a position: absent (unchanged, or not yet placed) or within 0...MAX_ORDER. */
	public static function validOrder(value:Null<Int>):Bool
		return value == null || value >= 0 && value <= MAX_ORDER;

	public static function copyGroup(value:WorkspaceGroup):WorkspaceGroup
		return {
			id: value.id,
			name: value.name,
			cwd: value.cwd,
			revision: value.revision,
			parent: value.parent,
			order: order(value.order),
			archived: archivedFlag(value.archived)
		};

	public static function copyMutation(value:RenameGroup):RenameGroup return {
		workspace: value.workspace, epoch: value.epoch, operation: value.operation, group: value.group,
		expectedRevision: value.expectedRevision, name: value.name, action: value.action,
		parent: value.parent, cwd: value.cwd, order: value.order, archived: value.archived
	};

	public static function copyOutcome(value:RenameResult):RenameResult
		return {
			epoch: value.epoch,
			operation: value.operation,
			sequence: value.sequence,
			group: copyGroup(value.group), deleted: value.deleted
		};
}
