package app;

import haxe.Int64;
import haxe.io.Bytes;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcHandshake;
import haxeon.rpc.RpcPeerOptions;
import process.ProcessManager;
import scm.RpcScmSource;
import scm.ScmApplyResult;
import scm.ScmJobResult;
import scm.ScmOperation;
import scm.ScmFeatures;
import scm.ScmHead;
import scm.ScmHeadOperation;
import scm.ScmRef;
import scm.ScmRepository;
import scm.ScmRepositoryKind;
import scm.ScmSnapshot;
import scm.fake.FakeScmProvider;
import scm.fake.FakeScmRepositoryScript;
import jobs.JobScheduler;
import workspace.client.WorkspaceScmClient;
import workspace.runtime.WorkspaceScmService;
import workspace.service.WorkspaceScmProtocol;
import workspace.service.WorkspaceService;
import workspace.transport.WorkspaceRpcServer;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcFailures;

private typedef ClientLink = {var connection:RpcConnection; var transport:haxeon.rpc.MessageTransport;}

class WorkspaceScmTestMain {
	static function require(value:Bool, message:String):Void {
		if (!value) throw "Workspace SCM test failed: " + message;
	}

	static function main():Void {
		var args = Sys.args();
		if (args.length != 2) throw "Expected fixture root and trust-store path";
		compatibility();
		serviceAndClient(args[0], args[1]);
		cancellation(args[0] + "-fake", args[1] + ".fake");
		changingRoots(args[0] + "-roots", args[1] + ".roots");
		changingFolders(args[0] + "-folders", args[1] + ".folders");
		remoteWorktreeContainment(args[0] + "-worktree-scope", args[1] + ".worktree-scope");
		Sys.println("PASS: workspace SCM wire compatibility, local-only trust, read/write grants, operation deduplication, stale revisions, original reads and reconnect recovery");
	}

	static function compatibility():Void {
		var legacy:workspace.service.WorkspaceScmProtocol.WorkspaceScmRepository = {
			id:"legacy", provider:"git", root:"/repo", kind:"worktree", trusted:true,
			staging:true, partialStaging:true, amend:true, branches:true, remotes:true, stash:false
		};
		var decoded = std.wire.MessagePack.decode<workspace.service.WorkspaceScmProtocol.WorkspaceScmRepository>(std.wire.MessagePack.encode(legacy)).unwrap();
		require(decoded.worktrees != true, "Legacy repository unexpectedly advertised worktree creation");
		var oldRequest = WorkspaceScmProtocol.SNAPSHOT.decodeRequest(bytes("8301a17702a17263928101a17892c301")).unwrap();
		require(oldRequest.workspace == "w" && oldRequest.repository == "r",
			"an older SCM client must ignore an unknown optional field containing nested values");
		require(WorkspaceScmProtocol.READ == "workspace.scm.read"
			&& WorkspaceScmProtocol.WRITE == "workspace.scm.write"
			&& WorkspaceScmProtocol.REMOTE == "workspace.scm.remote",
			"SCM capabilities must remain stable protocol identifiers");
		// A folder-scoped commit keeps its folders across the wire.
		var scoped = ScmOperation.ScopedCommit("message", true, ["sub/", "docs/"]);
		var request = RpcScmSource.encodeOperation("w", "r", "op", Int64.ofInt(1), scoped);
		var received = WorkspaceScmProtocol.APPLY.decodeRequest(WorkspaceScmProtocol.APPLY.encodeRequest(request)).unwrap();
		require(Std.string(WorkspaceScmService.decodeOperation(received)) == Std.string(scoped), "a scoped commit lost its folders over RPC");
	}

