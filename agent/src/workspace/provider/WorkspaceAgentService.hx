package workspace.provider;

import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcError;
import haxeon.rpc.RpcMethod;
import workspace.service.WorkspaceAgents;
import workspace.service.WorkspaceAgentPersistence;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceErrorCodes;

private typedef WatchedSession = {
 var revision:Int;
 var dirty:Bool;
 var sentAt:Float;
}

private typedef AgentWatcher = {
 var connection:RpcConnection;
 var sessions:Map<String, WatchedSession>;
}

/**
 * Workspace authorization, provider routing and resource limits; adapters own only their protocols.
 *
 * Providers are built when first needed: a session of theirs is created, listed or acted on, or their models or
 * sessions are asked for. A workspace whose agents are all terminals builds none, and the image staging folder is made
 * only for the first image.
 */
@:access(haxeon.rpc.RpcConnection)
class WorkspaceAgentService implements WorkspaceAgents {
 /** Minimum spacing between CHANGED hints for the same watched session on one connection. */
 public static inline final NOTIFY_MS:Float = 150.0;

 final workspace:String;
 final instance:String;
 final root:String;
 final factories:Array<AgentProviderFactory>;
 final clock:Void->Float;
 /** Built providers, in the order of `factories`. */
 final providers:Array<LocalAgentProvider> = [];
 final registry:Map<String,LocalAgentProvider> = [];
 /** The provider of each saved session, read once at start. */
 final saved:Map<String,String> = [];
 final watchers:Array<AgentWatcher> = [];
 final imageStorageIdentity:Null<String>;
 var staging:Null<AgentImageStaging>;
 public var status(get,never):String;
 function get_status():String return [for(provider in providers) provider.summary()].join("; ");

