package workspace.service;

import haxe.Int64;
import haxe.io.Bytes;
import haxeon.rpc.RpcMethod;
import std.wire.MessagePack;
import std.wire.WireError;
import workspace.service.WorkspaceProtocol.WorkspaceQuery;
import workspace.service.WorkspaceProtocol.WorkspaceRootRequest;
import workspace.service.WorkspaceProtocol.WorkspaceRootWatchRequest;
import workspace.service.WorkspaceProtocol.WorkspaceUnwatchResult;

@:wire typedef FileRootDescriptor = {
	@:id(1) var id:String;
	@:id(2) var name:String;
	@:id(3) var capabilities:Array<String>;
	/** The folder this root serves, on the service's machine. Absent from older agents. */
	@:optional @:id(4) var path:Null<String>;
}

@:wire typedef FileRootsResult = {
	@:id(1) var workspace:String;
	@:id(2) var roots:Array<FileRootDescriptor>;
}

@:wire typedef FileStatRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var path:String;
}

@:wire typedef WorkspaceFileEntry = {
	@:id(1) var name:Null<String>;
	@:id(2) var kind:String;
	@:id(3) var size:Int64;
	@:id(4) var modifiedUnixNs:Int64;
	@:id(5) var fileIdHigh:Int64;
	@:id(6) var fileIdLow:Int64;
	@:id(7) var nameUnsupported:Bool;
	@:id(8) var revision:String;
}

@:wire typedef FileStatResult = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var path:String;
	@:id(4) var entry:WorkspaceFileEntry;
}

@:wire typedef FileListRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var path:String;
	@:id(4) var limit:Int;
	@:id(5) var cursor:Null<String>;
}

@:wire typedef FileListPage = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var path:String;
	@:id(4) var directoryRevision:String;
	@:id(5) var entries:Array<WorkspaceFileEntry>;
	@:id(6) var next:Null<String>;
}

@:wire typedef FileReadOpenRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var path:String;
	@:id(4) var expectedRevision:Null<String>;
	/** Optional small-file read bundled with open; older agents ignore it. */
	@:optional @:id(5) var initialBytesLimit:Null<Int>;
}

@:wire typedef FileReadOpenResult = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var path:String;
	@:id(4) var handle:String;
	@:id(5) var revision:String;
	@:id(6) var size:Int64;
	@:optional @:id(7) var initialBytes:Null<Bytes>;
}

@:wire typedef FileReadChunkRequest = {
	@:id(1) var workspace:String;
	@:id(2) var handle:String;
	@:id(3) var offset:Int64;
	@:id(4) var length:Int;
}

@:wire typedef FileReadChunkResult = {
	@:id(1) var handle:String;
	@:id(2) var revision:String;
	@:id(3) var offset:Int64;
	@:id(4) var bytes:Bytes;
	@:id(5) var eof:Bool;
}

@:wire typedef FileReadCloseRequest = {
	@:id(1) var workspace:String;
	@:id(2) var handle:String;
}

@:wire typedef FileReadCloseResult = {
	@:id(1) var closed:Bool;
}

typedef FileWatchRequest = WorkspaceRootWatchRequest;

@:wire typedef FileWatchResult = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var epoch:String;
	@:id(4) var cursor:Int;
	@:id(5) var reset:Bool;
}

typedef FileUnwatchRequest = WorkspaceRootRequest;

typedef FileUnwatchResult = WorkspaceUnwatchResult;

@:wire typedef FileChangeEvent = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var epoch:String;
	@:id(4) var cursor:Int;
}

@:wire typedef FileSearchStartRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	/** "name" searches entry names; "content" searches UTF-8 text in regular files. */
	@:id(3) var mode:String;
	@:id(4) var query:String;
	@:id(5) var caseSensitive:Bool;
}

@:wire typedef FileSearchHandle = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var searchId:String;
}

@:wire typedef FileSearchPageRequest = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var searchId:String;
	@:id(4) var limit:Int;
}

