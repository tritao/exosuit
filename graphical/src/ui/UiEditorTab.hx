package ui;

/** One editor-group tab, with content-specific state and lifecycle. */
enum UiEditorTab {
	Settings(settings:UiSettingsTab);
	SmartLog(smartLog:UiSmartLogTab);
	Document(view:UiDocumentView);
	Image(image:UiImageTab);
	MarkdownPreview(preview:UiMarkdownPreviewTab);
	UnsupportedFile(file:UiUnsupportedFileTab);
	Terminal(terminal:UiTerminalTab);
 Agent(agent:UiAgentTab);
	WorkspaceFile(file:UiWorkspaceFileTab);
}
