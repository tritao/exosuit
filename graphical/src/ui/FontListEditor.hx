package ui;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.core.View;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyEditorRegistry.PropertyEditorExtension;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.properties.StructuredPropertyEditor.ListPropertyEditor;

/**
	The fallback fonts' list editor: haxeon's list editor under a type of its own, so only this list's Add chooses font
	files (`list.chooseItems`). haxeon main's ListPropertyEditor takes no type id (55f8d110c), so this one passes values
	to it as the list type's and gives its edits back as its own.
**/
class FontListEditor implements PropertyEditorExtension {
	public static inline var TYPE = "exosuit.font-list";
	/** The editor that draws and stages the list. */
	public final list = new ListPropertyEditor();

	public function new() {}
	public function typeId():String return TYPE;
	public function same(first:Dynamic, second:Dynamic):Bool return list.same(first, second);
	public function display(value:Dynamic):String return list.display(value);
	public function editableText(value:Dynamic):String return list.editableText(value);
	public function parse(text:String):Null<Dynamic> return list.parse(text);
	public function validate(context:CommandContext, descriptor:PropertyDescriptor, value:Dynamic):Null<String>
		return list.validate(context, descriptor, value);

	public function build(key:String, descriptor:PropertyDescriptor, value:PropertyValue, context:BuildContext, enabled:Bool,
			apply:PropertyValue->Void):View
		return list.build(key, descriptor, retyped(value, ListPropertyEditor.TYPE), context, enabled,
			function(edited) apply(retyped(edited, TYPE)));

	static function retyped(value:PropertyValue, typeId:String):PropertyValue
		return switch value {
			case Custom(_, data): PropertyValue.Custom(typeId, data);
			default: value;
		};
}
