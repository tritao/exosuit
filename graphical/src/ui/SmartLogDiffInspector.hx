package ui;

import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.layout.Spacer;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.Text;
import scm.smartlog.SmartLogModels;

/** Bundled read-only diff state passed from SmartLogController to SmartLogView & SmartLogDiffInspector. */
typedef SmartLogDiffState = {
	var selectedCommit:Null<SmartLogCommit>;
	var selectedStack:Null<SmartLogStackInfo>;
	var activeScope:SmartLogDiffScope;
	var diffResult:Null<SmartLogDiffResult>;
	var loading:Bool;
	var errorMessage:Null<String>;
	var focusedFilePath:Null<String>;
}

/**
	Right-hand diff inspector for SmartLog.
	Supports viewing a single commit, cumulative stack (`base..commit`), full stack (`base..tip`),
	arbitrary commit range (`older..newer`), or working copy — either all files at once or focused on one file.
**/
class SmartLogDiffInspector implements View {
	static inline final MAX_LINES_PER_FILE = 400;

	final state:SmartLogDiffState;
	final onSelectScope:SmartLogDiffScope->Void;
	final onFocusFile:Null<String>->Void;
	final onOpenFile:Null<String->Void>;

	public function new(state:SmartLogDiffState, onSelectScope:SmartLogDiffScope->Void,
			onFocusFile:Null<String>->Void, ?onOpenFile:String->Void) {
		this.state = state;
		this.onSelectScope = onSelectScope;
		this.onFocusFile = onFocusFile;
		this.onOpenFile = onOpenFile;
	}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var copiedState = context.state(context.id("sl-diff-copied"), false);
		var copyTimer = context.resourceState(context.id("sl-diff-copy-timer"),
			function() return new OneShotUiTimer(), function(t) t.cancel()).value;

		var sections:Array<KeyedView> = [];

		sections.push(new KeyedView("scope-bar", buildScopeBar(context, copiedState.value == true, function() {
			if (state.diffResult != null && state.diffResult.rawPatch.length > 0) {
				context.clipboard.writeText(state.diffResult.rawPatch);
				copiedState.update(true);
				copyTimer.schedule(context.animations, 1.8, function() copiedState.update(false));
			}
		})));

		sections.push(new KeyedView("summary-header", buildSummaryHeader(context)));

		if (state.loading && state.diffResult == null) {
			sections.push(new KeyedView("loading", SmartLogGraphPainter.paddedMessage("Loading diff…", tokens.textSecondary)));
		} else if (state.errorMessage != null) {
			sections.push(new KeyedView("error", SmartLogGraphPainter.paddedMessage(state.errorMessage, tokens.danger)));
		} else if (state.diffResult == null) {
			sections.push(new KeyedView("empty", SmartLogGraphPainter.paddedMessage(
				"Select a commit or the Working Copy row in the SmartLog graph to inspect changes.", tokens.textSecondary)));
		} else {
			var diff = state.diffResult;
			if (diff.files.length > 0) {
				sections.push(new KeyedView("file-bar", buildFileFilterBar(context, diff.files)));
			}
			var scrollCtrl = context.resourceState(context.id("sl-diff-scroll-ctrl"),
				function() return new ScrollController(), function(_) {}).value;
			var bodyRows:Array<KeyedView> = [];

			// Put multi-line commit body inside the scrollable diff area as a collapsible card so files stay on screen!
			var commitForBody = state.selectedCommit;
			switch state.activeScope {
				case SingleCommit(h) if (commitForBody != null && commitForBody.hash == h && commitForBody.body.length > 0):
					bodyRows.push(new KeyedView("commit-body", buildCommitBodyCard(context, commitForBody.hash, commitForBody.body)));
				case _:
			}

			if (diff.truncated) {
				bodyRows.push(new KeyedView("truncated", SmartLogGraphPainter.paddedMessage(
					"Diff exceeded preview limits and was truncated. Inspect individual commits or open files directly.", tokens.warning)));
			}
			if (diff.files.length == 0 && !diff.truncated) {
				bodyRows.push(new KeyedView("no-changes", SmartLogGraphPainter.paddedMessage(
					"No file changes in this diff scope.", tokens.textSecondary)));
			} else {
				for (i in 0...diff.files.length) {
					var file = diff.files[i];
					if (state.focusedFilePath != null && file.path != state.focusedFilePath) continue;
					bodyRows.push(new KeyedView("file:" + i + ":" + file.path, buildFileCard(context, file, i)));
				}
			}
			var colStyle = new LayoutStyle();
			colStyle.width = LayoutAxis.stretch();
			colStyle.clipHorizontal = true;
			colStyle.childGap = 8.0;
			colStyle.padding = new Insets(10.0, 12.0, 14.0, 12.0);
			var scrollStyle = new LayoutStyle();
			scrollStyle.width = LayoutAxis.stretch();
			scrollStyle.height = LayoutAxis.grow();
			scrollStyle.clipHorizontal = true;
			sections.push(new KeyedView("diff-scroll", new ScrollView("sl-diff-body-scroll",
				new Column("sl-diff-body-col", bodyRows, colStyle), scrollStyle, ScrollAxis.Vertical, scrollCtrl, fillViewport: true)));
		}

