package ui;

import haxeon.ui.Insets;
import haxeon.ui.Color;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle;
import haxeon.ui.Length;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.ClipboardService;
import haxeon.ui.core.Key;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.style.StyleType;
import haxeon.ui.theme.Theme;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.controls.Button.ButtonVariant;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollController;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;
import std.reactive.Signal;
import style.Theme as EditorTheme;

/** Selectable, copyable text surface with all edits disabled by UIKit, optional header, wrap toggle, copy, and line-number gutter. */
class WorkspaceFilePreviewView implements View {
	final file:UiWorkspaceFileTab;
	final theme:Theme;
	final editorTheme:EditorTheme;
	final refresh:Void->Void;
	final fontSize:Float;
	/** Set false when hosted inside DocumentScreen so the filename + Refresh header is not duplicated. */
	public var showHeader:Bool = true;
	/** Whether long lines wrap to the viewport width (also toggleable in-view). */
	public var wrapLines:Bool = false;

	public function new(file:UiWorkspaceFileTab, theme:Theme, editorTheme:EditorTheme, refresh:Void->Void, fontSize:Float = 15.0) {
		this.file = file;
		this.theme = theme;
		this.editorTheme = editorTheme;
		this.refresh = refresh;
		this.fontSize = fontSize;
	}

	/** Copies the full file contents to the clipboard; returns true when text was copied. */
	public function copyContents(?clipboard:ClipboardService):Bool {
		if (clipboard == null || file.loading || file.loadError != null) return false;
		clipboard.writeText(file.textModel.buffer.text);
		return true;
	}

	static function packedColor(value:Int):Color
		return Color.fromBytes((value >>> 24) & 255, (value >>> 16) & 255, (value >>> 8) & 255, value & 255);

	public function build(context:BuildContext):haxeon.ui.core.ViewRoot
		return context.buildKeyed(Key("workspace-preview:" + file.id), new WorkspaceFilePreviewBody(this));

