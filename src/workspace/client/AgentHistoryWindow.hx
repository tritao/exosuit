package workspace.client;

import workspace.service.WorkspaceAgentProtocol.AgentView;
import workspace.service.WorkspaceAgentProtocol.AgentActivityItem;
import workspace.service.WorkspaceAgentProtocol.AgentFileChange;
import workspace.service.WorkspaceAgentProtocol.AgentMessageImage;

/** Bounded, recoverable window; latest and an older reading position are independent. */
class AgentHistoryWindow {
 public static inline final MAX_ITEMS=256;
 public static inline final MAX_BYTES=4*1024*1024;
 static inline final INVALID_ESTIMATE=-1;
 static inline final OVER_LIMIT=-2;
 // Fixed MessagePack overhead for @:wire typedefs in WorkspaceAgentProtocol:
 // AgentActivityItem: 1-byte map(13) + 13 1-byte @:id(1..13) keys + 1-byte truncated Bool = 15.
 static inline final ITEM_FIXED_BYTES=15;
 // AgentFileChange: 1-byte map(5) + 5 1-byte @:id(1..5) keys + 1-byte truncated Bool = 7.
 static inline final FILE_FIXED_BYTES=7;
 // AgentMessageImage: 1-byte map(1) + 1 1-byte @:id(1) key = 2.
 static inline final IMAGE_FIXED_BYTES=2;
 public var loading:Bool=false;
 public var error:Null<String>;
 public var detached:Bool=false;
 public var resetRequired:Bool=false;
 public var cursor:Null<String>;
 public var epoch:Null<String>;
 public var latest:Null<AgentView>;
 public var seen:Map<String,Bool>=[];
 public var pendingDone:Null<Null<String>->Void>;
 public function new() {}
 public static function key(item:AgentActivityItem):String return item.turn.length+":"+item.turn+item.id;
 public static function sameEpoch(a:Null<String>,b:Null<String>):Bool return a != null && b != null && a == b;
 public static function within(items:Array<AgentActivityItem>):Bool
  return withinLimit(items, MAX_ITEMS, MAX_BYTES);
 /** Zero-allocation exact UTF-8 MessagePack byte size for `items`.
  *  Returns -1 for null items or null required fields, or 0x7fffffff on Int saturation.
  *  Must stay in sync with `@:wire` fields of `AgentActivityItem`, `AgentFileChange`, and `AgentMessageImage`. */
 public static function estimatedBytes(items:Array<AgentActivityItem>):Int {
  if (items == null) return INVALID_ESTIMATE;
  var limit=0x7fffffff;
  var remaining=limit - arrayHeaderBytes(items.length);
  for (item in items) {
   remaining=consumeItem(item, remaining);
   if (remaining < 0) return remaining == INVALID_ESTIMATE ? INVALID_ESTIMATE : limit;
  }
  return limit - remaining;
 }
 /** Checks whether `items` fits within `maxItems` and `maxBytes` without allocating a MessagePack buffer. */
 public static function withinLimit(items:Array<AgentActivityItem>, maxItems:Int, maxBytes:Int):Bool {
  if (items == null || items.length > maxItems || maxBytes < 0) return false;
  var header=arrayHeaderBytes(items.length);
  if (header > maxBytes) return false;
  var remaining=maxBytes - header;
  for (item in items) {
   remaining=consumeItem(item, remaining);
   if (remaining < 0) return false;
  }
  return true;
 }
 static inline function arrayHeaderBytes(count:Int):Int
  return count <= 15 ? 1 : (count <= 0xffff ? 3 : 5);
 static inline function stringHeaderBytes(byteLen:Int):Int
  return byteLen <= 31 ? 1 : (byteLen <= 0xff ? 2 : (byteLen <= 0xffff ? 3 : 5));
 static function intBytes(value:Int):Int {
  if (value >= 0) {
   if (value <= 0x7f) return 1;
   if (value <= 0xff) return 2;
   if (value <= 0xffff) return 3;
   return 5;
  }
  if (value >= -32) return 1;
  if (value >= -0x80) return 2;
  if (value >= -0x8000) return 3;
  return 5;
 }
 static function consumeString(value:String, remaining:Int):Int {
  if (value == null) return INVALID_ESTIMATE;
  var byteLen=value.byteLength();
  if (byteLen < 0) return OVER_LIMIT;
  var header=stringHeaderBytes(byteLen);
  if (header > remaining || byteLen > remaining - header) return OVER_LIMIT;
  return remaining - header - byteLen;
 }
 static function consumeNullableString(value:Null<String>, remaining:Int):Int {
  if (value == null) return remaining < 1 ? OVER_LIMIT : remaining - 1;
  var text:String=cast value;
  return consumeString(text, remaining);
 }
 static function consumeItem(item:AgentActivityItem, remaining:Int):Int {
  if (item == null) return INVALID_ESTIMATE;
  if (ITEM_FIXED_BYTES > remaining) return OVER_LIMIT;
  remaining-=ITEM_FIXED_BYTES;
  remaining=consumeString(item.id, remaining); if (remaining < 0) return remaining;
  remaining=consumeString(item.turn, remaining); if (remaining < 0) return remaining;
  remaining=consumeString(item.kind, remaining); if (remaining < 0) return remaining;
  remaining=consumeString(item.title, remaining); if (remaining < 0) return remaining;
  remaining=consumeString(item.text, remaining); if (remaining < 0) return remaining;
  remaining=consumeString(item.detail, remaining); if (remaining < 0) return remaining;
  remaining=consumeString(item.state, remaining); if (remaining < 0) return remaining;
  if (item.files == null) {
   if (remaining < 1) return OVER_LIMIT;
   remaining-=1;
  } else {
   var files:Array<AgentFileChange>=cast item.files;
   var filesHeader=arrayHeaderBytes(files.length);
   if (filesHeader > remaining) return OVER_LIMIT;
   remaining-=filesHeader;
   for (file in files) {
    if (file == null) return INVALID_ESTIMATE;
    var fixed=FILE_FIXED_BYTES + intBytes(file.offset) + intBytes(file.length);
    if (fixed > remaining) return OVER_LIMIT;
    remaining-=fixed;
    remaining=consumeString(file.path, remaining); if (remaining < 0) return remaining;
    remaining=consumeString(file.kind, remaining); if (remaining < 0) return remaining;
   }
  }
  remaining=consumeNullableString(item.contentToken, remaining); if (remaining < 0) return remaining;
  if (item.images == null) {
   if (remaining < 1) return OVER_LIMIT;
   remaining-=1;
  } else {
   var images:Array<AgentMessageImage>=cast item.images;
   var imagesHeader=arrayHeaderBytes(images.length);
   if (imagesHeader > remaining) return OVER_LIMIT;
   remaining-=imagesHeader;
   for (image in images) {
    if (image == null) return INVALID_ESTIMATE;
    if (IMAGE_FIXED_BYTES > remaining) return OVER_LIMIT;
    remaining-=IMAGE_FIXED_BYTES;
    remaining=consumeNullableString(image.id, remaining); if (remaining < 0) return remaining;
   }
  }
  remaining=consumeNullableString(item.contentDigest, remaining); if (remaining < 0) return remaining;
  remaining=consumeNullableString(item.imagePath, remaining); if (remaining < 0) return remaining;
  return remaining;
 }
 public static function copyView(view:AgentView):AgentView {
  var copy:AgentView=cast Reflect.copy(view);
  copy.items=view.items == null ? null : view.items.copy(); return copy;
 }
 public function status():AgentHistoryState return {loading:loading,error:error,hasOlder:cursor != null && !resetRequired,detached:detached,resetRequired:resetRequired};
 public function remember(view:AgentView):Void latest=copyView(view);
 public function reset():Null<AgentView> {
  if (latest == null) return null;
  var view=copyView(cast latest);
  cursor=view.itemsNext; epoch=view.historyEpoch; detached=false; resetRequired=false; error=null; seen=[];
  return view;
 }
 /** Merge overlapping latest entries without joining disconnected ranges. */
 public static function merge(old:Array<AgentActivityItem>, fresh:Array<AgentActivityItem>):Null<Array<AgentActivityItem>> {
  if (old.length==0) return fresh.copy();
  if (fresh.length==0) return old.copy();
  var map:Map<String,AgentActivityItem>=[], overlap=-1;
  for (item in old) map.set(key(item),item);
  for (index in 0...fresh.length) if (map.exists(key(fresh[index]))) overlap=index;
  if (overlap < 0) return null;
  var replacements:Map<String,AgentActivityItem>=[];
  for (item in fresh) replacements.set(key(item),item);
  var result:Array<AgentActivityItem>=[for(item in old) replacements.exists(key(item)) ? replacements.get(key(item)) : item];
  for(index in overlap+1...fresh.length) if (!map.exists(key(fresh[index]))) { result.push(fresh[index]); map.set(key(fresh[index]),fresh[index]); }
  return result;
 }
 public static function prepend(old:Array<AgentActivityItem>, page:Array<AgentActivityItem>):Array<AgentActivityItem> {
  var existing:Map<String,Bool>=[]; for(item in old) existing.set(key(item),true);
  var result:Array<AgentActivityItem>=[];
  for(item in page) if (!existing.exists(key(item))) {result.push(item);existing.set(key(item),true);}
  return result.concat(old);
 }
}