	static function serviceAndClient(root:String, trustPath:String):Void {
		require(Sys.command(gitPath(), ["-C", root, "remote", "add", "origin", "git@github.com:example/project.git"]) == 0,
			"could not set isolated GitHub origin fixture");
		var processes = new ProcessManager(), now = function() return Sys.time() * 1000;
		var workspaces = new WorkspaceService("workspace", "test-epoch", [{id: "work", name: "Work", cwd: root, revision: 1}]);
		var scm = new WorkspaceScmService("workspace", [root], processes, gitPath(), null, trustPath);
		var server = new WorkspaceRpcServer(workspaces, now, null, null, null, null, null, scm);
		var connections:Array<RpcConnection> = [];
		var readGrants = [WorkspaceScmProtocol.READ];
		var readLink = connect(server, readGrants, false, now);
		connections.push(readLink.connection);
		var readClient = new WorkspaceScmClient(readLink.connection);
		var currentClient:Null<WorkspaceScmClient> = readClient;
		var source = new RpcScmSource(function() return currentClient, "workspace", "root", "workspace:fixture-root");
		var changed = 0;
		var removeListener = source.subscribe(function(_, _) changed++);
		var rawRepositories:Null<WorkspaceScmProtocol.ScmRepositoriesResult> = null;
		var rawRepositoryError:Null<haxeon.rpc.RpcError> = null;
		readClient.repositories("workspace", "root", function(value) rawRepositories = value,
			function(error) rawRepositoryError = error);
		wait(server, scm, connections, null, function() return rawRepositories != null || rawRepositoryError != null,
			"workspace RPC repository discovery responds");
		if (rawRepositoryError != null) throw "Workspace SCM discovery failed: " + rawRepositoryError.code() + ": " + RpcFailures.message(rawRepositoryError);
		require(rawRepositories != null && rawRepositories.repositories.length == 1,
			"workspace RPC discovers the real Git repository");
		source.poll();
		wait(server, scm, connections, source, function() return source.repositories().length == 1
			&& source.snapshot(source.repositories()[0].id) != null, "read-only client receives the real Git snapshot");
		var repository = source.repositories()[0];
		require(source.canReadOrigin(repository.id), "Origin capability was not advertised");
		var origin:Null<String> = null;
		source.origin(repository.id, function(result) { if (result.value != null) origin = result.value; });
		wait(server, scm, connections, source, function() return origin != null, "GitHub origin read resolves");
		require(origin == "https://github.com/example/project", "GitHub origin was not canonicalized over RPC");
		var initialSnapshot = source.snapshot(repository.id);
		require(initialSnapshot != null && repository.providerId == "git" && initialSnapshot.head.branch != null,
			"the RPC source decodes the agent's Git repository and branch state");
		require(!source.canWrite(repository.id) && !source.canUseRemotes(repository.id),
			"a read-only RPC source advertised write or remote access");
		if (initialSnapshot == null) throw "Missing initial SCM snapshot";

		var readOnlyError:Null<haxeon.rpc.RpcError> = null;
		readClient.apply({workspace: "workspace", repository: repository.id, operationId: "read-only-write",
			expectedRevision: initialSnapshot.revision, kind: "stage", path: "tracked.txt",
			message: null, amend: null, patch: null, reference: null, remote: null, name: null}, function(_) {
			throw "read-only client staged a file";
		}, function(error) readOnlyError = error);
		wait(server, scm, connections, source, function() return readOnlyError != null,
			"read-only mutation denial returns an RPC error");
		if (readOnlyError == null) throw "Missing read-only authorization error";
		require(readOnlyError.code() == "unauthorized", "read-only mutation is denied by the SCM service");

		var allGrants = [WorkspaceScmProtocol.READ, WorkspaceScmProtocol.WRITE, WorkspaceScmProtocol.REMOTE];
		var remoteAdmin = connect(server, allGrants, false, now);
		connections.push(remoteAdmin.connection);
		var remoteAdminClient = new WorkspaceScmClient(remoteAdmin.connection);
		var remoteTrustError:Null<haxeon.rpc.RpcError> = null;
		remoteAdminClient.trust("workspace", repository.id, function(_) throw "remote device trusted a repository",
			function(error) remoteTrustError = error);
		wait(server, scm, connections, source, function() return remoteTrustError != null,
			"remote trust request returns an RPC error");
		if (remoteTrustError == null) throw "Missing remote trust error";
		require(remoteTrustError.code() == "local_only", "all remote grants still cannot authorize repository trust");
		remoteAdmin.connection.close();
		server.poll();

		var local = connect(server, [WorkspaceScmProtocol.READ], true, now);
		connections.push(local.connection);
		var localClient = new WorkspaceScmClient(local.connection), localTrust:Null<workspace.service.WorkspaceScmProtocol.ScmTrustResult> = null;
		localClient.trust("workspace", repository.id, function(value) localTrust = value, function(error) throw RpcFailures.message(error));
		wait(server, scm, connections, source, function() return localTrust != null,
			"local desktop connection can trust the fixture repository");
		if (localTrust == null) throw "Missing local trust result";
		require(localTrust.trusted, "local trust result is true");

		var staleLink = connect(server, [WorkspaceScmProtocol.WRITE], false, now);
		connections.push(staleLink.connection);
		var staleClient = new WorkspaceScmClient(staleLink.connection), staleError:Null<haxeon.rpc.RpcError> = null;
		var currentForStale = source.snapshot(repository.id);
		if (currentForStale == null) throw "Missing current SCM snapshot for stale-revision fixture";
		var remoteWithoutGrant:Null<haxeon.rpc.RpcError> = null;
		staleClient.apply({workspace: "workspace", repository: repository.id, operationId: "remote-without-grant",
			expectedRevision: currentForStale.revision, kind: "fetch", path: null, message: null, amend: null,
			patch: null, reference: null, remote: null, name: null}, function(_) throw "write-only device fetched a remote",
			function(error) remoteWithoutGrant = error);
		wait(server, scm, connections, source, function() return remoteWithoutGrant != null,
			"write-only remote operation is denied");
		if (remoteWithoutGrant == null) throw "Missing remote capability error";
		require(remoteWithoutGrant.code() == "unauthorized", "remote Git operations require workspace.scm.remote separately from write");
		staleClient.apply({workspace: "workspace", repository: repository.id, operationId: "stale-write",
			expectedRevision: Int64.add(currentForStale.revision, Int64.ofInt(1)), kind: "stage",
			path: "tracked.txt", message: null, amend: null, patch: null, reference: null, remote: null, name: null},
			function(_) throw "stale SCM request was applied", function(error) staleError = error);
		wait(server, scm, connections, source, function() return staleError != null, "stale write fails promptly");
		if (staleError == null) throw "Missing stale revision error";
		require(staleError.code() == "stale_revision", "write-only grants can use the write method and receive stale_revision");
		staleLink.connection.close();
		server.poll();

		var writerGrants = [WorkspaceScmProtocol.READ, WorkspaceScmProtocol.WRITE];
		var writerLink = connect(server, writerGrants, false, now);
		connections.push(writerLink.connection);
		var writerClient = new WorkspaceScmClient(writerLink.connection);
		var writerSource = new RpcScmSource(function() return writerClient, "workspace", "root", "workspace:fixture-root-writer",
			function() return true, function() return true);
		writerSource.poll();
		wait(server, scm, connections, writerSource, function() return writerSource.repositories().length == 1
			&& writerSource.snapshot(repository.id) != null, "write client receives repository snapshot");
		require(writerSource.canWrite(repository.id) && writerSource.canUseRemotes(repository.id),
			"a trusted source with write and remote grants hid its available operations");

		var decoded = false;
		writerSource.originalBytes(repository.id, ScmRef.Head, Bytes.ofString("tracked.txt"), function(result) {
			decoded = result.error == null && result.value != null && result.value.bytes.toString().indexOf("initial") >= 0;
		});
		wait(server, scm, connections, writerSource, function() return decoded, "original content is returned as raw bytes");
		var originalLimit:Null<String> = null;
		writerSource.originalBytes(repository.id, ScmRef.Head, Bytes.ofString("large.txt"), function(result) {
			originalLimit = result.error == null ? "success" : result.error.code;
		});
		wait(server, scm, connections, writerSource, function() return originalLimit != null,
			"oversized original content returns a bounded protocol error");
		require(originalLimit == "too_large", "oversized original content was not rejected with too_large");
		var beforeStage = writerSource.snapshot(repository.id);
		if (beforeStage == null) throw "Missing writer snapshot before staging";
		var beforeStageRevision = beforeStage.revision;
		sys.io.File.saveContent(root + "/tracked.txt", "workspace staged text\n");
		writerSource.refreshNow(repository.id);
		wait(server, scm, connections, writerSource, function() {
			var snapshot = writerSource.snapshot(repository.id);
			return snapshot != null && Int64.compare(snapshot.revision, beforeStageRevision) > 0;
		}, "write client receives a changed snapshot before staging");
		var stageSnapshot = writerSource.snapshot(repository.id);
		if (stageSnapshot == null) throw "Missing writer snapshot for stage operation";
		var stageResult:Null<String> = null;
		writerSource.apply(repository.id, "rpc-stage-tracked", stageSnapshot.revision, ScmOperation.Stage("tracked.txt"), function(result) {
			stageResult = result.error == null ? "success" : result.error.code;
		});
		wait(server, scm, connections, writerSource, function() return stageResult != null,
			"write-granted RPC source completes a stage operation");
		require(stageResult == "success", "write-granted RPC stage failed: " + Std.string(stageResult));
		var operationSnapshot = writerSource.snapshot(repository.id);
		if (operationSnapshot == null) throw "Missing writer snapshot after staging";
		var operationRevision = operationSnapshot.revision;
		wait(server, scm, connections, writerSource, function() {
			var latest = writerSource.snapshot(repository.id);
			return latest != null && Int64.compare(latest.revision, operationRevision) > 0;
		}, "write client receives the refreshed staged snapshot before its next mutation");

		var writerSnapshot = writerSource.snapshot(repository.id);
		if (writerSnapshot == null) throw "Missing writer SCM snapshot";
		var revision = writerSnapshot.revision;
		var worktreeFeature = writerSource.features(repository.id);
		require(worktreeFeature == null || !worktreeFeature.worktrees,
			"Workspace root repository unexpectedly advertised external worktree creation over RPC");
		var escapedTarget = scm.git.GitScmRepositoryHandle.worktreePath(root, "rpc-worktree");
		var worktreeResult:Null<String> = null;
		writerSource.apply(repository.id, "reject-escaped-worktree", revision, ScmOperation.CreateWorktree("rpc-worktree", "rpc-worktree-branch"),
			function(result) worktreeResult = result.error == null ? "success" : result.error.code);
		wait(server, scm, connections, writerSource, function() return worktreeResult != null, "escaped worktree rejection resolves");
		require(worktreeResult == "invalid_directory" && (escapedTarget == null || !sys.FileSystem.exists(escapedTarget)),
			"RPC worktree escaped outside the served workspace root: " + worktreeResult);
		var applied = 0, failures:Array<String> = [];
		writerSource.apply(repository.id, "dedupe-create-branch", revision,
			ScmOperation.CreateBranch("scm-dedupe-test"), function(result) {
				if (result.error != null) failures.push(result.error.code + ": " + result.error.message);
				else if (result.value != null) applied++;
			});
		wait(server, scm, connections, writerSource, function() return applied == 1 || failures.length == 1,
			"branch operation resolves", 12, function() return " (applied=" + applied + ", failures=" + failures.join(",") + ")");
		require(applied == 1 && failures.length == 0,
			"a write-granted source could not create a branch: " + failures.join(", "));
		var replayed:Null<String> = null;
		writerSource.apply(repository.id, "dedupe-create-branch", revision,
			ScmOperation.CreateBranch("scm-dedupe-test"), function(result) replayed = result.error == null ? "success" : result.error.code);
		wait(server, scm, connections, writerSource, function() return replayed != null, "completed operation result remains deduplicated");
		require(replayed == "success", "completed operation replay returns the prior result");

		var beforeSnapshot = source.snapshot(repository.id);
		if (beforeSnapshot == null) throw "Missing reader SCM snapshot before reconnect";
		var beforeChange = beforeSnapshot.revision;
		sys.io.File.saveContent(root + "/tracked.txt", "changed while disconnected\n");
		require(Sys.command(gitPath(), ["-C", root, "diff", "--quiet", "--", "tracked.txt"]) != 0,
			"fixture mutation is visible to Git before reconnect");
	readLink.connection.close();
	currentClient = null;
	source.poll();
	server.poll();
	require(scm.refreshNow(repository.id), "workspace SCM refresh accepts the disconnected-reader fixture");
		wait(server, scm, connections, writerSource, function() {
			var snapshot = scm.snapshot(repository.id);
			return snapshot != null && Int64.compare(snapshot.revision, beforeChange) > 0;
		}, "Git snapshot advances while the reader is disconnected", 12, function() {
			var snapshot = scm.snapshot(repository.id);
			return " (priorRevision=" + Int64.toStr(beforeChange) + ", currentRevision="
				+ (snapshot == null ? "none" : Int64.toStr(snapshot.revision)) + ")";
		});
		var replayLink = connect(server, readGrants, false, now);
		connections.push(replayLink.connection);
		currentClient = new WorkspaceScmClient(replayLink.connection);
		source.poll();
		var recovered = false;
		wait(server, scm, connections, source, function() {
			var snapshot = source.snapshot(repository.id);
			recovered = snapshot != null && Int64.compare(snapshot.revision, beforeChange) > 0;
			return recovered;
		}, "RPC SCM source resubscribes and reconciles missed events after reconnect");
		require(changed > 0 && source.connected(), "reconnected source publishes the updated snapshot");

		removeListener();
		source.dispose();
		writerSource.dispose();
		for (connection in connections) connection.close();
		server.dispose();
		scm.dispose();
		processes.shutdown();
	}

