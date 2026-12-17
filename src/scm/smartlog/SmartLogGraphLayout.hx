package scm.smartlog;

import scm.smartlog.SmartLogModels.SmartLogCommit;
import scm.smartlog.SmartLogModels.SmartLogStackInfo;
import scm.smartlog.SmartLogModels.SmartLogWorkingCopySummary;

/** Kind of row rendered in the vertical bottom-to-top SmartLog graph. */
enum SmartLogRowKind {
	/** Uncommitted working-copy changes floating right above HEAD. */
	WorkingCopy(headHash:Null<String>, summary:SmartLogWorkingCopySummary);
	/** A real Git commit node (draft or public trunk anchor). */
	Commit(commit:SmartLogCommit);
	/** Elided public trunk gap (`~`) between non-adjacent trunk anchors. */
	TrunkElision(hiddenHint:String);
}

/** A vertical rail segment painted inside a SmartLog row's graph gutter. */
class SmartLogRail {
	public final column:Int;
	public final colorIndex:Int;
	public final dashed:Bool;
	public final isPublic:Bool;

	public function new(column:Int, colorIndex:Int, dashed:Bool = false, isPublic:Bool = false) {
		this.column = column;
		this.colorIndex = colorIndex;
		this.dashed = dashed;
		this.isPublic = isPublic;
	}
}

/** A smooth Bezier rail connecting a child column at the top seam into this node's column at center Y. */
class SmartLogCurve {
	public final fromColumn:Int;
	public final toColumn:Int;
	public final colorIndex:Int;
	public final dashed:Bool;

	public function new(fromColumn:Int, toColumn:Int, colorIndex:Int, dashed:Bool = false) {
		this.fromColumn = fromColumn;
		this.toColumn = toColumn;
		this.colorIndex = colorIndex;
		this.dashed = dashed;
	}
}

/** One laid-out row in the bottom-to-top SmartLog graph. Row 0 is the topmost visible row. */
class SmartLogGraphRow {
	public final key:String;
	public final kind:SmartLogRowKind;
	public final rowIndex:Int;
	public final column:Int;
	public final colorIndex:Int;
	public final topVerticals:Array<SmartLogRail>;
	public final bottomVerticals:Array<SmartLogRail>;
	public final passThroughs:Array<SmartLogRail>;
	public final topCurves:Array<SmartLogCurve>;
	public final isHeadStack:Bool;
	public final stackInfo:Null<SmartLogStackInfo>;

	public function new(key:String, kind:SmartLogRowKind, rowIndex:Int, column:Int, colorIndex:Int,
			isHeadStack:Bool = false, ?stackInfo:SmartLogStackInfo) {
		this.key = key;
		this.kind = kind;
		this.rowIndex = rowIndex;
		this.column = column;
		this.colorIndex = colorIndex;
		this.isHeadStack = isHeadStack;
		this.stackInfo = stackInfo;
		this.topVerticals = [];
		this.bottomVerticals = [];
		this.passThroughs = [];
		this.topCurves = [];
	}
}

/** Complete laid-out SmartLog graph ready for rendering and hit-testing. */
class SmartLogGraph {
	public final rows:Array<SmartLogGraphRow>;
	public final maxColumns:Int;
	public final stackCount:Int;
	final rowByHash:Map<String, SmartLogGraphRow>;
	final stackByHash:Map<String, SmartLogStackInfo>;

	public function new(rows:Array<SmartLogGraphRow>, maxColumns:Int, stackCount:Int,
			rowByHash:Map<String, SmartLogGraphRow>, stackByHash:Map<String, SmartLogStackInfo>) {
		this.rows = rows;
		this.maxColumns = maxColumns;
		this.stackCount = stackCount;
		this.rowByHash = rowByHash;
		this.stackByHash = stackByHash;
	}

	public function commitRow(hash:String):Null<SmartLogGraphRow> return rowByHash.get(hash);
	public function stackInfoFor(hash:String):Null<SmartLogStackInfo> return stackByHash.get(hash);
}

