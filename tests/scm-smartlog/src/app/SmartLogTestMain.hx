package app;

import jobs.JobScheduler;
import process.ProcessManager;
import scm.ScmJobResult;
import scm.smartlog.GitSmartLogReader;
import scm.smartlog.SmartLogGraphLayout;
import scm.smartlog.SmartLogGraphLayout.SmartLogRowKind;
import scm.smartlog.SmartLogModels;
import scm.smartlog.SmartLogPatchParser;
import sys.FileSystem;
import sys.io.File;
import sys.io.Process;

class SmartLogTestMain {
	static function require(cond:Bool, msg:String):Void {
		if (!cond) throw "ASSERTION FAILED: " + msg;
	}

	static function main():Void {
		testGraphLayoutEmpty();
		testGraphLayoutBottomToTopAndElision();
		testGraphLayoutForkAndHeadPriority();
		testPatchParserAndPreParsedLines();
		testGitSmartLogReaderEndToEnd();
		Sys.println("SmartLog tests passed.");
	}

	static function mkCommit(hash:String, parents:Array<String>, subject:String, ts:Int, isPublic:Bool, isHead:Bool = false):SmartLogCommit {
		return new SmartLogCommit(hash, hash.substr(0, 7), parents, subject, "", "tester", ts, isPublic, isHead, []);
	}

	static function testGraphLayoutEmpty():Void {
		var clean = SmartLogGraphLayout.build([], null, null);
		require(clean.rows.length == 0, "empty repo with clean wc should produce 0 rows");

		var dirty = SmartLogGraphLayout.build([], null, new SmartLogWorkingCopySummary(0, 0, 2, 0));
		require(dirty.rows.length == 1, "unborn repo with untracked files should show WorkingCopy row");
		switch dirty.rows[0].kind {
			case WorkingCopy(h, s):
				require(h == null, "unborn wc headHash should be null");
				require(s.untracked == 2, "unborn wc untracked count mismatch");
			case _:
				throw "expected WorkingCopy row";
		}
	}

	static function testGraphLayoutBottomToTopAndElision():Void {
		var pOld = mkCommit("0000001aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", [], "old trunk", 100, true);
		var pNew = mkCommit("0000003aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", ["0000002aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"], "new trunk", 300, true);
		var d1 = mkCommit("1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", [pNew.hash], "stack commit 1", 310, false);
		var d2 = mkCommit("1111112aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", [d1.hash], "stack commit 2", 320, false, true);
		var oldDraft = mkCommit("2222221aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", [pOld.hash], "old wip", 150, false);

		var wc = new SmartLogWorkingCopySummary(1, 2, 0, 0);
		var graph = SmartLogGraphLayout.build([pOld, pNew, d1, d2, oldDraft], d2.hash, wc);

		require(graph.rows.length == 7, "expected 7 rows, got " + graph.rows.length);
		switch graph.rows[0].kind {
			case WorkingCopy(h, s):
				require(h == d2.hash, "wc should attach to HEAD d2");
				require(s.total() == 3, "wc total should be 3");
				require(graph.rows[0].column == 1, "wc should sit in HEAD column 1");
			case _: throw "row 0 should be WorkingCopy";
		}
		var rD2 = graph.commitRow(d2.hash);
		var rD1 = graph.commitRow(d1.hash);
		var rPNew = graph.commitRow(pNew.hash);
		var rOldDraft = graph.commitRow(oldDraft.hash);
		var rPOld = graph.commitRow(pOld.hash);
		require(rD2 != null && rD2.rowIndex == 1 && rD2.column == 1, "d2 should be row 1 col 1");
		require(rD1 != null && rD1.rowIndex == 2 && rD1.column == 1, "d1 should be row 2 col 1");
		require(rPNew != null && rPNew.rowIndex == 3 && rPNew.column == 0, "pNew should be row 3 col 0");
		switch graph.rows[4].kind {
			case TrunkElision(_):
			case _: throw "row 4 should be TrunkElision between pNew and pOld";
		}
		require(rOldDraft != null && rOldDraft.rowIndex == 5 && rOldDraft.column == 1, "oldDraft should be row 5 col 1");
		require(rPOld != null && rPOld.rowIndex == 6 && rPOld.column == 0, "pOld should be row 6 col 0");

		// Pure stack info attached to graph (commits remain immutable).
		var sD1 = graph.stackInfoFor(d1.hash);
		var sD2 = graph.stackInfoFor(d2.hash);
		var sOld = graph.stackInfoFor(oldDraft.hash);
		require(sD1 != null && sD1.baseHash == pNew.hash && sD1.tipHash == d2.hash && sD1.size == 2, "d1 stackInfo mismatch");
		require(sD2 != null && sD2.size == 2, "d2 stackInfo mismatch");
		require(sOld != null && sOld.baseHash == pOld.hash && sOld.tipHash == oldDraft.hash, "oldDraft stackInfo mismatch");

		if (rPNew == null) throw "rPNew was null";
		require(rPNew.topCurves.length == 1 && rPNew.topCurves[0].fromColumn == 1 && rPNew.topCurves[0].toColumn == 0,
			"pNew should have topCurve from col 1 to col 0");
	}