@:wire typedef FileSearchMatch = {
	@:id(1) var path:String;
	@:id(2) var kind:String;
	@:id(3) var revision:String;
	/** Content matches use zero-based lines and UTF-8 byte columns; name matches use -1. */
	@:id(4) var line:Int;
	@:id(5) var column:Int;
	@:id(6) var length:Int;
	@:id(7) var preview:String;
	/** The root the match is under. A search is per root, so it equals the page's root; absent from older agents. */
	@:optional @:id(8) var root:Null<String>;
}

@:wire typedef FileSearchPageResult = {
	@:id(1) var workspace:String;
	@:id(2) var root:String;
	@:id(3) var searchId:String;
	@:id(4) var matches:Array<FileSearchMatch>;
	@:id(5) var complete:Bool;
	@:id(6) var truncated:Bool;
	@:id(7) var scannedFiles:Int;
	@:id(8) var scannedBytes:Int;
	@:id(9) var skippedEntries:Int;
	@:id(10) var scannedEntries:Int;
}

@:wire typedef FileSearchCancelResult = {
	@:id(1) var cancelled:Bool;
}

/** Permanent ids for root-scoped workspace file metadata operations. */
class WorkspaceFileProtocol {
	/**
		The most file bytes one read reply (a chunk, or the bytes bundled with open) carries. A reply travels as one
		message, and on a relay stream a message is at most MachineStreamFrame.MAX_PAYLOAD (65487) bytes: this leaves room
		for the envelope. The service returns a shorter chunk than asked when the ask is larger; readers go on from
		the length they got.
	**/
	public static inline final MAX_REPLY_BYTES = 49152;
	public static inline final READ = "workspace.files.read";
	public static final ROOTS = new RpcMethod<WorkspaceQuery, FileRootsResult>(140,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<WorkspaceQuery, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileRootsResult, WireError> return MessagePack.decode(bytes));
	public static final STAT = new RpcMethod<FileStatRequest, FileStatResult>(141,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileStatRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileStatResult, WireError> return MessagePack.decode(bytes));
	public static final LIST = new RpcMethod<FileListRequest, FileListPage>(142,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileListRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileListPage, WireError> return MessagePack.decode(bytes));
	public static final READ_OPEN = new RpcMethod<FileReadOpenRequest, FileReadOpenResult>(143,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileReadOpenRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileReadOpenResult, WireError> return MessagePack.decode(bytes));
	public static final READ_CHUNK = new RpcMethod<FileReadChunkRequest, FileReadChunkResult>(144,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileReadChunkRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileReadChunkResult, WireError> return MessagePack.decode(bytes));
	public static final READ_CLOSE = new RpcMethod<FileReadCloseRequest, FileReadCloseResult>(145,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileReadCloseRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileReadCloseResult, WireError> return MessagePack.decode(bytes));
	public static final WATCH = new RpcMethod<FileWatchRequest, FileWatchResult>(146,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileWatchRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileWatchResult, WireError> return MessagePack.decode(bytes));
	public static final UNWATCH = new RpcMethod<FileUnwatchRequest, FileUnwatchResult>(147,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileUnwatchRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileUnwatchResult, WireError> return MessagePack.decode(bytes));
	public static inline final CHANGED = 148;

	public static function encodeChange(event:FileChangeEvent):Bytes return MessagePack.encode(event);
	public static function decodeChange(bytes:Bytes):Result<FileChangeEvent, WireError> return MessagePack.decode(bytes);
	public static final SEARCH_START = new RpcMethod<FileSearchStartRequest, FileSearchHandle>(149,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileSearchStartRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileSearchHandle, WireError> return MessagePack.decode(bytes));
	public static final SEARCH_PAGE = new RpcMethod<FileSearchPageRequest, FileSearchPageResult>(150,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileSearchPageRequest, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileSearchPageResult, WireError> return MessagePack.decode(bytes));
	public static final SEARCH_CANCEL = new RpcMethod<FileSearchHandle, FileSearchCancelResult>(151,
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileSearchHandle, WireError> return MessagePack.decode(bytes),
		function(value) return MessagePack.encode(value), function(bytes:Bytes):Result<FileSearchCancelResult, WireError> return MessagePack.decode(bytes));
}
