package workspace.client;
import workspace.service.WorkspaceTerminalProtocol;
/** UI-facing catalog operations, independent of native transports. */
interface WorkspaceTerminalCatalogClient {
  public function canReadTerminals():Bool;
  public function canControlTerminals():Bool;
  public function canCreateTerminals():Bool;
  public function canCreateGroupedTerminals():Bool;
  public function canEditGroups():Bool;
  /** Whether the service stores the position of sessions and terminals; without it re-ordering would revert. */
  public function canReorder():Bool;
  /** Whether the service supports archiving groups, terminals and agent sessions. */
  public function canArchive():Bool;
  public function canRemoveGroups():Bool;
  public function terminalCatalog():Null<TerminalCatalog>;
  public function terminalCatalogError():Null<String>;
  public function terminalCatalogRevision():Int;
  public function terminalCatalogBusy():Bool;
  public function refreshTerminals(force:Bool):Void;
  /** Renames, moves, reorders and/or archives a terminal; optional fields leave those attributes unchanged. */
  public function renameTerminal(record:TerminalRecord, name:String, group:String, ?order:Int, ?archived:Null<Bool>):Void;
  public function changeGroup(owner:String, group:workspace.service.WorkspaceProtocol.WorkspaceGroup, name:String, parent:Null<String>, cwd:Null<String>, order:Int, create:Bool, ?done:(Null<workspace.service.WorkspaceProtocol.WorkspaceGroup>, Null<String>)->Void, ?archived:Null<Bool>):Void;
  public function removeGroup(owner:String, group:workspace.service.WorkspaceProtocol.WorkspaceGroup):Void;
  public function stopTerminal(record:TerminalRecord):Void;
  public function restartTerminal(record:TerminalRecord):Void;
  public function forgetTerminal(record:TerminalRecord):Void;
  public function closeTerminal(record:TerminalRecord, ?closed:Void->Void):Void;
}
