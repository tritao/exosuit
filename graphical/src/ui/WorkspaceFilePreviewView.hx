package ui;

import haxeon.ui.Insets;
import haxeon.ui.Color;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.animation.Animation.DelayedAnimation;
import haxeon.ui.animation.AnimationScheduler;
import haxeon.ui.animation.AnimationScheduler.AnimationHandle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.ClipboardService;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.style.StyleEnvironment.EnvironmentPointer;
import haxeon.ui.theme.Theme;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.KeyedView;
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

	public function body(context:BuildContext):haxeon.ui.core.ViewRoot {
		var isTouch = context.environment.pointer == EnvironmentPointer.Coarse
			|| context.environment.platform == "android" || context.environment.platform == "ios";
		var wrappedAdopted = showHeader ? context.adopted("workspace-preview-wrap:" + file.id, wrapLines) : null;
		var wrapped = wrappedAdopted != null ? wrappedAdopted.value : wrapLines;
		wrapLines = wrapped;
		var copiedState = context.state(context.id("workspace-preview-copied:" + file.id), false);
		var copyTimer = context.resourceState(context.id("workspace-preview-copy-timer:" + file.id),
			function() return new PreviewCopyTimer(), function(t) t.cancel()).value;
		var scrollCtrl = context.resourceState(context.id("workspace-preview-scroll-ctrl:" + file.id),
			function() return new ScrollController(), function(_) {}).value;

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

		var rows:Array<KeyedView> = [];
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
				if (wrappedAdopted != null) wrappedAdopted.set(wrapLines);
			}, "workspace-file-wrap:" + file.id, !file.loading && file.loadError == null,
				wrapped ? ButtonVariant.Primary : ButtonVariant.Secondary, wrapped, null, null, null, null, null, null, null, null,
				wrapped ? "Disable line wrap" : "Enable line wrap");
			var isCopied = copiedState.value == true;
			var copyButton = new Button(isCopied ? "Copied" : "Copy", btnStyle, function() {
				if (copyContents(context.clipboard)) {
					copiedState.update(true);
					copyTimer.schedule(context.animations, 2.0, function() copiedState.update(false));
				}
			}, "workspace-file-copy:" + file.id, !file.loading && file.loadError == null,
				ButtonVariant.Secondary, false, null, isCopied ? IconName.Check : IconName.Copy, null, null, null, null, null, 14,
				isCopied ? "Copied file contents" : "Copy file contents");
			var refreshButton = new Button(file.loading ? "Loading…" : file.loadError != null ? "Retry" : file.refreshing ? "Refreshing…" : "Refresh", btnStyle, refresh,
				"workspace-file-refresh:" + file.id, !file.refreshing && !file.loading, null, null, null, null, null, null, null, null, null, null,
				"Refresh saved workspace file");
			rows.push(new KeyedView("header", new Row("workspace-file-header:" + file.id, [
				new KeyedView("path", new MiddleEllipsisText("path-label", label, false,
					new TextStyleOverride(null, 12.0, null, TextWrap.None, null, null, null, theme.tokens.textSecondary))),
				new KeyedView("wrap", wrapButton),
				new KeyedView("copy", copyButton),
				new KeyedView("refresh", refreshButton)
			], headerStyle)));
		}
		if (file.refreshError != null) {
			var errorStyle = new LayoutStyle();
			errorStyle.width = LayoutAxis.grow();
			errorStyle.padding = new Insets(4.0, 8.0, 4.0, 8.0);
			rows.push(new KeyedView("refresh-error", new Text(file.refreshError, errorStyle, theme.tokens.danger,
				TextStyleOverride.text(12.0))));
		} else if (file.diskChanged) {
			var changedStyle = new LayoutStyle();
			changedStyle.width = LayoutAxis.grow();
			changedStyle.padding = new Insets(4.0, 8.0, 4.0, 8.0);
			rows.push(new KeyedView("file-changed", new Text("File changed on disk. Refresh to load the latest version.",
				changedStyle, theme.tokens.warning, TextStyleOverride.text(12.0))));
		}
		if (file.loading || file.loadError != null) {
			bodyStyle.padding = new Insets(12, 12, 12, 12);
			rows.push(new KeyedView("load-state", new Text(file.loading ? "Loading…" : file.loadError,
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
			var contents = new TextField("workspace-preview:" + file.id + ":" + file.revision, "", null, fieldStyle,
				"Read-only workspace file", new TextStyle(fontSize, FontFamily.Monospace), fg,
				multiline:true, document:file.textModel.document(), readOnly:true,
				wrap:wrapped ? TextWrap.WordCharacter : TextWrap.None,
				presentationRevision:file.textModel.presentationRevision,
				onSelectionChange:searched ? function(_) file.clearSearchSelection() : null,
				onLayoutResolved:gutter == null ? null : function(layout, geometry) gutter.resolveTextLayout(layout, geometry),
				onSelectionDragScroll:function(delta) return scrollCtrl.jumpTo(scrollCtrl.offsetX, scrollCtrl.offsetY + delta),
				selectionProvider:searched ? function():TextSelection return file.searchSelection : null,
				colorRangeProvider:file.textModel.foregroundProvider,
				pageHeightProvider:function() return scrollCtrl.viewportHeight);
			var scrollStyle = new LayoutStyle();
			scrollStyle.width = LayoutAxis.grow();
			scrollStyle.height = LayoutAxis.grow();
			scrollStyle.background = bg;
			var scrollView = new ScrollView("workspace-preview-scroll:" + file.id, contents, scrollStyle,
				wrapped ? ScrollAxis.Vertical : ScrollAxis.Both, scrollCtrl, fillViewport: true);
			if (gutter != null) {
				var rowStyle = new LayoutStyle();
				rowStyle.width = LayoutAxis.grow();
				rowStyle.height = LayoutAxis.grow();
				rowStyle.direction = LayoutDirection.LeftToRight;
				rowStyle.background = bg;
				rows.push(new KeyedView("contents", new Row("workspace-preview-body:" + file.id, [
					new KeyedView("gutter", gutter),
					new KeyedView("scroll", scrollView)
				], rowStyle)));
			} else {
				rows.push(new KeyedView("contents", scrollView));
			}
		}
		return new Column("workspace-file-preview:" + file.id, rows, outer).build(context);
	}
}

/** One-shot timer resetting the 2-second Check icon feedback after copying file contents. */
private class PreviewCopyTimer implements DelayedAnimation {
	var handle:Null<AnimationHandle> = null;
	var remaining:Float = 0.0;
	var active:Bool = false;
	var onDone:Null<Void->Void> = null;

	public function new() {}

	public function schedule(scheduler:AnimationScheduler, seconds:Float, done:Void->Void):Void {
		cancel();
		remaining = seconds;
		onDone = done;
		active = true;
		handle = scheduler.track(this);
	}

	public function cancel():Void {
		active = false;
		remaining = 0.0;
		onDone = null;
		if (handle != null) { handle.cancel(); handle = null; }
	}

	public function delaySeconds():Float return active && remaining > 0.0 ? remaining : 0.0;

	public function advance(deltaSeconds:Float):Bool {
		if (!active) return false;
		remaining -= deltaSeconds;
		if (remaining > 0.0) return true;
		var done = onDone;
		active = false;
		remaining = 0.0;
		onDone = null;
		handle = null;
		if (done != null) done();
		return false;
	}
}
