package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.core.View;
import haxeon.ui.properties.PropertyDescriptor;
import haxeon.ui.properties.PropertyValue;
import haxeon.ui.properties.PropertyEditorRegistry.PropertyEditorExtension;
import haxeon.ui.widgets.KeyedView;
import haxeon.ui.widgets.controls.Button;
import haxeon.ui.widgets.layout.Column;
import haxeon.ui.widgets.text.TextField;
import platform.HostFileDialogs;

/** Font chooser uses the same validation and mutation callback as typed paths. Its value is the path. */
class SettingsPathEditor implements PropertyEditorExtension {
	public static inline var TYPE = "exosuit.font-path";
	/** Text typed into the path field since the saved path last changed (ExosuitSettingsPanel clears it); the font preview shows it. */
	public final previewPath = new std.reactive.Signal<Null<String>>(null);
	final dialogs:Null<HostFileDialogs>;
	public function new(dialogs:Null<HostFileDialogs>) this.dialogs = dialogs;
	public function typeId():String return TYPE;
	public function same(first:Dynamic, second:Dynamic):Bool return first == second;
	public function display(value:Dynamic):String return Std.string(value);
	public function editableText(value:Dynamic):String return Std.string(value);
	public function parse(text:String):Null<Dynamic> return text;
	public function validate(context:CommandContext, descriptor:PropertyDescriptor, value:Dynamic):Null<String>
		return Std.isOfType(value, String) ? null : "A font path is required";
	public function build(key:String, descriptor:PropertyDescriptor, value:PropertyValue,
		context:BuildContext, enabled:Bool, apply:PropertyValue->Void):View {
		var path = switch value { case Custom(_, data): Std.string(data); default: ""; };
		var style = new LayoutStyle(); style.width = LayoutAxis.grow(); style.childGap = 4;
		var field = new TextField(key + ":path", path, function(text) previewPath.update(text), style, descriptor.label);
		field.enabled = enabled;
		field.onSubmit = text -> apply(Custom(TYPE, text));
		var children = [new KeyedView("path", field)];
		var chooser = dialogs;
		if (chooser != null) {
			var browse = new Button("Choose font…", null, function() {
				chooser.openFile(function(accepted, paths) {
					if (accepted && paths.length > 0) apply(Custom(TYPE, paths[0]));
				}, "Choose font", path);
			}, key + ":browse", enabled);
			children.push(new KeyedView("browse", browse));
		}
		return new Column(key, children, style);
	}
}
