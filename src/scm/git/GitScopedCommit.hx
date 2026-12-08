package scm.git;

import haxe.io.Bytes;
import scm.ScmError;
import scm.ScmFolderScope;
import scm.ScmJob;
import scm.ScmJobResult;
import sys.FileSystem;
import sys.io.File;

/**
	A commit that may only change paths under repository-relative folders (ScmOperation.ScopedCommit).

	It snapshots the index with `write-tree`, compares that tree with every parent the new commit gets (HEAD, or with
	amend HEAD's own parents, so an amended merge is compared with each side), and refuses when a path outside the
	folders differs, submodules included. Without signing or a non-default `commit.cleanup` setting it runs Git's commit
	hooks (`pre-commit`, `prepare-commit-msg`, `commit-msg`, `post-commit`, and `post-rewrite` on amend) directly via
	`git hook run` on the atomic path (Git 2.36+, or Git 2.40+ when `post-rewrite` needs `--to-stdin`), re-snapshots and
	re-checks the tree after `pre-commit`, then commits that exact tree with `commit-tree` and moves HEAD with
	`update-ref` against the HEAD it started from (the zero id on an unborn branch), so nothing staged meanwhile can
	enter and a HEAD that moved fails the commit. With `commit.gpgsign`, a non-default `commit.cleanup` setting, or
	commit hooks when the probed Git version cannot run them directly, it runs `git commit` right after the check
	instead. It refuses to commit while a merge, cherry-pick, revert or rebase is in progress, since the commit would
	drop that operation's state.
**/
class GitScopedCommit {
	static final COMMIT_HOOKS:Array<String> = ["pre-commit", "prepare-commit-msg", "commit-msg", "post-commit"];
	/** The error code while another operation is in progress; the UI says how to finish it. */
	public static inline final OPERATION_IN_PROGRESS:String = "operation_in_progress";
	static final OPERATION_STATE:Array<String> = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"];
	static final OPERATION_NAMES:Array<String> = ["A merge", "A cherry-pick", "A revert", "A rebase", "A rebase"];
	static var nextTempId:Int = 0;

	final process:GitProcess;
	final root:String;
	final generation:Int;
	final message:String;
	final amend:Bool;
	final folders:Array<String>;
	final ignoreCase:Bool;
	final complete:(Null<String>, Null<ScmError>)->Void;
	var child:Null<ScmJob<GitCommandResult>>;
	var done:Bool = false;
	var head:Null<String>;
	var tree:String = "";
	var parents:Array<String> = [];
	var hooksDir:String = "";
	var commitEditMsgPath:String = "";
	var postRewriteFile:Null<String> = null;
	/** Runs after the tree passed the check and before the commit is written; tests use it to race the commit. */
	final afterCheck:Null<Void->Void>;

	/** `complete` gets the result message, or the error that stopped the commit. */
	public function new(process:GitProcess, root:String, generation:Int, message:String, amend:Bool, folders:Array<String>,
			ignoreCase:Bool, complete:(Null<String>, Null<ScmError>)->Void, ?afterCheck:Void->Void) {
		this.process = process; this.root = root; this.generation = generation; this.message = message; this.amend = amend;
		this.folders = folders; this.ignoreCase = ignoreCase; this.complete = complete; this.afterCheck = afterCheck;
	}

	public function start():Void {
		if (StringTools.trim(message).length == 0) return fail("empty_commit_message", "Commit message cannot be empty");
		if (folders.length == 0) return fail("outside_folder", "No folder to commit");
		for (folder in folders) if (!ScmFolderScope.plain(folder) || !StringTools.endsWith(folder, "/"))
			return fail("outside_folder", folder + " is not a plain repository folder");
		var arguments = ["rev-parse"];
		for (name in OPERATION_STATE) { arguments.push("--git-path"); arguments.push(name); }
		arguments.push("--git-path"); arguments.push("hooks");
		arguments.push("--git-path"); arguments.push("COMMIT_EDITMSG");
		run(arguments, null, function(output) {
			var paths = StringTools.replace(output.toString(), "\r", "").split("\n");
			for (index in 0...OPERATION_STATE.length) {
				var path = index < paths.length ? resolveGitPath(paths[index]) : "";
				if (path.length == 0) continue;
				if (FileSystem.exists(path))
					return fail(OPERATION_IN_PROGRESS, OPERATION_NAMES[index] + " is in progress, so this folder's changes cannot be committed on their own.");
			}
			var hooksIndex = OPERATION_STATE.length;
			hooksDir = hooksIndex < paths.length ? resolveGitPath(paths[hooksIndex]) : "";
			commitEditMsgPath = hooksIndex + 1 < paths.length ? resolveGitPath(paths[hooksIndex + 1]) : "";
			readHead();
		});
	}

