package workspace.client;

import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcError;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.transport.RpcCalls;
import workspace.transport.RpcFailures;

/** Shared explicit restart: inspect an existing resource, then start a replacement process. */
class WorkspaceTerminalRestart {
 public static function request(connection:RpcConnection, instance:String, id:String, theme:Null<TerminalTheme>,
   current:Void->Bool, done:TerminalInfo->Void, failed:RpcError->Void, ?timeoutMs:Int):Void {
  var openTimeout = timeoutMs != null ? timeoutMs : 3000;
  var restartTimeout = timeoutMs != null ? timeoutMs : 5000;
  // OPEN with create=false restores metadata/history only. It also lets older services
  // advertise restart support without requiring a new catalog capability.
  RpcCalls.call(connection, WorkspaceTerminalProtocol.OPEN, {
   workspace:"workspace",instance:instance,id:id,create:false,columns:80,rows:24
  },openTimeout,function(info) {
   if (!current()) {failed(Remote("disconnected", "Workspace connection or permissions changed", false));return;}
   if (info.id != id) {failed(Remote("invalid_response", "Invalid terminal identity", false));return;}
   if (info.state == "running" || info.state == "starting") {
    failed(Remote("terminal_running", "This terminal is already running", false));return;
   }
   if (info.restartable != true) {
    failed(Remote("unsupported", "This workspace service cannot restart this terminal", false));return;
   }
   RpcCalls.call(connection, WorkspaceTerminalProtocol.RESTART,{workspace:"workspace",instance:instance,id:id,theme:theme},restartTimeout,done,failed);
  },failed);
 }
 public static function message(error:RpcError):String {
  if (error.mayHaveRun() || error.code() == "timeout") return "The restart could not be confirmed. Refresh before trying again; saved history is retained.";
  return switch(error.code()) {
   case "unsupported", "unknown_method": "This workspace service cannot restart this terminal.";
   case "unauthorized": "Restarting this terminal requires terminal read and control permissions.";
   case "terminal_running": "This terminal is already running.";
   case "disconnected": "The workspace connection changed. Reconnect before restarting this terminal.";
   default: RpcFailures.message(error);
  };
 }
}