private typedef PlacedItem = {
	var key:String;
	var kind:SmartLogRowKind;
	var column:Int;
	var colorIndex:Int;
	var isHeadStack:Bool;
	var stackInfo:Null<SmartLogStackInfo>;
}

/**
	Pure, deterministic Meta SmartLog / ISL bottom-to-top DAG layout engine.
	Does not mutate input `SmartLogCommit` instances.

	- Public trunk commits sit on column 0, ordered newest-at-top to oldest-at-bottom.
	- Gaps between non-adjacent public anchors insert an explicit `TrunkElision` row (`~`).
	- Draft stacks grow upward off their public anchor commit in columns 1..N, with the stack containing
	  HEAD prioritized in column 1 right beside trunk.
	- When the working copy has uncommitted changes, a `WorkingCopy` row sits directly above HEAD in
	  HEAD's column connected by a dashed rail.
**/
class SmartLogGraphLayout {
	public static function build(commits:Array<SmartLogCommit>, headHash:Null<String>,
			?workingCopy:SmartLogWorkingCopySummary):SmartLogGraph {
		if (commits == null || commits.length == 0) {
			var emptyRows:Array<SmartLogGraphRow> = [];
			if (workingCopy != null && workingCopy.isDirty()) {
				emptyRows.push(new SmartLogGraphRow("wc:unborn", SmartLogRowKind.WorkingCopy(null, workingCopy), 0, 0, 1, true));
			}
			return new SmartLogGraph(emptyRows, 1, 0, [], []);
		}

		var byHash:Map<String, SmartLogCommit> = [];
		var childrenOf:Map<String, Array<SmartLogCommit>> = [];
		for (c in commits) {
			byHash.set(c.hash, c);
			childrenOf.set(c.hash, []);
		}
		for (c in commits) {
			for (p in c.parents) {
				var list = childrenOf.get(p);
				if (list != null && list.indexOf(c) < 0) list.push(c);
			}
		}

		var publicCommits:Array<SmartLogCommit> = [];
		var draftCommits:Array<SmartLogCommit> = [];
		for (c in commits) {
			if (c.isPublic) publicCommits.push(c);
			else draftCommits.push(c);
		}
		publicCommits = topoSortNewestFirst(publicCommits, byHash);

		// Determine which commits are on the path to HEAD (so the HEAD branch stays in column 1).
		var headAncestors:Map<String, Bool> = [];
		if (headHash != null && byHash.exists(headHash)) {
			var queue:Array<String> = [headHash];
			while (queue.length > 0) {
				var cur = queue.shift();
				if (cur == null || headAncestors.exists(cur)) continue;
				headAncestors.set(cur, true);
				var node = byHash.get(cur);
				if (node != null) for (p in node.parents) if (byHash.exists(p) && !headAncestors.exists(p)) queue.push(p);
			}
		}

		// Partition draft roots by public anchor commit, keeping anchorless roots in `orphanRoots`.
		var draftRootsByAnchor:Map<String, Array<SmartLogCommit>> = [];
		var orphanRoots:Array<SmartLogCommit> = [];
		for (c in draftCommits) {
			var hasDraftParent = false;
			for (p in c.parents) {
				var parentCommit = byHash.get(p);
				if (parentCommit != null && !parentCommit.isPublic) { hasDraftParent = true; break; }
			}
			if (hasDraftParent) continue;
			var anchor = findPublicAnchor(c, byHash);
			if (anchor == null) {
				orphanRoots.push(c);
			} else {
				var roots = draftRootsByAnchor.get(anchor);
				if (roots == null) { roots = []; draftRootsByAnchor.set(anchor, roots); }
				roots.push(c);
			}
		}

		// Compute pure stack metadata per draft commit.
		var stackByHash:Map<String, SmartLogStackInfo> = [];
		var nextStackId = 1;
		function annotateRootList(roots:Array<SmartLogCommit>, anchorHash:Null<String>):Void {
			roots.sort(function(a, b) return compareSubtrees(a, b, childrenOf, headAncestors));
			for (root in roots) {
				var sid = nextStackId++;
				annotateStack(root, sid, anchorHash, childrenOf, headAncestors, stackByHash);
			}
		}
		annotateRootList(orphanRoots, null);
		for (anchorHash in draftRootsByAnchor.keys()) {
			var roots = draftRootsByAnchor.get(anchorHash);
			if (roots != null) annotateRootList(roots, anchorHash);
		}

		// Place rows top (newest) to bottom (oldest).
		var placed:Array<PlacedItem> = [];
		var placedCommits:Map<String, Bool> = [];
		var nextColor = 1;
		var stackColors:Map<Int, Int> = [];
		function colorForStack(info:Null<SmartLogStackInfo>, isHeadStack:Bool):Int {
			if (info == null || info.stackId <= 0) return 0;
			if (isHeadStack) return 1;
			var existing = stackColors.get(info.stackId);
			if (existing != null) return existing;
			nextColor++;
			if (nextColor > 6) nextColor = 2;
			stackColors.set(info.stackId, nextColor);
			return nextColor;
		}

		if (orphanRoots.length > 0) {
			var colCursor = publicCommits.length > 0 ? 1 : 0;
			for (root in orphanRoots) {
				var isHeadStack = containsHeadSubtree(root, childrenOf, headAncestors);
				var color = colorForStack(stackByHash.get(root.hash), isHeadStack);
				colCursor = placeDraftSubtree(root, colCursor, color, isHeadStack, childrenOf, headAncestors,
					stackByHash, placed, placedCommits, headHash, workingCopy);
			}
		}

		for (i in 0...publicCommits.length) {
			var pub = publicCommits[i];
			var anchorRoots = draftRootsByAnchor.get(pub.hash);
			if (anchorRoots != null && anchorRoots.length > 0) {
				var colCursor = 1;
				for (root in anchorRoots) {
					var isHeadStack = containsHeadSubtree(root, childrenOf, headAncestors);
					var color = colorForStack(stackByHash.get(root.hash), isHeadStack);
					colCursor = placeDraftSubtree(root, colCursor, color, isHeadStack, childrenOf, headAncestors,
						stackByHash, placed, placedCommits, headHash, workingCopy);
				}
			}
			if (headHash != null && pub.hash == headHash && workingCopy != null && workingCopy.isDirty()) {
				placed.push({
					key: "wc:" + pub.hash,
					kind: SmartLogRowKind.WorkingCopy(pub.hash, workingCopy),
					column: 0,
					colorIndex: 1,
					isHeadStack: true,
					stackInfo: null
				});
			}
			placed.push({
				key: "commit:" + pub.hash,
				kind: SmartLogRowKind.Commit(pub),
				column: 0,
				colorIndex: 0,
				isHeadStack: headHash != null && pub.hash == headHash,
				stackInfo: null
			});
			placedCommits.set(pub.hash, true);

			if (i + 1 < publicCommits.length) {
				var older = publicCommits[i + 1];
				if (pub.parents.indexOf(older.hash) < 0) {
					placed.push({
						key: "elision:" + pub.hash + ":" + older.hash,
						kind: SmartLogRowKind.TrunkElision("elided trunk commits"),
						column: 0,
						colorIndex: 0,
						isHeadStack: false,
						stackInfo: null
					});
				}
			}
		}

		// Safety pass for any unreachable draft commit.
		for (c in draftCommits) {
			if (!placedCommits.exists(c.hash)) {
				placed.push({
					key: "commit:" + c.hash,
					kind: SmartLogRowKind.Commit(c),
					column: publicCommits.length > 0 ? 1 : 0,
					colorIndex: 2,
					isHeadStack: c.isHead,
					stackInfo: stackByHash.get(c.hash)
				});
				placedCommits.set(c.hash, true);
			}
		}

		var rows:Array<SmartLogGraphRow> = [];
		var rowByHash:Map<String, SmartLogGraphRow> = [];
		var maxColumns = 1;
		for (idx in 0...placed.length) {
			var item = placed[idx];
			if (item.column + 1 > maxColumns) maxColumns = item.column + 1;
			var row = new SmartLogGraphRow(item.key, item.kind, idx, item.column, item.colorIndex, item.isHeadStack, item.stackInfo);
			rows.push(row);
			switch item.kind {
				case Commit(c): rowByHash.set(c.hash, row);
				case _:
			}
		}

		for (row in rows) {
			switch row.kind {
				case WorkingCopy(targetHead, _):
					if (targetHead != null) {
						var headRow = rowByHash.get(targetHead);
						if (headRow != null && headRow.rowIndex > row.rowIndex) {
							connectRows(rows, row, headRow, row.colorIndex, true, false);
						}
					}
				case Commit(c):
					for (pHash in c.parents) {
						var parentRow = rowByHash.get(pHash);
						if (parentRow != null && parentRow.rowIndex > row.rowIndex) {
							var edgePublic = c.isPublic && parentRow.column == 0 && row.column == 0;
							connectRows(rows, row, parentRow, edgePublic ? 0 : row.colorIndex, false, edgePublic);
						}
					}
				case TrunkElision(_):
					var above = row.rowIndex - 1 >= 0 ? rows[row.rowIndex - 1] : null;
					var below = row.rowIndex + 1 < rows.length ? rows[row.rowIndex + 1] : null;
					if (above != null && below != null) {
						addRail(above.bottomVerticals, new SmartLogRail(0, 0, true, true));
						addRail(row.passThroughs, new SmartLogRail(0, 0, true, true));
						addRail(below.topVerticals, new SmartLogRail(0, 0, true, true));
					}
			}
		}

		return new SmartLogGraph(rows, maxColumns, nextStackId - 1, rowByHash, stackByHash);
	}

