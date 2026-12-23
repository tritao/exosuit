package ui;

import haxeon.ui.Color;
import haxeon.ui.CornerRadii;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.GridTemplate;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Length;
import haxeon.ui.LengthUnit;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Grid;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraph;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraphRow;
import scm.smartlog.SmartLogGraphLayout.SmartLogRowKind;
import scm.smartlog.SmartLogModels;
import ui.SmartLogDiffInspector.SmartLogDiffState;
import ui.SmartLogGraphPainter.SmartLogGraphGutter;
import workspace.PathKey;

/** Summary card data for one repository, submodule, or linked worktree in the workspace. */
class SmartLogRepoInfo {
	public final targetId:String;
	public final root:String;
	public final trusted:Bool;
	public final canWrite:Bool;
	public final displayName:String;
	public final kindLabel:String;
	public final branchLabel:String;
	public final dirtyCount:Int;
	public final draftCount:Int;
	public final driftedSubmodule:Bool;
	public final rebaseOrMerge:Bool;
	public final activeSessions:Array<String>;
	public final isSubmodule:Bool;
	public final isWorktree:Bool;

	public function new(targetId:String, root:String, trusted:Bool, canWrite:Bool,
			displayName:String, kindLabel:String, branchLabel:String,
			dirtyCount:Int, draftCount:Int, driftedSubmodule:Bool, rebaseOrMerge:Bool,
			activeSessions:Array<String>, isSubmodule:Bool, isWorktree:Bool) {
		this.targetId = targetId;
		this.root = root;
		this.trusted = trusted;
		this.canWrite = canWrite;
		this.displayName = displayName;
		this.kindLabel = kindLabel;
		this.branchLabel = branchLabel;
		this.dirtyCount = dirtyCount;
		this.draftCount = draftCount;
		this.driftedSubmodule = driftedSubmodule;
		this.rebaseOrMerge = rebaseOrMerge;
		this.activeSessions = activeSessions;
		this.isSubmodule = isSubmodule;
		this.isWorktree = isWorktree;
	}

	public function hasActivity():Bool
		return dirtyCount > 0 || draftCount > 0 || driftedSubmodule || rebaseOrMerge || activeSessions.length > 0;
}

/** Callbacks that drive SmartLogView interactions. */
typedef SmartLogViewCallbacks = {
	var selectRepository:String->Void;
	var toggleAllReposOverview:Void->Void;
	var refreshRepository:Void->Void;
	var refreshAll:Void->Void;
	var selectCommit:(SmartLogCommit, Bool)->Void;
	var selectStackDiff:(SmartLogCommit, String, String)->Void;
	var selectWorkingCopy:Void->Void;
	var selectScope:SmartLogDiffScope->Void;
	var focusFile:Null<String>->Void;
	var openFile:String->Void;
	var commitContextMenu:(SmartLogCommit, UiEvent)->Void;
}

private class SmartLogViewState {
	final scrolls:Map<String, ScrollController> = [];
	public function new() {}
	public function scrollFor(repoId:String):ScrollController {
		var existing = scrolls.get(repoId);
		if (existing != null) return existing;
		var created = new ScrollController();
		scrolls.set(repoId, created);
		return created;
	}
}

/**
	Full-pane Meta SmartLog / Interactive Smartlog (ISL) view inside Exosuit.
	Top: multi-repo / submodule / worktree switcher strip with live status & active-agent badges.
	Left: bottom-to-top SmartLog commit graph (or "All Active Repos" cross-repo overview).
	Right: synchronized multi-file diff inspector (Single Commit / Base→Here / Entire Stack / Range / Working Copy).
**/
class SmartLogView implements Stateful<SmartLogViewState> {
	public static final Kind = new StyleType("smartlog-view");
	final isRemoteWorkspace:Bool;
	final repos:Array<SmartLogRepoInfo>;
	final selectedRepoId:Null<String>;
	final showAllReposOverview:Bool;
	final snapshot:Null<SmartLogSnapshot>;
	final graph:Null<SmartLogGraph>;
	final graphLoading:Bool;
	final graphError:Null<String>;
	final rangeAnchorHash:Null<String>;
	final diffState:SmartLogDiffState;
	final sessionLabelsByWorktreeKey:Map<String, Array<String>>;
	final callbacks:SmartLogViewCallbacks;