	static function cancellation(root:String, trustPath:String):Void {
		// The fake provider has no repository on disk, but a workspace root must still be a directory.
		if (!sys.FileSystem.exists(root)) sys.FileSystem.createDirectory(root);
		var scheduler = new JobScheduler(), fake = new FakeScmProvider(scheduler), normalizedRoot = normalize(root);
		var snapshot = new ScmSnapshot(Int64.ofInt(1), new ScmHead("main", null, false, null, 0, 0, false, ScmHeadOperation.None), []);
		var script = new FakeScmRepositoryScript(new ScmRepository("fake-repository", "fake", normalizedRoot,
			ScmRepositoryKind.Worktree, null, true), new ScmFeatures(true), [snapshot], 0);
		fake.add(script);
		var processes = new ProcessManager(), now = function() return Sys.time() * 1000;
		var workspaces = new WorkspaceService("workspace", "fake-epoch", [{id: "work", name: "Work", cwd: root, revision: 1}]);
		var scm = new WorkspaceScmService("workspace", [root], processes, null, fake, trustPath, scheduler);
		var server = new WorkspaceRpcServer(workspaces, now, null, null, null, null, null, scm);
		var grants = [WorkspaceScmProtocol.READ, WorkspaceScmProtocol.WRITE];
		var link = connect(server, grants, false, now), connections = [link.connection];
		var client = new WorkspaceScmClient(link.connection), source = new RpcScmSource(function() return client,
			"workspace", "root", "workspace:fake-cancellation");
		source.poll();
		wait(server, scm, connections, source, function() return source.repositories().length == 1
			&& source.snapshot("fake-repository") != null && scm.watchCountForTest("root") == 1,
			"fake repository and live watch are ready before the cancellable operation");
		var dedupeResults = 0, dedupeErrors:Array<String> = [];
		for (_ in 0...2) source.apply("fake-repository", "dedupe-fake-operation", Int64.ofInt(1),
			ScmOperation.Stage("tracked.txt"), function(result) {
				if (result.error != null) dedupeErrors.push(result.error.code);
				else if (result.value != null) dedupeResults++;
			});
		wait(server, scm, connections, source, function() return dedupeResults == 2 || dedupeErrors.length == 2,
			"duplicate fake-provider operation resolves");
		require(dedupeResults == 2 && dedupeErrors.length == 0 && script.operations.length == 1,
			"duplicate operation id executes the provider once and returns its result to both callers");
		var replayed = false;
		source.apply("fake-repository", "dedupe-fake-operation", Int64.ofInt(1), ScmOperation.Stage("tracked.txt"),
			function(result) replayed = result.error == null && result.value != null);
		wait(server, scm, connections, source, function() return replayed, "fake-provider result remains deduplicated");
		require(script.operations.length == 1, "completed operation replay does not call the provider again");
		script.latencySteps = 100000;
		var operationCompleted = false;
		source.apply("fake-repository", "cancelled-operation", Int64.ofInt(1), ScmOperation.Stage("tracked.txt"),
			function(_) operationCompleted = true);
		wait(server, scm, connections, source, function() return script.operations.length == 2,
			"SCM apply reaches the repository operation queue");
		link.transport.close();
		server.poll();
		require(scm.watchCountForTest("root") == 0, "closing a revoked device removes its SCM watch");
		source.dispose();
		wait(server, scm, connections, null, function() return script.cancelledOperations == 1,
			"transport revocation cancels the in-flight SCM apply");
		require(!operationCompleted, "a cancelled RPC operation does not publish a stale completion");
		server.dispose();
		scm.dispose();
		processes.shutdown();
	}