		var rootStyle = new LayoutStyle();
		rootStyle.width = LayoutAxis.stretch();
		rootStyle.height = LayoutAxis.grow();
		rootStyle.clipHorizontal = true;
		rootStyle.childGap = 0.0;
		return new Column("sl-diff-inspector", sections, rootStyle).build(context);
	}

	function buildCommitBodyCard(context:BuildContext, hash:String, bodyText:String):View {
		var tokens = context.theme.tokens;
		var lineCount = bodyText.split("\n").length;
		var expanded = context.state(context.id("sl-cbody-exp:" + hash), lineCount <= 3);
		var isOpen = expanded.value == true;

		var toggleStyle = new LayoutStyle();
		toggleStyle.width = LayoutAxis.stretch();
		toggleStyle.height = LayoutAxis.fixed(24.0);
		toggleStyle.padding = new Insets(2.0, 6.0, 2.0, 6.0);
		var label = (isOpen ? "▾ " : "▸ ") + "Commit description (" + lineCount + (lineCount == 1 ? " line)" : " lines)");
		var items:Array<KeyedView> = [
			new KeyedView("toggle", new Button(label, style: toggleStyle, onClick: function() expanded.update(!isOpen),
				key: "sl-cbody-btn:" + hash, variant: ButtonVariant.Navigation))
		];
		if (isOpen) {
			var txtStyle = new LayoutStyle();
			txtStyle.width = LayoutAxis.stretch();
			txtStyle.padding = new Insets(4.0, 8.0, 8.0, 8.0);
			items.push(new KeyedView("body", new Text(bodyText, txtStyle, tokens.textSecondary,
				new TextStyleOverride(null, 12.0, null, TextWrap.WordCharacter))));
		}
		var cardStyle = new LayoutStyle();
		cardStyle.width = LayoutAxis.stretch();
		cardStyle.clipHorizontal = true;
		cardStyle.background = tokens.surfaceSunken;
		cardStyle.radiusTopLeft = cardStyle.radiusTopRight = cardStyle.radiusBottomLeft = cardStyle.radiusBottomRight = 5.0;
		return new Column("sl-cbody-card:" + hash, items, cardStyle);
	}

	function buildScopeBar(context:BuildContext, isCopied:Bool, onCopy:Void->Void):View {
		var tokens = context.theme.tokens;
		var buttons:Array<KeyedView> = [];

		var isSingle = false, isStackTo = false, isFullStack = false, isWc = false, rangeLabel:Null<String> = null;
		switch state.activeScope {
			case SingleCommit(_): isSingle = true;
			case StackToCommit(_, _): isStackTo = true;
			case FullStack(_, _): isFullStack = true;
			case WorkingCopy: isWc = true;
			case CommitRange(f, t): rangeLabel = "Range " + f.substr(0, 7) + " → " + t.substr(0, 7);
		}

		var commit = state.selectedCommit;
		var stack = state.selectedStack;
		if (commit != null) {
			buttons.push(new KeyedView("scope-single", SmartLogGraphPainter.scopeButton("Commit " + commit.shortHash,
				isSingle, "sl-scope-single", function() onSelectScope(SmartLogDiffScope.SingleCommit(commit.hash)))));
			if (stack != null && stack.baseHash != null && !commit.isPublic) {
				var base = stack.baseHash;
				var tip = stack.tipHash;
				if (commit.hash != tip) {
					buttons.push(new KeyedView("scope-cumul", SmartLogGraphPainter.scopeButton("Base → Here",
						isStackTo, "sl-scope-cumul", function() onSelectScope(SmartLogDiffScope.StackToCommit(base, commit.hash)))));
				}
				var stackLabel = stack.size > 1 ? "Entire Stack (" + stack.size + ")" : "Entire Stack";
				buttons.push(new KeyedView("scope-stack", SmartLogGraphPainter.scopeButton(stackLabel,
					isFullStack, "sl-scope-stack", function() onSelectScope(SmartLogDiffScope.FullStack(base, tip)))));
			}
		}
		if (rangeLabel != null) {
			buttons.push(new KeyedView("scope-range", SmartLogGraphPainter.scopeButton(rangeLabel, true, "sl-scope-range", function() {})));
		}
		buttons.push(new KeyedView("scope-wc", SmartLogGraphPainter.scopeButton("Working Copy",
			isWc, "sl-scope-wc", function() onSelectScope(SmartLogDiffScope.WorkingCopy))));

		buttons.push(new KeyedView("spacer", new Spacer("sl-scope-spacer")));

		if (state.diffResult != null && state.diffResult.rawPatch.length > 0) {
			var copyStyle = new LayoutStyle();
			copyStyle.height = LayoutAxis.fixed(26.0);
			copyStyle.padding = new Insets(4.0, 10.0, 4.0, 10.0);
			buttons.push(new KeyedView("copy", new Button(isCopied ? "Copied" : "Copy Patch", style: copyStyle, onClick: onCopy,
				key: "sl-copy-patch", enabled: true, variant: ButtonVariant.Secondary,
				leadingIcon: isCopied ? IconName.Check : IconName.Copy, iconSize: 14.0)));
		}

		var barStyle = new LayoutStyle();
		barStyle.width = LayoutAxis.stretch();
		barStyle.height = LayoutAxis.fixed(44.0);
		barStyle.clipHorizontal = true;
		barStyle.padding = new Insets(8.0, 12.0, 8.0, 12.0);
		barStyle.childGap = 6.0;
		barStyle.childAlignY = LayoutAlignmentY.Center;
		barStyle.background = tokens.surfaceSunken;
		return new Row("sl-scope-bar", buttons, barStyle);
	}

	function buildSummaryHeader(context:BuildContext):View {
		var tokens = context.theme.tokens;
		var rows:Array<KeyedView> = [];

		var titleText = state.diffResult != null ? state.diffResult.title
			: (state.selectedCommit != null ? state.selectedCommit.subject : "Diff Inspector");
		var subText = state.diffResult != null ? state.diffResult.subtitle : "";

		var titleStyle = new LayoutStyle();
		titleStyle.width = LayoutAxis.grow();
		var titleRowItems:Array<KeyedView> = [
			new KeyedView("title", new Text(titleText, titleStyle, tokens.textPrimary, new TextStyleOverride(null, 14.5, null, TextWrap.WordCharacter)))
		];
		if (state.diffResult != null) {
			var diff = state.diffResult;
			var statsText = diff.files.length + (diff.files.length == 1 ? " file" : " files");
			titleRowItems.push(new KeyedView("fcount", new Text(statsText, null, tokens.textSecondary, TextStyleOverride.text(12.0))));
			titleRowItems.push(new KeyedView("adds", new Text("+" + diff.totalAdditions, null, tokens.success, TextStyleOverride.text(12.0, null, null, FontFamily.Monospace))));
			titleRowItems.push(new KeyedView("dels", new Text("-" + diff.totalDeletions, null, tokens.danger, TextStyleOverride.text(12.0, null, null, FontFamily.Monospace))));
		}
		var titleRowStyle = new LayoutStyle();
		titleRowStyle.width = LayoutAxis.stretch();
		titleRowStyle.clipHorizontal = true;
		titleRowStyle.childGap = 8.0;
		titleRowStyle.childAlignY = LayoutAlignmentY.Center;
		rows.push(new KeyedView("top", new Row("sl-sum-top", titleRowItems, titleRowStyle)));

		if (subText.length > 0) {
			rows.push(new KeyedView("sub", new Text(subText, null, tokens.textSecondary,
				new TextStyleOverride(null, 11.5, null, TextWrap.WordCharacter))));
		}

		var style = new LayoutStyle();
		style.width = LayoutAxis.stretch();
		style.clipHorizontal = true;
		style.padding = new Insets(8.0, 12.0, 6.0, 12.0);
		style.childGap = 4.0;
		return new Column("sl-sum-header", rows, style);
	}

	function buildFileFilterBar(context:BuildContext, files:Array<SmartLogFileDiff>):View {
		var tokens = context.theme.tokens;
		var items:Array<KeyedView> = [];
		var allActive = state.focusedFilePath == null;
		items.push(new KeyedView("all", SmartLogGraphPainter.scopeButton("All Files (" + files.length + ")",
			allActive, "sl-file-all", function() onFocusFile(null))));
		var maxPills = Std.int(Math.min(files.length, 24));
		for (i in 0...maxPills) {
			var f = files[i];
			var fPath = f.path;
			var isFocused = state.focusedFilePath == fPath;
			var shortName = SmartLogWorkspaceIndex.baseName(fPath);
			var label = f.shortCode() + " " + shortName + " (+" + f.additions + " -" + f.deletions + ")";
			items.push(new KeyedView("f-" + i, SmartLogGraphPainter.scopeButton(label, isFocused, "sl-file-pill-" + i, function() {
				onFocusFile(isFocused ? null : fPath);
			})));
		}
		if (files.length > maxPills) {
			items.push(new KeyedView("more", new Text("+" + (files.length - maxPills) + " more", null, tokens.textSecondary, TextStyleOverride.text(11.5))));
		}
		var totalPillEst = 110.0;
		for (i in 0...maxPills) {
			var f = files[i];
			var shortName = SmartLogWorkspaceIndex.baseName(f.path);
			totalPillEst += shortName.length * 7.5 + 88.0;
		}
		var rowStyle = new LayoutStyle();
		rowStyle.childGap = 5.0;
		rowStyle.padding = new Insets(4.0, 12.0, 6.0, 12.0);
		rowStyle.childAlignY = LayoutAlignmentY.Center;
		var scrollStyle = new LayoutStyle();
		scrollStyle.width = LayoutAxis.stretch();
		scrollStyle.height = LayoutAxis.fixed(36.0);
		scrollStyle.clipHorizontal = true;
		var estW = totalPillEst;
		return new ScrollView("sl-file-pills-scroll", new Row("sl-file-pills", items, rowStyle), scrollStyle,
			ScrollAxis.Horizontal, fillViewport: false,
			contentExtentProvider: function(vw, vh) return {width: Math.max(vw, estW), height: vh});
	}

	function buildFileCard(context:BuildContext, file:SmartLogFileDiff, index:Int):View {
		var tokens = context.theme.tokens;
		var collapsed = context.state(context.id("sl-file-collapsed:" + file.path + ":" + index), false);
		var isCollapsed = collapsed.value == true;

		var statusColor = switch file.status {
			case Added, Untracked: tokens.success;
			case Deleted: tokens.danger;
			case Renamed, Copied: tokens.accent;
			case Modified: tokens.warning;
		};
		var statusLabel = file.isSubmodule ? "SUBMODULE" : switch file.status {
			case Added: "ADDED";
			case Deleted: "DELETED";
			case Renamed: "RENAMED";
			case Copied: "COPIED";
			case Untracked: "UNTRACKED";
			case Modified: "MODIFIED";
		};

		var displayPath = file.oldPath != null && file.oldPath != file.path ? file.oldPath + " → " + file.path : file.path;
		var toggleStyle = new LayoutStyle();
		toggleStyle.width = LayoutAxis.grow();
		toggleStyle.height = LayoutAxis.fixed(28.0);
		toggleStyle.padding = new Insets(4.0, 6.0, 4.0, 6.0);
		var toggle = new Button((isCollapsed ? "▸ " : "▾ ") + displayPath, toggleStyle, function() {
			collapsed.update(!isCollapsed);
		}, "sl-file-toggle:" + index, true, ButtonVariant.Navigation, null, null, null, null, null, null, null, true);

		var headerItems:Array<KeyedView> = [
			new KeyedView("badge", SmartLogGraphPainter.pill(statusLabel, statusColor, 0.16, 10.5)),
			new KeyedView("toggle", toggle),
			new KeyedView("adds", new Text("+" + file.additions, null, tokens.success, TextStyleOverride.text(11.5, null, null, FontFamily.Monospace))),
			new KeyedView("dels", new Text("-" + file.deletions, null, tokens.danger, TextStyleOverride.text(11.5, null, null, FontFamily.Monospace)))
		];
		if (onOpenFile != null && file.status != SmartLogFileStatus.Deleted) {
			var pathToOpen = file.path;
			var openCb = onOpenFile;
			var openStyle = new LayoutStyle();
			openStyle.height = LayoutAxis.fixed(24.0);
			openStyle.padding = new Insets(2.0, 8.0, 2.0, 8.0);
			headerItems.push(new KeyedView("open", new Button("Open", openStyle, function() openCb(pathToOpen),
				"sl-open-file:" + index, true, ButtonVariant.Secondary)));
		}

		var headerStyle = new LayoutStyle();
		headerStyle.width = LayoutAxis.grow();
		headerStyle.padding = new Insets(5.0, 8.0, 5.0, 8.0);
		headerStyle.childGap = 6.0;
		headerStyle.childAlignY = LayoutAlignmentY.Center;

		var cardRows:Array<KeyedView> = [
			new KeyedView("header", new Row("sl-file-header:" + index, headerItems, headerStyle))
		];

		if (!isCollapsed) {
			if (file.binary) {
				cardRows.push(new KeyedView("bin", SmartLogGraphPainter.paddedMessage(
					file.status == SmartLogFileStatus.Untracked ? "Binary or large untracked file (>64 KiB)" : "Binary file changed",
					tokens.textSecondary)));
			} else if (file.lines.length == 0) {
				cardRows.push(new KeyedView("empty-hunks", SmartLogGraphPainter.paddedMessage(
					file.isSubmodule ? "Submodule pointer updated." : "File mode or metadata changed.", tokens.textSecondary)));
			} else {
				var diffLines = file.lines;
				var longest = 0;
				var limit = Std.int(Math.min(diffLines.length, MAX_LINES_PER_FILE));
				for (li in 0...limit) if (diffLines[li].text.length > longest) longest = diffLines[li].text.length;
				var contentWidth = Math.max(360.0, longest * 7.8 + 100.0);
				var lineRows:Array<KeyedView> = [];

				for (li in 0...limit) {
					var line = diffLines[li];
					var isHunk = false;
					var accentColor = tokens.textSecondary;
					var bgTint = tokens.surface;
					switch line.kind {
						case SmartLogDiffLineKind.Hunk:
							isHunk = true;
							accentColor = tokens.accent;
							bgTint = SmartLogGraphPainter.tint(tokens.accent, 0.10);
						case SmartLogDiffLineKind.Added:
							accentColor = tokens.success;
							bgTint = SmartLogGraphPainter.tint(tokens.success, 0.13);
						case SmartLogDiffLineKind.Removed:
							accentColor = tokens.danger;
							bgTint = SmartLogGraphPainter.tint(tokens.danger, 0.13);
						case SmartLogDiffLineKind.Context, SmartLogDiffLineKind.Meta:
					}

					var lineStyle = new LayoutStyle();
					lineStyle.width = LayoutAxis.grow(contentWidth);
					lineStyle.height = LayoutAxis.fixed(20.0);
					lineStyle.background = bgTint;
					lineStyle.childAlignY = LayoutAlignmentY.Center;

					var numStyle = new LayoutStyle();
					numStyle.width = LayoutAxis.fixed(82.0);
					numStyle.padding = new Insets(1.0, 6.0, 1.0, 6.0);

					var textStyle = new LayoutStyle();
					textStyle.width = LayoutAxis.grow();
					textStyle.padding = new Insets(1.0, 6.0, 1.0, 4.0);

					var oldNum = padLeft(line.oldLine < 0 ? "" : Std.string(line.oldLine), 4);
					var newNum = padLeft(line.newLine < 0 ? "" : Std.string(line.newLine), 4);
					lineRows.push(new KeyedView("l-" + li, new Row("sl-dr:" + index + ":" + li, [
						new KeyedView("nums", new Text(oldNum + " " + newNum, numStyle, accentColor,
							new TextStyleOverride(FontFamily.Monospace, 11.0, null, TextWrap.None))),
						new KeyedView("txt", new Text(line.text, textStyle, isHunk ? tokens.accent : tokens.textPrimary,
							new TextStyleOverride(FontFamily.Monospace, 12.5, null, TextWrap.None)))
					], lineStyle)));
				}
				if (diffLines.length > limit) {
					lineRows.push(new KeyedView("cap", SmartLogGraphPainter.paddedMessage(
						"Showing first " + limit + " of " + diffLines.length + " lines (use Copy Patch or Open for full file).",
						tokens.textSecondary, 6.0, 10.0)));
				}
				// Horizontal-only scroll per file card with explicit extent provider so wide lines never inflate the pane width.
				var totalLinesHeight = limit * 20.0 + (diffLines.length > limit ? 32.0 : 2.0);
				var bodyStyle = new LayoutStyle();
				bodyStyle.width = LayoutAxis.fit(contentWidth);
				bodyStyle.childGap = 0.0;
				var svStyle = new LayoutStyle();
				svStyle.width = LayoutAxis.stretch();
				svStyle.height = LayoutAxis.fixed(totalLinesHeight);
				svStyle.clipHorizontal = true;
				var cW = contentWidth;
				var cH = totalLinesHeight;
				cardRows.push(new KeyedView("lines", new ScrollView("sl-file-sv:" + index,
					new Column("sl-file-lines:" + index, lineRows, bodyStyle), svStyle, ScrollAxis.Horizontal, fillViewport: true,
					contentExtentProvider: function(vw, _) return {width: Math.max(vw, cW), height: cH})));
			}
		}

		var innerStyle = new LayoutStyle();
		innerStyle.width = LayoutAxis.stretch();
		innerStyle.clipHorizontal = true;
		innerStyle.background = tokens.surfaceSunken;
		innerStyle.radiusTopLeft = innerStyle.radiusTopRight = innerStyle.radiusBottomLeft = innerStyle.radiusBottomRight = 5.0;

		var frameStyle = new LayoutStyle();
		frameStyle.width = LayoutAxis.stretch();
		frameStyle.clipHorizontal = true;
		frameStyle.padding = new Insets(1.0, 1.0, 1.0, 1.0);
		frameStyle.background = WorkbenchBoundary.color(context);
		frameStyle.radiusTopLeft = frameStyle.radiusTopRight = frameStyle.radiusBottomLeft = frameStyle.radiusBottomRight = 6.0;

		return new Column("sl-file-frame:" + index, [
			new KeyedView("inner", new Column("sl-file-inner:" + index, cardRows, innerStyle))
		], frameStyle);
	}

	static function padLeft(value:String, width:Int):String {
		var out = value;
		while (out.length < width) out = " " + out;
		return out;
	}
}
