package app;

import testing.TestEndpoint;
import workspace.runtime.WorkspaceDirectories;
import workspace.storage.WorkspaceSqliteStore;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceProtocol;
import workspace.service.WorkspaceService;
import haxeon.rpc.MemoryTransport;
import haxeon.rpc.RpcConnection;
import haxeon.rpc.RpcError;
import process.ProcessManager;
import platform.Platform;
import workspace.transport.RpcCalls;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcFailures;
import workspace.service.WorkspaceErrorCodes;

class AgentProviderTestMain {
	/** A client's connection to a service that grants agent reading and control. */
	static function agentEndpoint(connection:haxeon.rpc.RpcConnection):TestEndpoint {
		var endpoint = new TestEndpoint(connection);
		endpoint.root = "C:/work"; endpoint.generation = "test-generation"; endpoint.epoch = null; endpoint.groups = false;
		endpoint.grants = [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL];
		return endpoint;
	}
	static function clientActionPriorityTest():Void {
		var clock = function() return Sys.time() * 1000;
		var pair = MemoryTransport.pair();
		var clientConnection = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var serverConnection = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var pendingRead:Null<haxeon.rpc.RpcContext<WorkspaceAgentProtocol.AgentView>> = null;
		serverConnection.register(WorkspaceAgentProtocol.ACTION, function(q, ctx) {
			if (q.action == "read") pendingRead = ctx;
			else ctx.respond({
				record: {id: "a", name: "Codex", group: "work", cwd: "C:/work", thread: "thread-a", state: "idle", turn: null,
					workspaceRoot: "C:/work", sandboxPolicy: null, approvalPolicy: null, permissionProfile: null},
				activity: "mutation", requests: [], error: null, connectionState: "connected", recoveryReason: null
			});
		});
		var client = new workspace.client.RpcWorkspaceWorkbenchClient(agentEndpoint(clientConnection), clock);
		client.poll();
		client.agentAction("a", "read", "", null);
		serverConnection.poll();
		require(pendingRead != null, "Background read was not started");
		client.agentAction("a", "prompt", "hello", null);
		require(client.agentBusy(), "Prompt was blocked by an in-flight background read");
		serverConnection.poll();
		clientConnection.poll();
		var mutationView = client.agentView("a");
		require(!client.agentBusy() && mutationView != null
			&& mutationView.activity == "mutation", "Prompt response did not replace the pending read");
		var stale = pendingRead;
		pendingRead = null;
		stale.respond({
			record: {id: "a", name: "Codex", group: "work", cwd: "C:/work", thread: "thread-a", state: "idle", turn: null,
				workspaceRoot: "C:/work", sandboxPolicy: null, approvalPolicy: null, permissionProfile: null},
			activity: "stale read", requests: [], error: null, connectionState: "connected", recoveryReason: null
		});
		serverConnection.poll();
		clientConnection.poll();
		var afterStale = client.agentView("a");
		require(afterStale != null && afterStale.activity == "mutation", "A stale background read overwrote the user action result");
		client.agentAction("a", "read", "", null);
		serverConnection.poll();
		require(pendingRead != null, "Preempted read still consumed a read slot");
		pendingRead.respond({
			record: {id: "a", name: "Codex", group: "work", cwd: "C:/work", thread: "thread-a", state: "idle", turn: null,
				workspaceRoot: "C:/work", sandboxPolicy: null, approvalPolicy: null, permissionProfile: null},
			activity: "fresh read", requests: [], error: null, connectionState: "connected", recoveryReason: null
		});
		serverConnection.poll();
		clientConnection.poll();
		var freshView = client.agentView("a");
		require(freshView != null && freshView.activity == "fresh read", "Read capacity was not restored after preemption");
		client.dispose();
		clientConnection.close();
		serverConnection.close();
		Sys.println("PASS: user action preempts a pending background read without stale overwrite or leaked read capacity");
	}

	static function clientCreateCompatibilityTest():Void {
		var now:Float = 1000;
		var clock = function() return now;
		var pair = MemoryTransport.pair();
		var connection = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var providers:Null<Array<String>> = null;
		var creates = 0, succeed = false, opened = false;
		server.register(WorkspaceAgentProtocol.LIST, function(q, ctx) {
			ctx.respond({instance:"test-generation",root:"C:/work",records:[],status:"Fixture",providers:providers});
		});
		server.register(WorkspaceAgentProtocol.CREATE, function(q, ctx) {
			creates++;
			if (!succeed) {
				ctx.fail(Remote("fixture_error", "Fixture launch failure", false));
				return;
			}
			ctx.respond({id:q.id,name:q.name,group:q.group,cwd:"C:/work",thread:"claude-session",state:"idle",turn:null,
				workspaceRoot:"C:/work",provider:q.provider});
		});
		var client = new workspace.client.RpcWorkspaceWorkbenchClient(agentEndpoint(connection), clock);
		client.poll();
		function pump():Void {server.poll();connection.poll();client.poll();}
		function refresh():Void {now+=2000;client.refreshAgents();pump();}
		// Creation before the first catalog must wait for provider negotiation.
		var failures:Array<String> = [];
		client.createAgent("work",null,function(_) opened=true,{provider:"claude",model:null,effort:null,permissionProfile:"default"},function(message) failures.push(message));
		require(client.agentCreation() != null && creates==0,"Claude create was sent before provider negotiation");
		pump();now+=200;client.poll();pump();
		var unsupported = client.agentError();
		require(client.agentCreation() == null && creates==0 && unsupported != null && unsupported.indexOf("does not support")>=0,
			"Legacy daemon did not produce an actionable error without a create side effect");
		require(failures.length == 1 && failures[0] == unsupported, "the UI was not told why the unsupported session did not start: " + failures);
		refresh();
		require(client.agentError()==unsupported,"Catalog refresh erased the unsupported-provider error");
		providers=["codex","claude"];
		refresh();
		client.createAgent("work",null,function(_) opened=true,{provider:"claude",model:null,effort:null,permissionProfile:"default"},function(message) failures.push(message));
		pump();
		require(creates==1 && client.agentError()=="Fixture launch failure" && !opened,"Create failure was lost or opened a tab");
		require(failures.length == 2 && failures[1] == "Fixture launch failure", "the UI was not told that the session failed to start: " + failures);
		refresh();
		require(client.agentError()=="Fixture launch failure","Catalog refresh erased the creation error");
		succeed=true;
		client.createAgent("work",null,function(_) opened=true,{provider:"claude",model:null,effort:null,permissionProfile:"default"});
		pump();
		require(creates==2 && opened && client.agentError()==null,"Supported provider did not clear the error and open its session");
		client.dispose();connection.close();server.close();
		Sys.println("PASS: provider negotiation prevents legacy Codex fallback; creation errors survive catalog refresh and clear on retry");
	}

