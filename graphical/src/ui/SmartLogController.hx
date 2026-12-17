package ui;

import haxe.Int64;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import feedback.NotificationKind;
import scm.ScmGroupId;
import scm.ScmJob;
import scm.ScmOperation;
import scm.ScmRepository;
import scm.ScmRepositoryKind;
import scm.ScmSnapshot;
import scm.ScmSource;
import scm.smartlog.GitSmartLogReader;
import scm.smartlog.SmartLogGraphLayout;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraph;
import scm.smartlog.SmartLogModels;
import ui.SmartLogDiffInspector.SmartLogDiffState;
import ui.SmartLogView.SmartLogRepoInfo;
import workspace.PathKey;

private class RepoSmartLogEntry {
	public var snapshot:Null<SmartLogSnapshot>;
	public var graph:Null<SmartLogGraph>;
	public var loading:Bool = false;
	public var error:Null<String>;
	public var scmRevision:Null<String>;
	public var wcSummaryKey:String = "";
	public var dirtyRevision:Bool = false;
	public var activeJob:Null<ScmJob<SmartLogSnapshot>>;

	public function new() {}
}

/**
	Owns the SmartLog reader, cached per-repo DAG snapshots, multi-repo/submodule/worktree summaries,
	active diff inspection state, full-pane SmartLog tab lifecycle, and the sidebar mini-SmartLog view.

	All Git reads and state mutations happen in `prepareBuild()` (called before UI build) or explicit
	user action callbacks; `buildFullView()` and `buildMiniView()` are pure reads of cached state.
**/
@:allow(ui)
class SmartLogController {
	final app:ExosuitApp;
	var reader:Null<GitSmartLogReader>;
	final entries:Map<String, RepoSmartLogEntry> = [];
	var nextGeneration:Int = 1;
	var nextOpId:Int = 1;
	var discoveredSourceId:Null<String>;
	var discoveringRepos:Bool = false;

	var selectedRepoId:Null<String>;
	var showAllReposOverview:Bool = false;
	var selectedCommitHash:Null<String>;
	var rangeAnchorHash:Null<String>;
	var activeScope:SmartLogDiffScope = SmartLogDiffScope.WorkingCopy;
	var diffResult:Null<SmartLogDiffResult>;
	var diffLoading:Bool = false;
	var diffError:Null<String>;
	var diffKey:String = "";
	var activeDiffJob:Null<ScmJob<SmartLogDiffResult>>;
	var focusedFilePath:Null<String>;

	public function new(app:ExosuitApp) {
		this.app = app;
	}

	function gitReader():GitSmartLogReader {
		var current = reader;
		if (current != null) return current;
		var created = new GitSmartLogReader(app.application.processes, app.application.workspace.jobs,
			app.application.settings.current.scmGitPath);
		reader = created;
		return created;
	}

	/**
		Runs from `ExosuitApp.submit()` BEFORE the reactive build starts.
		Synchronizes cached SmartLog snapshots, default selection, and active diff loads cleanly outside `body()`.
	**/
	public function prepareBuild():Void {
		var fullTabOpen = isSmartLogTabOpen();
		var panelSource = app.sourceControl.sourceControlSource();
		var miniVisible = panelSource != null && !panelSource.isRemote() && isSourceControlSidebarVisible();
		if (!fullTabOpen && !miniVisible) return;

		var source = workspaceScmSource();
		if (source == null || source.isRemote()) return;
		var rawRepos = source.repositories();
		if (rawRepos.length == 0 && discoveredSourceId != source.identity() && !discoveringRepos) {
			discoveringRepos = true;
			var sid = source.identity();
			discoveredSourceId = sid;
			source.discover(function(_) {
				if (discoveredSourceId == sid) discoveringRepos = false;
				requestFrameSafe();
			});
			return;
		}

		// Ensure visible repos are loaded or refreshed when their SCM revision advanced.
		if (fullTabOpen) {
			for (r in rawRepos) ensureLoaded(source, r, false);
		} else if (miniVisible && panelSource != null) {
			var miniRepo = pickMiniRepo(panelSource);
			if (miniRepo != null) ensureLoaded(panelSource, miniRepo, false);
		}

		if (!fullTabOpen) return;

		// Keep selection valid across repo discovery / removal.
		if (selectedRepoId == null || !hasRepo(rawRepos, selectedRepoId)) {
			selectedRepoId = rawRepos.length > 0 ? rawRepos[0].id : null;
			selectedCommitHash = null;
			rangeAnchorHash = null;
			diffResult = null;
			diffError = null;
			diffKey = "";
		}

		// Auto-select HEAD commit once the active repo's snapshot arrives.
		var activeEntry = selectedRepoId == null ? null : entries.get(selectedRepoId);
		var activeSnapshot = activeEntry == null ? null : activeEntry.snapshot;
		if (activeSnapshot != null) {
			var selectedCommit = selectedCommitHash == null ? null : activeSnapshot.findCommit(selectedCommitHash);
			if (selectedCommit == null && activeSnapshot.headHash != null) {
				selectedCommit = activeSnapshot.findCommit(activeSnapshot.headHash);
				if (selectedCommit != null && selectedCommitHash == null) {
					selectedCommitHash = selectedCommit.hash;
					var wc = selectedRepoId == null ? null : workingCopySummary(source.snapshot(selectedRepoId));
					if (wc == null || !wc.isDirty()) {
						activeScope = SmartLogDiffScope.SingleCommit(selectedCommit.hash);
						diffKey = "";
					}
				}
			}
			if (diffKey == "" && !diffLoading) triggerSelectedDiff();
		}
	}

