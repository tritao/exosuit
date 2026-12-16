package workspace.provider;

import haxe.Json;
import language.JsonRpcResponse;
import process.ProcessManager;
import process.OwnedProcess;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceAgentPersistence;
import workspace.service.WorkspaceProtocol;
import workspace.runtime.HarnessBundle;
import workspace.runtime.WorkspaceDirectories;
import workspace.client.CodexPermissions;
import workspace.client.CodexPermissions.CodexPermissionProfile;
import haxeon.rpc.RpcContext;
import haxeon.rpc.RpcError;
import workspace.service.WorkspaceErrorCodes;

private typedef Session = {
	var record:AgentRecord;
	var activity:String;
	var conversation:CodexConversation;
	var historyPages:CodexHistoryPages;
	var error:Null<String>;
	var attached:Bool;
	var busy:Bool;
	var requests:Map<String, PendingApproval>;
	var currentModel:Null<String>;
	var currentEffort:Null<String>;
	var reconnectAttempts:Int;
	var reconnectAt:Float;
	var reconnectBlocked:Bool;
	var eventRevision:Int;
	var inputs:AgentInputQueue;
	var steeringInFlight:Bool;
}

private typedef PendingApproval = {var wireId:Dynamic; var method:String; var detail:String; var reviewable:Bool; var questions:Array<String>; var structured:Null<Array<AgentQuestion>>;}

/** Shared-daemon adapter. All policy/protocol interpretation stays on the owning machine. */
class CodexProvider implements AgentMessageSource implements AgentRequestCounts {
	public var imageUploadAvailable:Bool = false;
	public var imageIdentity:Null<(String,String,String,String)->Null<String>>;
	public var imageResolve:Null<(String, Array<String>) -> Null<Array<String>>>;
	public var imagePin:Null<(String, String, Array<String>) -> Bool>;
	public var imageUnpin:Null<(String, Array<String>) -> Void>;
	public function hasHeldImages(id:String):Bool {
		var s = sessions.get(id);
		return s != null && s.inputs.hasHeldImages();
	}

	public function hasInputRequest(id:String, requestId:Null<String>):Bool {
		var s = sessions.get(id);
		return s != null && s.inputs.find(requestId) != null;
	}
	function imageFor(session:String):(String,String,String)->Null<String> {
		return function(turn,item,path) return imageIdentity == null ? null : imageIdentity(session,turn,item,path);
	}
	public static function turnInput(text:String, imagePaths:Array<String>):Array<Dynamic> {
		var input:Array<Dynamic> = [];
		if (text != "") input.push({type:"text", text:text, text_elements:new Array<String>()});
		for (path in imagePaths) input.push({type:"localImage", path:path});
		return input;
	}
	final instance:String;
	public var workspaceId:Null<String> = null;
	public var harnessBundle:Null<HarnessBundle> = null;
	final directories:WorkspaceDirectories;
	final groups:Void->Array<WorkspaceGroup>;
	final persistence:Null<WorkspaceAgentPersistence>;
	final processes:ProcessManager;
	final clock:Void->Float;
	final executable:String;
	final commandPrefix:Array<String>;
	final bridge:Null<String>;
	final sessions:Map<String, Session> = [];
	final nameSync:Map<String,AgentNameSync> = [];
	var nativeNamingUnsupported=false;
	public function nativeNamingSupported():Bool return !nativeNamingUnsupported;
	function nameError(message:String):haxeon.rpc.RpcError {
		var lower=message.toLowerCase();
		var unsupported=lower.indexOf("method not found")>=0 || lower.indexOf("unknown method")>=0 || lower.indexOf("unsupported method")>=0;
		if(unsupported) nativeNamingUnsupported=true;
		return Remote(unsupported ? "unsupported_operation" : phase!="ready" ? "provider_starting" : "provider_error", unsupported ? "This Codex version does not support native session naming. Update Codex or use Rename in Workbench." : message, lower.indexOf("timeout")>=0);
	}
	function names(s:Session):AgentNameSync {
		var existing=nameSync.get(s.record.id);if(existing!=null) return existing;
		var sync=new AgentNameSync(s.record,function() save(s),function(done) {
			if(s.record.thread=="") {done(null,Remote("unknown_session", "The native Codex thread has not been created", false));return;}
			call("thread/read",{threadId:s.record.thread,includeTurns:false},function(result) {
				if(result.error!=null) {done(null,nameError(result.error));return;}
				var thread=Reflect.field(result.result,"thread");
				if(string(thread,"id")!=s.record.thread || string(thread,"cwd")!=s.record.cwd) {
					done(null,Remote("invalid_scope", "Codex thread does not belong to this workspace resource", false));return;
				}
				var name:Dynamic=Reflect.field(thread,"name");
				if(name!=null && (!Std.isOfType(name,String) || Std.string(name).length>2048)) {
					done(null,Remote("invalid_response", "Invalid native Codex name", false));return;
				}
				done(name,null);
			});
		},function(name,expected,done) {
			call("thread/name/set",{threadId:s.record.thread,name:name},function(result) done(result.error==null ? null : nameError(result.error)));
		},clock);
		nameSync.set(s.record.id,sync);return sync;
	}
	var models:Null<Array<AgentModel>>;
	var modelsNext:Null<String>;
	var transport:Null<AgentJsonTransport>;
	var proxy:Null<OwnedProcess>;
	var starter:Null<OwnedProcess>;
	var phase = "stopped";
	var output = "";
	var deadline:Float = 0;
	var serial = 0;
	var storageFailed = false;
	var connectionGeneration = 0;
	var retryAt:Float = 0;
	var retryDelay:Float = 1;
	var connectedAt:Float = 0;
	var startupBlocked = false;
	var recoveringSession:Null<Session>;
	var cliVersion = "unknown";
	var serverVersion = "unknown";
	var recoveryStatusMode:Int = -1;
	var recoveryCliVersion:String = "";
	var recoveryServerVersion:String = "";

	public var status(default, null) = "Codex is not connected";

	public function new(instance:String, directories:WorkspaceDirectories, groups:Void->Array<WorkspaceGroup>, processes:ProcessManager,
			clock:Void->Float, ?persistence:WorkspaceAgentPersistence, executable:String = "codex", ?bridge:String, ?script:String) {
		this.instance = instance;
		this.directories = directories;
		this.groups = groups;
		this.processes = processes;
		this.clock = clock;
		this.persistence = persistence;
		this.executable = executable;
		this.commandPrefix = script == null || script.length == 0 ? [] : [script];
		this.bridge = bridge;
		var initialGroups = this.groups();
		if (persistence != null)
			for (r in persistence.loadAgents()) {
				if (r.provider != null && r.provider != "codex") continue;
				// One bad record must not stop the service (every row of the workspace would be gone) and must not vanish
				// itself: it becomes a row that says why it cannot be resumed.
				if (!valid(r.id, 128) || sessions.exists(r.id)) continue;
				var problem:Null<String> = null;
				if (!valid(r.name, 256)) r.name = "Codex session";
				if (!valid(r.cwd, 1024) || !WorkspaceDirectories.persisted(r.cwd)) {
					problem = "The saved session has no working folder; it cannot be resumed.";
					// The record keeps its own folder: the root is only shown, so a rename or move never saves a placeholder.
				}
				// The workspace's folders may have changed since the record was saved; Codex checks the thread's folder
				// against the session's before it resumes (loadThread).
				r.workspaceRoot = directories.root;
				// The proxy subscription/active turn must be reconciled, never invented after restart.
				r.state = problem != null ? "reconnect-failed" : r.thread == "" ? "uncertain" : "disconnected";
				sessions.set(r.id, {
					record: r,
					activity: "",
					conversation: new CodexConversation(imageFor(r.id), r.id),
					historyPages: new CodexHistoryPages(imageFor(r.id)),
					error: null,
					attached: false,
					busy: false,
					requests: [],
					currentModel: null,
					currentEffort: null,
					reconnectAttempts: 0,
					reconnectAt: 0,
					reconnectBlocked: problem != null || workspace.service.WorkspaceArchive.isItemArchived(r.archived, r.group, initialGroups),
					eventRevision: 0,
					inputs: new AgentInputQueue(r, "codex"),
					steeringInFlight: false
				});
				if (problem != null) sessions.get(r.id).error = problem;
			}
	}

	static function valid(s:String, n:Int):Bool
		return s != null && s.length > 0 && s.length <= n;

	function catalogModel(id:Null<String>):Null<AgentModel> {
		if (id != null && models != null) for (entry in models) if (entry.model == id) return entry;
		return null;
	}

	function effortSupported(effort:Null<String>, model:Null<String>):Bool {
		if (effort == null) return true;
		if (!valid(effort, 64)) return false;
		var entry = catalogModel(model);
		return entry == null || entry.supportedEfforts == null || entry.supportedEfforts.contains(effort);
	}

	function save(s:Session):Void {
		if (storageFailed)
			throw "Agent storage requires recovery";
		if (persistence != null)
			try
				persistence.saveAgent(s.record)
			catch (e:Dynamic) {
				storageFailed = true;
				throw e;
			}
		AgentViewChanges.mark(s.record.id);
	}

	function copy(r:AgentRecord):AgentRecord
		return {
			id: r.id,
			provider: "codex",
			name: r.name,
			group: r.group,
			cwd: r.cwd,
			thread: r.thread,
			state: r.state,
			turn: r.turn,
			workspaceRoot: r.workspaceRoot,
			sandboxPolicy: r.sandboxPolicy,
			approvalPolicy: r.approvalPolicy,
			permissionProfile: r.permissionProfile,
			preferredModel: r.preferredModel,
			preferredEffort: r.preferredEffort,
			nameMetadata:r.nameMetadata,
			order: r.order,
			archived: workspace.service.WorkspaceProtocol.archivedFlag(r.archived),
			queuePaused: r.queuePaused,
			parentRef: r.parentRef,
			notifyParent: r.notifyParent
		};