	static function compareSubtrees(a:SmartLogCommit, b:SmartLogCommit,
			childrenOf:Map<String, Array<SmartLogCommit>>, headAncestors:Map<String, Bool>):Int {
		var aHead = containsHeadSubtree(a, childrenOf, headAncestors);
		var bHead = containsHeadSubtree(b, childrenOf, headAncestors);
		if (aHead != bHead) return aHead ? -1 : 1;
		return b.timestamp - a.timestamp;
	}

	static function nextNonHeadColor(current:Int):Int {
		// Cycle strictly within non-HEAD stack palette 2..6 so sibling forks never collide with HEAD lane color 1.
		return current < 2 || current >= 6 ? 2 : current + 1;
	}

	static function connectRows(rows:Array<SmartLogGraphRow>, child:SmartLogGraphRow, parent:SmartLogGraphRow,
			colorIndex:Int, dashed:Bool, isPublic:Bool):Void {
		if (child.column == parent.column) {
			addRail(child.bottomVerticals, new SmartLogRail(child.column, colorIndex, dashed, isPublic));
			var mid = child.rowIndex + 1;
			while (mid < parent.rowIndex) {
				addRail(rows[mid].passThroughs, new SmartLogRail(child.column, colorIndex, dashed, isPublic));
				mid++;
			}
			addRail(parent.topVerticals, new SmartLogRail(parent.column, colorIndex, dashed, isPublic));
		} else {
			addRail(child.bottomVerticals, new SmartLogRail(child.column, colorIndex, dashed, isPublic));
			var mid = child.rowIndex + 1;
			while (mid < parent.rowIndex) {
				addRail(rows[mid].passThroughs, new SmartLogRail(child.column, colorIndex, dashed, isPublic));
				mid++;
			}
			addCurve(parent.topCurves, new SmartLogCurve(child.column, parent.column, colorIndex, dashed));
		}
	}