	/** Opens or focuses the full-pane SmartLog tab. */
	public function openSmartLog(?repoId:String, ?commitHash:String, ?showWorkingCopy:Bool):Void {
		app.host.closeCommandView();
		if (repoId != null) {
			selectedRepoId = repoId;
			showAllReposOverview = false;
		}
		if (showWorkingCopy == true) {
			showAllReposOverview = false;
			selectedCommitHash = null;
			rangeAnchorHash = null;
			applyDiffScope(SmartLogDiffScope.WorkingCopy);
		} else if (commitHash != null) {
			showAllReposOverview = false;
			selectedCommitHash = commitHash;
			rangeAnchorHash = null;
			applyDiffScope(SmartLogDiffScope.SingleCommit(commitHash));
		}

		for (pane in app.host.panes) for (item in pane.items) {
			if (UiEditorTabs.smartLog(item) != null) {
				app.host.activateEditorTab(UiSmartLogTab.KEY, pane.id);
				triggerSelectedDiff();
				app.requestFrame();
				return;
			}
		}

		var tab = new UiSmartLogTab(function(_) return buildFullView(), function() {
			cancelDiffJob();
		});
		app.host.attachSmartLog(tab);
		var source = workspaceScmSource();
		if (source != null && !source.isRemote()) {
			var repos = source.repositories();
			if (selectedRepoId == null && repos.length > 0) selectedRepoId = repos[0].id;
			for (r in repos) ensureLoaded(source, r, false);
		}
		triggerSelectedDiff();
		app.requestFrame();
	}

	/** Pure read: builds the compact SmartLog section embedded inside the Source Control sidebar panel. */
	public function buildMiniView(source:ScmSource):Null<View> {
		if (source == null || source.isRemote()) return null;
		var repo = pickMiniRepo(source);
		if (repo == null) return null;

		var entry = entries.get(repo.id);
		var repoName = GitSmartLogReader.baseName(repo.root);
		var repoId = repo.id;
		var allSource = workspaceScmSource();
		var totalRepos = allSource != null && !allSource.isRemote() ? allSource.repositories().length : source.repositories().length;

		return new MiniSmartLogView(
			repoName,
			entry == null ? null : entry.graph,
			entry == null ? true : entry.loading,
			entry == null ? null : entry.error,
			totalRepos,
			function() openSmartLog(repoId),
			function(commit) openSmartLog(repoId, commit.hash, false),
			function() openSmartLog(repoId, null, true)
		);
	}