	/** Two attached folders and a group folder outside both, each its own repository, attached and detached live. */
	static function changingRoots(parent:String, trustPath:String):Void {
		var folders = [for (name in ["first", "second", "outside"]) parent + "/" + name];
		for (folder in folders) {
			sys.FileSystem.createDirectory(folder);
			require(Sys.command(gitPath(), ["init", "-q", folder]) == 0, "git init of " + folder);
		}
		var processes = new ProcessManager();
		var scm = new WorkspaceScmService("workspace", [folders[0], folders[1]], processes, gitPath(), null, trustPath);
		require(scm.rootPath("root") == normalize(folders[0]) && scm.rootPath("root-1") == normalize(folders[1]), "initial roots");
		scm.setRoots(folders);
		require(scm.rootPath("root") == normalize(folders[0]) && scm.rootPath("root-1") == normalize(folders[1])
			&& scm.rootPath("root-2") == normalize(folders[2]), "an attached folder joins with the others' ids intact");
		for (id in ["root", "root-1", "root-2"]) {
			var done = false;
			scm.discover(id, function(_) done = true);
			var deadline = Sys.time() + 12;
			while (!done && Sys.time() < deadline) { scm.poll(); Sys.sleep(0.001); }
			require(done && scm.repositories(id).length == 1, "repository discovered under " + id);
		}
		var detached = scm.repositories("root-1")[0].id;
		scm.setRoots([folders[0], folders[2]]);
		require(scm.rootPath("root-1") == null && scm.rootPath("root-2") == normalize(folders[2]), "a detached folder lost its root only");
		require(scm.repositories("root-1").length == 0 && scm.repository(detached) == null, "a detached folder's repositories are gone");
		require(scm.repositories("root-2").length == 1, "another root kept its repositories");
		scm.setRoots(folders);
		require(scm.rootPath("root-1") == null && scm.rootPath("root-3") == normalize(folders[1]), "a folder attached again gets a new id");
		// Detaching the first folder hands `root` to the next, with its repositories.
		scm.setRoots([folders[1], folders[2]]);
		require(scm.rootPath("root") == normalize(folders[1]) && scm.rootPath("root-3") == null, "the first detach did not promote the next");
		var promoted = false;
		scm.discover("root", function(_) promoted = true);
		var promotedDeadline = Sys.time() + 12;
		while (!promoted && Sys.time() < promotedDeadline) { scm.poll(); Sys.sleep(0.001); }
		require(promoted && scm.repositories("root").length == 1, "the promoted root has its repository");
		scm.dispose();
		processes.shutdown();
	}

