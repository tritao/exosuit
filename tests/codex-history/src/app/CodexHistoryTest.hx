package app;

import haxe.Json;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import process.ProcessManager;
import workspace.provider.CodexProvider;
import workspace.provider.WorkspaceAgentService;
import workspace.runtime.WorkspaceDirectories;
import workspace.service.WorkspaceAgentProtocol;
import workspace.transport.RpcCalls;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcFailures;

/** Actual native adapter and proxy bridge, deterministic peer and isolated state. */
class CodexHistoryTest {
 static function require(ok:Bool,message:String):Void if (!ok) throw message;
 static function main():Void {
  var args=Sys.args(), root=args[0], python=args[1], bridge=args[2], script=args[3];
  var directories=new WorkspaceDirectories(root);root=directories.root;
  var source:Array<Dynamic>=[];
  var longMessage="Older source 界\n\n```haxe\n"+StringTools.rpad("", "x", 5000)+"\n```\n";
  var largeMessage="Large source 雪\n\n```text\n"+StringTools.rpad("", "x",270000)+"\n```\n";
  for (i in 0...96) source.push({turnId:"history",completedAtMs:1,item:{id:"history-"+i,type:"agentMessage",text:i==8 ? longMessage : i==9 ? largeMessage : "Message "+i+" 界"}});
  sys.io.File.saveContent(root+"/history-fixture.json",Json.stringify(source));
  var threads:Dynamic={};
  Reflect.setField(threads,"history-thread",{id:"history-thread",cwd:root,status:{type:"idle"},turn:null});
  sys.io.File.saveContent(root+"/fake-codex.json",Json.stringify({threads:threads,starts:0,prompts:0}));
  var clock=function() return Sys.time()*1000, processes=new ProcessManager();
  var groups:Array<workspace.service.WorkspaceProtocol.WorkspaceGroup>=[{id:"work",name:"Work",cwd:root,revision:1}];
  var adapter=new CodexProvider("owner",directories,function() return groups,processes,clock,null,python,bridge,script);
  var service=new WorkspaceAgentService("w","owner",directories.root,workspace.provider.AgentProviderFactory.built([adapter]));
  var pair=MemoryTransport.pair(),client=new RpcConnection(pair.client,new ClockTimeSource(clock)),server=new RpcConnection(pair.server,new ClockTimeSource(clock));
  service.bind(server,[WorkspaceAgentProtocol.READ,WorkspaceAgentProtocol.CONTROL]);
  function pump():Void {server.poll();service.poll();client.poll();Sys.sleep(0.002);}
  function wait(done:Void->Bool):Void {
   var end=clock()+20000;
   while(!done()) {require(clock()<end,"Codex history fixture timed out: "+service.status);pump();}
  }
  var record:Null<AgentRecord>=null,code="";
  function create():Void {
   var done=false;code="";
   RpcCalls.call(client, WorkspaceAgentProtocol.CREATE,{workspace:"w",instance:"owner",id:"a",name:"History",group:"work",thread:"history-thread"},20000,
    function(r) {record=r;done=true;},function(e) {code=e.code();done=true;});
   wait(function() return done);
  }
  create();require(code=="provider_starting","Codex did not report lazy startup");
  wait(function() return StringTools.startsWith(service.status,"Codex connected"));
  create();require(record!=null && code=="","Codex fixture did not create a session");
  var value:Null<AgentView>=null;
  function action(kind:String,?after:String):AgentView {
   var done=false;code="";value=null;
   RpcCalls.call(client, WorkspaceAgentProtocol.ACTION,{workspace:"w",instance:"owner",id:"a",action:kind,text:"",request:null,after:after},20000,
    function(v) {value=v;done=true;},function(e) {code=e.code();done=true;});
   wait(function() return done);require(code=="" && value!=null,"Codex history action failed: "+kind+" "+code);
   return cast value;
  }
  function requests():Int {
   var count=0,path=root+"/history-requests.jsonl";
   if (sys.FileSystem.exists(path)) for (line in sys.io.File.getContent(path).split("\n")) if (line!="") {
    var request:Dynamic=Json.parse(line);if(Reflect.field(request,"method")=="thread/items/list") count++;
   }
   return count;
  }
  var first=action("read");
  require(first.items!=null && first.items.length==8 && first.itemsNext!=null,"Attached history page is incomplete");
  var initial=requests();require(initial==1,"Attach eagerly fetched native history: "+initial);
  var cursor:String=cast first.itemsNext, epoch=first.historyEpoch, second=action("read",cursor);
  require(second.items!=null && second.items.length==8 && second.itemsNext!=null && second.historyEpoch==epoch,
   "Older page lost its native continuation or epoch");
  require(requests()==initial+1,"Explicit older read did not fetch exactly one native page");
  var repeated=action("read",cursor);
  require(Json.stringify(second.items)==Json.stringify(repeated.items) && requests()==initial+1,"Repeated native cursor was not idempotent");
  var older:Array<AgentActivityItem>=cast second.items;
  var message:Null<AgentActivityItem>=null;
  for (item in older) if (item.id=="history-8") message=item;
  require(message!=null && message.truncated && message.contentToken!=null,"Older message lost its full-source handle");
  var retainedMessage:AgentActivityItem=cast message;
  var full:Null<AgentContentChunk>=null,contentDone=false;
  RpcCalls.call(client, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"w",instance:"owner",session:"a",turn:"history",item:"history-8",token:retainedMessage.contentToken,offset:0},5000,
   function(chunk) {full=chunk;contentDone=true;},function(e) throw RpcFailures.message(e));
  wait(function() return contentDone);
  var fullReply:AgentContentChunk=cast full;
  var fullBytes:haxe.io.Bytes=cast fullReply.bytes;
  require(fullBytes.toString()==longMessage,"Older native page full source was clipped or changed");
  var largeItem:Null<AgentActivityItem>=null;
  for(item in older) if(item.id=="history-9") largeItem=item;
  require(largeItem!=null && largeItem.contentToken!=null,"Large native JSON envelope lost its retained source");
  var retainedLarge:AgentActivityItem=cast largeItem;
  var assembled=new haxe.io.BytesBuffer(),position=0,total=-1;
  while(total<0 || position<total) {
   full=null;contentDone=false;
   RpcCalls.call(client, WorkspaceAgentProtocol.MESSAGE_CONTENT,{workspace:"w",instance:"owner",session:"a",turn:"history",item:"history-9",token:retainedLarge.contentToken,offset:position},5000,
    function(chunk) {full=chunk;contentDone=true;},function(e) throw RpcFailures.message(e));
   wait(function() return contentDone);
   var chunk:AgentContentChunk=cast full;
   require(chunk.partial && chunk.offset==position && chunk.bytes.length<=24576 && chunk.bytes.length>0,"Large native source chunk lost its explicit display bound");
   if(total<0) total=chunk.total;require(total==chunk.total,"Large native source changed during transfer");
   assembled.addBytes(chunk.bytes,0,chunk.bytes.length);position+=chunk.bytes.length;
  }
  var expected=haxe.io.Bytes.ofString(largeMessage).sub(0,workspace.provider.AgentContentCache.MAX_MESSAGE);
  require(total==workspace.provider.AgentContentCache.MAX_MESSAGE && assembled.getBytes().compare(expected)==0,
   "Large native response was disconnected or changed instead of bounded after JSON framing");
  var next=second.itemsNext,seen:Map<String,Bool>=[];
  while(next!=null) {
   var requested:String=cast next;require(!seen.exists(requested),"Native history cursor cycled");seen.set(requested,true);
   next=action("read",requested).itemsNext;
  }
  require(requests()==12,"Native history did not advance one page at a time");
  var refetched=action("read",cursor),refetchedItems:Array<AgentActivityItem>=cast refetched.items;
  require(requests()==13 && refetchedItems[0].id==older[0].id,"Evicted page could not be re-fetched from native history");
  require(action("read").itemsNext==first.itemsNext,"Older paging changed the newest history boundary");
  service.dispose();client.close();server.close();processes.shutdown();
  Sys.println("PASS: native Codex lazy attachment, demand paging, cursor idempotency, large native frames and stable epoch");
 }
}
