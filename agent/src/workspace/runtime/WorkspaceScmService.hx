package workspace.runtime;

import haxe.Int64;
import haxe.crypto.Sha256;
import haxe.io.Bytes;
import jobs.JobScheduler;
import process.ProcessManager;
import scm.ScmApplyResult;
import scm.ScmBranch;
import scm.ScmBlob;
import scm.ScmChangeKind;
import scm.ScmConflictKind;
import scm.ScmError;
import scm.ScmFeatures;
import scm.ScmGroup;
import scm.ScmHead;
import scm.ScmJob;
import scm.ScmJobResult;
import scm.ScmOperation;
import scm.ScmRef;
import scm.ScmRepository;
import scm.ScmSnapshot;
import scm.ScmService;
import workspace.service.WorkspaceScmProtocol;
import workspace.service.WorkspaceScmProtocol.ScmWatchEvent;
import workspace.service.WorkspaceScmProtocol.ScmWatchResult;
import haxeon.rpc.RpcError;
import workspace.service.WorkspaceErrorCodes;

private typedef ScmRootStream = {
	var id:String;
	var path:String;
	var epoch:String;
	var sequence:Int;
	var history:Array<ScmWatchEvent>;
	var listeners:Array<ScmWatchEvent->Void>;
}

private class ScmOperationListener {
	public final job:ScmJob<ScmApplyResult>;
	public final complete:ScmJobResult<ScmApplyResult>->Void;

	public function new(job:ScmJob<ScmApplyResult>, complete:ScmJobResult<ScmApplyResult>->Void) {
		this.job = job;
		this.complete = complete;
	}
}

private class ScmOperationRecord {
	public final id:String;
	public final signature:Bytes;
	public final listeners:Array<ScmOperationListener> = [];
	public var work:Null<ScmJob<ScmApplyResult>>;
	public var finished:Bool = false;
	public var result:Null<ScmApplyResult>;
	public var error:Null<ScmError>;

	public function new(id:String, signature:Bytes) {
		this.id = id;
		this.signature = signature;
	}
}

/** Agent-owned adapter for the shared SCM core and its workspace-scoped RPC bindings. */
class WorkspaceScmService {
	static inline final MAX_HISTORY = 128;
	static inline final MAX_OPERATIONS = 512;
	static inline final MAX_OPERATION_ID = 128;

	public final workspace:String;
	final scheduler:JobScheduler;
	final core:ScmService;
	final roots:Array<ScmRootStream> = [];
	final rootsById:Map<String, ScmRootStream> = [];
	final rootIds = new WorkspaceRootIds();
	final repositoryRoots:Map<String, Array<String>> = [];
	final operations:Map<String, ScmOperationRecord> = [];
	final operationOrder:Array<String> = [];
	final releaseSnapshots:Void->Void;
	var nextGeneration:Int = 1;
	var disposed:Bool = false;

	public function new(workspace:String, rootPaths:Array<String>, processes:ProcessManager, ?gitPath:String,
			?provider:scm.ScmProvider, ?trustStorePath:String, ?jobScheduler:JobScheduler) {
		if (workspace == null || workspace.length == 0 || workspace.length > 128 || rootPaths == null
			|| rootPaths.length == 0 || rootPaths.length > 16 || processes == null)
			throw "Invalid workspace SCM identity";
		this.workspace = workspace;
		scheduler = jobScheduler == null ? new JobScheduler() : jobScheduler;
		core = new ScmService(processes, scheduler, gitPath, 10000, 3, true, trustStorePath, null, provider);
		for (path in rootPaths) addRoot(path);
		releaseSnapshots = core.subscribe(onSnapshot);
	}

	function addRoot(rootPath:String):ScmRootStream {
		var path = normalize(rootPath);
		if (path.length == 0) throw "Invalid workspace SCM root";
		var root:ScmRootStream = {
			id: rootIds.idFor(path),
			path: path,
			epoch: newEpoch(path),
			sequence: 0,
			history: [],
			listeners: []
		};
		roots.push(root);
		rootsById.set(root.id, root);
		return root;
	}

	/** The normalized folders of `paths`, or a thrown message when setRoots would refuse them; changes nothing. */
	public function checkRoots(paths:Array<String>):Array<String> {
		if (disposed || paths == null || paths.length > 16) throw "Invalid workspace SCM roots";
		var normalized = [for (path in paths) normalize(path)];
		for (path in normalized) if (key(path) == "") throw "Invalid workspace SCM root";
		return normalized;
	}

