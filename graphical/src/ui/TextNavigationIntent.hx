package ui;

/**
 * Keyboard navigation EditorPane applies to every selection when the editor holds more than one. haxeon's text field
 * moves only its primary selection, so EditorPane reads these keys before the field does (EditorKeys).
 */
enum TextNavigationIntent {
	Character(direction:Int, extend:Bool);
	Word(direction:Int, extend:Bool, macStyle:Bool);
	Paragraph(direction:Int, extend:Bool, macStyle:Bool);
	VisualLine(direction:Int, extend:Bool);
	LineBoundary(end:Bool, extend:Bool);
	DocumentBoundary(end:Bool, extend:Bool);
}
