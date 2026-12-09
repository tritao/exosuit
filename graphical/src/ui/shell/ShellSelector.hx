package ui.shell;

import ui.shell.Shell;

/** Picks the shell for the window's form factor (ADR 0007). The application re-evaluates it on every resize. */
class ShellSelector {
	/** Shortest side narrower than this, on a touch-primary device, is a phone (keeps PhoneShell when rotated to landscape). */
	public static inline var PHONE_BREAKPOINT:Float = 600.0;

	/**
		`override` is EXOSUIT_FORM_FACTOR: "phone" and "desktop" force a shell. Otherwise a touch-primary device whose
		shortest side (`min(width, height)`) is narrower than the breakpoint stays in PhoneShell even in landscape;
		tablets and unfolded folds (>= 600x600) use DesktopShell.
	**/
	public static function choose(width:Float, touchPrimary:Bool, override:Null<String>, height:Float = 0.0):ShellKind {
		if (override == "phone") return Phone;
		if (override == "desktop") return Desktop;
		var shortest = height > 0.0 ? Math.min(width, height) : width;
		return touchPrimary && shortest < PHONE_BREAKPOINT ? Phone : Desktop;
	}
}