	/**
		Serves exactly `paths`, in order. A folder that stays keeps its root id and its watch stream; a dropped one loses
		its stream, the repositories only it held, and the core's watching and polling of it; a new one needs a
		`discover` to find its repositories. The first folder always has the id `root`.
	**/
	public function setRoots(paths:Array<String>):Void {
		var normalized = checkRoots(paths);
		var wanted = [for (path in normalized) key(path)];
		for (root in roots.copy()) {
			if (wanted.indexOf(key(root.path)) >= 0) continue;
			endStream(root);
			roots.remove(root);
			rootsById.remove(root.id);
			root.listeners.truncate(0);
			unmapRoot(root.id);
			rootIds.forget(root.path);
			core.forgetRoot(root.path);
		}
		var ordered:Array<ScmRootStream> = [];
		for (path in normalized) {
			var existing = rootsById.get(rootIds.idFor(path));
			var root = existing == null ? addRoot(path) : existing;
			if (ordered.indexOf(root) < 0) ordered.push(root);
		}
		roots.truncate(0);
		for (root in ordered) roots.push(root);
		if (roots.length > 0 && !rootsById.exists(WorkspaceRootIds.PRIMARY)) promote(roots[0]);
	}

	/**
		Watchers get one last event (no repository) when their root goes or changes meaning; asking for the root's
		repositories again then tells them what is there now.
	**/
	function endStream(root:ScmRootStream):Void {
		if (root.sequence == 0x7fffffff) return;
		root.sequence++;
		var event:ScmWatchEvent = {workspace: workspace, root: root.id, epoch: root.epoch, sequence: root.sequence, repository: "",
			revision: haxe.Int64.ofInt(0)};
		for (listener in root.listeners.copy()) listener(copyEvent(event));
	}

	/** The first folder takes the freed id `root`; its watchers start over under it. */
	function promote(root:ScmRootStream):Void {
		var old = root.id;
		endStream(root);
		rootsById.remove(old);
		root.id = WorkspaceRootIds.PRIMARY;
		rootIds.promote(root.path);
		rootsById.set(root.id, root);
		root.listeners.truncate(0);
		root.epoch = newEpoch(root.path);
		root.sequence = 0;
		root.history.truncate(0);
		for (mapped in repositoryRoots) {
			var at = mapped.indexOf(old);
			if (at >= 0) mapped[at] = root.id;
		}
	}

	public function poll():Void {
		if (disposed) return;
		core.update(Sys.time());
		scheduler.update(128, 6.0);
		core.update(Sys.time());
	}

	public function rootPath(rootId:String):Null<String> {
		var root = rootsById.get(rootId);
		return root == null ? null : root.path;
	}

	public function bind(connection:haxeon.rpc.RpcConnection, grants:Array<String>, localOrigin:Bool):Void->Void
		return new WorkspaceScmBinding(this, connection, grants, localOrigin).start();

	public function discover(rootId:String, complete:ScmJobResult<Array<ScmRepository>>->Void):ScmJob<Array<ScmRepository>> {
		var root = rootsById.get(rootId);
		if (disposed || root == null)
			return failed([], complete, disposed ? "service_closed" : "invalid_root", "Workspace SCM root is unavailable");
		return core.discover(root.path, function(result) {
			// The folder may have been detached while this ran: its repositories are no longer ours to map.
			if (rootsById.get(rootId) != root) {
				complete(new ScmJobResult<Array<ScmRepository>>(result.generation, null,
					new ScmError("invalid_root", "Workspace SCM root was detached")));
				return;
			}
			if (result.value != null) {
				unmapRoot(rootId);
				for (repository in result.value) {
					var mapped = repositoryRoots.get(repository.id);
					if (mapped == null) { mapped = []; repositoryRoots.set(repository.id, mapped); }
					if (mapped.indexOf(rootId) < 0) mapped.push(rootId);
				}
			}
			complete(result);
		});
	}

	public function repositories(rootId:String):Array<WorkspaceScmProtocol.WorkspaceScmRepository> {
		var root = rootsById.get(rootId);
		if (disposed || root == null) return [];
		return [for (repository in core.repositories(root.path)) repositoryRecord(repository)];
	}

	public function repository(repositoryId:String):Null<WorkspaceScmProtocol.WorkspaceScmRepository> {
		if (!knownRepository(repositoryId)) return null;
		var repository = core.repository(repositoryId);
		return repository == null ? null : repositoryRecord(repository);
	}

	public function snapshot(repositoryId:String):Null<WorkspaceScmProtocol.WorkspaceScmSnapshot> {
		if (!knownRepository(repositoryId)) return null;
		var snapshot = core.snapshot(repositoryId);
		return snapshot == null ? null : snapshotRecord(snapshot);
	}

	public function branches(repositoryId:String, complete:ScmJobResult<Array<ScmBranch>>->Void):ScmJob<Array<ScmBranch>> {
		if (disposed) return failed(null, complete, "service_closed", "Workspace SCM is closed");
		if (!knownRepository(repositoryId)) return failed(null, complete, "not_found", "Repository is outside this workspace");
		return core.branches(repositoryId, nextGeneration++, complete);
	}

	public function origin(repositoryId:String, complete:ScmJobResult<String>->Void):ScmJob<String> {
		if (!knownRepository(repositoryId)) return failed(null, complete, "not_found", "Repository is outside this workspace");
		return core.origin(repositoryId, nextGeneration++, complete);
	}

	public function error(repositoryId:String):Null<WorkspaceScmError> {
		if (!knownRepository(repositoryId)) return null;
		var error = core.error(repositoryId);
		return error == null ? null : errorRecord(error);
	}

