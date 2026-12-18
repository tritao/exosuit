package app;

import testing.TestEndpoint;
import haxe.Int64;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent.UiEventKind;
import workspace.client.RpcWorkspaceWorkbenchClient;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;

/** An exohost-on Workbench: dragging a terminal and a session out of a sub-group into a top-level group sends the menu's move calls. */
class SubgroupDropTest {
 static function require(ok:Bool,why:String):Void {if(!ok) throw why;}
 public static function run():Void {
  var now=1000.0;
  var clock=function() { return now; };
  var pair=MemoryTransport.pair();
  var connection=new RpcConnection(pair.client,new ClockTimeSource(clock)), server=new RpcConnection(pair.server,new ClockTimeSource(clock));
  var terminal:TerminalRecord={id:"term",name:"Claude Code",group:"sub",cwd:"/workspace",instance:"owner",state:"running",exitCode:0,
   available:true,revision:Int64.ofInt(1),workspaceRoot:"/workspace"};
  var agent:AgentRecord={id:"agent",name:"Codex",group:"sub",cwd:"/workspace",thread:"thread",
   state:"disconnected",turn:null,workspaceRoot:"/workspace",provider:"codex"};
  var renames:Array<String>=[], moves:Array<String>=[];
  var heldRename:Null<haxeon.rpc.RpcContext<TerminalRecord>>=null, holdRename=false;
  server.register(WorkspaceAgentProtocol.LIST,function(q,ctx) {
   ctx.respond({instance:"owner",root:"/workspace",records:[agent],status:"",canMove:true,canRename:true});
  });
  server.register(WorkspaceTerminalProtocol.LIST,function(q,ctx) {
   ctx.respond({instance:"owner",workspaceRoot:"/workspace",next:null,terminals:[terminal],groups:[
    {id:"work",name:"Work",parent:null,cwd:null,revision:1,order:0},{id:"sub",name:"Sub",parent:"work",cwd:null,revision:1,order:0},
    {id:"other",name:"Other",parent:null,cwd:null,revision:1,order:1}]});
  });
  server.register(WorkspaceTerminalProtocol.RENAME,function(q,ctx) {
   require(q.expectedRevision==terminal.revision && q.name==terminal.name,"terminal move changed the name or lost the revision");
   renames.push(q.group);terminal.group=q.group;terminal.revision=Int64.add(terminal.revision,Int64.ofInt(1));
   if(holdRename) heldRename=ctx; else ctx.respond(terminal);
  });
  server.register(WorkspaceAgentProtocol.ACTION,function(q,ctx) {
   if(q.action=="move") {
    require(q.request==agent.group,"session move sent the wrong source group");
    moves.push(q.text);agent.group=q.text;
   }
   ctx.respond({record:agent,activity:"",requests:[],error:null});
  });
  var endpoint=new TestEndpoint(connection);endpoint.root="/workspace";endpoint.generation="owner";endpoint.events=false;
  var client=new RpcWorkspaceWorkbenchClient(endpoint,clock);
  function pump():Void {for(_ in 0...2) {client.poll();server.poll();connection.poll();}}
  pump();client.refreshTerminals(true);client.refreshAgents();pump();
  var menuItems:Array<haxeon.ui.widgets.overlays.Menu.MenuItem>=[];
  var created:Array<String>=[];
  var panel=new ui.WorkbenchPanel(function() return client,function(_,_) { return true; },function(_,group) { created.push(group); },function(_,_,_) {},
   function(_,_) { return []; },function() {},function(_) {},function(items,_,_) {menuItems=items;},function(_,_,_) {},function(_,_) {},
   function(_,group) { created.push(group); },function() { return true; });
  var view:ui.WorkbenchMachineView={machine:{id:"m",name:"cube",workspaces:[{id:"resume",name:"resume-2026",folders:["/workspace"],scratch:null,revision:1},
   {id:"elsewhere",name:"elsewhere",folders:["/elsewhere"],scratch:null,revision:1}]},error:null,openWorkspace:"resume",revision:1,manages:true};
  var actions=new FakeWorkbenchActions(view,client);panel.actions=actions;
  var fonts=haxeon.ui.FontCollection.create();fonts.add(testing.TestFonts.sans());
  var context=new UiContext(null,fonts),frame=new haxeon.ui.LayoutFrame(320,600);
  var root:RenderNode=null;
  function submit():Void {for(_ in 0...3) {panel.prepareBuild();root=context.submit(panel,frame);}}
  function row(label:String):haxeon.ui.Rect {
   var result:RenderNode=null;
   root.walk(function(node) {if(node.semantics!=null && node.semantics.label==label) result=node;});
   require(result!=null,"missing workbench row "+label);return result.globalBounds();
  }
  function drag(from:String,to:String):Void {
   var source=row(from),target=row(to);
   context.pointerDown(120,source.y+source.height/2,0);context.pointerMove(120,target.y+target.height/2);submit();
   context.pointerUp(120,target.y+target.height/2,0);pump();submit();
  }
  submit();panel.treeController.setExpanded("g:resume|sub",true);submit();
  require(panel.model.rootKeyAt(0)=="w:resume","the workspaces are not the tree's roots");
  function rows():ui.WorkbenchRows {var shown=panel.model.rows("resume");if(shown==null) throw "no rows";return shown;}
  require(panel.model.openRow=="w:resume" && rows().live,"groups did not sit under the open workspace");
  for(target in ["g:resume|sub","w:elsewhere","n:new-workspace"]) {
   drag("t:resume|term",target);drag("a:resume|agent",target);
   require(renames.length==0 && moves.length==0,"drop onto "+target+" was accepted");
  }
  holdRename=true;drag("t:resume|term","g:resume|work");
  require(renames.join(",")=="work" && heldRename!=null && client.terminalCatalogBusy(),"terminal did not move to the top-level group");
  drag("a:resume|agent","g:resume|work");
  require(moves.length==0,"session moved while the terminal catalog was busy");
  holdRename=false;var held=heldRename;if(held!=null) held.respond(terminal);
  now+=2000;client.refreshTerminals(true);pump();submit();
  var moved=rows().terminals.get("term");
  require(moved!=null && moved.group=="work" && !client.terminalCatalogBusy(),"moved terminal did not reach its new group");
  panel.treeController.select("a:resume|agent");submit();
  context.key(UiEventKind.KeyDown,haxeon.ui.core.UiKey.F2);submit();
  var renaming=false;
  root.walk(function(node) {var sem=node.semantics;if(sem!=null && sem.label=="Workbench label") renaming=true;});
  require(renaming,"F2 did not start the session rename");
  context.text(UiEventKind.TextInput,"Unsaved");submit();
  // Pressing another row ends the rename unsaved, as a click does, so the drag that follows goes ahead.
  drag("t:resume|term","g:resume|other");
  var editor=false;
  root.walk(function(node) {var sem=node.semantics;if(sem!=null && sem.label=="Workbench label") editor=true;});
  require(!editor && agent.name=="Codex" && renames.join(",")=="work,other","drag past an open rename saved it or did not move: editor="+editor+" name="+agent.name+" renames="+renames.join(","));
  drag("a:resume|agent","g:resume|work");
  require(moves.join(",")=="work" && agent.group=="work","session did not move to the top-level group");
  now+=2000;client.refreshAgents();pump();submit();
  drag("a:resume|agent","g:resume|work");
  require(moves.length==1,"drop onto the session's own group was accepted");
  // The open workspace's row is the workspace root: no group.
  drag("t:resume|term","w:resume");drag("a:resume|agent","w:resume");
  require(renames.join(",")=="work,other," && moves.join(",")=="work,","drop onto the workspace row did not move to the root");
  now+=2000;client.refreshTerminals(true);client.refreshAgents();pump();submit();
  require(panel.model.childKeyAt("w:resume",panel.model.childCount("w:resume")-1)=="a:resume|agent","root items did not follow the groups");
  drag("t:resume|term","w:resume");drag("a:resume|agent","w:resume");
  require(renames.length==3 && moves.length==2,"drop onto the workspace row accepted an item already at the root");
  drag("t:resume|term","g:resume|sub");
  require(renames.join(",")=="work,other,,sub","item did not move from the root into a sub-group");
  now+=2000;client.refreshTerminals(true);client.refreshAgents();pump();submit();
  // New terminal and New agent session create in the selected row's group, else at the workspace root.
  function press(styleKey:String):Void {
   var actions=context.submit(panel.headerActions(300),frame),found:RenderNode=null;
   actions.walk(function(node) { if(node.styleKey==styleKey) found=node; });
   require(found!=null,"missing header action "+styleKey);
   var box=found.globalBounds();
   context.pointerDown(box.x+box.width/2,box.y+box.height/2,0);context.pointerUp(box.x+box.width/2,box.y+box.height/2,0);submit();
  }
  for(key in ["a:resume|agent","t:resume|term","g:resume|work","w:resume"]) {panel.treeController.select(key);press("workbench-new-terminal");press("workbench-new-agent");}
  require(created.join(",")==",,sub,sub,work,work,,","new items did not follow the selection to its group or the root: "+created.join(","));
  context.dispose();fonts.dispose();client.dispose();connection.close();server.close();
  trace("PASS: sub-group terminal and session drops onto a top-level group; the workspace row as root; own group, other rows and a busy catalog refused; a press ends an open rename unsaved; new items go to the selected group or the root");
 }
}