	public function new(isRemoteWorkspace:Bool, repos:Array<SmartLogRepoInfo>, selectedRepoId:Null<String>,
			showAllReposOverview:Bool, snapshot:Null<SmartLogSnapshot>, graph:Null<SmartLogGraph>,
			graphLoading:Bool, graphError:Null<String>, rangeAnchorHash:Null<String>,
			diffState:SmartLogDiffState, sessionLabelsByWorktreeKey:Map<String, Array<String>>,
			callbacks:SmartLogViewCallbacks) {
		this.isRemoteWorkspace = isRemoteWorkspace;
		this.repos = repos;
		this.selectedRepoId = selectedRepoId;
		this.showAllReposOverview = showAllReposOverview;
		this.snapshot = snapshot;
		this.graph = graph;
		this.graphLoading = graphLoading;
		this.graphError = graphError;
		this.rangeAnchorHash = rangeAnchorHash;
		this.diffState = diffState;
		this.sessionLabelsByWorktreeKey = sessionLabelsByWorktreeKey;
		this.callbacks = callbacks;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):SmartLogViewState
		return new SmartLogViewState();

	public function body(context:BuildContext, uiState:SmartLogViewState):ViewRoot {
		var tokens = context.theme.tokens;
		if (isRemoteWorkspace) {
			var remoteStyle = new LayoutStyle();
			remoteStyle.width = LayoutAxis.stretch();
			remoteStyle.height = LayoutAxis.grow();
			remoteStyle.background = tokens.surface;
			return new Column([
				new Keyed("msg", SmartLogGraphPainter.paddedMessage(
					"SmartLog currently requires a local Git workspace. Switch to a local workspace to inspect commit stacks.",
					tokens.textSecondary, 20.0, 20.0))
			], remoteStyle).build(context);
		}

		var topSections:Array<Keyed> = [];
		topSections.push(new Keyed("repo-strip", buildRepoStrip(context)));

		var leftPane = showAllReposOverview ? buildAllReposOverview(context) : buildGraphPane(context, uiState);
		var leftStyle = new LayoutStyle();
		leftStyle.width = LayoutAxis.percent(0.44);
		leftStyle.height = LayoutAxis.grow();
		leftStyle.clipHorizontal = true;
		var leftWrapped = new Column([new Keyed("content", leftPane)], leftStyle);

		var inspector = new SmartLogDiffInspector(diffState, callbacks.selectScope, callbacks.focusFile, callbacks.openFile);
		var rightInnerStyle = new LayoutStyle();
		rightInnerStyle.width = LayoutAxis.stretch();
		rightInnerStyle.height = LayoutAxis.grow();
		rightInnerStyle.clipHorizontal = true;
		rightInnerStyle.background = tokens.surface;
		var rightStyle = new LayoutStyle();
		rightStyle.width = LayoutAxis.percent(0.56);
		rightStyle.height = LayoutAxis.grow();
		rightStyle.clipHorizontal = true;
		rightStyle.padding = new Insets(0.0, 0.0, 0.0, 1.0);
		rightStyle.background = WorkbenchBoundary.color(context);
		var rightWrapped = new Column([
			new Keyed("inspector", new Column([new Keyed("v", inspector)], rightInnerStyle))
		], rightStyle);

		var splitStyle = new LayoutStyle();
		splitStyle.width = LayoutAxis.stretch();
		splitStyle.height = LayoutAxis.grow();
		splitStyle.clipHorizontal = true;
		topSections.push(new Keyed("split", new Row([
			new Keyed("left", leftWrapped),
			new Keyed("right", rightWrapped)
		], splitStyle)));

		var rootStyle = new LayoutStyle();
		rootStyle.width = LayoutAxis.stretch();
		rootStyle.height = LayoutAxis.grow();
		rootStyle.background = tokens.surface;
		return new Column(topSections, rootStyle).build(context);
	}