	function resolveGitPath(raw:String):String {
		var path = StringTools.trim(raw);
		if (path.length == 0) return "";
		path = StringTools.replace(path, "\\", "/");
		return haxe.io.Path.isAbsolute(path) ? path : root + "/" + path;
	}

	function hasHook(name:String):Bool
		return hooksDir.length > 0 && FileSystem.exists(hooksDir + "/" + name);

	function hasAnyHook():Bool {
		for (name in COMMIT_HOOKS) if (hasHook(name)) return true;
		return amend && hasHook("post-rewrite");
	}

	function canRunHooks():Bool
		return process.version != null && process.version.supportsHookRun();

	function canRunStdinHooks():Bool
		return process.version != null && process.version.supportsHookRunStdin();

	function needsPorcelainForHooks():Bool {
		if (amend && hasHook("post-rewrite") && !canRunStdinHooks()) return true;
		return hasAnyHook() && !canRunHooks();
	}

	function readHead():Void {
		// A missing HEAD is an unborn branch: a first commit has no parents and there is nothing to amend.
		git(["rev-parse", "--verify", "--quiet", "HEAD"], null, function(result) {
			var value = result.value;
			head = result.error == null && value != null ? StringTools.trim(value.stdout.toString()) : null;
			var current = head;
			if (current == null || current.length == 0) {
				head = null;
				if (amend) return fail("nothing_to_amend", "There is no commit to amend yet on this branch");
				parents = [];
				writeTree(true);
			} else if (!amend) {
				parents = [current];
				writeTree(true);
			} else run(["rev-parse", current + "^@"], null, function(output) {
				parents = [for (line in output.toString().split("\n")) if (StringTools.trim(line).length > 0) StringTools.trim(line)];
				writeTree(true);
			});
		});
	}

	public function cancel():Void {
		done = true;
		var running = child;
		child = null;
		if (running != null) running.cancel();
		cleanupTempFiles();
	}

	function writeTree(allowPreCommit:Bool):Void run(["write-tree"], null, function(output) {
		tree = StringTools.trim(output.toString());
		checkParents(0, [], allowPreCommit);
	});

	/** Collects the paths in which the tree differs from each parent, then checks them against the folders. */
	function checkParents(index:Int, changed:Array<String>, allowPreCommit:Bool):Void {
		if (index < parents.length) {
			run(["diff-tree", "-r", "-z", "--name-only", "--no-renames", "--ignore-submodules=none", parents[index], tree], null, function(output) {
				for (name in GitScopedCommit.names(output)) changed.push(name);
				checkParents(index + 1, changed, allowPreCommit);
			});
			return;
		}
		if (parents.length == 0) {
			run(["ls-tree", "-r", "-z", "--name-only", "--full-tree", tree], null, output -> checked(GitScopedCommit.names(output), allowPreCommit));
			return;
		}
		checked(changed, allowPreCommit);
	}

	function checked(changed:Array<String>, allowPreCommit:Bool):Void {
		if (!amend && changed.length == 0) return fail("nothing_staged", "There are no staged changes to commit");
		var outside = ScmFolderScope.outside(changed, folders, ignoreCase);
		if (outside.length > 0) {
			var what = amend ? "Changes in the commit being amended" : "Staged changes";
			return fail(ScmFolderScope.OUTSIDE_FOLDER, ScmFolderScope.refusal(what, outside, folders));
		}
		if (!allowPreCommit) {
			afterTreeChecked();
			return;
		}
		usesCommitCommand(function(porcelain) {
			if (porcelain) {
				var seam = afterCheck;
				if (seam != null) seam();
				commitCommand();
				return;
			}
			if (hasHook("pre-commit")) {
				// Run pre-commit on the atomic path, then re-snapshot and re-check the tree so a hook's formatting inside
				// the folders enters the commit while any file staged outside the folders is still refused.
				run(["hook", "run", "--ignore-missing", "pre-commit"], null, _ -> writeTree(false));
				return;
			}
			afterTreeChecked();
		});
	}