	public function refreshNow(repositoryId:String):Bool return knownRepository(repositoryId) && core.refreshNow(repositoryId);

	public function watch(rootId:String, epoch:Null<String>, cursor:Int, listener:ScmWatchEvent->Void):Null<ScmWatchResult> {
		var root = rootsById.get(rootId);
		if (disposed || root == null || listener == null || cursor < 0) return null;
		if (root.listeners.indexOf(listener) < 0) root.listeners.push(listener);
		var floor = root.history.length == 0 ? root.sequence : root.history[0].sequence - 1;
		var reset = epoch != root.epoch || cursor < floor || cursor > root.sequence;
		var replay:Array<ScmWatchEvent> = [];
		if (!reset)
			for (event in root.history)
				if (event.sequence > cursor) replay.push(copyEvent(event));
		return {workspace: workspace, root: rootId, epoch: root.epoch, cursor: root.sequence, reset: reset, events: replay};
	}

	public function unwatch(rootId:String, listener:ScmWatchEvent->Void):Bool {
		var root = rootsById.get(rootId);
		return root != null && listener != null ? root.listeners.remove(listener) : false;
	}

	@:allow(app.WorkspaceScmTestMain)
	function watchCountForTest(rootId:String):Int {
		var root = rootsById.get(rootId);
		return root == null ? 0 : root.listeners.length;
	}

	public function trust(repositoryId:String):Bool return !disposed && knownRepository(repositoryId) && core.trust(repositoryId);

	public function original(repositoryId:String, reference:ScmRef, path:Bytes,
			complete:ScmJobResult<ScmBlob>->Void):ScmJob<ScmBlob> {
		if (disposed) return failed(null, complete, "service_closed", "Workspace SCM is closed");
		if (!knownRepository(repositoryId)) return failed(null, complete, "not_found", "Repository is outside this workspace");
		return core.originalBytes(repositoryId, reference, path, nextGeneration++, complete);
	}

