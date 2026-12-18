package exohost;

import haxe.Json;
import haxe.io.Path;
import platform.UserFolders;
import sys.FileSystem;
import sys.io.File;
import workspace.PathKey;

/**
	One workspace on this machine: a name, its folders (none or more), and its scratch folder once one was asked
	for (docs/architecture/0006-workspaces-without-folders.md).
**/
typedef MachineWorkspace = {
	var id:String;
	var name:String;
	var folders:Array<String>;
	var scratch:Null<String>;
	/** Counts this workspace's changes; 0 for one read from a version 1 file or a reply without it. */
	var revision:Int;
	/** True while the workspace is archived (hidden by default in Workbench; reversible). */
	@:optional var archived:Null<Bool>;
}

/** The service that holds a workspace's groups, sessions and terminals, as a `machine` reply reports it. */
typedef MachineService = {
	var endpoint:String;
	var pid:Int;
	var running:Bool;
}

/** This machine and its workspaces, as exohost keeps them and `machine` requests report them. */
typedef MachineState = {
	var id:String;
	var name:String;
	var workspaces:Array<MachineWorkspace>;
}

/**
	The machine exohost runs on and its workspaces (docs/architecture/0005-machines-and-workspaces.md), kept in
	`machine.json` in exohost's home. Only the daemon writes it. A workspace's work lives in its own service, which
	exohost starts; this list names each workspace and its folders. Version 1 files (no scratch folders) are
	read unchanged and written back as version 2.
**/
class MachineCatalog {
	public static inline final VERSION = 2;
	/** The `machine` reply's shape, separate from machine.json's VERSION. */
	public static inline final REPLY_VERSION = 2;
	public static inline final FOLDER_LIMIT = 16;
	public static inline final NAME_LIMIT = 200;
	static inline final FILE_LIMIT = 1048576;

	final path:String;
	public var state(default, null):MachineState;
	/** Monotonic counter bumped on every persisted catalog mutation (create, rename, archive, reorder, delete, folder/scratch change, machine rename). */
	public var revision(default, null):Int = 0;

	/**
		Loads the catalog at `path`. A missing file starts a new machine: its workspaces are one per folder in
		`imported`, the folders that already have a workspace service (`existingFolders`).
	**/
	public function new(path:String, ?imported:Array<String>) {
		this.path = path;
		if (FileSystem.exists(path)) {
			state = decode(File.getContent(path));
			return;
		}
		state = {id: newId("machine"), name: hostName(), workspaces: []};
		if (imported != null)
			for (folder in imported)
				try {
					var normal = folderPath(folder);
					if (find(normal) == null)
						state.workspaces.push({id: newId("workspace"), name: folderName(normal), folders: [normal], scratch: null, revision: 1});
				} catch (_:Dynamic) {}
		save();
	}

	public static function file():String
		return Path.join([ExohostPaths.home(), "machine.json"]);

	/**
		The reply to a `machine` request, version 2: each workspace with its folders (possibly none), scratch folder,
		revision and `service`. `service` is null when `services` does not know one (exohost has not started it).
	**/
	public function json(?services:MachineWorkspace->Null<MachineService>):Dynamic {
		var lookup:Null<MachineWorkspace->Null<MachineService>> = services;
		var workspaces:Array<Dynamic> = [for (workspace in state.workspaces)
			workspaceJson(workspace, true, true, lookup == null ? null : lookup(workspace))];
		return {version: REPLY_VERSION, id: state.id, name: state.name, workspaces: workspaces};
	}

	static function workspaceJson(workspace:MachineWorkspace, copyFolders:Bool, includeService:Bool, ?service:MachineService):Dynamic {
		var item:Dynamic = includeService
			? {id: workspace.id, name: workspace.name, folders: copyFolders ? workspace.folders.copy() : workspace.folders,
				scratch: workspace.scratch, revision: workspace.revision, service: service}
			: {id: workspace.id, name: workspace.name, folders: copyFolders ? workspace.folders.copy() : workspace.folders,
				scratch: workspace.scratch, revision: workspace.revision};
		if (workspace.archived == true) item.archived = true;
		return item;
	}