	function buildRepoStrip(context:BuildContext):View {
		var tokens = context.theme.tokens;
		var activeCount = 0;
		for (r in repos) if (r.hasActivity()) activeCount++;

		var overviewLabel = activeCount > 0 ? "All Repos (" + activeCount + " active)" : "All Repos (" + repos.length + ")";
		var overviewStyle = new LayoutStyle();
		overviewStyle.height = LayoutAxis.fixed(30.0);
		overviewStyle.padding = new Insets(4.0, 10.0, 4.0, 10.0);
		var allReposBtn = new Button(overviewLabel, overviewStyle, callbacks.toggleAllReposOverview,
			true, showAllReposOverview ? ButtonVariant.Primary : ButtonVariant.Secondary);

		var pillItems:Array<Keyed> = [];
		var totalPillEst = 0.0;
		for (i in 0...repos.length) {
			var info = repos[i];
			var targetId = info.targetId;
			var isSelected = !showAllReposOverview && selectedRepoId == targetId;
			pillItems.push(new Keyed("repo-" + i, buildRepoPill(context, info, isSelected, function() {
				callbacks.selectRepository(targetId);
			})));
			totalPillEst += estimateRepoPillWidth(info) + (i > 0 ? 6.0 : 0.0);
		}

		var pillsRowStyle = new LayoutStyle();
		pillsRowStyle.childGap = 6.0;
		pillsRowStyle.childAlignY = LayoutAlignmentY.Center;

		var pillsScrollStyle = new LayoutStyle();
		pillsScrollStyle.width = LayoutAxis.grow();
		pillsScrollStyle.height = LayoutAxis.fixed(34.0);
		pillsScrollStyle.clipHorizontal = true;
		var estW = totalPillEst + 16.0;
		var pillsScroll = new ScrollView(new Row(pillItems, pillsRowStyle),
			pillsScrollStyle, ScrollAxis.Horizontal, fillViewport: false,
			contentExtentProvider: function(vw, vh) return {width: Math.max(vw, estW), height: vh});

		var refreshStyle = new LayoutStyle();
		refreshStyle.height = LayoutAxis.fixed(28.0);
		refreshStyle.padding = new Insets(4.0, 10.0, 4.0, 10.0);
		var refreshBtn = new Button("Refresh", refreshStyle,
			showAllReposOverview ? callbacks.refreshAll : callbacks.refreshRepository,
			true, ButtonVariant.Secondary);

		var barStyle = new LayoutStyle();
		barStyle.width = LayoutAxis.stretch();
		barStyle.height = LayoutAxis.fixed(44.0);
		barStyle.clipHorizontal = true;
		barStyle.padding = new Insets(5.0, 10.0, 5.0, 10.0);
		barStyle.childGap = 8.0;
		barStyle.childAlignY = LayoutAlignmentY.Center;
		barStyle.background = tokens.surfaceSunken;

		return new Row([
			new Keyed("all-repos", allReposBtn),
			new Keyed("pills", pillsScroll),
			new Keyed("refresh", refreshBtn)
		], barStyle);
	}

	function buildRepoPill(context:BuildContext, info:SmartLogRepoInfo, selected:Bool, onClick:Void->Void):View {
		var tokens = context.theme.tokens;
		var parts:Array<Keyed> = [];
		var prefix = info.isSubmodule ? "sub · " : info.isWorktree ? "wt · " : "";
		parts.push(new Keyed("name", new Text(prefix + info.displayName, null,
			selected ? tokens.accent : tokens.textPrimary, TextStyleOverride.text(Length.rem(12.5 / 16.0)))));
		if (info.branchLabel.length > 0)
			parts.push(new Keyed("br", SmartLogGraphPainter.pill(info.branchLabel, tokens.textSecondary, 0.14)));
		if (info.draftCount > 0)
			parts.push(new Keyed("drafts", SmartLogGraphPainter.pill("↑" + info.draftCount, tokens.accent, 0.18)));
		if (info.dirtyCount > 0)
			parts.push(new Keyed("dirty", SmartLogGraphPainter.pill("*" + info.dirtyCount, tokens.warning, 0.18)));
		if (info.driftedSubmodule)
			parts.push(new Keyed("drift", SmartLogGraphPainter.pill("drifted", tokens.danger, 0.18)));
		if (info.activeSessions.length > 0) {
			var label = info.activeSessions.length == 1 ? info.activeSessions[0] : info.activeSessions.length + " agents";
			parts.push(new Keyed("agent", SmartLogGraphPainter.pill(label, tokens.success, 0.16)));
		}

		var innerStyle = new LayoutStyle();
		innerStyle.height = LayoutAxis.fixed(28.0);
		innerStyle.padding = new Insets(3.0, 9.0, 3.0, 9.0);
		innerStyle.childGap = 5.0;
		innerStyle.childAlignY = LayoutAlignmentY.Center;
		// Keep inner fill opaque so the 1px accent frame border never bleeds through behind the text.
		innerStyle.background = tokens.surface;
		innerStyle.radius = CornerRadii.all(5.0);

		var frameStyle = new LayoutStyle();
		frameStyle.padding = new Insets(1.0, 1.0, 1.0, 1.0);
		frameStyle.background = selected ? tokens.accent : WorkbenchBoundary.color(context);
		frameStyle.radius = CornerRadii.all(6.0);

		var row = new Column([
			new Keyed("inner", new Row(parts, innerStyle))
		], frameStyle);

		var mod = new RootModifier();
		mod.on(UiEventKind.PointerDown, function(e) {
			if (e.button == 0) onClick();
		});
		return mod.modify(row);
	}

