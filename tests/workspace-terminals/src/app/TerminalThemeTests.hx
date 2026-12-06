package app;

import testing.TestEndpoint;
import haxe.io.Bytes;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import workspace.client.RpcTerminalBackend;
import workspace.runtime.WorkspaceTerminalManager;
import workspace.service.WorkspaceTerminalProtocol;
import terminalsession.TerminalSession;
import terminalkit.Emulator;
import workspace.transport.RpcCalls;
import workspace.transport.ClockTimeSource;

class TerminalThemeTests {
  static function require(value:Bool,message:String):Void { if (!value) throw message; }
  static function text(e:Emulator):String {
    e.snapshot();
    return StringTools.replace([for (row in 0...e.rows()) e.rowText(row)].join("")," ","");
  }
  public static function run(root:String):Void {
    // The fixture shells query the controlling terminal through termios and /dev/tty, which Windows lacks.
    if (Sys.systemName()=="Windows") { Sys.println("SKIP: terminal theme queries need POSIX termios and /dev/tty"); return; }
    var script=root+"/query-terminal-colors.py";
    sys.io.File.saveContent(script,
      "import os,sys,termios,tty,select,time\n"
      +"fd=os.open('/dev/tty',os.O_RDWR); old=termios.tcgetattr(fd); result=b''\n"
      +"try:\n"
      +" tty.setraw(fd); os.write(fd,b'\\x1b]10;?\\x1b\\\\\\x1b]11;?\\x1b\\\\'); end=time.monotonic()+3\n"
      +" while result.count(b'\\x1b\\\\')<2 and time.monotonic()<end:\n"
      +"  if select.select([fd],[],[],.1)[0]: result+=os.read(fd,4096)\n"
      +"finally: termios.tcsetattr(fd,termios.TCSANOW,old); os.close(fd)\n"
      +"print(sys.argv[1]+result.hex(),flush=True)\n");
    var subscriber=root+"/watch-terminal-colors.py";
    sys.io.File.saveContent(subscriber,
      "import os,termios,tty,select,time\n"
      +"fd=os.open('/dev/tty',os.O_RDWR); old=termios.tcgetattr(fd); result=b''\n"
      +"try:\n"
      +" tty.setraw(fd); os.write(fd,b'\\x1b[?2031h'); print('THEME_READY',flush=True); end=time.monotonic()+5\n"
      +" while b'\\x1b[?997;1n' not in result and time.monotonic()<end:\n"
      +"  if select.select([fd],[],[],.1)[0]: result+=os.read(fd,4096)\n"
      +" assert b'\\x1b[?997;1n' in result, result\n"
      +" result=b''; os.write(fd,b'\\x1b]11;?\\x07')\n"
      +" while not result.endswith(b'\\x07') and time.monotonic()<end:\n"
      +"  if select.select([fd],[],[],.1)[0]: result+=os.read(fd,4096)\n"
      +"finally: os.write(fd,b'\\x1b[?2031l'); termios.tcsetattr(fd,termios.TCSANOW,old); os.close(fd)\n"
      +"print('NOTIFIED:'+result.hex(),flush=True)\n");
    var clock=function() return Sys.time()*1000;
    var pair=MemoryTransport.pair(), client=new RpcConnection(pair.client,new ClockTimeSource(clock)), server=new RpcConnection(pair.server,new ClockTimeSource(clock));
    var manager=TestTerminals.manager("workspace","theme-test",root);
    manager.bind(server,[WorkspaceTerminalProtocol.READ,WorkspaceTerminalProtocol.CONTROL]);
    var endpoint=new TestEndpoint(client);
    endpoint.root=root;endpoint.generation="theme-test";endpoint.epoch="theme-test";
    var backend=new RpcTerminalBackend(function() return endpoint,"theme-shell",root,true);
    backend.setDefaultColors(0x202a36,0xffffff);
    var session=new TerminalSession(backend,Emulator.open(80,24,1000,"xterm-256color",false),false);
    var step=function() { client.poll();server.poll();manager.poll();client.poll();session.pollEvents(); };
    var until=function(check:Void->Bool,message:String) {
      var deadline=Sys.time()+8;
      while (!check()) { require(Sys.time()<deadline,message+"\n"+text(session.emulator));step();Sys.sleep(0.005); }
    };
    until(function() return backend.isSynchronized(),"Theme shell failed to attach");
    session.write(Bytes.ofString("python3 '"+script+"' LIGHT:\n"));
    var light="LIGHT:1b5d31303b7267623a323032302f326132612f333633361b5c1b5d31313b7267623a666666662f666666662f666666661b5c";
    until(function() return text(session.emulator).indexOf(light)>=0,"Initial light theme was not reported by the service");
    // No geometry changes: theme-only updates must reach the service before
    // input starts another application that probes its background.
    session.write(Bytes.ofString("python3 '"+subscriber+"'\n"));
    until(function() return text(session.emulator).indexOf("THEME_READY")>=0,"Theme subscriber did not start");
    backend.setDefaultColors(0xdce3ec,0x171c23);
    until(function() return text(session.emulator).indexOf("NOTIFIED:1b5d31313b7267623a313731372f316331632f3233323307")>=0,
      "Idle TUI did not receive a live notification followed by the updated OSC palette");
    session.write(Bytes.ofString("python3 '"+script+"' DARK:\n"));
    var dark="DARK:1b5d31303b7267623a646364632f653365332f656365631b5c1b5d31313b7267623a313731372f316331632f323332331b5c";
    until(function() return text(session.emulator).indexOf(dark)>=0,"Theme change at unchanged geometry was not reported");
    session.write(Bytes.ofString("exit\n"));
    until(function() return session.status=="exited","Theme test shell did not exit");
    backend.setDefaultColors(0x202a36,0xffffff);
    backend.activateControl();
    until(function() return backend.canControl() && session.status=="running","Themed replacement shell did not start");
    session.write(Bytes.ofString("python3 '"+script+"' RESTART:\n"));
    var restarted=StringTools.replace(light,"LIGHT:","RESTART:");
    until(function() return text(session.emulator).indexOf(restarted)>=0,"Replacement shell did not receive the controlling theme");
    // A second reader cannot overwrite the controlling terminal's theme.
    var other=MemoryTransport.pair(), reader=new RpcConnection(other.client,new ClockTimeSource(clock)), readServer=new RpcConnection(other.server,new ClockTimeSource(clock));
    manager.bind(readServer,[WorkspaceTerminalProtocol.READ,WorkspaceTerminalProtocol.CONTROL]);
    var denied="";
    RpcCalls.call(reader, WorkspaceTerminalProtocol.RESIZE,{workspace:"workspace",instance:"theme-test",id:"theme-shell",columns:80,rows:24,
      theme:{foreground:0,background:0xffffff}},1000,function(_) { throw "Viewer changed terminal theme"; },function(e) denied=e.code());
    reader.poll();readServer.poll();reader.poll();require(denied=="terminal_controlled","Theme update ignored controller ownership");
    var invalid="";
    RpcCalls.call(client, WorkspaceTerminalProtocol.RESIZE,{workspace:"workspace",instance:"theme-test",id:"theme-shell",columns:80,rows:24,
      theme:{foreground:-1,background:0xffffff}},1000,function(_) { throw "Invalid RGB accepted"; },function(e) invalid=e.code());
    step();step();require(invalid=="invalid_request","Invalid theme was not rejected");
    session.close();client.close();server.close();reader.close();readServer.close();manager.dispose();
    Sys.println("PASS: actual PTY reports light/dark defaults over RPC; theme-only updates precede input; viewer and RGB bounds enforced");
  }
}
