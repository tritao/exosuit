package workspace.provider;

import haxe.Json;
import haxeon.rpc.RpcContext;
import haxeon.rpc.RpcError;
import process.OwnedProcess;
import process.ProcessManager;
import workspace.runtime.HarnessBundle;
import workspace.runtime.WorkspaceDirectories;
import workspace.service.WorkspaceAgentPersistence;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceErrorCodes;

private typedef ClaudeApproval = {
 var input:Dynamic;
 var tool:String;
 var detail:String;
 var reviewable:Bool;
 var questions:Array<String>;
 var structured:Null<Array<AgentQuestion>>;
}
private typedef ClaudeSession = {
 var record:AgentRecord;
 var process:Null<OwnedProcess>;
 var transport:Null<ClaudeTransport>;
 var ready:Bool;
 var busy:Bool;
 var error:Null<String>;
 var conversation:AgentConversation;
 var approvals:Map<String,ClaudeApproval>;
 var models:Array<AgentModel>;
 var message:String;
 var currentModel:Null<String>;
 var serial:Int;
 var interrupting:Bool;
 /** The provider's own record of the conversation was read into `conversation` (done once, when first needed). */
 var imported:Bool;
 /** A prompt sent while the process was not running; delivered as soon as the resumed process is ready. */
 var queued:Null<AgentAction>;
 /** The last launch began a conversation (`--session-id`) instead of resuming one. */
 var fresh:Bool;
 /** Why the saved record cannot be resumed at all; the row stays so the user can see and remove it. */
 var broken:Null<String>;
 var inputs:AgentInputQueue;
 var changingMode:Bool;
 var currentPermissionMode:String;
 var pendingPermissionMode:Null<String>;
}