	function buildAllReposOverview(context:BuildContext):View {
		var tokens = context.theme.tokens;
		var cards:Array<Keyed> = [];

		var headerStyle = new LayoutStyle();
		headerStyle.width = LayoutAxis.stretch();
		headerStyle.clipHorizontal = true;
		headerStyle.padding = new Insets(10.0, 12.0, 8.0, 12.0);
		headerStyle.childGap = 3.0;
		cards.push(new Keyed("hdr", new Column([
			new Keyed("t", new Text("Workspace Git Overview", null, tokens.textPrimary, TextStyleOverride.text(Length.rem(14.5 / 16.0)))),
			new Keyed("s", new Text("All repositories, submodules, and linked worktrees — click any card to inspect its SmartLog stacks.",
				null, tokens.textSecondary, new TextStyleOverride(fontSize: Length.rem(12.0 / 16.0), wrap: TextWrap.WordCharacter)))
		], headerStyle)));

		if (repos.length == 0) {
			cards.push(new Keyed("none", SmartLogGraphPainter.paddedMessage("No Git repositories discovered in this workspace.", tokens.textSecondary)));
		} else {
			var repoCards:Array<Keyed> = [];
			for (i in 0...repos.length) {
				var info = repos[i];
				var targetId = info.targetId;
				var topLine:Array<Keyed> = [
					new Keyed("name", new MiddleEllipsisText(info.displayName, false,
						new TextStyleOverride(fontSize: Length.rem(13.5 / 16.0), wrap: TextWrap.None, color: tokens.textPrimary))),
					new Keyed("kind", SmartLogGraphPainter.pill(info.kindLabel, tokens.textSecondary, 0.14))
				];
				if (info.branchLabel.length > 0)
					topLine.push(new Keyed("branch", SmartLogGraphPainter.pill(info.branchLabel, tokens.accent, 0.16)));

				var topStyle = new LayoutStyle();
				topStyle.width = LayoutAxis.stretch();
				topStyle.clipHorizontal = true;
				topStyle.childGap = 6.0;
				topStyle.childAlignY = LayoutAlignmentY.Center;

				var badges:Array<Keyed> = [];
				if (info.draftCount > 0)
					badges.push(new Keyed("d", SmartLogGraphPainter.pill(
						info.draftCount + " draft " + (info.draftCount == 1 ? "commit" : "commits"), tokens.accent, 0.14)));
				if (info.dirtyCount > 0)
					badges.push(new Keyed("w", SmartLogGraphPainter.pill(info.dirtyCount + " uncommitted", tokens.warning, 0.16)));
				if (info.driftedSubmodule)
					badges.push(new Keyed("sm", SmartLogGraphPainter.pill("submodule pointer drifted", tokens.danger, 0.16)));
				if (info.rebaseOrMerge)
					badges.push(new Keyed("rb", SmartLogGraphPainter.pill("rebase / merge in progress", tokens.danger, 0.18)));
				if (info.activeSessions.length > 0)
					badges.push(new Keyed("ag", SmartLogGraphPainter.pill("active: " + info.activeSessions.join(", "), tokens.success, 0.16)));
				if (badges.length == 0)
					badges.push(new Keyed("clean", new Text("Clean · up to date with trunk", null, tokens.textSecondary, TextStyleOverride.text(Length.rem(11.5 / 16.0)))));

				var badgeRowStyle = new LayoutStyle();
				badgeRowStyle.width = LayoutAxis.stretch();
				badgeRowStyle.clipHorizontal = true;
				badgeRowStyle.childGap = 6.0;
				badgeRowStyle.childAlignY = LayoutAlignmentY.Center;

				var cardInnerStyle = new LayoutStyle();
				cardInnerStyle.width = LayoutAxis.stretch();
				cardInnerStyle.clipHorizontal = true;
				cardInnerStyle.padding = new Insets(9.0, 12.0, 9.0, 12.0);
				cardInnerStyle.childGap = 5.0;
				cardInnerStyle.background = info.hasActivity()
					? tokens.surfaceSunken
					: SmartLogGraphPainter.tint(tokens.surfaceSunken, 0.65);
				cardInnerStyle.radius = CornerRadii.all(5.0);

				var cardFrameStyle = new LayoutStyle();
				cardFrameStyle.width = LayoutAxis.stretch();
				cardFrameStyle.clipHorizontal = true;
				cardFrameStyle.padding = new Insets(1.0, 1.0, 1.0, 1.0);
				cardFrameStyle.background = info.driftedSubmodule || info.rebaseOrMerge
					? tokens.danger
					: info.hasActivity() ? SmartLogGraphPainter.tint(tokens.accent, 0.45) : WorkbenchBoundary.color(context);
				cardFrameStyle.radius = CornerRadii.all(6.0);

				var card = new Column([
					new Keyed("in", new Column([
						new Keyed("top", new Row(topLine, topStyle)),
						new Keyed("path", new MiddleEllipsisText(info.root, true,
							new TextStyleOverride(FontFamily.Monospace, Length.rem(11.0 / 16.0), wrap: TextWrap.None, color: tokens.textSecondary))),
						new Keyed("badges", new Row(badges, badgeRowStyle))
					], cardInnerStyle))
				], cardFrameStyle);

				var mod = new RootModifier();
				mod.on(UiEventKind.PointerDown, function(e) {
					if (e.button == 0) callbacks.selectRepository(targetId);
				});
				repoCards.push(new Keyed("card:" + targetId, mod.modify(card)));
			}
			var cardsGridStyle = new LayoutStyle {
				width = LayoutAxis.stretch(),
				clipHorizontal = true,
				columnGap = context.rem(0.5),
				rowGap = context.rem(0.5),
			};
			cards.push(new Keyed("repo-cards-grid",
				new Grid(repoCards, GridTemplate.fill(18.0, unit: LengthUnit.Rem), cardsGridStyle)));
		}

		var listStyle = new LayoutStyle();
		listStyle.width = LayoutAxis.stretch();
		listStyle.clipHorizontal = true;
		listStyle.padding = new Insets(6.0, 12.0, 14.0, 12.0);
		listStyle.childGap = 8.0;

		var svStyle = new LayoutStyle();
		svStyle.width = LayoutAxis.stretch();
		svStyle.height = LayoutAxis.grow();
		svStyle.clipHorizontal = true;
		return new ScrollView(new Column(cards, listStyle), svStyle, ScrollAxis.Vertical, fillViewport: true);
	}

