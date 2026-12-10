package workspace.provider;

import haxe.io.Bytes;
import workspace.service.WorkspaceAgentProtocol.AgentContentChunk;

private typedef ContentEntry = {
 var key:String;
 var token:String;
 var bytes:Null<Bytes>;
 var chunks:Null<Array<Bytes>>;
 var tailUsed:Int;
 var length:Int;
 var allocated:Int;
 var partial:Bool;
}

/** Process-wide bounded snapshots for assistant messages; wire previews remain small. */
class AgentContentCache {
 public static inline final MAX_MESSAGE = 256 * 1024;
 public static inline final MAX_TOTAL = 4 * 1024 * 1024;
 public static inline final CHUNK = 24 * 1024;
 static var entries:Array<ContentEntry> = [];
 static var byKey:Map<String, ContentEntry> = new Map<String, ContentEntry>();
 static var used:Int = 0;
 static var serial:Int = 0;
 static inline function find(key:String):Null<ContentEntry> return byKey.get(key);
 static function retain(entry:ContentEntry):Void {
  var last = entries.length - 1;
  if (last < 0 || entries[last] != entry) { entries.remove(entry); entries.push(entry); }
  while (entries.length > 128 || used > MAX_TOTAL) {
   var old = entries.shift() ?? throw "Content cache is empty";
   used -= old.allocated;
   byKey.remove(old.key);
  }
 }
 static function prefixLength(bytes:Bytes, limit:Int):Int {
  if (bytes.length <= limit) return bytes.length;
  var n = limit;
  // UTF-8 continuation bytes mark a cut through a code point.
  while (n > 0 && (bytes.get(n) & 192) == 128) n--;
  return n;
 }
 static inline function blockTarget(currentLength:Int):Int {
  return currentLength < 1024 ? 256 : currentLength < 4096 ? 1024 : 4096;
 }
 static function removeExisting(key:String):Void {
  var old = byKey.get(key);
  if (old != null) { used -= old.allocated; entries.remove(old); byKey.remove(key); }
 }
 public static function replace(key:String, value:String):String {
  removeExisting(key);
  var bytes = Bytes.ofString(value), partial = bytes.length > MAX_MESSAGE;
  var keepLen = prefixLength(bytes, MAX_MESSAGE);
  var data = keepLen == bytes.length ? bytes : bytes.sub(0, keepLen);
  var token = Std.string(++serial);
  var entry:ContentEntry = {
   key:key, token:token, bytes:data, chunks:null, tailUsed:0,
   length:data.length, allocated:data.length, partial:partial
  };
  entries.push(entry); byKey.set(key, entry); used += entry.allocated; retain(entry); return token;
 }
 public static function append(key:String, value:String):Null<String> {
  var entry = find(key); if (entry == null) return null;
  if (entry.partial || value.length == 0) { entry.token = Std.string(++serial); retain(entry); return entry.token; }
  var added = Bytes.ofString(value), remaining = MAX_MESSAGE - entry.length, keepLen = prefixLength(added, remaining);
  var truncated = added.length > keepLen;
  if (keepLen > 0) {
   var chunks = entry.chunks;
   if (chunks == null) {
    chunks = [];
    var existing = entry.bytes;
    if (existing != null && entry.length > 0) { chunks.push(existing); entry.tailUsed = entry.length; }
    else entry.tailUsed = 0;
    entry.bytes = null;
    entry.chunks = chunks;
   }
   var srcPos = 0, left = keepLen;
   if (chunks.length > 0) {
    var tail = chunks[chunks.length - 1];
    var free = tail.length - entry.tailUsed;
    if (free > 0) {
     var take = left < free ? left : free;
     tail.blit(entry.tailUsed, added, srcPos, take);
     entry.tailUsed += take; srcPos += take; left -= take;
    }
   }
   if (left > 0) {
    var curLen = entry.length + srcPos;
    var rem = MAX_MESSAGE - curLen;
    var target = blockTarget(curLen);
    if (srcPos == 0 && left == added.length && left >= target) {
     chunks.push(added);
     entry.tailUsed = left; entry.allocated += left; used += left;
    } else {
     var cap = truncated ? left : (left > target ? left : target);
     if (cap > rem) cap = rem;
     var block = Bytes.alloc(cap);
     block.blit(0, added, srcPos, left);
     chunks.push(block);
     entry.tailUsed = left; entry.allocated += cap; used += cap;
    }
   }
   entry.length += keepLen;
  }
  entry.partial = entry.partial || truncated; entry.token = Std.string(++serial); retain(entry); return entry.token;
 }
 /** Immutable captured source for durable terminal-message retention. */
 public static function snapshot(key:String, token:String):Null<workspace.service.WorkspaceAgentContentPersistence.AgentStoredContent> {
  var entry = find(key); if (entry == null || entry.token != token) return null;
  var flat = entry.bytes;
  if (flat == null) {
   flat = Bytes.alloc(entry.length);
   var chunks = entry.chunks;
   if (chunks != null) {
    var lastIndex = chunks.length - 1, pos = 0;
    for (i in 0...chunks.length) {
     var c = chunks[i], cLen = i == lastIndex ? entry.tailUsed : c.length;
     if (cLen > 0) { flat.blit(pos, c, 0, cLen); pos += cLen; }
    }
   }
   var slack = entry.allocated - entry.length;
   if (slack != 0) { entry.allocated = entry.length; used -= slack; }
   entry.bytes = flat; entry.chunks = null; entry.tailUsed = 0;
  }
  return {bytes:flat, partial:entry.partial};
 }
 /** Restore a verified source while preserving a still-published token when requested. */
 public static function recover(key:String, bytes:Bytes, partial:Bool, ?token:String):String {
  if (bytes == null || bytes.length > MAX_MESSAGE || !workspace.TextFileContent.validUtf8(bytes)) throw "Invalid retained response";
  removeExisting(key);
  var version = token == null ? Std.string(++serial) : token;
  var entry:ContentEntry = {
   key:key, token:version, bytes:bytes, chunks:null, tailUsed:0,
   length:bytes.length, allocated:bytes.length, partial:partial
  };
  entries.push(entry); byKey.set(key, entry); used += entry.allocated; retain(entry); return version;
 }
 public static function chunk(key:String, token:String, offset:Int):Null<AgentContentChunk> {
  var entry = find(key); if (entry == null || token != entry.token || offset < 0 || offset > entry.length) return null;
  retain(entry);
  var count = entry.length - offset;
  if (count > CHUNK) count = CHUNK;
  var flat = entry.bytes;
  var slice:Bytes;
  if (flat != null) {
   slice = flat.sub(offset, count);
  } else {
   slice = Bytes.alloc(count);
   var chunks = entry.chunks;
   if (count > 0 && chunks != null) {
    var lastIndex = chunks.length - 1, pos = 0, written = 0;
    for (i in 0...chunks.length) {
     var c = chunks[i], cLen = i == lastIndex ? entry.tailUsed : c.length;
     if (pos + cLen > offset) {
      var start = offset > pos ? offset - pos : 0;
      var avail = cLen - start;
      var take = count - written;
      if (avail < take) take = avail;
      slice.blit(written, c, start, take);
      written += take;
      if (written == count) break;
     }
     pos += cLen;
    }
   }
  }
  return {token:entry.token, offset:offset, total:entry.length, bytes:slice, partial:entry.partial};
 }
}