	function view(s:Session, ?before:Int):AgentView {
		var pending = AgentRequestPage.project([for (id => r in s.requests) {
			id:id, method:r.method, detail:r.detail, reviewable:r.reviewable, questions:r.structured
		}]);
		return {
			record: shown(s),
			activity: s.activity,
			items: s.conversation.page(before),
			itemsOmitted: false,
			itemsNext: s.conversation.next(before) != null ? s.conversation.next(before)
				: s.historyPages.firstCursor(s.conversation.epoch()),
			historyEpoch: s.conversation.epoch(),
			supportsImageUpload: imageUploadAvailable,
            supportsMessageContent: true,
			models: models,
			modelsNext: modelsNext,
			currentModel: s.currentModel,
			currentEffort: s.currentEffort,
			connectionState: s.attached ? "connected" : s.record.state == "reconnecting" ? "reconnecting" : "disconnected",
			recoveryReason: recoveryReason(s),
			requests: pending.requests,
			requestsOmitted: pending.omitted,
			error: s.error,
			inputToken: s.inputs.token(),
			pendingInputs: s.inputs.pendingCopies(),
			queuePaused: s.record.queuePaused == true,
			nativePending: [],
			inputBusy: s.steeringInFlight || s.inputs.hasActiveDelivery(),
			supportsSteering: true,
			supportsQueue: true
		};
	}

	function nativeHistory(s:Session, cursor:String, ctx:RpcContext<AgentView>):Void {
		var epoch=s.conversation.epoch(), native=s.historyPages.resolve(epoch,cursor);
		if(native==null) {ctx.fail(Remote("invalid_cursor", "Activity history changed; refresh the session", false));return;}
		function respond(page:workspace.provider.CodexHistoryPages.NativePage):Void {
			var result=view(s);
			result.items=CodexHistoryPages.merge(page,s.conversation);
			result.itemsNext=page.next==null ? null : s.historyPages.following(epoch,cursor,page.next);
			if(page.next!=null && result.itemsNext==null) {
				ctx.fail(Remote("history_unavailable", "Earlier activity cursor limit or cycle reached; reconnect the session to restart history", false));return;
			}
			ctx.respond(result);
		}
		var cached=s.historyPages.get(native);
		if(cached!=null) {respond(cached);return;}
		var generation=connectionGeneration;
		call("thread/items/list",{threadId:s.record.thread,limit:8,sortDirection:"desc",cursor:native},function(reply) {
			if(ctx.isCancelled()) return;
			if(sessions.get(s.record.id)!=s || generation!=connectionGeneration || s.conversation.epoch()!=epoch) {
				ctx.fail(Remote("invalid_cursor", "Activity history changed; refresh the session", false));return;
			}
			if(reply.error!=null) {ctx.fail(Remote("history_unavailable", "Could not load earlier activity: "+reply.error, false));return;}
			var data:Dynamic=Reflect.field(reply.result,"data"), next=string(reply.result,"nextCursor");
			if(!Std.isOfType(data,Array) || (cast data:Array<Dynamic>).length>8
				|| !CodexHistoryPages.validNext(epoch,native,next,(cast data:Array<Dynamic>).length)) {
				ctx.fail(Remote("invalid_response", "Invalid native activity history page", false));return;
			}
			respond(s.historyPages.remember(native,next=="" ? null : next,cast data));
		});
	}

    public function messageContent(session:String, turn:String, item:String, token:String, offset:Int):Null<AgentContentChunk> {
        var s=sessions.get(session);
        if(s == null) return null;
        var live=s.conversation.content(turn,item,token,offset);
        return live == null ? s.historyPages.content(turn,item,token,offset) : live;
    }

	function recoveryReason(s:Session):Null<String> {
		if (s.record.thread == "" || s.attached
			|| (s.record.state != "disconnected" && s.record.state != "reconnect-failed")) return null;
		var lower = s.error == null ? "" : s.error.toLowerCase();
		if (lower.indexOf("thread not found") >= 0 || lower.indexOf("unknown thread") >= 0)
			return "thread-unavailable";
		if (lower.indexOf("active writer") >= 0) return "active-writer";
		if (lower.indexOf("thread directory does not match") >= 0) return "workspace-mismatch";
		if (isPermanentProviderError(lower) || lower.indexOf("unsupported codex") >= 0) return "setup-required";
		return "temporary";
	}

	function append(s:Session, text:String):Void {
		s.activity += text;
		if (s.activity.length > 16384)
			s.activity = s.activity.substring(s.activity.length - 16384);
		AgentViewChanges.mark(s.record.id);
	}

	function retrySeconds(attempt:Int):Float {
		var base = Math.min(30, Math.pow(2, Math.min(5, Math.max(0, attempt - 1))));
		return base * (0.8 + Math.random() * 0.4);
	}

	/**
	 * A client read a saved session or asked Codex for something: from then on Codex is started, and started again after
	 * a failure, while saved sessions wait to be reconnected. Before that a service with saved Codex sessions starts no
	 * process for them.
	 */
	var opened:Bool = false;

	function isArchived(s:Session, ?groupList:Array<WorkspaceGroup>):Bool
		return workspace.service.WorkspaceArchive.isItemArchived(s.record.archived, s.record.group, groupList == null ? groups() : groupList);

	function releaseForArchive(s:Session, ?groupList:Array<WorkspaceGroup>):Void {
		var wasRecovering = recoveringSession == s;
		if (wasRecovering) recoveringSession = null;
		var activeTurn = s.record.turn;
		if (activeTurn != null && activeTurn != "" && s.attached && transport != null) {
			try call("turn/interrupt", {threadId: s.record.thread, turnId: activeTurn}, function(_) {}) catch (_:Dynamic) {}
		}
		var changed = s.attached || s.busy || wasRecovering || s.requests.keys().hasNext() || s.record.turn != null
			|| s.record.state != "disconnected";
		s.attached = false;
		s.busy = false;
		s.steeringInFlight = false;
		s.inputs.pause();
		s.requests.clear();
		s.reconnectAt = 0;
		s.reconnectAttempts = 0;
		// Keep reconnectBlocked=true so unarchiving while another session holds the shared proxy leaves this session stopped until explicit connect.
		s.reconnectBlocked = true;
		s.error = null;
		s.record.turn = null;
		if (s.record.state != "disconnected") s.record.state = "disconnected";
		if (changed) {
			try save(s) catch (_:Dynamic) {}
			AgentViewChanges.mark(s.record.id);
		}
		var currentGroups = groupList == null ? groups() : groupList;
		var anyActive = false;
		for (other in sessions) if (!isArchived(other, currentGroups)) { anyActive = true; break; }
		if (!anyActive) {
			opened = false;
			connectionGeneration++;
			recoveringSession = null;
			if (starter != null) { processes.release(starter); starter = null; }
			if (transport != null) { var t = transport; transport = null; t.close("All sessions archived"); }
			if (proxy != null) { processes.release(proxy); proxy = null; }
			if (phase != "stopped") { phase = "stopped"; recoveryStatusMode = -1; }
		} else if (wasRecovering && phase == "ready") {
			reconcileNextSession();
			updateRecoveryStatus();
		}
	}

	public function enforceArchived(groupList:Array<WorkspaceGroup>):Void {
		for (s in sessions) if (isArchived(s, groupList)) releaseForArchive(s, groupList);
	}

	function hasRecoverableSessions():Bool {
		var currentGroups = groups();
		for (s in sessions)
			if (s.record.thread != "" && !s.attached && !s.reconnectBlocked && !isArchived(s, currentGroups)) return true;
		return false;
	}

	function isPermanentProviderError(reason:String):Bool {
		var lower = reason == null ? "" : reason.toLowerCase();
		return lower.indexOf("unsupported codex") >= 0 || lower.indexOf("authentication") >= 0
			|| lower.indexOf("unauthorized") >= 0 || lower.indexOf("invalid api key") >= 0
			|| lower.indexOf("not logged in") >= 0 || lower.indexOf("login required") >= 0
			|| lower.indexOf("forbidden") >= 0 || lower.indexOf("permission denied") >= 0
			|| lower.indexOf("method not found") >= 0 || lower.indexOf("unknown method") >= 0
			|| lower.indexOf("method not supported") >= 0 || lower.indexOf("unsupported protocol version") >= 0;
	}

	function isPermanentSessionError(reason:String):Bool {
		var lower = reason == null ? "" : reason.toLowerCase();
		return lower.indexOf("thread directory does not match") >= 0 || lower.indexOf("thread not found") >= 0
			|| lower.indexOf("unknown thread") >= 0 || lower.indexOf("not found") >= 0
			|| lower.indexOf("unauthorized") >= 0 || lower.indexOf("authentication") >= 0
			|| lower.indexOf("invalid api key") >= 0 || lower.indexOf("forbidden") >= 0
			|| lower.indexOf("unsupported codex") >= 0 || lower.indexOf("active writer") >= 0
			|| lower.indexOf("method not found") >= 0 || lower.indexOf("unknown method") >= 0
			|| lower.indexOf("method not supported") >= 0 || lower.indexOf("unsupported protocol version") >= 0;
	}

	function updateRecoveryStatus():Void {
		if (phase != "ready") return;
		var retrying = false, blocked = false, currentGroups = groups();
		for (s in sessions) if (s.record.thread != "" && !s.attached && !isArchived(s, currentGroups)) {
			if (s.reconnectBlocked) blocked = true; else retrying = true;
		}
		var mode = retrying ? 2 : blocked ? 1 : 0;
		if (mode == recoveryStatusMode && cliVersion == recoveryCliVersion && serverVersion == recoveryServerVersion) return;
		recoveryStatusMode = mode;
		recoveryCliVersion = cliVersion;
		recoveryServerVersion = serverVersion;
		var prefix = mode == 2 ? "Reconnecting Codex sessions" : mode == 1 ? "Codex connected; some sessions need attention" : "Codex connected";
		status = prefix + " (" + cliVersion + "; " + serverVersion + ")";
	}

	function withVersions(reason:String):String
		return reason + " (" + cliVersion + "; " + serverVersion + ")";

	function scheduleConnectionRetry():Void {
		if (startupBlocked) return;
		retryAt = clock() + retryDelay * 1000 * (0.8 + Math.random() * 0.4);
		retryDelay = Math.min(30, retryDelay * 2);
	}