	internal function buildBody(context:BuildContext, state:WorkspaceFilePreviewState):haxeon.ui.core.ViewRoot {
		var isTouch = context.environment.pointer == EnvironmentPointer.Coarse
			|| context.environment.platform == "android" || context.environment.platform == "ios";
		var wrapped = showHeader ? state.wrapped.value : wrapLines;
		wrapLines = wrapped;
		var copiedState = state.copied;
		var copyTimer = state.copyTimer;
		var scrollCtrl = state.scrollCtrl;

		var outer = new LayoutStyle();
		outer.width = LayoutAxis.grow();
		outer.height = LayoutAxis.grow();
		outer.direction = LayoutDirection.TopToBottom;
		var headerStyle = new LayoutStyle();
		headerStyle.width = LayoutAxis.grow();
		headerStyle.padding = new Insets(8.0, 7.0, 8.0, 7.0);
		headerStyle.direction = LayoutDirection.LeftToRight;
		headerStyle.childAlignY = LayoutAlignmentY.Center;
		headerStyle.childGap = 8.0;

		var bg = packedColor(editorTheme.editorBackground);
		var fg = packedColor(editorTheme.editorForeground);
		var gutterFg = theme.tokens.textSecondary;

		var bodyStyle = new LayoutStyle();
		bodyStyle.width = LayoutAxis.grow();
		bodyStyle.height = LayoutAxis.grow();
		bodyStyle.background = bg;
		var label = file.rootName + " / " + file.path + "  ·  Read-only";

		var rows:Array<Keyed> = [];
		if (showHeader) {
			var btnStyle:Null<LayoutStyle> = null;
			if (isTouch) {
				var bs = new LayoutStyle();
				bs.height = LayoutAxis.fixed(44.0);
				bs.padding = new Insets(10.0, 0.0, 10.0, 0.0);
				btnStyle = bs;
			}
			var wrapButton = new Button("Wrap", btnStyle, function() {
				wrapLines = !wrapped;
				state.setWrap(wrapLines);
			}, enabled: !file.loading && file.loadError == null,
				variant: wrapped ? ButtonVariant.Primary : ButtonVariant.Secondary, selected: wrapped,
				accessibilityLabel: wrapped ? "Disable line wrap" : "Enable line wrap",
				styleId: "workspace-file-wrap:" + file.id);
			var isCopied = copiedState.value == true;
			var copyButton = new Button(isCopied ? "Copied" : "Copy", btnStyle, function() {
				if (copyContents(context.clipboard)) {
					copiedState.value = true;
					copyTimer.schedule(context.animations, 2.0, function() copiedState.value = false);
				}
			}, enabled: !file.loading && file.loadError == null,
				variant: ButtonVariant.Secondary, selected: false, leadingIcon: isCopied ? IconName.Check : IconName.Copy,
				iconSize: Length.px(14), accessibilityLabel: isCopied ? "Copied file contents" : "Copy file contents",
				styleId: "workspace-file-copy:" + file.id);
			var refreshButton = new Button(file.loading ? "Loading…" : file.loadError != null ? "Retry" : file.refreshing ? "Refreshing…" : "Refresh", btnStyle, refresh,
				enabled: !file.refreshing && !file.loading, accessibilityLabel: "Refresh saved workspace file",
				styleId: "workspace-file-refresh:" + file.id);
			rows.push(new Keyed("header", new Row([
				new Keyed("path", new MiddleEllipsisText(label, false,
					new TextStyleOverride(fontSize: Length.px(12.0), wrap: TextWrap.None, color: theme.tokens.textSecondary))),
				new Keyed("wrap", wrapButton),
				new Keyed("copy", copyButton),
				new Keyed("refresh", refreshButton)
			], headerStyle, styleId: "workspace-file-header:" + file.id)));
		}
		if (file.refreshError != null) {
			var errorStyle = new LayoutStyle();
			errorStyle.width = LayoutAxis.grow();
			errorStyle.padding = new Insets(4.0, 8.0, 4.0, 8.0);
			rows.push(new Keyed("refresh-error", new Text(file.refreshError, errorStyle, theme.tokens.danger,
				TextStyleOverride.text(Length.px(12.0)))));
		} else if (file.diskChanged) {
			var changedStyle = new LayoutStyle();
			changedStyle.width = LayoutAxis.grow();
			changedStyle.padding = new Insets(4.0, 8.0, 4.0, 8.0);
			rows.push(new Keyed("file-changed", new Text("File changed on disk. Refresh to load the latest version.",
				changedStyle, theme.tokens.warning, TextStyleOverride.text(Length.px(12.0)))));
		}
		if (file.loading || file.loadError != null) {
			bodyStyle.padding = new Insets(12, 12, 12, 12);
			rows.push(new Keyed("load-state", new Text(file.loading ? "Loading…" : file.loadError,
				bodyStyle, file.loading ? theme.tokens.textSecondary : theme.tokens.danger)));
		} else {
			file.textModel.updateTheme(editorTheme);
			var searched = file.searchSelection != null;
			var gutter:Null<EditorGutter> = context.fonts != null && !context.fonts.isDisposed()
				? new EditorGutter("workspace-preview-gutter:" + file.id, file.textModel.buffer, gutterFg, bg, fontSize)
				: null;
			var fieldStyle = new LayoutStyle();
			fieldStyle.width = wrapped ? LayoutAxis.grow() : LayoutAxis.fit();
			fieldStyle.height = LayoutAxis.fit();
			fieldStyle.padding = new Insets(6.0, 6.0, 12.0, 12.0);
			fieldStyle.background = bg;
			var contents = new TextField("", null, fieldStyle,
				"Read-only workspace file", new TextStyle(fontSize, FontFamily.Monospace), fg,
				multiline:true, document:file.textModel.document(), readOnly:true,
				wrap:wrapped ? TextWrap.WordCharacter : TextWrap.None,
				presentationRevision:file.textModel.presentationRevision,
				onSelectionChange:searched ? function(_) file.clearSearchSelection() : null,
				onLayoutResolved:function(layout, geometry) {
					layout.colorRunBufferProvider = file.textModel.colorRunBufferProvider;
					if (gutter != null) gutter.resolveTextLayout(layout, geometry);
				},
				onSelectionDragScroll:function(delta) return scrollCtrl.jumpTo(scrollCtrl.offsetX, scrollCtrl.offsetY + delta),
				selectionProvider:searched ? function():TextSelection return file.searchSelection : null,
				pageHeightProvider:function() return scrollCtrl.viewportHeight,
				styleId:"workspace-preview:" + file.id + ":" + file.revision);
			var scrollStyle = new LayoutStyle();
			scrollStyle.width = LayoutAxis.grow();
			scrollStyle.height = LayoutAxis.grow();
			scrollStyle.background = bg;
			var scrollView = new ScrollView(contents, scrollStyle,
				wrapped ? ScrollAxis.Vertical : ScrollAxis.Both, scrollCtrl, fillViewport: true,
				styleId: "workspace-preview-scroll:" + file.id);
			if (gutter != null) {
				var rowStyle = new LayoutStyle();
				rowStyle.width = LayoutAxis.grow();
				rowStyle.height = LayoutAxis.grow();
				rowStyle.direction = LayoutDirection.LeftToRight;
				rowStyle.background = bg;
				rows.push(new Keyed("contents", new Row([
					new Keyed("gutter", gutter),
					new Keyed("scroll", scrollView)
				], rowStyle, styleId: "workspace-preview-body:" + file.id)));
			} else {
				rows.push(new Keyed("contents", scrollView));
			}
		}
		return new Column(rows, outer, styleId: "workspace-file-preview:" + file.id).build(context);
	}
}

private class WorkspaceFilePreviewBody implements Stateful<WorkspaceFilePreviewState> {
	public static final Kind = StyleType("workspace-file-preview");
	final owner:WorkspaceFilePreviewView;

	public function new(owner:WorkspaceFilePreviewView) this.owner = owner;
	public function kind():StyleType return Kind;
	public function createState(context:BuildContext):WorkspaceFilePreviewState
		return new WorkspaceFilePreviewState(owner.wrapLines);
	public function updateState(state:WorkspaceFilePreviewState):Void
		if (owner.showHeader) state.adoptWrap(owner.wrapLines);
	public function body(context:BuildContext, state:WorkspaceFilePreviewState):haxeon.ui.core.ViewRoot
		return owner.buildBody(context, state);
}

private class WorkspaceFilePreviewState implements Disposable {
	public final wrapped:Signal<Bool>;
	var lastGivenWrap:Bool;
	public final copied:Signal<Bool> = new Signal(false);
	public final copyTimer:OneShotUiTimer = new OneShotUiTimer();
	public final scrollCtrl:ScrollController = new ScrollController();

	public function new(initialWrap:Bool) {
		wrapped = new Signal(initialWrap);
		lastGivenWrap = initialWrap;
	}

	public function adoptWrap(next:Bool):Void {
		if (next != lastGivenWrap) {
			lastGivenWrap = next;
			wrapped.value = next;
		}
	}

	public function setWrap(next:Bool):Void {
		wrapped.value = next;
	}

	public function dispose():Void copyTimer.cancel();
}