	static function clientCreationRaceTest():Void {
		var now:Float=1000,creates=0,opened=0;
		var clock=function() return now;
		var pair=MemoryTransport.pair(),connection=new RpcConnection(pair.client,new ClockTimeSource(clock)),server=new RpcConnection(pair.server,new ClockTimeSource(clock));
		var pages:Array<haxeon.rpc.RpcContext<AgentCatalog>>=[];
		var saved:Array<AgentRecord>=[];
		var prompt:Null<haxeon.rpc.RpcContext<AgentView>>=null;
		server.register(WorkspaceAgentProtocol.LIST,function(q,ctx) {pages.push(ctx);});
		server.register(WorkspaceAgentProtocol.CREATE,function(q,ctx) {
			creates++;
			var record:AgentRecord={id:q.id,name:q.name,group:q.group,cwd:"C:/work",thread:q.id,state:"idle",turn:null,workspaceRoot:"C:/work",provider:q.provider};
			saved.push(record);ctx.respond(record);
		});
		function view(id:String):AgentView return {record:{id:id,name:"Other",group:"work",cwd:"C:/work",thread:id,state:"idle",turn:null,workspaceRoot:"C:/work"},activity:"",requests:[],error:null};
		server.register(WorkspaceAgentProtocol.ACTION,function(q,ctx) {
			if(q.action=="prompt") prompt=ctx;else ctx.respond(view(q.id));
		});
		var client=new workspace.client.RpcWorkspaceWorkbenchClient(agentEndpoint(connection),clock);
		client.poll();
		function pump():Void {server.poll();connection.poll();client.poll();}
		function open(record:AgentRecord):Void {
			require(record.id!="" && record.workspaceRoot=="C:/work" && record.group=="work","Completion lost resource identity");opened++;
		}
		client.refreshAgents();pump();require(pages.length==1,"Initial catalog was not delayed");
		client.createAgent("work",null,open);
		client.agentAction("other","prompt","hello",null);
		require(client.agentCreation()!=null && client.agentBusy(),"Create and unrelated action did not proceed independently");
		pump();
		require(creates==1 && opened==1 && client.agents()==null,"Initial create still depends on a catalog lookup");
		require(client.agentCreation()==null && client.agentBusy(),"Create completion cleared unrelated action state");
		pages[0].respond({instance:"test-generation",root:"C:/work",records:[],status:"Stale"});connection.poll();
		require(client.agents()==null,"Pre-create catalog was accepted");
		pump();require(pages.length==2,"Fresh catalog was not requested");
		pages[1].respond({instance:"test-generation",root:"C:/work",records:saved.copy(),status:"Fixture",providers:["codex","claude"]});connection.poll();
		now+=2000;client.refreshAgents();pump();require(pages.length==3,"Second catalog race was not started");
		client.createAgent("work",null,open,{provider:"claude",model:null,effort:null,permissionProfile:"default"});pump();
		require(creates==2 && opened==2 && client.agentBusy(),"Other session mutation blocked or was cleared by Claude creation");
		pages[2].respond({instance:"test-generation",root:"C:/work",records:[saved[0]],status:"Stale"});connection.poll();
		var catalog=client.agents();require(catalog!=null && catalog.records.length==2,"Old catalog erased a newly created session");
		if(prompt==null) throw "Unrelated prompt was not received";
		prompt.fail(Remote("provider_error", "Existing session failure", false));connection.poll();
		require(!client.agentBusy() && client.agentError()=="Existing session failure","Unrelated mutation error was lost");
		client.createAgent("work",null,open);pump();
		require(creates==3 && opened==3 && client.agentError()=="Existing session failure","Creation erased another session's action error");
		client.dispose();connection.close();server.close();
		Sys.println("PASS: creation hands off records without a catalog; independent action state and stale catalog fencing");
	}

	static function clientCreationLifecycleTest():Void {
		var now:Float=1000,calls=0,opened=0;
		var clock=function() return now;
		var pair=MemoryTransport.pair(),connection=new RpcConnection(pair.client,new ClockTimeSource(clock)),server=new RpcConnection(pair.server,new ClockTimeSource(clock));
		var held:Null<haxeon.rpc.RpcContext<AgentRecord>>=null;
		var query:Null<AgentCreate>=null;
		var id="",mode="starting";
		server.register(WorkspaceAgentProtocol.CREATE,function(q,ctx) {
			calls++;
			if(id=="") id=q.id;else require(id==q.id,"Startup retry allocated a different resource");
			if(mode=="starting") ctx.fail(Remote("provider_starting", "Starting fixture", false));
			else if(mode=="ambiguous") ctx.fail(Remote("provider_error", "Delivery uncertain", true));
			else {held=ctx;query=q;}
		});
		var endpoint=agentEndpoint(connection);
		var client=new workspace.client.RpcWorkspaceWorkbenchClient(endpoint,clock);
		client.poll();
		function pump():Void {server.poll();connection.poll();client.poll();}
		client.createAgent("work",null,function(_) opened++);pump();
		var pending=client.agentCreation();
		require(pending!=null && pending.phase=="starting-provider" && !client.agentBusy(),"Startup state was not explicit and separate");
		client.createAgent("work",null,function(_) throw "Duplicate create completed");
		require(calls==1 && client.agentCreation()!=null,"Repeated click replaced the pending reservation");
		mode="ambiguous";now+=500;client.poll();pump();
		require(calls==2 && client.agentCreation()==null && opened==0,"Ambiguous create completed or remained queued");
		now+=60000;client.poll();pump();require(calls==2,"Ambiguous create was resent automatically");
		id="";mode="hold";
		client.createAgent("work",null,function(_) opened++);pump();
		if(held==null || query==null) throw "Creation fixture was not held";
		var heldQuery=query;
		// A generation can change before its transport object is replaced.
		endpoint.generation="new-generation";client.poll();
		require(client.agentCreation()==null,"In-flight creation survived a scope change");
		var result:AgentRecord={id:heldQuery.id,name:heldQuery.name,group:heldQuery.group,cwd:"C:/work",thread:heldQuery.id,state:"idle",turn:null,workspaceRoot:"C:/work"};
		held.respond(result);connection.poll();require(opened==0,"Late completion opened a session in another generation");
		client.dispose();connection.close();server.close();
		Sys.println("PASS: stable creation reservations, explicit startup, duplicate fencing, ambiguous failure and generation-safe handoff");
	}

