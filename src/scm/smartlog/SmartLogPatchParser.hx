package scm.smartlog;

import haxe.io.Bytes;
import scm.smartlog.SmartLogModels.SmartLogDiffLine;
import scm.smartlog.SmartLogModels.SmartLogDiffLineKind;
import scm.smartlog.SmartLogModels.SmartLogFileDiff;
import scm.smartlog.SmartLogModels.SmartLogFileStatus;

/** Parses multi-file unified Git patches into structured, pre-parsed per-file diffs. */
class SmartLogPatchParser {
	static final HUNK_HEADER = ~/^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@/;

	public static function parse(rawPatch:String):Array<SmartLogFileDiff> {
		if (rawPatch == null || rawPatch.length == 0) return [];
		var normalized = StringTools.replace(rawPatch, "\r\n", "\n");
		var lines = normalized.split("\n");
		var result:Array<SmartLogFileDiff> = [];
		var start = -1;
		for (i in 0...lines.length) {
			if (StringTools.startsWith(lines[i], "diff --git ")) {
				if (start >= 0) result.push(parseSection(lines, start, i));
				start = i;
			}
		}
		if (start >= 0) result.push(parseSection(lines, start, lines.length));
		return result;
	}

	/** Synthesizes a SmartLogFileDiff for an untracked file in the working copy. */
	public static function fromUntrackedFile(path:String, bytes:Null<Bytes>, maxPreviewBytes:Int = 65536):SmartLogFileDiff {
		if (bytes == null) {
			return new SmartLogFileDiff(path, null, SmartLogFileStatus.Untracked, 0, 0, true, false, "", []);
		}
		var binary = bytes.length > maxPreviewBytes || containsNulByte(bytes);
		if (binary) {
			return new SmartLogFileDiff(path, null, SmartLogFileStatus.Untracked, 0, 0, true, false, "", []);
		}
		var text = StringTools.replace(bytes.toString(), "\r\n", "\n");
		var rawLines = text.length == 0 ? [] : text.split("\n");
		if (rawLines.length > 0 && rawLines[rawLines.length - 1] == "") rawLines.pop();
		var diffLines:Array<SmartLogDiffLine> = [];
		var patchLines:Array<String> = [
			"diff --git a/" + path + " b/" + path,
			"new file mode 100644",
			"--- /dev/null",
			"+++ b/" + path
		];
		if (rawLines.length > 0) {
			var header = "@@ -0,0 +1," + rawLines.length + " @@";
			patchLines.push(header);
			diffLines.push(new SmartLogDiffLine(header, SmartLogDiffLineKind.Hunk, -1, -1));
			for (i in 0...rawLines.length) {
				var addedLine = "+" + rawLines[i];
				patchLines.push(addedLine);
				diffLines.push(new SmartLogDiffLine(addedLine, SmartLogDiffLineKind.Added, -1, i + 1));
			}
		}
		return new SmartLogFileDiff(path, null, SmartLogFileStatus.Untracked, rawLines.length, 0, false, false,
			patchLines.join("\n"), diffLines);
	}

	static function containsNulByte(bytes:Bytes):Bool {
		var sample = bytes.length < 4096 ? bytes.length : 4096;
		for (i in 0...sample) if (bytes.get(i) == 0) return true;
		return false;
	}

