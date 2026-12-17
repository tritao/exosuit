package scm.smartlog;

/** Kind of Git ref decorating a commit in SmartLog. */
enum SmartLogRefKind {
	LocalBranch;
	RemoteBranch;
	Tag;
	WorktreeHead;
}

/** One ref/label badge attached to a SmartLog commit. */
class SmartLogRef {
	public final name:String;
	public final kind:SmartLogRefKind;
	public final isCurrent:Bool;
	public final worktreePath:Null<String>;

	public function new(name:String, kind:SmartLogRefKind, isCurrent:Bool = false, ?worktreePath:String) {
		this.name = name;
		this.kind = kind;
		this.isCurrent = isCurrent;
		this.worktreePath = worktreePath;
	}
}

/** One Git worktree belonging to a repository (main or linked). */
class SmartLogWorktree {
	public final path:String;
	public final headHash:Null<String>;
	public final branch:Null<String>;
	public final detached:Bool;
	public final bare:Bool;
	public final isCurrent:Bool;
	public final prunable:Bool;

	public function new(path:String, ?headHash:String, ?branch:String, detached:Bool = false, bare:Bool = false,
			isCurrent:Bool = false, prunable:Bool = false) {
		this.path = path;
		this.headHash = headHash;
		this.branch = branch;
		this.detached = detached;
		this.bare = bare;
		this.isCurrent = isCurrent;
		this.prunable = prunable;
	}
}

/** State of one submodule entry recorded by its superproject. */
enum SmartLogSubmoduleState {
	Clean;
	Modified;
	Uninitialized;
	Conflict;
}

/** One submodule pointer entry from `git submodule status`. */
class SmartLogSubmoduleStatus {
	public final path:String;
	public final commitHash:String;
	public final describe:Null<String>;
	public final state:SmartLogSubmoduleState;

	public function new(path:String, commitHash:String, state:SmartLogSubmoduleState, ?describe:String) {
		this.path = path;
		this.commitHash = commitHash;
		this.state = state;
		this.describe = describe;
	}
}

/** Computed stack membership for one draft commit, produced purely by SmartLogGraphLayout. */
class SmartLogStackInfo {
	public final stackId:Int;
	public final baseHash:Null<String>;
	public final tipHash:String;
	public final size:Int;

	public function new(stackId:Int, baseHash:Null<String>, tipHash:String, size:Int) {
		this.stackId = stackId;
		this.baseHash = baseHash;
		this.tipHash = tipHash;
		this.size = size;
	}
}

/** Immutable commit node shown in a SmartLog graph. */
class SmartLogCommit {
	public final hash:String;
	public final shortHash:String;
	public final parents:Array<String>;
	public final subject:String;
	public final body:String;
	public final author:String;
	public final timestamp:Int;
	public final isPublic:Bool;
	public final isHead:Bool;
	public final refs:Array<SmartLogRef>;
	public final worktreePaths:Array<String>;
	public final filesChanged:Int;
	public final insertions:Int;
	public final deletions:Int;
	public final touchesSubmodule:Bool;

	public function new(hash:String, shortHash:String, parents:Array<String>, subject:String, body:String,
			author:String, timestamp:Int, isPublic:Bool, isHead:Bool, refs:Array<SmartLogRef>,
			?worktreePaths:Array<String>, filesChanged:Int = 0, insertions:Int = 0, deletions:Int = 0,
			touchesSubmodule:Bool = false) {
		this.hash = hash;
		this.shortHash = shortHash;
		this.parents = parents;
		this.subject = subject;
		this.body = body;
		this.author = author;
		this.timestamp = timestamp;
		this.isPublic = isPublic;
		this.isHead = isHead;
		this.refs = refs;
		this.worktreePaths = worktreePaths == null ? [] : worktreePaths;
		this.filesChanged = filesChanged;
		this.insertions = insertions;
		this.deletions = deletions;
		this.touchesSubmodule = touchesSubmodule;
	}
}

/** Complete SmartLog state snapshot for one Git repository. */
class SmartLogSnapshot {
	public final repositoryId:String;
	public final root:String;
	public final trunkRef:Null<String>;
	public final trunkHash:Null<String>;
	public final headHash:Null<String>;
	public final headBranch:Null<String>;
	public final commits:Array<SmartLogCommit>;
	public final worktrees:Array<SmartLogWorktree>;
	public final submodules:Array<SmartLogSubmoduleStatus>;
	public final rebaseInProgress:Bool;
	public final mergeInProgress:Bool;
	public final draftCount:Int;
	public final revision:Int;

