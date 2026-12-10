package app;

import haxe.io.Bytes;
import haxe.io.BytesBuffer;
import workspace.provider.AgentContentCache;

/** Unit tests for chunked streaming append, multi-chunk reads, immutability, and LRU/budget eviction. */
class AgentContentCacheTest {
 static function require(ok:Bool, message:String):Void if (!ok) throw message;

 static function readAll(key:String, token:String, expectedPartial:Bool = false):Bytes {
  var data = new BytesBuffer(), offset = 0;
  while (true) {
   var part = AgentContentCache.chunk(key, token, offset);
   if (part == null) throw "Missing chunk at offset " + offset + " for " + key;
   require(part.token == token && part.offset == offset && part.partial == expectedPartial
    && part.bytes.length <= AgentContentCache.CHUNK, "Chunk contract violated for " + key);
   if (part.bytes.length > 0) data.addBytes(part.bytes, 0, part.bytes.length);
   offset += part.bytes.length;
   if (offset == part.total) break;
   require(part.bytes.length > 0, "Chunk read did not advance for " + key);
  }
  return data.getBytes();
 }

 static function addStr(buf:BytesBuffer, s:String):Void {
  var b = Bytes.ofString(s);
  if (b.length > 0) buf.addBytes(b, 0, b.length);
 }

 static function expectToken(value:Null<String>, message:String):String {
  if (value == null) throw message;
  return value;
 }