	function failStartup(reason:String, permanent:Bool = false):Void {
		phase = "failed";
		recoveryStatusMode = -1;
		status = withVersions(reason);
		if (permanent || isPermanentProviderError(reason)) {
			startupBlocked = true;
			var currentGroups = groups();
			for (s in sessions) if (s.record.thread != "" && !isArchived(s, currentGroups)) {
				s.attached = false;
				s.busy = false;
				s.reconnectBlocked = true;
				s.record.state = "reconnect-failed";
				s.error = reason;
				AgentViewChanges.mark(s.record.id);
			}
		} else scheduleConnectionRetry();
	}

	function start(manual:Bool = false):Void {
		opened = true;
		if (manual) startupBlocked = false;
		if ((phase != "stopped" && phase != "failed") || startupBlocked)
			return;
		connectionGeneration++;
		retryAt = 0;
		var currentGroups = groups();
		for (s in sessions) if (s.record.thread != "" && !s.attached && !s.reconnectBlocked && !isArchived(s, currentGroups)) {
			s.record.state = "reconnecting";
			s.error = null;
			AgentViewChanges.mark(s.record.id);
		}
		try {
			starter = processes.start(executable, commandPrefix.concat(["--version"]), directories.root);
			output = "";
			phase = "version";
			recoveryStatusMode = -1;
			deadline = clock() + 15000;
			status = "Checking Codex version";
		} catch (e:Dynamic) {
			failStartup(Std.string(e));
		}
	}

	public function poll():Void {
		if (starter != null) {
			var process = starter;
			output += process.readStdout() + process.readStderr();
			if (output.length > 4096 || clock() >= deadline) {
				processes.release(process);
				starter = null;
				failStartup("Codex startup timed out");
				return;
			}
			if (process.exited()) {
				var exit = process.exitStatus();
				processes.release(process);
				starter = null;
				if (exit != 0) {
					failStartup("Codex startup failed" + (StringTools.trim(output) == "" ? "" : ": " + StringTools.trim(output)));
					return;
				}
				if (phase == "version") {
					var versionParts = StringTools.trim(output).split(" ");
					cliVersion = versionParts.length > 1 ? versionParts[1] : StringTools.trim(output);
					try {
						var daemonEnv:Null<Map<String, String>> = null;
						var daemonBundle = harnessBundle;
						if (daemonBundle != null) {
							daemonEnv = new Map<String, String>();
							daemonBundle.prependPathEnv(daemonEnv);
						}
						starter = processes.start(executable, commandPrefix.concat(["app-server", "daemon", "start"]), directories.root, daemonEnv);
						phase = "daemon";
						output = "";
						deadline = clock() + 15000;
						status = "Starting shared Codex daemon";
					} catch (e:Dynamic) {
						failStartup(Std.string(e));
					}
				} else {
					try {
						if (bridge == null) throw "Codex WebSocket proxy bridge is not configured";
						var python = Sys.systemName() == "Windows" ? "python" : "python3";
						var proxyEnv:Null<Map<String, String>> = null;
						if (workspaceId != null && workspaceId != "") {
							proxyEnv = new Map<String, String>();
							proxyEnv.set("EXOSUIT_WORKSPACE_ID", workspaceId);
							proxyEnv.set("EXOSUIT_SESSION_KIND", "agent");
							var exohostHome = Sys.getEnv("EXOSUIT_EXOHOST_HOME");
							if (exohostHome != null && exohostHome != "") proxyEnv.set("EXOSUIT_EXOHOST_HOME", exohostHome);
						}
						var proxyBundle = harnessBundle;
						if (proxyBundle != null) {
							if (proxyEnv == null) proxyEnv = new Map<String, String>();
							proxyBundle.prependPathEnv(proxyEnv);
						}
						proxy = processes.start(python, [bridge, executable].concat(commandPrefix), directories.root, proxyEnv);
						var connection = new AgentJsonTransport(proxy, "Codex", 6 * 1024 * 1024, 8 * 1024 * 1024);
						transport = connection;
						phase = "initializing";
						status = "Initializing Codex";
						connection.notification = notify;
						connection.serverRequest = approval;
						connection.request("initialize",
							{clientInfo: {name: "exosuit", title: "Exosuit", version: "1"}, capabilities: {experimentalApi: false}}, clock(), function(r) {
								if (transport != connection)
									return;
								if (r.error != null) {
									connection.close(r.error);
									return;
								}
								var agent = string(r.result, "userAgent");
								var agentParts = StringTools.trim(agent).split(" ");
								serverVersion = agentParts.length == 0 || agentParts[0] == "" ? "unknown server" : agentParts[0];
								if (!connection.send({method: "initialized"})) {
									connection.close("Codex initialization queue failed");
									return;
								}
								phase = "ready";
								connectedAt = clock();
								retryAt = 0;
								recoveryStatusMode = 0;
								recoveryCliVersion = cliVersion;
								recoveryServerVersion = serverVersion;
								status = "Codex connected (" + cliVersion + "; " + serverVersion + ")";
						});
					} catch (e:Dynamic) {
						disconnect(Std.string(e));
					}
				}
			}
		}
		var current = transport;
		if (current != null) {
			current.poll(clock());
			if (current.failure != null)
				disconnect(current.failure);
		}
		if (opened && (phase == "stopped" || phase == "failed") && !startupBlocked && hasRecoverableSessions() && clock() >= retryAt)
			start();
		if (phase == "ready") {
			var currentGroups = groups();
			if(!storageFailed && !nativeNamingUnsupported) for(s in sessions) if(!isArchived(s, currentGroups) && names(s).poll()) break;
			reconcileNextSession();
			for (s in sessions) if (!isArchived(s, currentGroups)) drain(s);
			updateRecoveryStatus();
		}
	}

	function disconnect(reason:String):Void {
		connectionGeneration++;
		recoveringSession = null;
		if (connectedAt > 0 && clock() - connectedAt >= 60000) retryDelay = 1;
		connectedAt = 0;
		var current = transport;
		transport = null;
		if (current != null)
			current.close(reason);
		if (proxy != null) {
			processes.release(proxy);
			proxy = null;
		}
		phase = "failed";
		recoveryStatusMode = -1;
		status = withVersions(reason);
		var permanent = isPermanentProviderError(reason);
		if (permanent) startupBlocked = true;
		else scheduleConnectionRetry();
		var currentGroups = groups();
		for (s in sessions) {
			s.attached = false;
			s.busy = false;
			s.steeringInFlight = false;
			s.inputs.pause();
			s.requests.clear();
			if (isArchived(s, currentGroups)) continue;
			s.error = reason;
			if (s.record.thread != "") {
				if (permanent) {
					s.reconnectBlocked = true;
					s.record.state = "reconnect-failed";
				} else if (!s.reconnectBlocked) s.record.state = "disconnected";
			}
			AgentViewChanges.mark(s.record.id);
		}
	}

	function scheduleSessionRetry(s:Session):Void {
		s.reconnectAttempts++;
		s.reconnectAt = clock() + retrySeconds(s.reconnectAttempts) * 1000;
	}

	function reconcileNextSession():Void {
		if (phase != "ready" || recoveringSession != null) return;
		var s:Null<Session> = null, currentGroups = groups();
		for (candidate in sessions)
			if (candidate.record.thread != "" && !candidate.attached && !candidate.busy && !candidate.reconnectBlocked
				&& !isArchived(candidate, currentGroups) && clock() >= candidate.reconnectAt)
				if (s == null || Reflect.compare(candidate.record.id, s.record.id) < 0) s = candidate;
		if (s == null) return;
		var generation = connectionGeneration;
		recoveringSession = s;
		s.busy = true;
		s.record.state = "reconnecting";
		s.error = null;
		AgentViewChanges.mark(s.record.id);
		loadThread(s, function(r) {
			if (generation != connectionGeneration) return;
			if (recoveringSession == s) recoveringSession = null;
			if (isArchived(s)) return;
			s.busy = false;
			if (r.error != null) {
				s.attached = false;
				s.error = r.error;
				if (isPermanentSessionError(r.error)) {
					s.reconnectBlocked = true;
					s.record.state = "reconnect-failed";
				} else {
					s.record.state = "disconnected";
					scheduleSessionRetry(s);
				}
			} else {
				s.reconnectAttempts = 0;
				s.reconnectAt = 0;
				s.reconnectBlocked = false;
			}
			AgentViewChanges.mark(s.record.id);
			updateRecoveryStatus();
		});
	}

	function call(method:String, params:Dynamic, done:JsonRpcResponse->Void, ?onReject:String->Void):Void {
		var c = transport;
		if (c == null || phase != "ready") {
			done(new JsonRpcResponse(null, status));
			return;
		}
		c.request(method, params, clock(), done, onReject);
	}

	static function string(v:Dynamic, key:String):String {
		var x = v == null ? null : Reflect.field(v, key);
		if (Std.isOfType(x, String) && Std.string(x).length > 8192)
			throw "Codex field exceeds bound";
		return Std.isOfType(x, String) ? x : "";
	}

	function threadSession(thread:String, includeArchived:Bool = false):Null<Session> {
		if (thread == "") return null;
		var currentGroups = includeArchived ? null : groups();
		for (s in sessions)
			if (s.record.thread == thread && (includeArchived || !isArchived(s, currentGroups)))
				return s;
		return null;
	}

	function approval(id:Dynamic, method:String, params:Dynamic):Void {
		var s = threadSession(string(params, "threadId"));
  // The shared server may route requests for other clients. Never answer those.
  if(s==null) return;
  s.eventRevision++;
		if (s.requests.keys().hasNext() && requestCount(s) >= 16) {
			if (transport != null)
				transport.close("Too many Codex approval requests");
			return;
		}
		var key = instance + "-" + (++serial);
		var raw = Json.stringify(params);
		var detail = raw.length > 2048 ? raw : requestDetail(method, params);
		var reviewable = raw.length <= 2048 && detail.length <= 2048;
		var questions:Array<String> = [];
		if (method == "item/tool/requestUserInput") {
			var data:Array<Dynamic> = Reflect.field(params, "questions");
			if (data != null && data.length <= 16)
				for (q in data)
					questions.push(string(q, "id"));
		}
		if (detail.length > 2048)
			detail = detail.substring(0, 2048) + "…";
		s.requests.set(key, {
			wireId: id,
			method: method,
			detail: detail,
			reviewable: reviewable,
			questions: questions,
			structured: reviewable && method == "item/tool/requestUserInput" ? StructuredQuestions.project("codex", params) : null
		});
		s.record.state = "needs-attention";
		append(s, "\n" + method + "\n" + detail + "\n");
	}

