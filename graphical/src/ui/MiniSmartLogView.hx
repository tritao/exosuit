package ui;

import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraph;
import scm.smartlog.SmartLogGraphLayout.SmartLogGraphRow;
import scm.smartlog.SmartLogGraphLayout.SmartLogRowKind;
import scm.smartlog.SmartLogModels.SmartLogCommit;
import ui.SmartLogGraphPainter.SmartLogGraphGutter;

/**
	Compact bottom-to-top SmartLog widget embedded inside the Source Control sidebar panel.
	Windows around HEAD / Working Copy so the active commit is always visible, with one-click jump into the full SmartLog tab.
**/
class MiniSmartLogView implements View {
	static inline final MAX_VISIBLE_ROWS = 7;

	final repoName:String;
	final graph:Null<SmartLogGraph>;
	final loading:Bool;
	final errorMessage:Null<String>;
	final activeRepoCount:Int;
	final onOpenFull:Void->Void;
	final onOpenCommit:SmartLogCommit->Void;
	final onOpenWorkingCopy:Void->Void;

	public function new(repoName:String, graph:Null<SmartLogGraph>, loading:Bool, errorMessage:Null<String>,
			activeRepoCount:Int, onOpenFull:Void->Void, onOpenCommit:SmartLogCommit->Void, onOpenWorkingCopy:Void->Void) {
		this.repoName = repoName;
		this.graph = graph;
		this.loading = loading;
		this.errorMessage = errorMessage;
		this.activeRepoCount = activeRepoCount;
		this.onOpenFull = onOpenFull;
		this.onOpenCommit = onOpenCommit;
		this.onOpenWorkingCopy = onOpenWorkingCopy;
	}

	public function build(context:BuildContext):ViewRoot {
		var tokens = context.theme.tokens;
		var collapsed = context.state(context.id("mini-sl-collapsed"), false);
		var isCollapsed = collapsed.value == true;

		var rows:Array<KeyedView> = [];

		var toggleRowStyle = new LayoutStyle();
		toggleRowStyle.width = LayoutAxis.grow();
		toggleRowStyle.height = LayoutAxis.fixed(24.0);
		toggleRowStyle.clipHorizontal = true;
		toggleRowStyle.padding = new Insets(2.0, 4.0, 2.0, 4.0);
		toggleRowStyle.childGap = 4.0;
		toggleRowStyle.childAlignY = LayoutAlignmentY.Center;
		var toggleRow = new Row("mini-sl-toggle", [
			new KeyedView("chev", new Text(isCollapsed ? "▸" : "▾", null, tokens.textSecondary,
				new TextStyleOverride(null, 11.5, null, TextWrap.None))),
			new KeyedView("lbl", new MiddleEllipsisText("mini-sl-title", "SmartLog · " + repoName, false,
				new TextStyleOverride(null, 12.0, null, TextWrap.None, null, null, null, tokens.textPrimary)))
		], toggleRowStyle);
		var toggleMod = new RootModifier();
		toggleMod.on(UiEventKind.PointerDown, function(e) {
			if (e.button == 0) collapsed.update(!isCollapsed);
		});
		var toggle = toggleMod.modify(toggleRow);

		var openStyle = new LayoutStyle();
		openStyle.height = LayoutAxis.fixed(22.0);
		openStyle.padding = new Insets(1.0, 7.0, 1.0, 7.0);
		var openLabel = activeRepoCount > 1 ? "Open (" + activeRepoCount + " repos)" : "Open SmartLog";
		var openBtn = new Button(openLabel, openStyle, onOpenFull, "mini-sl-open", true, ButtonVariant.Secondary);

		var hdrStyle = new LayoutStyle();
		hdrStyle.width = LayoutAxis.stretch();
		hdrStyle.clipHorizontal = true;
		hdrStyle.padding = new Insets(4.0, 8.0, 4.0, 8.0);
		hdrStyle.childGap = 6.0;
		hdrStyle.childAlignY = LayoutAlignmentY.Center;
		hdrStyle.background = tokens.surfaceSunken;
		rows.push(new KeyedView("hdr", new Row("mini-sl-hdr", [
			new KeyedView("toggle", toggle),
			new KeyedView("open", openBtn)
		], hdrStyle)));

		if (!isCollapsed) {
			if (loading && graph == null) {
				rows.push(new KeyedView("loading", SmartLogGraphPainter.paddedMessage("Loading stacks…", tokens.textSecondary, 6.0, 10.0)));
			} else if (errorMessage != null && graph == null) {
				rows.push(new KeyedView("err", SmartLogGraphPainter.paddedMessage(errorMessage, tokens.danger, 6.0, 10.0)));
			} else if (graph != null && graph.rows.length > 0) {
				var window = visibleWindow(graph.rows);
				for (i in window.start...window.end) {
					var r = graph.rows[i];
					rows.push(new KeyedView("r:" + r.key, buildCompactRow(context, r, graph.maxColumns)));
				}
				if (window.start > 0 || window.end < graph.rows.length) {
					var moreStyle = new LayoutStyle();
					moreStyle.width = LayoutAxis.stretch();
					moreStyle.height = LayoutAxis.fixed(22.0);
					moreStyle.clipHorizontal = true;
					moreStyle.padding = new Insets(2.0, 10.0, 2.0, 10.0);
					rows.push(new KeyedView("more", new Button("Show all " + graph.rows.length + " nodes in SmartLog…",
						moreStyle, onOpenFull, "mini-sl-more", true, ButtonVariant.Navigation)));
				}
			}
		}

		var style = new LayoutStyle();
		style.width = LayoutAxis.stretch();
		style.clipHorizontal = true;
		style.childGap = 0.0;
		style.padding = new Insets(0.0, 0.0, 4.0, 0.0);
		return new Column("mini-smartlog", rows, style).build(context);
	}