	static function conversationTests():Void {
		var epochs=new workspace.provider.AgentConversation("Claude");
		var startEpoch=epochs.epoch();
		for(i in 0...8) epochs.put("epoch-"+i,"t","userMessage","You","text","","completed");
		require(epochs.epoch()==startEpoch && !epochs.hasOmitted(),"Appending changed history epoch");
		for(i in 8...workspace.provider.AgentConversation.MAX_ENTRIES+1) epochs.put("epoch-"+i,"t","userMessage","You","text","","completed");
		require(epochs.epoch()!=startEpoch && epochs.hasOmitted(),"Eviction did not invalidate history epoch");
		require(new workspace.provider.AgentConversation("Claude").epoch()!=startEpoch,"New conversation reused history epoch");
		require(new workspace.provider.AgentConversation("Pi").epoch()!=new workspace.provider.AgentConversation("Pi").epoch(),"Pi conversation reused history epoch");
		require(new workspace.provider.CodexConversation().epoch()!=new workspace.provider.CodexConversation().epoch(),"Codex conversation reused history epoch");
		var historyPages=new workspace.provider.CodexHistoryPages();
		var legacyLive=new workspace.provider.CodexConversation();
		for(i in 0...20) legacyLive.put("turn",{id:"entry-"+i,type:"agentMessage",text:"body"},true);
		var legacyEpoch=legacyLive.epoch(), localCursor=legacyLive.next(), localOffset=legacyLive.cursorOffset(localCursor);
		var laterLocal=legacyLive.next(localOffset);
		historyPages.reset("native-first");
		var nativeFirst=historyPages.firstCursor(legacyEpoch);
		function oldClientEarlier(next:String,previous:String):Bool {
			var parts=next.split(":"), old=previous.split(":");
			if(parts.length!=2 || old.length!=2 || parts[0]!=old[0]) return false;
			var offset=Std.parseInt(parts[1]), before=Std.parseInt(old[1]);
			return offset!=null && before!=null && offset>=0 && offset<before && Std.string(offset)==parts[1];
		}
		require(localCursor!=null && laterLocal!=null && nativeFirst!=null
			&& oldClientEarlier(laterLocal,localCursor) && oldClientEarlier(nativeFirst,laterLocal),"Legacy client rejected local/native cursor boundary");
		var nextNative=historyPages.following(legacyEpoch,nativeFirst,"native-next");
		require(nextNative!=null && oldClientEarlier(nextNative,nativeFirst)
			&& historyPages.resolve(legacyEpoch,nativeFirst)=="native-first"
			&& historyPages.resolve(legacyEpoch,nextNative)=="native-next"
			&& historyPages.following(legacyEpoch,nativeFirst,"native-next")==nextNative
			&& historyPages.resolve("stale",nativeFirst)==null
			&& historyPages.following(legacyEpoch,nextNative,"native-first")==null,"Native handle ordering, replay, scope or cycle was invalid");
		var boundedHandle:String=cast nextNative;
		for(i in 2...workspace.provider.CodexHistoryPages.MAX_HANDLES) {
			var previousHandle=boundedHandle, allocated=historyPages.following(legacyEpoch,previousHandle,"native-"+i);
			require(allocated!=null && oldClientEarlier(cast allocated,previousHandle),"Native handle sequence lost compatibility");
			boundedHandle=cast allocated;
		}
		// Touching nextNative keeps it hot under LRU eviction so the next-oldest untouched handle is evicted instead.
		require(historyPages.resolve(legacyEpoch,cast nextNative)=="native-next","LRU handle lookup failed before eviction");
		var pastLimit=historyPages.following(legacyEpoch,boundedHandle,"native-over-limit");
		var evictedSecond = legacyEpoch + ":" + (workspace.provider.CodexHistoryPages.CURSOR_BASE - 3);
		require(pastLimit!=null && oldClientEarlier(cast pastLimit,boundedHandle)
			&& historyPages.resolve(legacyEpoch,cast nextNative)=="native-next"
			&& historyPages.resolve(legacyEpoch,evictedSecond)==null
			&& historyPages.resolve(legacyEpoch,cast nativeFirst)=="native-first", "Native handle LRU eviction did not preserve hot and first cursors");
		historyPages.reset("fresh");
		require(historyPages.resolve(legacyEpoch,cast nextNative)==null && historyPages.firstCursor(legacyEpoch)!=null,"History reset retained old handles");
		var pageCursor=workspace.provider.CodexHistoryPages.cursor("epoch","native cursor:界");
		require(pageCursor != null && workspace.provider.CodexHistoryPages.decode("epoch",pageCursor)=="native cursor:界"
			&& workspace.provider.CodexHistoryPages.decode("other",pageCursor)==null,"Native history cursor was not scoped to its epoch");
		var longCursor=StringTools.rpad("","界",2048), longEnvelope=workspace.provider.CodexHistoryPages.cursor("epoch",longCursor);
		require(longEnvelope != null && workspace.provider.CodexHistoryPages.decode("epoch",longEnvelope)==longCursor,"Long native cursor did not round trip");
		require(!workspace.provider.CodexHistoryPages.validNext("epoch","same","same",1)
			&& !workspace.provider.CodexHistoryPages.validNext("epoch","one","two",0),"Invalid native cursor progression accepted");
		historyPages.remember("one","two",[{turnId:"old",item:{id:"reply",type:"agentMessage",text:"Complete older response"}}]);
		var cached=historyPages.get("one");
		require(cached!=null && cached.next=="two" && cached.conversation.items().length==1,"Native history page was not retained");
		var page:workspace.provider.CodexHistoryPages.NativePage=cast cached;
		var old=page.conversation.items()[0];
		require(old.contentToken!=null && historyPages.content("old","reply",cast old.contentToken,0)!=null,"Native page full content unavailable");
		var live=new workspace.provider.CodexConversation();
		live.put("old",{id:"reply",type:"agentMessage",text:"New live response"},true);
		var merged=workspace.provider.CodexHistoryPages.merge(page,live)[0];
		require(merged.text=="New live response" && merged.contentToken!=old.contentToken
			&& merged.contentToken!=null && live.content("old","reply",cast merged.contentToken,0)!=null,"Live message or full-content token lost to stale history");
		merged.contentToken=null;
		require(workspace.provider.CodexHistoryPages.merge(page,live)[0].contentToken==null,"Stale historical token substituted for unavailable live content");
		for(i in 0...8) historyPages.remember("page-"+i,null,[]);
		require(historyPages.get("one")==null,"Native history cache exceeded its page limit");
		historyPages.remember("one","two",[{turnId:"old",item:{id:"reply",type:"agentMessage",text:"Complete older response"}}]);
		require(historyPages.get("one")!=null,"Evicted native page could not be refetched");
		var withImage = new workspace.provider.CodexConversation();
		var imageParts:Array<Dynamic> = [{type:"text",text:"Inspect"},
			{type:"localImage",path:"/private/secret.png"}, {type:"image",url:"https://example.invalid/private"}];
		withImage.put("turn", {id:"user", type:"userMessage", content:imageParts}, true);
		require(withImage.items()[0].text == "Inspect\n[2 images attached]", "Image history lost count or exposed a private image path");
        var blocks = workspace.client.CodexMarkdown.parse("Before\n\n```python\ndef primes():\n    return 2\n```\nAfter");
        require(blocks.length == 3 && blocks[1].kind == "code" && blocks[1].language == "python", "Markdown fences not parsed");
        require(blocks[1].text == "def primes():\n    return 2", "Code indentation changed");
        var streaming = workspace.client.CodexMarkdown.parse("~~~~python\n# 界\n```\n");
        require(streaming.length == 1 && streaming[0].text == "# 界\n```\n", "Streaming fence was closed by a different marker");
        var nested = workspace.client.CodexMarkdown.parse("````text\n```\n````");
        require(nested[0].text == "```", "Short fence closed a longer fence");

		var conversation = new workspace.provider.CodexConversation();
		conversation.delta("t", "m", "agentMessage", "Hello ");
		conversation.history([{turnId: "t", completedAtMs: null, item: {id: "m", type: "agentMessage", text: "stale"}}], "t");
		conversation.delta("t", "m", "agentMessage", "world");
		require(conversation.items()[0].text == "Hello world", "History replaced newer streamed text");
		conversation.put("t", {id: "m", type: "agentMessage", text: "Hello world"}, true);
		conversation.put("t", {id: "m", type: "agentMessage", text: "Hello world"}, true);
		conversation.put("t", {id: "m", type: "agentMessage", text: ""}, false);
		conversation.delta("t", "m", "agentMessage", "late");
		require(conversation.items().length == 1 && conversation.items()[0].text == "Hello world", "Duplicate/late events changed a completed item");
		conversation.history([{turnId: "t", item: {id: "m", type: "agentMessage", text: "Hello world"}}, {turnId: "old", item: {id: "m", type: "agentMessage", text: "Earlier turn"}}]);
		require(conversation.items().length == 2 && conversation.items()[0].turn == "old", "Turn identity or history order lost");
		conversation.put("t", {id: "cmd", type: "commandExecution", command: "echo hello", cwd: "/work", aggregatedOutput: "hello", exitCode: 0, status: "completed"}, true);
		require(conversation.items()[2].detail.indexOf("Exit code: 0") >= 0, "Command output/exit status lost");
		conversation.put("t", {id: "file", type: "fileChange", changes: [{path: "README.md", kind: {type: "update"}, diff: "+new line"}], status: "completed"}, true);
		require(conversation.items()[3].text.indexOf("README.md") >= 0 && conversation.items()[3].detail.indexOf("+new line") >= 0, "File change details lost");
		var longText = ""; for (_ in 0...5000) longText += "界";
		conversation.put("t", {id: "large", type: "agentMessage", text: longText}, true);
		require(conversation.items()[4].truncated && conversation.items()[4].text.length == 4096, "Truncation was not explicit");
		for (i in 0...40) conversation.put("t", {id: "next" + i, type: "agentMessage", text: longText}, true);
		var total = 0;
		for (item in conversation.items()) total += item.id.length + item.turn.length + item.kind.length + item.title.length + item.text.length + item.detail.length + item.state.length;
		require(total > 8192 && conversation.items().length == 45, "Conversation discarded earlier activity");
		var ordering = new workspace.provider.CodexConversation();
		ordering.put("older", {id: "m", type: "agentMessage", text: "old window"}, true);
		var baseline = ordering.historyBaseline();
		ordering.delta("live", "m", "agentMessage", "arrived during history read");
		ordering.history([{turnId: "recent", item: {id: "m", type: "agentMessage", text: "new window"}}], "live", baseline);
		require(ordering.items().length == 2 && ordering.items()[0].turn == "recent" && ordering.items()[1].turn == "live", "History window reordered or lost concurrent live items");
		ordering.finish("live", "interrupted");
		ordering.delta("live", "m", "agentMessage", "late");
		require(ordering.items()[1].state == "interrupted" && ordering.items()[1].text == "arrived during history read", "Interrupted item accepted a late delta");
		Sys.println("PASS: structured conversation identity, streamed/history races, duplicate completion, commands, file changes and complete retention");
	}
	static function require(v:Bool, s:String):Void {
		if (!v)
			throw s;
	}

