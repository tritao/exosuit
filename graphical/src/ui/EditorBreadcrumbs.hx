package ui;

import haxeon.ui.Color;
import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle.LayoutAlignmentY;
import haxeon.ui.Length;
import haxeon.ui.widgets.Icon;
import haxeon.ui.icons.IconName;
import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.LayoutStyle;
import haxeon.ui.TextStyle.TextWrap;
import editor.Document;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.Stateful;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.core.TextStyleOverride;
import haxeon.ui.core.View;
import haxeon.ui.style.StyleType;
import haxeon.ui.widgets.layout.Row;
import haxeon.ui.widgets.scroll.ScrollView.ScrollAxis;
import haxeon.ui.widgets.scroll.ScrollView;
import haxeon.ui.widgets.text.Text;

/** Project-relative file path, kept above the editor's scrolling content. */
class EditorBreadcrumbs implements Stateful<BreadcrumbState> {
	public static final Kind = new StyleType("editor-breadcrumbs");

	final document:Document;
	final projectRoot:Null<String>;
	final foreground:Color;
	final background:Color;
	final dark:Bool;
	final onNavigate:(String, UiEvent)->Void;

	public function new(document:Document, projectRoot:Null<String>, foreground:Color, background:Color, dark:Bool, onNavigate:(String, UiEvent)->Void) {
		this.document = document;
		this.projectRoot = projectRoot;
		this.foreground = foreground;
		this.background = background;
		this.dark = dark;
		this.onNavigate = onNavigate;
	}

	public function kind():StyleType return Kind;

	public function createState(context:BuildContext):BreadcrumbState
		return new BreadcrumbState();

	public function body(context:BuildContext, state:BreadcrumbState):ViewRoot {
		var atlas = state.atlas;
		var path = document.path == null ? "" : document.path;
		var root = projectRoot == null ? "" : projectRoot;
		var row = new RevisionScope("breadcrumb-path:" + document.id,
			function() return buildPath(atlas), path.length + ":" + path + root.length + ":" + root +
				document.title.length + ":" + document.title + ":" + dark + ":" +
				foreground.red + ":" + foreground.green + ":" + foreground.blue + ":" +
				foreground.alpha);
		var style = new LayoutStyle();
		style.width = LayoutAxis.grow();
		style.height = LayoutAxis.fixed(28);
		style.background = background;
		var scroll = new ScrollView(row, style, ScrollAxis.Horizontal, showScrollbar: false);
		return scroll.build(context);
	}

	function buildPath(atlas:SetiIconAtlas):View {
		var path = document.path == null ? document.title : StringTools.replace(document.path, "\\", "/");
		if (document.path != null && projectRoot != null) {
			var root = StringTools.replace(projectRoot, "\\", "/");
			while (root.length > 1 && StringTools.endsWith(root, "/")) root = root.substr(0, root.length - 1);
			var prefix = root == "/" ? root : root + "/";
			if (StringTools.startsWith(path, prefix)) path = path.substr(prefix.length);
		}
		var children:Array<View> = [];
		var fullPath = document.path == null ? "" : StringTools.replace(document.path, "\\", "/");
		var accumulated = fullPath.substr(0, fullPath.length - path.length);
		if (accumulated.length == 0 && StringTools.startsWith(fullPath, "/")) accumulated = "/";
		for (part in path.split("/")) {
			if (part.length == 0) continue;
			if (children.length > 0) children.push(new Icon(IconName.ChevronRight, Length.px(14), foreground));
			accumulated += part;
			var target = accumulated;
			if (target == fullPath && document.path != null) children.push(new SetiFileIcon(atlas, document.title, dark));
			children.push(new BreadcrumbLabel(part, foreground, document.path == null ? null : function(event) onNavigate(target, event)));
			accumulated += "/";
		}
		var rowStyle = new LayoutStyle();
		rowStyle.width = LayoutAxis.fit();
		rowStyle.height = LayoutAxis.fixed(28);
		rowStyle.padding = new Insets(12, 0, 12, 0);
		rowStyle.childGap = 5;
		rowStyle.childAlignY = LayoutAlignmentY.Center;
		return new Row(
			[for (index in 0...children.length) new haxeon.ui.widgets.Keyed("crumb:" + index, children[index])], rowStyle);
	}
}

private class BreadcrumbState implements Disposable {
	public final atlas:SetiIconAtlas;
	public function new() atlas = new SetiIconAtlas();
	public function dispose():Void atlas.dispose();
}

private class BreadcrumbLabel implements View {
	final label:String;
	final color:Color;
	final onClick:Null<UiEvent->Void>;
	public function new(label:String, color:Color, onClick:Null<UiEvent->Void>) {
		this.label = label; this.color = color; this.onClick = onClick;
	}
	public function build(context:BuildContext):ViewRoot {
		var text = new Text(label, null, color, new TextStyleOverride(null, Length.px(14), null, null, null, TextWrap.None));
		var activate = onClick;
		if (activate == null) return text.build(context);
		var crumb = new RootModifier();
		crumb.on(UiEventKind.Click, function(event) { if (event.button == 0) activate(event); });
		crumb.semantics = new haxeon.ui.semantics.Semantics(haxeon.ui.semantics.Semantics.AccessibilityRole.Button, label);
		crumb.focusable = true;
		crumb.on(UiEventKind.KeyDown, function(event) {
			if (event.key == haxeon.ui.core.UiKey.Enter || event.key == haxeon.ui.core.UiKey.Space) { activate(event); event.preventDefault(); }
		});
		return context.build(text, crumb);
	}
}