	static function addRail(list:Array<SmartLogRail>, rail:SmartLogRail):Void {
		for (existing in list)
			if (existing.column == rail.column && existing.dashed == rail.dashed && existing.isPublic == rail.isPublic)
				return;
		list.push(rail);
	}

	static function addCurve(list:Array<SmartLogCurve>, curve:SmartLogCurve):Void {
		for (existing in list)
			if (existing.fromColumn == curve.fromColumn && existing.toColumn == curve.toColumn)
				return;
		list.push(curve);
	}

	static function placeDraftSubtree(root:SmartLogCommit, column:Int, colorIndex:Int, isHeadStack:Bool,
			childrenOf:Map<String, Array<SmartLogCommit>>, headAncestors:Map<String, Bool>,
			stackByHash:Map<String, SmartLogStackInfo>, placed:Array<PlacedItem>, placedCommits:Map<String, Bool>,
			headHash:Null<String>, workingCopy:Null<SmartLogWorkingCopySummary>):Int {
		if (placedCommits.exists(root.hash)) return column;

		var chain:Array<SmartLogCommit> = [];
		var sideForks:Array<{var parentIndex:Int; var child:SmartLogCommit;}> = [];
		var current:Null<SmartLogCommit> = root;
		var visited:Map<String, Bool> = [];
		while (current != null && !visited.exists(current.hash) && !placedCommits.exists(current.hash)) {
			visited.set(current.hash, true);
			chain.push(current);
			var rawChildren = childrenOf.get(current.hash);
			var draftChildren:Array<SmartLogCommit> = [];
			if (rawChildren != null) {
				for (ch in rawChildren) if (!ch.isPublic && !placedCommits.exists(ch.hash) && !visited.exists(ch.hash))
					draftChildren.push(ch);
			}
			if (draftChildren.length == 0) {
				current = null;
			} else {
				draftChildren.sort(function(a, b) return compareSubtrees(a, b, childrenOf, headAncestors));
				var primary = draftChildren[0];
				for (k in 1...draftChildren.length) {
					sideForks.push({parentIndex: chain.length - 1, child: draftChildren[k]});
				}
				current = primary;
			}
		}

		var nextCol = column + 1;
		var forkColorCursor = colorIndex;
		var idx = chain.length - 1;
		while (idx >= 0) {
			var commit = chain[idx];
			for (fork in sideForks) {
				if (fork.parentIndex == idx && !placedCommits.exists(fork.child.hash)) {
					var forkHead = containsHeadSubtree(fork.child, childrenOf, headAncestors);
					forkColorCursor = forkHead ? 1 : nextNonHeadColor(forkColorCursor);
					nextCol = placeDraftSubtree(fork.child, nextCol, forkColorCursor, forkHead, childrenOf, headAncestors,
						stackByHash, placed, placedCommits, headHash, workingCopy);
				}
			}
			if (headHash != null && commit.hash == headHash && workingCopy != null && workingCopy.isDirty()) {
				placed.push({
					key: "wc:" + commit.hash,
					kind: SmartLogRowKind.WorkingCopy(commit.hash, workingCopy),
					column: column,
					colorIndex: colorIndex,
					isHeadStack: true,
					stackInfo: null
				});
			}
			placed.push({
				key: "commit:" + commit.hash,
				kind: SmartLogRowKind.Commit(commit),
				column: column,
				colorIndex: colorIndex,
				isHeadStack: isHeadStack,
				stackInfo: stackByHash.get(commit.hash)
			});
			placedCommits.set(commit.hash, true);
			idx--;
		}
		return nextCol;
	}