	/** A folder change serves the usable folders, reports the rest, records them, and a failed one changes nothing. */
	static function changingFolders(parent:String, trustPath:String):Void {
		if (!sys.FileSystem.exists(parent)) sys.FileSystem.createDirectory(parent);
		var names = ["alpha", "beta", "gamma"];
		var folders = [for (name in names) parent + "/" + name];
		for (folder in folders) sys.FileSystem.createDirectory(folder);
		var nested = folders[0] + "/nested";
		sys.FileSystem.createDirectory(nested);
		var state = parent + "/state";
		require(AgentNative.prepareDirectory(state), "the state folder is private");
		var identityPath = haxe.io.Path.join([sys.FileSystem.fullPath(state), "workspace.json"]);
		AgentStateIdentity.forWorkspace("workspace-id", [folders[0], folders[1]], null).write(identityPath);
		var processes = new ProcessManager();
		var files = new workspace.runtime.WorkspaceFileService("workspace", [folders[0], folders[1]], function() return 1000.0);
		var scm = new WorkspaceScmService("workspace", [folders[0], folders[1]], processes, gitPath(), null, trustPath);
		var change = function(requested:Array<String>) return workspace.runtime.WorkspaceFolderChange.apply(requested, sys.FileSystem.fullPath(state), folders[0], files, scm);
		// A nested and a deleted folder are left out; the others are served and recorded.
		var result = change([folders[0], nested, parent + "/deleted", folders[2]]);
		require(result.folders.length == 2 && result.skipped.length == 2, "the usable folders are served and the rest reported");
		require(files.paths().length == 2 && scm.rootPath("root") == normalize(folders[0]) && scm.rootPath("root-1") == null
			&& scm.rootPath("root-2") == normalize(folders[2]), "the usable folders are served, ids intact for the one that stayed");
		var recorded = AgentStateIdentity.read(identityPath);
		require(recorded.folders.length == 2 && recorded.folders[1] == result.folders[1], "the served folders are recorded");
		// A failure while the file service builds the new set restores the identity and changes no root.
		var idBefore = scm.rootPath("root-2");
		var pathsBefore = files.paths();
		files.beforeCommit = function() throw "injected failure";
		var injected = false;
		try change([folders[0], folders[1]]) catch (_:Dynamic) injected = true;
		files.beforeCommit = null;
		var kept = AgentStateIdentity.read(identityPath);
		require(injected && files.paths().join("|") == pathsBefore.join("|") && scm.rootPath("root-2") == idBefore
			&& scm.rootPath("root-1") == null && kept.folders.join("|") == recorded.folders.join("|"),
			"a failed file service change left roots, ids or the identity altered");
		// A failure before anything changes leaves the roots, their ids and the file alone.
		sys.io.File.saveContent(identityPath, "not json");
		var failed = false;
		try change([folders[0], folders[1]]) catch (_:Dynamic) failed = true;
		require(failed, "an unreadable identity refuses the change");
		require(files.paths().length == 2 && scm.rootPath("root-2") == idBefore && scm.rootPath("root-1") == null,
			"a refused change left the roots and their ids as they were");
		files.dispose();
		scm.dispose();
		processes.shutdown();
	}