	/** Adds a workspace with these folders, which may be none; its name defaults to the first folder's. */
	public function create(name:Null<String>, folders:Array<String>):MachineWorkspace {
		var normals:Array<String> = [];
		for (folder in folders) {
			var normal = folderPath(folder);
			if (!Lambda.exists(normals, function(existing) return PathKey.same(existing, normal)))
				normals.push(normal);
		}
		if (normals.length > FOLDER_LIMIT)
			throw 'A workspace has at most $FOLDER_LIMIT folders';
		var unnamed = name == null || StringTools.trim(name).length == 0;
		if (unnamed && normals.length == 0)
			throw "A workspace needs a name";
		var workspace:MachineWorkspace = {id: newId("workspace"), name: unnamed ? folderName(normals[0]) : validName(name), folders: normals,
			scratch: null, revision: 1};
		state.workspaces.push(workspace);
		save();
		return copy(workspace);
	}

	/**
		The workspace's scratch folder, `<home>/Exosuit/<name>`, created on first request and recorded, so it stays
		put when the workspace is renamed. A name some other folder already has gets " 2", " 3", and so on. One
		that was recorded and then deleted is created again where it was.
	**/
	public function scratch(id:String):String {
		var workspace = require(id);
		var recorded = workspace.scratch;
		if (recorded != null) {
			createDirectories(recorded);
			return recorded;
		}
		var base = scratchHome(), name = scratchName(workspace.name);
		var candidate = Path.join([base, name]), suffix = 1;
		while (FileSystem.exists(candidate) || scratchTaken(candidate)) {
			suffix++;
			candidate = Path.join([base, '$name $suffix']);
		}
		var full = Sys.systemName() == "Windows" ? StringTools.replace(candidate, "/", "\\") : candidate;
		createDirectories(full);
		workspace.scratch = full;
		workspace.revision++;
		save();
		return full;
	}

	/** Whether a workspace already recorded `folder` as its scratch folder (it may have been deleted since). */
	function scratchTaken(folder:String):Bool {
		for (workspace in state.workspaces) {
			var recorded = workspace.scratch;
			if (recorded != null && PathKey.same(recorded, folder))
				return true;
		}
		return false;
	}

	/** Where scratch folders go: `<home>/Exosuit`, or EXOSUIT_SCRATCH_HOME (tests). */
	public static function scratchHome():String {
		var configured = Sys.getEnv("EXOSUIT_SCRATCH_HOME");
		if (configured != null && configured.length > 0)
			return configured;
		var home = UserFolders.home();
		if (home == null)
			throw "No home folder for scratch folders";
		return Path.join([home, "Exosuit"]);
	}

	/** A workspace name as a folder name that is valid on every system exohost runs on, or "Workspace". */
	public static function scratchName(name:String):String {
		var buffer = new StringBuf();
		for (i in 0...name.length) {
			var code = StringTools.fastCodeAt(name, i);
			if (code >= 32 && "<>:\"/\\|?*".indexOf(String.fromCharCode(code)) < 0)
				buffer.addChar(code);
		}
		var result = StringTools.trim(buffer.toString());
		while (result.length > 0 && (StringTools.endsWith(result, ".") || StringTools.endsWith(result, " ")))
			result = result.substr(0, result.length - 1);
		// Windows reserves device names, with or without an extension.
		var stem = result.indexOf(".") >= 0 ? result.substr(0, result.indexOf(".")) : result;
		if (~/^(con|prn|aux|nul|com[0-9]|lpt[0-9])$/i.match(StringTools.trim(stem)))
			result = "";
		return result.length == 0 ? "Workspace" : result;
	}

	public function rename(id:String, name:String):MachineWorkspace {
		var workspace = require(id);
		workspace.name = validName(name);
		workspace.revision++;
		save();
		return copy(workspace);
	}

	/** Marks workspace `id` archived (`true`) or active (`false`); reversible, leaves folders and data intact. */
	public function setArchived(id:Null<String>, archived:Bool):MachineWorkspace {
		var workspace = require(id);
		var next:Null<Bool> = archived ? true : null;
		if ((workspace.archived == true) != archived) {
			workspace.archived = next;
			workspace.revision++;
			save();
		}
		return copy(workspace);
	}

