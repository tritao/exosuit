package app;

import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcContext;
import haxeon.rpc.RpcError;
import haxeon.rpc.MemoryTransport;
import workspace.provider.LocalAgentProvider;
import workspace.provider.AgentMessageSource;
import workspace.provider.AgentViewChanges;
import workspace.provider.WorkspaceAgentService;
import workspace.service.WorkspaceAgentProtocol;
import workspace.transport.RpcCalls;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcFailures;

/** Routing boundaries exercised without depending on any vendor CLI or provider order. */
class AgentServiceTest {
 static function require(ok:Bool,message:String):Void {if(!ok) throw message;}
 public static function run():Void {
  var questions=workspace.provider.StructuredQuestions.project("codex",{questions:[{id:"mode",header:"Mode",question:"Choose a mode",isOther:false,isSecret:false,
   options:[{label:"Careful",description:"Run checks"},{label:"Fast",description:"Short run"}]}]});
  require(questions != null && questions.length==1 && !questions[0].multiple,"Native question projection failed");
  require(workspace.provider.StructuredQuestions.answers(questions,'[{"id":"mode","answers":["Careful"]}]',"codex") != null,
   "Exact native choice was rejected");
  require(workspace.provider.StructuredQuestions.answers(questions,'[{"id":"mode","answers":["invented"]}]',"codex") == null
   && workspace.provider.StructuredQuestions.answers(questions,'[{"id":"mode","answers":["Careful","Fast"]}]',"codex") == null
   && workspace.provider.StructuredQuestions.answers(questions,'[{"id":"other","answers":["Careful"]}]',"codex") == null,
   "Structured answers bypassed retained question constraints");
  var multi=workspace.provider.StructuredQuestions.project("claude",{questions:[{header:"Checks",question:"Which checks?",multiSelect:true,
   options:[{label:"Build",description:""},{label:"Tests",description:""}]}]});
  require(multi != null && multi[0].multiple && workspace.provider.StructuredQuestions.answers(multi,'[{"id":"0","answers":["Build","Tests"]}]',"claude") != null,
   "Claude multiple selections were not preserved");
  require(workspace.provider.StructuredQuestions.project("codex",{questions:[{id:"mode",header:"Mode",question:StringTools.rpad("", "界", 1000),options:null}]}) == null,
   "Oversized UTF-8 question was presented as complete");
  var pending:Array<AgentRequest> = [];
  for (i in 0...16) pending.push({id:"request-"+i,method:"item/tool/requestUserInput",detail:StringTools.rpad("", "界", 1800),reviewable:true});
  var page=workspace.provider.AgentRequestPage.project(pending);
  require(page.requests.length>0 && page.omitted==pending.length-page.requests.length
   && std.wire.MessagePack.encode(page.requests).length <= workspace.provider.AgentRequestPage.MAX_BYTES,
   "Pending request page exceeded its relay budget");
  pending.shift();
  var next=workspace.provider.AgentRequestPage.project(pending);
  require(next.requests[0].id=="request-1","Resolved request blocked the next queued decision");
  var oversized:Array<AgentRequest>=[{id:"huge",method:"item/tool/requestUserInput",detail:"Question",reviewable:true,
   options:[StringTools.rpad("", "x", 12000)]}];
  var fallback=workspace.provider.AgentRequestPage.project(oversized);
  require(fallback.requests.length==1 && fallback.requests[0].id=="huge" && !fallback.requests[0].reviewable
   && fallback.requests[0].options==null && fallback.omitted==0,"Oversized request lost its safe decline path");
  var alpha=new MessageFixtureProvider("alpha",31),beta=new FixtureProvider("beta",1);
  var now=1000.0;
  var clock=function() return now;
  var service=new WorkspaceAgentService("w","owner","/work",workspace.provider.AgentProviderFactory.built([alpha,beta]),null,null,clock);
  var pair=MemoryTransport.pair(),client=new RpcConnection(pair.client,new ClockTimeSource(clock)),server=new RpcConnection(pair.server,new ClockTimeSource(clock));
  service.bind(server,[WorkspaceAgentProtocol.READ,WorkspaceAgentProtocol.CONTROL]);
  function create(kind:String,id:String):String {
   var code="pending";
   RpcCalls.call(client, WorkspaceAgentProtocol.CREATE,{workspace:"w",instance:"owner",id:id,name:"Fixture",group:"work",thread:null,provider:kind},1000,
    function(_) code="ok",function(error) code=error.code());
   server.poll();client.poll();return code;
  }
  require(create("beta","new")=="limit" && beta.creates==0,"Global catalog limit was not enforced across providers");
  require(create("beta","alpha-0")=="conflict" && beta.creates==0,"Cross-provider resource identity was routed incorrectly");
  require(create("missing","new")=="invalid_provider","Unknown provider was silently substituted");
  require(create("alpha","alpha-0")=="ok" && alpha.creates==1,"Idempotent creation was blocked by global capacity");
  var catalog:Null<AgentCatalog>=null;
  RpcCalls.call(client, WorkspaceAgentProtocol.LIST,{workspace:"w",instance:"owner"},1000,function(r) catalog=r,function(error) throw RpcFailures.message(error));
  server.poll();client.poll();
  require(catalog!=null && catalog.records.length==6 && catalog.next!=null && catalog.notifications==true,"Combined catalog pagination or push flag failed");
  var duplicate=false;
  try new WorkspaceAgentService("w","owner","/work",workspace.provider.AgentProviderFactory.built([alpha,alpha])) catch(_:Dynamic) duplicate=true;
  require(duplicate,"Duplicate provider registration was accepted");
  var roPair=MemoryTransport.pair(),ro=new RpcConnection(roPair.client,new ClockTimeSource(clock)),roServer=new RpcConnection(roPair.server,new ClockTimeSource(clock)),denied=false;
  service.bind(roServer,[WorkspaceAgentProtocol.READ]);
  RpcCalls.call(ro, WorkspaceAgentProtocol.CREATE,{workspace:"w",instance:"owner",id:"alpha-0",name:"Fixture",group:"work",thread:null,provider:"alpha"},1000,
   function(_) throw "Read-only create was accepted",function(error) denied=error.code()=="unauthorized");
  roServer.poll();ro.poll();require(denied && alpha.creates==1,"Authorization did not fence the adapter side effect");
  denied=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.IMAGE_UPLOAD,{workspace:"w",instance:"owner",session:"alpha-0",operation:"begin",
   upload:null,size:64,offset:0,bytes:null},1000,function(_) throw "Read-only image upload was accepted",function(error) denied=error.code()=="unauthorized");
  roServer.poll();ro.poll();require(denied,"Image upload ignored control permission");
  var unsupported=false;
  RpcCalls.call(client, WorkspaceAgentProtocol.IMAGE_UPLOAD,{workspace:"w",instance:"owner",session:"beta-0",operation:"begin",
   upload:null,size:64,offset:0,bytes:null},1000,function(_) throw "Non-Codex image upload was accepted",function(error) unsupported=error.code()=="unsupported_operation");
  server.poll();client.poll();require(unsupported,"Non-Codex provider advertised image upload");
  var noReadPair=MemoryTransport.pair(), noRead=new RpcConnection(noReadPair.client,new ClockTimeSource(clock)), noReadServer=new RpcConnection(noReadPair.server,new ClockTimeSource(clock));
  service.bind(noReadServer,[]); denied=false;
  RpcCalls.call(noRead, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"w",instance:"owner",session:"alpha-0",turn:"t",item:"i",token:"1",offset:0},1000,
   function(_) throw "Content read without authorization was accepted",function(error) denied=error.code()=="unauthorized");
  noReadServer.poll();noRead.poll();require(denied,"Message content ignored read permission");
  unsupported=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"w",instance:"owner",session:"beta-0",turn:"t",item:"i",token:"1",offset:0},1000,
   function(_) throw "Non-Codex content was accepted",function(error) unsupported=error.code()=="content_unavailable");
  roServer.poll();ro.poll();require(unsupported,"Message content ignored provider ownership");
  var loaded:Null<AgentContentChunk>=null;
  RpcCalls.call(ro, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"w",instance:"owner",session:"alpha-0",turn:"t",item:"i",token:"1",offset:0},1000,
   function(chunk) loaded=chunk,function(error) throw RpcFailures.message(error));
  roServer.poll();ro.poll();require(loaded != null && loaded.bytes.toString()=="Complete response" && alpha.reads==1,"Optional message source was not routed with read permission");
  denied=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"other",instance:"owner",session:"alpha-0",turn:"t",item:"i",token:"1",offset:0},1000,
   function(_) throw "Cross-workspace message read accepted",function(error) denied=error.code()=="unauthorized");
  roServer.poll();ro.poll();require(denied && alpha.reads==1,"Workspace check did not fence message source");
  denied=false;
  RpcCalls.call(noRead, WorkspaceAgentProtocol.MESSAGE_IMAGE,{workspace:"w",instance:"owner",session:"alpha-0",turn:"t",item:"i",token:"image",offset:0},1000,
   function(_) throw "Sent image read without permission was accepted",function(error) denied=error.code()=="unauthorized");
  noReadServer.poll();noRead.poll();require(denied,"Sent image ignored read permission");
  denied=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.MESSAGE_IMAGE,{workspace:"other",instance:"owner",session:"alpha-0",turn:"t",item:"i",token:"image",offset:0},1000,
   function(_) throw "Cross-workspace sent image read accepted",function(error) denied=error.code()=="unauthorized");
  roServer.poll();ro.poll();require(denied,"Sent image ignored workspace ownership");
  denied=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.MESSAGE_IMAGE,{workspace:"w",instance:"other",session:"alpha-0",turn:"t",item:"i",token:"image",offset:0},1000,
   function(_) throw "Cross-instance sent image read accepted",function(error) denied=error.code()=="unauthorized");
  roServer.poll();ro.poll();require(denied,"Sent image ignored service instance");
  unsupported=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.MESSAGE_IMAGE,{workspace:"w",instance:"owner",session:"beta-0",turn:"t",item:"i",token:"image",offset:0},1000,
   function(_) throw "Unknown sent image accepted",function(error) unsupported=error.code()=="image_unavailable");
  roServer.poll();ro.poll();require(unsupported,"Missing sent image did not report unavailable");
  noRead.close();noReadServer.close();
  // Push watch: unauthorized denied, invalid id rejected, idle silent, coalesced burst, record change, and unwatch.
  var watchPair=MemoryTransport.pair(),watchClient=new RpcConnection(watchPair.client,new ClockTimeSource(clock)),watchServer=new RpcConnection(watchPair.server,new ClockTimeSource(clock));
  service.bind(watchServer,[]);
  denied=false;
  RpcCalls.call(watchClient, WorkspaceAgentProtocol.WATCH,{workspace:"w",instance:"owner",ids:["alpha-0"]},1000,
   function(_) throw "Unauthorized watch accepted",function(error) denied=error.code()=="unauthorized");
  watchServer.poll();watchClient.poll();
  require(denied && service.watcherCount()==0,"WATCH ignored read permission");
  watchClient.close();watchServer.close();

  var invalidWatch=false;
  RpcCalls.call(ro, WorkspaceAgentProtocol.WATCH,{workspace:"w",instance:"owner",ids:[""]},1000,
   function(_) throw "Empty watch id accepted",function(error) invalidWatch=error.code()==workspace.service.WorkspaceErrorCodes.INVALID_INPUT);
  roServer.poll();ro.poll();
  require(invalidWatch,"WATCH accepted empty session id");

  var changes:Array<AgentViewChange>=[];
  ro.onNotification(WorkspaceAgentProtocol.CHANGED,WorkspaceAgentProtocol.decodeChange,function(c) changes.push(c));
  var watchResult:Null<AgentWatchResult>=null;
  RpcCalls.call(ro, WorkspaceAgentProtocol.WATCH,{workspace:"w",instance:"owner",ids:["alpha-0"]},1000,
   function(r) watchResult=r,function(error) throw RpcFailures.message(error));
  roServer.poll();ro.poll();
  require(watchResult != null && watchResult.watching && watchResult.count==1 && service.watcherCount()==1,"WATCH did not register session");

  // Idle ticks emit zero notifications even across long intervals, and nextNotifyIn is -1.
  for (_ in 0...10) { now += 1000; service.poll(); roServer.poll(); ro.poll(); }
  require(changes.length==0 && service.nextNotifyIn(now) < 0,"Idle watched session emitted unexpected CHANGED notifications or wake delay");

  // Conversation/view mutation emits CHANGED immediately on poll, and rapid burst coalesces within NOTIFY_MS.
  AgentViewChanges.mark("alpha-0");
  service.poll(); roServer.poll(); ro.poll();
  require(changes.length==1 && changes[0].id=="alpha-0" && changes[0].instance=="owner" && service.nextNotifyIn(now) < 0,"First change did not push CHANGED");
  var firstRev=changes[0].revision;
  for (_ in 0...5) {
   now += 20;
   AgentViewChanges.mark("alpha-0");
   service.poll(); roServer.poll(); ro.poll();
  }
  require(changes.length==1,"Rapid burst within NOTIFY_MS was not coalesced");
  var pendingDelay = service.nextNotifyIn(now);
  require(pendingDelay > 0.0 && pendingDelay <= WorkspaceAgentService.NOTIFY_MS / 1000.0,
   "nextNotifyIn did not report pending coalesced notification delay");
  now += WorkspaceAgentService.NOTIFY_MS;
  service.poll(); roServer.poll(); ro.poll();
  require(changes.length==2 && changes[1].revision > firstRev && service.nextNotifyIn(now) < 0,"Coalesced tail change was not flushed after NOTIFY_MS");

  // Provider state mutation marking AgentViewChanges also pushes CHANGED.
  alpha.setState("alpha-0","working");
  now += WorkspaceAgentService.NOTIFY_MS;
  service.poll(); roServer.poll(); ro.poll();
  require(changes.length==3 && changes[2].id=="alpha-0","Provider state transition did not push CHANGED");

  // ACTION("read") that marks AgentViewChanges synchronously (simulating Claude/Pi importTranscript) must not push a spurious CHANGED back to the reader, while still notifying other watchers.
  var peerChanges:Array<AgentViewChange>=[];
  client.onNotification(WorkspaceAgentProtocol.CHANGED,WorkspaceAgentProtocol.decodeChange,function(c) peerChanges.push(c));
  var peerWatch:Null<AgentWatchResult>=null;
  RpcCalls.call(client, WorkspaceAgentProtocol.WATCH,{workspace:"w",instance:"owner",ids:["alpha-0"]},1000,
   function(r) peerWatch=r,function(error) throw RpcFailures.message(error));
  server.poll(); client.poll();
  require(peerWatch != null && peerWatch.watching && service.watcherCount()==2,"Second watcher did not register");
  alpha.markOnRead=true;
  var readView:Null<AgentView>=null;
  RpcCalls.call(ro, WorkspaceAgentProtocol.ACTION,{workspace:"w",instance:"owner",id:"alpha-0",action:"read",text:"",request:null},1000,
   function(v) readView=v,function(error) throw RpcFailures.message(error));
  roServer.poll(); ro.poll();
  now += WorkspaceAgentService.NOTIFY_MS * 2;
  service.poll(); roServer.poll(); ro.poll(); server.poll(); client.poll();
  require(readView != null && readView.record.id=="alpha-0","Fixture ACTION(read) did not return AgentView");
  require(changes.length==3,"Synchronous AgentViewChanges.mark during ACTION(read) emitted a spurious CHANGED back to the same connection");
  require(peerChanges.length==1 && peerChanges[0].id=="alpha-0","Other watchers did not receive CHANGED from synchronous read import");
  alpha.markOnRead=false;
  RpcCalls.call(client, WorkspaceAgentProtocol.WATCH,{workspace:"w",instance:"owner",ids:[]},1000,
   function(_) {},function(error) throw RpcFailures.message(error));
  server.poll(); client.poll();
  require(service.watcherCount()==1,"Second watcher did not unwatch");

  // Failed ACTION("read") calling ctx.fail(...) must preserve pending CHANGED notification.
  AgentViewChanges.mark("alpha-0");
  alpha.failOnRead=Remote("temporary_error","Read failed",false);
  var failedReadCode="pending";
  RpcCalls.call(ro, WorkspaceAgentProtocol.ACTION,{workspace:"w",instance:"owner",id:"alpha-0",action:"read",text:"",request:null},1000,
   function(_) throw "Failed ACTION(read) unexpectedly succeeded",function(error) failedReadCode=error.code());
  roServer.poll(); ro.poll();
  require(failedReadCode=="temporary_error","Fixture failed ACTION(read) did not return expected error");
  alpha.failOnRead=null;
  now += WorkspaceAgentService.NOTIFY_MS * 2;
  service.poll(); roServer.poll(); ro.poll();
  require(changes.length==4 && changes[3].id=="alpha-0","Failed ACTION(read) suppressed a pending CHANGED notification");

  // Paginated ACTION("read", after != null) must also preserve pending CHANGED notification.
  AgentViewChanges.mark("alpha-0");
  var pagedView:Null<AgentView>=null;
  RpcCalls.call(ro, WorkspaceAgentProtocol.ACTION,{workspace:"w",instance:"owner",id:"alpha-0",action:"read",text:"",request:null,after:"cursor-1"},1000,
   function(v) pagedView=v,function(error) throw RpcFailures.message(error));
  roServer.poll(); ro.poll();
  require(pagedView != null && pagedView.record.id=="alpha-0","Paginated ACTION(read) did not return AgentView");
  now += WorkspaceAgentService.NOTIFY_MS * 2;
  service.poll(); roServer.poll(); ro.poll();
  require(changes.length==5 && changes[4].id=="alpha-0","Paginated ACTION(read, after != null) suppressed a pending CHANGED notification");

  // Unwatch removes watcher and stops further notifications; forget clears tracked revision cleanly.
  watchResult=null;
  RpcCalls.call(ro, WorkspaceAgentProtocol.WATCH,{workspace:"w",instance:"owner",ids:[]},1000,
   function(r) watchResult=r,function(error) throw RpcFailures.message(error));
  roServer.poll();ro.poll();
  require(watchResult != null && watchResult.watching && watchResult.count==0 && service.watcherCount()==0,"Empty WATCH did not unwatch");
  AgentViewChanges.mark("alpha-0");
  now += WorkspaceAgentService.NOTIFY_MS * 2;
  service.poll(); roServer.poll(); ro.poll();
  require(changes.length==5,"Unwatched session still received CHANGED notifications");
  AgentViewChanges.forget("alpha-0");
  require(AgentViewChanges.revision("alpha-0")==0,"AgentViewChanges.forget did not clear deleted session entry");

  service.dispose();require(alpha.disposed && beta.disposed,"Service lifecycle did not reach every adapter");
  client.close();server.close();ro.close();roServer.close();
  Sys.println("PASS: provider-neutral routing, combined limits/pagination, cross-provider identity, push watch and authorization");
 }
}

