package ui;

import scm.ScmGroupId;
import scm.ScmRepository;
import scm.ScmRepositoryKind;
import scm.ScmSnapshot;
import scm.ScmSource;
import scm.smartlog.GitSmartLogReader;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraph;
import scm.smartlog.SmartLogModels;
import ui.SmartLogView.SmartLogRepoInfo;
import workspace.PathKey;

/** Active agent or terminal session reference matched against workspace targets and worktrees. */
typedef SmartLogSessionRef = {
	var cwd:String;
	var label:String;
}

/**
	One inspectable SmartLog target in the workspace switcher: either a discovered `ScmRepository`
	(main repo, submodule, nested repo, or discovered linked worktree) or an external linked worktree
	discovered via a repository's `SmartLogSnapshot.worktrees`.
**/
class SmartLogTarget {
	public final targetId:String;
	public final ownerRepoId:String;
	public final root:String;
	/** Null for discovered repositories; set to the linked worktree path for external linked worktrees. */
	public final worktreeRoot:Null<String>;
	public final repository:Null<ScmRepository>;
	public final parentId:Null<String>;
	public final isSubmodule:Bool;
	public final isWorktree:Bool;
	public final trusted:Bool;
	public final canWrite:Bool;
	public final displayName:String;
	public final kindLabel:String;
	public final initialBranch:Null<String>;
	public final initialHeadHash:Null<String>;

	public function new(targetId:String, ownerRepoId:String, root:String, worktreeRoot:Null<String>,
			repository:Null<ScmRepository>, parentId:Null<String>, isSubmodule:Bool, isWorktree:Bool,
			trusted:Bool, canWrite:Bool, displayName:String, kindLabel:String,
			?initialBranch:String, ?initialHeadHash:String) {
		this.targetId = targetId;
		this.ownerRepoId = ownerRepoId;
		this.root = root;
		this.worktreeRoot = worktreeRoot;
		this.repository = repository;
		this.parentId = parentId;
		this.isSubmodule = isSubmodule;
		this.isWorktree = isWorktree;
		this.trusted = trusted;
		this.canWrite = canWrite;
		this.displayName = displayName;
		this.kindLabel = kindLabel;
		this.initialBranch = initialBranch;
		this.initialHeadHash = initialHeadHash;
	}
}

/**
	Pure workspace indexing, target discovery (including external linked worktrees), session matching,
	summary-card building, and diff-scope helpers for SmartLog.
**/
class SmartLogWorkspaceIndex {
	public static inline final EXTERNAL_WORKTREE_PREFIX = "extwt:";

	public static function baseName(path:String):String
		return GitSmartLogReader.baseName(path);

	/**
		Builds the ordered list of inspectable targets: every discovered `ScmRepository` plus every
		non-bare, non-prunable external linked worktree reported by loaded `SmartLogSnapshot.worktrees`
		whose normalized path is not already represented by a discovered repository.
	**/
	public static function buildTargets(source:Null<ScmSource>, rawRepos:Array<ScmRepository>,
			snapshotsById:Map<String, SmartLogSnapshot>):Array<SmartLogTarget> {
		var targets:Array<SmartLogTarget> = [];
		var byId:Map<String, ScmRepository> = [];
		var seenPaths:Map<String, Bool> = [];
		for (r in rawRepos) {
			byId.set(r.id, r);
			seenPaths.set(PathKey.of(r.root), true);
		}

		for (r in rawRepos) {
			var isSubmodule = r.kind == ScmRepositoryKind.Submodule;
			var isWorktree = r.kind == ScmRepositoryKind.LinkedWorktree;
			var kindLabel = isSubmodule ? "submodule" : isWorktree ? "worktree" : "repo";

			var displayName = GitSmartLogReader.baseName(r.root);
			var parentId = r.parentId;
			if (parentId != null) {
				var parent = byId.get(parentId);
				if (parent != null) {
					var rel = PathKey.relative(parent.root, r.root);
					if (rel != null && rel.length > 0) displayName = rel;
				}
			}

			var canWrite = source != null && source.canWrite(r.id);
			targets.push(new SmartLogTarget(
				r.id,
				r.id,
				r.root,
				null,
				r,
				parentId,
				isSubmodule,
				isWorktree,
				r.trusted,
				canWrite,
				displayName,
				kindLabel
			));
		}

		for (r in rawRepos) {
			var snap = snapshotsById.get(r.id);
			if (snap == null) continue;
			for (wt in snap.worktrees) {
				if (wt.bare || wt.prunable) continue;
				var wtKey = PathKey.of(wt.path);
				if (seenPaths.exists(wtKey)) continue;
				seenPaths.set(wtKey, true);
				var extId = EXTERNAL_WORKTREE_PREFIX + r.id + ":" + wtKey;
				targets.push(new SmartLogTarget(
					extId,
					r.id,
					wt.path,
					wt.path,
					null,
					r.id,
					false,
					true,
					r.trusted,
					false,
					GitSmartLogReader.baseName(wt.path),
					"worktree",
					wt.branch,
					wt.headHash
				));
			}
		}

		return targets;
	}