	/** Pure read: builds the full-pane SmartLogView for the SmartLog workbench tab. */
	public function buildFullView():View {
		var source = workspaceScmSource();
		var isRemote = source != null && source.isRemote();
		var rawRepos = source != null && !isRemote ? source.repositories() : [];

		var repoId = selectedRepoId != null && hasRepo(rawRepos, selectedRepoId)
			? selectedRepoId
			: (rawRepos.length > 0 ? rawRepos[0].id : null);

		var ownedSessions = matchSessionsToReposAndWorktrees(rawRepos);
		var repoInfos = buildRepoInfos(source, rawRepos, ownedSessions.byRepoId);

		var activeEntry:Null<RepoSmartLogEntry> = repoId == null ? null : entries.get(repoId);
		var activeSnapshot = activeEntry == null ? null : activeEntry.snapshot;
		var activeGraph = activeEntry == null ? null : activeEntry.graph;

		var selectedCommit:Null<SmartLogCommit> = null;
		if (activeSnapshot != null) {
			if (selectedCommitHash != null) selectedCommit = activeSnapshot.findCommit(selectedCommitHash);
			if (selectedCommit == null && activeSnapshot.headHash != null)
				selectedCommit = activeSnapshot.findCommit(activeSnapshot.headHash);
		}
		var selectedStack = (activeGraph != null && selectedCommit != null)
			? activeGraph.stackInfoFor(selectedCommit.hash)
			: null;

		var diffState:SmartLogDiffState = {
			selectedCommit: selectedCommit,
			selectedStack: selectedStack,
			activeScope: activeScope,
			diffResult: diffResult,
			loading: diffLoading,
			errorMessage: diffError,
			focusedFilePath: focusedFilePath
		};

		return new SmartLogView(
			isRemote,
			repoInfos,
			repoId,
			showAllReposOverview,
			activeSnapshot,
			activeGraph,
			discoveringRepos || (activeEntry != null && activeEntry.loading),
			activeEntry == null ? null : activeEntry.error,
			rangeAnchorHash,
			diffState,
			ownedSessions.byWorktreeKey,
			{
				selectRepository: function(nextId) {
					selectedRepoId = nextId;
					showAllReposOverview = false;
					selectedCommitHash = null;
					rangeAnchorHash = null;
					focusedFilePath = null;
					diffResult = null;
					diffError = null;
					diffKey = "";
					var s = workspaceScmSource();
					if (s != null && !s.isRemote()) {
						var r = s.repository(nextId);
						if (r != null) ensureLoaded(s, r, false);
					}
					triggerSelectedDiff();
					app.requestFrame();
				},
				toggleAllReposOverview: function() {
					showAllReposOverview = !showAllReposOverview;
					app.requestFrame();
				},
				refreshRepository: function() {
					var s = workspaceScmSource();
					if (s != null && !s.isRemote() && selectedRepoId != null) {
						s.refreshNow(selectedRepoId);
						var r = s.repository(selectedRepoId);
						if (r != null) ensureLoaded(s, r, true);
					}
					diffKey = "";
					triggerSelectedDiff();
					app.requestFrame();
				},
				refreshAll: function() {
					var s = workspaceScmSource();
					if (s != null && !s.isRemote()) {
						for (r in s.repositories()) {
							s.refreshNow(r.id);
							ensureLoaded(s, r, true);
						}
					}
					diffKey = "";
					triggerSelectedDiff();
					app.requestFrame();
				},
				selectCommit: function(commit, shift) {
					if (shift && selectedCommitHash != null && selectedCommitHash != commit.hash) {
						var ordered = orderCommitRange(selectedCommitHash, commit.hash);
						rangeAnchorHash = selectedCommitHash;
						selectedCommitHash = commit.hash;
						applyDiffScope(SmartLogDiffScope.CommitRange(ordered.older, ordered.newer));
					} else {
						rangeAnchorHash = null;
						selectedCommitHash = commit.hash;
						applyDiffScope(SmartLogDiffScope.SingleCommit(commit.hash));
					}
					app.requestFrame();
				},
				selectStackDiff: function(commit, baseHash, tipHash) {
					rangeAnchorHash = null;
					selectedCommitHash = commit.hash;
					applyDiffScope(SmartLogDiffScope.FullStack(baseHash, tipHash));
					app.requestFrame();
				},
				selectWorkingCopy: function() {
					rangeAnchorHash = null;
					applyDiffScope(SmartLogDiffScope.WorkingCopy);
					app.requestFrame();
				},
				selectScope: function(scope) {
					applyDiffScope(scope);
					app.requestFrame();
				},
				focusFile: function(path) {
					focusedFilePath = path;
					app.requestFrame();
				},
				openFile: function(relPath) {
					openRepoRelativeFile(relPath);
				},
				commitContextMenu: function(commit, event) {
					showCommitContextMenu(commit, event);
				}
			}
		);
	}

