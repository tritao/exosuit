package app;

import haxe.Int64;
import haxeon.ui.LayoutAxis;
import haxeon.ui.LayoutStyle;
import haxeon.ui.core.UiContext;
import haxeon.ui.core.RenderNode;
import haxeon.ui.core.UiEvent.UiEventKind;
import haxeon.ui.core.UiKey;
import haxeon.ui.widgets.collections.TreeView;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.service.WorkspaceAgentProtocol;
import workspace.provider.AgentMetadata;
import ui.WorkbenchDropRules;
import ui.WorkbenchTreeModel;

class WorkbenchDragTestMain {
 static function require(ok:Bool, message:String):Void {if (!ok) throw message;}
 static function main():Void {
  AgentNameSyncTest.run();
  AgentMoveTest.run();
  SubgroupDropTest.run();
  TerminalRootTest.run();
  TerminalOrderTest.run();
  OrderPlanTest.run();
  ReorderTest.run();
  ArchiveUiTest.run();
  WorkspaceReorderArchiveTest.run();
  WorkbenchFeedbackTest.run();
  var catalog:TerminalCatalog = {instance:"owner",workspaceRoot:"/workspace",next:null,
   groups:[{id:"one",name:"One",parent:null,cwd:null,revision:1},
    {id:"two",name:"Two",parent:null,cwd:null,revision:1},
    {id:"child",name:"Child",parent:"one",cwd:null,revision:1}],
   terminals:[{id:"term",name:"Terminal",group:"one",cwd:"/original",instance:"owner",state:"running",exitCode:0,
    available:true,revision:Int64.ofInt(1)}]};
  var record:AgentRecord = {id:"agent",name:"Agent",group:"one",cwd:"/original",thread:"thread",state:"disconnected",
   turn:null,workspaceRoot:"/workspace"};
  var agents:AgentCatalog = {instance:"owner",root:"/workspace",records:[record],status:""};
  function canDrop(a:String,b:String):Bool return WorkbenchDropRules.canDrop(a,b,catalog,agents,null);
  require(canDrop("t:|term","g:|two") && canDrop("a:|agent","g:|two") && canDrop("g:|one","g:|two"),"valid moves rejected");
  require(!canDrop("g:|one","g:|child") && !canDrop("g:|one","g:|one"),"group cycle accepted");
  require(!canDrop("t:|term","g:|one") && !canDrop("a:|agent","g:|missing") && !canDrop("g:|one","t:|term"),"invalid destination accepted");
  agents.instance="other"; require(!canDrop("a:|agent","g:|two"),"a session list from another service accepted"); agents.instance="owner";
  require(!canDrop("t:|term","g:elsewhere|two") && !canDrop("g:elsewhere|one","g:|two"),"a drop across workspaces accepted");
  function canDropRoot(a:String,b:String):Bool { return WorkbenchDropRules.canDrop(a,b,catalog,agents,"w:open"); }
  require(canDropRoot("t:|term","w:open") && canDropRoot("a:|agent","w:open") && canDropRoot("g:|child","w:open"),"workspace root drops rejected");
  require(!canDropRoot("g:|one","w:open") && !canDrop("t:|term","w:open") && !canDropRoot("t:|term","w:other"),"root drop accepted for a top-level group, without a root row or onto another workspace");
  // Nested child rows stay under their live parent rather than dropping directly into another group, and reorder among their own siblings.
  var childTerm:TerminalRecord = {id:"child-t1",name:"Child T1",group:"one",cwd:"/original",instance:"owner",state:"running",exitCode:0,
   available:true,revision:Int64.ofInt(1),order:1024,parentRef:"a:agent"};
  var childTerm2:TerminalRecord = {id:"child-t2",name:"Child T2",group:"one",cwd:"/original",instance:"owner",state:"running",exitCode:0,
   available:true,revision:Int64.ofInt(1),order:2048,parentRef:"a:agent"};
  var nestedCat:TerminalCatalog = {instance:"owner",workspaceRoot:"/workspace",next:null,groups:catalog.groups,
   terminals:[catalog.terminals[0], childTerm, childTerm2]};
  require(!WorkbenchDropRules.canDrop("t:|child-t1","g:|two",nestedCat,agents,null), "nested child with live parent allowed cross-group drop");
  var nestedRows = ui.WorkbenchRows.build("", {terminals:nestedCat, agents:agents, snapshot:null, revision:1}, null);
  require(nestedRows != null && nestedRows.siblingsOf("t:|child-t1").join(",") == "t:|child-t1,t:|child-t2", "siblingsOf did not scope to parent session");
  var siblingPlan = ui.WorkbenchOrder.plan(nestedRows, nestedCat, agents, ["t:|child-t2"], "t:|child-t1", false, function(_) return true);
  require(siblingPlan != null && siblingPlan.steps.length == 1 && siblingPlan.steps[0].key == "t:|child-t2", "reordering nested children under same parent failed");
  var crossParentPlan = ui.WorkbenchOrder.plan(nestedRows, nestedCat, agents, ["t:|term"], "t:|child-t1", false, function(_) return true);
  require(crossParentPlan == null, "group-level row was allowed to reorder into a session's child list");
  var saves=0;
  require(AgentMetadata.move(record,"one","two",catalog.groups,function() saves++) == null && saves==1,"agent move not persisted");
  require(record.cwd=="/original" && record.thread=="thread", "move changed native session identity");
  require(AgentMetadata.move(record,"one","one",catalog.groups,function() saves++)=="conflict","stale move accepted");
  require(AgentMetadata.move(record,"two","missing",catalog.groups,function() saves++)=="unknown_group","missing group accepted");
  require(AgentMetadata.move(record,"two","",catalog.groups,function() { saves++; }) == null && record.group=="" && saves==2,"move to the workspace root refused");
  require(AgentMetadata.move(record,"","two",catalog.groups,function() { saves++; }) == null && record.group=="two","move out of the workspace root refused");
  var failed=false;
  try AgentMetadata.move(record,"two","one",catalog.groups,function() {throw "storage failure";}) catch (_:Dynamic) failed=true;
  require(failed && record.group=="two", "failed persistence changed live grouping");
  record.group="one";
  var revision=0;
  var model=new WorkbenchTreeModel(); model.update({machine:{id:"m",name:"m",workspaces:[{id:"",name:"work",folders:[],scratch:null,revision:1}]},error:null,openWorkspace:"",revision:1,manages:true},[""=>{terminals:catalog,agents:agents,snapshot:null,revision:++revision}]);
  var fonts=haxeon.ui.FontCollection.create();
  fonts.add(testing.TestFonts.sans());
  var context=new UiContext(null,fonts);
  var style=new LayoutStyle();style.width=LayoutAxis.grow();style.height=LayoutAxis.grow();
  // TreeView takes its settings at construction (haxeon cfb2b3eec): the drop policy the test swaps mid-gesture is read
  // through dropPolicy, so the tree asks the current one when the pointer is released.
  var dropPolicy=canDrop;
  var drops=0,clicks=0;
  var scroll=new haxeon.ui.widgets.scroll.ScrollController();
  var treeController=new haxeon.ui.widgets.collections.TreeView.TreeController();
  var tree=new TreeView(model,style,scroll,onItemClicked:function(_,_) clicks++,
   canDragItem:function(_) return true,canDropItem:function(a,b) return dropPolicy(a,b),
   onItemDrop:function(a,b) {require(a=="t:|term" && b=="g:|two","wrong drop");drops++;},treeController:treeController);
  var frame=new haxeon.ui.LayoutFrame(300,300);
  var root:RenderNode=null;
  function submit():Void {for (_ in 0...2) root=context.submit(tree,frame);}
  // Animations advance by a frame's deltaSeconds (AnimationScheduler.advance is internal to haxeon-ui).
  function advance(seconds:Float):Void {
   frame.deltaSeconds=seconds;root=context.submit(tree,frame);frame.deltaSeconds=0.0;
  }
  function row(key:String):haxeon.ui.Rect {
   var found:RenderNode=null;
   root.walk(function(node) {if(node.semantics!=null && node.semantics.label==key) found=node;});
   require(found!=null,"missing row "+key);return found.globalBounds();
  }
  submit();
  var from=row("t:|term"),to=row("g:|two");
  context.pointerDown(100,from.y+15,0); context.pointerUp(100,from.y+15,0);submit();
  require(clicks==1 && drops==0,"drag support broke normal clicks");
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,to.y+15);submit();
  context.pointerUp(100,to.y+15,0);submit();
  require(drops==1 && clicks==1 && treeController.selectedKey=="t:|term","drag failed, lost selection or activated source");
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,to.y+15);submit();
  context.key(UiEventKind.KeyDown,UiKey.Escape);context.pointerUp(100,to.y+15,0);submit();
  require(drops==1,"Escape failed to cancel drag");
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,to.y+15);submit();
  context.pointerCancel(0,100,to.y+15);context.pointerUp(100,to.y+15,0);submit();
  require(drops==1,"pointer cancel committed a drop");
  context.pointerDown(100,from.y+15,0);context.pointerMove(400,280);context.pointerUp(400,280,0);submit();
  require(drops==1,"drop outside tree committed");
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,to.y+15);submit();
  dropPolicy=function(_,_) return false;
  context.pointerUp(100,to.y+15,0);submit();require(drops==1,"release did not revalidate policy");
  dropPolicy=canDrop;
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,to.y+15);submit();
  var replacement=new TreeView(model,style,scroll,onItemClicked:function(_,_) clicks++,
   canDragItem:function(_) return true,canDropItem:function(a,b) return dropPolicy(a,b),
   onItemDrop:function(a,b) {require(a=="t:|term" && b=="g:|two","wrong drop");drops++;},treeController:treeController);
  tree=replacement;submit();context.pointerUp(100,to.y+15,0);submit();
  require(drops==2,"declarative rebuild lost the drag gesture");
  catalog.groups.push({id:"nested",name:"Nested",parent:"two",cwd:null,revision:1});
  model.update({machine:{id:"m",name:"m",workspaces:[{id:"",name:"work",folders:[],scratch:null,revision:1}]},error:null,openWorkspace:"",revision:1,manages:true},[""=>{terminals:catalog,agents:agents,snapshot:null,revision:++revision}]);treeController.setExpanded("g:|two",false);submit();
  from=row("t:|term");to=row("g:|two");
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,to.y+15);submit();
  advance(0.65);submit();
  require(treeController.isExpanded("g:|two"),"hover did not expand destination");
  context.pointerCancel(0,100,to.y+15);submit();
  for (i in 0...40) catalog.terminals.push({id:"extra-"+i,name:"Extra",group:"one",cwd:"/original",instance:"owner",
   state:"running",exitCode:0,available:true,revision:Int64.ofInt(1)});
  model.update({machine:{id:"m",name:"m",workspaces:[{id:"",name:"work",folders:[],scratch:null,revision:1}]},error:null,openWorkspace:"",revision:1,manages:true},[""=>{terminals:catalog,agents:agents,snapshot:null,revision:++revision}]);submit();from=row("t:|term");
  context.pointerDown(100,from.y+15,0);context.pointerMove(100,295);submit();
  advance(0.25);submit();
  require(@:privateAccess scroll.targetY>0,"edge drag did not scroll tree");
  context.pointerCancel(0,100,295);submit();
  context.dispose();fonts.dispose();
  trace("PASS: workbench drop rules, durable agent grouping, real tree pointer gestures, click preservation, cancellation, release validation, hover expansion and edge scrolling");
 }
}
