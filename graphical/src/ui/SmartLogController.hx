package ui;

import haxe.Int64;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.widgets.overlays.Menu.MenuItem;
import feedback.NotificationKind;
import scm.ScmJob;
import scm.ScmOperation;
import scm.ScmRepository;
import scm.ScmSmartLogReader;
import scm.ScmSource;
import scm.smartlog.SmartLogGraphLayout;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraph;
import scm.smartlog.SmartLogModels;
import ui.SmartLogDiffInspector.SmartLogDiffState;
import ui.SmartLogWorkspaceIndex.SmartLogSessionRef;
import ui.SmartLogWorkspaceIndex.SmartLogTarget;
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
	public var activeRequestId:Int = 0;

	public function new() {}
}

/**
	Owns cached per-target SmartLog DAG snapshots, active diff inspection state, full-pane SmartLog
	tab lifecycle, and the sidebar mini-SmartLog view.

	All Git reads go through `ScmSmartLogReader` on the workspace `ScmSource` and run in `prepareBuild()`
	(called before UI build) or explicit user action callbacks; `buildFullView()` and `buildMiniView()`
	are pure reads of cached state.
**/
@:allow(ui)
class SmartLogController {
	final app:ExosuitApp;
	final entries:Map<String, RepoSmartLogEntry> = [];
	var nextRequestId:Int = 1;
	var activeDiffRequestId:Int = 0;
	var nextOpId:Int = 1;
	var discoveredSourceId:Null<String>;
	var discoveringRepos:Bool = false;

	var selectedTargetId:Null<String>;
	var showAllReposOverview:Bool = false;
	var selectedCommitHash:Null<String>;
	var rangeAnchorHash:Null<String>;
	var activeScope:SmartLogDiffScope = SmartLogDiffScope.WorkingCopy;
	var explicitWorkingCopySelection:Bool = false;
	var diffResult:Null<SmartLogDiffResult>;
	var diffLoading:Bool = false;
	var diffError:Null<String>;
	var diffKey:String = "";
	var activeDiffJob:Null<ScmJob<SmartLogDiffResult>>;
	var focusedFilePath:Null<String>;

	public function new(app:ExosuitApp) {
		this.app = app;
	}

	/**
		Runs from `ExosuitApp.submit()` BEFORE the reactive build starts.
		Synchronizes cached SmartLog snapshots, default selection, and active diff loads cleanly outside `body()`.
	**/
	public function prepareBuild():Void {
		var fullTabOpen = isSmartLogTabOpen();
		var panelSource = app.sourceControl.sourceControlSource();
		var miniVisible = panelSource != null && smartLogReader(panelSource) != null && isSourceControlSidebarVisible();
		if (!fullTabOpen && !miniVisible) return;

		var source = workspaceScmSource();
		var reader = smartLogReader(source);
		if (source == null || reader == null) return;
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

		var targets = SmartLogWorkspaceIndex.buildTargets(source, rawRepos, snapshotsById());

		// Ensure visible targets (discovered repos + external linked worktrees) are loaded or refreshed.
		if (fullTabOpen) {
			for (t in targets) ensureLoaded(reader, t, false);
		} else if (miniVisible && panelSource != null) {
			var panelReader = smartLogReader(panelSource);
			if (panelReader != null) {
				var miniRepo = pickMiniRepo(panelSource);
				if (miniRepo != null) {
					var miniTargets = SmartLogWorkspaceIndex.buildTargets(panelSource, panelSource.repositories(), snapshotsById());
					var miniTarget = SmartLogWorkspaceIndex.findTarget(miniTargets, miniRepo.id);
					if (miniTarget != null) ensureLoaded(panelReader, miniTarget, false);
				}
			}
		}

		if (!fullTabOpen) return;

		// Keep selection valid across repo/worktree discovery or removal.
		var activeTarget = SmartLogWorkspaceIndex.findTarget(targets, selectedTargetId);
		if (activeTarget == null) {
			var nextTarget = targets.length > 0 ? targets[0] : null;
			selectedTargetId = nextTarget == null ? null : nextTarget.targetId;
			resetSelectionForTarget(source, nextTarget);
			activeTarget = nextTarget;
		}

		if (activeTarget == null) return;

		// Validate activeScope against activeSnapshot and auto-select HEAD once the snapshot arrives.
		var activeEntry = entries.get(activeTarget.targetId);
		var activeSnapshot = activeEntry == null ? null : activeEntry.snapshot;
		if (activeSnapshot != null) {
			syncActiveScopeWithSnapshot(source, activeTarget, activeSnapshot);
			if (diffKey == "" && !diffLoading) triggerSelectedDiff();
		} else {
			var wc = targetWorkingCopy(source, activeTarget);
			if (wc != null && wc.isDirty() && diffKey == "" && !diffLoading) {
				triggerSelectedDiff();
			}
		}
	}