	/**
		A session another client creates reaches this client through the catalog CHANGED push, and nothing is read while
		nothing changes: the client's clock never needs to move for the new session to appear, and hours on it send no list.
	**/
	static function catalogPushTest():Void {
		var serviceNow = 0.0, clientNow = 1000.0;
		var sessions:Array<AgentRecord> = [];
		var catalogService = new workspace.runtime.WorkspaceCatalogService("w", "test-generation",
			function() return {name: "W", folders: ["C:/work"], scratch: null}, function() return [], function() return sessions.copy(),
			function() return new Map<String, Int>(), function() return [], function() return serviceNow);
		var lists = 0;
		function serve(server:RpcConnection):Void {
			catalogService.bind(server, [workspace.service.WorkspaceCatalogProtocol.CAPABILITY, WorkspaceAgentProtocol.READ]);
			server.register(WorkspaceAgentProtocol.LIST, function(q, ctx) {
				lists++;
				ctx.respond({instance: "test-generation", root: "C:/work", records: sessions.copy(), status: "Fixture", providers: ["codex"]});
			});
			server.register(WorkspaceAgentProtocol.CREATE, function(q, ctx) {
				var record:AgentRecord = {id: q.id, name: q.name, group: q.group, cwd: "C:/work", thread: q.id, state: "idle", turn: null,
					workspaceRoot: "C:/work"};
				sessions.push(record);
				ctx.respond(record);
			});
		}
		var clock = function() return clientNow;
		var pairA = MemoryTransport.pair(), clientA = new RpcConnection(pairA.client, new ClockTimeSource(clock)), serverA = new RpcConnection(pairA.server, new ClockTimeSource(clock));
		var pairB = MemoryTransport.pair(), clientB = new RpcConnection(pairB.client, new ClockTimeSource(clock)), serverB = new RpcConnection(pairB.server, new ClockTimeSource(clock));
		serve(serverA);
		serve(serverB);
		var watch = workspace.client.WorkspaceCatalogWatch.shared({machine: "local", workspace: "workspace"}, clock, true);
		watch.attach(clientA);
		var first = new workspace.client.RpcWorkspaceWorkbenchClient(agentEndpoint(clientA), clock);
		first.catalogPushes = function() return watch.revision;
		var second = new workspace.client.RpcWorkspaceWorkbenchClient(agentEndpoint(clientB), clock);
		function pump():Void {
			for (_ in 0...4) {
				serverA.poll(); serverB.poll(); clientA.poll(); clientB.poll();
				watch.poll(); first.poll(); second.poll();
				catalogService.poll();
			}
		}
		pump();
		var initial = first.agents();
		require(watch.live && initial != null && initial.records.length == 0, "First client did not read its lists on connecting");
		var settled = lists;
		for (_ in 0...20) { clientNow += 60000; serviceNow += 60; pump(); }
		require(lists == settled, "An idle client listed sessions " + (lists - settled) + " times with nothing changed");
		var created:Null<AgentRecord> = null;
		second.createAgent("work", null, function(record) created = record);
		pump();
		require(created != null, "Second client did not create its session");
		serviceNow += 0.2; // the service's catalog notices changes at most every 0.1 s
		pump();
		var seen = first.agents();
		var made = created;
		require(seen != null && made != null && seen.records.length == 1 && seen.records[0].id == made.id,
			"The session another client created did not reach this client without its clock moving");
		first.dispose(); second.dispose(); watch.dispose();
		clientA.close(); serverA.close(); clientB.close(); serverB.close();
		Sys.println("PASS: a session created by another client arrives by the catalog push; an idle client lists nothing");
	}