	static function testGraphLayoutForkAndHeadPriority():Void {
		var pBase = mkCommit("aaaa001000000000000000000000000000000000", [], "base", 100, true);
		var headTip = mkCommit("bbbb001000000000000000000000000000000000", [pBase.hash], "active head", 200, false, true);
		var otherTip = mkCommit("cccc001000000000000000000000000000000000", [pBase.hash], "other branch", 500, false, false);

		// Add 6 sibling forks off headTip to verify non-HEAD forks never wrap onto HEAD colorIndex 1.
		var commits:Array<SmartLogCommit> = [pBase, headTip, otherTip];
		for (k in 0...6) {
			commits.push(mkCommit("dddd00" + k + "000000000000000000000000000000000", [headTip.hash], "fork " + k, 300 + k, false, false));
		}

		var graph = SmartLogGraphLayout.build(commits, headTip.hash, null);
		var rHead = graph.commitRow(headTip.hash);
		var rOther = graph.commitRow(otherTip.hash);
		require(rHead != null && rHead.column == 1 && rHead.colorIndex == 1, "HEAD stack must be prioritized into column 1 with color 1");
		require(rOther != null && rOther.column >= 2, "non-HEAD sibling stack should take column >= 2");
		// fork 5 (newest child) continues headTip's primary stack in col 1; forks 0..4 are side forks in cols >= 2 and colors 2..6.
		var rPrimary = graph.commitRow("dddd005000000000000000000000000000000000");
		require(rPrimary != null && rPrimary.column == 1, "newest child fork 5 should continue primary chain in col 1");
		for (k in 0...5) {
			var rFork = graph.commitRow("dddd00" + k + "000000000000000000000000000000000");
			require(rFork != null && rFork.column >= 2 && rFork.colorIndex >= 2 && rFork.colorIndex <= 6,
				"non-HEAD side fork " + k + " must stay in non-HEAD palette 2..6");
		}
	}

	static function testPatchParserAndPreParsedLines():Void {
		var sample = [
			"diff --git a/src/added.hx b/src/added.hx",
			"new file mode 100644",
			"index 0000000..1111111",
			"--- /dev/null",
			"+++ b/src/added.hx",
			"@@ -0,0 +1,2 @@",
			"+class Added {}",
			"+// hi",
			"diff --git a/old.txt b/new.txt",
			"similarity index 95%",
			"rename from old.txt",
			"rename to new.txt",
			"--- a/old.txt",
			"+++ b/new.txt",
			"@@ -1,2 +1,2 @@",
			"-hello",
			"+hello world",
			" same",
			"diff --git a/haxeon b/haxeon",
			"index 1234567..abcdef0 160000",
			"--- a/haxeon",
			"+++ b/haxeon",
			"@@ -1 +1 @@",
			"-Subproject commit 1234567890abcdef1234567890abcdef12345678",
			"+Subproject commit abcdef0123456789abcdef0123456789abcdef01",
			"diff --git a/logo.png b/logo.png",
			"Binary files a/logo.png and b/logo.png differ"
		].join("\n");

		var files = SmartLogPatchParser.parse(sample);
		require(files.length == 4, "expected 4 parsed files, got " + files.length);
		require(files[0].path == "src/added.hx" && files[0].status == SmartLogFileStatus.Added && files[0].additions == 2 && files[0].deletions == 0,
			"added file parse mismatch");
		require(files[0].lines.length == 3 && files[0].lines[0].kind == "hunk" && files[0].lines[1].newLine == 1,
			"pre-parsed hunk lines mismatch");
		require(files[1].path == "new.txt" && files[1].oldPath == "old.txt" && files[1].status == SmartLogFileStatus.Renamed
			&& files[1].additions == 1 && files[1].deletions == 1, "renamed file parse mismatch");
		require(files[2].path == "haxeon" && files[2].isSubmodule, "submodule diff should set isSubmodule=true");
		require(files[3].path == "logo.png" && files[3].binary, "binary diff should set binary=true");
	}