 public function new(workspace:String,instance:String,root:String,factories:Array<AgentProviderFactory>,?persistence:WorkspaceAgentPersistence, ?imageStorageIdentity:String, ?clock:Void->Float) {
  this.workspace=workspace;this.instance=instance;this.root=root;this.factories=factories.copy();this.imageStorageIdentity=imageStorageIdentity;
  this.clock = clock != null ? clock : function() return Sys.time() * 1000;
  var kinds:Map<String,Bool>=[];
  for(factory in factories) {
   if(factory.kind == null || factory.kind == "" || kinds.exists(factory.kind)) throw "Duplicate or invalid agent provider";
   kinds.set(factory.kind,true);
  }
  // A record of a provider this build does not have (the built-in agent, removed 2026-11-15) is left in the store
  // unread: the service starts without it.
  if(persistence != null) for(record in persistence.loadAgents()) {
   var kind=record.provider == null ? "codex" : record.provider;
   if(!kinds.exists(kind)) Sys.stderr().writeString("Agent " + record.id + " skipped: no provider \"" + kind + "\" in this build\n");
   else saved.set(record.id,kind);
  }
  for(factory in factories) if(factory.existing != null) provider(factory.kind);
 }
 /** The provider of `kind`, built now if it was not; null for a kind this service does not have. */
 function provider(kind:String):Null<LocalAgentProvider> {
  var built=registry.get(kind);
  if(built != null) return built;
  for(factory in factories) if(factory.kind == kind) {
   built=factory.build();
   registry.set(kind,built);
   providers.truncate(0);
   for(f in factories) { var p=registry.get(f.kind); if(p != null) providers.push(p); }
   attachImages(built);
   return built;
  }
  return null;
 }
 /** The image staging folder, made (and locked) when an image is first uploaded, sent or shown. */
 function images():AgentImageStaging {
  var existing=staging;
  if(existing != null) return existing;
  var stageLock:Null<app.AgentNative.AgentLockHandle> = null;
  var made = new AgentImageStaging(imageBase(), root + "\n" + imageStorageIdentity, app.AgentNative.randomToken, Sys.time,
   app.AgentNative.prepareDirectory, app.AgentNative.privateFile,
   function(path) { stageLock = app.AgentNative.acquireLock(path); return stageLock != null; },
   function() { if (stageLock != null) { app.AgentNative.releaseLock(stageLock); stageLock = null; } });
  staging=made;
  return made;
 }
 /** Where images are staged; null when this service stages none (no storage identity, no temporary folder). */
 function imageBase():Null<String> {
  if (imageStorageIdentity == null || imageStorageIdentity == "") return null;
  var tempBase = Sys.systemName() == "Windows" ? Sys.getEnv("TEMP") : Sys.getEnv("TMPDIR");
  return tempBase == null && Sys.systemName() != "Windows" ? "/tmp" : tempBase;
 }
 function attachImages(provider:LocalAgentProvider):Void {
  var available=imageBase() != null;
  if (Std.isOfType(provider, CodexProvider)) {
   var codex:CodexProvider = cast provider;
   codex.imageUploadAvailable = available;
   codex.imageIdentity = function(session,turn,item,path) return images().archive(session,turn,item,path);
  }
  if(Std.isOfType(provider,AgentImageConsumer)) {
   var consumer:AgentImageConsumer=cast provider;
   var enabled=available && consumer.supportsImageUpload();
   consumer.imageUploadAvailable=enabled;
   if(enabled) {
    consumer.imagePrepare=function(session,ids,turn,item) return images().piImages(session,ids,turn,item);
    consumer.imageHold=function(session,thread,turn,item,ids) return images().holdInput(session,thread,turn,item,ids);
   }
  }
 }
 function owner(id:Null<String>):Null<LocalAgentProvider> {
  // A request without an id names no session (Map.get(null) would crash natively).
  if(id == null) return null;
  for(provider in providers) if(provider.owns(id)) return provider;
  var kind=saved.get(id);
  if(kind == null || registry.exists(kind)) return null;
  var built=provider(kind);
  return built != null && built.owns(id) ? built : null;
 }
 public function requestCounts():Map<String,Int> {
  var counts = new Map<String,Int>();
  for(provider in providers) {
   var source:Null<AgentRequestCounts> = Std.isOfType(provider, AgentRequestCounts) ? cast provider : null;
   if(source != null) for(id=>waiting in source.requestCounts()) counts.set(id,waiting);
  }
  return counts;
 }
 /** Every session; a provider with saved sessions is built to list them. */
 public function records():Array<AgentRecord> {
  for(kind in saved) if(!registry.exists(kind)) provider(kind);
  var found:Array<AgentRecord>=[];
  for(provider in providers) found=found.concat(provider.records());
  return found;
 }
 public function bind(connection:RpcConnection,capabilities:Array<String>,?maxMessageBytes:Int):Void {
  function allowed(w:String,i:String,control:Bool):Bool return w == workspace && i == instance
   && capabilities.contains(WorkspaceAgentProtocol.READ) && (!control || capabilities.contains(WorkspaceAgentProtocol.CONTROL));
  connection.register(WorkspaceAgentProtocol.LIST,function(q,ctx) {
   if(!allowed(q.workspace,q.instance,false)) {ctx.fail(Remote("unauthorized", "Agent catalog denied", false));return;}
   var found=records();
   found.sort(function(a,b) return Reflect.compare(a.id,b.id));
   found=[for(r in found) if(q.after == null || Reflect.compare(r.id,q.after)>0) r];
   var more=found.length>6;
   if(more) found.truncate(6);
   ctx.respond({instance:instance,root:root,records:found,status:status,
    canMove:true,canRename:true,nativeRenameProviders:[for(p in providers) if(p.nativeNamingSupported()) p.driverKind()],providers:[for(f in factories) f.kind],next:more ? found[found.length-1].id : null,notifications:true});
  });
  connection.register(WorkspaceAgentProtocol.WATCH,function(q,ctx) {
   if(!allowed(q.workspace,q.instance,false)) {ctx.fail(Remote("unauthorized", "Agent watch denied", false));return;}
   if(q.ids == null || q.ids.length > 32) {ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid agent watch list", false));return;}
   for(id in q.ids) if(id == null || id.length == 0 || id.length > 128) {
    ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid agent watch id", false));return;
   }
   if(q.ids.length == 0) {
    removeWatcher(connection);
    ctx.respond({watching:true,count:0});
    return;
   }
   var existingWatcher = findWatcher(connection);
   var watcher:AgentWatcher = existingWatcher != null ? existingWatcher : {connection:connection,sessions:[]};
   if(existingWatcher == null) watchers.push(watcher);
   var next:Map<String, WatchedSession> = [];
   var count = 0;
   for(id in q.ids) {
    if(next.exists(id)) continue;
    var existing = watcher.sessions.get(id);
    if(existing != null) {
     next.set(id,existing);
    } else {
     next.set(id,{revision:AgentViewChanges.revision(id),dirty:false,sentAt:-1000.0});
    }
    count++;
   }
   watcher.sessions = next;
   ctx.respond({watching:true,count:count});
  });
  connection.register(WorkspaceAgentProtocol.CREATE,function(q,ctx) {
   if(!allowed(q.workspace,q.instance,true)) {ctx.fail(Remote("unauthorized", "Agent creation denied", false));return;}
   if(q.id == null || q.id.length == 0 || q.id.length>128 || q.name == null || q.name.length == 0 || q.name.length>256) {
    ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid agent identity", false));return;
   }
   var kind=q.provider == null ? "codex" : q.provider;
   var provider=provider(kind);
   if(provider == null) {ctx.fail(Remote("invalid_provider", "Unsupported agent provider", false));return;}
   var existing=owner(q.id);
   if(existing != null && existing != provider) {ctx.fail(Remote("conflict", "Agent id belongs to another provider", false));return;}
   if(existing == null && records().length>=32) {ctx.fail(Remote("limit", "Agent catalog is full", false));return;}
   provider.create(q,ctx);
  });
  var activeReadId:Null<String> = null;
  var readResponded = false;
  function action(q:AgentAction,ctx:haxeon.rpc.RpcContext<AgentView>):Void {
   if(!allowed(q.workspace,q.instance,q.action != "read")) {ctx.fail(Remote("unauthorized", "Agent operation denied", false));return;}
   var provider=owner(q.id);
   if(provider == null) {ctx.fail(Remote("unknown_agent", "Unknown agent", false));return;}
   if (q.imageIds != null && q.imageIds.length > 0) {
    if(Std.isOfType(provider,AgentImageConsumer)) {
     var consumer:AgentImageConsumer=cast provider;
     if(!consumer.supportsImageUpload() || !consumer.allowsImageAction(q.action)) {ctx.fail(Remote("unsupported_operation", "This agent action cannot attach images", false));return;}
     provider.action(q,ctx);return;
    }
    if (q.action != "prompt" || !Std.isOfType(provider, CodexProvider)) {ctx.fail(Remote("unsupported_operation", "This provider does not support image attachments", false));return;}
    var paths = images().resolve(q.id, q.imageIds);
    if (paths == null) {ctx.fail(Remote("image_unavailable", "An image expired or is unavailable. Remove it and upload it again.", false));return;}
    (cast provider:CodexProvider).actionWithImages(q,ctx,paths,function(thread) return images().pin(q.id,thread,q.imageIds),function() images().unpin(q.id,q.imageIds)); return;
   }
   if(q.action == "read" && q.after == null) {
    activeReadId = q.id;
    readResponded = false;
    try {
     provider.action(q,ctx);
    } catch(e:Dynamic) {
     activeReadId = null;
     readResponded = false;
     throw e;
    }
    var responded = readResponded;
    activeReadId = null;
    readResponded = false;
    if(responded) {
     var watcher = findWatcher(connection);
     if(watcher != null) {
      var state = watcher.sessions.get(q.id);
      if(state != null) {
       state.revision = AgentViewChanges.revision(q.id);
       state.dirty = false;
      }
     }
    }
   } else {
    provider.action(q,ctx);
   }
  }
  // A view is one page of a session (8 items, each cut to a few KiB). Over a forwarded stream (about 64 KiB) a page of
  // long or non-ASCII texts can still be too large: `fitted` cuts its texts further, so one reply always carries it. ACTION
  // is served with a response encoder that fits the view first. Without a bound, it is RpcConnection's default (4 MiB).
  var replyBytes=(maxMessageBytes == null ? 4 * 1024 * 1024 : maxMessageBytes) - 1024, protocol=WorkspaceAgentProtocol.ACTION;
  var fittedAction=new RpcMethod<AgentAction, AgentView>(protocol.id,protocol.encodeRequest,protocol.decodeRequest,
   function(view) {
    if(activeReadId != null && view != null && view.record != null && view.record.id == activeReadId) readResponded = true;
    return encodeFitted(view,replyBytes);
   },protocol.decodeResponse);
  connection.register(fittedAction,function(q,ctx) action(q,ctx));
  connection.register(WorkspaceAgentProtocol.MESSAGE_CONTENT,function(q,ctx) {
   if (!allowed(q.workspace,q.instance,false)) {ctx.fail(Remote("unauthorized", "Message content denied", false));return;}
   if (q.session == null || q.session.length == 0 || q.session.length > 128 || q.turn == null || q.item == null || q.token == null
       || q.turn.length > 128 || q.item.length > 512 || q.token.length > 32 || q.offset < 0) {
    ctx.fail(Remote("content_unavailable", "Message content is unavailable", false));return;
   }
   var provider=owner(q.session);
   if (provider == null || !Std.isOfType(provider,AgentMessageSource)) {
    ctx.fail(Remote("content_unavailable", "Message content is unavailable", false));return;
   }
   var source:AgentMessageSource = cast provider;
   var chunk=source.messageContent(q.session,q.turn,q.item,q.token,q.offset);
   if (chunk == null) ctx.fail(Remote("content_unavailable", "Message content changed or is no longer available", false));
   else ctx.respond(chunk);
  });
  connection.register(WorkspaceAgentProtocol.IMAGE_UPLOAD,function(q,ctx) {
   if(!allowed(q.workspace,q.instance,true)) {ctx.fail(Remote("unauthorized", "Image upload denied", false));return;}
   var provider = owner(q.session);
   var allowedImages = provider != null && (Std.isOfType(provider,CodexProvider)
    || (Std.isOfType(provider,AgentImageConsumer) && (cast provider:AgentImageConsumer).supportsImageUpload()));
   if (!allowedImages) {ctx.fail(Remote("unsupported_operation", "Image upload is unavailable for this session", false));return;}
   try ctx.respond(images().process(q)) catch (error:Dynamic) {
    var message = Std.string(error);
    var safe = ["Image staging requires recovery; check the workspace service", "Invalid session", "Image must be at most 2 MiB",
     "Image staging quota reached; wait for abandoned uploads to expire or reconcile the session", "Could not create image identity",
     "Image upload expired or is unavailable", "Invalid image upload chunk", "Image upload is incomplete",
     "Choose a valid PNG, JPEG, or GIF image up to 4096 pixels per side", "Could not stage image"];
    ctx.fail(Remote("invalid_image_upload", safe.indexOf(message) >= 0 ? message : "Image staging failed; retry or check the workspace service", false));
   }
  });
  connection.register(WorkspaceAgentProtocol.MESSAGE_IMAGE,function(q,ctx) {
   if (!allowed(q.workspace,q.instance,false)) {ctx.fail(Remote("unauthorized", "Image access denied", false));return;}
   if (q.session == null || q.turn == null || q.item == null || q.token == null || q.session.length > 128
       || q.turn.length > 128 || q.item.length > 128 || q.token.length > 256 || q.offset < 0 || owner(q.session) == null) {
    ctx.fail(Remote("image_unavailable", "Sent image is unavailable", false));return;
   }
   var chunk=images().readArchive(q.session,q.turn,q.item,q.token,q.offset);
   if (chunk == null) ctx.fail(Remote("image_unavailable", "Sent image is no longer available", false));
   else ctx.respond(chunk);
  });
  connection.register(WorkspaceAgentProtocol.MODELS,function(q,ctx) {
   if(!allowed(q.workspace,q.instance,false)) {ctx.fail(Remote("unauthorized", "Model catalog denied", false));return;}
   var provider=provider(q.provider == null ? "codex" : q.provider);
   if(provider == null) {ctx.fail(Remote("invalid_provider", "Unsupported agent provider", false));return;}
   provider.modelCatalog(q,ctx);
  });
  connection.register(WorkspaceAgentProtocol.DISCOVER,function(q,ctx) {
   if(!allowed(q.workspace,q.instance,false)) {ctx.fail(Remote("unauthorized", "Session discovery denied", false));return;}
   var provider=provider(q.provider == null ? "codex" : q.provider);
   if(provider == null) {ctx.fail(Remote("invalid_provider", "Unsupported agent provider", false));return;}
   provider.discover(q,ctx);
  });
 }
 /**
  Encodes `view`, cutting its items' texts (halving their length each round) until the encoded reply fits in `bytes`;
  a cut item is marked truncated, and MESSAGE_CONTENT reads it whole. Returns the already-encoded bytes directly so
  ACTION replies never encode twice.
 */
 static function encodeFitted(view:AgentView,bytes:Int):haxe.io.Bytes {
  var encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
  if(encoded.length <= bytes) return encoded;
  var items=view.items;
  if(items != null) {
   var limit=2048;
   while(limit >= 32) {
    view.items=[for(item in items) item.text.length <= limit && item.detail.length <= limit ? item : {
     id:item.id,turn:item.turn,kind:item.kind,title:item.title,text:item.text.substr(0,limit),detail:item.detail.substr(0,limit),
     state:item.state,truncated:true,files:item.files,contentToken:item.contentToken,images:item.images,imagePath:item.imagePath,
     contentDigest:item.contentDigest
    }];
    encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
    if(encoded.length <= bytes) return encoded;
    limit=Std.int(limit/2);
   }
   // Strip per-item file lists and long titles if still over budget.
   view.items=[for(item in view.items) {
    id:item.id,turn:item.turn,kind:item.kind,
    title:item.title != null && item.title.length > 128 ? item.title.substr(0,128) : item.title,
    text:item.text,detail:item.detail,state:item.state,
    truncated:item.truncated || (item.files != null && item.files.length > 0),
    files:null,contentToken:item.contentToken,images:item.images,imagePath:item.imagePath,contentDigest:item.contentDigest
   }];
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   if(encoded.length <= bytes) return encoded;
  }
  if(view.commands != null && view.commands.length > 0) {
   view.commands=[];
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   if(encoded.length <= bytes) return encoded;
  }
  if(view.models != null && view.models.length > 0) {
   view.models=[];
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   if(encoded.length <= bytes) return encoded;
  }
  // Drop oldest items (keeping newest tail) until the view fits.
  if(view.items != null && view.items.length > 0) {
   var current=view.items;
   while(current.length > 0 && encoded.length > bytes) {
    var drop=Std.int(Math.max(1, Math.ceil(current.length / 2)));
    current=current.slice(drop);
    view.items=current;
    view.itemsOmitted=true;
    encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   }
   if(encoded.length <= bytes) return encoded;
  }
  // Final fallback: trim auxiliary lists and record replay so the response always fits <= bytes.
  if(view.pendingInputs != null && view.pendingInputs.length > 0) {
   view.pendingInputs=[];
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   if(encoded.length <= bytes) return encoded;
  }
  if(view.nativePending != null && view.nativePending.length > 0) {
   view.nativePending=[];
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   if(encoded.length <= bytes) return encoded;
  }
  if(view.requests != null && view.requests.length > 0) {
   view.requestsOmitted=(view.requestsOmitted == null ? 0 : view.requestsOmitted) + view.requests.length;
   view.requests=[];
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
   if(encoded.length <= bytes) return encoded;
  }
  if(view.record != null && (view.record.replay != null || view.record.inputMessages != null)) {
   var r=view.record;
   view.record={id:r.id,name:r.name,group:r.group,cwd:r.cwd,thread:r.thread,state:r.state,turn:r.turn,
    workspaceRoot:r.workspaceRoot,sandboxPolicy:r.sandboxPolicy,approvalPolicy:r.approvalPolicy,
    permissionProfile:r.permissionProfile,preferredModel:r.preferredModel,preferredEffort:r.preferredEffort,
    provider:r.provider,permissionMode:r.permissionMode,nativeSessionRequired:r.nativeSessionRequired,
    inputSerial:r.inputSerial,queuePaused:r.queuePaused,order:r.order,archived:r.archived,nameMetadata:r.nameMetadata,
    inputMessages:null,replay:null};
   encoded=WorkspaceAgentProtocol.ACTION.encodeResponse(view);
  }
  return encoded;
 }
 public function poll():Void {
  for(p in providers) p.poll();
  var made=staging;
  if(made != null) made.clean(function(id) return owner(id) != null, function(id, thread) {
   var provider=owner(id);
   if (provider == null) return true; // An orphaned pinned lease has no proof that the native turn finished.
   if(Std.isOfType(provider,PiProvider) && (cast provider:PiProvider).hasHeldImages(id)) return true;
   for (record in provider.records()) if (record.id == id)
    return record.thread != thread || record.state == "working" || record.state == "needs-attention" || record.state == "uncertain"
     || record.state == "disconnected" || record.state == "reconnecting" || record.state == "reconnect-failed";
   return true;
  });
  if(watchers.length > 0) pollWatchers();
 }
 function findWatcher(connection:RpcConnection):Null<AgentWatcher> {
  for(w in watchers) if(w.connection == connection) return w;
  return null;
 }
 function removeWatcher(connection:RpcConnection):Void {
  var i = watchers.length;
  while(i-- > 0) if(watchers[i].connection == connection) watchers.splice(i,1);
 }
 function pollWatchers():Void {
  var i = watchers.length;
  while(i-- > 0) if(!watchers[i].connection.isOpen()) watchers.splice(i,1);
  if(watchers.length == 0) return;
  var now = clock();
  for(w in watchers) {
   if(!w.connection.isOpen()) continue;
   for(id => state in w.sessions) {
    var rev = AgentViewChanges.revision(id);
    if(rev != state.revision) {
     state.revision = rev;
     state.dirty = true;
    }
    if(state.dirty && now - state.sentAt >= NOTIFY_MS) {
     if(w.connection.notify(WorkspaceAgentProtocol.CHANGED,
       {workspace:workspace,instance:instance,id:id,revision:state.revision}, WorkspaceAgentProtocol.encodeChange)) {
      state.dirty = false;
      state.sentAt = now;
     }
    }
   }
  }
 }
 /** Seconds until the earliest pending coalesced CHANGED notification, or -1.0 when none is pending. */
 public function nextNotifyIn(nowMs:Float):Float {
  var soonest:Float = -1.0;
  for(w in watchers) {
   if(!w.connection.isOpen()) continue;
   for(state in w.sessions) {
    if(!state.dirty) continue;
    var remainingMs = NOTIFY_MS - (nowMs - state.sentAt);
    var remainingSec = remainingMs <= 0.0 ? 0.0 : remainingMs / 1000.0;
    if(soonest < 0.0 || remainingSec < soonest) soonest = remainingSec;
   }
  }
  return soonest;
 }
 public function watcherCount():Int return watchers.length;
 public function groupIsEmpty(group:String):Bool {
  for(r in records()) if(r.group == group) return false;
  return true;
 }
 /** Releases live provider processes for any session effectively archived under `groups`. */
 public function enforceArchived(groups:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>):Void {
  for(p in providers) p.enforceArchived(groups);
 }
 public function activeCount():Int {
  var count=0;for(p in providers) count+=p.activeCount();return count;
 }
 public function updateActivityCount():Int {
  var count=0;for(p in providers) count+=p.updateActivityCount();return count;
 }
 public function dispose():Void {watchers.truncate(0);for(p in providers) p.dispose(); var made=staging; if(made != null) made.dispose();}
}