private class MessageFixtureProvider extends FixtureProvider implements AgentMessageSource {
 public var reads=0;
 public function messageContent(session:String,turn:String,item:String,token:String,offset:Int):Null<AgentContentChunk> {
  reads++;
  if (session!="alpha-0" || turn!="t" || item!="i" || token!="1" || offset!=0) return null;
  var bytes=haxe.io.Bytes.ofString("Complete response");
  return {token:token,offset:0,total:bytes.length,bytes:bytes,partial:false};
 }
}

private class FixtureProvider implements LocalAgentProvider {
 final kind:String;
 final entries:Array<AgentRecord>=[];
 public var creates=0;
 public var markOnRead=false;
 public var failOnRead:Null<haxeon.rpc.RpcError>=null;
 public var disposed=false;
 public function new(kind:String,count:Int) {
  this.kind=kind;
  for(i in 0...count) entries.push({id:kind+"-"+i,name:"Fixture",group:"work",cwd:"/work",thread:kind+"-"+i,state:"idle",turn:null,workspaceRoot:"/work",provider:kind});
 }
 public function driverKind():String return kind;
 public function nativeNamingSupported():Bool return false;
 public function summary():String return kind;
 public function owns(id:String):Bool {for(r in entries) if(r.id==id) return true;return false;}
 public function records():Array<AgentRecord> return entries.copy();
 public function setState(id:String,state:String):Void {for(r in entries) if(r.id==id) {r.state=state;AgentViewChanges.mark(id);}}
 public function create(q:AgentCreate,ctx:RpcContext<AgentRecord>):Void {
  creates++;for(r in entries) if(r.id==q.id) {ctx.respond(r);return;}
  throw "Unexpected fixture create side effect";
 }
 public function action(q:AgentAction,ctx:RpcContext<AgentView>):Void {
  if(q.action == "read") {
   if(failOnRead != null) {
    if(markOnRead) AgentViewChanges.mark(q.id);
    ctx.fail(failOnRead);
    return;
   }
   for(r in entries) if(r.id == q.id) {
    if(markOnRead) AgentViewChanges.mark(r.id);
    ctx.respond({record:r,activity:"fixture",requests:[],error:null});
    return;
   }
  }
  throw "Unexpected fixture action";
 }
 public function modelCatalog(q:AgentModelsQuery,ctx:RpcContext<AgentModelsPage>):Void throw "Unexpected fixture models";
 public function discover(q:AgentDiscoveryQuery,ctx:RpcContext<AgentDiscovery>):Void throw "Unexpected fixture discovery";
 public function enforceArchived(groups:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>):Void {}
 public function poll():Void {}
 public function activeCount():Int return 0;
 public function updateActivityCount():Int return 0;
 public function dispose():Void {disposed=true;}
}
