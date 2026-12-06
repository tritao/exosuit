package ui;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;

/**
 * A component that keeps its body while its `revision` text is the same and nothing the body read has changed: what
 * haxeon's RetainedView did before haxeon main removed it (ae84eddad) for components with honest `inputsEqual`. The
 * revision names the plain inputs the body reads; tracked reads re-run the body on their own.
 */
class RevisionView implements View {
	final key:String;
	final describe:BuildContext->View;
	final revision:String;

	/** A component keyed `key` whose body is `describe`'s view, kept while `revision` is unchanged. */
	public function new(key:String, describe:BuildContext->View, revision:String) {
		if (key == null || key.length == 0 || describe == null) throw "A revision view needs a stable key and a body";
		this.key = key;
		this.describe = describe;
		this.revision = revision == null ? "" : revision;
	}

	public function scopeKey():Null<String> return key;

	public function inputsEqual(previous:View):Bool {
		if (!(previous is RevisionView)) return false;
		var other:RevisionView = cast previous;
		return other.revision == revision;
	}

	public function body(context:BuildContext):ViewRoot {
		var view = describe(context);
		if (view == null) throw 'Revision view "$key" returned no view';
		return view.build(context);
	}
}