	/**
		Marks a repository as stale when ScmPanelController sees a new SCM revision.
		Safe to call from inside `syncScmPresentation` (no subprocesses started here; `prepareBuild` picks it up).
	**/
	public function markScmUpdated(repositoryId:String):Void {
		var entry = entries.get(repositoryId);
		if (entry != null) entry.dirtyRevision = true;
		if (repositoryId == selectedRepoId) {
			switch activeScope {
				case WorkingCopy: diffKey = "";
				case _:
			}
		}
	}

	/** Clears cached repo entries when switching or detaching workspaces so stale repos never linger. */
	public function resetWorkspace():Void {
		cancelDiffJob();
		for (e in entries) {
			if (e.activeJob != null) { e.activeJob.cancel(); e.activeJob = null; }
		}
		entries.clear();
		discoveredSourceId = null;
		discoveringRepos = false;
		selectedRepoId = null;
		selectedCommitHash = null;
		rangeAnchorHash = null;
		diffResult = null;
		diffError = null;
		diffKey = "";
		focusedFilePath = null;
	}

	public function dispose():Void {
		resetWorkspace();
	}

	function applyDiffScope(scope:SmartLogDiffScope):Void {
		activeScope = scope;
		focusedFilePath = null;
		diffKey = "";
		triggerSelectedDiff();
	}

	/** Orders two commit hashes as (older -> newer) using the laid-out bottom-to-top graph row indices. */
	function orderCommitRange(firstHash:String, secondHash:String):{var older:String; var newer:String;} {
		var entry = selectedRepoId == null ? null : entries.get(selectedRepoId);
		var g = entry == null ? null : entry.graph;
		if (g != null) {
			var r1 = g.commitRow(firstHash);
			var r2 = g.commitRow(secondHash);
			if (r1 != null && r2 != null) {
				// Bottom-to-top graph: larger rowIndex is older, smaller rowIndex is newer.
				return r1.rowIndex >= r2.rowIndex
					? {older: firstHash, newer: secondHash}
					: {older: secondHash, newer: firstHash};
			}
		}
		return {older: firstHash, newer: secondHash};
	}

	function isSmartLogTabOpen():Bool {
		for (pane in app.host.panes) for (item in pane.items)
			if (UiEditorTabs.smartLog(item) != null) return true;
		return false;
	}

	function isSourceControlSidebarVisible():Bool {
		if (app.contextTab == ContextPanelTab.Changes && app.layoutControls.rightOpen()) return true;
		return app.sidebar.visible && app.sidebar.activeId == "scm";
	}

	function pickMiniRepo(source:ScmSource):Null<ScmRepository> {
		var repos = source.repositories();
		if (repos.length == 0) return null;
		if (selectedRepoId != null) {
			for (r in repos) if (r.id == selectedRepoId) return r;
		}
		return repos[0];
	}

	function workspaceScmSource():Null<ScmSource> {
		var editorSource = app.sourceControl.editorSourceControlSource();
		return editorSource != null ? editorSource : app.sourceControl.sourceControlSource();
	}

	function ensureLoaded(source:ScmSource, repo:ScmRepository, force:Bool):RepoSmartLogEntry {
		var existing = entries.get(repo.id);
		var entry:RepoSmartLogEntry;
		if (existing == null) {
			entry = new RepoSmartLogEntry();
			entries.set(repo.id, entry);
		} else {
			entry = existing;
		}
		var scmSnap = source.snapshot(repo.id);
		var revKey = scmSnap == null ? "none" : Int64.toStr(scmSnap.revision);
		var wc = workingCopySummary(scmSnap);
		var wcKey = wc == null ? "0:0:0:0" : wc.staged + ":" + wc.unstaged + ":" + wc.untracked + ":" + wc.conflicts;

		if (entry.snapshot != null && entry.wcSummaryKey != wcKey) {
			entry.wcSummaryKey = wcKey;
			entry.graph = SmartLogGraphLayout.build(entry.snapshot.commits, entry.snapshot.headHash, wc);
		}

		var needsFetch = force || entry.dirtyRevision
			|| (entry.snapshot == null && !entry.loading && entry.error == null)
			|| (entry.scmRevision != null && entry.scmRevision != revKey && !entry.loading);

		if (needsFetch) {
			if (entry.activeJob != null) entry.activeJob.cancel();
			entry.loading = true;
			entry.dirtyRevision = false;
			entry.error = null;
			entry.scmRevision = revKey;
			var repoId = repo.id;
			var root = repo.root;
			var restricted = !repo.trusted;
			var gen = nextGeneration++;
			entry.activeJob = gitReader().readSnapshot(repoId, root, gen, function(result) {
				if (entry.activeJob == null || entry.activeJob.generation != gen) return;
				entry.activeJob = null;
				entry.loading = false;
				if (result.error != null) {
					entry.error = result.error.message;
				} else if (result.value != null) {
					entry.snapshot = result.value;
					var currentSource = workspaceScmSource();
					var latestWc = currentSource == null ? null : workingCopySummary(currentSource.snapshot(repoId));
					entry.wcSummaryKey = latestWc == null ? "0:0:0:0"
						: latestWc.staged + ":" + latestWc.unstaged + ":" + latestWc.untracked + ":" + latestWc.conflicts;
					entry.graph = SmartLogGraphLayout.build(result.value.commits, result.value.headHash, latestWc);
					if (repoId == selectedRepoId && diffKey == "") triggerSelectedDiff();
				}
				requestFrameSafe();
			}, restricted);
		}
		return entry;
	}