	public function apply(request:WorkspaceScmProtocol.ScmApplyRequest,
			complete:ScmJobResult<ScmApplyResult>->Void):ScmJob<ScmApplyResult> {
		if (disposed) return failed(null, complete, "service_closed", "Workspace SCM is closed");
		if (request == null || request.operationId == null || request.operationId.length == 0
			|| request.operationId.length > MAX_OPERATION_ID || request.repository == null)
			return failed(null, complete, WorkspaceErrorCodes.INVALID_INPUT, "Invalid SCM operation identity");
		if (!knownRepository(request.repository)) return failed(null, complete, "not_found", "Repository is outside this workspace");
		var signature:Bytes;
		try signature = WorkspaceScmProtocol.APPLY.encodeRequest(request) catch (_:Dynamic)
			return failed(null, complete, WorkspaceErrorCodes.INVALID_INPUT, "Invalid SCM operation payload");
		var existing = operations.get(request.operationId);
		if (existing != null) {
			if (existing.signature.compare(signature) != 0)
				return failed(null, complete, "operation_conflict", "SCM operation id was reused with different contents");
			return attach(existing, complete);
		}
		var current = core.snapshot(request.repository);
		if (current == null) {
			core.refreshNow(request.repository);
			return failed(null, complete, "pending", "Repository status is still loading", true);
		}
		if (Int64.compare(current.revision, request.expectedRevision) != 0)
			return failed(null, complete, "stale_revision", "Repository changed before the operation started");
		var operation:ScmOperation;
		try operation = decodeOperation(request) catch (failure:Dynamic)
			return failed(null, complete, WorkspaceErrorCodes.INVALID_INPUT, Std.string(failure));
		switch operation {
			case CreateWorktree(directory, _):
				if (!worktreeInScope(request.repository, directory)) return failed(null, complete, "invalid_directory", "Worktrees must be created inside the workspace");
			case _:
		}
		if (!makeRoom()) return failed(null, complete, "operation_limit", "SCM operation history is full");
		var record = new ScmOperationRecord(request.operationId, signature);
		operations.set(record.id, record);
		operationOrder.push(record.id);
		var listenerJob = attach(record, complete);
		record.work = core.apply(request.repository, operation, nextGeneration++, function(result) finish(record, result));
		return listenerJob;
	}

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		releaseSnapshots();
		for (record in operations)
			if (record.work != null && !record.finished) record.work.cancel();
		operations.clear();
		operationOrder.truncate(0);
		for (root in roots) root.listeners.truncate(0);
		core.dispose();
	}

	function attach(record:ScmOperationRecord, complete:ScmJobResult<ScmApplyResult>->Void):ScmJob<ScmApplyResult> {
		var listener:Null<ScmOperationListener> = null;
		var job = new ScmJob<ScmApplyResult>(nextGeneration++, function() {
			if (listener != null) record.listeners.remove(listener);
			if (!record.finished && record.listeners.length == 0) {
				if (record.work != null) record.work.cancel();
				operations.remove(record.id);
				operationOrder.remove(record.id);
			}
		});
		listener = new ScmOperationListener(job, complete);
		if (record.finished) {
			if (job.finish()) complete(new ScmJobResult<ScmApplyResult>(job.generation, record.result, record.error));
		} else record.listeners.push(listener);
		return job;
	}

	function finish(record:ScmOperationRecord, result:ScmJobResult<ScmApplyResult>):Void {
		if (record.finished) return;
		record.finished = true;
		record.result = result.value;
		record.error = result.error;
		for (listener in record.listeners.copy())
			if (listener.job.finish()) listener.complete(new ScmJobResult<ScmApplyResult>(listener.job.generation, result.value, result.error));
		record.listeners.truncate(0);
	}

	function makeRoom():Bool {
		while (operationOrder.length >= MAX_OPERATIONS) {
			var removed = false;
			for (id in operationOrder.copy()) {
				var record = operations.get(id);
				if (record != null && record.finished) {
					operationOrder.remove(id);
					operations.remove(id);
					removed = true;
					break;
				}
			}
			if (!removed) return false;
		}
		return true;
	}

	function onSnapshot(repository:ScmRepository, snapshot:ScmSnapshot):Void {
		var rootIds = repositoryRoots.get(repository.id);
		if (rootIds == null || rootIds.length == 0) {
			rootIds = rootIdsForPath(repository.root);
			if (rootIds.length == 0) return;
			repositoryRoots.set(repository.id, rootIds.copy());
		}
		for (rootId in rootIds.copy()) publishSnapshot(rootId, repository, snapshot);
	}

	function publishSnapshot(rootId:String, repository:ScmRepository, snapshot:ScmSnapshot):Void {
		var root = rootsById.get(rootId);
		if (root == null) return;
		if (root.sequence == 0x7fffffff) {
			root.epoch = newEpoch(root.path);
			root.sequence = 0;
			root.history.truncate(0);
		}
		root.sequence++;
		var event:ScmWatchEvent = {workspace: workspace, root: rootId, epoch: root.epoch,
			sequence: root.sequence, repository: repository.id, revision: snapshot.revision};
		root.history.push(event);
		if (root.history.length > MAX_HISTORY) root.history.shift();
		for (listener in root.listeners.copy()) listener(copyEvent(event));
	}

	function rootIdsForPath(path:String):Array<String> {
		var normalized = normalize(path), result:Array<String> = [];
		for (root in roots)
			if (within(root.path, normalized) || within(normalized, root.path)) result.push(root.id);
		return result;
	}

	function unmapRoot(rootId:String):Void {
		for (repositoryId in [for (repositoryId in repositoryRoots.keys()) repositoryId]) {
			var mapped = repositoryRoots.get(repositoryId);
			if (mapped == null) continue;
			mapped.remove(rootId);
			if (mapped.length == 0) repositoryRoots.remove(repositoryId);
		}
	}

	function knownRepository(repositoryId:String):Bool {
		return !disposed && repositoryId != null && repositoryRoots.exists(repositoryId)
			&& core.repository(repositoryId) != null;
	}

	function repositoryRecord(value:ScmRepository):WorkspaceScmProtocol.WorkspaceScmRepository {
		var features = core.features(value.id);
		if (features == null) features = new ScmFeatures();
		return {id: value.id, provider: value.providerId, root: value.root, kind: value.kind,
			parentId: value.parentId, trusted: value.trusted, staging: features.staging,
			partialStaging: features.partialStaging, amend: features.amend, branches: features.branches,
			remotes: features.remotes, stash: features.stash, worktrees: features.worktrees && worktreeInScope(value.id), originRead: value.providerId == "git"};
	}

	function worktreeInScope(id:String, ?directory:String):Bool {
		var repository = core.repository(id), mapped = repositoryRoots.get(id);
		if (repository == null || mapped == null) return false;
		var repoRoot = normalize(repository.root);
		var container = scm.git.GitScmRepositoryHandle.worktreeContainer(repoRoot);
		if (container == null) return false;
		var resolvedContainer = sys.FileSystem.exists(container) ? normalize(container) : container;
		var target:Null<String> = null, resolvedTarget:String = "";
		if (directory != null) {
			target = scm.git.GitScmRepositoryHandle.worktreePath(repoRoot, directory);
			if (target == null) return false;
			resolvedTarget = sys.FileSystem.exists(target) ? normalize(target) : target;
		}
		for (rootId in mapped) {
			var root = rootsById.get(rootId);
			if (root == null || !within(root.path, repoRoot)) continue;
			if (!within(root.path, container) || !within(root.path, resolvedContainer)) continue;
			if (target != null && (!within(root.path, target) || !within(root.path, resolvedTarget))) continue;
			return true;
		}
		return false;
	}

	static function snapshotRecord(value:ScmSnapshot):WorkspaceScmProtocol.WorkspaceScmSnapshot {
		return workspace.service.WorkspaceScmSnapshotCodec.encode(value);
	}

	@:allow(workspace.runtime.WorkspaceScmBinding)
	static function branchRecord(value:ScmBranch):WorkspaceScmProtocol.WorkspaceScmBranch
		return {reference: value.reference, name: value.name, remote: value.remote, current: value.current};

	public static function errorRecord(value:ScmError):WorkspaceScmProtocol.WorkspaceScmError
		return {code: value.code, message: value.message, retryable: value.retryable};

	public static function applyRecord(workspace:String, repository:String, operationId:String, value:ScmApplyResult):WorkspaceScmProtocol.ScmApplyResult
		return {workspace: workspace, repository: repository, operationId: operationId, message: value.message,
			snapshot: value.snapshot == null ? null : snapshotRecord(value.snapshot), recoveryToken: value.recoveryToken};

	public static function decodeOperation(request:WorkspaceScmProtocol.ScmApplyRequest):ScmOperation {
		return switch request.kind {
			case "stage": Stage(required(request.path, "path"));
			case "stage_all": StageAll;
			case "stage_paths": StagePaths(required(request.paths, "paths"));
			case "unstage": Unstage(required(request.path, "path"));
			case "unstage_all": UnstageAll;
			case "unstage_paths": UnstagePaths(required(request.paths, "paths"));
			case "discard": Discard(required(request.path, "path"));
			case "restore_discard": RestoreDiscard(required(request.path, "path"), required(request.recoveryToken, "recovery token"));
			case "resolve_conflict": ResolveConflict(required(request.path, "path"), required(request.choice, "choice"));
			case "commit": Commit(required(request.message, "message"), request.amend == true);
			case "scoped_commit": ScopedCommit(required(request.message, "message"), request.amend == true, required(request.folders, "folders").copy());
			case "stage_patch": StagePatch(required(request.path, "path"), required(request.patch, "patch"));
			case "unstage_patch": UnstagePatch(required(request.path, "path"), required(request.patch, "patch"));
			case "revert_patch": RevertPatch(required(request.path, "path"), required(request.patch, "patch"));
			case "checkout": Checkout(required(request.reference, "reference"));
			case "create_branch": CreateBranch(required(request.name, "name"));
			case "create_worktree": CreateWorktree(required(request.path, "directory"), required(request.name, "branch"));
			case "fetch": Fetch(request.remote);
			case "pull": Pull;
			case "push": Push;
			default: throw "Unknown SCM operation";
		};
	}

	static function required<T>(value:Null<T>, name:String):T {
		if (value == null) throw "SCM operation requires " + name;
		return cast value;
	}

	static function copyEvent(value:ScmWatchEvent):ScmWatchEvent
		return {workspace: value.workspace, root: value.root, epoch: value.epoch, sequence: value.sequence,
			repository: value.repository, revision: value.revision};

	static function normalize(path:String):String {
		if (path == null || path.length == 0) return "";
		var value = StringTools.replace(core.LocalFiles.fullPath(path), "\\", "/");
		while (value.length > 1 && StringTools.endsWith(value, "/")) value = value.substring(0, value.length - 1);
		return value;
	}

	static function within(parent:String, child:String):Bool {
		var left = key(parent), right = key(child), prefix = StringTools.endsWith(left, "/") ? left : left + "/";
		return left == right || StringTools.startsWith(right, prefix);
	}

	static function key(path:String):String return Sys.systemName() == "Windows" ? path.toLowerCase() : path;
	static function newEpoch(root:String):String return Sha256.encode(workspaceSeed(root) + ":" + Sys.time() + ":" + Math.random());
	static function workspaceSeed(root:String):String return root + ":workspace-scm";

	function failed<T>(value:Null<T>, complete:ScmJobResult<T>->Void, code:String, message:String, retryable:Bool = false):ScmJob<T> {
		var job = new ScmJob<T>(nextGeneration++);
		if (job.finish()) complete(new ScmJobResult<T>(job.generation, value, new ScmError(code, message, retryable)));
		return job;
	}
}