	function buildGraphPane(context:BuildContext, uiState:SmartLogViewState):View {
		var tokens = context.theme.tokens;
		var sections:Array<Keyed> = [];

		var activeRepo:Null<SmartLogRepoInfo> = null;
		for (r in repos) if (r.targetId == selectedRepoId) { activeRepo = r; break; }
		var titleText = activeRepo != null ? activeRepo.displayName : "SmartLog";
		var metaParts:Array<String> = [];
		if (snapshot != null && snapshot.trunkRef != null) metaParts.push("trunk: " + snapshot.trunkRef);
		if (graph != null && graph.stackCount > 0) metaParts.push(graph.stackCount + (graph.stackCount == 1 ? " stack" : " stacks"));
		if (snapshot != null && snapshot.draftCount > 0) metaParts.push(snapshot.draftCount + " draft");
		if (snapshot != null && snapshot.worktrees.length > 1) metaParts.push(snapshot.worktrees.length + " worktrees");
		if (snapshot != null && snapshot.submodules.length > 0) metaParts.push(snapshot.submodules.length + " submodules");
		metaParts.push("Shift+click to diff range · Right-click for actions");
		var subText = metaParts.join(" · ");

		var subTextStyle = new LayoutStyle();
		subTextStyle.width = LayoutAxis.stretch();
		var hdrStyle = new LayoutStyle();
		hdrStyle.width = LayoutAxis.stretch();
		hdrStyle.clipHorizontal = true;
		hdrStyle.padding = new Insets(8.0, 12.0, 6.0, 12.0);
		hdrStyle.childGap = 2.0;
		sections.push(new Keyed("hdr", new Column([
			new Keyed("t", new Text(titleText, null, tokens.textPrimary, TextStyleOverride.text(Length.rem(14.5 / 16.0)))),
			new Keyed("s", new Text(subText, subTextStyle, tokens.textSecondary, new TextStyleOverride(fontSize: Length.rem(11.0 / 16.0), wrap: TextWrap.WordCharacter)))
		], hdrStyle)));

		if (activeRepo != null && !activeRepo.trusted) {
			var untrustedStyle = new LayoutStyle();
			untrustedStyle.width = LayoutAxis.stretch();
			untrustedStyle.padding = new Insets(6.0, 12.0, 6.0, 12.0);
			untrustedStyle.background = SmartLogGraphPainter.tint(tokens.warning, 0.14);
			sections.push(new Keyed("untrusted-banner", new Text(
				"Restricted mode (untrusted repo): read-only inspection; checkout disabled until trusted.",
				untrustedStyle, tokens.warning, new TextStyleOverride(fontSize: Length.rem(11.5 / 16.0), wrap: TextWrap.WordCharacter))));
		}

		if (snapshot != null && (snapshot.rebaseInProgress || snapshot.mergeInProgress)) {
			var bannerStyle = new LayoutStyle();
			bannerStyle.width = LayoutAxis.grow();
			bannerStyle.padding = new Insets(7.0, 12.0, 7.0, 12.0);
			bannerStyle.background = SmartLogGraphPainter.tint(tokens.danger, 0.16);
			var bannerText = snapshot.rebaseInProgress
				? "Rebase in progress — resolve conflicts or finish/abort the rebase."
				: "Merge in progress — resolve conflicts and commit or abort.";
			sections.push(new Keyed("op-banner", new Text(bannerText, bannerStyle, tokens.danger,
				new TextStyleOverride(fontSize: Length.rem(12.0 / 16.0), wrap: TextWrap.WordCharacter))));
		}

		if (snapshot != null && snapshot.submodules.length > 0) {
			var drifted:Array<String> = [];
			for (sm in snapshot.submodules) {
				switch sm.state {
					case Modified: drifted.push(sm.path + " (moved)");
					case Conflict: drifted.push(sm.path + " (conflict)");
					case Uninitialized: drifted.push(sm.path + " (uninitialized)");
					case Clean:
				}
			}
			if (drifted.length > 0) {
				var smBannerStyle = new LayoutStyle();
				smBannerStyle.width = LayoutAxis.grow();
				smBannerStyle.padding = new Insets(5.0, 12.0, 5.0, 12.0);
				smBannerStyle.background = SmartLogGraphPainter.tint(tokens.warning, 0.14);
				sections.push(new Keyed("sm-banner", new Text("Submodules out of sync: " + drifted.join(", "),
					smBannerStyle, tokens.warning, new TextStyleOverride(fontSize: Length.rem(11.5 / 16.0), wrap: TextWrap.WordCharacter))));
			}
		}

		if (graphLoading && graph == null) {
			sections.push(new Keyed("loading", SmartLogGraphPainter.paddedMessage("Reading Git commit graph…", tokens.textSecondary, 12.0, 14.0)));
		} else if (graphError != null) {
			sections.push(new Keyed("err", SmartLogGraphPainter.paddedMessage(graphError, tokens.danger, 12.0, 14.0)));
		} else if (graph == null || graph.rows.length == 0) {
			sections.push(new Keyed("empty", SmartLogGraphPainter.paddedMessage("No commits found in this repository yet.", tokens.textSecondary, 12.0, 14.0)));
		} else {
			var rowViews:Array<Keyed> = [];
			for (row in graph.rows) {
				rowViews.push(new Keyed(row.key, buildGraphRow(context, row, graph.maxColumns)));
			}
			var colStyle = new LayoutStyle();
			colStyle.width = LayoutAxis.stretch();
			colStyle.clipHorizontal = true;
			colStyle.padding = new Insets(4.0, 6.0, 16.0, 6.0);
			colStyle.childGap = 0.0;
			var scrollCtrl = uiState.scrollFor(selectedRepoId == null ? "" : selectedRepoId);
			var svStyle = new LayoutStyle();
			svStyle.width = LayoutAxis.stretch();
			svStyle.height = LayoutAxis.grow();
			svStyle.clipHorizontal = true;
			sections.push(new Keyed("graph-scroll", new ScrollView(
				new Column(rowViews, colStyle), svStyle, ScrollAxis.Vertical, scrollCtrl, fillViewport: true)));
		}

		var paneStyle = new LayoutStyle();
		paneStyle.width = LayoutAxis.stretch();
		paneStyle.height = LayoutAxis.grow();
		paneStyle.clipHorizontal = true;
		return new Column(sections, paneStyle);
	}

