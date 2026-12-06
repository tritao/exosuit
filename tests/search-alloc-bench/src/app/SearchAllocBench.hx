package app;

import search.SearchOptions;
import search.WorkspaceSearch;
import search.WorkspaceSearchJob;
import workspace.ProjectNode;

/** Runs the workspace search job over ROOT for each query, in this process: GC bytes allocated and seconds per search. */
class SearchAllocBench {
	static final EXCLUDED = [".git", ".hg", ".svn", ".devstack", ".pragtical", "build", "out", "node_modules"];

	static function collect(directory:String, into:Array<ProjectNode>):Void {
		for (name in sys.FileSystem.readDirectory(directory)) {
			if (EXCLUDED.indexOf(name) >= 0) continue;
			var path = directory + "/" + name;
			if (sys.FileSystem.isDirectory(path)) collect(path, into);
			else into.push(new ProjectNode(name, path, false, 0));
		}
	}

	static function main():Void {
		var args = Sys.args(), root = args[0];
		var files:Array<ProjectNode> = [];
		collect(root, files);
		var workspace = new workspace.Workspace(new syntax.SyntaxRegistry());
		var owner = new WorkspaceSearch(workspace, new jobs.JobScheduler(), () -> {});
		Sys.println('files ${files.length}');
		for (round in 0...3)
			for (query in args.slice(1)) {
				owner.request(query, new SearchOptions(), 10000);
				var job = new WorkspaceSearchJob(owner, owner.generation, workspace, query, new SearchOptions(), 10000, files);
				var before = hl.Gc.totalAllocated(), started = Sys.time();
				while (!job.step()) {}
				Sys.println('round $round $query: ${Math.round((hl.Gc.totalAllocated() - before) / 1048576)} MB, ${Math.round((Sys.time() - started) * 10) / 10} s, ${owner.results.length} matches');
			}
	}
}