/** One native CLI process per session, owned by the workspace daemon, not an editor attachment. */
class ClaudeProvider implements AgentMessageSource implements AgentRequestCounts implements AgentImageConsumer {
 public var imageUploadAvailable:Bool=false;
 public var imagePrepare:Null<(String,Array<String>,Null<String>,Null<String>)->Null<Array<Dynamic>>>;
 public var imageHold:Null<(String,String,String,String,Array<String>)->Bool>;
 public var workspaceId:Null<String>=null;
 public var harnessBundle:Null<HarnessBundle>=null;
 public function supportsImageUpload():Bool return true;
 public function allowsImageAction(action:String):Bool return action == "prompt" || action == "queue" || action == "steer";
 public function hasHeldImages(id:String):Bool {
  var s=sessions.get(id);
  return s != null && s.inputs.hasHeldImages();
 }
 public function modelCatalog(q:AgentModelsQuery,ctx:RpcContext<AgentModelsPage>):Void {
  ctx.fail(Remote("unsupported_operation", "Load models from an attached session", false));
 }
 public function discover(q:AgentDiscoveryQuery,ctx:RpcContext<AgentDiscovery>):Void {
  ctx.fail(Remote("unsupported_operation", "Session discovery is not supported by this provider", false));
 }
 public function driverKind():String return "claude";
 final directories:WorkspaceDirectories;
 final groups:Void->Array<WorkspaceGroup>;
 final processes:ProcessManager;
 final clock:Void->Float;
 final persistence:Null<WorkspaceAgentPersistence>;
 final executable:String;
 final prefix:Array<String>;
 final sessions:Map<String,ClaudeSession> = [];
 final nameBridge:ClaudeNameBridge;
 final nameSync:Map<String,AgentNameSync> = [];
 public function nativeNamingSupported():Bool return nameBridge.available();
 function names(s:ClaudeSession):AgentNameSync {
  var existing=nameSync.get(s.record.id);if(existing!=null) return existing;
  var sync=new AgentNameSync(s.record,function() save(s),
   function(done) nameBridge.read(s.record.thread,s.record.cwd,done),
   function(name,expected,done) nameBridge.write(s.record.thread,s.record.cwd,name,expected,done),clock);
  nameSync.set(s.record.id,sync);return sync;
 }
 var storageFailed = false;
 public function new(directories:WorkspaceDirectories, groups:Void->Array<WorkspaceGroup>, processes:ProcessManager,
   clock:Void->Float, ?persistence:WorkspaceAgentPersistence, executable:String = "claude", ?script:String) {
  this.directories=directories;this.groups=groups;this.processes=processes;this.clock=clock;this.persistence=persistence;
  this.executable=executable;prefix=script == null ? [] : [script];
  nameBridge=new ClaudeNameBridge(processes,clock,directories.root,ClaudeNameBridge.findScript());
  if (persistence != null) for (r in persistence.loadAgents()) if (r.provider == "claude") {
   // One bad record must not stop the service (every row of the workspace would be gone) and must not vanish itself.
   if (!valid(r.id,128) || sessions.exists(r.id)) continue;
   var problem:Null<String>=null;
   if (!valid(r.name,256)) r.name="Claude session";
   if (!mode(r.permissionMode)) r.permissionMode="default";
   // The record keeps its own folder: the root is only shown, so a rename or move never saves a placeholder.
   if (!valid(r.cwd,1024) || !inside(r.cwd)) problem="The saved session has no working folder; it cannot be resumed.";
   if (!uuid(r.thread)) problem="The saved session has no Claude conversation id; it cannot be resumed.";
   // The workspace's folders may have changed since the record was saved; the session keeps its own folder.
   r.workspaceRoot=directories.root;
   r.state = problem != null ? "reconnect-failed"
    : r.state == "working" || r.state == "needs-attention" || r.state == "uncertain" ? "uncertain" : "disconnected";
   r.turn=null;
   var restored=session(r);restored.broken=problem;restored.error=problem;
   sessions.set(r.id,restored);
  }
 }
 static function valid(v:String,n:Int):Bool return v != null && v.length > 0 && v.length <= n;
 static function uuid(v:String):Bool return v != null && ~/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/.match(v);
 static function mode(v:String):Bool return v == "default" || v == "acceptEdits" || v == "auto" || v == "plan" || v == "bypassPermissions";
 static function str(v:Dynamic,key:String):String {
  var x = v == null ? null : Reflect.field(v,key);
  return Std.isOfType(x,String) ? x : "";
 }
 function inside(path:String):Bool return WorkspaceDirectories.persisted(path);
 function session(r:AgentRecord):ClaudeSession return {
  record:r,process:null,transport:null,ready:false,busy:false,error:null,conversation:new AgentConversation("Claude",r.replay,new AgentResponseArchive("claude",r.id,persistence)),
  approvals:[],models:[],message:"",currentModel:r.preferredModel,serial:0,interrupting:false,
  imported:false,queued:null,fresh:false,broken:null,inputs:new AgentInputQueue(r,"claude"),changingMode:false,currentPermissionMode:r.permissionMode,pendingPermissionMode:null
 };
 /**
  * Replaces the shortened preview with the conversation Claude itself recorded, once per session and only while no
  * process streams into it. Without that record (nothing was ever sent, or it was removed) the preview stays.
  */
 function importTranscript(s:ClaudeSession):Void {
  if (s.imported || s.transport != null || s.broken != null) return;
  s.imported=true;
  try {
   var path=ClaudeTranscript.locate(s.record.thread,s.record.cwd);
   if (path == null) return;
   var history=ClaudeTranscript.read(path,AgentConversation.MAX_ENTRIES);
   if (history == null || history.items.length == 0) return;
   var items=AgentTranscript.merge(history.items,s.conversation.snapshot());
   s.conversation=new AgentConversation("Claude",items,new AgentResponseArchive("claude",s.record.id,persistence),true,history.omitted);
   AgentViewChanges.mark(s.record.id);
  } catch (_:Dynamic) {}
 }
 function save(s:ClaudeSession):Void {
  if (storageFailed) throw "Agent storage requires recovery";
  s.record.replay=s.conversation.snapshot();
  var replay=s.record.replay;
  while(replay != null && replay.length > 0 && std.wire.MessagePack.encode(s.record).length > 16384) replay.shift();
  if (persistence != null) try persistence.saveAgent(s.record) catch(e:Dynamic) {storageFailed=true;throw e;}
  AgentViewChanges.mark(s.record.id);
 }
 public function owns(id:String):Bool return sessions.exists(id);
 public function summary():String {
  var count = 0;
  for(_ in sessions) count++;
  return "Claude: " + count + " sessions";
 }
 public function records():Array<AgentRecord> return [for(s in sessions) shown(s)];
 /** The record for display; a broken row without a usable folder shows the workspace root, the stored record is untouched. */
 function shown(s:ClaudeSession):AgentRecord {
  var r=copy(s.record);
  if (s.broken != null && (!valid(r.cwd,1024) || !inside(r.cwd))) r.cwd=directories.root;
  return r;
 }
 public function requestCounts():Map<String,Int> {
  var counts = new Map<String,Int>();
  for(id=>s in sessions) {
   var waiting=0;
   for(_ in s.approvals) waiting++;
   if(waiting>0) counts.set(id,waiting);
  }
  return counts;
 }
 static function copy(r:AgentRecord):AgentRecord {
  var result:AgentRecord = cast Reflect.copy(r);
  // Replay and input receipts are returned through views, never in the catalog.
  result.replay=null;
  result.inputMessages=null;
  return result;
 }
 function view(s:ClaudeSession,?before:Int):AgentView {
  var pending = AgentRequestPage.project([for(id=>r in s.approvals) {id:id,method:r.tool == "AskUserQuestion" ? "item/tool/requestUserInput" : "item/commandExecution/requestApproval",detail:r.detail,reviewable:r.reviewable,questions:r.structured}]);
  return {
  record:shown(s),activity:"",items:s.conversation.page(before),itemsNext:s.conversation.next(before),itemsOmitted:false,supportsMessageContent:true,supportsImageUpload:imageUploadAvailable,historyEpoch:s.conversation.epoch(),historyOmitted:s.conversation.hasOmitted(),
  requests:pending.requests,requestsOmitted:pending.omitted,
  models:s.models,modelsNext:null,currentModel:s.currentModel,currentEffort:null,
  connectionState:s.ready ? "connected" : s.transport == null ? "disconnected" : "reconnecting",
  recoveryReason:s.ready ? null : "explicit-resume",error:s.error == null ? s.conversation.archiveError() : s.error,
  inputToken:s.inputs.token(),pendingInputs:s.inputs.pendingCopies(),queuePaused:s.record.queuePaused == true,
  nativePending:[],inputBusy:s.inputs.hasActiveDelivery(),supportsSteering:true,supportsQueue:true,
  promptResumes:!s.ready && s.broken == null && s.queued == null && s.record.state != "uncertain" && s.record.state != "reconnect-failed" && s.inputs.pending().length == 0
  };
 }
 public function messageContent(session:String,turn:String,item:String,token:String,offset:Int):Null<AgentContentChunk> {
  var s=sessions.get(session); return s == null ? null : s.conversation.content(turn,item,token,offset);
 }
 function fail(s:ClaudeSession,reason:String):Void {
  if (s.queued != null) {s.queued=null;reason="Your message was not sent: the session could not be resumed. " + reason;}
  s.ready=false;s.busy=false;s.changingMode=false;s.pendingPermissionMode=null;s.inputs.pause();s.error=reason.substring(0,2048);s.approvals.clear();
  s.record.state = s.record.state == "working" || s.record.state == "needs-attention" ? "uncertain" : "disconnected";
  s.record.turn=null;
  if(s.transport != null) s.transport.close(reason);
  s.transport=null;
  if(s.process != null) {processes.release(s.process);s.process=null;}
  try save(s) catch(_:Dynamic) {}
  AgentViewChanges.mark(s.record.id);
 }
 function isArchived(s:ClaudeSession, ?groupList:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>):Bool
  return workspace.service.WorkspaceArchive.isItemArchived(s.record.archived, s.record.group, groupList == null ? groups() : groupList);
 function releaseForArchive(s:ClaudeSession):Void {
  var t=s.transport, proc=s.process;
  var hadRuntime=t != null || proc != null || s.busy || s.ready || s.queued != null || s.approvals.keys().hasNext() || s.record.state != "disconnected";
  s.transport=null; s.process=null; s.ready=false; s.busy=false; s.changingMode=false; s.pendingPermissionMode=null; s.inputs.pause(); s.queued=null; s.interrupting=false; s.approvals.clear();
  s.record.state="disconnected"; s.record.turn=null; s.error=null;
  if(t != null) t.close("Session archived");
  if(proc != null) processes.release(proc);
  if(hadRuntime) {
   try save(s) catch(_:Dynamic) {}
   AgentViewChanges.mark(s.record.id);
  }
 }
 public function enforceArchived(groupList:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>):Void {
  for(s in sessions) if(isArchived(s, groupList)) releaseForArchive(s);
 }
 function launch(s:ClaudeSession,resume:Bool,second:Bool=false,?firstError:String):Void {
  if (s.transport != null) return;
  if (s.broken != null) {s.error=s.broken;AgentViewChanges.mark(s.record.id);return;}
  if (directories.resolve(s.record.cwd) != s.record.cwd) {fail(s,"Claude session directory no longer exists: " + s.record.cwd);return;}
  if (!second) {
   importTranscript(s);
   // Claude refuses to resume a conversation it never recorded (a session nothing was sent to), and refuses to
   // begin one under an id it has: its own record decides. If that guess fails, the other way is tried once.
   if (resume && ClaudeTranscript.configDirectory() != null && ClaudeTranscript.locate(s.record.thread,s.record.cwd) == null) {
    // A conversation that had messages but has no record any more (removed after 30 days, or another config folder)
    // must not be replaced by an empty one under the same id: the next message would reach Claude without context.
    if (s.conversation.snapshot().length > 0) {fail(s,"Claude no longer has this conversation's record, so it cannot be continued.");return;}
    resume=false;
   }
  }
  s.fresh=!resume;
  s.currentPermissionMode=s.record.permissionMode;
  var args=prefix.concat(["-p","--input-format","stream-json","--output-format","stream-json","--verbose",
   "--include-partial-messages","--permission-prompt-tool","stdio","--permission-mode",s.record.permissionMode]);
  args=args.concat(resume ? ["--resume",s.record.thread] : ["--session-id",s.record.thread]);
  if(s.record.preferredModel != null) args=args.concat(["--model",s.record.preferredModel]);
  var env:Null<Map<String,String>> = null;
  var bundle = harnessBundle;
  if(bundle != null) {
   var launchOpts = bundle.forChat("claude", workspaceId, s.record.id);
   if(launchOpts.extraArgs.length > 0) args = args.concat(launchOpts.extraArgs);
   env = launchOpts.env;
  } else if(workspaceId != null && workspaceId != "") {
   env = HarnessBundle.identityEnv(workspaceId, s.record.id, "agent");
  }
  s.record.state="reconnecting";s.error=null;AgentViewChanges.mark(s.record.id);
  try {
   s.process=processes.start(executable,args,s.record.cwd,env);
   var t=new ClaudeTransport(s.process);s.transport=t;
   t.notification=function(type,v) event(s,type,v);
   t.serverRequest=function(id,subtype,request) approval(s,Std.string(id),subtype,request);
   t.request("initialize",{},clock(),function(r) {
    if(s.transport != t) return;
    if(r.error != null) {
     if(second || !s.fresh) {fail(s,firstError != null ? firstError : r.error);return;}
     // Began a conversation because no record of it was found, and Claude refused: it has one after all.
     var keep=s.queued;
     s.queued=null;fail(s,r.error);s.queued=keep;
     // If that guess fails as well, the first error is the real one (not logged in, ...), not "no conversation found".
     launch(s,true,true,r.error);
     return;
    }
    var models:Dynamic = r.result == null ? null : Reflect.field(r.result,"models");
    if(Std.isOfType(models,Array)) for(m in (cast models:Array<Dynamic>)) {
     if(s.models.length >= 64) break;
     var id=str(m,"value"),name=str(m,"displayName");
     if(valid(id,256) && valid(name,256)) s.models.push({model:id,name:name,supportedEfforts:[]});
    }
    s.ready=true;s.record.state="idle";
    try save(s) catch(_:Dynamic) {fail(s,"Claude initialization could not be saved");return;}
    var waiting=s.queued;
    if(waiting != null) {
     s.queued=null;
     var problem=deliver(s,waiting);
     if(problem != null) {s.error="Your message was not sent: " + problem.message;AgentViewChanges.mark(s.record.id);}
    }
   });
  } catch(e:Dynamic) fail(s,Std.string(e));
 }
 function approval(s:ClaudeSession,id:String,subtype:String,request:Dynamic):Void {
  var t=s.transport;
  if(t == null) return;
  if(subtype != "can_use_tool") {if (!t.reject(id,"Unsupported Exosuit control request")) fail(s,"Claude control response queue is full");return;}
  if(s.approvals.exists(id)) {fail(s,"Duplicate Claude approval id");return;}
  var approvalCount = 0;
  for(_ in s.approvals) approvalCount++;
  if(approvalCount >= 16) {fail(s,"Too many Claude approval requests");return;}
  var tool=str(request,"tool_name"),input=Reflect.field(request,"input"),raw=Json.stringify(input);
  var questions:Array<String>=[];
  if(tool == "AskUserQuestion") {
   var qs:Dynamic=Reflect.field(input,"questions");
   if(Std.isOfType(qs,Array) && (cast qs:Array<Dynamic>).length <= 16)
    for(q in (cast qs:Array<Dynamic>)) questions.push(str(q,"question"));
  }
  var detail=tool + "\n" + raw;
  if(questions.length > 0) detail += "\n" + [for(i in 0...questions.length) i + "=" + questions[i]].join("\n");
  var reviewable = detail.length <= 2048 && (tool != "AskUserQuestion" || questions.length > 0);
  s.approvals.set(id,{input:input,tool:tool,detail:detail.substring(0,2048),reviewable:reviewable,questions:questions,
   structured:reviewable && tool == "AskUserQuestion" ? StructuredQuestions.project("claude",input) : null});
  s.record.state="needs-attention";
  AgentViewChanges.mark(s.record.id);
 }
 function event(s:ClaudeSession,type:String,v:Dynamic):Void {
  var turn=s.record.turn == null ? "session" : s.record.turn;
  switch(type) {
   case "system":
    if(str(v,"subtype") == "init") {
     if(str(v,"session_id") != s.record.thread) {fail(s,"Claude resumed a different session; refusing delivery");return;}
     var model=str(v,"model");if(valid(model,256)) {s.currentModel=model;AgentViewChanges.mark(s.record.id);}
    }
   case "control_cancel_request": if(s.approvals.remove(str(v,"request_id"))) AgentViewChanges.mark(s.record.id);
   case "stream_event":
    if(Reflect.field(v,"parent_tool_use_id") != null) return;
    var e=Reflect.field(v,"event");
    if(str(e,"type") == "message_start") s.message=str(Reflect.field(e,"message"),"id");
    if(str(e,"type") == "content_block_delta") {
     var d=Reflect.field(e,"delta");
     if(str(d,"type") == "text_delta" && valid(s.message,128)) s.conversation.delta(s.message,turn,str(d,"text"));
    }
   case "assistant", "user":
    if(Reflect.field(v,"parent_tool_use_id") != null) return;
    var message=Reflect.field(v,"message"),content:Dynamic=Reflect.field(message,"content");
    if(!Std.isOfType(content,Array)) return;
    var id=str(message,"id");if(!valid(id,128)) id=str(v,"uuid");
    if(!valid(id,128)) return;
    var text="";
    for(part in (cast content:Array<Dynamic>)) {
     switch(str(part,"type")) {
      case "text": if (text.length <= AgentContentCache.MAX_MESSAGE) text += str(part,"text");
      case "tool_use":
       var tool=str(part,"name");
       s.conversation.put(str(part,"id"),turn,"tool",tool,"",Json.stringify(Reflect.field(part,"input")),"inProgress");
      case "tool_result":
       var result=Reflect.field(part,"content");
       s.conversation.put(str(part,"tool_use_id"),turn,"tool","Tool",Std.isOfType(result,String) ? result : Json.stringify(result),"",Reflect.field(part,"is_error") == true ? "failed" : "completed");
      default:
     }
    }
    if(text != "") s.conversation.put(id,turn,type == "assistant" ? "agentMessage" : "userMessage",type == "assistant" ? "Claude" : "You",text,"","completed");
   case "result":
    var failed=Reflect.field(v,"is_error") == true;
    s.record.state=s.interrupting ? "interrupted" : failed ? "failed" : "completed";
    s.interrupting=false;
    s.conversation.finish(turn,s.record.state);s.record.turn=null;s.busy=false;s.approvals.clear();
    if(failed) s.error=str(v,"result");
    if(s.record.state != "completed" && s.inputs.pending().length > 0) s.record.queuePaused=true;
    try save(s) catch(_:Dynamic) {fail(s,"Claude result could not be saved");return;}
    AgentViewChanges.mark(s.record.id);
    var modeTransport = s.transport;
    if(modeTransport != null) {
     syncPendingPermissionMode(s, modeTransport, function() drain(s));
    } else {
     drain(s);
    }
   default:
  }
 }
 function syncPendingPermissionMode(s:ClaudeSession,modeTransport:ClaudeTransport,onDone:Void->Void):Void {
  var deferredMode = s.pendingPermissionMode;
  if(deferredMode == null || s.changingMode || !s.ready || s.transport != modeTransport) {
   onDone();
   return;
  }
  if(deferredMode == s.currentPermissionMode) {
   s.pendingPermissionMode = null;
   onDone();
   return;
  }
  s.changingMode = true;
  modeTransport.request("set_permission_mode", {mode: deferredMode}, clock(), function(r) {
   if(s.transport != modeTransport) return;
   s.changingMode = false;
   s.pendingPermissionMode = null;
   if(r.error == null) {
    s.currentPermissionMode = deferredMode;
    s.record.permissionMode = deferredMode;
    try save(s) catch(_:Dynamic) {}
   } else {
    s.record.permissionMode = s.currentPermissionMode;
    s.error = r.error;
    try save(s) catch(_:Dynamic) {}
    AgentViewChanges.mark(s.record.id);
   }
   onDone();
  });
 }
 public function poll():Void {
  nameBridge.poll();
  if(!storageFailed && nameBridge.available()) for(s in sessions) if(names(s).poll()) break;
  for(s in sessions) {
   var t=s.transport;
   if(t != null) {
    t.poll(clock());
    if(t.failure != null && s.transport == t) fail(s,t.failure);
    else drain(s);
   }
  }
 }
 public function create(q:AgentCreate,ctx:RpcContext<AgentRecord>):Void {
  if(storageFailed) {ctx.fail(Remote("storage_unavailable", "Agent storage requires recovery", false));return;}
  if(!valid(q.id,128) || !valid(q.name,256) || (q.thread != null && !uuid(q.thread))
    || (q.defaultModel != null && !valid(q.defaultModel,256)) || q.defaultEffort != null) {
   ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid Claude session configuration; effort overrides are not supported", false));return;
  }
  var previous=sessions.get(q.id);
  if(previous != null) {
   if(previous.record.name != q.name || previous.record.group != q.group || (q.thread != null && previous.record.thread != q.thread)
    || directories.differs(q.directory,previous.record.cwd))
    ctx.fail(Remote("conflict", "Agent identity is already reserved", false));
   else ctx.respond(copy(previous.record));
   return;
  }
  if(workspace.service.WorkspaceArchive.isGroupArchived(q.group, groups())) {
   ctx.fail(Remote(workspace.service.WorkspaceErrorCodes.GROUP_ARCHIVED, "Group is archived; unarchive it first", false));return;
  }
  var cwd=directories.forAgent(groups(),q.group,q.directory,error->ctx.fail(error));
  if(cwd == null) return;
  var selected=q.permissionProfile == null ? "default" : q.permissionProfile;
  if(!mode(selected)) {ctx.fail(Remote("invalid_permissions", "Choose default, acceptEdits, auto, plan or bypassPermissions", false));return;}
  if(q.thread != null) for(s in sessions) if(s.record.thread == q.thread) {ctx.fail(Remote("conflict", "Session is already attached", false));return;}
  var hex=haxe.crypto.Sha256.encode(Std.string(clock()) + ":" + Math.random() + ":" + q.id);
  var id=hex.substr(0,8)+"-"+hex.substr(8,4)+"-4"+hex.substr(13,3)+"-a"+hex.substr(17,3)+"-"+hex.substr(20,12);
  var s=session({id:q.id,name:q.name,group:q.group,cwd:cwd,thread:q.thread == null ? id : q.thread,state:"disconnected",turn:null,
   workspaceRoot:directories.root,provider:"claude",nameMetadata:{source:"native",nativeName:null},permissionMode:selected,preferredModel:q.defaultModel,
   parentRef:q.parentRef,notifyParent:q.notifyParent});
  try save(s) catch(_:Dynamic) {ctx.fail(Remote("storage_unavailable", "Claude reservation failed", false));return;}
  sessions.set(q.id,s);launch(s,q.thread != null);ctx.respond(copy(s.record));
 }
 /** Sends one prompt to the running process. Null when it was queued; else why it was not. */
 function deliver(s:ClaudeSession,q:AgentAction,?input:AgentInputMessage,isSteer:Bool=false):Null<{code:String,message:String}> {
  var t=s.transport;
  if(t == null || !s.ready) return {code:WorkspaceErrorCodes.AGENT_DISCONNECTED,message:"Explicitly resume this Claude session before sending requests"};
  function error(code:String,message:String):{code:String,message:String} return {code:code,message:message};
  if(q.text==null || q.text.length>8192 || (StringTools.trim(q.text)=="" && (q.imageIds==null || q.imageIds.length==0)) || s.busy || s.record.state == "uncertain") return error(WorkspaceErrorCodes.AGENT_BUSY, "Claude is busy or delivery requires reconciliation");
  if(q.effort != null || (q.model != null && q.model != s.record.preferredModel)) return error(WorkspaceErrorCodes.INVALID_INPUT, "Set the Claude model before sending; effort overrides are unsupported");
  var turn=input != null ? "turn-" + input.id : "turn-" + (++s.serial) + "-" + Std.string(clock());
  var itemId=input != null ? input.id : turn;
  var content:Dynamic=q.text;
  if(q.imageIds!=null && q.imageIds.length>0) {
   var images=imagePrepare==null ? null : imagePrepare(s.record.id,q.imageIds,input != null ? turn : null,input != null ? itemId : null);
   if(images==null) return error("image_unavailable","An image is unavailable; remove it and upload it again");
   var blocks:Array<Dynamic>=[];
   if(q.text!="") blocks.push({type:"text",text:q.text});
   for(image in images) blocks.push({type:"image",source:{type:"base64",media_type:Reflect.field(image,"mimeType"),data:Reflect.field(image,"data")}});
   content=blocks;
   var encoded=haxe.io.Bytes.ofString(Json.stringify({type:"user",session_id:s.record.thread,message:{role:"user",content:content},parent_tool_use_id:null}));
   if(encoded.length+1>ClaudeTransport.MAX_FRAME_BYTES) return error("image_unavailable","Images exceed the Claude input limit");
   if(input == null && (imageHold==null || !imageHold(s.record.id,s.record.thread,turn,itemId,q.imageIds))) return error("image_unavailable","Could not retain this image for Claude");
  }
  s.record.state="working";s.record.turn=turn;s.error=null;s.busy=true;
  if(input != null) input.state="sending";
  s.conversation.put(itemId,turn,"userMessage",isSteer ? "You · Steering" : "You",q.text,"","completed");
  if(q.imageIds!=null && q.imageIds.length>0) s.conversation.attachImages(turn,itemId,q.imageIds);
  // Write-ahead state: a daemon crash must never cause an automatic prompt retry.
  try save(s) catch(_:Dynamic) {s.busy=false;s.record.state="uncertain";AgentViewChanges.mark(s.record.id);return error("storage_unavailable","Prompt was not queued");}
  if(!t.send({type:"user",session_id:s.record.thread,message:{role:"user",content:content},parent_tool_use_id:null})) {
   fail(s,"Claude prompt queue failed; explicitly resume before another prompt");return error("backpressure","Claude prompt was not queued");
  }
  if(input != null) {
   s.inputs.finish(input,"sent");
   try save(s) catch(_:Dynamic) {}
  }
  return null;
 }
 function sendMidTurnSteer(s:ClaudeSession,input:AgentInputMessage):Void {
  var t=s.transport;
  if(t == null || !s.ready) {
   s.inputs.finish(input,"rejected","Resume Claude before steering");
   try save(s) catch(_:Dynamic) {}
   return;
  }
  var currentTurn = s.record.turn;
  var turn:String = currentTurn == null ? "session" : currentTurn;
  var content:Dynamic = input.text;
  var ids = input.imageIds;
  if(ids != null && ids.length > 0) {
   var images = imagePrepare == null ? null : imagePrepare(s.record.id,ids,turn,input.id);
   if(images == null) {
    s.inputs.finish(input,"rejected","An image is unavailable; remove it and upload it again");
    try save(s) catch(_:Dynamic) {}
    return;
   }
   var blocks:Array<Dynamic> = [];
   if(input.text != "") blocks.push({type:"text",text:input.text});
   for(image in images) blocks.push({type:"image",source:{type:"base64",media_type:Reflect.field(image,"mimeType"),data:Reflect.field(image,"data")}});
   content = blocks;
   var encoded = haxe.io.Bytes.ofString(Json.stringify({type:"user",session_id:s.record.thread,message:{role:"user",content:content},parent_tool_use_id:null}));
   if(encoded.length + 1 > ClaudeTransport.MAX_FRAME_BYTES) {
    s.inputs.finish(input,"rejected","Images exceed the Claude input limit");
    try save(s) catch(_:Dynamic) {}
    return;
   }
  }
  s.conversation.put(input.id,turn,"userMessage","You · Steering",input.text,"","completed");
  if(ids != null && ids.length > 0) s.conversation.attachImages(turn,input.id,ids);
  try save(s) catch(_:Dynamic) {
   s.inputs.finish(input,"uncertain");
   s.inputs.pause();
   AgentViewChanges.mark(s.record.id);
   return;
  }
  if(!t.send({type:"user",session_id:s.record.thread,message:{role:"user",content:content},parent_tool_use_id:null})) {
   s.inputs.finish(input,"rejected","Claude input queue is full");
   try save(s) catch(_:Dynamic) {}
   return;
  }
  s.inputs.finish(input,"sent");
  try save(s) catch(_:Dynamic) {}
 }
 function deliverInput(s:ClaudeSession,input:AgentInputMessage,isSteer:Bool):Void {
  var action:AgentAction = {workspace:"",instance:"",id:s.record.id,action:"prompt",text:input.text,request:null,imageIds:input.imageIds};
  var problem = deliver(s,action,input,isSteer);
  if(problem != null) {
   if(problem.code == "image_unavailable") {
    if(isSteer) s.inputs.requeue(input);
    if(s.inputs.pending().length > 0) s.record.queuePaused = true;
    s.error = problem.message;
   } else {
    s.inputs.finish(input,"rejected",problem.message);
    if(!isSteer && s.inputs.pending().length > 0) s.record.queuePaused = true;
   }
   try save(s) catch(_:Dynamic) {}
  }
 }
 function drain(s:ClaudeSession):Void {
  if(!s.ready || s.busy || s.changingMode || s.record.queuePaused == true || s.approvals.keys().hasNext() || s.inputs.hasActiveDelivery()) return;
  var next = s.inputs.next();
  if(next != null) deliverInput(s,next,false);
 }
 function submitInput(s:ClaudeSession,q:AgentAction,ctx:RpcContext<AgentView>):Void {
  var kind = q.action == "queue" ? "queue" : "steer";
  var text = q.text;
  var ids = q.imageIds;
  var reqId = q.request;
  if(text == null || haxe.io.Bytes.ofString(text).length > AgentInputQueue.MAX_BYTES
    || (StringTools.trim(text) == "" && (ids == null || ids.length == 0))
    || reqId == null || !valid(reqId,128)) {
   ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "A current input token and a message of at most 4096 bytes are required", false));return;
  }
  var existing = s.inputs.find(reqId);
  if(existing != null) {
   if(existing.kind != kind || existing.fingerprint != AgentInputQueue.fingerprint(kind,text,ids))
    ctx.fail(Remote("conflict", "Input token already belongs to another message", false));
   else ctx.respond(view(s));
   return;
  }
  if(reqId != s.inputs.token()) {ctx.fail(Remote("stale_input", "The input token has expired; refresh the session before submitting again", false));return;}
  if(!s.ready || s.transport == null) {ctx.fail(Remote(WorkspaceErrorCodes.AGENT_DISCONNECTED, "Resume Claude before submitting messages", false));return;}
  var isMidTurn = kind == "steer" && (s.busy || s.approvals.keys().hasNext());
  if(kind == "steer" && (s.inputs.hasActiveDelivery() || (!isMidTurn && s.changingMode))) {ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Wait for the pending Claude operation", false));return;}
  if(!s.inputs.canAdd(text,kind,ids)) {ctx.fail(Remote("limit", "Pending inputs are limited to eight messages and 4096 total bytes", false));return;}
  if(ids != null && ids.length > 0) {
   var prepared = imagePrepare == null ? null : imagePrepare(s.record.id,ids,null,null);
   if(prepared == null) {ctx.fail(Remote("image_unavailable", "An image is unavailable; remove it and upload it again", false));return;}
   var previewBlocks:Array<Dynamic> = [];
   if(text != "") previewBlocks.push({type:"text",text:text});
   for(image in prepared) previewBlocks.push({type:"image",source:{type:"base64",media_type:Reflect.field(image,"mimeType"),data:Reflect.field(image,"data")}});
   var encodedPreview = haxe.io.Bytes.ofString(Json.stringify({type:"user",session_id:s.record.thread,message:{role:"user",content:previewBlocks},parent_tool_use_id:null}));
   if(encodedPreview.length + 1 > ClaudeTransport.MAX_FRAME_BYTES) {
    ctx.fail(Remote("image_unavailable", "Images exceed the Claude input limit", false));return;
   }
   var activeTurn = s.record.turn;
   var holdTurn:String = isMidTurn ? (activeTurn == null ? "session" : activeTurn) : "turn-" + reqId;
   if(imageHold == null || !imageHold(s.record.id,s.record.thread,holdTurn,reqId,ids)) {
    ctx.fail(Remote("image_unavailable", "Could not retain this image for Claude", false));return;
   }
  }
  var input = s.inputs.add(reqId,kind,text,ids);
  try save(s) catch(_:Dynamic) {fail(s,"Claude input could not be saved before delivery");ctx.fail(Remote("storage_unavailable","Claude input could not be saved",false));return;}
  if(kind == "queue") {
   drain(s);
   ctx.respond(view(s));
   return;
  }
  if(isMidTurn) sendMidTurnSteer(s,input);
  else deliverInput(s,input,true);
  ctx.respond(view(s));
 }
 public function action(q:AgentAction,ctx:RpcContext<AgentView>):Void {
  var s=sessions.get(q.id);
  if(s == null) {ctx.fail(Remote("unknown_agent", "Unknown Claude agent", false));return;}
  function error(code:String,message:String,ambiguous:Bool=false):Void {ctx.fail(Remote(code, message, ambiguous));}
  if(q.action == "read") {
   importTranscript(s);
   var before=q.after == null ? null : s.conversation.offset(q.after);
   if(q.after != null && before == null) {error("invalid_cursor","Refresh activity history");return;}
   ctx.respond(view(s,before));return;
  }
  if(storageFailed) {error("storage_unavailable","Agent storage requires recovery");return;}
  if (q.action == "archive" || q.action == "unarchive") {
   var wantArchived = q.action == "archive";
   try AgentMetadata.setArchived(s.record, wantArchived, function() save(s)) catch (_:Dynamic) {
    storageFailed = true; error("storage_unavailable", "Session archive state could not be saved"); return;
   }
   if (wantArchived || isArchived(s)) releaseForArchive(s);
   AgentViewChanges.mark(s.record.id);
   ctx.respond(view(s)); return;
  }
  if (q.action == "move" || q.action == "rename") {
   try {
    var error = q.action == "move"
     ? AgentMetadata.move(s.record, q.request, q.text, groups(), function() save(s), q.order, q.parentRef)
     : AgentMetadata.rename(s.record, q.request, q.text, function() save(s));
    if (error != null) {ctx.fail(Remote(error, "Session metadata changed or the new name or destination is invalid", false));return;}
   } catch (_:Dynamic) {
    storageFailed = true;
    ctx.fail(Remote("storage_unavailable", "Session metadata could not be saved", false));return;
   }
   if (q.action == "move" && isArchived(s)) releaseForArchive(s);
   ctx.respond(view(s));return;
  }
  if(q.action == "delete") {
   if(s.busy || s.changingMode || s.record.state == "needs-attention" || s.inputs.pending().length > 0) {error(WorkspaceErrorCodes.AGENT_BUSY, "Stop the turn and remove pending inputs before removing this session");return;}
   var result=view(s);
   try {if(persistence != null) persistence.removeAgent(q.id);} catch(_:Dynamic) {storageFailed=true;error("storage_unavailable","Session could not be removed");return;}
   if(s.process != null) processes.release(s.process);
   var sync=nameSync.get(q.id);if(sync!=null) sync.dispose();nameSync.remove(q.id);
   sessions.remove(q.id);AgentViewChanges.forget(q.id);ctx.respond(result);return;
  }
  if(isArchived(s)) {error(workspace.service.WorkspaceErrorCodes.AGENT_ARCHIVED,"Agent session is archived; unarchive it first");return;}
  if(q.action == "queue" || q.action == "steer") {submitInput(s,q,ctx);return;}
  if(q.action == "remove-input") {
   var input = s.inputs.find(q.request);
   if(input == null) {error("resolved","This input is no longer retained");return;}
   if(input.state == "cancelled") {ctx.respond(view(s));return;}
   if(input.state != "queued" && input.state != "uncertain" && input.state != "rejected") {error("resolved","Claude already accepted this message");return;}
   s.inputs.finish(input,"cancelled");
   s.inputs.clearPauseIfEmpty();
   try save(s) catch(_:Dynamic) {error("storage_unavailable","Input removal could not be saved");return;}
   ctx.respond(view(s));return;
  }
  if(q.action == "resume-queue" || q.action == "pause-queue") {
   if(q.action == "resume-queue" && !s.ready) {error(WorkspaceErrorCodes.AGENT_DISCONNECTED,"Resume Claude before resuming queued messages");return;}
   s.record.queuePaused = q.action == "pause-queue";
   try save(s) catch(_:Dynamic) {error("storage_unavailable","Queue policy could not be saved");return;}
   if(q.action == "resume-queue") drain(s);
   ctx.respond(view(s));return;
  }
  if(q.action == "permissions") {
   if(!mode(q.text)) {error(WorkspaceErrorCodes.INVALID_INPUT, "Unsupported Claude setting");return;}
   var modeTransport = s.transport;
   if(!s.ready || modeTransport == null) {
    if(s.broken != null) {error(WorkspaceErrorCodes.AGENT_DISCONNECTED, s.broken);return;}
    var previousMode = s.record.permissionMode;
    s.record.permissionMode = q.text;
    s.pendingPermissionMode = null;
    try save(s) catch(_:Dynamic) {s.record.permissionMode = previousMode;error("storage_unavailable","Claude settings could not be saved");return;}
    ctx.respond(view(s));return;
   }
   if(s.changingMode) {error(WorkspaceErrorCodes.AGENT_BUSY, "A permission change is already in progress");return;}
   var wasMidTurn = s.busy || s.approvals.keys().hasNext();
   s.changingMode = true;
   modeTransport.request("set_permission_mode",{mode:q.text},clock(),function(r) {
    if(s.transport != modeTransport) {
     error("provider_error", r.error != null ? r.error : "Claude session disconnected", true);
     return;
    }
    s.changingMode = false;
    if(isArchived(s)) {
     error(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first");
     return;
    }
    if(r.error != null) {
     if(wasMidTurn || s.busy || s.approvals.keys().hasNext()) {
      var previousMode = s.record.permissionMode;
      s.record.permissionMode = q.text;
      s.pendingPermissionMode = q.text;
      try save(s) catch(_:Dynamic) {
       s.record.permissionMode = previousMode;
       s.pendingPermissionMode = null;
       error("storage_unavailable","Claude settings could not be saved",true);return;
      }
      if(!s.busy && !s.approvals.keys().hasNext() && s.pendingPermissionMode != null) {
       syncPendingPermissionMode(s, modeTransport, function() drain(s));
      }
      ctx.respond(view(s));
      return;
     }
     fail(s,r.error);error("provider_error",r.error,true);return;
    }
    s.currentPermissionMode = q.text;
    s.record.permissionMode = q.text;
    s.pendingPermissionMode = null;
    try save(s) catch(_:Dynamic) {fail(s,"Claude settings could not be saved");error("storage_unavailable","Claude settings could not be saved",true);return;}
    ctx.respond(view(s));
   });return;
  }
  if(q.action == "inspect-name" || q.action == "rename-native") {
   if(!nativeNamingSupported()) {error("unsupported_operation","Native Claude naming is unavailable. Use Rename in Workbench or install the metadata adapter.");return;}
   var sync=names(s);
   if(q.action == "inspect-name") sync.inspect(function() ctx.respond(view(s)),function(problem) ctx.fail(problem));
   else if(q.request==null) error(WorkspaceErrorCodes.INVALID_INPUT, "Reopen Rename before saving");
   else sync.rename(q.request,q.expectedNativeName,q.text,function() ctx.respond(view(s)),function(problem) ctx.fail(problem));
   return;
  }
  if(q.action == "connect") {
   if(s.broken != null) {error("session_unavailable",s.broken);return;}
   if(s.transport == null) launch(s,true);
   ctx.respond(view(s));return;
  }
  if(!s.ready || s.transport == null) {
   // Typing into a session whose process ended resumes it and sends: one action, the same conversation. A session
   // with a message of uncertain delivery still has to be resumed by hand first.
   if(q.action == "prompt" && s.broken == null && s.queued == null && s.record.state != "uncertain" && s.record.state != "reconnect-failed"
     && s.inputs.pending().length == 0
     && (q.imageIds == null || q.imageIds.length == 0) && q.text != null && q.text.length <= 8192 && StringTools.trim(q.text) != ""
     && q.effort == null && (q.model == null || q.model == s.record.preferredModel)) {
    s.queued=q;
    AgentViewChanges.mark(s.record.id);
    if(s.transport == null) launch(s,true);
    if(s.transport == null) {error(WorkspaceErrorCodes.AGENT_DISCONNECTED, s.error == null ? "The session could not be resumed" : s.error);return;}
    ctx.respond(view(s));return;
   }
   error(WorkspaceErrorCodes.AGENT_DISCONNECTED, s.broken != null ? s.broken : "Explicitly resume this Claude session before sending requests");return;
  }
  var t=s.transport;
  if(q.action == "models") {ctx.respond(view(s));return;}
  if(q.action == "stop") {
   s.interrupting=true;
   if(s.inputs.pending().length > 0) s.record.queuePaused=true;
   try save(s) catch(_:Dynamic) {}
   t.request("interrupt",{},clock(),function(r) {
    if(r.error != null) {fail(s,r.error);error("provider_error",r.error,true);return;}
    ctx.respond(view(s));
   });return;
  }
  if(q.action == "model-settings") {
   if(s.busy || s.changingMode || s.approvals.keys().hasNext()) {error(WorkspaceErrorCodes.AGENT_BUSY, "Wait for this turn to finish");return;}
   if(q.effort != null || (q.model != null && !valid(q.model,256))) {error(WorkspaceErrorCodes.INVALID_INPUT, "Unsupported Claude setting");return;}
   s.busy=true;
   t.request("set_model",{model:q.model},clock(),function(r) {
    s.busy=false;
    if(isArchived(s)) {
     error(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first");
     return;
    }
    if(s.transport != t) {
     error("provider_error", r.error != null ? r.error : "Claude session disconnected", true);
     return;
    }
    if(r.error != null) {fail(s,r.error);error("provider_error",r.error,true);return;}
    s.record.preferredModel=q.model;s.currentModel=q.model;
    try save(s) catch(_:Dynamic) {fail(s,"Claude settings could not be saved");error("storage_unavailable","Claude settings could not be saved",true);return;}
    ctx.respond(view(s));
   });return;
  }
  if(q.action == "prompt") {
   if(s.changingMode) {error(WorkspaceErrorCodes.AGENT_BUSY, "A permission change is already in progress");return;}
   var problem=deliver(s,q);
   if(problem != null) error(problem.code,problem.message); else ctx.respond(view(s));
   return;
  }
  var r=q.request == null ? null : s.approvals.get(q.request);
  if(r == null) {error("resolved","Request has resolved or disconnected");return;}
  if(q.text == null || haxe.io.Bytes.ofString(q.text).length > 8192) {error(WorkspaceErrorCodes.INVALID_INPUT, "Answer exceeds limit");return;}
  var response:Dynamic;
  if(q.action == "decline") response={behavior:"deny",message:"Declined by user"};
  else if(q.action == "approve" && r.tool != "AskUserQuestion" && r.reviewable) response={behavior:"allow",updatedInput:r.input};
  else if(q.action == "answer-questions" && r.tool == "AskUserQuestion" && r.reviewable) {
   var validated = StructuredQuestions.answers(r.structured,q.text,"claude");
   if (validated == null) {error(WorkspaceErrorCodes.INVALID_INPUT, "Review and answer every question");return;}
   var answers:Dynamic = {};
   for (id => values in validated) {
    var index = Std.parseInt(id);
    if (index == null || index < 0 || index >= r.questions.length) {error(WorkspaceErrorCodes.INVALID_INPUT, "Unknown question");return;}
    Reflect.setField(answers,r.questions[index],values.join(", "));
   }
   var updated = Reflect.copy(r.input); Reflect.setField(updated,"answers",answers);
   response = {behavior:"allow",updatedInput:updated};
  } else if(q.action == "answer" && r.tool == "AskUserQuestion" && r.reviewable) {
   var answers:Dynamic={},seen:Map<Int,Bool>=[],seenCount=0;
   for(line in q.text.split("\n")) {
    var at=line.indexOf("="),index=Std.parseInt(line.substring(0,at));
    if(at <= 0 || index == null || Std.string(index) != line.substring(0,at) || index < 0 || index >= r.questions.length || seen.exists(index)) {error(WorkspaceErrorCodes.INVALID_INPUT, "Answer each question as index=value");return;}
    seen.set(index,true);seenCount++;Reflect.setField(answers,r.questions[index],line.substring(at+1));
   }
   if(seenCount != r.questions.length) {error(WorkspaceErrorCodes.INVALID_INPUT, "Answer every question");return;}
   var updated=Reflect.copy(r.input);Reflect.setField(updated,"answers",answers);
   response={behavior:"allow",updatedInput:updated};
  } else {error("unsupported_request","Review the complete request before responding");return;}
  if(!t.respond(q.request,response)) {error("backpressure","Claude response was not queued");return;}
  s.approvals.remove(q.request);if(!s.approvals.keys().hasNext()) s.record.state="working";
  AgentViewChanges.mark(s.record.id);
  ctx.respond(view(s));
 }
 public function activeCount():Int {
  var n = 0;
  for(s in sessions) if(s.busy || s.changingMode || s.record.state == "needs-attention" || (s.inputs.next() != null && s.record.queuePaused != true)) n++;
  return n;
 }
 public function updateActivityCount():Int {
  var n = 0;
  for(s in sessions) if(s.transport != null) n++;
  for(sync in nameSync) if(sync.busy) n++;
  return n;
 }
 public function dispose():Void {
  for(sync in nameSync) sync.dispose();nameBridge.dispose();
  for(s in sessions) if(s.transport != null) fail(s,"Workspace daemon closed; explicitly resume this session");
 }
}
