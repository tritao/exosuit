package scm.smartlog;

import haxe.io.Bytes;
import jobs.JobHandle;
import jobs.JobScheduler;
import jobs.JobTask;
import process.ProcessManager;
import scm.ScmError;
import scm.ScmJob;
import scm.ScmJobResult;
import scm.git.GitCommandResult;
import scm.git.GitProcess;
import scm.git.GitScmProvider;
import scm.git.GitScmRepositoryHandle;
import scm.git.GitVersion;
import scm.smartlog.SmartLogModels;
import sys.FileSystem;
import sys.io.File;
import sys.thread.Mutex;
import workspace.PathKey;

private typedef HeadStateFlags = {
	var rebase:Bool;
	var merge:Bool;
}

private class BackgroundIoTask<T> implements JobTask {
	final name:String;
	final work:(Void->Bool)->T;
	final fallback:T;
	final complete:T->Void;
	final mutex:Mutex = new Mutex();
	var started:Bool = false;
	var finished:Bool = false;
	var cancelled:Bool = false;
	var result:Null<T> = null;

	public function new(name:String, work:(Void->Bool)->T, fallback:T, complete:T->Void) {
		this.name = name;
		this.work = work;
		this.fallback = fallback;
		this.complete = complete;
	}

	public function step():Bool {
		mutex.acquire();
		var isCancelled = cancelled;
		var isStarted = started;
		var isFinished = finished;
		var out = result;
		mutex.release();

		if (isCancelled) return true;
		if (!isStarted) {
			mutex.acquire();
			started = true;
			mutex.release();
			try {
				core.Threads.start(name, runWorker);
			} catch (_:Dynamic) {
				mutex.acquire();
				result = fallback;
				finished = true;
				mutex.release();
			}
			return false;
		}
		if (!isFinished) return false;
		complete(out == null ? fallback : out);
		return true;
	}

	public function cancel():Void {
		mutex.acquire();
		cancelled = true;
		mutex.release();
	}

	function isCancelledFlag():Bool {
		mutex.acquire();
		var flag = cancelled;
		mutex.release();
		return flag;
	}

	function runWorker():Void {
		var out:T = fallback;
		try {
			out = work(isCancelledFlag);
		} catch (_:Dynamic) {
			out = fallback;
		}
		mutex.acquire();
		result = out;
		finished = true;
		mutex.release();
	}
}

private typedef ParsedRef = {
	var refname:String;
	var objectname:String;
	var isHead:Bool;
	var symref:String;
}

private typedef ParsedLogCommit = {
	var hash:String;
	var shortHash:String;
	var parents:Array<String>;
	var author:String;
	var timestamp:Int;
	var subject:String;
	var body:String;
	var filesChanged:Int;
	var insertions:Int;
	var deletions:Int;
	var touchesSubmodule:Bool;
}

/**
	Asynchronous Git SmartLog snapshot and multi-scope diff reader.
	Runs read-only Git commands via `GitProcess` so the UI thread never blocks, and enforces
	the repository trust boundary (`restricted = !repo.trusted` + empty `core.hooksPath` + `--no-textconv`).
**/
class GitSmartLogReader {
	static inline final MAX_DRAFT_COMMITS = 120;
	static inline final RECENT_TRUNK_FALLBACK = 6;
	static inline final MAX_DIFF_BYTES = 4 * 1024 * 1024;
	static inline final MAX_UNTRACKED_PREVIEWS = 30;
	static inline final MAX_UNTRACKED_FILE_BYTES = 65536;
	static inline final LOG_FORMAT = "%x1e%H%x1f%h%x1f%P%x1f%an%x1f%ct%x1f%s%x1f%b%x1d";

	final git:GitProcess;
	final scheduler:JobScheduler;
	var nextRevision:Int = 1;

	public function new(processes:ProcessManager, scheduler:JobScheduler, ?gitPath:String, ?emptyHooksPath:String,
			?existingProcess:GitProcess) {
		this.scheduler = scheduler;
		if (existingProcess != null) {
			this.git = existingProcess;
		} else {
			var hooksPath = emptyHooksPath != null && emptyHooksPath.length > 0 ? emptyHooksPath : GitScmProvider.defaultHooksPath();
			this.git = new GitProcess(processes, scheduler, gitPath, hooksPath);
		}
	}

