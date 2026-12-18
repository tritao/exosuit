package app;

import exohost.MachineCatalog.MachineWorkspace;
import workspace.client.WorkspaceWorkbenchClient;

/**
	The Workbench's row actions without an app: a fixed machine view whose open workspace's rows are `client`'s lists,
	and the workspaces opened or gone to, in order. Only the open workspace has a link.
**/
class FakeWorkbenchActions extends ui.WorkbenchActions {
 final machineView:ui.WorkbenchMachineView;
 final client:WorkspaceWorkbenchClient;
 public final opened:Array<String>=[];
 public final reordered:Array<Array<String>>=[];
 public final archivedOps:Array<String>=[];
 public final childChats:Array<String>=[];
 public var onOpen:Null<MachineWorkspace->Void>;
 public function new(machineView:ui.WorkbenchMachineView,client:WorkspaceWorkbenchClient) {super(null);this.machineView=machineView;this.client=client;}
 override public function view():ui.WorkbenchMachineView {
  var open=machineView.openWorkspace;
  if(open!=null) {
   var agents=client.agentService().agents();
   machineView.rows=[open=>{terminals:client.terminalCatalog(),agents:agents,snapshot:null,
    revision:client.terminalCatalogRevision()*7919+client.agentService().agentRevision()}];
  }
  return machineView;
 }
 override public function busy():Bool return false;
 override public function manages():Bool return true;
 override public function workspaceById(id:Null<String>):Null<MachineWorkspace> {
  var state=machineView.machine;
  if(state!=null) for(entry in state.workspaces) if(entry.id==id) return entry;
  return null;
 }
 override public function linked(id:String):Null<WorkspaceWorkbenchClient> return id==machineView.openWorkspace ? client : null;
 override public function createChildChat(provider:String, group:String, parentRef:String, ?directory:String):Void {
  childChats.push(provider + "|" + group + "|" + parentRef);
 }
 override public function open(entry:MachineWorkspace):Void {opened.push(entry.id);if(onOpen!=null) onOpen(entry);}
 override public function goTo(entry:MachineWorkspace,action:Void->Void,agents:Bool=false):Void {
  opened.push(entry.id);
  if (entry.id == machineView.openWorkspace) action();
 }
 override public function inWorkspace(entry:MachineWorkspace,action:WorkspaceWorkbenchClient->Void,agents:Bool=false):Void {
  if(entry.id==machineView.openWorkspace) action(client);
 }
 override public function create():Void {}
 override public function archiveWorkspace(entry:MachineWorkspace, archived:Bool):Void {
  archivedOps.push(entry.id + ":" + archived);
  var state = machineView.machine;
  if (state == null) return;
  for (w in state.workspaces) if (w.id == entry.id) { w.archived = archived ? true : null; w.revision++; break; }
  if (archived && machineView.openWorkspace == entry.id) {
   var next:Null<String> = null;
   for (w in state.workspaces) if (w.id != entry.id && w.archived != true) { next = w.id; break; }
   machineView.openWorkspace = next;
  }
  machineView.revision++;
 }
 override public function reorderWorkspaces(ids:Array<String>):Void {
  reordered.push(ids.copy());
  var state = machineView.machine;
  if (state == null) return;
  var byId:Map<String, MachineWorkspace> = [for (w in state.workspaces) w.id => w];
  var next:Array<MachineWorkspace> = [];
  var seen:Map<String, Bool> = [];
  for (id in ids) {
   var w = byId.get(id);
   if (w != null && !seen.exists(id)) { seen.set(id, true); next.push(w); }
  }
  for (w in state.workspaces) if (!seen.exists(w.id)) next.push(w);
  state.workspaces = next;
  machineView.revision++;
 }
}