	static function main():Void {
		HarnessBundleTest.run();
		AgentImageStagingTest.run();
		AgentServiceTest.run();
		AcpProviderTest.run();
		conversationTests();
		clientActionPriorityTest();
		clientCreateCompatibilityTest();
		clientCreationRaceTest();
		clientCreationLifecycleTest();
		catalogPushTest();

		var root = Sys.args()[0],
			executable = Sys.args()[1], bridge=Sys.args()[2],
			codexScript:Null<String> = Sys.args().length >= 4 ? Sys.args()[3] : null,
			clock = function() return Sys.time() * 1000;
		AgentArchiveTest.run(root, executable, bridge, codexScript);
		var processes = new ProcessManager();
		var seed = new WorkspaceService("w", "e", [
			{
				id: "work",
				name: "Work",
				cwd: root,
				revision: 1
			}
		]);
		var store = new WorkspaceSqliteStore(root + "/agents.sqlite", "w", seed.snapshot(), root);
		var provider = new workspace.provider.WorkspaceAgentService("w", "owner", new WorkspaceDirectories(root).root, workspace.provider.AgentProviderFactory.built([new workspace.provider.CodexProvider("owner", new WorkspaceDirectories(root), function() return seed.snapshot().groups, processes, clock, store, executable, bridge, codexScript)]), store);
		var pair = MemoryTransport.pair(),
			client = new RpcConnection(pair.client, new ClockTimeSource(clock)),
			server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		provider.bind(server, [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL]);
		var pair2 = MemoryTransport.pair(),
			observer = new RpcConnection(pair2.client, new ClockTimeSource(clock)),
			observerServer = new RpcConnection(pair2.server, new ClockTimeSource(clock));
		provider.bind(observerServer, [WorkspaceAgentProtocol.READ]);
		function pump():Void {
			client.poll();
			server.poll();
			observer.poll();
			observerServer.poll();
			provider.poll();
			client.poll();
			observer.poll();
			Sys.sleep(0.005);
		}
		function wait(done:Void->Bool):Void {
			var end = clock() + 20000;
			while (!done()) {
				require(clock() < end, "Timed out: " + provider.status);
				pump();
			}
		}
		var code = "", record:Null<AgentRecord> = null;
		function create(id:String, thread:Null<String>, ?defaults:workspace.client.AgentSessionDefaults):Void {
			code = "";
			record = null;
			var finished = false;
			RpcCalls.call(client, WorkspaceAgentProtocol.CREATE, {
				workspace: "w",
				instance: "owner",
				id: id,
				name: "Codex",
				group: "work",
				thread: thread,
				defaultModel: defaults == null ? null : defaults.model,
				defaultEffort: defaults == null ? null : defaults.effort,
				permissionProfile: defaults == null ? null : defaults.permissionProfile
			}, 20000, function(r) {
				record = r;
				finished = true;
			}, function(e) {
				code = e.code();
				finished = true;
			});
			wait(function() return finished);
		}
		var defaults:workspace.client.AgentSessionDefaults = {model: "fixture-model", effort: "high", permissionProfile: "workspace-write"};
		create("a", null, defaults);
		require(code == "provider_starting", "Lazy provider startup did not report state");
		wait(function() return StringTools.startsWith(provider.status, "Codex connected"));
		create("foreign-resource", "foreign");
		require(code == "provider_error", "Foreign thread attached");
		create("missing-resource", "missing");
		require(code == "provider_error", "Missing Codex thread attached");
		create("owned-resource", "owned");
		require(code == "provider_error", "Thread owned by another client attached");
		create("a", null, defaults);
		require(record != null && record.thread == "thread-1", "Thread creation failed");
		var created = record;
		if (created == null)
			throw "Missing created resource";
		require(created.preferredModel == "fixture-model" && created.preferredEffort == "high",
			"Creation defaults were not saved with the Codex session");
		var thread = created.thread;
		create("a", null);
		require(record != null && record.thread == thread, "Repeated create duplicated thread");
		var view:Null<AgentView> = null;
		function snapshot():AgentView {
			var v = view;
			if (v == null)
				throw "Missing view";
			return v;
		}
		function action(kind:String, text:String = "", request:Null<String> = null, model:Null<String> = null,
				effort:Null<String> = null):Void {
			code = "";
			view = null;
			var finished = false;
			RpcCalls.call(client, WorkspaceAgentProtocol.ACTION, {
				workspace: "w",
				instance: "owner",
				id: "a",
				action: kind,
				text: text,
				request: request,
				model: model,
				effort: effort
			}, 20000, function(v) {
				view = v;
				finished = true;
			}, function(e) {
				code = e.code();
				finished = true;
			});
			wait(function() return finished);
		}
		var longPrompt = "";
		for (_ in 0...2500)
			longPrompt += "界";
		action("models");
		require(snapshot().connectionState == "connected", "Connected agent view did not expose connection readiness");
		var catalogModels = snapshot().models;
		require(catalogModels != null && catalogModels.length == 2, "Model catalog missing");
		action("prompt", "invalid model", null, "unlisted-model");
		require(code == "invalid_model", "Unlisted model accepted");
		action("prompt", longPrompt);
		var firstTurn:Dynamic = haxe.Json.parse(sys.io.File.getContent(root + "/fake-codex.json"));
		require(Reflect.field(firstTurn, "lastModel") == "fixture-model" && Reflect.field(firstTurn, "lastEffort") == "high",
			"A prompt without overrides did not use the saved model and effort");
		wait(function() {
			action("read");
			return view != null && snapshot().requests.length == 1;
		});
		require(snapshot().activity.indexOf("Hello streamed world") >= 0, "Streamed text lost");
		require(snapshot().items != null && snapshot().items[0].text == "Hello streamed world", "Typed streamed item lost across RPC");
		require(snapshot().requests[0].detail.indexOf("Command: echo test") >= 0 && snapshot().requests[0].detail.indexOf("threadId") < 0, "Approval presentation leaked transport metadata or lost the command");
		var approval = snapshot().requests[0].id;
		// Mid-turn Codex permissions change persists immediately without locking or disrupting the active turn.
		action("permissions", "full-access");
		require(code == "" && snapshot().record.permissionProfile == "full-access"
			&& snapshot().record.approvalPolicy == "never" && snapshot().record.sandboxPolicy == "dangerFullAccess"
			&& snapshot().record.state == "needs-attention",
			"Mid-turn Codex permission change failed or disrupted active turn");
		action("permissions", "workspace-write");
		require(code == "" && snapshot().record.permissionProfile == "workspace-write",
			"Mid-turn Codex permission restore failed");
		// Mid-turn native Codex `turn/steer`, graceful fallback to follow-up queue on -32601, and queue pause/remove.
		require(snapshot().supportsSteering == true && snapshot().supportsQueue == true && snapshot().inputToken != null,
			"Codex view did not advertise steering/queue capabilities");
		var steerToken = snapshot().inputToken;
		action("steer", "codex-midturn-steer", steerToken);
		require(code == "" && snapshot().inputToken != steerToken && snapshot().record.state == "needs-attention",
			"Mid-turn Codex turn/steer failed: " + code);
		var afterSteerState:Dynamic = haxe.Json.parse(sys.io.File.getContent(root + "/fake-codex.json"));
		require(Reflect.field(afterSteerState, "lastSteer") == "codex-midturn-steer",
			"Fake Codex server did not receive turn/steer payload");
		var fallbackToken = snapshot().inputToken;
		action("steer", "steer-fallback", fallbackToken);
		var fbPending = snapshot().pendingInputs;
		require(code == "" && fbPending != null && fbPending.length == 1
			&& fbPending[0].id == fallbackToken && fbPending[0].state == "queued",
			"Unsupported Codex turn/steer did not fall back to queued follow-up");
		var queueToken = snapshot().inputToken;
		action("queue", "codex-queued-followup", queueToken);
		var qPending = snapshot().pendingInputs;
		require(code == "" && qPending != null && qPending.length == 2,
			"Codex follow-up queue did not accept message during active turn");
		action("pause-queue");
		require(code == "" && snapshot().queuePaused == true, "Codex pause-queue failed");
		action("remove-input", "", fallbackToken);
		action("remove-input", "", queueToken);
		var clearedPending = snapshot().pendingInputs;
		require(code == "" && clearedPending != null && clearedPending.length == 0 && snapshot().queuePaused == false,
			"Codex remove-input did not clear queued items and reset queuePaused");
		var denied = false;
		RpcCalls.call(observer, WorkspaceAgentProtocol.ACTION, {
			workspace: "w",
			instance: "owner",
			id: "a",
			action: "approve",
			text: "",
			request: approval
		}, 1000, function(_) throw "Read-only approval granted",
			function(e) denied = e.code() == "unauthorized");
		wait(function() return denied);
		action("approve", "", approval);
		require(code == "", "Approval failed");
		action("approve", "", approval);
		require(code == "resolved", "Approval replied twice");
		wait(function() {
			action("read");
			return snapshot().requests.length == 1 && snapshot().requests[0].method == "item/tool/requestUserInput";
		});
		require(snapshot().requests[0].detail.indexOf("Pick a choice") >= 0 && snapshot().requests[0].detail.indexOf("yes: Proceed") >= 0, "Input question/options lost in presentation");
		require(snapshot().requests[0].questions != null && snapshot().requests[0].questions[0].id == "choice", "Structured Codex question missing");
		// A rejected action leaves no view, so keep the request id for the retry.
		var question = snapshot().requests[0].id;
		action("answer-questions", '[{"id":"unknown","answers":["yes"]}]', question);
		require(code == WorkspaceErrorCodes.INVALID_INPUT, "Unknown question accepted");
		action("answer-questions", '[{"id":"choice","answers":["yes"]}]', question);
		require(code == "", "Structured Codex answer rejected");
		wait(function() {
			action("read");
			return snapshot().record.state == "completed";
		});
		// A lost acknowledgement must not replay a turn.
		action("prompt", "disconnect", null, "override-model", "low");
		require(code == "provider_error", "Disconnected prompt not marked ambiguous");
		var overriddenTurn:Dynamic = haxe.Json.parse(sys.io.File.getContent(root + "/fake-codex.json"));
		require(Reflect.field(overriddenTurn, "lastModel") == "override-model" && Reflect.field(overriddenTurn, "lastEffort") == "low",
			"An explicit prompt model and effort did not override the saved defaults");
		wait(function() {
			action("read");
			return snapshot().record.state == "working" && snapshot().record.turn != null;
		});
		require(view != null && snapshot().record.state == "working" && snapshot().record.turn != null,
			"Dropped Codex transport did not automatically restore its active turn");
		// Restored history is conversation items, paged from Codex; the activity text only carries the session's own notes.
		var restoredHistory = false, restoredItems = snapshot().items;
		if (restoredItems != null)
			for (item in restoredItems) if (item.text.indexOf("Persisted history") >= 0) restoredHistory = true;
		require(restoredHistory, "Bounded persisted history not read");
		action("stop");
		wait(function() {
			action("read");
			return snapshot().record.state == "interrupted";
		});
		action("prompt", "oversize");
		require(code == "provider_error", "Oversized Codex frame accepted");
		action("read");
		require(snapshot().record.state == "disconnected" || snapshot().record.state == "uncertain", "Overflow did not fence provider");
		// Editor transport disposal owns neither provider nor the shared server.
		observer.close();
		observerServer.close();
		action("read");
		require(snapshot().record.thread == thread, "Second-client detach altered resource");
		provider.dispose();
		client.close();
		server.close();
		store.close();
		processes.shutdown();
		store = new WorkspaceSqliteStore(root + "/agents.sqlite", "w", seed.snapshot(), root);
		processes = new ProcessManager();
		provider = new workspace.provider.WorkspaceAgentService("w", "next-owner", new WorkspaceDirectories(root).root, workspace.provider.AgentProviderFactory.built([new workspace.provider.CodexProvider("next-owner", new WorkspaceDirectories(root), function() return seed.snapshot().groups, processes, clock, store, executable, bridge, codexScript)]), store);
		var saved = store.loadAgents();
		require(saved.length == 4
			&& [for (r in saved) if (r.thread == thread) r].length == 1, "Thread identity did not survive workspace restart");
		var recoveryPair = MemoryTransport.pair(),
			recoveryClient = new RpcConnection(recoveryPair.client, new ClockTimeSource(clock)),
			recoveryServer = new RpcConnection(recoveryPair.server, new ClockTimeSource(clock));
		provider.bind(recoveryServer, [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL]);
		function recoveryPump():Void {
			recoveryClient.poll();
			recoveryServer.poll();
			provider.poll();
			recoveryClient.poll();
			Sys.sleep(0.005);
		}
		function recoveryWait(done:Void->Bool):Void {
			var end = clock() + 20000;
			while (!done()) {
				require(clock() < end, "Timed out during automatic recovery: " + provider.status);
				recoveryPump();
			}
		}
		// Nothing is started for saved sessions until one is read (its tab opens); that read starts Codex, which then
		// reconnects every saved session.
		for (_ in 0...40) recoveryPump();
		require(!StringTools.startsWith(provider.status, "Codex connected"), "Codex started for saved sessions before any was read: " + provider.status);
		var opened = false;
		RpcCalls.call(recoveryClient, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "next-owner", id: "a", action: "read", text: "", request: null
		}, 5000, function(_) opened = true, function(error) throw RpcFailures.message(error));
		recoveryWait(function() return opened);
		recoveryWait(function() return StringTools.startsWith(provider.status, "Codex connected; some sessions need attention"));
		var recoveredView:Null<AgentView> = null, recoveredFinished = false;
		RpcCalls.call(recoveryClient, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "next-owner", id: "a", action: "read", text: "", request: null
		}, 5000, function(value) { recoveredView = value; recoveredFinished = true; }, function(error) throw RpcFailures.message(error));
		recoveryWait(function() return recoveredFinished);
		require(recoveredView != null && recoveredView.record.state == "working" && recoveredView.record.turn != null
			&& recoveredView.error == null
			&& recoveredView.items != null && Lambda.exists(recoveredView.items, function(item) return item.text.indexOf("Persisted history") >= 0),
			"Persisted Codex sessions did not automatically resume and restore history");
		var blockedView:Null<AgentView> = null, blockedFinished = false;
		RpcCalls.call(recoveryClient, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "next-owner", id: "foreign-resource", action: "read", text: "", request: null
		}, 5000, function(value) { blockedView = value; blockedFinished = true; }, function(error) throw RpcFailures.message(error));
		recoveryWait(function() return blockedFinished);
		require(blockedView != null && blockedView.record.state == "reconnect-failed"
			&& blockedView.error != null && blockedView.error.indexOf("directory") >= 0
			&& blockedView.connectionState == "disconnected" && blockedView.recoveryReason == "workspace-mismatch",
			"A thread with a workspace mismatch was not surfaced as a retryable recovery failure");
		var missingView:Null<AgentView> = null, missingFinished = false;
		RpcCalls.call(recoveryClient, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "next-owner", id: "missing-resource", action: "read", text: "", request: null
		}, 5000, function(value) { missingView = value; missingFinished = true; }, function(error) throw RpcFailures.message(error));
		recoveryWait(function() return missingFinished);
		require(missingView != null && missingView.record.state == "reconnect-failed"
			&& missingView.connectionState == "disconnected" && missingView.recoveryReason == "thread-unavailable",
			"An unavailable Codex thread did not retain its record and recovery reason");
		var ownedView:Null<AgentView> = null, ownedFinished = false;
		RpcCalls.call(recoveryClient, WorkspaceAgentProtocol.ACTION, {
			workspace: "w", instance: "next-owner", id: "owned-resource", action: "read", text: "", request: null
		}, 5000, function(value) { ownedView = value; ownedFinished = true; }, function(error) throw RpcFailures.message(error));
		recoveryWait(function() return ownedFinished);
		require(ownedView != null && ownedView.record.state == "reconnect-failed"
			&& ownedView.recoveryReason == "active-writer",
			"An active-writer conflict did not expose its recovery reason: "
			+ (ownedView == null ? "no view" : ownedView.record.state + " " + ownedView.recoveryReason + " " + ownedView.error));
		provider.dispose();
		recoveryClient.close();
		recoveryServer.close();
		store.close();
		processes.shutdown();
		sys.io.File.saveContent(root + "/newer-version", "1");
		provider = new workspace.provider.WorkspaceAgentService("w", "bad-version", new WorkspaceDirectories(root).root, workspace.provider.AgentProviderFactory.built([new workspace.provider.CodexProvider("bad-version", new WorkspaceDirectories(root), function() return seed.snapshot().groups, processes, clock, null, executable, bridge, codexScript)]), null);
		var badPair = MemoryTransport.pair(),
			badClient = new RpcConnection(badPair.client, new ClockTimeSource(clock)),
			badServer = new RpcConnection(badPair.server, new ClockTimeSource(clock));
		provider.bind(badServer, [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL]);
		var newerVersionCode = "", newerVersionDone = false;
		RpcCalls.call(badClient, WorkspaceAgentProtocol.CREATE, {
			workspace: "w",
			instance: "bad-version",
			id: "bad",
			name: "Codex",
			group: "work",
			thread: null
		}, 1000, function(_) throw "Create completed before Codex startup", function(error) {
			newerVersionCode = error.code();
			newerVersionDone = true;
		});
		function badWait(done:Void->Bool):Void {
			var end = clock() + 20000;
			while (!done()) {
				require(clock() < end, "Timed out: " + provider.status);
				badClient.poll();
				badServer.poll();
				provider.poll();
				badClient.poll();
				Sys.sleep(0.005);
			}
		}
		badWait(function() return newerVersionDone);
		require(newerVersionCode == "provider_starting", "Newer Codex CLI version did not begin startup");
		badWait(function() return StringTools.startsWith(provider.status, "Codex connected"));
		require(provider.status.indexOf("0.999.0") >= 0 && provider.status.indexOf("codex-cli/0.162.0") >= 0,
			"Detected Codex versions were not reported after successful initialization");
		var newerRecord:Null<AgentRecord> = null, newerCreateDone = false;
		RpcCalls.call(badClient, WorkspaceAgentProtocol.CREATE, {
			workspace: "w",
			instance: "bad-version",
			id: "newer-version-resource",
			name: "Codex",
			group: "work",
			thread: null
		}, 5000, function(value) {
			newerRecord = value;
			newerCreateDone = true;
		}, function(error) throw "Compatible newer Codex version could not create a thread: " + RpcFailures.message(error));
		badWait(function() return newerCreateDone);
		require(newerRecord != null && newerRecord.thread != "", "Compatible newer Codex version did not create a thread");
		provider.dispose();
		badClient.close();
		badServer.close();
		processes.shutdown();
		// A saved record that fails validation is a row that says why, next to the good ones; the service starts.
		var invalidStore = new WorkspaceSqliteStore(root + "/invalid-records.sqlite", "w", seed.snapshot(), root);
		var good:AgentRecord = cast Reflect.copy([for (r in saved) if (r.thread != "") r][0]);
		good.id = "good-record";
		good.replay = null;
		invalidStore.saveAgent(good);
		var bad:AgentRecord = cast Reflect.copy(good);
		bad.id = "bad-record";
		bad.cwd = "relative/folder";
		bad.workspaceRoot = "/elsewhere";
		invalidStore.saveAgent(bad);
		var invalidProcesses = new ProcessManager();
		var tolerant = new workspace.provider.CodexProvider("tolerant", new WorkspaceDirectories(root), function() return seed.snapshot().groups,
			invalidProcesses, clock, invalidStore, executable, bridge, codexScript);
		var rows = tolerant.records();
		var badRow = [for (r in rows) if (r.id == "bad-record") r], goodRow = [for (r in rows) if (r.id == "good-record") r];
		require(rows.length == 2 && badRow.length == 1 && badRow[0].state == "reconnect-failed" && goodRow.length == 1 && goodRow[0].state == "disconnected",
			"An invalid saved Codex record stopped the provider or hid the other rows");
		tolerant.dispose();
		invalidProcesses.shutdown();
		invalidStore.close();

		Sys.println("PASS: Codex shared proxy, automatic newer-version acceptance and diagnostics, create idempotence, streamed items, permission fencing, approval races, input, automatic active-turn and persisted-session recovery, history, interruption and workspace mismatch handling; an invalid saved record is a row");
	}
}

