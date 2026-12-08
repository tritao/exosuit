package workspace.provider;

import haxe.crypto.Base64;
import haxe.io.Bytes;
import workspace.service.WorkspaceAgentProtocol;

typedef NativePage = {var cursor:String; var next:Null<String>; var conversation:CodexConversation;}

/** Small refetchable cache; opaque native cursor remains the source of truth. */
class CodexHistoryPages {
 static inline final MAX_PAGES=8;
 public static inline final CURSOR_BASE=1000000000;
 public static inline final MAX_HANDLES=1024;
 static inline final MAX_HANDLE_BYTES=512*1024;
 static inline final MAX_CURSOR_CHARS=2048;
 static inline final MAX_CURSOR_BYTES=6144;
 static inline final MAX_ENVELOPE_CHARS=8448;
 final pages:Array<NativePage> = [];
 final handles:Map<Int,String> = [];
 final reverseHandles:Map<String,Int> = [];
 /** LRU order of evictable handles (CURSOR_BASE - 1 is pinned and excluded); oldest-used at index 0. */
 final handleOrder:Array<Int> = [];
 var handleCount:Int = 0;
 var handleBytes:Int = 0;
 public var first:Null<String> = null;
 final imageIdentity:Null<(String,String,String)->Null<String>>;
 public function new(?imageIdentity:(String,String,String)->Null<String>) {this.imageIdentity=imageIdentity;}
 public function reset(next:Null<String>):Void {
  pages.truncate(0); handles.clear(); reverseHandles.clear(); handleOrder.truncate(0);
  handleCount = 0; handleBytes = 0;
  first = next == null || next == "" ? null : next;
 }
 static function number(epoch:String,value:String):Null<Int> {
  if(value == null) return null;
  var parts=value.split(":");
  if(parts.length!=2 || parts[0]!=epoch) return null;
  var n=Std.parseInt(parts[1]);
  return n!=null && n>=0 && n<CURSOR_BASE && Std.string(n)==parts[1] ? n : null;
 }
 public static function isNative(value:String):Bool {
  if(value==null) return false;
  var parts=value.split(":");if(parts.length!=2) return false;
  var n=Std.parseInt(parts[1]);return n!=null && n>=0 && n<CURSOR_BASE && Std.string(n)==parts[1];
 }
 public function firstCursor(epoch:String):Null<String> {
  if(first==null) return null;
  var key = CURSOR_BASE - 1;
  var existing = handles.get(key);
  if (existing != first) {
   if (existing != null) { reverseHandles.remove(existing); handleBytes -= existing.length; }
   else handleCount++;
   handles.set(key, first);
   reverseHandles.set(first, key);
   handleBytes += first.length;
  }
  return epoch + ":" + key;
 }
 public function resolve(epoch:String,value:String):Null<String> {
  var n=number(epoch,value);
  if (n == null) return null;
  var resolved = handles.get(n);
  if (resolved != null && n != CURSOR_BASE - 1) touchHandle(n);
  return resolved;
 }
 function touchHandle(id:Int):Void {
  var index = handleOrder.indexOf(id);
  if (index >= 0 && index != handleOrder.length - 1) {
   handleOrder.splice(index, 1);
   handleOrder.push(id);
  }
 }
 function evictOldestHandle():Bool {
  if (handleOrder.length == 0) return false;
  var shifted = handleOrder.shift();
  if (shifted == null) return false;
  var victim:Int = shifted;
  var old = handles.get(victim);
  if (old != null) {
   handles.remove(victim);
   reverseHandles.remove(old);
   handleCount--;
   handleBytes -= old.length;
  }
  return true;
 }
 static function validNativeCursor(nativeCursor:String):Bool {
  if (nativeCursor == null || nativeCursor == "" || nativeCursor.length > MAX_CURSOR_CHARS) return false;
  return Bytes.ofString(nativeCursor).length <= MAX_CURSOR_BYTES;
 }
 public function following(epoch:String,current:String,nativeNext:String):Null<String> {
  var n=number(epoch,current);
  if(n==null || !validNativeCursor(nativeNext) || n<=0) return null;
  var target=n-1, existing=handles.get(target);
  if(existing!=null) {
   if (existing != nativeNext) return null;
   if (target != CURSOR_BASE - 1) touchHandle(target);
   return epoch+":"+target;
  }
  if (reverseHandles.exists(nativeNext)) return null;
  while (handleCount >= MAX_HANDLES || (handleBytes + nativeNext.length > MAX_HANDLE_BYTES && handleOrder.length > 0)) {
   if (!evictOldestHandle()) return null;
  }
  handles.set(target, nativeNext);
  reverseHandles.set(nativeNext, target);
  if (target != CURSOR_BASE - 1) handleOrder.push(target);
  handleCount++;
  handleBytes += nativeNext.length;
  return epoch+":"+target;
 }
 public static function cursor(epoch:String,nativeCursor:String):Null<String> {
  if(nativeCursor == null || nativeCursor == "" || nativeCursor.length > MAX_CURSOR_CHARS || Bytes.ofString(nativeCursor).length > MAX_CURSOR_BYTES) return null;
  return "n:" + epoch + ":" + Base64.encode(Bytes.ofString(nativeCursor));
 }
 public static function decode(epoch:String,cursor:String):Null<String> {
  var prefix="n:"+epoch+":";
  if(cursor == null || !StringTools.startsWith(cursor,prefix) || cursor.length > MAX_ENVELOPE_CHARS) return null;
  try {
   var part=cursor.substr(prefix.length), decoded=Base64.decode(part), value=decoded.toString();
   if(decoded.length == 0 || decoded.length > MAX_CURSOR_BYTES || value.length > MAX_CURSOR_CHARS || Base64.encode(decoded)!=part || !workspace.TextFileContent.validUtf8(decoded)) return null;
   return value;
  } catch (_:Dynamic) return null;
 }
 public static function validNext(epoch:String,current:String,next:String,count:Int):Bool
  return next == "" || (next != current && count > 0 && validNativeCursor(next));
 public function get(cursor:String):Null<NativePage> {
  for(page in pages) if(page.cursor==cursor) {pages.remove(page);pages.push(page);return page;}
  return null;
 }
 public function remember(cursor:String,next:Null<String>,data:Array<Dynamic>):NativePage {
  for(existing in pages.copy()) if(existing.cursor==cursor) pages.remove(existing);
  var conversation=new CodexConversation(imageIdentity);conversation.history(data);
  var page:NativePage={cursor:cursor,next:next,conversation:conversation};
  pages.push(page);if(pages.length>MAX_PAGES) pages.shift();return page;
 }
 public function content(turn:String,id:String,token:String,offset:Int):Null<AgentContentChunk> {
  for(page in pages) {var result=page.conversation.content(turn,id,token,offset);if(result!=null) return result;}
  return null;
 }
 public static function merge(page:NativePage,live:CodexConversation):Array<AgentActivityItem> {
  return [for(item in page.conversation.items()) {
   var current=live.current(item.turn,item.id);
   current == null ? item : current;
  }];
 }
}