	/** Opens or focuses the full-pane SmartLog tab. */
	public function openSmartLog(?repoId:String, ?commitHash:String, ?showWorkingCopy:Bool):Void {
		app.host.closeCommandView();
		var source = workspaceScmSource();
		var reader = smartLogReader(source);
		var targets = buildCurrentTargets(source);

		var switchingTarget = repoId != null && repoId != selectedTargetId;
		if (repoId != null) {
			selectedTargetId = repoId;
			showAllReposOverview = false;
		} else if (selectedTargetId == null && targets.length > 0) {
			selectedTargetId = targets[0].targetId;
			switchingTarget = true;
		}

		var explicitScope = showWorkingCopy == true || commitHash != null;
		if (showWorkingCopy == true) {
			showAllReposOverview = false;
			cancelDiffJob();
			selectedCommitHash = null;
			rangeAnchorHash = null;
			focusedFilePath = null;
			diffResult = null;
			diffError = null;
			activeScope = SmartLogDiffScope.WorkingCopy;
			explicitWorkingCopySelection = true;
			diffKey = "";
		} else if (commitHash != null) {
			showAllReposOverview = false;
			cancelDiffJob();
			selectedCommitHash = commitHash;
			rangeAnchorHash = null;
			focusedFilePath = null;
			diffResult = null;
			diffError = null;
			activeScope = SmartLogDiffScope.SingleCommit(commitHash);
			explicitWorkingCopySelection = false;
			diffKey = "";
		} else if (switchingTarget) {
			var nextTarget = SmartLogWorkspaceIndex.findTarget(targets, selectedTargetId);
			resetSelectionForTarget(source, nextTarget);
		}

		var activeTarget = SmartLogWorkspaceIndex.findTarget(targets, selectedTargetId);
		var shouldTriggerDiff = explicitScope;
		if (!shouldTriggerDiff && activeTarget != null) {
			var entry = entries.get(activeTarget.targetId);
			var wc = targetWorkingCopy(source, activeTarget);
			if ((wc != null && wc.isDirty()) || (entry != null && entry.snapshot != null)) {
				shouldTriggerDiff = true;
			}
		}

		for (pane in app.host.panes) for (item in pane.items) {
			if (UiEditorTabs.smartLog(item) != null) {
				app.host.activateEditorTab(UiSmartLogTab.KEY, pane.id);
				if (reader != null && activeTarget != null) ensureLoaded(reader, activeTarget, false);
				if (shouldTriggerDiff) triggerSelectedDiff();
				app.requestFrame();
				return;
			}
		}

		var tab = new UiSmartLogTab(function(_) return buildFullView(), function() {
			cancelDiffJob();
		});
		app.host.attachSmartLog(tab);
		if (reader != null) {
			for (t in targets) ensureLoaded(reader, t, false);
		}
		if (shouldTriggerDiff) triggerSelectedDiff();
		app.requestFrame();
	}

	/** Pure read: builds the compact SmartLog section embedded inside the Source Control sidebar panel. */
	public function buildMiniView(source:ScmSource):Null<View> {
		if (source == null || smartLogReader(source) == null) return null;
		var repo = pickMiniRepo(source);
		if (repo == null) return null;

		var entry = entries.get(repo.id);
		var repoName = SmartLogWorkspaceIndex.baseName(repo.root);
		var repoId = repo.id;
		var allSource = workspaceScmSource();
		var totalTargets = allSource != null && smartLogReader(allSource) != null
			? buildCurrentTargets(allSource).length
			: source.repositories().length;

		return new MiniSmartLogView(
			repoName,
			entry == null ? null : entry.graph,
			entry == null ? true : entry.loading,
			entry == null ? null : entry.error,
			totalTargets,
			function() openSmartLog(repoId),
			function(commit) openSmartLog(repoId, commit.hash, false),
			function() openSmartLog(repoId, null, true)
		);
	}

