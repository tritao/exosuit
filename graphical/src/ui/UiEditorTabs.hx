package ui;

class UiEditorTabs {
	/** Apply authoritative names to every open view of this workspace's agent resources. */
	public static function syncAgentNames(panes:Array<UiEditorPane>, catalog:workspace.service.WorkspaceAgentProtocol.AgentCatalog):Bool {
		var names:Map<String, String> = [for (record in catalog.records) record.id => record.name];
		var changed = false;
		for (pane in panes) for (item in pane.items) {
			var tab = agent(item);
			if (tab == null || tab.workspaceRoot != catalog.root) continue;
			var name = names.get(tab.resource);
			if (name != null && tab.title != name) {tab.title = name; changed = true;}
		}
		return changed;
	}

	/** The sessions of the workspace at `root` that have a tab. */
	public static function agentResources(panes:Array<UiEditorPane>, root:String):Array<String> {
		var ids = [];
		for (pane in panes) for (item in pane.items) {
			var tab = agent(item);
			if (tab != null && tab.workspaceRoot == root && !StringTools.startsWith(tab.resource, CodexSessionPanel.START_FAILED_PREFIX)) ids.push(tab.resource);
		}
		return ids;
	}

	public static function document(tab:UiEditorTab):Null<UiDocumentView>
		return switch tab {
			case Document(view): view;
			case Settings(_), SmartLog(_), Terminal(_), Agent(_), WorkspaceFile(_), Image(_), MarkdownPreview(_), UnsupportedFile(_): null;
		};

	public static function settings(tab:UiEditorTab):Null<UiSettingsTab>
		return switch tab { case Settings(value): value; case _: null; };

	public static function smartLog(tab:UiEditorTab):Null<UiSmartLogTab>
		return switch tab { case SmartLog(value): value; case _: null; };

	public static function unsupportedFile(tab:UiEditorTab):Null<UiUnsupportedFileTab>
		return switch tab { case UnsupportedFile(value): value; case _: null; };

	public static function image(tab:UiEditorTab):Null<UiImageTab>
		return switch tab { case Image(value): value; case _: null; };

	public static function markdownPreview(tab:UiEditorTab):Null<UiMarkdownPreviewTab>
		return switch tab { case MarkdownPreview(value): value; case _: null; };

	public static function workspaceFile(tab:UiEditorTab):Null<UiWorkspaceFileTab>
		return switch tab {
			case WorkspaceFile(value): value;
			case _: null;
		};

	public static function agent(tab:UiEditorTab):Null<UiAgentTab>
		return switch tab {
			case Agent(value): value;
			case _: null;
		};

	public static function terminal(tab:UiEditorTab):Null<UiTerminalTab>
		return switch tab {
			case Settings(_), SmartLog(_), Document(_), Agent(_), WorkspaceFile(_), Image(_), MarkdownPreview(_), UnsupportedFile(_): null;
			case Terminal(value): value;
		};

	/** Full path of a file-backed editor tab (document, diff, workspace file, image, markdown preview, unsupported file), or null. */
	public static function filePath(tab:Null<UiEditorTab>):Null<String> {
		if (tab == null) return null;
		var path:Null<String> = switch tab {
			case Document(view):
				view.diffDocument != null && view.diffDocument.path != null && view.diffDocument.path.length > 0
					? view.diffDocument.path : view.document.path;
			case WorkspaceFile(file):
				file.root != null && file.root.length > 0 && file.path != null && file.path.length > 0 && !haxe.io.Path.isAbsolute(file.path)
					? haxe.io.Path.join([file.root, file.path]) : file.path;
			case Image(image): image.path;
			case MarkdownPreview(preview):
				preview.document != null ? preview.document.path
					: (preview.workspaceFile != null ? filePath(UiEditorTab.WorkspaceFile(preview.workspaceFile)) : null);
			case UnsupportedFile(unsupported): unsupported.file.path;
			case Settings(_), SmartLog(_), Terminal(_), Agent(_): null;
		};
		return path != null && path.length > 0 ? path : null;
	}

	public static function key(tab:UiEditorTab):String
		return switch tab {
			case Document(view): view.diffDocument == null ? "doc:" + view.document.id :
				view.sideBySideDiff ? view.diffDocument.id + ":" + (view.sideBySideLabel == null ? Std.string(view.id) : view.sideBySideLabel) : view.diffDocument.id;
			case Image(value): value.id;
			case MarkdownPreview(value): value.id;
			case UnsupportedFile(value): value.id;
			case Terminal(value): "terminal:" + value.id;
			case Agent(value): "agent:" + value.id;
			case WorkspaceFile(value): value.id;
			case Settings(_): UiSettingsTab.KEY;
			case SmartLog(_): UiSmartLogTab.KEY;
		};

	public static function dispose(tab:UiEditorTab):Void
		switch tab {
			case Document(view):
				view.dispose();
			case Terminal(value):
				value.dispose();
			case Image(value):
				value.dispose();
			case MarkdownPreview(value):
				value.dispose();
			case WorkspaceFile(value):
				value.dispose();
			case Settings(value): value.onClosed();
			case SmartLog(value): value.onClosed();
			case Agent(_), UnsupportedFile(_):
		}
}