	/** Picks up to MAX_VISIBLE_ROWS centered around HEAD / Working Copy so the active commit is never clipped off. */
	static function visibleWindow(rows:Array<SmartLogGraphRow>):{var start:Int; var end:Int;} {
		if (rows.length <= MAX_VISIBLE_ROWS) return {start: 0, end: rows.length};
		var focusIdx = 0;
		for (i in 0...rows.length) {
			switch rows[i].kind {
				case WorkingCopy(_, _): focusIdx = i; break;
				case Commit(c) if (c.isHead): focusIdx = i; break;
				case _:
			}
		}
		var start = focusIdx - 2;
		if (start < 0) start = 0;
		var end = start + MAX_VISIBLE_ROWS;
		if (end > rows.length) {
			end = rows.length;
			start = Std.int(Math.max(0, end - MAX_VISIBLE_ROWS));
		}
		return {start: start, end: end};
	}

	function buildCompactRow(context:BuildContext, row:SmartLogGraphRow, maxColumns:Int):View {
		var tokens = context.theme.tokens;
		switch row.kind {
			case TrunkElision(_):
				var style = new LayoutStyle();
				style.width = LayoutAxis.stretch();
				style.height = LayoutAxis.fixed(20.0);
				style.clipHorizontal = true;
				style.childAlignY = LayoutAlignmentY.Center;
				return new Row("mini-el:" + row.key, [
					new KeyedView("g", new SmartLogGraphGutter(row, maxColumns, true, false, 20.0)),
					new KeyedView("t", new Text("~ trunk", null, tokens.textSecondary, TextStyleOverride.text(10.5)))
				], style);

			case WorkingCopy(_, summary):
				var style = new LayoutStyle();
				style.width = LayoutAxis.stretch();
				style.height = LayoutAxis.fixed(SmartLogGraphPainter.COMPACT_ROW_HEIGHT);
				style.clipHorizontal = true;
				style.childAlignY = LayoutAlignmentY.Center;
				style.childGap = 6.0;
				style.padding = new Insets(0.0, 8.0, 0.0, 0.0);
				style.background = SmartLogGraphPainter.tint(tokens.warning, 0.08);
				var wcRow = new Row("mini-wc:" + row.key, [
					new KeyedView("g", new SmartLogGraphGutter(row, maxColumns, true, false)),
					new KeyedView("lbl", new MiddleEllipsisText("mini-wc-lbl:" + row.key,
						"Working Copy · " + summary.total() + " changes", false,
						new TextStyleOverride(null, 11.5, null, TextWrap.None, null, null, null, tokens.warning)))
				], style);
				var mod = new RootModifier();
				mod.on(UiEventKind.PointerDown, function(e) {
					if (e.button == 0) onOpenWorkingCopy();
				});
				return mod.modify(wcRow);

			case Commit(commit):
				var items:Array<KeyedView> = [
					new KeyedView("g", new SmartLogGraphGutter(row, maxColumns, true, false))
				];
				if (commit.isHead) {
					items.push(new KeyedView("at", new Text("@", null, tokens.accent, TextStyleOverride.text(11.5, null, null, FontFamily.Monospace))));
				}
				var branchTag:Null<String> = null;
				for (ref in commit.refs) {
					switch ref.kind {
						case LocalBranch: branchTag = ref.name; break;
						case RemoteBranch if (branchTag == null): branchTag = ref.name;
						case _:
					}
				}
				if (branchTag != null) {
					items.push(new KeyedView("br", SmartLogGraphPainter.pill(branchTag, tokens.accent, 0.14, 10.5)));
				}
				var subjColor = commit.isPublic ? tokens.textSecondary : tokens.textPrimary;
				items.push(new KeyedView("subj", new MiddleEllipsisText("mini-subj:" + commit.hash, commit.subject, false,
					new TextStyleOverride(null, 11.5, null, TextWrap.None, null, null, null, subjColor))));

				var style = new LayoutStyle();
				style.width = LayoutAxis.stretch();
				style.height = LayoutAxis.fixed(SmartLogGraphPainter.COMPACT_ROW_HEIGHT);
				style.clipHorizontal = true;
				style.childAlignY = LayoutAlignmentY.Center;
				style.childGap = 5.0;
				style.padding = new Insets(0.0, 8.0, 0.0, 0.0);
				if (commit.isHead) style.background = SmartLogGraphPainter.tint(tokens.accent, 0.07);

				var cRow = new Row("mini-c:" + commit.hash, items, style);
				var mod = new RootModifier();
				mod.on(UiEventKind.PointerDown, function(e) {
					if (e.button == 0) onOpenCommit(commit);
				});
				return mod.modify(cRow);
		}
	}
}