	/** Reorders the machine's workspaces to follow `ids`, preserving any unlisted workspaces in their current order. */
	public function reorder(ids:Array<String>):Void {
		if (ids == null)
			throw "workspaces must be a list of workspace ids";
		var byId:Map<String, MachineWorkspace> = [];
		for (workspace in state.workspaces) byId.set(workspace.id, workspace);
		var ordered:Array<MachineWorkspace> = [];
		var seen:Map<String, Bool> = [];
		for (id in ids) {
			if (id == null || seen.exists(id)) continue;
			var workspace = byId.get(id);
			if (workspace != null) {
				seen.set(id, true);
				ordered.push(workspace);
			}
		}
		for (workspace in state.workspaces)
			if (!seen.exists(workspace.id)) ordered.push(workspace);
		var changed = ordered.length != state.workspaces.length;
		if (!changed) for (i in 0...ordered.length) if (ordered[i].id != state.workspaces[i].id) { changed = true; break; }
		if (!changed) return;
		state.workspaces = ordered;
		save();
	}

	/** Names this machine, as other machines' and devices' lists will show it. */
	public function renameMachine(name:String):Void {
		state.name = validName(name);
		save();
	}

	/**
		Removes the workspace from the list; its folders and their services are untouched. Leaves a removal marker
		beside machine.json (`removedMarker`): what tells a terminal host with no service that its workspace is gone,
		where a list that lacks the workspace may only be a damaged or reset catalog.
	**/
	public function delete(id:String):Void {
		state.workspaces.remove(require(id));
		save();
		var marker = removedMarker(path, id);
		if (marker != null)
			try {
				createDirectories(Path.directory(marker));
				core.LocalFiles.writeAtomic(marker, Json.stringify({version: 1, workspace: id, removedAt: Sys.time()}) + "\n");
			} catch (_:Dynamic) {}
	}

	/** Where `delete` records that workspace `id` was removed from the catalog at `catalogFile`; null for an id that is no file name. */
	public static function removedMarker(catalogFile:String, id:String):Null<String> {
		if (id == null || !~/^[A-Za-z0-9_-]{1,128}$/.match(id))
			return null;
		return Path.join([Path.directory(catalogFile), "removed-workspaces", id + ".json"]);
	}

	/** Whether workspace `id` was removed from the catalog at `catalogFile` (its removal marker exists). */
	public static function removed(catalogFile:String, id:String):Bool {
		var marker = removedMarker(catalogFile, id);
		return marker != null && FileSystem.exists(marker);
	}

	public function addFolder(id:String, folder:String):MachineWorkspace {
		var workspace = require(id), normal = folderPath(folder);
		for (existing in workspace.folders)
			if (PathKey.same(existing, normal))
				throw "The workspace already has this folder";
			else if (PathKey.within(existing, normal))
				throw normal + " is inside " + existing + "; attach one of them";
			else if (PathKey.within(normal, existing))
				throw existing + " is inside " + normal + "; attach one of them";
		if (workspace.folders.length >= FOLDER_LIMIT)
			throw 'A workspace has at most $FOLDER_LIMIT folders';
		workspace.folders.push(normal);
		workspace.revision++;
		save();
		return copy(workspace);
	}

	/** Removing the last folder leaves a workspace without folders, which is allowed. */
	public function removeFolder(id:String, folder:String):MachineWorkspace {
		var workspace = require(id);
		var index = -1;
		for (i in 0...workspace.folders.length)
			if (PathKey.same(workspace.folders[i], folder))
				index = i;
		if (index < 0)
			throw "The workspace does not have this folder";
		workspace.folders.splice(index, 1);
		workspace.revision++;
		save();
		return copy(workspace);
	}

	/** The first workspace whose only folder is `folder`. */
	public function find(folder:String):Null<MachineWorkspace> {
		for (workspace in state.workspaces)
			if (workspace.folders.length == 1 && PathKey.same(workspace.folders[0], folder))
				return workspace;
		return null;
	}

	function require(id:Null<String>):MachineWorkspace {
		for (workspace in state.workspaces)
			if (workspace.id == id)
				return workspace;
		throw "No such workspace on this machine";
	}

	function save():Void {
		createDirectories(Path.directory(path));
		var stored:Array<Dynamic> = [for (workspace in state.workspaces) workspaceJson(workspace, false, false)];
		var content = Json.stringify({version: VERSION, id: state.id, name: state.name, workspaces: stored}, null, "\t") + "\n";
		if (FileSystem.exists(path)) core.LocalFiles.writeAtomic(path, content) else core.LocalFiles.create(path, content);
		revision++;
	}

	/** Creates `directory` and any missing parents; throws `Could not create <directory>` when that fails. */
	static function createDirectories(directory:String):Void {
		if (directory.length == 0 || FileSystem.exists(directory))
			return;
		try FileSystem.createDirectory(directory) catch (_:Dynamic) {}
		if (!FileSystem.exists(directory))
			throw 'Could not create $directory';
	}