	static function parseSection(lines:Array<String>, start:Int, end:Int):SmartLogFileDiff {
		var header = lines[start];
		var oldPath:Null<String> = null;
		var newPath:String = parseHeaderPath(header);
		var status = SmartLogFileStatus.Modified;
		var binary = false;
		var isSubmodule = false;
		var additions = 0;
		var deletions = 0;
		var inHunk = false;
		var oldLine = -1;
		var newLine = -1;
		var sectionLines:Array<String> = [];
		var parsedLines:Array<SmartLogDiffLine> = [];

		for (i in start...end) {
			var line = lines[i];
			sectionLines.push(line);
			if (HUNK_HEADER.match(line)) {
				inHunk = true;
				oldLine = Std.parseInt(HUNK_HEADER.matched(1)) ?? 0;
				newLine = Std.parseInt(HUNK_HEADER.matched(3)) ?? 0;
				parsedLines.push(new SmartLogDiffLine(line, SmartLogDiffLineKind.Hunk, -1, -1));
				continue;
			}
			if (!inHunk) {
				if (StringTools.startsWith(line, "new file mode ")) {
					status = SmartLogFileStatus.Added;
					if (StringTools.endsWith(line, "160000")) isSubmodule = true;
				} else if (StringTools.startsWith(line, "deleted file mode ")) {
					status = SmartLogFileStatus.Deleted;
					if (StringTools.endsWith(line, "160000")) isSubmodule = true;
				} else if (StringTools.startsWith(line, "old mode 160000") || StringTools.startsWith(line, "new mode 160000")
					|| (StringTools.startsWith(line, "index ") && StringTools.endsWith(line, " 160000"))) {
					isSubmodule = true;
				} else if (StringTools.startsWith(line, "rename from ")) {
					status = SmartLogFileStatus.Renamed;
					oldPath = unquotePath(line.substr("rename from ".length));
				} else if (StringTools.startsWith(line, "rename to ")) {
					status = SmartLogFileStatus.Renamed;
					newPath = unquotePath(line.substr("rename to ".length));
				} else if (StringTools.startsWith(line, "copy from ")) {
					status = SmartLogFileStatus.Copied;
					oldPath = unquotePath(line.substr("copy from ".length));
				} else if (StringTools.startsWith(line, "copy to ")) {
					status = SmartLogFileStatus.Copied;
					newPath = unquotePath(line.substr("copy to ".length));
				} else if (StringTools.startsWith(line, "Binary files ") || line == "GIT binary patch") {
					binary = true;
				} else if (StringTools.startsWith(line, "--- a/")) {
					if (oldPath == null) oldPath = unquotePath(line.substr(6));
				} else if (StringTools.startsWith(line, "+++ b/")) {
					newPath = unquotePath(line.substr(6));
				}
			} else {
				if (StringTools.startsWith(line, "+") && !StringTools.startsWith(line, "+++")) {
					additions++;
					if (StringTools.startsWith(line, "+Subproject commit ")) isSubmodule = true;
					parsedLines.push(new SmartLogDiffLine(line, SmartLogDiffLineKind.Added, -1, newLine));
					newLine++;
				} else if (StringTools.startsWith(line, "-") && !StringTools.startsWith(line, "---")) {
					deletions++;
					if (StringTools.startsWith(line, "-Subproject commit ")) isSubmodule = true;
					parsedLines.push(new SmartLogDiffLine(line, SmartLogDiffLineKind.Removed, oldLine, -1));
					oldLine++;
				} else if (StringTools.startsWith(line, " ")) {
					parsedLines.push(new SmartLogDiffLine(line, SmartLogDiffLineKind.Context, oldLine, newLine));
					oldLine++;
					newLine++;
				} else if (StringTools.startsWith(line, "\\")) {
					parsedLines.push(new SmartLogDiffLine(line, SmartLogDiffLineKind.Meta, -1, -1));
				}
			}
		}

		while (sectionLines.length > 0 && sectionLines[sectionLines.length - 1] == "") sectionLines.pop();
		var patch = sectionLines.join("\n");
		if (status == SmartLogFileStatus.Deleted && (newPath == "" || newPath == "/dev/null") && oldPath != null)
			newPath = oldPath;
		return new SmartLogFileDiff(newPath, oldPath, status, additions, deletions, binary, isSubmodule, patch, parsedLines);
	}

	static function parseHeaderPath(header:String):String {
		var rest = header.substr("diff --git ".length);
		var marker = " b/";
		var idx = rest.lastIndexOf(marker);
		if (idx >= 0) return unquotePath(rest.substr(idx + marker.length));
		var qMarker = ' "b/';
		var qIdx = rest.lastIndexOf(qMarker);
		if (qIdx >= 0) return unquotePath('"' + rest.substr(qIdx + 4));
		return StringTools.trim(rest);
	}

	static function unquotePath(raw:String):String {
		var trimmed = StringTools.trim(raw);
		if (trimmed.length >= 2 && StringTools.startsWith(trimmed, '"') && StringTools.endsWith(trimmed, '"')) {
			var inner = trimmed.substr(1, trimmed.length - 2);
			inner = StringTools.replace(inner, '\\"', '"');
			inner = StringTools.replace(inner, "\\\\", "\\");
			return inner;
		}
		return trimmed;
	}
}