	function afterTreeChecked():Void {
		var seam = afterCheck;
		if (seam != null) seam();
		prepareMessage(commitTree);
	}

	/** Whether signing, a non-default message cleanup setting, or hooks unsupported on this Git version need `git commit`. */
	function usesCommitCommand(next:Bool->Void):Void {
		git(["config", "--type=bool", "--get", "commit.gpgsign"], null, function(signing) {
			var value = signing.value;
			if (signing.error == null && value != null && StringTools.trim(value.stdout.toString()) == "true") return next(true);
			git(["config", "--get", "commit.cleanup"], null, function(cleanup) {
				var mode = cleanup.value;
				if (cleanup.error == null && mode != null && StringTools.trim(mode.stdout.toString()) != "default") return next(true);
				next(needsPorcelainForHooks());
			});
		});
	}

	function prepareMessage(next:String->Void):Void {
		var runPrepare = hasHook("prepare-commit-msg");
		var runCommitMsg = hasHook("commit-msg");
		if (!runPrepare && !runCommitMsg) {
			next(message);
			return;
		}
		if (commitEditMsgPath.length == 0) return fail("operation_failed", "Git did not return a commit message path");
		var initialMessage = StringTools.endsWith(message, "\n") ? message : message + "\n";
		try File.saveContent(commitEditMsgPath, initialMessage) catch (failure:Dynamic) {
			return fail("operation_failed", "Could not write commit message for Git hook: " + Std.string(failure));
		}
		function readResult():Void {
			try next(File.getContent(commitEditMsgPath)) catch (failure:Dynamic) {
				fail("operation_failed", "Could not read commit message after Git hook: " + Std.string(failure));
			}
		}
		function maybeCommitMsg():Void {
			if (!runCommitMsg) { readResult(); return; }
			run(["hook", "run", "--ignore-missing", "commit-msg", "--", commitEditMsgPath], null, _ -> readResult());
		}
		if (runPrepare)
			run(["hook", "run", "--ignore-missing", "prepare-commit-msg", "--", commitEditMsgPath, "message"], null, _ -> maybeCommitMsg());
		else maybeCommitMsg();
	}

	function commitCommand():Void {
		var arguments = ["commit", "--file=-"];
		if (amend) arguments.insert(1, "--amend");
		run(arguments, Bytes.ofString(message), _ -> succeed());
	}

	function commitTree(rawMessage:String):Void {
		run(["stripspace"], Bytes.ofString(rawMessage), function(cleaned) {
			var text = cleaned.toString();
			if (StringTools.trim(text).length == 0) return fail("empty_commit_message", "Commit message cannot be empty");
			var arguments = ["commit-tree", tree];
			for (parent in parents) { arguments.push("-p"); arguments.push(parent); }
			arguments.push("-F"); arguments.push("-");
			function write(environment:Null<Map<String, String>>):Void run(arguments, Bytes.ofString(text), function(created) {
				var commit = StringTools.trim(created.toString()), subject = text.split("\n")[0];
				var reason = (amend ? "commit (amend): " : head == null ? "commit (initial): " : "commit: ") + subject;
				var previous = head;
				// On an unborn branch the zero id (as long as the tree id: SHA-1 or SHA-256) says HEAD must not exist yet.
				var expected = previous == null ? StringTools.lpad("", "0", tree.length) : previous;
				git(["update-ref", "-m", reason, "HEAD", commit, expected], null, function(moved) {
					var error = moved.error;
					if (error != null) return fail("head_moved",
						"The branch changed while committing, so nothing was committed. Refresh and try again. (" + error.message + ")",
						error.exitCode);
					runPostHooks(previous, commit);
				});
			}, environment);
			if (!amend) { write(null); return; }
			// An amended commit keeps its author, as `git commit --amend` does, read from the raw commit so log settings
			// (signatures, output encoding) cannot change it.
			var amended = head;
			if (amended == null) return fail("nothing_to_amend", "There is no commit to amend yet on this branch");
			run(["cat-file", "commit", amended], null, function(output) {
				var author = authorOf(output.toString());
				if (author == null) return fail("operation_failed", "Git did not return the author of the commit being amended");
				write(author);
			});
		});
	}

