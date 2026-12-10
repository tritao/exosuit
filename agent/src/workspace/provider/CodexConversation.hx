package workspace.provider;

import haxe.Json;
import workspace.service.WorkspaceAgentProtocol;

/** Stable turn/item identity across live events and persisted history. */
class CodexConversation {
  public static inline final PAGE_ITEMS = 8;
  static var nextCacheId:Int = 0;
  final cacheId:Int;
  var entries:Array<AgentActivityItem> = [];
  var historyRevision:Int = 0;
  final incarnation:String = AgentHistoryEpoch.create();
  final imageIdentity:Null<(String,String,String)->Null<String>>;
  final sessionId:Null<String>;
  public function epoch():String return incarnation + "-" + historyRevision;

  public function new(?imageIdentity:(String,String,String)->Null<String>, ?sessionId:String) { cacheId = ++nextCacheId; this.imageIdentity=imageIdentity; this.sessionId=sessionId; }
  function cacheKey(turn:String, id:String):String return cacheId + ":" + turn.length + ":" + turn + id;
  public function content(turn:String, id:String, token:String, offset:Int):Null<AgentContentChunk> {
    var entry = find(turn,id);
    if (entry == null || (entry.kind != "agentMessage" && entry.kind != "plan") || entry.contentToken != token) return null;
    return AgentContentCache.chunk(cacheKey(turn,id),token,offset);
  }

  public function items():Array<AgentActivityItem> return entries.copy();
  public function current(turn:String,id:String):Null<AgentActivityItem> return find(turn,id);
  public function cursorOffset(cursor:String):Null<Int> {
    var parts = cursor.split(":");
    if (parts.length != 2 || parts[0] != epoch()) return null;
    var offset = Std.parseInt(parts[1]);
    if(offset == null || offset < CodexHistoryPages.CURSOR_BASE || Std.string(offset) != parts[1]) return null;
    offset-=CodexHistoryPages.CURSOR_BASE;
    return offset <= entries.length ? offset : null;
  }
  public function page(?before:Int):Array<AgentActivityItem> {
    var end = before == null ? entries.length : before;
    return entries.slice(Std.int(Math.max(0, end - PAGE_ITEMS)), end);
  }
  public function next(?before:Int):Null<String> {
    var end = before == null ? entries.length : before;
    return end > PAGE_ITEMS ? epoch() + ":" + (CodexHistoryPages.CURSOR_BASE + end - PAGE_ITEMS) : null;
  }
  public function finish(turn:String, state:String):Void {
    var changed = false;
    for (entry in entries)
      if (entry.turn == turn && entry.state == "inProgress") { entry.state = state; changed = true; }
    if (changed) AgentViewChanges.mark(sessionId);
  }
  public function historyBaseline():Array<String> return [for (entry in entries) entry.turn + ":" + entry.id];

  static function string(value:Dynamic, field:String):String {
    if (value == null) return "";
    var result = Reflect.field(value, field);
    return Std.isOfType(result, String) ? result : "";
  }

  static function clipped(value:String, limit:Int):String {
    if (value.length <= limit) return value;
    // Do not split a UTF-16 surrogate pair at the retained boundary.
    var end = limit;
    if (end > 0 && value.charCodeAt(end - 1) >= 0xD800 && value.charCodeAt(end - 1) <= 0xDBFF) end--;
    return value.substring(0, end);
  }

  function find(turn:String, id:String):Null<AgentActivityItem> {
    for (entry in entries) if (entry.turn == turn && entry.id == id) return entry;
    return null;
  }

  function bounded(entry:AgentActivityItem):Void {
    var title = clipped(entry.title, 256), text = clipped(entry.text, 4096), detail = clipped(entry.detail, 2048);
    entry.truncated = entry.truncated || title != entry.title || text != entry.text || detail != entry.detail;
    entry.title = title;
    entry.text = text;
    entry.detail = detail;
    if (entry.files != null) for (file in entry.files) {
      var available = Std.int(Math.max(0, Math.min(file.length, detail.length - file.offset)));
      if (available != file.length) file.truncated = true;
      file.length = available;
      file.offset = Std.int(Math.min(file.offset, detail.length));
    }
  }