	static function findPublicAnchor(commit:SmartLogCommit, byHash:Map<String, SmartLogCommit>):Null<String> {
		var visited:Map<String, Bool> = [];
		var queue:Array<SmartLogCommit> = [commit];
		while (queue.length > 0) {
			var cur = queue.shift();
			if (cur == null || visited.exists(cur.hash)) continue;
			visited.set(cur.hash, true);
			for (p in cur.parents) {
				var parent = byHash.get(p);
				if (parent == null) continue;
				if (parent.isPublic) return parent.hash;
				if (!visited.exists(parent.hash)) queue.push(parent);
			}
		}
		return null;
	}

	static function containsHeadSubtree(root:SmartLogCommit, childrenOf:Map<String, Array<SmartLogCommit>>,
			headAncestors:Map<String, Bool>):Bool {
		if (headAncestors.exists(root.hash)) return true;
		var visited:Map<String, Bool> = [];
		var stack:Array<SmartLogCommit> = [root];
		while (stack.length > 0) {
			var cur = stack.pop();
			if (cur == null || visited.exists(cur.hash)) continue;
			visited.set(cur.hash, true);
			if (cur.isHead || headAncestors.exists(cur.hash)) return true;
			var kids = childrenOf.get(cur.hash);
			if (kids != null) for (k in kids) if (!k.isPublic && !visited.exists(k.hash)) stack.push(k);
		}
		return false;
	}