	static function testGitSmartLogReaderEndToEnd():Void {
		var tmpBase = systemTempDir() + "/exosuit-smartlog-test-" + Std.int(Sys.time() * 1000) + "-" + Std.random(100000);
		var repoDir = tmpBase + "/repo";
		var wtDir = tmpBase + "/wt-exp";
		FileSystem.createDirectory(tmpBase);
		FileSystem.createDirectory(repoDir);

		try {
			runGit(repoDir, ["init", "-b", "main"]);
			runGit(repoDir, ["config", "user.name", "SmartLog Test"]);
			runGit(repoDir, ["config", "user.email", "smartlog@example.com"]);

			File.saveContent(repoDir + "/base.txt", "line1\n");
			runGit(repoDir, ["add", "base.txt"]);
			runGit(repoDir, ["commit", "-m", "trunk 1"]);
			var trunk1 = runGit(repoDir, ["rev-parse", "HEAD"]);

			File.saveContent(repoDir + "/base.txt", "line1\nline2\n");
			runGit(repoDir, ["add", "base.txt"]);
			runGit(repoDir, ["commit", "-m", "trunk 2"]);

			File.saveContent(repoDir + "/base.txt", "line1\nline2\nline3\n");
			runGit(repoDir, ["add", "base.txt"]);
			runGit(repoDir, ["commit", "-m", "trunk 3"]);
			var trunk3 = runGit(repoDir, ["rev-parse", "HEAD"]);

			runGit(repoDir, ["worktree", "add", "-b", "old-exp", wtDir, trunk1]);
			File.saveContent(wtDir + "/exp.txt", "experiment\n");
			runGit(wtDir, ["add", "exp.txt"]);
			runGit(wtDir, ["commit", "-m", "old stack commit"]);
			var expHash = runGit(wtDir, ["rev-parse", "HEAD"]);

			runGit(repoDir, ["checkout", "-b", "feature-stack", trunk3]);
			File.saveContent(repoDir + "/part1.txt", "alpha\n");
			runGit(repoDir, ["add", "part1.txt"]);
			runGit(repoDir, ["commit", "-m", "feat: part 1"]);
			var s1 = runGit(repoDir, ["rev-parse", "HEAD"]);

			File.saveContent(repoDir + "/part2.txt", "beta\n");
			runGit(repoDir, ["add", "part2.txt"]);
			runGit(repoDir, ["commit", "-m", "feat: part 2"]);
			var s2 = runGit(repoDir, ["rev-parse", "HEAD"]);

			// Make an unstaged edit AND create an untracked file to test WorkingCopy diff completeness.
			File.saveContent(repoDir + "/part2.txt", "beta\ngamma\n");
			File.saveContent(repoDir + "/untracked_note.txt", "hello untracked\nline two\n");

			var processes = new ProcessManager(true);
			var scheduler = new JobScheduler();
			var reader = new GitSmartLogReader(processes, scheduler);

			// Verify restricted (untrusted) snapshot read succeeds cleanly too.
			var restrictedRes:Null<ScmJobResult<SmartLogSnapshot>> = null;
			reader.readSnapshot("repo-1", repoDir, 1, function(res) restrictedRes = res, true);
			pumpUntil(scheduler, function() return restrictedRes != null, 15.0);
			var restrictedCopy = restrictedRes;
			if (restrictedCopy == null || restrictedCopy.error != null || restrictedCopy.value == null)
				throw "restricted readSnapshot failed";

			var snapResult:Null<ScmJobResult<SmartLogSnapshot>> = null;
			reader.readSnapshot("repo-1", repoDir, 2, function(res) snapResult = res, false);
			pumpUntil(scheduler, function() return snapResult != null, 15.0);
			var snapResCopy = snapResult;
			if (snapResCopy == null || snapResCopy.error != null || snapResCopy.value == null)
				throw "readSnapshot failed: " + (snapResCopy != null && snapResCopy.error != null ? snapResCopy.error.message : "null");
			var snap = snapResCopy.value;
			require(snap.trunkRef == "main", "expected trunkRef=main, got " + snap.trunkRef);
			require(snap.headHash == s2, "expected headHash=s2");
			require(snap.headBranch == "feature-stack", "expected headBranch=feature-stack");
			require(snap.worktrees.length == 2, "expected 2 worktrees, got " + snap.worktrees.length);
			require(snap.draftCount == 3, "expected 3 draft commits (s1, s2, expHash), got " + snap.draftCount);
			var cTrunk3 = snap.findCommit(trunk3);
			var cTrunk1 = snap.findCommit(trunk1);
			var cExp = snap.findCommit(expHash);
			require(cTrunk3 != null && cTrunk3.isPublic, "trunk3 should be a public anchor");
			require(cTrunk1 != null && cTrunk1.isPublic, "trunk1 should be a public anchor");
			require(cExp != null && cExp.worktreePaths.length == 1, "expHash should record its linked worktree path");

			var graph = SmartLogGraphLayout.build(snap.commits, snap.headHash, new SmartLogWorkingCopySummary(0, 1, 1, 0));
			var hasElision = false;
			for (row in graph.rows) switch row.kind {
				case TrunkElision(_): hasElision = true;
				case _:
			}
			require(hasElision, "expected TrunkElision between trunk3 and trunk1");
			var s1Info = graph.stackInfoFor(s1);
			require(s1Info != null && s1Info.baseHash == trunk3 && s1Info.tipHash == s2,
				"s1 should know its stack base (trunk3) and tip (s2)");

			// SingleCommit diff on s2 should only contain part2.txt.
			var singleRes:Null<ScmJobResult<SmartLogDiffResult>> = null;
			reader.readDiff(repoDir, SmartLogDiffScope.SingleCommit(s2), "s2", "", 3, function(r) singleRes = r, false);
			pumpUntil(scheduler, function() return singleRes != null, 15.0);
			var singleCopy = singleRes;
			require(singleCopy != null && singleCopy.value != null && singleCopy.value.files.length == 1
				&& singleCopy.value.files[0].path == "part2.txt", "SingleCommit diff should contain only part2.txt");

			// FullStack diff (trunk3..s2) should contain BOTH part1.txt and part2.txt at once!
			var stackRes:Null<ScmJobResult<SmartLogDiffResult>> = null;
			reader.readDiff(repoDir, SmartLogDiffScope.FullStack(trunk3, s2), "stack", "", 4, function(r) stackRes = r, false);
			pumpUntil(scheduler, function() return stackRes != null, 15.0);
			var stackCopy = stackRes;
			require(stackCopy != null && stackCopy.value != null && stackCopy.value.files.length == 2,
				"FullStack diff should contain both part1.txt and part2.txt");

			// WorkingCopy diff should show BOTH modified part2.txt AND untracked_note.txt!
			var wcRes:Null<ScmJobResult<SmartLogDiffResult>> = null;
			reader.readDiff(repoDir, SmartLogDiffScope.WorkingCopy, "wc", "", 5, function(r) wcRes = r, false);
			pumpUntil(scheduler, function() return wcRes != null, 15.0);
			var wcCopy = wcRes;
			if (wcCopy == null || wcCopy.value == null) throw "WorkingCopy diff failed";
			var wcVal = wcCopy.value;
			require(wcVal.files.length == 2,
				"WorkingCopy diff should include both modified part2.txt and untracked_note.txt");
			var foundUntracked = false;
			for (f in wcVal.files) {
				if (f.path == "untracked_note.txt" && f.status == SmartLogFileStatus.Untracked && f.additions == 2)
					foundUntracked = true;
			}
			require(foundUntracked, "untracked_note.txt should appear as Untracked with +2 additions");

			processes.shutdown();
		} catch (e:Dynamic) {
			deleteRecursive(tmpBase);
			throw e;
		}
		deleteRecursive(tmpBase);
	}