  public function put(turn:String, item:Dynamic, completed:Bool):Void {
    var id = string(item, "id"), kind = string(item, "type");
    if (id == "" || id.length > 128 || turn.length > 128 || kind == "" || kind.length > 64) return;
    var existing = find(turn, id);
    // A delayed started event cannot replace a finished item.
    if (existing != null && existing.state != "inProgress" && !completed) return;
    var entry:AgentActivityItem = {
      id: id,
      turn: turn,
      kind: kind,
      title: "Activity",
      text: "",
      detail: "",
      state: completed ? "completed" : "inProgress",
      truncated: false
    };
    switch kind {
      case "agentMessage":
        entry.title = "Codex";
        entry.text = string(item, "text");
      case "plan":
        entry.title = "Plan";
        entry.text = string(item, "text");
      case "userMessage":
        entry.title = "You";
        var content:Array<Dynamic> = Reflect.field(item, "content");
        var images = 0;
        if (content != null) for (part in content) {
          var partType = string(part, "type");
          if (partType == "image" || partType == "localImage") {
            images++;
            var imageId=imageIdentity != null && partType == "localImage" ? imageIdentity(turn,id,string(part,"path")) : null;
            if (images <= 8) {
              if (entry.images == null) entry.images=[];
              (cast entry.images:Array<AgentMessageImage>).push({id:imageId});
            }
            continue;
          }
          var text = string(part, "text");
          entry.text += (entry.text == "" ? "" : "\n") + (text == "" ? "[" + partType + "]" : text);
          if (entry.text.length > 4096) {
            entry.truncated = true;
            break;
          }
        }
        if (images > 0) entry.text += (entry.text == "" ? "" : "\n") + "[" + images + (images == 1 ? " image attached]" : " images attached]");
      case "reasoning":
        entry.title = "Reasoning";
        var summary:Array<String> = Reflect.field(item, "summary");
        if (summary != null) for (text in summary) {
          entry.text += (entry.text == "" ? "" : "\n") + text;
          if (entry.text.length > 4096) {
            entry.truncated = true;
            break;
          }
        }
      case "commandExecution":
        entry.title = "Command";
        entry.text = string(item, "command");
        entry.detail = string(item, "cwd");
        var exit = Reflect.field(item, "exitCode");
        if (exit != null) entry.detail += "\nExit code: " + Std.string(exit);
        entry.detail += "\n" + string(item, "aggregatedOutput");
      case "fileChange":
        entry.title = "File changes";
        var fileChanges:Array<AgentFileChange> = [];
        entry.files = fileChanges;
        var pathBudget = 1024;
        var changes:Array<Dynamic> = Reflect.field(item, "changes");
        if (changes != null) for (change in changes) {
          var path = string(change, "path"), kind = string(Reflect.field(change, "kind"), "type");
          var diff = string(change, "diff");
          var retainedPath = clipped(path, Std.int(Math.min(512, pathBudget)));
          var offset = entry.detail.length;
          var remaining = Std.int(Math.max(0, 2048 - offset));
          var retainedDiff = clipped(diff, remaining);
          entry.detail += retainedDiff;
          if (entry.detail.length < 2048) entry.detail += "\n";
          var partial = retainedDiff.length != diff.length;
          if (partial) entry.truncated = true;
          if (fileChanges.length < 8 && retainedPath == path && path != "") {
            fileChanges.push({path: path, kind: clipped(kind, 32), offset: offset,
              length: retainedDiff.length, truncated: partial});
            pathBudget -= retainedPath.length;
          } else entry.truncated = true;
          var line = (entry.text == "" ? "" : "\n") + kind + " " + path;
          var retainedLine = clipped(line, Std.int(Math.max(0, 4096 - entry.text.length)));
          entry.text += retainedLine;
          if (retainedLine.length != line.length) entry.truncated = true;
        }
      case "mcpToolCall":
        entry.title = "Tool";
        entry.text = string(item, "server") + " / " + string(item, "tool");
        entry.detail = Json.stringify(Reflect.field(item, "result"));
      case "imageView", "imageGeneration":
        entry.title = kind == "imageView" ? "Viewed image" : "Generated image";
        var path=string(item,kind == "imageView" ? "path" : "savedPath");
        if (path != "" && path.length <= 1024) entry.imagePath=path;
        else if (path.length > 1024) entry.truncated=true;
        if (kind == "imageGeneration") {
          var failure=Reflect.field(item,"failure"), revised=string(item,"revisedPrompt");
          if (failure != null) entry.text="Image generation reported a failure.";
          else if (revised != "") entry.text=revised;
        }
        // Preserve the provider source as bounded detail without duplicating
        // potentially large inline image bytes in the compact activity view.
        var source:Dynamic=Reflect.copy(item);
        if (Reflect.hasField(source,"result")) Reflect.setField(source,"result","[image data omitted]");
        entry.detail=Json.stringify(source);
      case _:
        entry.title = "Additional activity";
        entry.text = kind;
        entry.detail = Json.stringify(item);
    }
    var state = string(item, "status");
    if (state != "") entry.state = clipped(state, 64);
    if (kind == "agentMessage" || kind == "plan") entry.contentToken = AgentContentCache.replace(cacheKey(turn,id),entry.text);
    bounded(entry);
    if (existing == null) entries.push(entry);
    else entries[entries.indexOf(existing)] = entry;
    AgentViewChanges.mark(sessionId);
  }

  public function delta(turn:String, id:String, kind:String, text:String):Void {
    var entry = find(turn, id);
    if (entry == null) {
      put(turn, {id: id, type: kind}, false);
      entry = find(turn, id);
    }
    if (entry == null || entry.state != "inProgress") return;
    if (kind == "commandExecution") entry.detail += text;
    else {
      if (kind == "agentMessage" || kind == "plan") entry.contentToken = AgentContentCache.append(cacheKey(turn,id),text);
      entry.text += text;
    }
    bounded(entry);
    AgentViewChanges.mark(sessionId);
  }

  public function history(data:Array<Dynamic>, ?activeTurn:String, ?baseline:Array<String>):Void {
    historyRevision++;
    var previous = entries;
    if (baseline == null) baseline = historyBaseline();
    entries = [];
    // The page is authoritative for ordering; preserve newer live updates.
    var count = data.length;
    for (index in 0...count) {
      var entry = data[count - 1 - index];
      var turn = string(entry, "turnId");
      var item = Reflect.field(entry, "item"), id = string(item, "id");
      var completed = turn != activeTurn || Reflect.field(entry, "completedAtMs") != null;
      var retained:Null<AgentActivityItem> = null;
      for (old in previous) if (old.turn == turn && old.id == id) retained = old;
      if (retained != null && (!completed || baseline.indexOf(turn + ":" + id) < 0)) entries.push(retained);
      else put(turn, item, completed);
    }
    for (old in previous) if (find(old.turn,
      old.id) == null && (baseline.indexOf(old.turn + ":" + old.id) < 0 || old.state == "inProgress")) entries.push(old);
    AgentViewChanges.mark(sessionId);
  }
}