	/** Post-commit and post-rewrite hooks run after HEAD moves (in standard Git order); their exit code never fails an already-created commit. */
	function runPostHooks(previous:Null<String>, commit:String):Void {
		function maybePostRewrite():Void {
			if (amend && previous != null && hasHook("post-rewrite") && canRunStdinHooks() && commitEditMsgPath.length > 0) {
				var suffix = Sys.getPid() + "-" + (++nextTempId) + "-" + Std.string(Std.int((Sys.time() * 1000) % 1000000000));
				var rewriteFile = commitEditMsgPath + ".post-rewrite." + suffix;
				try {
					File.saveContent(rewriteFile, previous + " " + commit + "\n");
					postRewriteFile = rewriteFile;
					git(["hook", "run", "--ignore-missing", "--to-stdin=" + rewriteFile, "post-rewrite", "--", "amend"], null, function(_) {
						cleanupTempFiles();
						succeed();
					});
					return;
				} catch (_:Dynamic) {
					cleanupTempFiles();
				}
			}
			succeed();
		}
		if (!hasHook("post-commit")) {
			maybePostRewrite();
			return;
		}
		git(["hook", "run", "--ignore-missing", "post-commit"], null, _ -> maybePostRewrite());
	}

	function cleanupTempFiles():Void {
		var file = postRewriteFile;
		postRewriteFile = null;
		if (file != null) try FileSystem.deleteFile(file) catch (_:Dynamic) {}
	}

	/** GIT_AUTHOR_* from a raw commit's `author Name <email> 1700000000 +0100` header line. */
	public static function authorOf(commit:String):Null<Map<String, String>> {
		for (line in commit.split("\n")) {
			if (line == "") break;
			if (!StringTools.startsWith(line, "author ")) continue;
			var open = line.indexOf(" <"), close = line.lastIndexOf("> ");
			if (open < 0 || close < open) return null;
			return ["GIT_AUTHOR_NAME" => line.substring(7, open), "GIT_AUTHOR_EMAIL" => line.substring(open + 2, close),
				"GIT_AUTHOR_DATE" => StringTools.trim(line.substring(close + 2))];
		}
		return null;
	}

	function succeed():Void {
		if (done) return;
		done = true;
		cleanupTempFiles();
		complete(amend ? "Amended commit" : "Created commit", null);
	}

	function fail(code:String, message:String, ?exitCode:Int):Void {
		if (done) return;
		done = true;
		cleanupTempFiles();
		complete(null, new ScmError(code, message, false, exitCode));
	}

	/** Runs Git and passes its stdout on, or fails the commit with Git's error. */
	function run(arguments:Array<String>, input:Null<Bytes>, next:Bytes->Void, ?environment:Map<String, String>):Void {
		git(arguments, input, function(result) {
			var value = result.value, error = result.error;
			if (error != null) return fail(error.code, error.message, error.exitCode);
			if (value == null) return fail("operation_failed", "Git returned nothing for " + arguments[0]);
			next(value.stdout);
		}, environment);
	}

	function git(arguments:Array<String>, input:Null<Bytes>, next:ScmJobResult<GitCommandResult>->Void, ?environment:Map<String, String>):Void {
		if (done) return;
		child = process.run(arguments, root, generation, function(result) { if (!done) next(result); }, false, false,
			GitProcess.DEFAULT_MAX_STDOUT, [], input, environment);
	}

	/** The non-empty names in Git's `-z` output, decoded one at a time so a NUL never reaches a string. */
	public static function names(bytes:Bytes):Array<String> {
		var result:Array<String> = [], start = 0;
		for (index in 0...bytes.length + 1) if (index == bytes.length || bytes.get(index) == 0) {
			if (index > start) result.push(bytes.getString(start, index - start));
			start = index + 1;
		}
		return result;
	}
}
