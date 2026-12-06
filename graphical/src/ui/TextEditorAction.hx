package ui;

/** Editor actions the source editor's keys ask for and its document view performs on every selection (EditorKeys). */
enum TextEditorAction {
	Copy;
	Cut;
	Paste;
	ClearSelection;
	InsertLineAbove;
	InsertLineBelow;
}
