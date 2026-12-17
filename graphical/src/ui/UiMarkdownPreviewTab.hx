package ui;

import editor.BufferSubscription;
import editor.Document;
import std.reactive.Signal;

/** Live rendered preview tab for a Markdown document or remote workspace Markdown file. */
class UiMarkdownPreviewTab extends view.View {
	public final id:String;
	public final document:Null<Document>;
	public final workspaceFile:Null<UiWorkspaceFileTab>;
	public final revision = new Signal<Int>(0);
	var subscription:Null<BufferSubscription> = null;
	var disposed:Bool = false;

	public static function isMarkdownPath(path:Null<String>):Bool {
		if (path == null || path.length == 0) return false;
		var name = haxe.io.Path.withoutDirectory(path);
		var dot = name.lastIndexOf(".");
		if (dot < 0) return false;
		var ext = name.substring(dot + 1).toLowerCase();
		return ext == "md" || ext == "markdown" || ext == "mdown" || ext == "mkd" || ext == "mkdn" || ext == "mdx";
	}

	public static function isMarkdownDocument(document:Null<Document>):Bool {
		if (document == null) return false;
		if (document.syntax != null && document.syntax.name == "Markdown") return true;
		return isMarkdownPath(document.path);
	}

	public static function keyForDocument(document:Document):String
		return "markdown-preview:doc:" + document.id;

	public static function keyForWorkspaceFile(file:UiWorkspaceFileTab):String
		return "markdown-preview:ws:" + file.id;

	public function new(?document:Document, ?workspaceFile:UiWorkspaceFileTab, ?onChanged:Void->Void) {
		var baseTitle = document != null ? document.title : (workspaceFile != null ? workspaceFile.title : "Markdown");
		super("Preview " + baseTitle);
		this.document = document;
		this.workspaceFile = workspaceFile;
		this.id = document != null ? keyForDocument(document)
			: (workspaceFile != null ? keyForWorkspaceFile(workspaceFile) : "markdown-preview:empty");
		if (document != null) {
			subscription = document.buffer.subscribe(function(_) {
				if (disposed) return;
				revision.value = revision.value + 1;
				if (onChanged != null) onChanged();
			});
		}
	}

	public function displayTitle():String {
		var baseTitle = document != null ? document.title : (workspaceFile != null ? workspaceFile.title : "Markdown");
		return "Preview " + baseTitle;
	}

	public function sourcePath():Null<String>
		return document != null ? document.path : (workspaceFile != null ? workspaceFile.path : null);

	public function markdownText():String {
		if (document != null) return document.buffer.text;
		if (workspaceFile != null) return workspaceFile.textModel.buffer.text;
		return "";
	}

	public function lineCount():Int {
		if (document != null) return document.buffer.lineCount();
		if (workspaceFile != null) return workspaceFile.textModel.buffer.lineCount();
		return 0;
	}

	public function isDirty():Bool
		return document != null && document.dirty;

	override public function dispose():Void {
		disposed = true;
		if (subscription != null) {
			subscription.release();
			subscription = null;
		}
	}
}