	public static function copy(workspace:MachineWorkspace):MachineWorkspace {
		var copied:MachineWorkspace = {id: workspace.id, name: workspace.name, folders: workspace.folders.copy(), scratch: workspace.scratch,
			revision: workspace.revision};
		if (workspace.archived == true) copied.archived = true;
		return copied;
	}

	/** Validates a stored catalog; a corrupt one is an error, never silently replaced. */
	public static function decode(text:String):MachineState {
		if (text.length > FILE_LIMIT)
			throw "machine.json is too large";
		var value:Dynamic = Json.parse(text);
		var version:Dynamic = value == null ? null : Reflect.field(value, "version");
		if (version != 1 && version != VERSION)
			throw "Unsupported machine.json version";
		var id = ExohostRecord.ExohostRecords.stringField(value, "id"), name = ExohostRecord.ExohostRecords.stringField(value, "name");
		var entries:Dynamic = Reflect.field(value, "workspaces");
		if (id == null || id.length == 0 || name == null || !Std.isOfType(entries, Array))
			throw "Invalid machine.json";
		return {id: id, name: name, workspaces: [for (entry in (entries : Array<Dynamic>)) decodeWorkspace(entry)]};
	}

	/** One workspace from parsed JSON (machine.json, or a reply); parsed objects are not records until copied into one. */
	public static function decodeWorkspace(entry:Dynamic):MachineWorkspace {
		var workspaceId = ExohostRecord.ExohostRecords.stringField(entry, "id"), workspaceName = ExohostRecord.ExohostRecords.stringField(entry, "name");
		var folders:Dynamic = entry == null ? null : Reflect.field(entry, "folders");
		if (workspaceId == null || workspaceId.length == 0 || workspaceName == null || !Std.isOfType(folders, Array))
			throw "Invalid workspace";
		var list = [for (folder in (folders : Array<Dynamic>)) if (Std.isOfType(folder, String)) (folder : String)];
		if (list.length > FOLDER_LIMIT)
			throw "Invalid workspace folders";
		var scratch:Dynamic = Reflect.field(entry, "scratch");
		if (scratch != null && !Std.isOfType(scratch, String))
			throw "Invalid workspace scratch folder";
		var revision:Dynamic = Reflect.field(entry, "revision");
		var count = revision == null ? 0 : ExohostRecord.ExohostRecords.intField(entry, "revision");
		if (count == null || count < 0)
			throw "Invalid workspace revision";
		var archived:Dynamic = Reflect.field(entry, "archived");
		if (archived != null && !Std.isOfType(archived, Bool))
			throw "Invalid workspace archived flag";
		var decoded:MachineWorkspace = {id: workspaceId, name: workspaceName, folders: list, scratch: ExohostRecord.ExohostRecords.stringField(entry, "scratch"),
			revision: count};
		if (archived == true) decoded.archived = true;
		return decoded;
	}

	/** A workspace's `service` from a `machine` reply: null when absent, an error when malformed. */
	public static function decodeService(entry:Dynamic):Null<MachineService> {
		var service:Dynamic = entry == null ? null : Reflect.field(entry, "service");
		if (service == null)
			return null;
		var endpoint = ExohostRecord.ExohostRecords.stringField(service, "endpoint");
		var pid = ExohostRecord.ExohostRecords.intField(service, "pid"), running:Dynamic = Reflect.field(service, "running");
		if (endpoint == null || endpoint.length == 0 || pid == null || !Std.isOfType(running, Bool))
			throw "Invalid workspace service";
		return {endpoint: endpoint, pid: pid, running: running == true};
	}

	/** An existing folder's absolute, normalized path. A folder that is gone later stays listed, shown as missing. */
	public static function folderPath(folder:Null<String>):String {
		if (folder == null || StringTools.trim(folder).length == 0)
			throw "Choose a folder";
		if (!Path.isAbsolute(folder))
			throw "A workspace folder must be an absolute path";
		if (!FileSystem.exists(folder) || !FileSystem.isDirectory(folder))
			throw 'Folder not found: $folder';
		var full = Path.normalize(core.LocalFiles.fullPath(folder));
		while (full.length > 3 && StringTools.endsWith(full, "/"))
			full = full.substr(0, full.length - 1);
		return Sys.systemName() == "Windows" ? StringTools.replace(full, "/", "\\") : full;
	}

