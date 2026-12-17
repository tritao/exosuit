package ui;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.core.RenderNode.LayoutVisualKind;
import haxeon.ui.Rect;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Key;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.WidgetId;
import haxeon.ui.icons.IconName;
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
import syntax.SyntaxRegistry;

/** VS Code-style rendered Markdown preview tab with live buffer updates and Open Source toggle. */
class MarkdownPreviewView implements View {
	final tab:UiMarkdownPreviewTab;
	final editorPalette:style.Theme;
	final syntaxes:SyntaxRegistry;
	final activate:Void->Void;
	final resolved:Null<(Rect, WidgetId)->Void>;
	final openSource:Void->Void;
	final openLink:String->Void;
	final resolveImage:Null<String->Null<String>>;
	final requestFrame:Void->Void;

	public function new(tab:UiMarkdownPreviewTab, editorPalette:style.Theme, syntaxes:SyntaxRegistry,
			activate:Void->Void, ?resolved:(Rect, WidgetId)->Void, ?openSource:Void->Void,
			?openLink:String->Void, ?resolveImage:String->Null<String>, ?requestFrame:Void->Void) {
		this.tab = tab;
		this.editorPalette = editorPalette;
		this.syntaxes = syntaxes;
		this.activate = activate;
		this.resolved = resolved;
		this.openSource = openSource == null ? function() {} : openSource;
		this.openLink = openLink;
		this.resolveImage = resolveImage;
		this.requestFrame = requestFrame == null ? function() {} : requestFrame;
	}

	static function packedColor(value:Int):Color
		return Color.fromBytes((value >>> 24) & 255, (value >>> 16) & 255, (value >>> 8) & 255, value & 255);

	public function build(context:BuildContext):ViewRoot {
		return context.withScope(new Key("markdown-preview:" + tab.id), function() {
			var scrollCtrl = context.resourceState(context.id("scroll"),
				function() return new ScrollController(), function(_) {}).value;
			var markdownView = context.resourceState(context.id("renderer"),
				function() return new CodexMarkdownView(tab.markdownText(), editorPalette, syntaxes,
					openLink, resolveImage, requestFrame, null, null, false, true),
				function(_) {}).value;

			var tokens = context.theme.tokens;
			var bg = packedColor(editorPalette.editorBackground);

			var headerStyle = new LayoutStyle();
			headerStyle.width = LayoutAxis.grow();
			headerStyle.height = LayoutAxis.fixed(34.0);
			headerStyle.direction = LayoutDirection.LeftToRight;
			headerStyle.childAlignY = LayoutAlignmentY.Center;
			headerStyle.childGap = 8.0;
			headerStyle.padding = new Insets(12.0, 4.0, 10.0, 4.0);
			headerStyle.background = tokens.surfaceRaised;

			var pathLabel = tab.sourcePath() != null ? tab.sourcePath() : tab.displayTitle();
			var statusSuffix = tab.isDirty() ? "  ·  Markdown Preview (unsaved)" : "  ·  Markdown Preview";

			var btnStyle = new LayoutStyle();
			btnStyle.height = LayoutAxis.fixed(24.0);
			btnStyle.padding = new Insets(8.0, 0.0, 8.0, 0.0);
			var openSourceBtn = new Button("Open Source", btnStyle, openSource, "markdown-open-source:" + tab.id,
				true, ButtonVariant.Navigation, false, [ExosuitPalette.ViewportToolClass], IconName.NewFile,
				null, null, null, null, null, 14.0, "Open Markdown source editor");

			var headerRow = new Row("markdown-preview-header:" + tab.id, [
				new KeyedView("path", new MiddleEllipsisText("path-label", pathLabel + statusSuffix, false,
					new TextStyleOverride(null, 12.0, null, TextWrap.None, null, null, null, tokens.textSecondary))),
				new KeyedView("open-source", openSourceBtn)
			], headerStyle);

			var dividerStyle = new LayoutStyle();
			dividerStyle.width = LayoutAxis.grow();
			dividerStyle.height = LayoutAxis.fixed(1.0);
			dividerStyle.background = WorkbenchBoundary.color(context);

			var liveBody = new TrackedScope("markdown-preview-live:" + tab.id, function():View {
				tab.revision.value;
				if (tab.workspaceFile != null) tab.workspaceFile.textModel.presentation.value;
				var text = tab.markdownText();
				markdownView.update(text);
				var pageStyle = new LayoutStyle();
				pageStyle.width = LayoutAxis.grow();
				pageStyle.height = LayoutAxis.fit();
				pageStyle.padding = new Insets(32.0, 24.0, 32.0, 48.0);
				if (StringTools.trim(text).length == 0) {
					return new Column("markdown-empty:" + tab.id, [
						new KeyedView("empty", new Text("Empty Markdown document", null, tokens.textSecondary))
					], pageStyle);
				}
				return new Column("markdown-page:" + tab.id, [
					new KeyedView("doc", markdownView)
				], pageStyle);
			});

			var scrollStyle = new LayoutStyle();
			scrollStyle.width = LayoutAxis.grow();
			scrollStyle.height = LayoutAxis.grow();
			scrollStyle.background = bg;
			var scrollView = new ScrollView("markdown-preview-scroll:" + tab.id, liveBody, scrollStyle,
				ScrollAxis.Vertical, scrollCtrl, fillViewport: true);

			var outer = new LayoutStyle();
			outer.width = LayoutAxis.stretch();
			outer.height = LayoutAxis.stretch();
			outer.direction = LayoutDirection.TopToBottom;
			outer.background = bg;

			var rootNode = context.createNode(context.rootId("markdown-preview-root"), LayoutVisualKind.Box, outer);
			rootNode.focusable = true;
			rootNode.on(UiEventKind.PointerDown, function(_) activate());
			rootNode.add(new Column("markdown-preview-col:" + tab.id, [
				new KeyedView("header", headerRow),
				new KeyedView("divider", new Column("markdown-header-divider:" + tab.id, [], dividerStyle)),
				new KeyedView("scroll", scrollView)
			], outer).build(context));
			var onResolved = resolved;
			if (onResolved != null) {
				rootNode.onResolved(function(_) onResolved(rootNode.globalBounds(), rootNode.id));
			}
			return rootNode;
		});
	}
}
