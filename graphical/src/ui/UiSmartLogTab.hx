package ui;

import haxeon.ui.core.View;

/** Dedicated full-pane SmartLog workbench tab. */
class UiSmartLogTab {
	public static inline var KEY = "smartlog";
	public var content:String->View;
	public var onClosed:Void->Void;

	public function new(content:String->View, ?onClosed:Void->Void) {
		this.content = content;
		this.onClosed = onClosed == null ? function() {} : onClosed;
	}
}