	function buildGraphRow(context:BuildContext, row:SmartLogGraphRow, maxColumns:Int):View {
		var tokens = context.theme.tokens;
		switch row.kind {
			case TrunkElision(hint):
				var elStyle = new LayoutStyle();
				elStyle.width = LayoutAxis.grow();
				elStyle.height = LayoutAxis.fixed(SmartLogGraphPainter.ELISION_ROW_HEIGHT);
				elStyle.childAlignY = LayoutAlignmentY.Center;
				elStyle.childGap = 6.0;
				return new Row([
					new Keyed("g", new SmartLogGraphGutter(row, maxColumns, false, false)),
					new Keyed("lbl", new Text("~ " + hint, null, tokens.textSecondary, TextStyleOverride.text(Length.rem(11.0 / 16.0))))
				], elStyle);

			case WorkingCopy(_, summary):
				var isSelected = switch diffState.activeScope { case WorkingCopy: true; case _: false; };
				var badges:Array<Keyed> = [
					new Keyed("t", new Text("Working Copy", null, tokens.warning, TextStyleOverride.text(Length.rem(13.0 / 16.0))))
				];
				if (summary.conflicts > 0)
					badges.push(new Keyed("cf", SmartLogGraphPainter.pill(summary.conflicts + " conflicts", tokens.danger, 0.18)));
				if (summary.staged > 0)
					badges.push(new Keyed("st", SmartLogGraphPainter.pill(summary.staged + " staged", tokens.success, 0.16)));
				if (summary.unstaged > 0)
					badges.push(new Keyed("un", SmartLogGraphPainter.pill(summary.unstaged + " modified", tokens.warning, 0.16)));
				if (summary.untracked > 0)
					badges.push(new Keyed("ut", SmartLogGraphPainter.pill(summary.untracked + " untracked", tokens.textSecondary, 0.14)));

				var contentColStyle = new LayoutStyle();
				contentColStyle.width = LayoutAxis.grow();
				contentColStyle.clipHorizontal = true;
				contentColStyle.childGap = 3.0;
				contentColStyle.padding = new Insets(6.0, 8.0, 6.0, 4.0);

				var topRowStyle = new LayoutStyle();
				topRowStyle.width = LayoutAxis.grow();
				topRowStyle.clipHorizontal = true;
				topRowStyle.childGap = 6.0;
				topRowStyle.childAlignY = LayoutAlignmentY.Center;

				var rowStyle = new LayoutStyle();
				rowStyle.width = LayoutAxis.grow();
				rowStyle.height = LayoutAxis.fixed(SmartLogGraphPainter.FULL_ROW_HEIGHT);
				rowStyle.clipHorizontal = true;
				rowStyle.childAlignY = LayoutAlignmentY.Center;
				rowStyle.background = SmartLogGraphPainter.tint(tokens.warning, isSelected ? 0.15 : 0.06);
				rowStyle.radius = CornerRadii.all(5.0);

				var wcRow = new Row([
					new Keyed("g", new SmartLogGraphGutter(row, maxColumns, false, isSelected)),
					new Keyed("c", new Column([
						new Keyed("top", new Row(badges, topRowStyle)),
						new Keyed("sub", new Text("Uncommitted changes above HEAD · click to view all diffs",
							null, tokens.textSecondary, new TextStyleOverride(fontSize: Length.rem(11.0 / 16.0), wrap: TextWrap.None)))
					], contentColStyle))
				], rowStyle);

				var mod = new RootModifier();
				mod.on(UiEventKind.PointerDown, function(e) {
					if (e.button == 0) callbacks.selectWorkingCopy();
				});
				return mod.modify(wcRow);

			case Commit(commit):
				var isSelected = diffState.selectedCommit != null && diffState.selectedCommit.hash == commit.hash;
				var isRangeAnchor = rangeAnchorHash != null && rangeAnchorHash == commit.hash;
				var stackInfo = row.stackInfo;

				var metaItems:Array<Keyed> = [];
				if (commit.isHead) {
					metaItems.push(new Keyed("head-at", SmartLogGraphPainter.pill("@ HEAD", tokens.accent, 0.22)));
				}
				metaItems.push(new Keyed("hash", new Text(commit.shortHash, null,
					commit.isPublic ? tokens.textSecondary : SmartLogGraphPainter.laneColor(row.colorIndex, context.theme),
					TextStyleOverride.text(Length.rem(11.5 / 16.0), null, null, FontFamily.Monospace))));

				var maxRefs = Std.int(Math.min(commit.refs.length, 2));
				for (ri in 0...maxRefs) {
					var ref = commit.refs[ri];
					var rColor = switch ref.kind {
						case LocalBranch: ref.isCurrent ? tokens.accent : tokens.success;
						case RemoteBranch: tokens.textSecondary;
						case Tag: tokens.warning;
						case WorktreeHead: Color.rgba(164.0 / 255.0, 114.0 / 255.0, 232.0 / 255.0, 1.0);
					};
					var rawLabel = switch ref.kind {
						case WorktreeHead: "wt:" + ref.name;
						case _: ref.name;
					};
					metaItems.push(new Keyed("ref-" + ri, SmartLogGraphPainter.pill(truncateLabel(rawLabel, 20), rColor, 0.16)));
				}
				if (commit.refs.length > maxRefs) {
					metaItems.push(new Keyed("ref-more", SmartLogGraphPainter.pill("+" + (commit.refs.length - maxRefs), tokens.textSecondary, 0.12)));
				}

				var commitAgents:Array<String> = [];
				for (wtPath in commit.worktreePaths) {
					var found = sessionLabelsByWorktreeKey.get(PathKey.of(wtPath));
					if (found != null) for (lbl in found) if (commitAgents.indexOf(lbl) < 0) commitAgents.push(lbl);
				}
				if (commitAgents.length > 0) {
					var agLabel = commitAgents.length == 1 ? "agent: " + commitAgents[0] : commitAgents.length + " agents";
					metaItems.push(new Keyed("agents", SmartLogGraphPainter.pill(agLabel, tokens.success, 0.18)));
				}

				if (commit.touchesSubmodule) {
					metaItems.push(new Keyed("submod", SmartLogGraphPainter.pill("submodule", tokens.warning, 0.16)));
				}

				if (!commit.isPublic && stackInfo != null && stackInfo.baseHash != null && stackInfo.size > 1
					&& (isSelected || commit.hash == stackInfo.tipHash)) {
					var base = stackInfo.baseHash;
					var tip = stackInfo.tipHash;
					var stackBtnStyle = new LayoutStyle();
					stackBtnStyle.height = LayoutAxis.fixed(20.0);
					stackBtnStyle.padding = new Insets(1.0, 6.0, 1.0, 6.0);
					var btn = new Button("Stack (" + stackInfo.size + ")", stackBtnStyle, function() {
						callbacks.selectStackDiff(commit, base, tip);
					}, true, ButtonVariant.Secondary);
					// Stop PointerDown from bubbling to the row so clicking "Stack (N)" only fires the stack diff once.
					var stopBubble = new RootModifier();
					stopBubble.on(UiEventKind.PointerDown, function(e) e.stopPropagation());
					metaItems.push(new Keyed("stack-btn", stopBubble.modify(btn)));
				}

				metaItems.push(new Keyed("sp", new Spacer()));

				var metaStyle = new LayoutStyle();
				metaStyle.width = LayoutAxis.stretch();
				metaStyle.clipHorizontal = true;
				metaStyle.childGap = 5.0;
				metaStyle.childAlignY = LayoutAlignmentY.Center;

				var statText = commit.filesChanged > 0
					? commit.filesChanged + "f +" + commit.insertions + " -" + commit.deletions
					: "";
				var ageText = formatRelativeAge(commit.timestamp);
				var tailText = statText.length > 0 ? statText + " · " + ageText : ageText;

				var subjectRowStyle = new LayoutStyle();
				subjectRowStyle.width = LayoutAxis.stretch();
				subjectRowStyle.clipHorizontal = true;
				subjectRowStyle.childGap = 8.0;
				subjectRowStyle.childAlignY = LayoutAlignmentY.Center;

				var subjectText = commit.subject.length > 0 ? commit.subject : "(no commit message)";
				var subjectColor = commit.isPublic ? tokens.textSecondary : tokens.textPrimary;
				var subjectRow = new Row([
					new Keyed("title", new MiddleEllipsisText(subjectText, false,
						new TextStyleOverride(fontSize: Length.rem(13.0 / 16.0), wrap: TextWrap.None, color: subjectColor))),
					new Keyed("tail", new Text(tailText, null, tokens.textSecondary,
						new TextStyleOverride(FontFamily.Monospace, Length.rem(11.0 / 16.0), wrap: TextWrap.None)))
				], subjectRowStyle);

				var contentStyle = new LayoutStyle();
				contentStyle.width = LayoutAxis.grow();
				contentStyle.clipHorizontal = true;
				contentStyle.padding = new Insets(5.0, 10.0, 5.0, 2.0);
				contentStyle.childGap = 3.0;

				var rowStyle = new LayoutStyle();
				rowStyle.width = LayoutAxis.stretch();
				rowStyle.height = LayoutAxis.fixed(SmartLogGraphPainter.FULL_ROW_HEIGHT);
				rowStyle.clipHorizontal = true;
				rowStyle.childAlignY = LayoutAlignmentY.Center;
				if (isSelected) rowStyle.background = SmartLogGraphPainter.tint(tokens.accent, 0.16);
				else if (isRangeAnchor) rowStyle.background = SmartLogGraphPainter.tint(tokens.accent, 0.09);
				else if (commit.isHead) rowStyle.background = SmartLogGraphPainter.tint(tokens.accent, 0.05);
				rowStyle.radius = CornerRadii.all(5.0);

				var commitRow = new Row([
					new Keyed("g", new SmartLogGraphGutter(row, maxColumns, false, isSelected)),
					new Keyed("body", new Column([
						new Keyed("meta", new Row(metaItems, metaStyle)),
						new Keyed("subj", subjectRow)
					], contentStyle))
				], rowStyle);

				var mod = new RootModifier();
				mod.on(UiEventKind.PointerDown, function(e) {
					if (e.button == 0) {
						var shift = e.modifiers.contains(UiModifier.Shift);
						callbacks.selectCommit(commit, shift);
					} else if (e.button == 1) {
						callbacks.commitContextMenu(commit, e);
					}
				});
				return mod.modify(commitRow);
		}
	}

