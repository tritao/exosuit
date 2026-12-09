package ui.shell.phone;

import haxeon.ui.Insets;
import haxeon.ui.LayoutAxis;
import haxeon.ui.core.View;
import haxeon.ui.icons.IconName;
import haxeon.ui.widgets.KeyedView;

/**
	Full-screen file or image viewer on PhoneShell (P0-8): pressable 44x44 Back + filename + relative directory subtitle
	+ overflow action sheet (Wrap lines, Copy path, Copy contents, Refresh).
**/
class DocumentScreen extends PhoneUi {
	final host:PhoneHost;
	final title:String;
	final buildContent:Void->View;
	final onRefresh:Null<Void->Void>;
	final subtitle:Null<String>;
	final fullPath:Null<String>;
	final readContents:Null<Void->String>;

	public function new(host:PhoneHost, title:String, buildContent:Void->View, ?onRefresh:Void->Void,
			?subtitle:String, ?fullPath:String, ?readContents:Void->String) {
		this.host = host;
		this.title = title;
		this.buildContent = buildContent;
		this.onRefresh = onRefresh;
		this.subtitle = subtitle;
		this.fullPath = fullPath;
		this.readContents = readContents;
	}

	public function build():View {
		var back = PhoneUi.tappableFit("doc-back",
			PhoneUi.tile("doc-back-tile", 44, 10, PhoneUi.SURFACE, PhoneUi.icon("back", IconName.ArrowLeft, 22, PhoneUi.TEXT)),
			host.back, "Back", 10.0);
		var titleLines:Array<KeyedView> = [
			PhoneUi.kv("name", PhoneUi.text(PhoneUi.clip(title, 40), 15.5, PhoneUi.TEXT, true))
		];
		if (subtitle != null && subtitle.length > 0)
			titleLines.push(PhoneUi.kv("sub", PhoneUi.text(PhoneUi.clip(subtitle, 52), 12, PhoneUi.SECONDARY, true)));
		var name = PhoneUi.column("doc-title", titleLines, function(s) {
			s.width = LayoutAxis.grow(0.0);
			s.childGap = 1;
			s.clipHorizontal = true;
			return s;
		});
		var menu = PhoneUi.tappableFit("doc-menu",
			PhoneUi.tile("doc-menu-tile", 44, 10, PhoneUi.SURFACE, PhoneUi.moreIcon("more", PhoneUi.TEXT)),
			function() host.documentMenu(title, fullPath, readContents, onRefresh), "Document actions", 10.0);
		var parts = [
			PhoneUi.kv("back", back),
			PhoneUi.kv("title", name),
			PhoneUi.kv("menu", menu)
		];
		var header = PhoneUi.row("doc-header", parts, function(s) {
			s.width = LayoutAxis.stretch();
			s.padding = new Insets(6, 6, 6, 6);
			s.childGap = 6;
			s.background = PhoneUi.SURFACE;
			return s;
		});
		var content = buildContent();
		var body = PhoneUi.column("doc-body", [PhoneUi.kv("content", content)], function(s) {
			s.width = LayoutAxis.stretch();
			s.height = LayoutAxis.grow();
			return s;
		});
		return PhoneChrome.screen("document-screen", [
			PhoneUi.kv("header", header),
			PhoneUi.kv("rule", PhoneUi.rule("rule")),
			PhoneUi.kv("body", body)
		], false);
	}
}
