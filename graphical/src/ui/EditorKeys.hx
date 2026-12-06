package ui;

import haxeon.ui.core.UiEvent;
import haxeon.ui.core.UiEvent.UiModifier;
import haxeon.ui.core.UiKey;

/**
 * The keys of the source editor that act on all of its selections. haxeon's TextField used to offer them as
 * onEditorAction and onNavigationIntent; it dropped both (haxeon 75a865ced), so EditorPane reads them in the capture
 * phase, before the field's own single-selection handling.
 */
class EditorKeys {
	/** The editor action `event` asks for, or null. */
	public static function action(event:UiEvent):Null<TextEditorAction> {
		var extend = event.modifiers.contains(UiModifier.Shift);
		var command = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
		return event.key == UiKey.Escape ? TextEditorAction.ClearSelection
			: command && event.key == UiKey.C ? TextEditorAction.Copy
			: command && event.key == UiKey.X ? TextEditorAction.Cut
			: extend && !command && event.key == UiKey.Delete ? TextEditorAction.Cut
			: command && event.key == UiKey.V ? TextEditorAction.Paste
			: event.modifiers.contains(UiModifier.Control) && event.key == UiKey.Insert ? TextEditorAction.Copy
			: extend && event.key == UiKey.Insert ? TextEditorAction.Paste
			: command && event.key == UiKey.Enter ? (extend ? TextEditorAction.InsertLineAbove : TextEditorAction.InsertLineBelow)
			: null;
	}

	/** The navigation `event` asks for, or null; `pageStep` gives the lines a page key moves by, signed. */
	public static function navigation(event:UiEvent, pageStep:Int->Int):Null<TextNavigationIntent> {
		var extend = event.modifiers.contains(UiModifier.Shift);
		var command = event.modifiers.contains(UiModifier.Control) || event.modifiers.contains(UiModifier.Super);
		var macWordNavigation =
			#if (mac || ios)
			event.modifiers.contains(UiModifier.Alt) && !event.modifiers.contains(UiModifier.Control);
			#else
			false;
			#end
		var wordNavigation =
			#if (mac || ios)
			macWordNavigation;
			#else
			event.modifiers.contains(UiModifier.Control);
			#end
		var lineKey = #if (mac || ios) event.modifiers.contains(UiModifier.Super) #else false #end;
		if (command && (event.key == UiKey.Home || event.key == UiKey.End))
			return TextNavigationIntent.DocumentBoundary(event.key == UiKey.End, extend);
		if (lineKey && event.key == UiKey.Up) return TextNavigationIntent.DocumentBoundary(false, extend);
		if (lineKey && event.key == UiKey.Down) return TextNavigationIntent.DocumentBoundary(true, extend);
		return switch event.key {
			case UiKey.Left:
				lineKey ? TextNavigationIntent.LineBoundary(false, extend)
					: wordNavigation ? TextNavigationIntent.Word(-1, extend, macWordNavigation) : TextNavigationIntent.Character(-1, extend);
			case UiKey.Right:
				lineKey ? TextNavigationIntent.LineBoundary(true, extend)
					: wordNavigation ? TextNavigationIntent.Word(1, extend, macWordNavigation) : TextNavigationIntent.Character(1, extend);
			case UiKey.Up: wordNavigation ? TextNavigationIntent.Paragraph(-1, extend, macWordNavigation) : TextNavigationIntent.VisualLine(-1, extend);
			case UiKey.Down: wordNavigation ? TextNavigationIntent.Paragraph(1, extend, macWordNavigation) : TextNavigationIntent.VisualLine(1, extend);
			case UiKey.PageUp: TextNavigationIntent.VisualLine(pageStep(-1), extend);
			case UiKey.PageDown: TextNavigationIntent.VisualLine(pageStep(1), extend);
			case UiKey.Home: TextNavigationIntent.LineBoundary(false, extend);
			case UiKey.End: TextNavigationIntent.LineBoundary(true, extend);
			case _: null;
		};
	}

	/** Ctrl+Alt arrows belong to application navigation, as in the text field: leave them to the command route. */
	public static function applicationNavigation(event:UiEvent):Bool
		return (event.modifiers & (UiModifier.Control | UiModifier.Alt)) == (UiModifier.Control | UiModifier.Alt)
			&& (event.key == UiKey.Left || event.key == UiKey.Right || event.key == UiKey.Up || event.key == UiKey.Down);
}