	public static function findTarget(targets:Array<SmartLogTarget>, targetId:Null<String>):Null<SmartLogTarget> {
		if (targetId == null) return null;
		for (t in targets) if (t.targetId == targetId) return t;
		return null;
	}

	/**
		Matches each active agent session / terminal group to its MOST SPECIFIC (longest-root) target
		and worktree, so sessions inside a nested submodule or external linked worktree badge that
		exact target rather than its parent repository.
	**/
	public static function matchSessionsToTargetsAndWorktrees(targets:Array<SmartLogTarget>,
			snapshotsById:Map<String, SmartLogSnapshot>, rawSessions:Array<SmartLogSessionRef>):{
		var byTargetId:Map<String, Array<String>>;
		var byWorktreeKey:Map<String, Array<String>>;
	} {
		var byTargetId:Map<String, Array<String>> = [];
		var byWorktreeKey:Map<String, Array<String>> = [];

		var worktreeRoots:Array<String> = [];
		var seenWt:Map<String, Bool> = [];
		for (t in targets) {
			var k = PathKey.of(t.root);
			if (!seenWt.exists(k)) { seenWt.set(k, true); worktreeRoots.push(t.root); }
			var snap = snapshotsById.get(t.targetId);
			if (snap != null) {
				for (wt in snap.worktrees) {
					var wk = PathKey.of(wt.path);
					if (!seenWt.exists(wk)) { seenWt.set(wk, true); worktreeRoots.push(wt.path); }
				}
			}
		}

		for (s in rawSessions) {
			var bestTarget:Null<SmartLogTarget> = null;
			var bestTargetLen = -1;
			for (t in targets) {
				if (PathKey.within(t.root, s.cwd)) {
					var len = PathKey.of(t.root).length;
					if (len > bestTargetLen) { bestTargetLen = len; bestTarget = t; }
				}
			}
			if (bestTarget != null) pushUnique(byTargetId, bestTarget.targetId, s.label);

			var bestWtKey:Null<String> = null;
			var bestWtLen = -1;
			for (wtRoot in worktreeRoots) {
				if (PathKey.within(wtRoot, s.cwd)) {
					var k = PathKey.of(wtRoot);
					if (k.length > bestWtLen) { bestWtLen = k.length; bestWtKey = k; }
				}
			}
			if (bestWtKey != null) pushUnique(byWorktreeKey, bestWtKey, s.label);
		}

		return {byTargetId: byTargetId, byWorktreeKey: byWorktreeKey};
	}

	public static function buildRepoInfos(source:Null<ScmSource>, targets:Array<SmartLogTarget>,
			snapshotsById:Map<String, SmartLogSnapshot>,
			sessionsByTargetId:Map<String, Array<String>>):Array<SmartLogRepoInfo> {
		var result:Array<SmartLogRepoInfo> = [];
		var driftedPaths:Map<String, Bool> = [];
		for (t in targets) {
			var snap = snapshotsById.get(t.targetId);
			if (snap == null) continue;
			for (sm in snap.submodules) {
				switch sm.state {
					case Modified, Conflict:
						driftedPaths.set(PathKey.of(PathKey.of(t.root, false) + "/" + sm.path), true);
					case _:
				}
			}
		}

		for (t in targets) {
			var slSnap = snapshotsById.get(t.targetId);
			var scmSnap = (source != null && t.worktreeRoot == null) ? source.snapshot(t.ownerRepoId) : null;
			var wc = workingCopySummary(scmSnap);
			var dirty = wc == null ? 0 : wc.total();
			var drafts = slSnap == null ? 0 : slSnap.draftCount;

			var slBranch = slSnap == null ? null : slSnap.headBranch;
			var scmBranch = scmSnap == null ? null : scmSnap.head.branch;
			var initBranch = t.initialBranch;
			var slHead = slSnap == null ? null : slSnap.headHash;
			var scmDetached = scmSnap == null ? null : scmSnap.head.detachedCommit;
			var initHead = t.initialHeadHash;
			var branch = "";
			if (slBranch != null) branch = slBranch;
			else if (scmBranch != null) branch = scmBranch;
			else if (initBranch != null) branch = initBranch;
			else if (slHead != null) branch = slHead.substr(0, 7);
			else if (scmDetached != null) branch = scmDetached.substr(0, 7);
			else if (initHead != null) branch = initHead.substr(0, 7);

			var drifted = driftedPaths.exists(PathKey.of(t.root));
			var rebaseOrMerge = slSnap != null && (slSnap.rebaseInProgress || slSnap.mergeInProgress);
			var activeSessions = sessionsByTargetId.get(t.targetId);

			result.push(new SmartLogRepoInfo(
				t.targetId,
				t.root,
				t.trusted,
				t.canWrite,
				t.displayName,
				t.kindLabel,
				branch,
				dirty,
				drafts,
				drifted,
				rebaseOrMerge,
				activeSessions == null ? [] : activeSessions,
				t.isSubmodule,
				t.isWorktree
			));
		}
		return result;
	}