	/** Sub-repositories whose sibling `<repo>-worktrees/<dir>` stays inside the served workspace root allow RPC worktrees. */
	static function remoteWorktreeContainment(parent:String, trustPath:String):Void {
		if (!sys.FileSystem.exists(parent)) sys.FileSystem.createDirectory(parent);
		var subrepo = parent + "/subrepo";
		if (!sys.FileSystem.exists(subrepo)) sys.FileSystem.createDirectory(subrepo);
		require(Sys.command(gitPath(), ["init", "-q", subrepo]) == 0, "git init of nested subrepo");
		require(Sys.command(gitPath(), ["-C", subrepo, "config", "user.name", "SCM Test"]) == 0, "git config user.name");
		require(Sys.command(gitPath(), ["-C", subrepo, "config", "user.email", "scm@example.invalid"]) == 0, "git config user.email");
		require(Sys.command(gitPath(), ["-C", subrepo, "config", "commit.gpgsign", "false"]) == 0, "git config commit.gpgsign");
		sys.io.File.saveContent(subrepo + "/tracked.txt", "nested initial\n");
		require(Sys.command(gitPath(), ["-C", subrepo, "add", "tracked.txt"]) == 0, "git add nested tracked.txt");
		require(Sys.command(gitPath(), ["-C", subrepo, "commit", "-q", "-m", "nested initial"]) == 0, "git commit nested initial");
		var processes = new ProcessManager(), now = function() return Sys.time() * 1000;
		var workspaces = new WorkspaceService("workspace", "worktree-epoch", [{id: "work", name: "Work", cwd: parent, revision: 1}]);
		var scm = new WorkspaceScmService("workspace", [parent], processes, gitPath(), null, trustPath);
		var server = new WorkspaceRpcServer(workspaces, now, null, null, null, null, null, scm);
		var connections:Array<RpcConnection> = [];
		var local = connect(server, [WorkspaceScmProtocol.READ], true, now);
		connections.push(local.connection);
		var localClient = new WorkspaceScmClient(local.connection);
		var discovered:Null<WorkspaceScmProtocol.ScmRepositoriesResult> = null;
		localClient.repositories("workspace", "root", value -> discovered = value, error -> throw RpcFailures.message(error));
		wait(server, scm, connections, null, function() return discovered != null, "subrepo discovery completes");
		if (discovered == null || discovered.repositories.length != 1)
			throw "Workspace SCM test failed: nested subrepo was not discovered under workspace root";
		var repoId = discovered.repositories[0].id;
		var trusted = false;
		localClient.trust("workspace", repoId, value -> trusted = value.trusted, error -> throw RpcFailures.message(error));
		wait(server, scm, connections, null, function() return trusted, "nested subrepo trusted locally");
		var writerLink = connect(server, [WorkspaceScmProtocol.READ, WorkspaceScmProtocol.WRITE], false, now);
		connections.push(writerLink.connection);
		var writerClient = new WorkspaceScmClient(writerLink.connection);
		var writerSource = new RpcScmSource(function() return writerClient, "workspace", "root", "workspace:subrepo-writer",
			function() return true, function() return false);
		writerSource.poll();
		wait(server, scm, connections, writerSource, function() return writerSource.repositories().length == 1
			&& writerSource.snapshot(repoId) != null, "remote writer sees nested subrepo snapshot");
		var features = writerSource.features(repoId);
		require(features != null && features.worktrees, "Trusted nested subrepo inside workspace root did not advertise worktree capability");
		var normalizedSubrepo = normalize(subrepo), normalizedParent = normalize(parent);
		var worktreeTarget = scm.git.GitScmRepositoryHandle.worktreePath(normalizedSubrepo, "rpc-worktree");
		if (worktreeTarget == null) throw "worktreePath returned null for nested subrepo";
		require(workspace.client.SessionFileScope.allowsWorktreeDestination(normalizedParent, worktreeTarget, false,
			workspace.client.SessionLinkTarget.relativeWithin),
			"SessionFileScope rejected an in-root remote worktree destination");
		require(!workspace.client.SessionFileScope.allowsWorktreeDestination(normalizedSubrepo, worktreeTarget, false,
			workspace.client.SessionLinkTarget.relativeWithin),
			"SessionFileScope allowed an out-of-root remote worktree destination");
		require(workspace.client.SessionFileScope.allowsWorktreeDestination(normalizedSubrepo, worktreeTarget, true,
			workspace.client.SessionLinkTarget.relativeWithin),
			"SessionFileScope rejected a local sibling worktree destination");
		var snapshot = writerSource.snapshot(repoId);
		if (snapshot == null) throw "Missing nested subrepo snapshot";
		var worktreeResult:Null<String> = null;
		writerSource.apply(repoId, "dedupe-subrepo-worktree", snapshot.revision,
			ScmOperation.CreateWorktree("rpc-worktree", "rpc-worktree-branch"),
			function(result) worktreeResult = result.error == null ? "success" : result.error.code);
		wait(server, scm, connections, writerSource, function() return worktreeResult != null, "in-root subrepo worktree resolves");
		require(worktreeResult == "success" && sys.FileSystem.exists(worktreeTarget + "/tracked.txt")
			&& !sys.FileSystem.exists(subrepo + "/rpc-worktree"),
			"In-root RPC worktree was not created at sibling path inside workspace root: " + worktreeResult);
		worktreeResult = null;
		writerSource.apply(repoId, "dedupe-subrepo-worktree", snapshot.revision,
			ScmOperation.CreateWorktree("rpc-worktree", "rpc-worktree-branch"),
			function(result) worktreeResult = result.error == null ? "success" : result.error.code);
		wait(server, scm, connections, writerSource, function() return worktreeResult != null, "in-root worktree retry resolves");
		require(worktreeResult == "success", "In-root worktree retry did not return its recorded outcome");
		writerSource.dispose();
		for (connection in connections) connection.close();
		server.dispose();
		scm.dispose();
		processes.shutdown();
	}

