package ui;

import haxeon.ui.core.BuildContext;
import haxeon.ui.core.Component;
import haxeon.ui.core.Handler;
import haxeon.ui.core.Key;
import haxeon.ui.core.View;
import haxeon.ui.core.ViewRoot;
import haxeon.ui.style.StyleType;

/**
	A component whose body is kept while its parent describes it with the same `revision` and nothing the body read
	changed; it runs again on its own when something it read does. For a body whose plain inputs (not signals) fit in a
	string, as RetainedView's revision did before haxeon removed it (ae84eddad): TrackedScope alone compares its body
	function, which a parent makes anew in every build.
**/
struct RevisionScope implements View implements Equatable {
	public static final Kind = StyleType("revision-scope");

	final key:Key;
	final scope:RevisionBody;

	/** A scope keyed `key` that builds `body`, kept while `revision` is unchanged. */
	public function new(key:String, @:escaping body:Void->View, revision:String) {
		if (key == null || key.isEmpty() || body == null) throw Exception("A revision scope needs a key and body");
		this.key = Key(key);
		scope = RevisionBody(body, revision);
	}

	public function build(context:BuildContext):ViewRoot
		return context.buildKeyed(key, scope);
}

private struct RevisionBody implements Component implements Equatable {
	final describeView:Handler<Void->View>;
	final revision:String;

	public function new(@:escaping body:Void->View, revision:String) {
		describeView = Handler(body);
		this.revision = revision;
	}

	public function kind():StyleType return RevisionScope.Kind;

	public function body(context:BuildContext):ViewRoot {
		var result = describeView.call();
		if (result == null) throw Exception("A revision scope returned no view");
		return result.build(context);
	}
}