private class WorkspaceScmBinding {
	final service:WorkspaceScmService;
	final connection:haxeon.rpc.RpcConnection;
	final grants:Array<String>;
	final localOrigin:Bool;
	final watchers:Map<String, ScmWatchEvent->Void> = [];
	final activeJobs:Array<Void->Void> = [];
	var closed:Bool = false;

	public function new(service:WorkspaceScmService, connection:haxeon.rpc.RpcConnection, grants:Array<String>, localOrigin:Bool) {
		this.service = service;
		this.connection = connection;
		this.grants = grants == null ? [] : grants.copy();
		this.localOrigin = localOrigin;
	}

	public function start():Void->Void {
		connection.register(WorkspaceScmProtocol.REPOSITORIES, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.root == null || request.root.length == 0 || request.root.length > 128) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid SCM root");
				return;
			}
			var cancel:Void->Void = null;
			var job = service.discover(request.root, function(result) {
				untrack(cancel);
				if (closed || context.isCancelled()) return;
				if (result.error != null || result.value == null) {
					var error = result.error;
					fail(context, error == null ? "operation_failed" : error.code,
						error == null ? "Repository discovery returned no result" : error.message, error != null && error.retryable);
					return;
				}
				if (result.value.length > 2048) {
					fail(context, "too_many_repositories", "Repository list exceeds the response limit");
					return;
				}
				var repositories = fitRepositories(service.repositories(request.root), request.root);
				respondSafely(context, {workspace: service.workspace, root: request.root, repositories: repositories});
			});
			cancel = track(job);
		});

		connection.register(WorkspaceScmProtocol.SNAPSHOT, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.repository == null || request.repository.length == 0 || request.repository.length > 256) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid repository identity");
				return;
			}
			if (service.repository(request.repository) == null) {
				fail(context, "not_found", "Repository is unavailable");
				return;
			}
			var snapshot = service.snapshot(request.repository), error = service.error(request.repository);
			if (snapshot == null && error == null) {
				service.refreshNow(request.repository);
				error = {code: "pending", message: "Repository status is still loading", retryable: true};
			}
			if (snapshot != null)
				snapshot = fitSnapshot(request.repository, snapshot, error);
			respondSafely(context, {workspace: service.workspace, repository: request.repository, snapshot: snapshot, error: error});
		});

		connection.register(WorkspaceScmProtocol.BRANCHES, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.repository == null || request.repository.length == 0 || request.repository.length > 256) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid repository identity");
				return;
			}
			var cancel:Void->Void = null;
			var job = service.branches(request.repository, function(result) {
				untrack(cancel);
				if (closed || context.isCancelled()) return;
				if (result.error != null || result.value == null) {
					var error = result.error;
					fail(context, error == null ? "operation_failed" : error.code,
						error == null ? "Branch listing returned no result" : error.message, error != null && error.retryable);
					return;
				}
				if (result.value.length > 4096) {
					fail(context, "too_many_branches", "Branch list exceeds the response limit");
					return;
				}
				var branches = fitBranches(request.repository, [for (branch in result.value) WorkspaceScmService.branchRecord(branch)]);
				respondSafely(context, {workspace: service.workspace, repository: request.repository, branches: branches});
			});
			cancel = track(job);
		});

		connection.register(WorkspaceScmProtocol.ORIGIN, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.repository == null || request.repository.length == 0 || request.repository.length > 256) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid repository identity"); return;
			}
			var cancel:Void->Void = null;
			var job = service.origin(request.repository, function(result) {
				untrack(cancel);
				if (closed || context.isCancelled()) return;
				if (result.error != null || result.value == null) {
					var error = result.error;
					fail(context, error == null ? "not_found" : error.code, error == null ? "Origin is unavailable" : error.message); return;
				}
				respondSafely(context, {workspace:service.workspace, repository:request.repository, origin:result.value});
			});
			cancel = track(job);
		});

		connection.register(WorkspaceScmProtocol.WATCH, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.root == null || request.root.length == 0 || request.root.length > 128 || request.cursor < 0) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid SCM watch");
				return;
			}
			unwatch(request.root);
			var listener:ScmWatchEvent->Void = function(event) {
				if (!closed && connection.isOpen()) connection.notify(WorkspaceScmProtocol.CHANGED, event, WorkspaceScmProtocol.encodeEvent);
			};
			var result = service.watch(request.root, request.epoch, request.cursor, listener);
			if (result == null) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Unknown SCM watch root");
				return;
			}
			watchers.set(request.root, listener);
			context.respond(result);
		});

		connection.register(WorkspaceScmProtocol.UNWATCH, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.root == null || request.root.length == 0 || request.root.length > 128) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid SCM watch root");
				return;
			}
			unwatch(request.root);
			context.respond({unwatched: true});
		});

		connection.register(WorkspaceScmProtocol.ORIGINAL, function(request, context) {
			if (!allowRead(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.repository == null || request.repository.length == 0 || request.repository.length > 256
				|| request.path == null || request.path.length > 4096) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid original-content request");
				return;
			}
			var reference:ScmRef;
			try reference = parseReference(request.reference, request.referenceValue) catch (failure:Dynamic) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, Std.string(failure));
				return;
			}
			var cancel:Void->Void = null;
			var job = service.original(request.repository, reference, request.path, function(result) {
				untrack(cancel);
				if (closed || context.isCancelled()) return;
				if (result.error != null || result.value == null) {
					var error = result.error;
					fail(context, error == null ? "operation_failed" : error.code,
						error == null ? "Original content is unavailable" : error.message, error != null && error.retryable);
					return;
				}
				var maxOriginal = localOrigin ? WorkspaceScmProtocol.ORIGINAL_MAX_BYTES : WorkspaceScmProtocol.REMOTE_ORIGINAL_MAX_BYTES;
				if (result.value.bytes.length > maxOriginal) {
					fail(context, "too_large", "Original content exceeds the RPC response limit");
					return;
				}
				respondSafely(context, {workspace: service.workspace, repository: request.repository,
					bytes: result.value.bytes, binary: result.value.binary});
			});
			cancel = track(job);
		});

		connection.register(WorkspaceScmProtocol.APPLY, function(request, context) {
			if (!allowWrite(context) || !checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (request.repository == null || request.repository.length == 0 || request.repository.length > 256) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid repository identity");
				return;
			}
			if (isRemoteOperation(request.kind) && !has(WorkspaceScmProtocol.REMOTE)) {
				fail(context, "unauthorized", "Git remote access denied");
				return;
			}
			var cancel:Void->Void = null;
			var job = service.apply(request, function(result) {
				untrack(cancel);
				if (closed || context.isCancelled()) return;
				if (result.error != null || result.value == null) {
					var error = result.error;
					fail(context, error == null ? "operation_failed" : error.code,
						error == null ? "SCM operation returned no result" : error.message, error != null && error.retryable);
					return;
				}
				var record = WorkspaceScmService.applyRecord(service.workspace, request.repository,
					request.operationId, result.value);
				record = fitApplyResult(record);
				respondSafely(context, record);
			});
			cancel = track(job);
		});

		connection.register(WorkspaceScmProtocol.TRUST, function(request, context) {
			if (!checkWorkspace(request == null ? null : request.workspace, context)) return;
			if (!localOrigin) {
				fail(context, "local_only", "Trust this repository from the machine running Git");
				return;
			}
			if (request.repository == null || request.repository.length == 0 || request.repository.length > 256) {
				fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid repository identity");
				return;
			}
			if (!service.trust(request.repository)) {
				fail(context, "not_found", "Repository is unavailable");
				return;
			}
			context.respond({workspace: service.workspace, repository: request.repository, trusted: true});
		});

		return function() cleanup();
	}

	function allowRead<T>(context:haxeon.rpc.RpcContext<T>):Bool {
		if (closed || !connection.isOpen()) return false;
		if (!has(WorkspaceScmProtocol.READ)) {
			fail(context, "unauthorized", "Source control read permission was not granted");
			return false;
		}
		return true;
	}

	function allowWrite<T>(context:haxeon.rpc.RpcContext<T>):Bool {
		if (closed || !connection.isOpen()) return false;
		if (!has(WorkspaceScmProtocol.WRITE)) {
			fail(context, "unauthorized", "Source control write permission was not granted");
			return false;
		}
		return true;
	}

	function checkWorkspace<T>(value:Null<String>, context:haxeon.rpc.RpcContext<T>):Bool {
		if (value == service.workspace) return true;
		fail(context, WorkspaceErrorCodes.INVALID_INPUT, "Invalid workspace identity");
		return false;
	}

	function has(capability:String):Bool return grants.indexOf(capability) >= 0;

	/** Remote relay streams cap RPC frames at 65487 B; local pipes allow 262144 B. Leave 1 KiB headroom for RPC envelope. */
	function maxResponseBytes():Int
		return localOrigin ? 261120 : 64463;

	function respondSafely<T>(context:haxeon.rpc.RpcContext<T>, value:T):Void {
		try {
			context.respond(value);
		} catch (_:Dynamic) {
			try fail(context, "response_too_large", "SCM response exceeds the RPC response limit") catch (_:Dynamic) {}
		}
	}

	function fitRepositories(repositories:Array<WorkspaceScmProtocol.WorkspaceScmRepository>, root:String):Array<WorkspaceScmProtocol.WorkspaceScmRepository> {
		var budget = maxResponseBytes();
		if (WorkspaceScmProtocol.REPOSITORIES.encodeResponse({workspace: service.workspace, root: root, repositories: repositories}).length <= budget)
			return repositories;
		var low = 0, high = repositories.length;
		while (low < high) {
			var mid = Std.int((low + high + 1) / 2);
			if (WorkspaceScmProtocol.REPOSITORIES.encodeResponse({workspace: service.workspace, root: root, repositories: repositories.slice(0, mid)}).length <= budget)
				low = mid;
			else
				high = mid - 1;
		}
		return repositories.slice(0, low);
	}

	function fitApplyResult(record:WorkspaceScmProtocol.ScmApplyResult):WorkspaceScmProtocol.ScmApplyResult {
		var budget = maxResponseBytes();
		if (WorkspaceScmProtocol.APPLY.encodeResponse(record).length <= budget)
			return record;
		var message = record.message;
		var snapshot = record.snapshot;
		function make(snap:Null<WorkspaceScmProtocol.WorkspaceScmSnapshot>, msg:Null<String>):WorkspaceScmProtocol.ScmApplyResult {
			return {
				workspace: record.workspace,
				repository: record.repository,
				operationId: record.operationId,
				snapshot: snap,
				message: msg,
				recoveryToken: record.recoveryToken
			};
		}
		if (snapshot != null) {
			var total = 0;
			for (group in snapshot.groups) total += group.resources.length;
			var low = 0, high = total;
			while (low < high) {
				var mid = Std.int((low + high + 1) / 2);
				if (WorkspaceScmProtocol.APPLY.encodeResponse(make(sliceSnapshot(snapshot, mid), message)).length <= budget)
					low = mid;
				else
					high = mid - 1;
			}
			snapshot = sliceSnapshot(snapshot, low);
		}
		var fitted = make(snapshot, message);
		if (WorkspaceScmProtocol.APPLY.encodeResponse(fitted).length <= budget)
			return fitted;
		if (message != null && message.length > 0) {
			var low = 0, high = message.length;
			while (low < high) {
				var mid = Std.int((low + high + 1) / 2);
				var candidate = mid < message.length ? message.substr(0, mid) + "…" : message;
				if (WorkspaceScmProtocol.APPLY.encodeResponse(make(snapshot, candidate)).length <= budget)
					low = mid;
				else
					high = mid - 1;
			}
			fitted = make(snapshot, low < message.length ? message.substr(0, low) + "…" : message);
		}
		return fitted;
	}

	static function sliceSnapshot(snapshot:WorkspaceScmProtocol.WorkspaceScmSnapshot, limit:Int):WorkspaceScmProtocol.WorkspaceScmSnapshot {
		var remaining = limit;
		var groups:Array<WorkspaceScmProtocol.WorkspaceScmGroup> = [];
		for (group in snapshot.groups) {
			var take = remaining <= 0 ? 0 : (group.resources.length <= remaining ? group.resources.length : remaining);
			remaining -= take;
			groups.push({id: group.id, resources: take == 0 ? [] : group.resources.slice(0, take)});
		}
		return {revision: snapshot.revision, head: snapshot.head, groups: groups, truncated: true};
	}

	function fitSnapshot(repository:String, snapshot:WorkspaceScmProtocol.WorkspaceScmSnapshot,
			error:Null<WorkspaceScmProtocol.WorkspaceScmError>):WorkspaceScmProtocol.WorkspaceScmSnapshot {
		var budget = maxResponseBytes();
		if (WorkspaceScmProtocol.SNAPSHOT.encodeResponse({workspace: service.workspace, repository: repository, snapshot: snapshot, error: error}).length <= budget)
			return snapshot;
		var total = 0;
		for (group in snapshot.groups) total += group.resources.length;
		var low = 0, high = total;
		while (low < high) {
			var mid = Std.int((low + high + 1) / 2);
			if (WorkspaceScmProtocol.SNAPSHOT.encodeResponse({workspace: service.workspace, repository: repository, snapshot: sliceSnapshot(snapshot, mid), error: error}).length <= budget)
				low = mid;
			else
				high = mid - 1;
		}
		return sliceSnapshot(snapshot, low);
	}

	function fitBranches(repository:String, branches:Array<WorkspaceScmProtocol.WorkspaceScmBranch>):Array<WorkspaceScmProtocol.WorkspaceScmBranch> {
		var budget = maxResponseBytes();
		if (WorkspaceScmProtocol.BRANCHES.encodeResponse({workspace: service.workspace, repository: repository, branches: branches}).length <= budget)
			return branches;
		// Keep the current branch first when truncating.
		var ordered:Array<WorkspaceScmProtocol.WorkspaceScmBranch> = [];
		for (branch in branches) if (branch.current) ordered.push(branch);
		for (branch in branches) if (!branch.current) ordered.push(branch);
		var low = 0, high = ordered.length;
		while (low < high) {
			var mid = Std.int((low + high + 1) / 2);
			if (WorkspaceScmProtocol.BRANCHES.encodeResponse({workspace: service.workspace, repository: repository, branches: ordered.slice(0, mid)}).length <= budget)
				low = mid;
			else
				high = mid - 1;
		}
		return ordered.slice(0, low);
	}

	function track<T>(job:ScmJob<T>):Void->Void {
		if (job.complete || job.cancelled) return function() {};
		var cancel:Void->Void = null;
		cancel = function() {
			activeJobs.remove(cancel);
			job.cancel();
		};
		activeJobs.push(cancel);
		return cancel;
	}

	function untrack(cancel:Void->Void):Void {
		if (cancel != null) activeJobs.remove(cancel);
	}

	function unwatch(root:String):Void {
		var listener = watchers.get(root);
		if (listener == null) return;
		service.unwatch(root, listener);
		watchers.remove(root);
	}

	function cleanup():Void {
		if (closed) return;
		closed = true;
		for (root in [for (id in watchers.keys()) id]) unwatch(root);
		for (cancel in activeJobs.copy()) cancel();
		activeJobs.truncate(0);
	}

	function fail<T>(context:haxeon.rpc.RpcContext<T>, code:String, message:String, retryable:Bool = false):Void
		context.fail(Remote(code, message, retryable));

	static function parseReference(kind:Null<String>, value:Null<String>):ScmRef {
		return switch kind {
			case "head": ScmRef.Head;
			case "index": ScmRef.Index;
			case "commit":
				if (value == null || value.length == 0 || value.length > 128) throw "Commit reference is missing";
				ScmRef.Commit(value);
			case "conflict":
				var stage = value == null ? null : Std.parseInt(value);
				if (stage == null || stage < 1 || stage > 3) throw "Conflict stage must be 1, 2 or 3";
				ScmRef.ConflictStage(stage);
			default: throw "Unknown original-content reference";
		};
	}

	static function isRemoteOperation(kind:Null<String>):Bool return kind == "fetch" || kind == "pull" || kind == "push";
}
