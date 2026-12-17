package ui;

import haxeon.ui.Insets;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.View;
import haxeon.ui.theme.Theme;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.collections.TreeView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import scm.ScmGroup;
import scm.ScmRepository;
import scm.ScmResource;
import scm.ScmSource;

/** Read-only repository and change-list surface; actions are supplied by ExosuitApp. */
class SourceControlPanel implements View {
	final source:ScmSource;
	final theme:Theme;
	final changed:Void->Void;
	final openResource:(ScmRepository, ScmGroup, ScmResource)->Void;
	final openFile:Null<(ScmRepository, ScmGroup, ScmResource)->Void>;
	final contextMenu:(ScmRepository, ScmGroup, ScmResource, UiEvent)->Void;
	final repositoryContextMenu:(ScmRepository, Null<ScmGroup>, UiEvent)->Void;
	final retryAction:Void->Void;
	final trustAction:ScmRepository->Void;
	final commitRepository:Void->Null<ScmRepository>;
	final commitDraft:ScmRepository->String;
	final changeCommitDraft:(ScmRepository, String)->Void;
	final commitAction:(ScmRepository, Bool, Bool)->Void;
	final canCommit:ScmRepository->Bool;
	final commitMenu:(ScmRepository, UiEvent)->Void;
	final canFocusCommit:Null<Void->Bool>;
	final openSmartLog:Null<Void->Void>;
	final miniSmartLog:Null<Void->Null<View>>;
	final model:ScmTreeModel;
	var disposed:Bool = false;
	var commitFocusRequested:Bool = false;

	/** Focus the existing draft editor; choosing this workflow never submits a commit. */
	public function focusCommitMessage():Void {
		if (canFocusCommit != null && !canFocusCommit()) return;
		commitFocusRequested = true;
		changed();
	}

	public function new(source:ScmSource, theme:Theme, changed:Void->Void,
		openResource:(ScmRepository, ScmGroup, ScmResource)->Void,
		contextMenu:(ScmRepository, ScmGroup, ScmResource, UiEvent)->Void,
		?retryAction:Void->Void, ?trustAction:ScmRepository->Void,
		?openFile:(ScmRepository, ScmGroup, ScmResource)->Void,
		?repositoryContextMenu:(ScmRepository, Null<ScmGroup>, UiEvent)->Void,
		?commitRepository:Void->Null<ScmRepository>, ?commitDraft:ScmRepository->String,
		?changeCommitDraft:(ScmRepository, String)->Void, ?commitAction:(ScmRepository, Bool, Bool)->Void,
		?canCommit:ScmRepository->Bool,
		?mutationAction:(ScmRepository, Null<ScmGroup>, Null<ScmResource>)->Void,
		?commitMenu:(ScmRepository, UiEvent)->Void,
		?canFocusCommit:Void->Bool,
		?openSmartLog:Void->Void,
		?miniSmartLog:Void->Null<View>) {
		if (source == null || theme == null || changed == null || openResource == null) throw "Invalid source-control panel";
		this.source = source;
		this.theme = theme;
		this.changed = changed;
		this.openResource = openResource;
		this.openFile = openFile;
		this.contextMenu = contextMenu;
		this.repositoryContextMenu = repositoryContextMenu;
		this.commitRepository = commitRepository;
		this.commitDraft = commitDraft;
		this.changeCommitDraft = changeCommitDraft;
		this.commitAction = commitAction;
		this.canCommit = canCommit;
		this.commitMenu = commitMenu;
		this.canFocusCommit = canFocusCommit;
		this.openSmartLog = openSmartLog;
		this.miniSmartLog = miniSmartLog;
		this.retryAction = retryAction == null ? function() {} : retryAction;
		this.trustAction = trustAction == null ? function(_) {} : trustAction;
		model = new ScmTreeModel(source, theme, changed, mutationAction, this.trustAction);
	}

	/** Whether this panel shows `value` itself: a replacement source can carry the same identity. */
	public function shows(value:ScmSource):Bool return source == value;

	public function dispose():Void {
		if (disposed) return;
		disposed = true;
		model.dispose();
	}