	static function annotateStack(root:SmartLogCommit, stackId:Int, baseHash:Null<String>,
			childrenOf:Map<String, Array<SmartLogCommit>>, headAncestors:Map<String, Bool>,
			stackByHash:Map<String, SmartLogStackInfo>):Void {
		var members:Array<SmartLogCommit> = [];
		var queue:Array<SmartLogCommit> = [root];
		var localSeen:Map<String, Bool> = [];
		while (queue.length > 0) {
			var cur = queue.shift();
			if (cur == null || localSeen.exists(cur.hash)) continue;
			localSeen.set(cur.hash, true);
			members.push(cur);
			var kids = childrenOf.get(cur.hash);
			if (kids != null) for (k in kids) if (!k.isPublic && !localSeen.exists(k.hash)) queue.push(k);
		}
		for (m in members) {
			if (stackByHash.exists(m.hash)) continue;
			var tip = findTip(m, childrenOf, headAncestors);
			stackByHash.set(m.hash, new SmartLogStackInfo(stackId, baseHash, tip, members.length));
		}
	}

	static function findTip(start:SmartLogCommit, childrenOf:Map<String, Array<SmartLogCommit>>,
			headAncestors:Map<String, Bool>):String {
		var cur = start;
		var guard:Map<String, Bool> = [];
		while (!guard.exists(cur.hash)) {
			guard.set(cur.hash, true);
			var kids = childrenOf.get(cur.hash);
			var draftKids:Array<SmartLogCommit> = [];
			if (kids != null) for (k in kids) if (!k.isPublic && !guard.exists(k.hash)) draftKids.push(k);
			if (draftKids.length == 0) return cur.hash;
			draftKids.sort(function(a, b) return compareSubtrees(a, b, childrenOf, headAncestors));
			cur = draftKids[0];
		}
		return cur.hash;
	}

	static function topoSortNewestFirst(nodes:Array<SmartLogCommit>, byHash:Map<String, SmartLogCommit>):Array<SmartLogCommit> {
		if (nodes.length <= 1) return nodes.copy();
		var inSet:Map<String, Bool> = [];
		for (n in nodes) inSet.set(n.hash, true);
		var childCount:Map<String, Int> = [];
		var parentsInSet:Map<String, Array<String>> = [];
		for (n in nodes) {
			childCount.set(n.hash, 0);
			parentsInSet.set(n.hash, []);
		}
		for (n in nodes) {
			for (p in n.parents) {
				if (inSet.exists(p)) {
					parentsInSet.get(n.hash).push(p);
					childCount.set(p, (childCount.get(p) == null ? 0 : childCount.get(p)) + 1);
				}
			}
		}
		var ready:Array<SmartLogCommit> = [];
		for (n in nodes) if (childCount.get(n.hash) == 0) ready.push(n);
		var result:Array<SmartLogCommit> = [];
		while (ready.length > 0) {
			ready.sort(function(a, b) return b.timestamp - a.timestamp);
			var pick = ready.shift();
			if (pick == null) break;
			result.push(pick);
			var ps = parentsInSet.get(pick.hash);
			if (ps != null) for (p in ps) {
				var rem = (childCount.get(p) == null ? 0 : childCount.get(p)) - 1;
				childCount.set(p, rem);
				if (rem == 0) {
					var pCommit = byHash.get(p);
					if (pCommit != null) ready.push(pCommit);
				}
			}
		}
		if (result.length < nodes.length) {
			for (n in nodes) if (result.indexOf(n) < 0) result.push(n);
		}
		return result;
	}
}