	static function connect(server:WorkspaceRpcServer, grants:Array<String>, local:Bool, clock:Void->Float):ClientLink {
		var pair = MemoryTransport.pair(1024 * 1024, 64);
		// A device's stream reaches the service as exohost forwards it: its first message is exohost's intro with the device's grants.
		if (!local) pair.client.send(workspace.transport.ForwardedStream.intro("device", grants));
		server.acceptTestLocal(pair.server);
		var options = new RpcPeerOptions("exosuit-agent/1", grants, [], 5000, 262144, 32, 1048576);
		var handshake = RpcHandshake.client(pair.client, new ClockTimeSource(clock), options, grants), deadline = Sys.time() + 5;
		while (!handshake.isFinished() && Sys.time() < deadline) {
			server.poll();
			handshake.poll();
		}
		require(handshake.isFinished() && handshake.connection != null, "workspace SCM RPC handshake completes");
		return {connection: handshake.connection, transport: pair.client};
	}

	static function wait(server:WorkspaceRpcServer, scm:WorkspaceScmService, connections:Array<RpcConnection>,
			source:Null<RpcScmSource>, complete:Void->Bool, message:String, timeout:Float = 12,
			diagnostic:Null<Void->String> = null):Void {
		var deadline = Sys.time() + timeout;
		while (!complete() && Sys.time() < deadline) {
			scm.poll();
			server.poll();
			for (connection in connections) if (connection.isOpen()) connection.poll(32, 262144);
			if (source != null) source.poll();
			Sys.sleep(0.001);
		}
		if (!complete()) {
			var detail = "";
			if (source != null) {
				detail = " (connected=" + source.connected() + ", repositories=" + source.repositories().length;
				for (repository in source.repositories()) {
					var snapshot = source.snapshot(repository.id), error = source.error(repository.id);
					detail += ", " + repository.id + ":snapshot=" + (snapshot == null ? "none" : "present")
						+ ",error=" + (error == null ? "none" : error.code);
				}
				detail += ")";
			}
			throw "Workspace SCM test failed: " + message + detail + (diagnostic == null ? "" : diagnostic());
		}
	}

	static function gitPath():String {
		var configured = Sys.getEnv("EXOSUITE_GIT_BIN");
		return configured == null || configured.length == 0 ? "git" : configured;
	}

	static function normalize(path:String):String {
		var value = StringTools.replace(sys.FileSystem.fullPath(path), "\\", "/");
		while (value.length > 1 && StringTools.endsWith(value, "/")) value = value.substring(0, value.length - 1);
		return value;
	}

	static function bytes(hex:String):Bytes {
		var result = Bytes.alloc(Std.int(hex.length / 2));
		for (index in 0...result.length) result.set(index, Std.parseInt("0x" + hex.substr(index * 2, 2)));
		return result;
	}
}