	function triggerSelectedDiff():Void {
		var repoId = selectedRepoId;
		if (repoId == null) return;
		var s = workspaceScmSource();
		if (s == null || s.isRemote()) return;
		var repo = s.repository(repoId);
		if (repo == null) return;
		var entry = entries.get(repoId);
		var snap = entry == null ? null : entry.snapshot;
		var graph = entry == null ? null : entry.graph;

		var key = repoId + ":" + scopeKey(activeScope) + ":" + (entry == null || entry.scmRevision == null ? "" : entry.scmRevision);
		if (key == diffKey) return;
		diffKey = key;

		cancelDiffJob();
		diffLoading = true;
		diffError = null;

		var labels = describeScope(activeScope, snap, graph);
		var gen = nextGeneration++;
		activeDiffJob = gitReader().readDiff(repo.root, activeScope, labels.title, labels.subtitle, gen, function(res) {
			if (activeDiffJob == null || activeDiffJob.generation != gen) return;
			activeDiffJob = null;
			diffLoading = false;
			if (res.error != null) {
				diffError = res.error.message;
				diffResult = null;
			} else {
				diffError = null;
				diffResult = res.value;
			}
			requestFrameSafe();
		}, !repo.trusted);
	}

	function cancelDiffJob():Void {
		if (activeDiffJob != null) {
			activeDiffJob.cancel();
			activeDiffJob = null;
		}
		diffLoading = false;
	}

	function showCommitContextMenu(commit:SmartLogCommit, event:UiEvent):Void {
		var items:Array<MenuItem> = [];
		items.push(new MenuItem("sl-view-commit", "View Commit Diff (" + commit.shortHash + ")", function() {
			selectedCommitHash = commit.hash;
			rangeAnchorHash = null;
			applyDiffScope(SmartLogDiffScope.SingleCommit(commit.hash));
			app.requestFrame();
		}));

		var entry = selectedRepoId == null ? null : entries.get(selectedRepoId);
		var stackInfo = entry != null && entry.graph != null ? entry.graph.stackInfoFor(commit.hash) : null;
		if (!commit.isPublic && stackInfo != null && stackInfo.baseHash != null) {
			var base = stackInfo.baseHash;
			var tip = stackInfo.tipHash;
			items.push(new MenuItem("sl-view-stack", "View Entire Stack Diff (" + stackInfo.size + " commits)", function() {
				selectedCommitHash = commit.hash;
				applyDiffScope(SmartLogDiffScope.FullStack(base, tip));
				app.requestFrame();
			}));
			if (commit.hash != tip) {
				items.push(new MenuItem("sl-view-cumul", "View Cumulative Diff (Base → " + commit.shortHash + ")", function() {
					selectedCommitHash = commit.hash;
					applyDiffScope(SmartLogDiffScope.StackToCommit(base, commit.hash));
					app.requestFrame();
				}));
			}
		}

		// Gate checkout actions on repository trust + write capability, and offer all local branches at this commit.
		var s = workspaceScmSource();
		var canWriteRepo = s != null && selectedRepoId != null && s.canWrite(selectedRepoId);
		if (canWriteRepo && !commit.isHead) {
			var branchIndex = 0;
			for (ref in commit.refs) {
				switch ref.kind {
					case LocalBranch:
						var branchName = ref.name;
						items.push(new MenuItem("sl-checkout-branch-" + (branchIndex++), "Checkout Branch '" + branchName + "'",
							function() checkoutRef(branchName)));
					case _:
				}
			}
			items.push(new MenuItem("sl-checkout-commit", "Checkout Commit " + commit.shortHash + " (detached)",
				function() checkoutRef(commit.hash)));
		}

		items.push(new MenuItem("sl-copy-hash", "Copy Commit Hash (" + commit.shortHash + ")", function() {
			if (app.ui != null) app.ui.clipboard.writeText(commit.hash);
		}));

		app.workbenchActions.showWorkbenchMenu(items, event, function() return true);
	}