	public static function workingCopySummary(snapshot:Null<ScmSnapshot>):Null<SmartLogWorkingCopySummary> {
		if (snapshot == null) return null;
		var staged = 0, unstaged = 0, untracked = 0, conflicts = 0;
		for (group in snapshot.groups) {
			switch group.id {
				case ScmGroupId.Index: staged += group.resources.length;
				case ScmGroupId.WorkingTree: unstaged += group.resources.length;
				case ScmGroupId.Untracked: untracked += group.resources.length;
				case ScmGroupId.Merge: conflicts += group.resources.length;
				default:
			}
		}
		return new SmartLogWorkingCopySummary(staged, unstaged, untracked, conflicts);
	}

	public static function scopeKey(scope:SmartLogDiffScope):String {
		return switch scope {
			case SingleCommit(h): "single:" + h;
			case StackToCommit(b, t): "cumul:" + b + ":" + t;
			case FullStack(b, t): "stack:" + b + ":" + t;
			case CommitRange(f, t): "range:" + f + ":" + t;
			case WorkingCopy: "wc";
		};
	}

	/** Returns true iff all commit hashes referenced by `scope` exist in `snapshot`. */
	public static function scopeValidForSnapshot(scope:SmartLogDiffScope, snapshot:SmartLogSnapshot):Bool {
		return switch scope {
			case WorkingCopy: true;
			case SingleCommit(hash): snapshot.findCommit(hash) != null;
			case StackToCommit(baseHash, targetHash):
				snapshot.findCommit(baseHash) != null && snapshot.findCommit(targetHash) != null;
			case FullStack(baseHash, tipHash):
				snapshot.findCommit(baseHash) != null && snapshot.findCommit(tipHash) != null;
			case CommitRange(fromHash, toHash):
				snapshot.findCommit(fromHash) != null && snapshot.findCommit(toHash) != null;
		};
	}

	public static function describeScope(scope:SmartLogDiffScope, snapshot:Null<SmartLogSnapshot>,
			graph:Null<SmartLogGraph>):{var title:String; var subtitle:String;} {
		return switch scope {
			case SingleCommit(hash):
				var c = snapshot == null ? null : snapshot.findCommit(hash);
				if (c != null) {
					{
						title: c.subject.length > 0 ? c.subject : c.shortHash,
						subtitle: "Commit " + c.shortHash + " · " + c.author + " · " + SmartLogView.formatRelativeAge(c.timestamp)
					};
				} else {
					{title: "Commit " + hash.substr(0, 7), subtitle: hash};
				}
			case StackToCommit(base, target):
				var b = snapshot == null ? null : snapshot.findCommit(base);
				var t = snapshot == null ? null : snapshot.findCommit(target);
				var bLbl = b != null ? b.shortHash : base.substr(0, 7);
				var tLbl = t != null ? t.shortHash : target.substr(0, 7);
				{title: "Cumulative Stack Diff", subtitle: bLbl + " → " + tLbl + " (all changes from trunk anchor up to selected commit)"};
			case FullStack(base, tip):
				var b = snapshot == null ? null : snapshot.findCommit(base);
				var t = snapshot == null ? null : snapshot.findCommit(tip);
				var stackInfo = graph == null ? null : graph.stackInfoFor(tip);
				var bLbl = b != null ? b.shortHash : base.substr(0, 7);
				var tLbl = t != null ? t.shortHash : tip.substr(0, 7);
				var countLbl = stackInfo != null && stackInfo.size > 0 ? " · " + stackInfo.size + " commits" : "";
				{title: "Full Stack Diff" + countLbl, subtitle: bLbl + " → " + tLbl + " (combined changes across entire stack)"};
			case CommitRange(fromHash, toHash):
				{title: "Commit Range Diff", subtitle: fromHash.substr(0, 7) + " → " + toHash.substr(0, 7) + " (older → newer)"};
			case WorkingCopy:
				var headBranch = snapshot == null ? null : snapshot.headBranch;
				var br = headBranch != null ? headBranch : "HEAD";
				{title: "Working Copy Changes", subtitle: "All staged, unstaged & untracked edits compared against " + br};
		};
	}

	/** Orders two commit hashes as (older -> newer) using the laid-out bottom-to-top graph row indices. */
	public static function orderCommitRange(graph:Null<SmartLogGraph>, firstHash:String,
			secondHash:String):{var older:String; var newer:String;} {
		if (graph != null) {
			var r1 = graph.commitRow(firstHash);
			var r2 = graph.commitRow(secondHash);
			if (r1 != null && r2 != null) {
				// Bottom-to-top graph: larger rowIndex is older, smaller rowIndex is newer.
				return r1.rowIndex >= r2.rowIndex
					? {older: firstHash, newer: secondHash}
					: {older: secondHash, newer: firstHash};
			}
		}
		return {older: firstHash, newer: secondHash};
	}

	static function pushUnique(map:Map<String, Array<String>>, key:String, label:String):Void {
		var list = map.get(key);
		if (list == null) { list = []; map.set(key, list); }
		if (list.indexOf(label) < 0) list.push(label);
	}
}
