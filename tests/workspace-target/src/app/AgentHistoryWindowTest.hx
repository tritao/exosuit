package app;

import std.wire.MessagePack;
import workspace.client.AgentHistoryWindow;
import workspace.service.WorkspaceAgentProtocol.AgentActivityItem;
import workspace.service.WorkspaceAgentProtocol.AgentFileChange;
import workspace.service.WorkspaceAgentProtocol.AgentMessageImage;

/** Verifies zero-allocation byte estimation and exact boundary equivalence of AgentHistoryWindow.within. */
class AgentHistoryWindowTest {
	static function require(value:Bool, message:String):Void { if (!value) throw message; }

	static function repeat(part:String, count:Int):String {
		var result = "", chunk = part, remaining = count;
		while (remaining > 0) {
			if ((remaining & 1) != 0) result += chunk;
			remaining >>= 1;
			if (remaining > 0) chunk += chunk;
		}
		return result;
	}

	static function item(id:String, turn:String, kind:String, title:String, text:String, detail:String, state:String,
			truncated:Bool, ?files:Null<Array<AgentFileChange>>, ?contentToken:Null<String>,
			?images:Null<Array<AgentMessageImage>>, ?contentDigest:Null<String>,
			?imagePath:Null<String>):AgentActivityItem
		return {
			id: id,
			turn: turn,
			kind: kind,
			title: title,
			text: text,
			detail: detail,
			state: state,
			truncated: truncated,
			files: files,
			contentToken: contentToken,
			images: images,
			contentDigest: contentDigest,
			imagePath: imagePath
		};

	static function assertExact(items:Array<AgentActivityItem>, label:String):Int {
		var actual = MessagePack.encode(items).length;
		var estimated = AgentHistoryWindow.estimatedBytes(items);
		require(estimated == actual, '$label: estimated $estimated != actual $actual');
		require(AgentHistoryWindow.withinLimit(items, AgentHistoryWindow.MAX_ITEMS, actual),
			'$label: withinLimit rejected exact byte count $actual');
		require(!AgentHistoryWindow.withinLimit(items, AgentHistoryWindow.MAX_ITEMS, actual - 1),
			'$label: withinLimit accepted actual - 1 (${actual - 1})');
		require(AgentHistoryWindow.withinLimit(items, AgentHistoryWindow.MAX_ITEMS, actual + 1),
			'$label: withinLimit rejected actual + 1 (${actual + 1})');
		return actual;
	}