	function checkoutRef(ref:String):Void {
		var repoId = selectedRepoId;
		var s = workspaceScmSource();
		if (repoId == null || s == null || !s.canWrite(repoId)) return;
		var snap = s.snapshot(repoId);
		if (snap == null) return;
		var opId = "smartlog-checkout-" + (nextOpId++);
		s.apply(repoId, opId, snap.revision, ScmOperation.Checkout(ref), function(result) {
			if (result.error != null) {
				app.host.getNotifications().publish("Checkout failed: " + result.error.message, NotificationKind.Error, "scm");
			} else {
				var r = s.repository(repoId);
				if (r != null) ensureLoaded(s, r, true);
				diffKey = "";
				triggerSelectedDiff();
			}
			requestFrameSafe();
		});
	}

	function openRepoRelativeFile(relPath:String):Void {
		var repoId = selectedRepoId;
		var s = workspaceScmSource();
		if (repoId == null || s == null || relPath == null || relPath.length == 0) return;
		var repo = s.repository(repoId);
		if (repo == null) return;
		var fullPath = PathKey.of(repo.root, false) + "/" + relPath;
		app.application.open(fullPath);
		app.requestFrame();
	}

	function buildRepoInfos(source:Null<ScmSource>, rawRepos:Array<ScmRepository>,
			sessionsByRepoId:Map<String, Array<String>>):Array<SmartLogRepoInfo> {
		var result:Array<SmartLogRepoInfo> = [];
		var byId:Map<String, ScmRepository> = [];
		for (r in rawRepos) byId.set(r.id, r);

		var driftedPaths:Map<String, Bool> = [];
		for (r in rawRepos) {
			var entry = entries.get(r.id);
			if (entry == null || entry.snapshot == null) continue;
			for (sm in entry.snapshot.submodules) {
				switch sm.state {
					case Modified, Conflict:
						driftedPaths.set(PathKey.of(PathKey.of(r.root, false) + "/" + sm.path), true);
					case _:
				}
			}
		}

		for (r in rawRepos) {
			var entry = entries.get(r.id);
			var slSnap = entry == null ? null : entry.snapshot;
			var scmSnap = source == null ? null : source.snapshot(r.id);
			var wc = workingCopySummary(scmSnap);
			var dirty = wc == null ? 0 : wc.total();
			var drafts = slSnap == null ? 0 : slSnap.draftCount;
			var branch = "";
			if (slSnap != null && slSnap.headBranch != null) branch = slSnap.headBranch;
			else if (scmSnap != null && scmSnap.head.branch != null) branch = scmSnap.head.branch;
			else if (slSnap != null && slSnap.headHash != null) branch = slSnap.headHash.substr(0, 7);
			else if (scmSnap != null && scmSnap.head.detachedCommit != null) branch = scmSnap.head.detachedCommit.substr(0, 7);

			var isSubmodule = r.kind == ScmRepositoryKind.Submodule;
			var isWorktree = r.kind == ScmRepositoryKind.Worktree && r.parentId != null;
			var kindLabel = isSubmodule ? "submodule" : isWorktree ? "worktree" : "repo";

			var displayName = GitSmartLogReader.baseName(r.root);
			if (r.parentId != null) {
				var parent = byId.get(r.parentId);
				if (parent != null) {
					var rel = PathKey.relative(parent.root, r.root);
					if (rel != null && rel.length > 0) displayName = rel;
				}
			}

			var drifted = driftedPaths.exists(PathKey.of(r.root));
			var rebaseOrMerge = slSnap != null && (slSnap.rebaseInProgress || slSnap.mergeInProgress);
			var activeSessions = sessionsByRepoId.get(r.id);

			result.push(new SmartLogRepoInfo(r, displayName, kindLabel, branch, dirty, drafts, drifted,
				rebaseOrMerge, activeSessions == null ? [] : activeSessions, isSubmodule, isWorktree));
		}
		return result;
	}