	/** Keep decision data visible without transport identity clutter. */
	static function requestDetail(method:String, params:Dynamic):String {
		var parts:Array<String> = [];
		var fields = Reflect.fields(params);
		fields.sort(Reflect.compare);
		for (field in fields) {
			if (field == "threadId" || field == "turnId" || field == "itemId") continue;
			var value = Reflect.field(params, field);
			if (field == "questions" && method == "item/tool/requestUserInput") {
				var questions:Array<Dynamic> = value;
				if (questions != null) for (question in questions) {
					parts.push(string(question, "id") + " — " + string(question, "header") + "\n" + string(question, "question"));
					var options:Array<Dynamic> = Reflect.field(question, "options");
					if (options != null) for (option in options)
						parts.push(string(option, "label") + ": " + string(option, "description"));
					// Unknown question attributes remain visible, including input/privacy flags.
					for (key in Reflect.fields(question))
						if (key != "id" && key != "header" && key != "question" && key != "options")
							parts.push(key + ": " + Json.stringify(Reflect.field(question, key)));
				}
			} else {
				var label = field == "cwd" ? "Working directory" : field == "command" ? "Command" : field == "reason" ? "Reason" : field;
				parts.push(label + ": " + (Std.isOfType(value, String) ? Std.string(value) : Json.stringify(value, null, "  ")));
			}
		}
		return parts.join("\n");
	}

	function requestCount(s:Session):Int {
		var n = 0;
		for (_ in s.requests)
			n++;
		return n;
	}

	function notify(method:String, params:Dynamic):Void {
		if (method == "serverRequest/resolved") {
			var idJson = Json.stringify(Reflect.field(params, "requestId"));
			for (s in sessions) {
				var resolved:Null<Array<String>> = null;
				for (key => r in s.requests)
					if (Json.stringify(r.wireId) == idJson) {
						if (resolved == null) resolved = [];
						resolved.push(key);
					}
				if (resolved != null) {
					for (key in resolved) s.requests.remove(key);
					AgentViewChanges.mark(s.record.id);
				}
			}
			return;
		}
		var s = threadSession(string(params, "threadId"));
		if (s == null) {
			var t = Reflect.field(params, "thread");
			s = threadSession(string(t, "id"));
		}
		if (s == null)
			return;
		AgentViewChanges.mark(s.record.id);
		if (method == "thread/name/updated") {
			var name:Dynamic=Reflect.field(params,"threadName");
			if(name==null || Std.isOfType(name,String) && Std.string(name).length<=2048) names(s).observeExternal(name);
			return;
		}
		if (method == "turn/started") {
			s.eventRevision++;
			var t = Reflect.field(params, "turn");
			s.record.turn = string(t, "id");
			s.record.state = "working";
		} else if (method == "turn/completed") {
			var t = Reflect.field(params, "turn");
			if (s.record.turn != null && string(t, "id") != s.record.turn)
				return;
			s.eventRevision++;
			s.record.turn = null;
			var state = string(t, "status");
			if (state != "completed" && state != "failed" && state != "interrupted")
				throw "Invalid completed Codex turn";
			s.conversation.finish(string(t, "id"), state);
			s.record.state = state;
			s.requests.clear();
			s.busy = false;
			if (state != "completed" && s.inputs.pending().length > 0) s.record.queuePaused = true;
			save(s);
			if (state == "completed") drain(s);
		} else if (method == "thread/status/changed") {
			s.eventRevision++;
			var state = Reflect.field(params, "status");
			var type = string(state, "type");
			if (type == "active")
				s.record.state = s.requests.keys().hasNext() ? "needs-attention" : "working";
			else if (type == "idle" && s.record.turn == null)
				s.record.state = "idle";
		} else if (method == "item/agentMessage/delta" || method == "item/plan/delta" || method == "item/commandExecution/outputDelta") {
			var kind=method == "item/agentMessage/delta" ? "agentMessage" : method == "item/plan/delta" ? "plan" : "commandExecution";
			s.conversation.delta(string(params, "turnId"), string(params, "itemId"), kind, string(params, "delta"));
			append(s, string(params, "delta"));
		} else if (method == "item/completed" || method == "item/started" || method == "error") {
			if (method != "error") s.conversation.put(string(params, "turnId"), Reflect.field(params, "item"), method == "item/completed");
			var text = Json.stringify(params);
			append(s, "\n" + method + "\n" + (text.length > 4096 ? text.substring(0, 4096) + "…" : text) + "\n");
		}
	}

	function directory(group:String):Null<String>
		return directories.forGroup(groups(), group);

	/** Metadata reads require loaded threads on some supported servers. The
	 * directory-filtered catalog also exposes persisted threads without loading history. */
	function readThreadMetadata(s:Session, done:JsonRpcResponse->Void):Void {
		var generation = connectionGeneration;
		function page(cursor:Null<String>, count:Int):Void {
			call("thread/list", {cwd: s.record.cwd, limit: 32, cursor: cursor, archived: false}, function(r) {
				if (generation != connectionGeneration) { done(new JsonRpcResponse(null, "Codex connection changed")); return; }
				if (r.error != null) { done(r); return; }
				var data:Array<Dynamic> = Reflect.field(r.result, "data");
				if (data == null || data.length > 32) { done(new JsonRpcResponse(null, "Invalid thread metadata catalog")); return; }
				for (thread in data) if (string(thread, "id") == s.record.thread) {
					done(new JsonRpcResponse({thread: thread}, null)); return;
				}
				var next = string(r.result, "nextCursor");
				if (next == "" || count >= 8) { done(new JsonRpcResponse(null, "Thread not found in this workspace's bounded metadata catalog")); return; }
				if (next == cursor || next.length > 2048) { done(new JsonRpcResponse(null, "Invalid thread metadata cursor")); return; }
				page(next, count + 1);
			});
		}
		call("thread/read", {threadId: s.record.thread, includeTurns: false}, function(r) {
			if (generation != connectionGeneration) { done(new JsonRpcResponse(null, "Codex connection changed")); return; }
			if (r.error != null && r.error.toLowerCase().indexOf("thread not loaded") >= 0) page(null, 1);
			else done(r);
		});
	}

	function loadThread(s:Session, done:JsonRpcResponse->Void):Void {
		var generation = connectionGeneration;
		var eventRevision = s.eventRevision;
		var restoredActive = false;
		var restoredTurn:Null<String> = null;
		function stale():Bool return generation != connectionGeneration || isArchived(s);
		function connectionChanged():Void done(new JsonRpcResponse(null, "Codex connection changed during session recovery"));
		// Read metadata first: no thread from another project is resumed or policy-mutated.
		readThreadMetadata(s, function(r) {
			if (stale()) { connectionChanged(); return; }
			if (r.error != null) {
				done(r);
				return;
			}
			var t = Reflect.field(r.result, "thread"), cwd = string(t, "cwd");
			if (directories.resolve(cwd) != s.record.cwd) {
				done(new JsonRpcResponse(null, "Thread directory does not match this resource"));
				return;
			}
			call("thread/resume", {threadId: s.record.thread, excludeTurns: true}, function(resumed) {
				if (stale()) { connectionChanged(); return; }
				if (resumed.error == null) {
					if (s.record.sandboxPolicy == null)
						s.record.sandboxPolicy = CodexPermissions.sandboxType(Reflect.field(resumed.result, "sandbox"));
					if (s.record.approvalPolicy == null)
						s.record.approvalPolicy = CodexPermissions.approvalType(Reflect.field(resumed.result, "approvalPolicy"));
					if (s.record.permissionProfile == null)
						s.record.permissionProfile = CodexPermissions.profileFor(s.record.sandboxPolicy, s.record.approvalPolicy);
					save(s);
					// Active turns are discovered from status; no prompt is replayed.
					var thread = Reflect.field(resumed.result, "thread"),
						state = Reflect.field(thread, "status");
					if (valid(string(thread, "model"), 256)) s.currentModel = string(thread, "model");
					var reasoningEffort = string(thread, "reasoningEffort");
					s.currentEffort = reasoningEffort == "" ? null : reasoningEffort;
					restoredActive = string(state, "type") == "active";
					append(s, "\nReattached to Codex thread " + s.record.thread + "\n");
					call("thread/turns/list", {
						threadId: s.record.thread,
						limit: 1,
						sortDirection: "desc",
						itemsView: "summary"
					}, function(turns) {
						if (stale()) { connectionChanged(); return; }
						if (turns.error != null) {
							done(turns);
							return;
						}
						var data:Array<Dynamic> = Reflect.field(turns.result, "data");
						if (data != null && data.length > 0 && string(data[0], "status") == "inProgress") {
							restoredTurn = string(data[0], "id");
						}
						var historyBaseline = s.conversation.historyBaseline();
						call("thread/items/list", {threadId:s.record.thread,limit:8,sortDirection:"desc"}, function(items) {
							if(stale() || sessions.get(s.record.id)!=s) {connectionChanged();return;}
							if(items.error != null) {done(items);return;}
							var data:Dynamic=Reflect.field(items.result,"data"), next=string(items.result,"nextCursor");
							if(!Std.isOfType(data,Array) || (cast data:Array<Dynamic>).length>8 || (next!="" && CodexHistoryPages.cursor(s.conversation.epoch(),next)==null)) {
								done(new JsonRpcResponse(null,"Invalid conversation history page"));return;
							}
							var historyTurn=s.eventRevision==eventRevision ? restoredTurn : s.record.turn;
							s.conversation.history(cast data,historyTurn,historyBaseline);
							s.historyPages.reset(next);
							s.attached=true;s.error=null;
							if(s.eventRevision==eventRevision) {s.record.turn=restoredTurn;s.record.state=restoredTurn!=null || restoredActive ? "working" : "idle";}
							save(s);done(resumed);
						});
					});
					return;
				}
				done(resumed);
			});
		});
	}

	public function driverKind():String return "codex";
	public function summary():String return status;
	public function owns(id:String):Bool return sessions.exists(id);
	public function records():Array<AgentRecord> return [for (s in sessions) shown(s)];