	static function estimateRepoPillWidth(info:SmartLogRepoInfo):Float {
		var prefixLen = info.isSubmodule ? 6 : info.isWorktree ? 5 : 0;
		var est = 28.0 + (prefixLen + info.displayName.length) * 7.8;
		if (info.branchLabel.length > 0) est += info.branchLabel.length * 7.0 + 24.0;
		if (info.draftCount > 0) est += 38.0;
		if (info.dirtyCount > 0) est += 38.0;
		if (info.driftedSubmodule) est += 64.0;
		if (info.activeSessions.length > 0) {
			var label = info.activeSessions.length == 1 ? info.activeSessions[0] : info.activeSessions.length + " agents";
			est += label.length * 7.0 + 24.0;
		}
		return est;
	}

	static function truncateLabel(text:String, maxChars:Int):String
		return text.length <= maxChars ? text : text.substr(0, maxChars - 1) + "…";

	public static function formatRelativeAge(timestamp:Int):String {
		if (timestamp <= 0) return "";
		var delta = Std.int(Sys.time()) - timestamp;
		if (delta < 60) return "just now";
		if (delta < 3600) return Std.int(delta / 60) + "m";
		if (delta < 86400) return Std.int(delta / 3600) + "h";
		if (delta < 86400 * 30) return Std.int(delta / 86400) + "d";
		if (delta < 86400 * 365) return Std.int(delta / (86400 * 30)) + "mo";
		return Std.int(delta / (86400 * 365)) + "y";
	}
}
