package ui;

import haxeon.ui.component.TrackedScope;
import haxeon.ui.core.View;

/**
	A component whose body is kept while its parent describes it with the same `revision` and nothing the body read
	changed; it runs again on its own when something it read does. For a body whose plain inputs (not signals) fit in a
	string, as RetainedView's revision did before haxeon removed it (ae84eddad): TrackedScope alone compares its body
	function, which a parent makes anew in every build.
**/
class RevisionScope extends TrackedScope {
	final revision:String;

	/** A scope keyed `key` that builds `body`, kept while `revision` is unchanged. */
	public function new(key:String, @:escaping body:Void->View, revision:String) {
		super(key, body);
		this.revision = revision;
	}

	override public function inputsEqual(previous:View):Bool {
		if (!(previous is RevisionScope)) return false;
		var other:RevisionScope = cast previous;
		return revision == other.revision;
	}
}