	static function validName(name:String):String {
		var trimmed = StringTools.trim(name);
		if (trimmed.length == 0)
			throw "A workspace needs a name";
		if (trimmed.length > NAME_LIMIT || trimmed.indexOf("\n") >= 0 || trimmed.indexOf("\r") >= 0)
			throw "Workspace names are one line of at most " + NAME_LIMIT + " characters";
		return trimmed;
	}

	static function folderName(folder:String):String {
		var name = Path.withoutDirectory(StringTools.replace(folder, "\\", "/"));
		return name.length == 0 ? folder : name;
	}

	static function newId(kind:String):String
		return kind + "-" + haxe.crypto.Sha256.encode(Sys.time() + ":" + Math.random() + ":" + Sys.getPid()).substr(0, 32);

	/** The name people know this machine by: lower case on Windows, whose COMPUTERNAME is upper case. */
	public static function hostName():String {
		if (Sys.systemName() == "Windows") {
			var name = Sys.getEnv("COMPUTERNAME");
			return name == null || name.length == 0 ? "this machine" : name.toLowerCase();
		}
		// macOS does not export HOSTNAME and has no /etc/hostname: such a machine is named with `exohost machine rename`.
		var name = Sys.getEnv("HOSTNAME");
		if (name == null || name.length == 0)
			try name = StringTools.trim(File.getContent("/etc/hostname")) catch (_:Dynamic) {}
		if (name != null && name.indexOf(".") > 0)
			name = name.substr(0, name.indexOf("."));
		return name == null || name.length == 0 ? "this machine" : name;
	}

	/**
		Folders that already have a workspace service on their default state, for a new machine's first
		workspaces. Temporary folders (tests, fixtures) and folders that are gone are left out.
	**/
	public static function existingFolders():Array<String> {
		var folders:Array<String> = [];
		var base = agentStateBase(), workspaces = Path.join([base, "workspaces"]);
		if (!FileSystem.exists(workspaces) || !FileSystem.isDirectory(workspaces))
			return folders;
		var names = FileSystem.readDirectory(workspaces);
		names.sort(Reflect.compare);
		for (name in names) {
			// Default state folders are 20 hex digits; per-build ones add a suffix and share the folder.
			if (!~/^[0-9a-f]{20}$/.match(name))
				continue;
			try {
				var record:Dynamic = Json.parse(File.getContent(Path.join([workspaces, name, "workspace.json"])));
				var root = ExohostRecord.ExohostRecords.stringField(record, "root");
				if (root != null && FileSystem.exists(root) && FileSystem.isDirectory(root) && !ExohostClient.underTemp(root))
					folders.push(root);
			} catch (_:Dynamic) {}
		}
		return folders;
	}

	/** The folder, beside `workspaces`, that holds the services' short socket files. */
	public static inline final WORKSPACE_SOCKETS = "workspace-sockets";

	/**
		The Unix socket of the workspace service whose state folder is `directory`: `<agent state base>/workspace-sockets/
		<sha256(directory)[0..16]>.sock`. A name in the state folder itself would overflow sockaddr_un (104 bytes on macOS)
		under a long state root. The agent listens here, creates the folder (private), and everything else (exohost's
		`service.endpoint`, the window's connect) is handed this path, so only this function spells it.
	**/
	public static function workspaceSocket(directory:String):String
		return Path.join([agentStateBase(), WORKSPACE_SOCKETS, haxe.crypto.Sha256.encode(directory).substr(0, 16) + ".sock"]);

	/** Where workspace services keep their state (the agent's `AgentState.base`). */
	public static function agentStateBase():String {
		var configured = Sys.getEnv("EXOSUIT_AGENT_STATE_HOME");
		if (configured != null && configured.length > 0)
			return configured;
		if (Sys.systemName() == "Windows") {
			var local = Sys.getEnv("LOCALAPPDATA");
			if (local == null || local.length == 0)
				local = Sys.getEnv("APPDATA");
			if (local == null || local.length == 0)
				local = Path.join([Sys.getEnv("USERPROFILE"), "AppData", "Local"]);
			return Path.join([local, "Exosuit"]);
		}
		var state = Sys.getEnv("XDG_STATE_HOME");
		if (state == null || state.length == 0)
			state = Path.join([Sys.getEnv("HOME"), ".local", "state"]);
		return Path.join([state, "exosuit"]);
	}
}