	public function refresh():Void model.refresh();

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var rows:Array<KeyedView> = [];
		var headerStyle = new LayoutStyle();
		headerStyle.width = LayoutAxis.grow();
		headerStyle.height = LayoutAxis.fixed(40.0);
		headerStyle.padding = new Insets(4.0, 10.0, 4.0, 10.0);
		headerStyle.childAlignY = LayoutAlignmentY.Center;
		headerStyle.childGap = 8.0;
		var title = new Text("Source Control", null, tokens.textPrimary, TextStyleOverride.text(15.0));
		var refresh = new Button("Refresh", null, function() { model.refresh(); }, "scm-refresh", null, ButtonVariant.Secondary);
		var headerItems:Array<KeyedView> = [
			new KeyedView("title", title),
			new KeyedView("spacer", new haxeon.ui.widgets.layout.Spacer("scm-header-spacer"))
		];
		if (openSmartLog != null && !source.isRemote()) {
			var openCb = openSmartLog;
			headerItems.push(new KeyedView("smartlog", new Button("SmartLog", null, openCb, "scm-open-smartlog", null, ButtonVariant.Secondary)));
		}
		headerItems.push(new KeyedView("refresh", refresh));
		rows.push(new KeyedView("header", new Row("scm-header", headerItems, headerStyle)));

		if (miniSmartLog != null) {
			var mini = miniSmartLog();
			if (mini != null) rows.push(new KeyedView("mini-smartlog", mini));
		}

		if (!source.connected()) rows.push(message("connection", "Source control is disconnected", tokens.textSecondary));
		if (model.isLoading && model.repositoriesSnapshot().length == 0)
			rows.push(message("loading", "Loading repositories…", tokens.textSecondary));
		if (model.rootError != null) {
			rows.push(message("error", model.rootError, tokens.danger));
			var retry = new Button("Retry", null, function() { model.refresh(); retryAction(); }, "scm-retry", null, ButtonVariant.Secondary);
			rows.push(new KeyedView("retry", retry));
		} else if (!model.isLoading && model.repositoriesSnapshot().length == 0) {
			rows.push(message("empty", "No Git repository found in this folder", tokens.textSecondary));
		}

		if (Lambda.exists(model.repositoriesSnapshot(), function(repository) return !repository.trusted))
			rows.push(message("trust-summary", source.isRemote()
				? "Trust restricted repositories on the machine running Git."
				: "Trust repositories to enable Git changes.", tokens.textSecondary));

		for (repository in model.repositoriesSnapshot()) {
			var failure = model.error(repository.id);
			if (failure != null) {
				rows.push(message("error:" + repository.id, failure.message, tokens.danger));
				var repoId = repository.id;
				var retryRepository = new Button("Retry", null, function() source.refreshNow(repoId), "scm-retry:" + repoId, null,
					ButtonVariant.Secondary);
				rows.push(new KeyedView("retry:" + repository.id, retryRepository));
			}

			var snapshot = model.snapshot(repository.id);
			if (snapshot != null && snapshot.truncated)
				rows.push(message("truncated:" + repository.id, "Untracked file list is truncated at the configured limit", tokens.warning));
		}