	public function new(repositoryId:String, root:String, trunkRef:Null<String>, trunkHash:Null<String>,
			headHash:Null<String>, headBranch:Null<String>, commits:Array<SmartLogCommit>,
			worktrees:Array<SmartLogWorktree>, submodules:Array<SmartLogSubmoduleStatus>,
			rebaseInProgress:Bool = false, mergeInProgress:Bool = false, revision:Int = 0) {
		this.repositoryId = repositoryId;
		this.root = root;
		this.trunkRef = trunkRef;
		this.trunkHash = trunkHash;
		this.headHash = headHash;
		this.headBranch = headBranch;
		this.commits = commits;
		this.worktrees = worktrees;
		this.submodules = submodules;
		this.rebaseInProgress = rebaseInProgress;
		this.mergeInProgress = mergeInProgress;
		var drafts = 0;
		for (c in commits) if (!c.isPublic) drafts++;
		this.draftCount = drafts;
		this.revision = revision;
	}

	public function findCommit(hash:String):Null<SmartLogCommit> {
		for (c in commits) if (c.hash == hash) return c;
		return null;
	}
}

/** Working-copy change counts attached to HEAD in the SmartLog graph. */
class SmartLogWorkingCopySummary {
	public final staged:Int;
	public final unstaged:Int;
	public final untracked:Int;
	public final conflicts:Int;

	public function new(staged:Int, unstaged:Int, untracked:Int, conflicts:Int) {
		this.staged = staged;
		this.unstaged = unstaged;
		this.untracked = untracked;
		this.conflicts = conflicts;
	}

	public function total():Int return staged + unstaged + untracked + conflicts;
	public function isDirty():Bool return total() > 0;
}

/** What diff scope the SmartLog inspector is currently showing. */
enum SmartLogDiffScope {
	/** Changes introduced by one commit (`hash^..hash`, or `--root` for a root commit). */
	SingleCommit(hash:String);
	/** Cumulative changes from stack base up through one commit (`baseHash..targetHash`). */
	StackToCommit(baseHash:String, targetHash:String);
	/** All changes in an entire stack (`baseHash..tipHash`). */
	FullStack(baseHash:String, tipHash:String);
	/** Arbitrary two-commit comparison (`olderHash..newerHash`). */
	CommitRange(fromHash:String, toHash:String);
	/** Uncommitted working tree + index + untracked changes against HEAD. */
	WorkingCopy;
}

/** File change status inside a SmartLog diff. */
enum SmartLogFileStatus {
	Added;
	Modified;
	Deleted;
	Renamed;
	Copied;
	Untracked;
}

/** Kind of pre-parsed unified diff line inside a SmartLogFileDiff. */
enum SmartLogDiffLineKind {
	Added;
	Removed;
	Hunk;
	Context;
	Meta;
}

/** One pre-parsed unified diff line, cached once on SmartLogFileDiff so UI frames do zero parsing. */
class SmartLogDiffLine {
	public final text:String;
	public final kind:SmartLogDiffLineKind;
	public final oldLine:Int;
	public final newLine:Int;

	public function new(text:String, kind:SmartLogDiffLineKind, oldLine:Int, newLine:Int) {
		this.text = text;
		this.kind = kind;
		this.oldLine = oldLine;
		this.newLine = newLine;
	}
}

/** One parsed file entry inside a SmartLog diff result. */
class SmartLogFileDiff {
	public final path:String;
	public final oldPath:Null<String>;
	public final status:SmartLogFileStatus;
	public final additions:Int;
	public final deletions:Int;
	public final binary:Bool;
	public final isSubmodule:Bool;
	public final patch:String;
	public final lines:Array<SmartLogDiffLine>;

	public function new(path:String, ?oldPath:String, status:SmartLogFileStatus, additions:Int, deletions:Int,
			binary:Bool, isSubmodule:Bool, patch:String, lines:Array<SmartLogDiffLine>) {
		this.path = path;
		this.oldPath = oldPath;
		this.status = status;
		this.additions = additions;
		this.deletions = deletions;
		this.binary = binary;
		this.isSubmodule = isSubmodule;
		this.patch = patch;
		this.lines = lines;
	}

	public function shortCode():String {
		return switch status {
			case Added: "A";
			case Modified: "M";
			case Deleted: "D";
			case Renamed: "R";
			case Copied: "C";
			case Untracked: "?";
		};
	}
}

/** Structured multi-file diff output for any SmartLogDiffScope. */
class SmartLogDiffResult {
	public final scope:SmartLogDiffScope;
	public final title:String;
	public final subtitle:String;
	public final files:Array<SmartLogFileDiff>;
	public final rawPatch:String;
	public final truncated:Bool;
	public final totalAdditions:Int;
	public final totalDeletions:Int;

	public function new(scope:SmartLogDiffScope, title:String, subtitle:String, files:Array<SmartLogFileDiff>,
			rawPatch:String, truncated:Bool = false) {
		this.scope = scope;
		this.title = title;
		this.subtitle = subtitle;
		this.files = files;
		this.rawPatch = rawPatch;
		this.truncated = truncated;
		var adds = 0, dels = 0;
		for (f in files) { adds += f.additions; dels += f.deletions; }
		this.totalAdditions = adds;
		this.totalDeletions = dels;
	}
}