	/** The record for display; a broken row without a usable folder shows the workspace root, the stored record is untouched. */
	function shown(s:Session):AgentRecord {
		var r = copy(s.record);
		if (s.reconnectBlocked && (!valid(r.cwd, 1024) || !WorkspaceDirectories.persisted(r.cwd))) r.cwd = directories.root;
		return r;
	}

	public function requestCounts():Map<String, Int> {
		var counts = new Map<String, Int>();
		for (id => s in sessions) {
			var waiting = 0;
			for (_ in s.requests) waiting++;
			if (waiting > 0) counts.set(id, waiting);
		}
		return counts;
	}

	public function modelCatalog(q:AgentModelsQuery, ctx:RpcContext<AgentModelsPage>):Void {
		if (storageFailed) {
			ctx.fail(Remote("storage_unavailable", "Agent storage requires recovery", false));
			return;
		}
		if (q.cursor != null && !valid(q.cursor, 2048)) {
			ctx.fail(Remote("invalid_cursor", "Invalid model catalog cursor", false));
			return;
		}
		if (phase != "ready") {
			start(true);
			ctx.fail(Remote("provider_starting", status, false));
			return;
		}
		call("model/list", {limit: 32, includeHidden: false, cursor: q.cursor}, function(r) {
			if (r.error != null) {
				ctx.fail(Remote("provider_error", r.error, false));
				return;
			}
			var data:Dynamic = Reflect.field(r.result, "data");
			if (!Std.isOfType(data, Array) || (cast data:Array<Dynamic>).length > 32) {
				ctx.fail(Remote("provider_error", "Invalid model catalog", false));
				return;
			}
			var page:Array<AgentModel> = [];
			for (entry in (cast data:Array<Dynamic>)) {
				if (Reflect.field(entry, "hidden") == true) continue;
				var model = string(entry, "model"), name = string(entry, "displayName");
				if (!valid(model, 256) || !valid(name, 256)) {
					ctx.fail(Remote("provider_error", "Invalid model catalog entry", false));
					return;
				}
				page.push({model: model, name: name, defaultEffort: null, supportedEfforts: null});
			}
			var next = string(r.result, "nextCursor");
			if (next.length > 2048) {
				ctx.fail(Remote("provider_error", "Invalid model catalog cursor", false));
				return;
			}
			ctx.respond({models: page, next: next == "" ? null : next});
		});
	}

	public function discover(q:AgentDiscoveryQuery, ctx:RpcContext<AgentDiscovery>):Void {
		if (storageFailed) {
			ctx.fail(Remote("storage_unavailable", "Agent storage requires recovery", false));
			return;
		}
		var cwd = directory(q.group);
		if (cwd == null || (q.cursor != null && q.cursor.length > 2048)) {
			ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid thread discovery directory or cursor", false));
			return;
		}
		if (phase != "ready") {
			start(true);
			ctx.fail(Remote("provider_starting", status, false));
			return;
		}
		call("thread/list", {
			cwd: cwd,
			limit: 6,
			cursor: q.cursor,
			archived: false
		}, function(r) {
			if (r.error != null) {
				ctx.fail(Remote("provider_error", r.error, false));
				return;
			}
			var data:Array<Dynamic> = Reflect.field(r.result, "data");
			if (data == null || data.length > 6) {
				ctx.fail(Remote("provider_error", "Invalid Codex discovery page", false));
				return;
			}
			var threads:Array<AgentThread> = [];
			for (t in data) {
				var id = string(t, "id"),
					path = directories.resolve(string(t, "cwd"));
				if (!valid(id, 128) || path != cwd)
					continue;
				var title = string(t, "name");
				if (title == "")
					title = string(t, "preview");
				threads.push({id: id, cwd: cwd, title: title.length > 256 ? title.substring(0, 256) : title});
			}
			var next:Null<String> = Reflect.field(r.result, "nextCursor");
			if (next != null && next.length > 2048) {
				ctx.fail(Remote("provider_error", "Invalid Codex discovery cursor", false));
				return;
			}
			ctx.respond({threads: threads, next: next});
		});
	}

	public function create(q:AgentCreate, ctx:RpcContext<AgentRecord>):Void {
		if (storageFailed) {
			ctx.fail(Remote("storage_unavailable", "Agent storage requires recovery", false));
			return;
		}
		if (!valid(q.id, 128) || !valid(q.name, 256) || (q.thread != null && !valid(q.thread, 128))) {
			ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Invalid agent identity", false));
			return;
		}
		var groupList = groups();
		if (workspace.service.WorkspaceArchive.isGroupArchived(q.group, groupList)) {
			ctx.fail(Remote(WorkspaceErrorCodes.GROUP_ARCHIVED, "Group is archived; unarchive it first", false));
			return;
		}
		var cwd = directories.forAgent(groupList, q.group, q.directory, error -> ctx.fail(error));
		if (cwd == null) return;
		var previous = sessions.get(q.id);
		if (previous != null) {
			if (previous.record.group != q.group
				|| previous.record.name != q.name
				|| directories.differs(q.directory, previous.record.cwd)
				|| (q.thread != null && previous.record.thread != q.thread)) {
				ctx.fail(Remote("conflict", "Agent id already belongs to another resource", false));
				return;
			}
			ctx.respond(copy(previous.record));
			return;
		}
		if (sessionsCount() >= 32) {
			ctx.fail(Remote("limit", "Agent catalog is full", false));
			return;
		}
		if (q.thread != null && threadSession(q.thread, true) != null) {
			ctx.fail(Remote("conflict", "Thread already attached", false));
			return;
		}
		var defaultModel:Null<String> = null;
		var defaultEffort:Null<String> = null;
		var permissionProfile:Null<CodexPermissionProfile> = null;
		if (q.thread == null) {
			if (q.defaultModel != null && StringTools.trim(q.defaultModel).length > 0) {
				defaultModel = StringTools.trim(q.defaultModel);
				if (!valid(defaultModel, 256)) {
					ctx.fail(Remote("invalid_model", "Default Codex model must be a model ID of at most 256 characters", false));
					return;
				}
			}
			if (q.defaultEffort != null) {
				defaultEffort = q.defaultEffort;
				if (!effortSupported(defaultEffort, defaultModel)) {
					ctx.fail(Remote("invalid_effort", "Choose an effort supported by the selected Codex model", false));
					return;
				}
			}
			var profileId = q.permissionProfile == null ? "workspace-write" : q.permissionProfile;
			permissionProfile = CodexPermissions.find(profileId);
			if (permissionProfile == null) {
				ctx.fail(Remote("invalid_permissions", "Choose a supported default Codex permission preset", false));
				return;
			}
		}
		if (phase != "ready") {
			start(true);
			ctx.fail(Remote("provider_starting", status + "; retry when connected", false));
			return;
		}
		var createdRecord:AgentRecord = {
			id: q.id,
			provider: "codex",
			name: q.name,
			group: q.group,
			cwd: cwd,
			thread: q.thread == null ? "" : q.thread,
			state: "creating",
			turn: null,
			workspaceRoot: directories.root,
			sandboxPolicy: permissionProfile == null ? null : permissionProfile.sandboxPolicy,
			approvalPolicy: permissionProfile == null ? null : permissionProfile.approvalPolicy,
			permissionProfile: permissionProfile == null ? null : permissionProfile.id,
			preferredModel: defaultModel,
			preferredEffort: defaultEffort,
			nameMetadata:{source:"native",nativeName:null},
			parentRef: q.parentRef,
			notifyParent: q.notifyParent
		};
		var s:Session = {
			record: createdRecord,
			activity: "",
			conversation: new CodexConversation(imageFor(q.id), q.id),
			historyPages: new CodexHistoryPages(imageFor(q.id)),
			error: null,
			attached: false,
			busy: true,
			requests: [],
			currentModel: null,
			currentEffort: null,
			reconnectAttempts: 0,
			reconnectAt: 0,
			reconnectBlocked: false,
			eventRevision: 0,
			inputs: new AgentInputQueue(createdRecord, "codex"),
			steeringInFlight: false
		};
		// Reserve before the side effect. Ambiguous create is retained, never retried as new.
		try
			save(s)
		catch (_:Dynamic) {
			ctx.fail(Remote("storage_unavailable", "Agent reservation failed", false));
			return;
		}
		sessions.set(q.id, s);
		function complete(r:JsonRpcResponse):Void {
			s.busy = false;
			if (r.error != null) {
				s.error = r.error;
				if (s.record.thread == "") s.record.state = "uncertain";
				else if (isPermanentSessionError(r.error)) {
					s.reconnectBlocked = true;
					s.record.state = "reconnect-failed";
				} else {
					s.record.state = "disconnected";
					scheduleSessionRetry(s);
				}
				try
					save(s)
				catch (_:Dynamic) {
					AgentViewChanges.mark(s.record.id);
				}
				ctx.fail(Remote("provider_error", r.error, true));
				return;
			}
			var thread = Reflect.field(r.result, "thread"),
				id = string(thread, "id");
			if (!valid(id, 128)) {
				s.error = "Invalid Codex thread response";
				s.record.state = "uncertain";
				AgentViewChanges.mark(s.record.id);
				ctx.fail(Remote("provider_error", s.error, true));
				return;
			}
			s.record.thread = id;
			if (valid(string(thread, "model"), 256)) s.currentModel = string(thread, "model");
			var reasoningEffort = string(thread, "reasoningEffort");
			s.currentEffort = reasoningEffort == "" ? null : reasoningEffort;
			s.attached = true;
			if (q.thread == null)
				s.record.state = "idle";
			try
				save(s)
			catch (_:Dynamic) {
				AgentViewChanges.mark(s.record.id);
				ctx.fail(Remote("storage_unavailable", "Codex thread created but resource storage failed", true));
				return;
			}
			ctx.respond(copy(s.record));
		}
		if (q.thread == null) {
			var startProfile = permissionProfile;
			if (startProfile == null) {
				ctx.fail(Remote("invalid_permissions", "Missing Codex permission preset", false));
				return;
			}
			var threadParams:Dynamic = {
				cwd: cwd,
				sandbox: startProfile.threadSandbox,
				approvalPolicy: startProfile.approvalPolicy
			};
			var bundle = harnessBundle;
			if (bundle != null) {
				var launchOpts = bundle.forChat("codex", workspaceId, q.id);
				if (launchOpts.developerInstructions != null)
					Reflect.setField(threadParams, "developerInstructions", launchOpts.developerInstructions);
			}
			call("thread/start", threadParams, complete);
		} else
			loadThread(s, complete);
	}