		var treeStyle = new LayoutStyle();
		treeStyle.width = LayoutAxis.grow();
		treeStyle.height = LayoutAxis.grow();
		treeStyle.clipHorizontal = true;
		var scroll = context.resourceState(context.id("scm-scroll:" + source.identity()), function() return new ScrollController(), function(_) {}).value;
		// TreeView's settings are final: given to its constructor by name.
		var tree = new TreeView("scm-tree:" + source.identity(), model, treeStyle, scroll, 560.0,
			// Expanding or collapsing writes nothing the tree's build reads as tracked state: rebuild to show it.
			onExpandedChanged: function(_, _) changed(),
			onActivate: function(key, event) {
				var repository = model.repositoryForKey(key), group = model.groupForKey(key), resource = model.resourceForKey(key);
				if (repository == null || group == null || resource == null) return false;
				if (event.modifiers.contains(haxeon.ui.core.UiEvent.UiModifier.Alt) && openFile != null)
					openFile(repository, group, resource);
				else openResource(repository, group, resource);
				return true;
			},
			expandOnSingleClick: true,
			onItemContextMenu: function(key, event) {
				var repository = model.repositoryForKey(key), group = model.groupForKey(key), resource = model.resourceForKey(key);
				if (repository == null) return;
				if (group != null && resource == null && repositoryContextMenu != null) repositoryContextMenu(repository, group, event);
				else if (group == null && resource == null && repositoryContextMenu != null) repositoryContextMenu(repository, null, event);
				else if (group != null && resource != null && contextMenu != null) contextMenu(repository, group, resource, event);
			},
			indentWidth: 10.0, verticalGuidesOnly: true, guidesOnInteraction: true, compactLeafIndent: true);
		rows.push(new KeyedView("tree", tree));
		var commitRepo = commitRepository == null ? null : commitRepository();
		if (commitRepo != null && source.canWrite(commitRepo.id) && commitDraft != null && changeCommitDraft != null && commitAction != null) {
			var message = commitDraft(commitRepo), commitStyle = new LayoutStyle();
			commitStyle.width = LayoutAxis.grow();
			commitStyle.height = LayoutAxis.fixed(92.0);
			commitStyle.padding = new Insets(6.0, 8.0, 6.0, 8.0);
			var editor = new TextField("scm-commit-message:" + commitRepo.id, message,
				function(value) changeCommitDraft(commitRepo, value), commitStyle, "Commit message", multiline:true,
				placeholder:"Commit message");
			var subject = message.split("\n")[0];
			var subjectLabel = new Text("Subject: " + subject.length + "/72", null,
				subject.length > 72 ? tokens.warning : tokens.textSecondary, TextStyleOverride.text(11.0));
			var canSubmit = canCommit == null || canCommit(commitRepo);
			var commit = new Button("Commit Staged", null, function() commitAction(commitRepo, false, false), "scm-commit-staged",
				canSubmit && StringTools.trim(message).length > 0, ButtonVariant.Primary);
			var actionViews = [new KeyedView("staged", commit)];
			if (commitMenu != null) {
				var more = new Button("More…", null, null, "scm-commit-more", null, null, null, null, null, null, null, null, null, null,
					null, null, function(event) commitMenu(commitRepo, event));
				actionViews.push(new KeyedView("more", more));
			}
			var commitActions = new Row("scm-commit-actions", actionViews);
			var commitColumnStyle = new LayoutStyle();
			commitColumnStyle.width = LayoutAxis.grow();
			commitColumnStyle.direction = haxeon.ui.LayoutStyle.LayoutDirection.TopToBottom;
			commitColumnStyle.childGap = 5.0;
			commitColumnStyle.padding = new Insets(8.0, 8.0, 8.0, 8.0);
			// A requested focus goes to the message field (its root, labelled "Commit message") once it is laid out.
			var editorView:View = editor;
			if (commitFocusRequested) {
				var focus = new haxeon.ui.core.RootModifier();
				var built:Null<ViewRoot> = null;
				focus.onRoot(function(root) built = root);
				focus.onResolved(function(_) {
					var root = built;
					var field = root == null ? null : ViewRoots.find(root, root.id);
					// A field built this frame (the panel just opened) refuses requestFocus until the frame is published;
					// the request after layout is applied by the publish either way.
					if (commitFocusRequested && field != null && field.focusable && field.enabled) {
						commitFocusRequested = false;
						context.requestFocusAfterLayout(field.id);
					}
				});
				editorView = focus.modify(editor);
			}
			rows.push(new KeyedView("commit", new Column("scm-commit", [new KeyedView("editor", editorView),
				new KeyedView("subject", subjectLabel), new KeyedView("actions", commitActions)], commitColumnStyle)));
		}
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.grow();
		style.direction = haxeon.ui.LayoutStyle.LayoutDirection.TopToBottom;
		style.childGap = 2.0;
		return new Column("source-control-panel", rows, style).build(context);
	}

	function message(key:String, value:String, color:haxeon.ui.Color):KeyedView {
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.padding = new Insets(6.0, 10.0, 6.0, 10.0);
		return new KeyedView(key, new Text(value, style, color, new TextStyleOverride(null, 13.0, null, TextWrap.WordCharacter)));
	}
}