	/** Pure read: builds the full-pane SmartLogView for the SmartLog workbench tab. */
	public function buildFullView():View {
		var source = workspaceScmSource();
		var reader = smartLogReader(source);
		var isRemote = source != null && (source.isRemote() || reader == null);
		var rawRepos = source != null && !isRemote ? source.repositories() : [];
		var snaps = snapshotsById();
		var targets = SmartLogWorkspaceIndex.buildTargets(source, rawRepos, snaps);

		var activeTarget = SmartLogWorkspaceIndex.findTarget(targets, selectedTargetId);
		if (activeTarget == null && targets.length > 0) activeTarget = targets[0];
		var targetId = activeTarget == null ? null : activeTarget.targetId;

		var ownedSessions = SmartLogWorkspaceIndex.matchSessionsToTargetsAndWorktrees(targets, snaps, collectActiveSessions());
		var repoInfos = SmartLogWorkspaceIndex.buildRepoInfos(source, targets, snaps, ownedSessions.byTargetId);

		var activeEntry:Null<RepoSmartLogEntry> = targetId == null ? null : entries.get(targetId);
		var activeSnapshot = activeEntry == null ? null : activeEntry.snapshot;
		var activeGraph = activeEntry == null ? null : activeEntry.graph;

		var selectedCommit:Null<SmartLogCommit> = null;
		if (activeSnapshot != null) {
			var selHash = selectedCommitHash;
			if (selHash != null) selectedCommit = activeSnapshot.findCommit(selHash);
			var headHash = activeSnapshot.headHash;
			if (selectedCommit == null && headHash != null)
				selectedCommit = activeSnapshot.findCommit(headHash);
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
			targetId,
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
					selectTarget(nextId);
				},
				toggleAllReposOverview: function() {
					showAllReposOverview = !showAllReposOverview;
					app.requestFrame();
				},
				refreshRepository: function() {
					var s = workspaceScmSource();
					var rdr = smartLogReader(s);
					if (s != null && rdr != null) {
						var active = SmartLogWorkspaceIndex.findTarget(buildCurrentTargets(s), selectedTargetId);
						if (active != null) {
							if (active.worktreeRoot == null) s.refreshNow(active.ownerRepoId);
							ensureLoaded(rdr, active, true);
						}
					}
					diffKey = "";
					triggerSelectedDiff();
					app.requestFrame();
				},
				refreshAll: function() {
					var s = workspaceScmSource();
					var rdr = smartLogReader(s);
					if (s != null && rdr != null) {
						for (t in buildCurrentTargets(s)) {
							if (t.worktreeRoot == null) s.refreshNow(t.ownerRepoId);
							ensureLoaded(rdr, t, true);
						}
					}
					diffKey = "";
					triggerSelectedDiff();
					app.requestFrame();
				},
				selectCommit: function(commit, shift) {
					var prevHash = selectedCommitHash;
					if (shift && prevHash != null && prevHash != commit.hash) {
						var selId = selectedTargetId;
						var curEntry = selId == null ? null : entries.get(selId);
						var curGraph = curEntry == null ? null : curEntry.graph;
						var ordered = SmartLogWorkspaceIndex.orderCommitRange(curGraph, prevHash, commit.hash);
						rangeAnchorHash = prevHash;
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
		Marks a repository (and any external linked worktrees owned by it) as stale when
		`ScmPanelController` sees a new SCM revision.
		Safe to call from inside `syncScmPresentation` (no subprocesses started here; `prepareBuild` picks it up).
	**/
	public function markScmUpdated(repositoryId:String):Void {
		var entry = entries.get(repositoryId);
		if (entry != null) entry.dirtyRevision = true;
		var extPrefix = SmartLogWorkspaceIndex.EXTERNAL_WORKTREE_PREFIX + repositoryId + ":";
		for (key => e in entries) {
			if (StringTools.startsWith(key, extPrefix)) e.dirtyRevision = true;
		}
		var selId = selectedTargetId;
		if (selId != null && (selId == repositoryId || StringTools.startsWith(selId, extPrefix))) {
			switch activeScope {
				case WorkingCopy: diffKey = "";
				case _:
			}
		}
	}

	/** Clears cached target entries when switching or detaching workspaces so stale repos never linger. */
	public function resetWorkspace():Void {
		cancelDiffJob();
		for (e in entries) {
			e.activeRequestId++;
			var job = e.activeJob;
			if (job != null) { job.cancel(); e.activeJob = null; }
		}
		entries.clear();
		discoveredSourceId = null;
		discoveringRepos = false;
		selectedTargetId = null;
		selectedCommitHash = null;
		rangeAnchorHash = null;
		activeScope = SmartLogDiffScope.WorkingCopy;
		explicitWorkingCopySelection = false;
		diffResult = null;
		diffError = null;
		diffKey = "";
		focusedFilePath = null;
	}

	public function dispose():Void {
		resetWorkspace();
	}

	function selectTarget(nextTargetId:String):Void {
		var source = workspaceScmSource();
		var reader = smartLogReader(source);
		var targets = buildCurrentTargets(source);
		var target = SmartLogWorkspaceIndex.findTarget(targets, nextTargetId);

		selectedTargetId = nextTargetId;
		showAllReposOverview = false;
		resetSelectionForTarget(source, target);

		if (reader != null && target != null) {
			ensureLoaded(reader, target, false);
		}
		var entry = entries.get(nextTargetId);
		var wc = targetWorkingCopy(source, target);
		if ((wc != null && wc.isDirty()) || (entry != null && entry.snapshot != null)) {
			triggerSelectedDiff();
		}
		app.requestFrame();
	}

	function resetSelectionForTarget(source:Null<ScmSource>, target:Null<SmartLogTarget>):Void {
		cancelDiffJob();
		selectedCommitHash = null;
		rangeAnchorHash = null;
		focusedFilePath = null;
		diffResult = null;
		diffError = null;
		diffKey = "";
		explicitWorkingCopySelection = false;

		var wc = targetWorkingCopy(source, target);
		if (wc != null && wc.isDirty()) {
			activeScope = SmartLogDiffScope.WorkingCopy;
			return;
		}
		var entry = target == null ? null : entries.get(target.targetId);
		var snap = entry == null ? null : entry.snapshot;
		var headHash = snap == null ? null : snap.headHash;
		if (snap != null && headHash != null && snap.findCommit(headHash) != null) {
			selectedCommitHash = headHash;
			activeScope = SmartLogDiffScope.SingleCommit(headHash);
		} else {
			activeScope = SmartLogDiffScope.WorkingCopy;
		}
	}

	function syncActiveScopeWithSnapshot(source:Null<ScmSource>, target:SmartLogTarget,
			activeSnapshot:SmartLogSnapshot):Void {
		var wc = targetWorkingCopy(source, target);
		var isDirty = wc != null && wc.isDirty();
		var headHash = activeSnapshot.headHash;
		var headCommit = headHash == null ? null : activeSnapshot.findCommit(headHash);

		if (!SmartLogWorkspaceIndex.scopeValidForSnapshot(activeScope, activeSnapshot)) {
			cancelDiffJob();
			rangeAnchorHash = null;
			focusedFilePath = null;
			diffResult = null;
			diffError = null;
			diffKey = "";
			explicitWorkingCopySelection = false;
			if (isDirty) {
				selectedCommitHash = headCommit == null ? null : headCommit.hash;
				activeScope = SmartLogDiffScope.WorkingCopy;
			} else if (headCommit != null) {
				selectedCommitHash = headCommit.hash;
				activeScope = SmartLogDiffScope.SingleCommit(headCommit.hash);
			} else {
				selectedCommitHash = null;
				activeScope = SmartLogDiffScope.WorkingCopy;
			}
			return;
		}

		var selHash = selectedCommitHash;
		if (selHash != null && activeSnapshot.findCommit(selHash) == null) {
			selectedCommitHash = null;
			rangeAnchorHash = null;
		}
		var anchorHash = rangeAnchorHash;
		if (anchorHash != null && activeSnapshot.findCommit(anchorHash) == null) {
			rangeAnchorHash = null;
		}

		if (selectedCommitHash == null && headCommit != null) {
			selectedCommitHash = headCommit.hash;
			if (!isDirty && !explicitWorkingCopySelection) {
				switch activeScope {
					case WorkingCopy:
						activeScope = SmartLogDiffScope.SingleCommit(headCommit.hash);
						diffKey = "";
					case _:
				}
			}
		}
	}

	function applyDiffScope(scope:SmartLogDiffScope):Void {
		activeScope = scope;
		explicitWorkingCopySelection = switch scope {
			case WorkingCopy: true;
			case _: false;
		};
		focusedFilePath = null;
		diffKey = "";
		triggerSelectedDiff();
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
		var selId = selectedTargetId;
		if (selId != null) {
			for (r in repos) {
				if (r.id == selId || StringTools.startsWith(selId, SmartLogWorkspaceIndex.EXTERNAL_WORKTREE_PREFIX + r.id + ":"))
					return r;
			}
		}
		return repos[0];
	}

	function workspaceScmSource():Null<ScmSource> {
		var editorSource = app.sourceControl.editorSourceControlSource();
		return editorSource != null ? editorSource : app.sourceControl.sourceControlSource();
	}

	static function smartLogReader(source:Null<ScmSource>):Null<ScmSmartLogReader> {
		if (source == null || source.isRemote() || !Std.isOfType(source, ScmSmartLogReader)) return null;
		var reader:ScmSmartLogReader = cast source;
		return reader;
	}

	function snapshotsById():Map<String, SmartLogSnapshot> {
		var map:Map<String, SmartLogSnapshot> = [];
		for (id => entry in entries) {
			var snap = entry.snapshot;
			if (snap != null) map.set(id, snap);
		}
		return map;
	}

	function buildCurrentTargets(source:Null<ScmSource>):Array<SmartLogTarget> {
		var reader = smartLogReader(source);
		var rawRepos = source != null && reader != null ? source.repositories() : [];
		return SmartLogWorkspaceIndex.buildTargets(source, rawRepos, snapshotsById());
	}

	static function targetWorkingCopy(source:Null<ScmSource>, target:Null<SmartLogTarget>):Null<SmartLogWorkingCopySummary> {
		if (source == null || target == null || target.worktreeRoot != null) return null;
		return SmartLogWorkspaceIndex.workingCopySummary(source.snapshot(target.ownerRepoId));
	}

	function collectActiveSessions():Array<SmartLogSessionRef> {
		var rawSessions:Array<SmartLogSessionRef> = [];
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
		return rawSessions;
	}

	function ensureLoaded(reader:ScmSmartLogReader, target:SmartLogTarget, force:Bool):RepoSmartLogEntry {
		var targetId = target.targetId;
		var existing = entries.get(targetId);
		var entry:RepoSmartLogEntry;
		if (existing == null) {
			entry = new RepoSmartLogEntry();
			entries.set(targetId, entry);
		} else {
			entry = existing;
		}
		if (!reader.canReadSmartLog(target.ownerRepoId)) return entry;

		var scmSnap = target.worktreeRoot == null ? reader.snapshot(target.ownerRepoId) : null;
		var revKey = scmSnap == null ? "none" : Int64.toStr(scmSnap.revision);
		var wc = SmartLogWorkspaceIndex.workingCopySummary(scmSnap);
		var wcKey = wc == null ? "0:0:0:0" : wc.staged + ":" + wc.unstaged + ":" + wc.untracked + ":" + wc.conflicts;

		var existingSnap = entry.snapshot;
		if (existingSnap != null && entry.wcSummaryKey != wcKey) {
			entry.wcSummaryKey = wcKey;
			entry.graph = SmartLogGraphLayout.build(existingSnap.commits, existingSnap.headHash, wc);
		}

		var needsFetch = force || entry.dirtyRevision
			|| (entry.snapshot == null && !entry.loading && entry.error == null)
			|| (entry.scmRevision != null && entry.scmRevision != revKey && !entry.loading);

		if (needsFetch) {
			var oldJob = entry.activeJob;
			if (oldJob != null) {
				oldJob.cancel();
				entry.activeJob = null;
			}
			entry.loading = true;
			entry.dirtyRevision = false;
			entry.error = null;
			entry.scmRevision = revKey;
			var ownerRepoId = target.ownerRepoId;
			var worktreeRoot = target.worktreeRoot;
			var reqId = ++nextRequestId;
			entry.activeRequestId = reqId;
			var job = reader.smartLogSnapshot(ownerRepoId, function(result) {
				if (entry.activeRequestId != reqId) return;
				entry.activeJob = null;
				entry.loading = false;
				var err = result.error;
				var snap = result.value;
				if (err != null) {
					entry.error = err.message;
				} else if (snap != null) {
					entry.snapshot = snap;
					var currentSource = workspaceScmSource();
					var latestWc = (currentSource != null && worktreeRoot == null)
						? SmartLogWorkspaceIndex.workingCopySummary(currentSource.snapshot(ownerRepoId))
						: null;
					entry.wcSummaryKey = latestWc == null ? "0:0:0:0"
						: latestWc.staged + ":" + latestWc.unstaged + ":" + latestWc.untracked + ":" + latestWc.conflicts;
					entry.graph = SmartLogGraphLayout.build(snap.commits, snap.headHash, latestWc);
					if (targetId == selectedTargetId) {
						syncActiveScopeWithSnapshot(currentSource, target, snap);
						if (diffKey == "" && !diffLoading) triggerSelectedDiff();
					}
				}
				requestFrameSafe();
			}, worktreeRoot);
			if (entry.activeRequestId == reqId && entry.loading) {
				entry.activeJob = job;
			}
		}
		return entry;
	}

	function triggerSelectedDiff():Void {
		var targetId = selectedTargetId;
		if (targetId == null) return;
		var source = workspaceScmSource();
		var reader = smartLogReader(source);
		if (source == null || reader == null) return;
		var target = SmartLogWorkspaceIndex.findTarget(buildCurrentTargets(source), targetId);
		if (target == null || !reader.canReadSmartLog(target.ownerRepoId)) return;

		var entry = entries.get(targetId);
		var snap = entry == null ? null : entry.snapshot;
		var graph = entry == null ? null : entry.graph;
		var revVal = entry == null ? null : entry.scmRevision;
		var revPart = revVal == null ? "" : revVal;

		var key = targetId + ":" + SmartLogWorkspaceIndex.scopeKey(activeScope) + ":" + revPart;
		if (key == diffKey) return;
		diffKey = key;

		cancelDiffJob();
		diffLoading = true;
		diffError = null;

		var labels = SmartLogWorkspaceIndex.describeScope(activeScope, snap, graph);
		var reqId = ++activeDiffRequestId;
		var job = reader.smartLogDiff(target.ownerRepoId, activeScope, labels.title, labels.subtitle, function(res) {
			if (activeDiffRequestId != reqId) return;
			activeDiffJob = null;
			diffLoading = false;
			var err = res.error;
			if (err != null) {
				diffError = err.message;
				diffResult = null;
			} else {
				diffError = null;
				diffResult = res.value;
			}
			requestFrameSafe();
		}, target.worktreeRoot);
		if (activeDiffRequestId == reqId && diffLoading) {
			activeDiffJob = job;
		}
	}

	function cancelDiffJob():Void {
		activeDiffRequestId++;
		var job = activeDiffJob;
		if (job != null) {
			job.cancel();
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

		var selId = selectedTargetId;
		var entry = selId == null ? null : entries.get(selId);
		var entryGraph = entry == null ? null : entry.graph;
		var stackInfo = entryGraph == null ? null : entryGraph.stackInfoFor(commit.hash);
		if (!commit.isPublic && stackInfo != null) {
			var base = stackInfo.baseHash;
			if (base != null) {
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
		}

		// Gate checkout actions on discovered writable repositories (trust + write capability + non-external).
		var s = workspaceScmSource();
		var activeTarget = s == null ? null : SmartLogWorkspaceIndex.findTarget(buildCurrentTargets(s), selectedTargetId);
		var canWriteRepo = s != null && activeTarget != null && activeTarget.canWrite && activeTarget.worktreeRoot == null
			&& s.canWrite(activeTarget.ownerRepoId);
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
		var s = workspaceScmSource();
		if (s == null) return;
		var activeTarget = SmartLogWorkspaceIndex.findTarget(buildCurrentTargets(s), selectedTargetId);
		if (activeTarget == null || !activeTarget.canWrite || activeTarget.worktreeRoot != null) return;
		var repoId = activeTarget.ownerRepoId;
		if (!s.canWrite(repoId)) return;
		var snap = s.snapshot(repoId);
		if (snap == null) return;
		var opId = "smartlog-checkout-" + (nextOpId++);
		s.apply(repoId, opId, snap.revision, ScmOperation.Checkout(ref), function(result) {
			var err = result.error;
			if (err != null) {
				app.host.getNotifications().publish("Checkout failed: " + err.message, NotificationKind.Error, "scm");
			} else {
				var reader = smartLogReader(s);
				if (reader != null) ensureLoaded(reader, activeTarget, true);
				diffKey = "";
				triggerSelectedDiff();
			}
			requestFrameSafe();
		});
	}

	function openRepoRelativeFile(relPath:String):Void {
		var s = workspaceScmSource();
		if (s == null || relPath == null || relPath.length == 0) return;
		var activeTarget = SmartLogWorkspaceIndex.findTarget(buildCurrentTargets(s), selectedTargetId);
		if (activeTarget == null) return;
		var fullPath = PathKey.of(activeTarget.root, false) + "/" + relPath;
		app.application.open(fullPath);
		app.requestFrame();
	}

	function requestFrameSafe():Void {
		if (!std.reactive.ReactiveRuntime.isTracking()) app.requestFrame();
	}
}