	public function action(q:AgentAction, ctx:RpcContext<AgentView>):Void actionWithImages(q, ctx, []);

	public function actionWithImages(q:AgentAction, ctx:RpcContext<AgentView>, imagePaths:Array<String>, ?pinImages:String->Bool, ?unpinImages:Void->Void):Void {
		if (storageFailed) {
			ctx.fail(Remote("storage_unavailable", "Agent storage requires recovery", false));
			return;
		}
		var s = sessions.get(q.id);
		if (s == null) {
			ctx.fail(Remote("unknown_agent", "Unknown agent", false));
			return;
		}
		if(q.action == "inspect-name" || q.action == "rename-native") {
			if(!nativeNamingSupported()) {ctx.fail(Remote("unsupported_operation", "This Codex version does not support native naming. Use Rename in Workbench or update Codex.", false));return;}
			var sync=names(s);
			if(q.action == "inspect-name") sync.inspect(function() ctx.respond(view(s)),function(problem) ctx.fail(problem));
			else if(q.request==null) ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Reopen Rename before saving", false));
			else sync.rename(q.request,q.expectedNativeName,q.text,function() ctx.respond(view(s)),function(problem) ctx.fail(problem));
			return;
		}
		if (q.action == "read") {
			// The first read of a saved session starts Codex, which then reconnects every saved session.
			if (!s.attached && !isArchived(s)) opened = true;
			if(q.after != null && CodexHistoryPages.isNative(q.after)) {nativeHistory(s,q.after,ctx);return;}
			var before:Null<Int> = null;
			if (q.after != null) {
				before = s.conversation.cursorOffset(q.after);
				if (before == null) {
					ctx.fail(Remote("invalid_cursor", "Activity history changed while loading. Refreshing activity.", false));
					return;
				}
			}
			ctx.respond(view(s, before));
			return;
		}
		if (q.action == "archive" || q.action == "unarchive") {
			var wantArchived = q.action == "archive";
			try {
				AgentMetadata.setArchived(s.record, wantArchived, function() save(s));
			} catch (_:Dynamic) {
				storageFailed = true;
				ctx.fail(Remote("storage_unavailable", "Session archive state could not be saved", false));
				return;
			}
			if (wantArchived || isArchived(s)) releaseForArchive(s);
			else s.reconnectBlocked = true;
			AgentViewChanges.mark(s.record.id);
			ctx.respond(view(s));
			return;
		}
		if (q.action == "move" || q.action == "rename") {
			try {
				var error = q.action == "move"
					? AgentMetadata.move(s.record, q.request, q.text, groups(), function() save(s), q.order, q.parentRef)
					: AgentMetadata.rename(s.record, q.request, q.text, function() save(s));
				if (error != null) {
					ctx.fail(Remote(error, "Session metadata changed or the new name or destination is invalid", false));
					return;
				}
			} catch (_:Dynamic) {
				storageFailed = true;
				ctx.fail(Remote("storage_unavailable", "Session metadata could not be saved", false));
				return;
			}
			if (q.action == "move" && isArchived(s)) releaseForArchive(s);
			ctx.respond(view(s));
			return;
		}
		if (q.action == "delete") {
			if (s.busy || s.steeringInFlight || s.record.state == "working" || s.record.state == "needs-attention" || s.inputs.pending().length > 0) {
				ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Wait for this Codex turn to finish and remove pending inputs before removing its Workbench leaf", false));
				return;
			}
			var result = view(s);
			try {
				if (persistence != null) persistence.removeAgent(q.id);
			} catch (_:Dynamic) {
				storageFailed = true;
				ctx.fail(Remote("storage_unavailable", "Agent leaf could not be removed from storage", false));
				return;
			}
			var sync=nameSync.get(q.id);if(sync!=null) sync.dispose();nameSync.remove(q.id);
			sessions.remove(q.id);
			AgentViewChanges.forget(q.id);
			ctx.respond(result);
			return;
		}
		if (isArchived(s)) {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first", false));
			return;
		}
		if (q.action == "models") {
                if (q.request != null && (q.request != modelsNext || models == null || models.length >= 128)) {
                    ctx.fail(Remote("invalid_cursor", "Refresh the model catalog", false));
                    return;
                }
                call("model/list", {limit: 32, includeHidden: false, cursor: q.request}, function(r) {
                    if (r.error != null) {
                        ctx.fail(Remote("provider_error", r.error, false));
                        return;
                    }
                    var data:Dynamic = Reflect.field(r.result, "data");
                    if (!Std.isOfType(data, Array) || (cast data:Array<Dynamic>).length > 32) {
                        ctx.fail(Remote("provider_error", "Invalid model catalog", false));
                        return;
                    }
                    var found:Array<AgentModel> = q.request == null ? [] : models.copy();
                    for (entry in (cast data:Array<Dynamic>)) {
                        var model = string(entry, "model"), name = string(entry, "displayName");
                        if (!valid(model, 256) || !valid(name, 256)) {
                            ctx.fail(Remote("provider_error", "Invalid model catalog entry", false));
                            return;
                        }
                        var duplicate = false;
                        for (existing in found) if (existing.model == model) duplicate = true;
					if (!duplicate && Reflect.field(entry, "hidden") != true) {
						var efforts:Array<String> = [];
						var rawEfforts:Dynamic = Reflect.field(entry, "supportedReasoningEfforts");
						if (rawEfforts != null) {
							if (!Std.isOfType(rawEfforts, Array) || (cast rawEfforts:Array<Dynamic>).length > 16) {
								ctx.fail(Remote("provider_error", "Invalid model effort catalog", false));
								return;
							}
							for (option in (cast rawEfforts:Array<Dynamic>)) {
								var effort = string(option, "reasoningEffort");
								if (valid(effort, 64) && !efforts.contains(effort)) efforts.push(effort);
							}
						}
					found.push({
						model: model,
						name: name,
						defaultEffort: valid(string(entry, "defaultReasoningEffort"), 64) ? string(entry, "defaultReasoningEffort") : null,
						supportedEfforts: efforts
					});
					}
                    }
                    models = found;
                    var next = string(r.result, "nextCursor");
                    modelsNext = next == "" || found.length >= 128 ? null : next;
                    for (session in sessions) AgentViewChanges.mark(session.record.id);
                    ctx.respond(view(s));
                });
                return;
            }
		if (q.action == "permissions") {
			var profile = CodexPermissions.find(q.text);
			if (profile == null) {
				ctx.fail(Remote("invalid_permissions", "Choose a supported Codex permission preset", false));
				return;
			}
			var previousSandbox = s.record.sandboxPolicy;
			var previousApproval = s.record.approvalPolicy;
			var previousProfile = s.record.permissionProfile;
			s.record.sandboxPolicy = profile.sandboxPolicy;
			s.record.approvalPolicy = profile.approvalPolicy;
			s.record.permissionProfile = profile.id;
			try save(s) catch (_:Dynamic) {
				s.record.sandboxPolicy = previousSandbox;
				s.record.approvalPolicy = previousApproval;
				s.record.permissionProfile = previousProfile;
				ctx.fail(Remote("storage_unavailable", "Codex permission choice could not be saved", false));
				return;
			}
			ctx.respond(view(s));
			return;
		}
		if (q.action == "remove-input") {
			var input = s.inputs.find(q.request);
			if (input == null) {
				ctx.fail(Remote("resolved", "This input is no longer retained", false));
				return;
			}
			if (input.state == "cancelled") {
				ctx.respond(view(s));
				return;
			}
			if (input.state != "queued" && input.state != "uncertain" && input.state != "rejected") {
				ctx.fail(Remote("resolved", "Codex already accepted this message", false));
				return;
			}
			var rawHeld = input.imageIds;
			var heldIds = rawHeld == null ? null : rawHeld.copy();
			s.inputs.finish(input, "cancelled");
			s.inputs.clearPauseIfEmpty();
			if (heldIds != null && heldIds.length > 0 && imageUnpin != null) imageUnpin(s.record.id, heldIds);
			try save(s) catch (_:Dynamic) {
				ctx.fail(Remote("storage_unavailable", "Input removal could not be saved", false));
				return;
			}
			ctx.respond(view(s));
			return;
		}
		if (q.action == "resume-queue" || q.action == "pause-queue") {
			if (q.action == "resume-queue" && (!s.attached || phase != "ready")) {
				ctx.fail(Remote(WorkspaceErrorCodes.AGENT_DISCONNECTED, "Reconnect this agent before resuming queued messages", false));
				return;
			}
			s.record.queuePaused = q.action == "pause-queue";
			try save(s) catch (_:Dynamic) {
				ctx.fail(Remote("storage_unavailable", "Queue policy could not be saved", false));
				return;
			}
			if (q.action == "resume-queue") drain(s);
			ctx.respond(view(s));
			return;
		}
		if (q.action == "connect") {
			if (s.record.thread == "") {
				ctx.fail(Remote("uncertain_create", "Creation outcome is uncertain; discover and attach the thread explicitly", false));
				return;
			}
			if (s.busy) {
				ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Agent request in progress", false));
				return;
			}
			if (startupBlocked) for (other in sessions) {
				if (other.record.state == "reconnect-failed" || other.error != null) {
					other.reconnectBlocked = false;
					other.reconnectAttempts = 0;
					other.reconnectAt = 0;
				}
			}
			s.reconnectBlocked = false;
			s.reconnectAttempts = 0;
			s.reconnectAt = 0;
			startupBlocked = false;
			s.record.state = "reconnecting";
			s.error = null;
			AgentViewChanges.mark(s.record.id);
			if (phase != "ready") {
				start();
				ctx.fail(Remote("provider_starting", status, false));
				return;
			}
			s.busy = true;
			loadThread(s, function(r) {
				if (isArchived(s)) {
					ctx.fail(Remote(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first", false));
					return;
				}
				s.busy = false;
				if (r.error != null) {
					s.attached = false;
					s.error = r.error;
					if (isPermanentSessionError(r.error)) {
						s.reconnectBlocked = true;
						s.record.state = "reconnect-failed";
					} else {
						s.record.state = "disconnected";
						scheduleSessionRetry(s);
					}
				} else {
					s.reconnectAttempts = 0;
					s.reconnectAt = 0;
					s.reconnectBlocked = false;
				}
				AgentViewChanges.mark(s.record.id);
				ctx.respond(view(s));
			});
			return;
		}
		if (q.action == "model-settings") {
			if (q.model != null) {
				if (!valid(q.model, 256) || catalogModel(q.model) == null) {
					ctx.fail(Remote("invalid_model", "Choose a model from the current catalog", false));
					return;
				}
			}
			if (q.effort != null) {
				var effortModel = q.model == null
					? (s.record.preferredModel == null ? s.currentModel : s.record.preferredModel) : q.model;
				if (!effortSupported(q.effort, effortModel)) {
					ctx.fail(Remote("invalid_effort", "Choose a reasoning effort supported by the selected model", false));
					return;
				}
			}
			var previousModel = s.record.preferredModel, previousEffort = s.record.preferredEffort;
			s.record.preferredModel = q.model;
			s.record.preferredEffort = q.effort;
			try save(s) catch (_:Dynamic) {
				s.record.preferredModel = previousModel;
				s.record.preferredEffort = previousEffort;
				ctx.fail(Remote("storage_unavailable", "Codex model and effort choice could not be saved", false));
				return;
			}
			ctx.respond(view(s));
			return;
		}
		if (!s.attached || phase != "ready") {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_DISCONNECTED, "Reconnect this agent before sending requests", false));
			return;
		}
		if (q.action == "queue" || q.action == "steer") {
			submitInput(s, q, imagePaths, pinImages, unpinImages, ctx);
			return;
		}
		if (q.action == "prompt") {
			if (q.text == null || q.text.length > 8192 || (q.text.length == 0 && imagePaths.length == 0)
				|| s.busy || s.steeringInFlight || s.inputs.hasActiveDelivery()
				|| (s.record.state != "idle" && s.record.state != "completed" && s.record.state != "failed" && s.record.state != "interrupted")) {
				ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Agent is busy or prompt is invalid", false));
				return;
			}
			var effectiveModel = q.model == null ? s.record.preferredModel : q.model;
			var effectiveEffort = q.effort == null ? s.record.preferredEffort : q.effort;
			if (effectiveModel != null && !valid(effectiveModel, 256)) {
				ctx.fail(Remote("invalid_model", "Choose a valid Codex model ID", false));
				return;
			}
			if (effectiveModel != null && models != null && modelsNext == null && catalogModel(effectiveModel) == null) {
				ctx.fail(Remote("invalid_model", "Choose a model from the current catalog", false));
				return;
			}
			var effortModel = effectiveModel == null ? s.currentModel : effectiveModel;
			if (!effortSupported(effectiveEffort, effortModel)) {
				ctx.fail(Remote("invalid_effort", "Choose a reasoning effort supported by the selected model", false));
				return;
			}
			if (imagePaths.length > 0 && (pinImages == null || !pinImages(s.record.thread))) {
				ctx.fail(Remote("image_unavailable", "An image expired or is unavailable. Remove it and upload it again.", false)); return;
			}
			var previousState = s.record.state;
			s.busy = true;
			s.record.state = "working";
			s.error = null;
			append(s, "\nYou: " + q.text + "\n");
                // The session's directory is the sandbox's workspace root for read-only and workspace-write turns.
                var params:Dynamic = {threadId: s.record.thread, input: turnInput(q.text, imagePaths), cwd: s.record.cwd};
                if (effectiveModel != null) Reflect.setField(params, "model", effectiveModel);
                if (effectiveEffort != null) Reflect.setField(params, "effort", effectiveEffort);
                if (s.record.approvalPolicy != null) Reflect.setField(params, "approvalPolicy", s.record.approvalPolicy);
                if (s.record.sandboxPolicy != null) Reflect.setField(params, "sandboxPolicy", {type: s.record.sandboxPolicy});
                call("turn/start", params, function(r) {
				s.busy = false;
				if (isArchived(s)) {
					if (imagePaths.length > 0) {
						if (unpinImages != null) unpinImages();
						else AgentImageStaging.unpinPaths(s.record.id, imagePaths);
					}
					ctx.fail(Remote(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first", false));
					return;
				}
				if (r.error != null) {
					// Transport/timeout error: turn/start may have been accepted server-side, so keep staged images pinned.
					var message = r.error;
					for (path in imagePaths) message = StringTools.replace(message, path, "[attached image]");
					s.error = message;
					s.record.state = "uncertain";
					AgentViewChanges.mark(s.record.id);
					ctx.fail(Remote("provider_error", message, true));
					return;
				}
				var t = Reflect.field(r.result, "turn");
				s.record.turn = string(t, "id");
				if (effectiveModel != null) {
					s.currentModel = effectiveModel;
					s.currentEffort = effectiveEffort;
				} else if (effectiveEffort != null) s.currentEffort = effectiveEffort;
				save(s);
				ctx.respond(view(s));
			}, function(reason) {
				// Definitive JSON-RPC rejection: turn did not start, so release staged image pins.
				s.busy = false;
				if (imagePaths.length > 0) {
					if (unpinImages != null) unpinImages();
					else AgentImageStaging.unpinPaths(s.record.id, imagePaths);
				}
				if (isArchived(s)) {
					ctx.fail(Remote(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first", false));
					return;
				}
				var message = reason;
				for (path in imagePaths) message = StringTools.replace(message, path, "[attached image]");
				s.error = message;
				s.record.state = previousState;
				AgentViewChanges.mark(s.record.id);
				ctx.fail(Remote("provider_error", message, false));
			});
			return;
		}
		if (q.action == "stop") {
			if (s.record.turn == null) {
				ctx.fail(Remote("unknown_turn", "Reconcile the active turn before interrupting", false));
				return;
			}
			if (s.inputs.pending().length > 0) s.record.queuePaused = true;
			try save(s) catch (_:Dynamic) {}
			call("turn/interrupt", {threadId: s.record.thread, turnId: s.record.turn}, function(r) {
				if (r.error != null) {
					s.error = r.error;
					AgentViewChanges.mark(s.record.id);
				}
				ctx.respond(view(s));
			});
			return;
		}
		var pending = q.request == null ? null : s.requests.get(q.request);
		if (pending == null) {
			ctx.fail(Remote("resolved", "This request has already resolved or disconnected", false));
			return;
		}
		if (q.text == null || haxe.io.Bytes.ofString(q.text).length > 8192) {
			ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Answer exceeds limit", false));
			return;
		}
		if (q.action == "approve" && !pending.reviewable) {
			ctx.fail(Remote("unsupported_request", "Full request exceeds this view; review it in another compatible Codex client", false));
			return;
		}
		var result:Dynamic = null;
		if (pending.method == "item/commandExecution/requestApproval" || pending.method == "item/fileChange/requestApproval") {
			if (q.action != "approve" && q.action != "decline") {
				ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Choose approve or decline", false));
				return;
			}
			result = {decision: q.action == "approve" ? "accept" : "decline"};
		} else if (pending.method == "item/tool/requestUserInput" && q.action == "answer-questions") {
			var validated = pending.reviewable ? StructuredQuestions.answers(pending.structured, q.text, "codex") : null;
			if (validated == null) { ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Review and answer every question", false)); return; }
			var answers:Dynamic = {};
			for (id => values in validated) Reflect.setField(answers, id, {answers:values});
			result = {answers:answers};
		} else if (pending.method == "item/tool/requestUserInput" && q.action == "answer") {
			// Each question uses its own id. The UI supplies one id=value per line.
			var answers:Dynamic = {};
			for (line in q.text.split("\n")) {
				var at = line.indexOf("=");
				if (at <= 0) {
					ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Answer each question as id=value", false));
					return;
				}
				var id = line.substring(0, at);
				if (pending.questions.indexOf(id) < 0 || Reflect.hasField(answers, id)) {
					ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Unknown or duplicate question", false));
					return;
				}
				Reflect.setField(answers, id, {answers: [line.substring(at + 1)]});
			}
			if (Reflect.fields(answers).length != pending.questions.length) {
				ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "Answer every question", false));
				return;
			}
			result = {answers: answers};
		} else {
			ctx.fail(Remote("unsupported_request", "This Codex request requires another compatible client", false));
			return;
		}
		if (transport == null || !transport.send({id: pending.wireId, result: result})) {
			ctx.fail(Remote("backpressure", "Codex reply was not queued", false));
			return;
		}
		s.requests.remove(q.request);
		AgentViewChanges.mark(s.record.id);
		ctx.respond(view(s));
	}

	function sessionsCount():Int {
		var n = 0;
		for (_ in sessions)
			n++;
		return n;
	}

	static function isSteerFallbackError(reason:Null<String>):Bool {
		if (reason == null) return false;
		var lower = reason.toLowerCase();
		return lower.indexOf("method not found") >= 0
			|| lower.indexOf("unknown method") >= 0
			|| lower.indexOf("unsupported method") >= 0
			|| lower.indexOf("method not supported") >= 0
			|| lower.indexOf("no active turn") >= 0
			|| lower.indexOf("turn not active") >= 0
			|| lower.indexOf("not in progress") >= 0
			|| lower.indexOf("expectedturnid") >= 0
			|| lower.indexOf("turn mismatch") >= 0
			|| lower.indexOf("turn already completed") >= 0;
	}

	function startQueuedTurn(s:Session, input:AgentInputMessage, ?resolvedPaths:Array<String>, ?unpinImages:Void->Void):Void {
		if (!s.attached || phase != "ready" || s.busy || s.record.turn != null
			|| s.record.state == "working" || s.record.state == "needs-attention" || s.record.state == "uncertain"
			|| s.requests.keys().hasNext()) return;
		var rawImageIds = input.imageIds;
		var imageIds = rawImageIds == null ? null : rawImageIds.copy();
		var imagePaths:Array<String> = resolvedPaths != null ? resolvedPaths : [];
		if (imageIds != null && imageIds.length > 0 && imagePaths.length == 0) {
			var resolved = imageResolve == null ? null : imageResolve(s.record.id, imageIds);
			if (resolved == null) {
				if (s.inputs.pending().length > 0) s.record.queuePaused = true;
				s.error = "Queued image is unavailable; remove this input and retry";
				try save(s) catch (_:Dynamic) {}
				return;
			}
			imagePaths = resolved;
		}
		var effectiveModel = s.record.preferredModel;
		var effectiveEffort = s.record.preferredEffort;
		var previousState = s.record.state;
		input.state = "sending";
		s.busy = true;
		s.record.state = "working";
		s.error = null;
		append(s, "\nYou: " + input.text + "\n");
		try save(s) catch (_:Dynamic) {
			s.busy = false;
			s.record.state = "uncertain";
			s.inputs.finish(input, "uncertain");
			s.inputs.pause();
			AgentViewChanges.mark(s.record.id);
			return;
		}
		var params:Dynamic = {threadId: s.record.thread, input: turnInput(input.text, imagePaths), cwd: s.record.cwd};
		if (effectiveModel != null) Reflect.setField(params, "model", effectiveModel);
		if (effectiveEffort != null) Reflect.setField(params, "effort", effectiveEffort);
		if (s.record.approvalPolicy != null) Reflect.setField(params, "approvalPolicy", s.record.approvalPolicy);
		if (s.record.sandboxPolicy != null) Reflect.setField(params, "sandboxPolicy", {type: s.record.sandboxPolicy});
		call("turn/start", params, function(r) {
			s.busy = false;
			if (isArchived(s)) {
				if (imagePaths.length > 0) {
					if (unpinImages != null) unpinImages();
					else if (imageIds != null && imageUnpin != null) imageUnpin(s.record.id, imageIds);
					else AgentImageStaging.unpinPaths(s.record.id, imagePaths);
				}
				return;
			}
			if (r.error != null) {
				var message = r.error;
				for (path in imagePaths) message = StringTools.replace(message, path, "[attached image]");
				s.error = message;
				s.record.state = "uncertain";
				s.inputs.finish(input, "uncertain");
				s.inputs.pause();
				try save(s) catch (_:Dynamic) {}
				return;
			}
			var t = Reflect.field(r.result, "turn");
			s.record.turn = string(t, "id");
			if (effectiveModel != null) {
				s.currentModel = effectiveModel;
				s.currentEffort = effectiveEffort;
			} else if (effectiveEffort != null) s.currentEffort = effectiveEffort;
			s.inputs.finish(input, "sent");
			try save(s) catch (_:Dynamic) {}
		}, function(reason) {
			s.busy = false;
			if (imagePaths.length > 0) {
				if (unpinImages != null) unpinImages();
				else if (imageIds != null && imageUnpin != null) imageUnpin(s.record.id, imageIds);
				else AgentImageStaging.unpinPaths(s.record.id, imagePaths);
			}
			if (isArchived(s)) return;
			var message = reason;
			for (path in imagePaths) message = StringTools.replace(message, path, "[attached image]");
			s.error = message;
			s.record.state = previousState;
			s.inputs.finish(input, "rejected", message);
			if (s.inputs.pending().length > 0) s.record.queuePaused = true;
			try save(s) catch (_:Dynamic) {}
		});
	}

	function drain(s:Session):Void {
		if (!s.attached || phase != "ready" || s.busy || s.steeringInFlight || s.record.turn != null
			|| s.record.queuePaused == true || s.requests.keys().hasNext() || s.inputs.hasActiveDelivery()) return;
		if (s.record.state != "idle" && s.record.state != "completed" && s.record.state != "failed" && s.record.state != "interrupted")
			return;
		var next = s.inputs.next();
		if (next != null) startQueuedTurn(s, next);
	}

	function submitInput(s:Session, q:AgentAction, imagePaths:Array<String>, pinImages:Null<String->Bool>, unpinImages:Null<Void->Void>, ctx:RpcContext<AgentView>):Void {
		var kind = q.action == "queue" ? "queue" : "steer";
		var text = q.text;
		var ids = q.imageIds;
		var reqId = q.request;
		if (text == null || haxe.io.Bytes.ofString(text).length > AgentInputQueue.MAX_BYTES
			|| (StringTools.trim(text) == "" && imagePaths.length == 0)
			|| reqId == null || !valid(reqId, 128)) {
			ctx.fail(Remote(WorkspaceErrorCodes.INVALID_INPUT, "A current input token and a message of at most 4096 bytes are required", false));
			return;
		}
		var existing = s.inputs.find(reqId);
		if (existing != null) {
			if (existing.kind != kind || existing.fingerprint != AgentInputQueue.fingerprint(kind, text, ids))
				ctx.fail(Remote("conflict", "Input token already belongs to another message", false));
			else
				ctx.respond(view(s));
			return;
		}
		if (reqId != s.inputs.token()) {
			ctx.fail(Remote("stale_input", "The input token has expired; refresh the session before submitting again", false));
			return;
		}
		if (s.record.state == "uncertain") {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Confirm the previous Codex turn before submitting another message", false));
			return;
		}
		if (kind == "steer" && (s.steeringInFlight || s.inputs.hasActiveDelivery())) {
			ctx.fail(Remote(WorkspaceErrorCodes.AGENT_BUSY, "Wait for the pending Codex steer operation", false));
			return;
		}
		if (!s.inputs.canAdd(text, kind, ids)) {
			ctx.fail(Remote("limit", "Pending inputs are limited to eight messages and 4096 total bytes", false));
			return;
		}
		if (imagePaths.length > 0) {
			var pinned = pinImages != null ? pinImages(s.record.thread)
				: (ids != null && imagePin != null && imagePin(s.record.id, s.record.thread, ids));
			if (!pinned) {
				ctx.fail(Remote("image_unavailable", "An image expired or is unavailable. Remove it and upload it again.", false));
				return;
			}
		}
		var activeTurn = s.record.turn;
		var isActive = (s.record.state == "working" || s.record.state == "needs-attention") && activeTurn != null && activeTurn != "";
		var initialState = kind == "queue" ? "queued" : (isActive ? "steering" : "sending");
		var input = s.inputs.add(reqId, kind, text, ids, initialState);
		try save(s) catch (_:Dynamic) {
			s.inputs.rollback(input);
			if (imagePaths.length > 0) {
				if (unpinImages != null) unpinImages();
				else if (ids != null && imageUnpin != null) imageUnpin(s.record.id, ids);
			}
			ctx.fail(Remote("storage_unavailable", "Codex input could not be saved", false));
			return;
		}
		if (kind == "queue") {
			drain(s);
			ctx.respond(view(s));
			return;
		}
		if (!isActive) {
			if (s.busy || s.record.turn != null || s.requests.keys().hasNext()
				|| s.record.state == "working" || s.record.state == "needs-attention") {
				// Turn is starting or awaiting approval without a steerable turnId: queue it so it runs cleanly next.
				s.inputs.requeue(input);
				try save(s) catch (_:Dynamic) {}
			} else {
				startQueuedTurn(s, input, imagePaths, unpinImages);
			}
			ctx.respond(view(s));
			return;
		}
		// Native mid-turn Codex steering via `turn/steer` with graceful fallback to follow-up queue on older servers.
		s.steeringInFlight = true;
		append(s, "\nYou (steer): " + text + "\n");
		var steerParams = {
			threadId: s.record.thread,
			expectedTurnId: activeTurn,
			input: turnInput(text, imagePaths)
		};
		call("turn/steer", steerParams, function(r) {
			s.steeringInFlight = false;
			if (isArchived(s)) {
				ctx.fail(Remote(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first", false));
				return;
			}
			if (r.error != null) {
				if (isSteerFallbackError(r.error)) {
					s.inputs.requeue(input);
					try save(s) catch (_:Dynamic) {}
					drain(s);
					ctx.respond(view(s));
					return;
				}
				var message = r.error;
				for (path in imagePaths) message = StringTools.replace(message, path, "[attached image]");
				s.inputs.finish(input, "uncertain");
				s.inputs.pause();
				try save(s) catch (_:Dynamic) {}
				ctx.fail(Remote("provider_error", message, true));
				return;
			}
			s.inputs.finish(input, "sent");
			try save(s) catch (_:Dynamic) {}
			ctx.respond(view(s));
		}, function(reason) {
			s.steeringInFlight = false;
			if (isArchived(s)) {
				if (imagePaths.length > 0) {
					if (unpinImages != null) unpinImages();
					else if (ids != null && imageUnpin != null) imageUnpin(s.record.id, ids);
					else AgentImageStaging.unpinPaths(s.record.id, imagePaths);
				}
				ctx.fail(Remote(WorkspaceErrorCodes.AGENT_ARCHIVED, "Agent session is archived; unarchive it first", false));
				return;
			}
			if (isSteerFallbackError(reason)) {
				s.inputs.requeue(input);
				try save(s) catch (_:Dynamic) {}
				drain(s);
				ctx.respond(view(s));
				return;
			}
			if (imagePaths.length > 0) {
				if (unpinImages != null) unpinImages();
				else if (ids != null && imageUnpin != null) imageUnpin(s.record.id, ids);
				else AgentImageStaging.unpinPaths(s.record.id, imagePaths);
			}
			var message = reason;
			for (path in imagePaths) message = StringTools.replace(message, path, "[attached image]");
			s.inputs.finish(input, "rejected", message);
			try save(s) catch (_:Dynamic) {}
			ctx.respond(view(s));
		});
	}

	public function activeCount():Int {
		var n = 0;
		for (s in sessions)
			if (s.record.state == "working" || s.record.state == "needs-attention" || s.busy || s.steeringInFlight
				|| (s.inputs.next() != null && s.record.queuePaused != true))
				n++;
		return n;
	}

	/** Updates also preserve idle attached conversations and pending provider startup. */
	public function updateActivityCount():Int {
		var count = starter == null ? 0 : 1;
		for (session in sessions)
			if (session.attached || session.busy || session.record.state == "creating"
				|| session.record.state == "working" || session.record.state == "needs-attention") count++;
		for(sync in nameSync) if(sync.busy) count++;
		return count;
	}

	public function dispose():Void {
		for(sync in nameSync) sync.dispose();
		if (starter != null) {
			processes.release(starter);
			starter = null;
		}
		disconnect("Workspace provider connection closed");
	}
}