	/**
		Matches each active agent session / group to its MOST SPECIFIC (longest-root) repository and worktree,
		so sessions inside a nested submodule badge the submodule (not the parent), while sessions inside a normal
		subdirectory still badge their owning repository and worktree commit.
	**/
	function matchSessionsToReposAndWorktrees(rawRepos:Array<ScmRepository>):{
		var byRepoId:Map<String, Array<String>>;
		var byWorktreeKey:Map<String, Array<String>>;
	} {
		var byRepoId:Map<String, Array<String>> = [];
		var byWorktreeKey:Map<String, Array<String>> = [];
		var rawSessions:Array<{var cwd:String; var label:String;}> = [];

		var client = app.workbenchClient;
		if (client != null) {
			var agents = client.agentService().agents();
			if (agents != null) {
				for (rec in agents.records) {
					if (rec.archived == true || rec.cwd == null || rec.cwd.length == 0) continue;
					if (rec.state == "running" || rec.state == "waiting" || rec.state == "idle") {
						rawSessions.push({cwd: rec.cwd, label: rec.name});
					}
				}
			}
			var terminals = client.terminalCatalog();
			if (terminals != null) {
				for (grp in terminals.groups) {
					if (grp.archived == true || grp.cwd == null || grp.cwd.length == 0) continue;
					rawSessions.push({cwd: grp.cwd, label: grp.name});
				}
			}
		}

		// Collect all known worktree roots across loaded snapshots as well as discovered repo roots.
		var worktreeRoots:Array<String> = [];
		var seenWt:Map<String, Bool> = [];
		for (r in rawRepos) {
			var k = PathKey.of(r.root);
			if (!seenWt.exists(k)) { seenWt.set(k, true); worktreeRoots.push(r.root); }
			var entry = entries.get(r.id);
			if (entry != null && entry.snapshot != null) {
				for (wt in entry.snapshot.worktrees) {
					var wk = PathKey.of(wt.path);
					if (!seenWt.exists(wk)) { seenWt.set(wk, true); worktreeRoots.push(wt.path); }
				}
			}
		}

		function pushUnique(map:Map<String, Array<String>>, key:String, label:String):Void {
			var list = map.get(key);
			if (list == null) { list = []; map.set(key, list); }
			if (list.indexOf(label) < 0) list.push(label);
		}

		for (s in rawSessions) {
			// Longest-prefix matching repository.
			var bestRepo:Null<ScmRepository> = null;
			var bestRepoLen = -1;
			for (r in rawRepos) {
				if (PathKey.within(r.root, s.cwd)) {
					var len = PathKey.of(r.root).length;
					if (len > bestRepoLen) { bestRepoLen = len; bestRepo = r; }
				}
			}
			if (bestRepo != null) pushUnique(byRepoId, bestRepo.id, s.label);

			// Longest-prefix matching worktree root for commit-row badges.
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

		return {byRepoId: byRepoId, byWorktreeKey: byWorktreeKey};
	}

	static function workingCopySummary(snapshot:Null<ScmSnapshot>):Null<SmartLogWorkingCopySummary> {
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

	static function scopeKey(scope:SmartLogDiffScope):String {
		return switch scope {
			case SingleCommit(h): "single:" + h;
			case StackToCommit(b, t): "cumul:" + b + ":" + t;
			case FullStack(b, t): "stack:" + b + ":" + t;
			case CommitRange(f, t): "range:" + f + ":" + t;
			case WorkingCopy: "wc";
		};
	}

	static function describeScope(scope:SmartLogDiffScope, snapshot:Null<SmartLogSnapshot>,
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
				var br = snapshot != null && snapshot.headBranch != null ? snapshot.headBranch : "HEAD";
				{title: "Working Copy Changes", subtitle: "All staged, unstaged & untracked edits compared against " + br};
		};
	}

	function requestFrameSafe():Void {
		if (!std.reactive.ReactiveRuntime.isTracking()) app.requestFrame();
	}

	static function hasRepo(repos:Array<ScmRepository>, id:String):Bool {
		for (r in repos) if (r.id == id) return true;
		return false;
	}
}
