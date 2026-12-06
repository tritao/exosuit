package ui;

import style.Theme;
import syntax.SyntaxRegistry;
import haxeon.ui.widgets.text.TextEditorState.TextSelection;

/** Immutable remote file contents displayed in a workbench preview tab. */
class UiWorkspaceFileTab {
	public var id(default, null):String;
	public final workspace:String;
	public var root(default, null):String;
	public final scope:String;
	public final rootName:String;
	public final path:String;
	public final revision:String;
	public final title:String;
	public final textModel:WorkspaceFileTextModel;
	public final sizeBytes:Int;
	public var preview:Bool;
	public var searchSelection(default, null):Null<TextSelection>;
	public var loading:Bool = false;
	public var loadError:Null<String>;
	public var contentReadyMs:Float = 0;
	public var refreshing:Bool = false;
	public var refreshError:Null<String>;
	public var diskChanged:Bool = false;

	public function new(workspace:String, root:String, scope:String, rootName:String, path:String, revision:String,
			contents:String, sizeBytes:Int, preview:Bool, syntaxes:SyntaxRegistry, editorTheme:Theme) {
		this.workspace = workspace;
		this.root = root;
		this.scope = scope;
		this.rootName = rootName;
		this.path = path;
		this.revision = revision;
		this.textModel = new WorkspaceFileTextModel(path, contents, syntaxes, editorTheme);
		this.sizeBytes = sizeBytes;
		this.preview = preview;
		var slash = path.lastIndexOf("/");
		this.title = slash < 0 ? path : path.substring(slash + 1);
		this.id = "workspace-file:" + scope + ":" + root + ":" + path;
	}

	/** The folder this tab belongs to is now served under another root id (see UiWorkbenchHost.reconcileWorkspaceFiles). */
	public function rekey(root:String):Void {
		this.root = root;
		this.id = "workspace-file:" + scope + ":" + root + ":" + path;
	}

	/** Set the initial editor selection from a search result's UTF-8 coordinates. */
	public function selectSearchMatch(line:Int, byteColumn:Int, byteLength:Int):Void {
		if (line < 0 || byteColumn < 0 || byteLength < 0) return;
		var document = textModel.document();
		if (line >= document.paragraphCount()) return;
		var paragraph = document.paragraphRangeAtIndex(line);
		var lineText = document.sliceCodepoints(paragraph.start, paragraph.end);
		var byteEnd = byteColumn + byteLength;
		if (byteEnd < byteColumn || byteEnd > lineText.byteLength()) return;
		var start = codepointsBeforeByte(lineText, byteColumn), end = codepointsBeforeByte(lineText, byteEnd);
		searchSelection = start == null || end == null ? null
			: new TextSelection(paragraph.start + start, paragraph.start + end);
	}

	/** How many code points the first `bytes` UTF-8 bytes of `text` hold, or null when `bytes` splits one. */
	static function codepointsBeforeByte(text:String, bytes:Int):Null<Int> {
		var count = 0, offset = 0;
		for (code in text.codePoints()) {
			if (offset >= bytes) break;
			offset += code < 0x80 ? 1 : code < 0x800 ? 2 : code < 0x10000 ? 3 : 4;
			count++;
		}
		return offset == bytes ? count : null;
	}

	public function clearSearchSelection():Void searchSelection = null;

	public function dispose():Void textModel.dispose();
}
