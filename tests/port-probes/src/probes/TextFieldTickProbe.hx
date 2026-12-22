package probes;

import haxeon.ui.FontCollection;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.semantics.Semantics.AccessibilityRole;
import haxeon.ui.widgets.text.Text;
import haxeon.ui.widgets.text.TextField;

/**
	Open point 1 (trap T1 with D1): a `TextField` whose `onChange` stores the text in a plain field and calls
	`requestFrame()`; a sibling `Text` shows that field. Is the sibling rebuilt in the frame after the keystroke?
**/
class TextFieldTickProbe {
	public static function run(fonts:FontCollection):Void {
		Report.guard(1, "tick", () -> withTick(fonts));
		Report.guard(1, "string key", () -> withStringKey(fonts));
	}

	/** The port's loop: constant key, `requestFrame()` bumps `frameTick`. */
	static function withTick(fonts:FontCollection):Void {
		var text = "";
		var harness:Harness = null;
		harness = new Harness(fonts, function(_) return [
			new TextField(text, function(value) {
				text = value;
				harness.requestFrame();
			}, null, "Query", styleId: "field"),
			new Text("echo:" + text)
		]);
		var root = harness.submit();
		harness.ui.focusWidget(Harness.first(root, AccessibilityRole.TextField).id);
		harness.submit();
		root = harness.submit();
		var builds = harness.rootBuilds;
		harness.ui.text(UiEventKind.TextInput, "a");
		root = harness.submit();
		Report.check(1, "with the tick, the sibling shows the typed text in the next frame",
			Harness.hasText(root, "echo:a"), "sibling=" + Harness.textStartingWith(root, "echo:") + " rootBuilds+="
			+ (harness.rootBuilds - builds));
		harness.ui.text(UiEventKind.TextInput, "b");
		root = harness.submit();
		Report.check(1, "a second keystroke updates the sibling too", Harness.hasText(root, "echo:ab"),
			"sibling=" + Harness.textStartingWith(root, "echo:"));
		harness.dispose();
	}

	/**
		The pre-port loop (control): no tick, the key carries a revision that `onChange` bumps. On the old haxeon this was
		trap T1: the field's pending patch kept the changed key from rebuilding. haxeon main deleted the patch queue
		(87532f049) and builds a root whose inputs changed whole (4904057d8), so another key now shows the text at once.
	**/
	static function withStringKey(fonts:FontCollection):Void {
		var text = "";
		var revision = 0;
		var harness = new Harness(fonts, function(_) return [
			new TextField(text, function(value) {
				text = value;
				revision++;
			}, null, "Query", styleId: "field"),
			new Text("echo:" + text)
		]);
		var root = harness.submitKeyed("k" + revision);
		harness.ui.focusWidget(Harness.first(root, AccessibilityRole.TextField).id);
		harness.submitKeyed("k" + revision);
		root = harness.submitKeyed("k" + revision);
		var builds = harness.rootBuilds;
		harness.ui.text(UiEventKind.TextInput, "a");
		root = harness.submitKeyed("k" + revision);
		var shown = Harness.textStartingWith(root, "echo:");
		Report.check(1, "a changed key rebuilds the root and shows the typed text in that frame (T1 gone: 87532f049, 4904057d8)",
			shown == "echo:a" && harness.rootBuilds > builds, "sibling=" + shown + " rootBuilds+=" + (harness.rootBuilds - builds));
		root = harness.submitKeyed("k" + revision);
		shown = Harness.textStartingWith(root, "echo:");
		Report.info(1, "string key, following idle frame with the same key: sibling=" + shown);
		harness.dispose();
	}
}