	function ensureGitVersion(generation:Int, setProbe:ScmJob<GitVersion>->Void, onReady:Void->Void, onError:ScmError->Void):Void {
		if (git.version != null) {
			onReady();
			return;
		}
		var probeJob = git.probeVersion(generation, function(res) {
			if (res.error != null) {
				onError(res.error);
			} else {
				onReady();
			}
		});
		setProbe(probeJob);
	}

	/** Reads the SmartLog graph snapshot (refs, worktrees, submodules, draft stacks, trunk anchors) for one repo. */
	public function readSnapshot(repositoryId:String, root:String, generation:Int,
			complete:ScmJobResult<SmartLogSnapshot>->Void, restricted:Bool = false):ScmJob<SmartLogSnapshot> {
		var activeVersionProbe:Null<ScmJob<GitVersion>> = null;
		var activeChild:Null<ScmJob<GitCommandResult>> = null;
		var activeIoHandle:Null<JobHandle> = null;
		var job = new ScmJob<SmartLogSnapshot>(generation, function() {
			if (activeVersionProbe != null) activeVersionProbe.cancel();
			if (activeChild != null) activeChild.cancel();
			if (activeIoHandle != null) scheduler.cancel(activeIoHandle);
		});

		var refs:Array<ParsedRef> = [];
		var headHash:Null<String> = null;
		var headBranch:Null<String> = null;
		var trunkRef:Null<String> = null;
		var trunkHash:Null<String> = null;
		var rebaseInProgress = false;
		var mergeInProgress = false;
		var worktrees:Array<SmartLogWorktree> = [];
		var submodules:Array<SmartLogSubmoduleStatus> = [];
		var draftCommits:Array<ParsedLogCommit> = [];
		var publicCommits:Array<ParsedLogCommit> = [];

		function fail(error:ScmError):Void {
			if (job.finish()) complete(new ScmJobResult<SmartLogSnapshot>(generation, null, error));
		}

		function finishSnapshot():Void {
			if (job.cancelled || job.complete) return;
			var normalizedRoot = PathKey.of(root, false);
			var refsByHash:Map<String, Array<SmartLogRef>> = [];
			function addRef(hash:String, ref:SmartLogRef):Void {
				if (hash == null || hash.length == 0) return;
				var list = refsByHash.get(hash);
				if (list == null) { list = []; refsByHash.set(hash, list); }
				list.push(ref);
			}

			for (r in refs) {
				if (r.symref.length > 0) continue;
				if (StringTools.startsWith(r.refname, "refs/heads/")) {
					var shortName = r.refname.substr("refs/heads/".length);
					addRef(r.objectname, new SmartLogRef(shortName, SmartLogRefKind.LocalBranch, r.isHead));
				} else if (StringTools.startsWith(r.refname, "refs/remotes/")) {
					var shortName = r.refname.substr("refs/remotes/".length);
					if (!StringTools.endsWith(shortName, "/HEAD")) {
						var isTrunk = trunkRef != null && r.refname == trunkRef;
						addRef(r.objectname, new SmartLogRef(shortName, SmartLogRefKind.RemoteBranch, isTrunk));
					}
				} else if (StringTools.startsWith(r.refname, "refs/tags/")) {
					var shortName = r.refname.substr("refs/tags/".length);
					addRef(r.objectname, new SmartLogRef(shortName, SmartLogRefKind.Tag, false));
				}
			}

			var worktreesByHash:Map<String, Array<String>> = [];
			for (wt in worktrees) {
				if (wt.headHash == null || wt.headHash.length == 0) continue;
				var list = worktreesByHash.get(wt.headHash);
				if (list == null) { list = []; worktreesByHash.set(wt.headHash, list); }
				if (list.indexOf(wt.path) < 0) list.push(wt.path);
				if (!wt.isCurrent && wt.branch == null) {
					addRef(wt.headHash, new SmartLogRef(baseName(wt.path), SmartLogRefKind.WorktreeHead, false, wt.path));
				}
			}

			var draftHashes:Map<String, Bool> = [];
			for (d in draftCommits) draftHashes.set(d.hash, true);

			var commits:Array<SmartLogCommit> = [];
			var emitted:Map<String, Bool> = [];
			function pushCommit(parsed:ParsedLogCommit, isPublic:Bool):Void {
				if (emitted.exists(parsed.hash)) return;
				emitted.set(parsed.hash, true);
				var cRefs = refsByHash.get(parsed.hash);
				var cWts = worktreesByHash.get(parsed.hash);
				var isHead = headHash != null && parsed.hash == headHash;
				commits.push(new SmartLogCommit(
					parsed.hash, parsed.shortHash, parsed.parents, parsed.subject, parsed.body,
					parsed.author, parsed.timestamp, isPublic, isHead,
					cRefs == null ? [] : cRefs, cWts == null ? [] : cWts,
					parsed.filesChanged, parsed.insertions, parsed.deletions, parsed.touchesSubmodule
				));
			}

			for (d in draftCommits) pushCommit(d, false);
			for (p in publicCommits) if (!draftHashes.exists(p.hash)) pushCommit(p, true);

			var trunkDisplay = trunkRef == null ? null : displayRefName(trunkRef);
			var snapshot = new SmartLogSnapshot(
				repositoryId, normalizedRoot, trunkDisplay, trunkHash, headHash, headBranch,
				commits, worktrees, submodules, rebaseInProgress, mergeInProgress, nextRevision++
			);
			if (job.finish()) complete(new ScmJobResult<SmartLogSnapshot>(generation, snapshot));
		}

		function stepPublicAnchors():Void {
			if (job.cancelled || job.complete) return;
			var submodulePaths:Map<String, Bool> = [];
			for (sm in submodules) submodulePaths.set(sm.path, true);

			var draftHashes:Map<String, Bool> = [];
			for (d in draftCommits) draftHashes.set(d.hash, true);

			var anchorHashes:Array<String> = [];
			var seenAnchors:Map<String, Bool> = [];
			function addAnchor(h:Null<String>):Void {
				if (h == null || h.length == 0 || draftHashes.exists(h) || seenAnchors.exists(h)) return;
				seenAnchors.set(h, true);
				anchorHashes.push(h);
			}

			addAnchor(trunkHash);
			for (d in draftCommits) for (p in d.parents) addAnchor(p);
			for (wt in worktrees) if (wt.headHash != null && !draftHashes.exists(wt.headHash)) addAnchor(wt.headHash);
			if (headHash != null && !draftHashes.exists(headHash)) addAnchor(headHash);

			if (anchorHashes.length == 0) {
				finishSnapshot();
				return;
			}

			var fetchRecentTrunk = draftCommits.length == 0 && trunkHash != null;
			var args:Array<String>;
			if (fetchRecentTrunk) {
				args = ["log", "--topo-order", "-m", "--first-parent", "--max-count=" + RECENT_TRUNK_FALLBACK,
					"--format=" + LOG_FORMAT, "--numstat", trunkHash];
			} else {
				args = ["log", "--no-walk=sorted", "-m", "--first-parent", "--format=" + LOG_FORMAT, "--numstat"];
				for (a in anchorHashes) args.push(a);
			}

			activeChild = git.run(args, root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.error == null && res.value != null) {
					publicCommits = parseLogOutput(res.value.stdout.toString(), submodulePaths);
				}
				if (fetchRecentTrunk) {
					var present:Map<String, Bool> = [];
					for (p in publicCommits) present.set(p.hash, true);
					var missing:Array<String> = [for (a in anchorHashes) if (!present.exists(a)) a];
					if (missing.length > 0) {
						var extraArgs = ["log", "--no-walk=sorted", "-m", "--first-parent", "--format=" + LOG_FORMAT, "--numstat"];
						for (m in missing) extraArgs.push(m);
						activeChild = git.run(extraArgs, root, generation, function(extraRes) {
							if (job.cancelled || job.complete) return;
							if (extraRes.error == null && extraRes.value != null) {
								for (p in parseLogOutput(extraRes.value.stdout.toString(), submodulePaths))
									if (!present.exists(p.hash)) publicCommits.push(p);
							}
							finishSnapshot();
						}, true, restricted, 4 * 1024 * 1024);
						return;
					}
				}
				finishSnapshot();
			}, true, restricted, 8 * 1024 * 1024);
		}

		function stepDraftCommits():Void {
			if (job.cancelled || job.complete) return;
			var submodulePaths:Map<String, Bool> = [];
			for (sm in submodules) submodulePaths.set(sm.path, true);

			var tips:Array<String> = [];
			var seenTips:Map<String, Bool> = [];
			function addTip(h:Null<String>):Void {
				if (h == null || h.length == 0 || seenTips.exists(h)) return;
				seenTips.set(h, true);
				tips.push(h);
			}
			addTip(headHash);
			for (r in refs) {
				if (r.symref.length == 0 && StringTools.startsWith(r.refname, "refs/heads/")) addTip(r.objectname);
			}
			for (wt in worktrees) {
				if (!wt.bare) addTip(wt.headHash);
			}

			if (tips.length == 0) {
				finishSnapshot();
				return;
			}

			var args:Array<String> = [
				"log", "--topo-order", "-m", "--first-parent",
				"--max-count=" + MAX_DRAFT_COMMITS, "--format=" + LOG_FORMAT, "--numstat"
			];
			for (t in tips) args.push(t);
			if (trunkHash != null && trunkHash.length > 0) {
				args.push("--not");
				args.push(trunkHash);
			}

			activeChild = git.run(args, root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.error == null && res.value != null) {
					draftCommits = parseLogOutput(res.value.stdout.toString(), submodulePaths);
				}
				stepPublicAnchors();
			}, true, restricted, 8 * 1024 * 1024);
		}

		function stepSubmodules():Void {
			if (job.cancelled || job.complete) return;
			// Do not traverse submodule config in untrusted repositories.
			if (restricted) {
				stepDraftCommits();
				return;
			}
			activeChild = git.run(["submodule", "status"], root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.error == null && res.value != null) {
					submodules = parseSubmoduleStatus(res.value.stdout.toString());
				}
				stepDraftCommits();
			}, true, restricted, 2 * 1024 * 1024);
		}

		function stepWorktrees():Void {
			if (job.cancelled || job.complete) return;
			activeChild = git.run(["worktree", "list", "--porcelain"], root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.error == null && res.value != null) {
					worktrees = parseWorktrees(res.value.stdout.toString(), root);
				}
				stepSubmodules();
			}, true, restricted, 2 * 1024 * 1024);
		}

		function stepHeadAndState():Void {
			if (job.cancelled || job.complete) return;
			activeChild = git.run([
				"rev-parse", "--git-path", "rebase-merge", "--git-path", "rebase-apply",
				"--git-path", "MERGE_HEAD", "--verify", "--quiet", "HEAD"
			], root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.value != null) {
					var lines = splitCleanLines(res.value.stdout.toString());
					if (lines.length >= 4 && isHexHash(lines[3])) headHash = lines[3];
					if (lines.length >= 3) {
						var rebaseMergePath = lines[0];
						var rebaseApplyPath = lines[1];
						var mergeHeadPath = lines[2];
						var ioTask = new BackgroundIoTask<HeadStateFlags>(
							"exo.git.smartlog.state",
							function(isCancelled) {
								if (isCancelled()) return {rebase: false, merge: false};
								var reb = pathExistsInRoot(root, rebaseMergePath) || pathExistsInRoot(root, rebaseApplyPath);
								if (isCancelled()) return {rebase: reb, merge: false};
								var mrg = pathExistsInRoot(root, mergeHeadPath);
								return {rebase: reb, merge: mrg};
							},
							{rebase: false, merge: false},
							function(flags) {
								activeIoHandle = null;
								if (job.cancelled || job.complete) return;
								rebaseInProgress = flags.rebase;
								mergeInProgress = flags.merge;
								stepWorktrees();
							}
						);
						activeIoHandle = scheduler.schedule(ioTask);
						return;
					}
				} else {
					for (r in refs) if (r.isHead) { headHash = r.objectname; break; }
				}
				stepWorktrees();
			}, true, restricted, 64 * 1024);
		}

		function stepRefs():Void {
			if (job.cancelled || job.complete) return;
			activeChild = git.run([
				"for-each-ref",
				"--format=%(refname)\t%(objectname)\t%(HEAD)\t%(symref)",
				"refs/heads", "refs/remotes", "refs/tags"
			], root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.error != null) {
					fail(res.error);
					return;
				}
				var output = res.value == null ? "" : res.value.stdout.toString();
				refs = parseRefs(output);
				for (r in refs) {
					if (r.isHead && StringTools.startsWith(r.refname, "refs/heads/")) {
						headBranch = r.refname.substr("refs/heads/".length);
						headHash = r.objectname;
					}
				}
				var trunk = detectTrunk(refs);
				trunkRef = trunk.refname;
				trunkHash = trunk.hash;
				stepHeadAndState();
			}, true, restricted, 4 * 1024 * 1024);
		}

		ensureGitVersion(generation, function(probe) activeVersionProbe = probe, function() {
			activeVersionProbe = null;
			if (!job.cancelled && !job.complete) stepRefs();
		}, function(error) {
			activeVersionProbe = null;
			fail(error);
		});

		return job;
	}

	/** Reads a unified multi-file diff for any SmartLogDiffScope. */
	public function readDiff(root:String, scope:SmartLogDiffScope, title:String, subtitle:String, generation:Int,
			complete:ScmJobResult<SmartLogDiffResult>->Void, restricted:Bool = false):ScmJob<SmartLogDiffResult> {
		var activeVersionProbe:Null<ScmJob<GitVersion>> = null;
		var activeChild:Null<ScmJob<GitCommandResult>> = null;
		var activeIoHandle:Null<JobHandle> = null;
		var job = new ScmJob<SmartLogDiffResult>(generation, function() {
			if (activeVersionProbe != null) activeVersionProbe.cancel();
			if (activeChild != null) activeChild.cancel();
			if (activeIoHandle != null) scheduler.cancel(activeIoHandle);
		});

		function fail(error:ScmError):Void {
			if (job.finish()) complete(new ScmJobResult<SmartLogDiffResult>(generation, null, error));
		}

		function appendUntrackedAndFinish(rawTracked:String, trackedFiles:Array<SmartLogFileDiff>):Void {
			if (job.cancelled || job.complete) return;
			activeChild = git.run(["ls-files", "-z", "--others", "--exclude-standard"], root, generation, function(utRes) {
				if (job.cancelled || job.complete) return;
				var relPaths:Array<String> = utRes.error == null && utRes.value != null
					? parseNulPaths(utRes.value.stdout)
					: [];
				if (relPaths.length == 0) {
					if (job.finish()) complete(new ScmJobResult<SmartLogDiffResult>(generation,
						new SmartLogDiffResult(scope, title, subtitle, trackedFiles, rawTracked, false)));
					return;
				}
				var limit = relPaths.length > MAX_UNTRACKED_PREVIEWS ? MAX_UNTRACKED_PREVIEWS : relPaths.length;
				var truncated = relPaths.length > MAX_UNTRACKED_PREVIEWS;
				var cleanRoot = PathKey.of(root, false);
				var targetPaths = relPaths.slice(0, limit);
				var ioTask = new BackgroundIoTask<Array<SmartLogFileDiff>>(
					"exo.git.smartlog.untracked",
					function(isCancelled) {
						var entries:Array<SmartLogFileDiff> = [];
						for (rel in targetPaths) {
							if (isCancelled()) break;
							var full = cleanRoot + "/" + rel;
							var bytes:Null<Bytes> = null;
							try {
								if (FileSystem.exists(full) && !FileSystem.isDirectory(full)) {
									var stat = FileSystem.stat(full);
									if (stat.size <= MAX_UNTRACKED_FILE_BYTES) bytes = File.getBytes(full);
								}
							} catch (_:Dynamic) {}
							entries.push(SmartLogPatchParser.fromUntrackedFile(rel, bytes, MAX_UNTRACKED_FILE_BYTES));
						}
						return entries;
					},
					[],
					function(untrackedEntries) {
						activeIoHandle = null;
						if (job.cancelled || job.complete) return;
						var allFiles = trackedFiles.copy();
						var patchParts:Array<String> = rawTracked.length > 0 ? [rawTracked] : [];
						for (entry in untrackedEntries) {
							allFiles.push(entry);
							if (entry.patch.length > 0) patchParts.push(entry.patch);
						}
						if (job.finish()) complete(new ScmJobResult<SmartLogDiffResult>(generation,
							new SmartLogDiffResult(scope, title, subtitle, allFiles, patchParts.join("\n"), truncated)));
					}
				);
				activeIoHandle = scheduler.schedule(ioTask);
			}, true, restricted, 2 * 1024 * 1024);
		}

		var args:Array<String> = switch scope {
			case SingleCommit(hash):
				["show", "--patch", "-m", "--first-parent", "--root", "--find-renames",
					"--no-color", "--no-ext-diff", "--no-textconv", "--format=", hash];
			case StackToCommit(baseHash, targetHash):
				["diff", "--patch", "--find-renames", "--no-color", "--no-ext-diff", "--no-textconv", baseHash + ".." + targetHash];
			case FullStack(baseHash, tipHash):
				["diff", "--patch", "--find-renames", "--no-color", "--no-ext-diff", "--no-textconv", baseHash + ".." + tipHash];
			case CommitRange(fromHash, toHash):
				["diff", "--patch", "--find-renames", "--no-color", "--no-ext-diff", "--no-textconv", fromHash + ".." + toHash];
			case WorkingCopy:
				["diff", "--patch", "--find-renames", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD"];
		};

		function runDiff(disabledFilters:Array<String>):Void {
			if (job.cancelled || job.complete) return;
			activeChild = git.run(args, root, generation, function(res) {
				if (job.cancelled || job.complete) return;
				if (res.error != null) {
					if (res.error.code == "output_too_large") {
						if (job.finish()) complete(new ScmJobResult<SmartLogDiffResult>(generation,
							new SmartLogDiffResult(scope, title, subtitle, [], "", true)));
						return;
					}
					switch scope {
						case WorkingCopy:
							activeChild = git.run(["diff", "--patch", "--cached", "--find-renames",
								"--no-color", "--no-ext-diff", "--no-textconv"],
								root, generation, function(fallback) {
									if (job.cancelled || job.complete) return;
									var raw = fallback.value == null ? "" : fallback.value.stdout.toString();
									appendUntrackedAndFinish(raw, SmartLogPatchParser.parse(raw));
								}, true, restricted, MAX_DIFF_BYTES, disabledFilters);
							return;
						case _:
							fail(res.error);
							return;
					}
				}
				var raw = res.value == null ? "" : res.value.stdout.toString();
				var files = SmartLogPatchParser.parse(raw);
				switch scope {
					case WorkingCopy:
						appendUntrackedAndFinish(raw, files);
					case _:
						if (job.finish()) complete(new ScmJobResult<SmartLogDiffResult>(generation,
							new SmartLogDiffResult(scope, title, subtitle, files, raw, false)));
				}
			}, true, restricted, MAX_DIFF_BYTES, disabledFilters);
		}

		function startDiff():Void {
			if (job.cancelled || job.complete) return;
			var isWorkingCopy = switch scope { case WorkingCopy: true; case _: false; };
			if (isWorkingCopy && restricted) {
				// `diff` against the worktree may run clean filters. Inspect config names first,
				// then override every external command for those filters before running `diff`.
				activeChild = git.run(["config", "--null", "--name-only", "--list"], root, generation, function(result) {
					if (job.cancelled || job.complete) return;
					if (result.error != null || result.value == null) {
						fail(new ScmError("restricted_config_failed",
							"Git configuration could not be inspected safely; working copy diff was not read"));
						return;
					}
					var filters:Array<String>;
					try {
						filters = GitScmRepositoryHandle.configuredFilters(result.value.stdout);
					} catch (_:Dynamic) {
						fail(new ScmError("restricted_config_failed",
							"Git filter configuration was malformed; working copy diff was not read"));
						return;
					}
					runDiff(filters);
				}, true, true, 1024 * 1024);
			} else {
				runDiff([]);
			}
		}

		ensureGitVersion(generation, function(probe) activeVersionProbe = probe, function() {
			activeVersionProbe = null;
			if (!job.cancelled && !job.complete) startDiff();
		}, function(error) {
			activeVersionProbe = null;
			fail(error);
		});

		return job;
	}

	static function parseNulPaths(output:Bytes):Array<String> {
		var paths:Array<String> = [];
		var start = 0;
		for (i in 0...output.length + 1) {
			if (i < output.length && output.get(i) != 0) continue;
			if (i > start) paths.push(output.getString(start, i - start));
			start = i + 1;
		}
		return paths;
	}

	@:allow(scm.smartlog)
	static function parseRefs(output:String):Array<ParsedRef> {
		var result:Array<ParsedRef> = [];
		for (line in splitCleanLines(output)) {
			var parts = line.split("\t");
			if (parts.length < 2) continue;
			var refname = parts[0];
			var objectname = parts[1];
			var isHead = parts.length > 2 && parts[2] == "*";
			var symref = parts.length > 3 ? parts[3] : "";
			result.push({refname: refname, objectname: objectname, isHead: isHead, symref: symref});
		}
		return result;
	}

	@:allow(scm.smartlog)
	static function detectTrunk(refs:Array<ParsedRef>):{var refname:Null<String>; var hash:Null<String>;} {
		var byName:Map<String, ParsedRef> = [];
		for (r in refs) byName.set(r.refname, r);

		var originHead = byName.get("refs/remotes/origin/HEAD");
		if (originHead != null && originHead.symref.length > 0) {
			var target = byName.get(originHead.symref);
			if (target != null) return {refname: target.refname, hash: target.objectname};
		}

		var candidates = [
			"refs/remotes/origin/main",
			"refs/remotes/origin/master",
			"refs/remotes/upstream/main",
			"refs/remotes/upstream/master",
			"refs/heads/main",
			"refs/heads/master",
			"refs/heads/trunk",
			"refs/heads/develop"
		];
		for (name in candidates) {
			var match = byName.get(name);
			if (match != null && match.objectname.length > 0) return {refname: match.refname, hash: match.objectname};
		}
		return {refname: null, hash: null};
	}

	@:allow(scm.smartlog)
	static function parseWorktrees(output:String, currentRoot:String):Array<SmartLogWorktree> {
		var result:Array<SmartLogWorktree> = [];
		var normalized = StringTools.replace(output, "\r\n", "\n");
		var blocks = normalized.split("\n\n");
		for (block in blocks) {
			var path:Null<String> = null;
			var headHash:Null<String> = null;
			var branch:Null<String> = null;
			var detached = false;
			var bare = false;
			var prunable = false;
			for (line in block.split("\n")) {
				var trimmed = StringTools.trim(line);
				if (trimmed.length == 0) continue;
				if (StringTools.startsWith(trimmed, "worktree ")) {
					path = PathKey.of(trimmed.substr("worktree ".length), false);
				} else if (StringTools.startsWith(trimmed, "HEAD ")) {
					headHash = StringTools.trim(trimmed.substr("HEAD ".length));
				} else if (StringTools.startsWith(trimmed, "branch ")) {
					var ref = StringTools.trim(trimmed.substr("branch ".length));
					branch = StringTools.startsWith(ref, "refs/heads/") ? ref.substr("refs/heads/".length) : ref;
				} else if (trimmed == "detached") {
					detached = true;
				} else if (trimmed == "bare") {
					bare = true;
				} else if (StringTools.startsWith(trimmed, "prunable")) {
					prunable = true;
				}
			}
			if (path != null) {
				result.push(new SmartLogWorktree(path, headHash, branch, detached, bare, PathKey.same(path, currentRoot), prunable));
			}
		}
		return result;
	}

	@:allow(scm.smartlog)
	static function parseSubmoduleStatus(output:String):Array<SmartLogSubmoduleStatus> {
		var result:Array<SmartLogSubmoduleStatus> = [];
		var normalized = StringTools.replace(output, "\r\n", "\n");
		for (rawLine in normalized.split("\n")) {
			if (rawLine.length < 43) continue;
			var prefix = rawLine.charAt(0);
			var state = switch prefix {
				case "+": SmartLogSubmoduleState.Modified;
				case "-": SmartLogSubmoduleState.Uninitialized;
				case "U": SmartLogSubmoduleState.Conflict;
				case _: SmartLogSubmoduleState.Clean;
			};
			var rest = rawLine.substr(1);
			var space = rest.indexOf(" ");
			if (space < 4) continue;
			var hash = rest.substr(0, space);
			var tail = StringTools.trim(rest.substr(space + 1));
			var path = tail;
			var describe:Null<String> = null;
			var paren = tail.indexOf(" (");
			if (paren >= 0 && StringTools.endsWith(tail, ")")) {
				path = tail.substr(0, paren);
				describe = tail.substr(paren + 2, tail.length - paren - 3);
			}
			if (path.length > 0) result.push(new SmartLogSubmoduleStatus(path, hash, state, describe));
		}
		return result;
	}

	@:allow(scm.smartlog)
	static function parseLogOutput(output:String, submodulePaths:Map<String, Bool>):Array<ParsedLogCommit> {
		var result:Array<ParsedLogCommit> = [];
		if (output == null || output.length == 0) return result;
		var records = output.split("\x1e");
		for (record in records) {
			if (record.length == 0) continue;
			var endMeta = record.indexOf("\x1d");
			if (endMeta < 0) continue;
			var meta = record.substr(0, endMeta);
			var statPart = record.substr(endMeta + 1);
			var fields = meta.split("\x1f");
			if (fields.length < 6) continue;
			var hash = StringTools.trim(fields[0]);
			if (hash.length < 4) continue;
			var shortHash = StringTools.trim(fields[1]);
			var parentRaw = StringTools.trim(fields[2]);
			var parents = parentRaw.length == 0 ? [] : [for (p in parentRaw.split(" ")) if (p.length > 0) p];
			var author = StringTools.trim(fields[3]);
			var ts = Std.parseInt(StringTools.trim(fields[4]));
			var timestamp = ts == null ? 0 : ts;
			var subject = StringTools.trim(fields[5]);
			var body = fields.length > 6 ? StringTools.trim(StringTools.replace(fields[6], "\r\n", "\n")) : "";

			var filesChanged = 0, insertions = 0, deletions = 0, touchesSubmodule = false;
			for (line in splitCleanLines(statPart)) {
				var cols = line.split("\t");
				if (cols.length < 3) continue;
				filesChanged++;
				var add = Std.parseInt(cols[0]);
				var del = Std.parseInt(cols[1]);
				if (add != null) insertions += add;
				if (del != null) deletions += del;
				if (submodulePaths.exists(cols[2])) touchesSubmodule = true;
			}
			result.push({
				hash: hash, shortHash: shortHash, parents: parents, author: author,
				timestamp: timestamp, subject: subject, body: body,
				filesChanged: filesChanged, insertions: insertions, deletions: deletions,
				touchesSubmodule: touchesSubmodule
			});
		}
		return result;
	}

	static function displayRefName(refname:String):String {
		if (StringTools.startsWith(refname, "refs/remotes/")) return refname.substr("refs/remotes/".length);
		if (StringTools.startsWith(refname, "refs/heads/")) return refname.substr("refs/heads/".length);
		return refname;
	}

	static function splitCleanLines(text:String):Array<String> {
		var normalized = StringTools.replace(text, "\r\n", "\n");
		var out:Array<String> = [];
		for (line in normalized.split("\n")) {
			var trimmed = StringTools.trim(line);
			if (trimmed.length > 0) out.push(trimmed);
		}
		return out;
	}

	static function pathExistsInRoot(root:String, candidate:String):Bool {
		var normalized = PathKey.of(candidate, false);
		var absolute = isAbsolute(normalized) ? normalized : PathKey.of(root, false) + "/" + normalized;
		try return FileSystem.exists(absolute) catch (_:Dynamic) return false;
	}

	static function isAbsolute(path:String):Bool
		return StringTools.startsWith(path, "/") || (path.length >= 2 && path.charAt(1) == ":");

	static function isHexHash(value:String):Bool {
		if (value.length < 7 || value.length > 64) return false;
		for (i in 0...value.length) {
			var c = value.charCodeAt(i);
			var ok = (c >= "0".code && c <= "9".code) || (c >= "a".code && c <= "f".code) || (c >= "A".code && c <= "F".code);
			if (!ok) return false;
		}
		return true;
	}

	public static function baseName(path:String):String {
		var n = PathKey.of(path, false);
		var slash = n.lastIndexOf("/");
		return slash >= 0 ? n.substr(slash + 1) : n;
	}
}
