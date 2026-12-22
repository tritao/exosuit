package app;

import testing.TestEndpoint;
import std.rpc.MemoryTransport;
import std.rpc.RpcConnection;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.RenderNode;
import workspace.client.RpcWorkspaceWorkbenchClient;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.ClockTimeSource;

class WorkbenchFeedbackTest {
 static function require(ok:Bool,why:String):Void {if(!ok) throw why;}
 public static function run():Void {
  var now=1000.0, supported:Null<Bool>=null, requests=0;
  var nativeSupported=false,inspections=0,nativeTitle="Native Claude title";
  var deferCatalog=false;
  var pendingCatalog:Null<std.rpc.RpcContext<AgentCatalog>>=null;
  var clock=function() return now;
  var pair=MemoryTransport.pair();
  var connection=new RpcConnection(pair.client,new ClockTimeSource(clock)), server=new RpcConnection(pair.server,new ClockTimeSource(clock));
  var agent:AgentRecord={id:"agent",name:"Claude",group:"work",cwd:"/workspace",thread:"native-thread",
   state:"disconnected",turn:null,workspaceRoot:"/workspace",provider:"claude"};
  server.register(WorkspaceAgentProtocol.LIST,function(q,ctx) {
   if(deferCatalog) pendingCatalog=ctx;
   else ctx.respond({instance:"owner",root:"/workspace",records:[agent],status:"",canMove:supported,canRename:supported,nativeRenameProviders:nativeSupported ? ["claude"] : []});
  });
  server.register(WorkspaceTerminalProtocol.LIST,function(q,ctx)
   ctx.respond({instance:"owner",workspaceRoot:"/workspace",next:null,terminals:[],groups:[
    {id:"work",name:"Work",parent:null,cwd:null,revision:1},{id:"other",name:"Other",parent:null,cwd:null,revision:1}]}));
  server.register(WorkspaceAgentProtocol.ACTION,function(q,ctx) {
   require(["move","rename","inspect-name","rename-native"].indexOf(q.action)>=0,"metadata edit sent a native-session command");
   if(q.action=="inspect-name") {
    inspections++;agent.nameMetadata={source:"workbench",nativeName:nativeTitle};
   } else {
    requests++;
    if(q.action=="move") agent.group=q.text;
    else {
     if(q.action=="rename-native") {
      require(q.expectedNativeName==nativeTitle,"native rename omitted editor's inspected baseline");
      nativeTitle=q.text;agent.nameMetadata={source:"native",nativeName:nativeTitle};
     }
     agent.name=q.text;
    }
   }
   ctx.respond({record:agent,activity:"",requests:[],error:null});
  });
  var endpoint=new TestEndpoint(connection);endpoint.root="/workspace";endpoint.generation="owner";endpoint.events=false;
  var client=new RpcWorkspaceWorkbenchClient(endpoint,clock);
  function pump():Void {client.poll();server.poll();connection.poll();}
  pump();client.refreshTerminals(true);client.refreshAgents();pump();
  var menuItems:Array<haxeon.ui.widgets.overlays.Menu.MenuItem>=[];
  var panel=new ui.WorkbenchPanel(function() return client,function(_,_) return true,function(_,_) {},function(_,_,_) {},function(_,_) return [],
   function() {},function(_) {},function(items,_,_) menuItems=items,function(_,_,_) {},function(_,_) {},function(_,_) {},function() return true);
  panel.actions=new FakeWorkbenchActions({machine:{id:"m",name:"m",workspaces:[{id:"",name:"work",folders:[],scratch:null,revision:1}]},
   error:null,openWorkspace:"",revision:1,manages:true},client);
  var center=new feedback.NotificationCenter();
  panel.onError=function(message) center.publish(message,feedback.NotificationKind.Error,"workbench");
  var fonts=haxeon.ui.FontCollection.create();fonts.add(testing.TestFonts.sans());
  var context=new UiContext(null,fonts),frame=new haxeon.ui.LayoutFrame(300,240);
  var root:RenderNode=null;
  function submit():Void {for(_ in 0...3) {panel.prepareBuild();root=context.submit(panel,frame);}}
  function row(label:String):haxeon.ui.Rect {
   var result:RenderNode=null;
   root.walk(function(node) {if(node.semantics!=null && node.semantics.label==label) result=node;});
   require(result!=null,"missing workbench row "+label);return result.globalBounds();
  }
  function drop():Void {
   var from=row("a:|agent"),target=row("g:|other");
   context.pointerDown(120,from.y+15,0);context.pointerMove(120,target.y+15);submit();
   context.pointerUp(120,target.y+15,0);pump();submit();
  }
  submit();
  client.agentAction("agent","rename","Renamed","Claude");pump();submit();
  require(requests==0 && center.entries.length==1 && center.entries[0].message.indexOf("rename agent sessions")>=0,
   "legacy service received rename or did not explain upgrade");
  center.clear();
  client.agentAction("agent","rename-native","Not supported","Claude",null,null,null,"Native old");pump();submit();
  require(requests==0 && center.entries.length==1 && center.entries[0].message.indexOf("Native session renaming is unavailable")>=0,
   "legacy service received a native rename or silently used local rename");
  center.clear();
  var initialY=row("g:|work").y;drop();
  require(requests==0 && center.entries.length==1,"legacy daemon received unsupported move or missing notification");
  require(center.entries[0].message.indexOf("cannot move agent sessions")>=0,"legacy move showed native resume error");
  require(row("g:|work").y==initialY,"error displaced workbench tree: "+initialY+" -> "+row("g:|work").y);
  center.dismissToast();submit();require(center.entries.length==1 && center.current()==null,"sticky error republished after dismissal");
  supported=true;now+=2000;client.refreshAgents();pump();submit();drop();
  require(requests==1 && agent.group=="other","updated service could not move disconnected Claude session");
  var agentBounds=row("a:|agent");
  context.pointerDown(120,agentBounds.y+15,1);context.pointerUp(120,agentBounds.y+15,1);submit();
  var rename:Null<haxeon.ui.widgets.overlays.Menu.MenuItem>=null;
  for(item in menuItems) if(item.key=="rename-agent") rename=item;
  require(rename!=null && rename.enabled,"rename context action missing");
  if(rename!=null && rename.onSelect!=null) rename.onSelect.call();submit();
  context.text(haxeon.ui.core.UiEvent.UiEventKind.TextInput,"Design session");submit();
  var staleAgent:AgentRecord=cast Reflect.copy(agent);
  deferCatalog=true;now+=2000;client.refreshAgents();server.poll();
  require(pendingCatalog!=null,"missing in-flight catalog coverage");
  context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown,haxeon.ui.core.UiKey.Enter);pump();submit();
  require(requests==2 && agent.name=="Design session","inline rename did not commit");
  var stale=pendingCatalog;
  stale.respond({instance:"owner",root:"/workspace",records:[staleAgent],status:"",canMove:true,canRename:true});
  deferCatalog=false;connection.poll();submit();
  var current=client.agents();
  require(current!=null && current.records[0].name=="Design session","accepted rename was missing or overwritten by stale catalog");
  context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown,haxeon.ui.core.UiKey.F2);submit();
  var hasEditor=false;
  root.walk(function(node) {if(node.semantics!=null && node.semantics.label=="Workbench label") hasEditor=true;});
  require(hasEditor,"F2 did not start agent rename");
  context.text(haxeon.ui.core.UiEvent.UiEventKind.TextInput,"   ");submit();
  context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown,haxeon.ui.core.UiKey.Enter);pump();submit();
  require(requests==2 && agent.name=="Design session","blank inline rename reached service");
  context.text(haxeon.ui.core.UiEvent.UiEventKind.TextInput,"Cancelled edit");submit();
  context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown,haxeon.ui.core.UiKey.Escape);pump();submit();
  require(requests==2 && agent.name=="Design session","Escape saved cancelled rename");
  context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown,haxeon.ui.core.UiKey.F2);submit();
  context.text(haxeon.ui.core.UiEvent.UiEventKind.TextInput,"Unsaved blur");submit();
  var group=row("g:|work");context.pointerDown(120,group.y+15,0);context.pointerUp(120,group.y+15,0);submit();
  var editorAfterBlur=false;
  root.walk(function(node) {if(node.semantics!=null && node.semantics.label=="Workbench label") editorAfterBlur=true;});
  require(!editorAfterBlur && requests==2 && agent.name=="Design session","leaving rename editor saved or stranded the draft: editor="+editorAfterBlur+", requests="+requests+", name="+agent.name+", selected="+panel.treeController.selectedKey);
  var unusedPanel:ui.CodexSessionPanel=null;
  var pane=new ui.UiEditorPane("first"),second=new ui.UiEditorPane("second");
  var firstTab=new ui.UiAgentTab("view1","agent","/workspace","Old",unusedPanel);
  var secondTab=new ui.UiAgentTab("view2","agent","/workspace","Old",unusedPanel);
  var foreignTab=new ui.UiAgentTab("foreign","agent","/another-workspace","Foreign",unusedPanel);
  pane.items.push(ui.UiEditorTab.Agent(firstTab));second.items.push(ui.UiEditorTab.Agent(secondTab));
  second.items.push(ui.UiEditorTab.Agent(foreignTab));
  require(current!=null && ui.UiEditorTabs.syncAgentNames([pane,second],current),"tab titles did not synchronize");
  require(firstTab.title=="Design session" && secondTab.title=="Design session" && foreignTab.title=="Foreign",
   "rename missed a view or changed another workspace's tab");
  panel.treeController.select("a:|agent");
  var sidebar=new haxeon.ui.sidebar.SidebarModel();
  sidebar.register("workbench",function() return panel,new haxeon.ui.sidebar.SidebarModel.SidebarModeOptions("Workbench"));
  for (width in [160.0,190.0,220.0,320.0,180.0,300.0]) {
   var host=new haxeon.ui.sidebar.SidebarHost(sidebar,function(_) {},null,true,
    function(_) return panel.headerActions(width));
   for (_ in 0...3) root=context.submit(host,new haxeon.ui.LayoutFrame(width,240));
   var more:RenderNode=null,actions=0;
   root.walk(function(node) {
    if (node.styleId==null || !StringTools.startsWith(node.styleId,"workbench-") || node.semantics==null
     || node.semantics.role!=haxeon.ui.semantics.Semantics.AccessibilityRole.Button) return;
    var box=node.globalBounds();
    require(box.x>=0 && box.x+box.width<=width+0.1,"header action escaped narrow sidebar");
    if(node.styleId=="workbench-actions") more=node;
    actions++;
   });
   require(more!=null && actions==(width>=260 ? 5 : width>=210 ? 4 : width>=195 ? 3 : width>=170 ? 2 : 1),"header actions did not adapt to width");
   var box=more.globalBounds();context.pointerDown(box.x+12,box.y+12,0);context.pointerUp(box.x+12,box.y+12,0);
   function hasAction(label:String):Bool {for(item in menuItems) if(item.label==label) return true;return false;}
   require(hasAction("New Terminal") && hasAction("New Agent Session"),"overflow lost terminal or session creation");
   if(width<260) require(hasAction("Remove from Workbench"),"overflow lost selected-session removal");
   if(width<195) require(hasAction("Show Archived"),"overflow lost show archived toggle");
  }
  nativeSupported=true;now+=2000;client.refreshAgents();pump();submit();
  var nativeBounds=row("a:|agent");
  context.pointerDown(120,nativeBounds.y+15,1);context.pointerUp(120,nativeBounds.y+15,1);submit();
  var nativeRename:Null<haxeon.ui.widgets.overlays.Menu.MenuItem>=null,localRename:Null<haxeon.ui.widgets.overlays.Menu.MenuItem>=null;
  for(item in menuItems) {
   if(item.key=="rename-agent") nativeRename=item;
   if(item.key=="rename-agent-label") localRename=item;
  }
  require(nativeRename!=null && nativeRename.label=="Rename session…" && localRename!=null && localRename.label=="Rename in Workbench…",
   "menu did not distinguish native rename from local label");
  if(nativeRename!=null && nativeRename.onSelect!=null) nativeRename.onSelect.call();pump();submit();
  var nativeEditor=false;
  root.walk(function(node) {if(node.semantics!=null && node.semantics.label=="Session name") nativeEditor=true;});
  require(inspections==1 && nativeEditor,"native rename opened without inspecting the current native title");
  context.text(haxeon.ui.core.UiEvent.UiEventKind.TextInput,"Native rename from UI");submit();
  context.key(haxeon.ui.core.UiEvent.UiEventKind.KeyDown,haxeon.ui.core.UiKey.Enter);pump();submit();
  require(nativeTitle=="Native rename from UI" && agent.name==nativeTitle && requests==3,"native editor did not rename both stores");
  var renamed=client.agents();require(renamed!=null && ui.UiEditorTabs.syncAgentNames([pane,second],renamed),"native name did not update open tabs");
  require(firstTab.title==nativeTitle && secondTab.title==nativeTitle && foreignTab.title=="Foreign","native rename missed a pane or crossed workspace scope");
  context.dispose();fonts.dispose();client.dispose();connection.close();server.close();
  trace("PASS: old-service feature negotiation, notification routing without tree displacement, dismissal updated-service moves, rename menu, F2, Enter and Escape");
 }
}

