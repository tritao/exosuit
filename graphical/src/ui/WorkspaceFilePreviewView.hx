package ui;

import haxeon.ui.Insets;
import haxeon.ui.Color;
import haxeon.ui.FontCollection.FontFamily;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutDirection;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.TextWrap;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.theme.Theme;
import haxeon.ui.TextStyle;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.text.MiddleEllipsisText;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;
import style.Theme as EditorTheme;

/** Selectable, copyable text surface with all edits disabled by UIKit. */
class WorkspaceFilePreviewView implements View {
	final file:UiWorkspaceFileTab;
	final theme:Theme;
	final editorTheme:EditorTheme;
	final refresh:Void->Void;
	final fontSize:Float;

	public function new(file:UiWorkspaceFileTab, theme:Theme, editorTheme:EditorTheme, refresh:Void->Void, fontSize:Float = 15.0) {
		this.file = file;
		this.theme = theme;
		this.editorTheme = editorTheme;
		this.refresh = refresh;
		this.fontSize = fontSize;
	}

	public function build(context:haxeon.ui.core.BuildContext):haxeon.ui.core.RenderNode {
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
		var bodyStyle = new LayoutStyle();
		bodyStyle.width = LayoutAxis.grow();
		bodyStyle.height = LayoutAxis.grow();
		bodyStyle.background = Color.fromBytes((editorTheme.editorBackground >>> 24) & 255,
			(editorTheme.editorBackground >>> 16) & 255, (editorTheme.editorBackground >>> 8) & 255,
			editorTheme.editorBackground & 255);
		var label = file.rootName + " / " + file.path + "  ·  Read-only";
		file.textModel.updateTheme(editorTheme);
		var searched = file.searchSelection != null;
		var contents = new TextField("workspace-preview:" + file.id + ":" + file.revision, "", null, bodyStyle,
			"Read-only workspace file", new TextStyle(fontSize, FontFamily.Monospace),
			Color.fromBytes((editorTheme.editorForeground >>> 24) & 255, (editorTheme.editorForeground >>> 16) & 255,
				(editorTheme.editorForeground >>> 8) & 255, editorTheme.editorForeground & 255),
			multiline:true, document:file.textModel.document(), readOnly:true,
			presentationRevision:file.textModel.presentationRevision,
			onSelectionChange:searched ? function(_) file.clearSearchSelection() : null,
			selectionProvider:searched ? function():TextSelection return file.searchSelection : null,
			colorRangeProvider:file.textModel.foregroundProvider);
		var refreshButton = new Button(file.loading ? "Loading…" : file.loadError != null ? "Retry" : file.refreshing ? "Refreshing…" : "Refresh", null, refresh,
			"workspace-file-refresh:" + file.id, !file.refreshing && !file.loading, null, null, null, null, null, null, null, null, null, null,
			"Refresh saved workspace file");
		var rows:Array<KeyedView> = [
			new KeyedView("header", new Row("workspace-file-header:" + file.id, [
				new KeyedView("path", new MiddleEllipsisText("path-label", label, false,
					new TextStyleOverride(null, 12.0, null, TextWrap.None, null, null, null, theme.tokens.textSecondary))),
				new KeyedView("refresh", refreshButton)
			], headerStyle))
		];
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
		} else rows.push(new KeyedView("contents", contents));
		return new Column("workspace-file-preview:" + file.id, rows, outer).build(context);
	}
}