	static function pumpUntil(scheduler:JobScheduler, done:Void->Bool, timeoutSec:Float):Void {
		var deadline = Sys.time() + timeoutSec;
		while (!done()) {
			if (Sys.time() > deadline) throw "Timed out waiting for async SmartLog job";
			scheduler.update(64, 20.0);
			Sys.sleep(0.005);
		}
	}

	static function runGit(cwd:String, args:Array<String>):String {
		var fullArgs = ["-C", cwd];
		for (a in args) fullArgs.push(a);
		var p = new Process("git", fullArgs);
		var out = p.stdout.readAll().toString();
		var err = p.stderr.readAll().toString();
		var code = p.exitCode();
		p.close();
		if (code != 0) throw "git " + args.join(" ") + " failed (" + code + "): " + err;
		return StringTools.trim(out);
	}

	static function systemTempDir():String {
		for (name in ["TEMP", "TMP", "TMPDIR"]) {
			var v = Sys.getEnv(name);
			if (v != null && v.length > 0) return StringTools.replace(v, "\\", "/");
		}
		return "/tmp";
	}

	static function deleteRecursive(path:String):Void {
		try {
			if (!FileSystem.exists(path)) return;
			if (FileSystem.isDirectory(path)) {
				for (entry in FileSystem.readDirectory(path)) deleteRecursive(path + "/" + entry);
				FileSystem.deleteDirectory(path);
			} else {
				FileSystem.deleteFile(path);
			}
		} catch (_:Dynamic) {}
	}
}
