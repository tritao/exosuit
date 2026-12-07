package ui;

/**
	Follows the Workbench selection into the current scope (see AgentScope.resolve) and keeps it between frames. The
	directory is normalized through the file system once per new spelling, not on every frame.
**/
class AgentScopeTracker {
	final normalize:String->String;
	/** The last scope, its directory normalized; also the fallback when the selection has no group. */
	var current:Null<AgentScope>;
	/** The scope directory as the Workbench service spells it, and that same path normalized by `normalize`. */
	var serviceDirectory:String = "";
	var normalizedDirectory:String = "";
	/**
		What the last answer was resolved from: the model and its revision, the selected row and the scope before it. The
		panel asks on every frame; while none of them changed the answer is the same, so it is not worked out (and
		allocated) again. A scope that stays as it was is kept by identity, so this holds from a selection's second frame.
	**/
	var resolvedModel:Null<WorkbenchTreeModel>;
	var resolvedRevision:Int = -1;
	var resolvedKey:Null<String>;
	var resolvedFrom:Null<AgentScope>;

	/** `normalize` may throw for a folder that is gone; the service's spelling is kept then. */
	public function new(normalize:String->String) this.normalize = normalize;

	public function resolve(model:WorkbenchTreeModel, selectedKey:Null<String>):Null<AgentScope> {
		var revision = model.revision();
		if (model == resolvedModel && revision == resolvedRevision && selectedKey == resolvedKey && current == resolvedFrom) return current;
		current = resolveAgain(model, selectedKey);
		resolvedModel = model; resolvedRevision = revision; resolvedKey = selectedKey; resolvedFrom = current;
		return current;
	}

	function resolveAgain(model:WorkbenchTreeModel, selectedKey:Null<String>):Null<AgentScope> {
		// `current` carries the normalized directory, which never compares with the service's; resolve against that.
		var previous = current == null ? null : current.withDirectory(serviceDirectory);
		var next = AgentScope.resolve(model, selectedKey, previous);
		if (next == null) {
			current = null;
			return null;
		}
		if (next.directory != serviceDirectory) {
			serviceDirectory = next.directory;
			normalizedDirectory = try normalize(next.directory) catch (_:Dynamic) next.directory;
		}
		var scoped = next.withDirectory(normalizedDirectory);
		if (!scoped.equals(current)) current = scoped;
		return current;
	}

	/** Forget the last scope, e.g. when the Workbench service detaches. */
	public function reset():Void {
		current = null; serviceDirectory = ""; normalizedDirectory = "";
		resolvedModel = null; resolvedRevision = -1; resolvedKey = null; resolvedFrom = null;
	}
}