 public static function run():Void {
  // 1. Missing key & empty append semantics.
  require(AgentContentCache.append("cache-test:missing", "abc") == null, "Append on missing key returned a token");
  var emptyKey = "cache-test:empty";
  var t0 = AgentContentCache.replace(emptyKey, "");
  var emptyChunk = AgentContentCache.chunk(emptyKey, t0, 0);
  require(emptyChunk != null && emptyChunk.total == 0 && emptyChunk.bytes.length == 0 && !emptyChunk.partial,
   "Empty entry chunk contract failed");
  require(AgentContentCache.chunk(emptyKey, t0, -1) == null && AgentContentCache.chunk(emptyKey, t0, 1) == null,
   "Out-of-bounds offset accepted on empty entry");
  var t1 = expectToken(AgentContentCache.append(emptyKey, ""), "Empty append returned null");
  require(t1 != t0 && AgentContentCache.chunk(emptyKey, t0, 0) == null, "Empty append did not advance token");

  // 2. Many small mixed ASCII/UTF-8 appends across 256B, 1KiB, 4KiB blocks and 24KiB CHUNK boundaries.
  var streamKey = "cache-test:stream";
  var expectedBuf = new BytesBuffer();
  var tok = AgentContentCache.replace(streamKey, "seed:");
  addStr(expectedBuf, "seed:");
  var pieces = ["alpha-0123456789-", "雪界é-", "😀-line\n", "beta_chunk_payload_"];
  for (i in 0...3000) {
   var delta = pieces[i % pieces.length] + Std.string(i) + ";";
   tok = expectToken(AgentContentCache.append(streamKey, delta), "Append failed during stream at " + i);
   addStr(expectedBuf, delta);
  }
  var expected = expectedBuf.getBytes();
  require(expected.length > AgentContentCache.CHUNK * 2, "Stream fixture did not span multiple CHUNK reads");

  // Verify chunk reads BEFORE snapshot() flattens the entry.
  var assembled = readAll(streamKey, tok, false);
  require(assembled.compare(expected) == 0, "Chunked stream reassembly differed from expected bytes");

  // Verify boundary offsets across internal block seams (256, 1024, 4096) and end of stream.
  var offsets = [0, 1, 4, 5, 255, 256, 257, 1023, 1024, 1025, 4095, 4096, 4097, AgentContentCache.CHUNK - 1,
   AgentContentCache.CHUNK, expected.length - 1, expected.length];
  for (off in offsets) {
   var c = AgentContentCache.chunk(streamKey, tok, off);
   if (c == null) throw "Boundary chunk missing at offset " + off;
   var wantLen = expected.length - off;
   if (wantLen > AgentContentCache.CHUNK) wantLen = AgentContentCache.CHUNK;
   require(c.offset == off && c.total == expected.length && c.bytes.length == wantLen
    && c.bytes.compare(expected.sub(off, wantLen)) == 0, "Boundary chunk mismatch at offset " + off);
  }
  require(AgentContentCache.chunk(streamKey, tok, -1) == null
   && AgentContentCache.chunk(streamKey, tok, expected.length + 1) == null
   && AgentContentCache.chunk(streamKey, "wrong-token", 0) == null, "Invalid chunk request was accepted");

  // 3. snapshot() returns exact bytes and stays immutable if append() runs later.
  var snap = AgentContentCache.snapshot(streamKey, tok);
  if (snap == null) throw "Snapshot missing for streamed entry";
  require(!snap.partial && snap.bytes.compare(expected) == 0, "Snapshot bytes differed from streamed content");
  var snapCopy = snap.bytes.sub(0, snap.bytes.length);
  var tokAfterSnap = expectToken(AgentContentCache.append(streamKey, "+post-snapshot"), "Post-snapshot append failed");
  require(snap.bytes.compare(snapCopy) == 0, "Post-snapshot append mutated previously captured snapshot bytes");
  require(AgentContentCache.chunk(streamKey, tok, 0) == null && AgentContentCache.snapshot(streamKey, tok) == null,
   "Stale token survived post-snapshot append");
  addStr(expectedBuf, "+post-snapshot");
  var expectedAfterSnap = expectedBuf.getBytes();
  require(readAll(streamKey, tokAfterSnap, false).compare(expectedAfterSnap) == 0,
   "Post-snapshot chunk read lost appended tail");
  var snap2 = AgentContentCache.snapshot(streamKey, tokAfterSnap);
  require(snap2 != null && !snap2.partial && snap2.bytes.compare(expectedAfterSnap) == 0,
   "Post-snapshot second snapshot mismatched");

  // 4. recover() preserves caller's Bytes immutability on subsequent append; replace() invalidates old token.
  var recKey = "cache-test:recover";
  var orig = Bytes.ofString("recovered-body");
  var recTok = AgentContentCache.recover(recKey, orig, false, "cache-test-pinned");
  require(recTok == "cache-test-pinned", "Recover did not preserve explicit token");
  var recTok2 = expectToken(AgentContentCache.append(recKey, "-appended"), "Append after recover failed");
  require(orig.toString() == "recovered-body", "Append mutated caller Bytes passed to recover");
  var recSnap = AgentContentCache.snapshot(recKey, recTok2);
  require(recSnap != null && recSnap.bytes.toString() == "recovered-body-appended", "Recover+append content mismatch");
  var repTok = AgentContentCache.replace(recKey, "overwritten");
  require(AgentContentCache.chunk(recKey, recTok2, 0) == null && AgentContentCache.snapshot(recKey, recTok2) == null,
   "Replace did not invalidate prior token");
  require(readAll(recKey, repTok, false).toString() == "overwritten", "Replace did not overwrite entry");

  // 5. High-volume streaming: 4,096 small appends totaling exact MAX_MESSAGE (256 KiB), plus truncation & UTF-8 boundary.
  var hvKey = "cache-test:high-volume";
  var hvExpected = new BytesBuffer();
  var hvTok = AgentContentCache.replace(hvKey, "");
  var unitPrefix = StringTools.rpad("", "a", 56);
  for (i in 0...4096) {
   var tag = StringTools.lpad(Std.string(i), "0", 7) + "\n";
   var delta = unitPrefix + tag;
   hvTok = expectToken(AgentContentCache.append(hvKey, delta), "High-volume append failed at " + i);
   addStr(hvExpected, delta);
  }
  var hvBytes = hvExpected.getBytes();
  require(hvBytes.length == AgentContentCache.MAX_MESSAGE, "High-volume fixture size mismatch");
  require(readAll(hvKey, hvTok, false).compare(hvBytes) == 0, "High-volume chunk read mismatch");
  var hvSnap = AgentContentCache.snapshot(hvKey, hvTok);
  require(hvSnap != null && !hvSnap.partial && hvSnap.bytes.compare(hvBytes) == 0, "High-volume snapshot mismatch");
  var hvPartialTok = expectToken(AgentContentCache.append(hvKey, "!"), "Overflow append returned null");
  var hvTail = AgentContentCache.chunk(hvKey, hvPartialTok, AgentContentCache.MAX_MESSAGE - 8);
  require(hvTail != null && hvTail.partial && hvTail.total == AgentContentCache.MAX_MESSAGE
   && hvTail.bytes.compare(hvBytes.sub(AgentContentCache.MAX_MESSAGE - 8, 8)) == 0,
   "Overflow append altered MAX_MESSAGE content or failed to mark partial");

  var utf8Key = "cache-test:utf8-partial";
  var utf8Tok = AgentContentCache.replace(utf8Key, StringTools.rpad("", "x", AgentContentCache.MAX_MESSAGE - 2));
  utf8Tok = expectToken(AgentContentCache.append(utf8Key, "é😀"), "UTF-8 boundary append failed");
  utf8Tok = expectToken(AgentContentCache.append(utf8Key, "Z"), "Post-partial UTF-8 append failed");
  var utf8Tail = AgentContentCache.chunk(utf8Key, utf8Tok, AgentContentCache.MAX_MESSAGE - 3);
  require(utf8Tail != null && utf8Tail.partial && utf8Tail.total == AgentContentCache.MAX_MESSAGE
   && utf8Tail.bytes.toString() == "xé", "UTF-8 partial append cut code point or accepted trailing bytes");

  // UTF-8 continuation-byte rewind in prefixLength: remaining=4 cuts mid-4-byte emoji -> keepLen=2 (< remaining).
  var utf8MidKey = "cache-test:utf8-rewind";
  var utf8MidTok = AgentContentCache.replace(utf8MidKey, StringTools.rpad("", "x", AgentContentCache.MAX_MESSAGE - 4));
  utf8MidTok = expectToken(AgentContentCache.append(utf8MidKey, "é😀"), "UTF-8 rewind append failed");
  utf8MidTok = expectToken(AgentContentCache.append(utf8MidKey, "Z"), "Post-partial UTF-8 rewind append failed");
  var utf8MidTail = AgentContentCache.chunk(utf8MidKey, utf8MidTok, AgentContentCache.MAX_MESSAGE - 5);
  require(utf8MidTail != null && utf8MidTail.partial && utf8MidTail.total == AgentContentCache.MAX_MESSAGE - 2
   && utf8MidTail.bytes.toString() == "xé", "UTF-8 continuation rewind failed or accepted post-partial bytes");
  var utf8MidSnap = AgentContentCache.snapshot(utf8MidKey, utf8MidTok);
  require(utf8MidSnap != null && utf8MidSnap.partial && utf8MidSnap.bytes.length == AgentContentCache.MAX_MESSAGE - 2,
   "UTF-8 rewind snapshot length mismatch");

  // UTF-8 continuation-byte rewind to zero bytes kept (remaining=2 cannot fit 4-byte emoji).
  var utf8ZeroKey = "cache-test:utf8-rewind-zero";
  var utf8ZeroTok = AgentContentCache.replace(utf8ZeroKey, StringTools.rpad("", "x", AgentContentCache.MAX_MESSAGE - 2));
  utf8ZeroTok = expectToken(AgentContentCache.append(utf8ZeroKey, "😀"), "Zero-keep UTF-8 rewind append failed");
  utf8ZeroTok = expectToken(AgentContentCache.append(utf8ZeroKey, "Z"), "Post-partial zero-keep append failed");
  var utf8ZeroTail = AgentContentCache.chunk(utf8ZeroKey, utf8ZeroTok, AgentContentCache.MAX_MESSAGE - 3);
  require(utf8ZeroTail != null && utf8ZeroTail.partial && utf8ZeroTail.total == AgentContentCache.MAX_MESSAGE - 2
   && utf8ZeroTail.bytes.toString() == "x", "Zero-keep UTF-8 rewind accepted bytes or lost partial flag");

  // 6. Byte-budget (MAX_TOTAL = 4 MiB) + LRU eviction across streamed entries.
  var fill1k = StringTools.rpad("", "m", 1024);
  var budgetTokens:Array<String> = [];
  for (i in 0...16) {
   var k = "cache-test:budget-" + i;
   var bt = AgentContentCache.replace(k, "");
   for (_ in 0...256) bt = expectToken(AgentContentCache.append(k, fill1k), "Budget stream append failed");
   budgetTokens.push(bt);
  }
  for (i in 0...16) {
   var c = AgentContentCache.chunk("cache-test:budget-" + i, budgetTokens[i], AgentContentCache.MAX_MESSAGE - 4);
   require(c != null && c.total == AgentContentCache.MAX_MESSAGE && c.bytes.toString() == "mmmm",
    "Streamed 4 MiB cache evicted entry " + i + " prematurely");
  }
  // Touch budget-0 so budget-1 becomes LRU; adding budget-16 must evict budget-1 while keeping budget-0.
  require(AgentContentCache.chunk("cache-test:budget-0", budgetTokens[0], 0) != null, "Failed to touch budget-0");
  var extraTok = AgentContentCache.replace("cache-test:budget-16", "");
  extraTok = expectToken(AgentContentCache.append("cache-test:budget-16", fill1k), "Budget-16 append failed");
  require(AgentContentCache.chunk("cache-test:budget-0", budgetTokens[0], 0) != null,
   "LRU promotion did not protect recently read entry under byte budget");
  require(AgentContentCache.chunk("cache-test:budget-1", budgetTokens[1], 0) == null,
   "MAX_TOTAL byte budget did not evict least-recently-used streamed entry");
  require(readAll("cache-test:budget-16", extraTok, false).toString() == fill1k,
   "Newly streamed entry after byte-budget eviction lost content");

  // 7. snapshot() tail-slack reclamation against MAX_TOTAL:
  // 16 entries of (252 KiB + 1 B) each allocate 256 KiB (4,095 B tail slack each, 65,520 B total).
  var slackTokens:Array<String> = [];
  for (i in 0...16) {
   var k = "cache-test:slack-" + i;
   var st = AgentContentCache.replace(k, "");
   for (_ in 0...252) st = expectToken(AgentContentCache.append(k, fill1k), "Slack stream append failed");
   st = expectToken(AgentContentCache.append(k, "!"), "Slack tail append failed");
   slackTokens.push(st);
  }
  for (i in 0...16) {
   var s = AgentContentCache.snapshot("cache-test:slack-" + i, slackTokens[i]);
   require(s != null && !s.partial && s.bytes.length == 252 * 1024 + 1, "Slack snapshot size mismatch for " + i);
  }
  // Exact 65,520 B reclaimed brings total used to MAX_TOTAL without evicting any of the 16 entries.
  var reclaimedLen = 16 * 4095;
  var reclaimedTok = AgentContentCache.replace("cache-test:slack-reclaimed", StringTools.rpad("", "r", reclaimedLen));
  for (i in 0...16) {
   var c = AgentContentCache.chunk("cache-test:slack-" + i, slackTokens[i], 252 * 1024);
   require(c != null && c.bytes.toString() == "!", "Snapshot slack was not reclaimed from MAX_TOTAL budget (evicted " + i + ")");
  }
  require(AgentContentCache.chunk("cache-test:slack-reclaimed", reclaimedTok, 0) != null, "Reclaimed-budget entry missing");
  // One extra byte exceeds MAX_TOTAL (4,194,305 > 4,194,304) and evicts LRU slack-0.
  var overTok = AgentContentCache.replace("cache-test:slack-overflow", "z");
  require(AgentContentCache.chunk("cache-test:slack-0", slackTokens[0], 0) == null,
   "Exact MAX_TOTAL byte accounting after slack reclamation failed to evict slack-0 on +1 byte");
  require(AgentContentCache.chunk("cache-test:slack-1", slackTokens[1], 0) != null
   && AgentContentCache.chunk("cache-test:slack-reclaimed", reclaimedTok, 0) != null
   && readAll("cache-test:slack-overflow", overTok, false).toString() == "z",
   "Unexpected eviction after +1 byte slack-reclamation overflow");

  // 8. Count-cap (128 entries) + LRU eviction.
  var countTokens:Array<String> = [];
  for (i in 0...128) countTokens.push(AgentContentCache.replace("cache-test:count-" + i, "v" + i));
  require(AgentContentCache.chunk("cache-test:count-0", countTokens[0], 0) != null, "Count-0 missing before touch");
  var c128 = AgentContentCache.replace("cache-test:count-128", "v128");
  require(AgentContentCache.chunk("cache-test:count-0", countTokens[0], 0) != null, "Count LRU did not keep touched entry");
  require(AgentContentCache.chunk("cache-test:count-1", countTokens[1], 0) == null, "Count cap (128) did not evict LRU entry");
  require(readAll("cache-test:count-128", c128, false).toString() == "v128", "129th entry content mismatch");

  Sys.println("PASS: AgentContentCache chunked streaming, boundary reads, snapshot/recover immutability, 4096-delta high-volume stream, and LRU/budget eviction");
 }
}