	public static function run():Void {
		// 1. Empty array and array header cutoffs (15 vs 16 items, and MAX_ITEMS vs MAX_ITEMS + 1).
		var empty:Array<AgentActivityItem> = [];
		var emptyBytes = assertExact(empty, "empty");
		require(emptyBytes == 1 && !AgentHistoryWindow.withinLimit(empty, 1, 0), "empty array header bytes");

		var fifteen:Array<AgentActivityItem> = [
			for (i in 0...15) item('i$i', "t0", "agentMessage", "", "ok", "", "completed", false)
		];
		assertExact(fifteen, "15 items (fixarray)");
		var sixteen = fifteen.copy();
		sixteen.push(item("i15", "t0", "agentMessage", "", "ok", "", "completed", false));
		assertExact(sixteen, "16 items (array16)");

		var atMaxItems:Array<AgentActivityItem> = [
			for (i in 0...AgentHistoryWindow.MAX_ITEMS) item('m$i', "t", "agentMessage", "", "", "", "completed", false)
		];
		assertExact(atMaxItems, "MAX_ITEMS");
		require(AgentHistoryWindow.within(atMaxItems), "MAX_ITEMS minimal items should fit");
		var overMaxItems = atMaxItems.copy();
		overMaxItems.push(item("extra", "t", "agentMessage", "", "", "", "completed", false));
		require(!AgentHistoryWindow.within(overMaxItems), "MAX_ITEMS + 1 should be rejected");

		// 2. All AgentActivityItem variants: legacy (optional fields omitted), empty collections, populated diffs/tools/images.
		var legacy:AgentActivityItem = {
			id: "old",
			turn: "t1",
			kind: "agentMessage",
			title: "",
			text: "hello",
			detail: "",
			state: "completed",
			truncated: false
		};
		assertExact([legacy], "legacy optional fields omitted");

		var noFiles:Array<AgentFileChange> = [];
		var noImages:Array<AgentMessageImage> = [];
		var emptyCollections = item("empty-cols", "t2", "tool", "bash", "done", "stdout", "completed", true, noFiles, "", noImages, "", "");
		assertExact([emptyCollections], "empty files and images arrays");

		var rich = item(
			"diff-1",
			"turn-42",
			"fileChange",
			"Edit files",
			"Updated 2 files 🚀",
			"@@ -1,2 +1,2 @@\n-old café\n+new 日本語\n",
			"completed",
			true,
			[
				{path: "src/Alpha.hx", kind: "update", offset: 0, length: 18, truncated: false},
				{path: "src/日本語/Émoji😀.hx", kind: "add", offset: 18, length: 24, truncated: true}
			],
			"tok-abc-123",
			[{id: "img-1"}, {id: null}, {id: "img-é-😀"}],
			"sha256:0123456789abcdef0123456789abcdef",
			"/workspace/assets/preview-😀.png"
		);
		assertExact([rich, legacy, emptyCollections], "mixed rich/legacy/empty items");

		// 3. String length header boundaries (31/32, 255/256, 65535/65536) across ASCII and multibyte UTF-8.
		for (len in [0, 1, 31, 32, 255, 256, 65535, 65536]) {
			var s = repeat("a", len);
			assertExact([item("s", "t", "agentMessage", "", s, "", "completed", false)], 'ascii len $len');
		}
		// Multibyte UTF-8 where UTF-16 length <= 31 but UTF-8 byte length crosses 32 (and 256).
		assertExact([item("u2-30", "t", "agentMessage", "", repeat("é", 15), "", "completed", false)], "2-byte utf8 30B");
		assertExact([item("u2-32", "t", "agentMessage", "", repeat("é", 16), "", "completed", false)], "2-byte utf8 32B");
		assertExact([item("u3-33", "t", "agentMessage", "", repeat("中", 11), "", "completed", false)], "3-byte utf8 33B");
		assertExact([item("u4-28", "t", "agentMessage", "", repeat("😀", 7), "", "completed", false)], "4-byte emoji 28B");
		assertExact([item("u4-32", "t", "agentMessage", "", repeat("😀", 8), "", "completed", false)], "4-byte emoji 32B");
		assertExact([item("u4-256", "t", "agentMessage", "", repeat("😀", 64), "", "completed", false)], "4-byte emoji 256B");

		// 4. All MessagePack signed/unsigned integer width boundaries in AgentFileChange.offset & length.
		var intBoundaries = [
			0, 127, 128, 255, 256, 65535, 65536, 2147483647,
			-1, -32, -33, -128, -129, -32768, -32769, -2147483647 - 1
		];
		for (v in intBoundaries) {
			var withInt = item("f", "t", "fileChange", "", "", "", "completed", false, [
				{path: "a.hx", kind: "update", offset: v, length: v, truncated: false}
			]);
			assertExact([withInt], 'int boundary $v');
		}
		// Array16 header for nested files & images (> 15 entries).
		var manyFiles:Array<AgentFileChange> = [
			for (i in 0...16) {path: 'f$i.hx', kind: "update", offset: i * 10, length: 10, truncated: false}
		];
		var manyImages:Array<AgentMessageImage> = [for (i in 0...16) {id: 'img-$i'}];
		assertExact([item("many", "t", "fileChange", "", "", "", "completed", false, manyFiles, null, manyImages)],
			"16 files and 16 images");

		// 5. Real MAX_BYTES (4 MiB) exact boundary: MAX_BYTES - 1, MAX_BYTES, MAX_BYTES + 1.
		var probe = item("big", "t", "agentMessage", "title", repeat("x", 70000), "", "completed", false);
		var probeBytes = MessagePack.encode([probe]).length;
		var baseOverhead = probeBytes - 70000;
		var exactTextLen = AgentHistoryWindow.MAX_BYTES - baseOverhead;
		var atMinus1 = [item("big", "t", "agentMessage", "title", repeat("x", exactTextLen - 1), "", "completed", false)];
		var atExact = [item("big", "t", "agentMessage", "title", repeat("x", exactTextLen), "", "completed", false)];
		var atPlus1 = [item("big", "t", "agentMessage", "title", repeat("x", exactTextLen + 1), "", "completed", false)];

		require(AgentHistoryWindow.estimatedBytes(atMinus1) == AgentHistoryWindow.MAX_BYTES - 1
			&& MessagePack.encode(atMinus1).length == AgentHistoryWindow.MAX_BYTES - 1
			&& AgentHistoryWindow.within(atMinus1), "MAX_BYTES - 1 boundary failed");
		require(AgentHistoryWindow.estimatedBytes(atExact) == AgentHistoryWindow.MAX_BYTES
			&& MessagePack.encode(atExact).length == AgentHistoryWindow.MAX_BYTES
			&& AgentHistoryWindow.within(atExact), "MAX_BYTES exact boundary failed");
		require(AgentHistoryWindow.estimatedBytes(atPlus1) == AgentHistoryWindow.MAX_BYTES + 1
			&& MessagePack.encode(atPlus1).length == AgentHistoryWindow.MAX_BYTES + 1
			&& !AgentHistoryWindow.within(atPlus1), "MAX_BYTES + 1 boundary failed");

		// 6. Invalid null items / required fields fail closed (never throw, match MessagePack.encode catch).
		var absentItems:Null<Array<AgentActivityItem>> = null;
		var unsafeItems:Array<AgentActivityItem> = cast absentItems;
		var absentItem:Null<AgentActivityItem> = null;
		var absentText:Null<String> = null;
		var absentFile:Null<AgentFileChange> = null;
		var absentImage:Null<AgentMessageImage> = null;
		var unsafeItem:AgentActivityItem = cast absentItem;
		var unsafeText:String = cast absentText;
		var unsafeFile:AgentFileChange = cast absentFile;
		var unsafeImage:AgentMessageImage = cast absentImage;
		var nullItemList:Array<AgentActivityItem> = [unsafeItem];
		var nullTextList:Array<AgentActivityItem> = [item("n", "t", "agentMessage", "", unsafeText, "", "completed", false)];
		var nullFileList:Array<AgentActivityItem> = [item("nf", "t", "fileChange", "", "", "", "completed", false, [unsafeFile])];
		var nullFilePathList:Array<AgentActivityItem> = [
			item("nfp", "t", "fileChange", "", "", "", "completed", false, [{path: unsafeText, kind: "add", offset: 0, length: 0, truncated: false}])
		];
		var nullFileKindList:Array<AgentActivityItem> = [
			item("nfk", "t", "fileChange", "", "", "", "completed", false, [{path: "a.hx", kind: unsafeText, offset: 0, length: 0, truncated: false}])
		];
		var nullImageList:Array<AgentActivityItem> = [item("ni", "t", "agentMessage", "", "", "", "completed", false, null, null, [unsafeImage])];
		for (bad in [unsafeItems, nullItemList, nullTextList, nullFileList, nullFilePathList, nullFileKindList, nullImageList]) {
			require(AgentHistoryWindow.estimatedBytes(bad) == -1, "invalid null input did not return -1");
			require(!AgentHistoryWindow.within(bad), "invalid null input was accepted by within");
		}
	}
}
