package ui;

import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.*;
import haxeon.ui.core.Command.CommandContext;
import haxeon.ui.properties.*;
import haxeon.ui.properties.PropertyEditorRegistry.PropertyEditorExtension;
import haxeon.ui.widgets.Keyed;
import haxeon.ui.widgets.controls.*;
import haxeon.ui.widgets.controls.Select.SelectOption;
import haxeon.ui.widgets.layout.*;
import haxeon.ui.widgets.text.Text;

/** Model selection and live loading controls share one inspector row. Its value is the chosen option's key. */
class SettingsModelEditor implements PropertyEditorExtension {
	public static inline var TYPE = "exosuit.codex-model";
	final status:Void->SettingsModelPickerState;
	public function new(status:Void->SettingsModelPickerState) this.status = status;
	public function typeId():String return TYPE;
	public function same(first:Dynamic, second:Dynamic):Bool return first == second;
	public function display(value:Dynamic):String return Std.string(value);
	public function editableText(value:Dynamic):String return Std.string(value);
	public function parse(text:String):Null<Dynamic> return text;
	public function validate(context:CommandContext, descriptor:PropertyDescriptor, value:Dynamic):Null<String>
		return Std.isOfType(value, String) && descriptor.option(cast value) != null ? null : "Choose an available model";
	public function build(descriptor:PropertyDescriptor, value:PropertyValue,
		context:BuildContext, enabled:Bool, @:escaping apply:PropertyValue->Void):View {
		var selected = switch value { case Custom(_, data): Std.string(data); default: "model-default"; };
		var state = status();
		var options = [for (option in descriptor.options) new SelectOption(option.key, option.label, option.key)];
		var pickerStyle = new LayoutStyle(); pickerStyle.width = LayoutAxis.grow();
		var picker = new Select(options, selected, choice -> apply(Custom(TYPE, choice)), pickerStyle, enabled,
			descriptor.label);
		var children:Array<Keyed> = [new Keyed("picker", picker)];
		var actions:Array<Keyed> = [];
		function action(id:String, label:String, callback:Void->Void):Void {
			actions.push(new Keyed(id, new Button(label, null, callback, enabled && !state.loading)));
		}
		action("refresh", "Refresh models", state.refresh);
		if (state.hasMore && state.error == null) action("more", "More models", state.more);
		if (state.error != null) action("retry", "Retry", state.retry);
		var style = new LayoutStyle(); style.width = LayoutAxis.grow(); style.childGap = 4;
		children.push(new Keyed("actions", new Row(actions, style)));
		if (state.loading || state.error != null) children.push(new Keyed("status", new Text(
			state.loading ? "Loading Codex models…" : state.error, style, null,
			TextStyleOverride.paragraph(haxeon.ui.TextStyle.TextWrap.WordCharacter))));
		return new Column(children, style);
	}
}
