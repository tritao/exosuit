package ui;

import haxeon.ui.LayoutStyle;
import haxeon.ui.core.BuildContext;
import haxeon.ui.core.RootModifier;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.widgets.controls.Button;

/**
	A button that never takes keyboard focus, so pressing it leaves the terminal focused and the on-screen keyboard
	up. The ordinary Button is focusable, and focus leaving a text input hides the keyboard on a phone. It builds a
	Button with a modifier that makes its root unfocusable: a subclass constructor stands for Button's, which does not
	let it keep the click handler it passes on.
**/
class TouchKeyButton implements View {
	final button:Button;

	public function new(label:String, style:LayoutStyle, @:escaping onClick:Void->Void, key:String, selected:Bool, labelView:View,
			accessibilityLabel:String) {
		button = new Button(label, style, onClick, key, null, null, selected, null, null, null, null, null, labelView, null, null,
			accessibilityLabel);
	}

	public function body(context:BuildContext):ViewRoot {
		var modifier = new RootModifier();
		modifier.focusable = false;
		return context.build(button, modifier);
	}
}
