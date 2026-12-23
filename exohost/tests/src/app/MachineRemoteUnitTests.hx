package app;

import haxe.io.Bytes;
import std.rpc.MemoryTransport;
import std.rpc.MessageTransport;
import std.rpc.RpcConnection;
import std.rpc.RpcHandshake;
import std.rpc.RpcPeerOptions;
import exohost.MachineCatalog;
import exohost.remote.MachineDeviceSession;
import exohost.remote.MachineDeviceStore;
import exohost.remote.MachineRelayIds;
import exohost.remote.RelayCredentialMigration;
import exohost.remote.RelayCredentialMigration.RelayCredentialMigrationResult;
import workspace.runtime.WorkspaceCredentialStores.RelayCredentialLocation;
import workspace.runtime.FileWorkspaceCredentialStore;
import workspace.runtime.WorkspaceCredentialStores;
import workspace.service.MachineDirectoryProtocol;
import workspace.service.MachineDirectoryProtocol.MachineDirectory;
import workspace.service.MachineGrants;
import workspace.service.WorkspaceProtocol;
import workspace.transport.ForwardedStream;
import workspace.transport.ForwardedStream.PushbackTransport;
import workspace.transport.StreamMultiplexer;
import workspace.transport.StreamMultiplexer.MuxStream;
import workspace.transport.ClockTimeSource;
import workspace.transport.RpcCalls;

/**
	The machine's remote access in exohost (ADR 0005 section 4): what an owner can grant, the device store, the intro
	of a forwarded stream, and a device session served over in-memory transports (directory, open, forwarding, revoking).
	No relay, Noise or service runs here; scripts/test-machine-remote.py runs the real thing.
**/
class MachineRemoteUnitTests {
	static var failures:Int = 0;
	static var granted:Map<String, Array<String>> = [];
	static var revision:Int = 1;
	static var servicePipes:Array<MemoryTransport> = [];

	public static function run():Int {
		failures = 0;
		machineGrants();
		machineDeviceStore();
		machineRelayIds();
		relayCredentialLocation();
		privateCredentialFiles();
		relayCredentialMigration();
		forwardedIntro();
		machineDeviceSession();
		pushCapabilityAndIdleSilence();
		silentDeviceIsLetGo();
		deleteWorkspaceRevisionMonotonic();
		sessionsResponseFit();
		streamMultiplexerFragmentationAndClose();
		return failures;
	}

	static function check(condition:Bool, message:String):Void {
		if (condition)
			return;
		failures++;
		Sys.println("FAIL: " + message);
	}

	/** What an owner can grant: presets name known capabilities and round-trip, anything else is refused. */
	static function machineGrants():Void {
		for (name in [MachineGrants.PRESET_READ, MachineGrants.PRESET_EDIT, MachineGrants.PRESET_ALL]) {
			var grants = MachineGrants.preset(name);
			check(grants != null && MachineGrants.valid(grants) && MachineGrants.presetOf(grants) == name, "preset " + name + " is valid and names itself");
		}
		check(MachineGrants.preset("nonsense") == null, "an unknown preset has no grants");
		var read = MachineGrants.preset("read");
		check(read.indexOf(WorkspaceProtocol.WRITE) < 0 && MachineGrants.preset("edit").indexOf(WorkspaceProtocol.WRITE) >= 0,
			"read does not edit; edit does");
		check(!MachineGrants.valid(["workspace.read", "workspace.read"]) && !MachineGrants.valid(["made.up"]) && !MachineGrants.valid(null)
			&& MachineGrants.valid([]), "grants are known, unique and may be none");
		check(MachineGrants.presetOf(["workspace.read"]) == "custom", "a partial list is custom");
	}

	/** Paired devices and their workspaces survive a restart; a revoked device reaches nothing; a deleted workspace is forgotten. */
	static function machineDeviceStore():Void {
		var temp = Sys.systemName() == "Windows" ? Sys.getEnv("TEMP") : "/tmp";
		var base = haxe.io.Path.join([temp, "exohost-devices-" + Sys.getPid() + "-" + Std.int(Sys.time())]);
		sys.FileSystem.createDirectory(base);
		var file = haxe.io.Path.join([base, "machine-devices.json"]);
		try {
			var store = new MachineDeviceStore(file);
			var key = Bytes.alloc(32);
			key.set(0, 7);
			store.saveDevice({deviceId: "d1", staticPublicKey: key, grants: [MachineDirectoryProtocol.CAPABILITY], revoked: false});
			store.saveDevice({deviceId: "d2", staticPublicKey: key, grants: [MachineDirectoryProtocol.CAPABILITY], revoked: false});
			check(store.grantsFor("d1", "w1") == null, "pairing grants no workspace");
			var wanted = new Map<String, Array<String>>();
			wanted.set("w1", MachineGrants.preset("read"));
			wanted.set("w2", ["workspace.read"]);
			store.setGrants("d1", wanted);
			store.setGrants("d2", wanted);
			var again = new MachineDeviceStore(file);
			check(again.loadDevices().length == 2 && again.loadDevices()[0].staticPublicKey.get(0) == 7, "devices and their pins persist");
			var first = again.grantsFor("d1", "w1"), second = again.grantsFor("d1", "w2");
			check(first != null && second != null && MachineGrants.presetOf(first) == "read" && second.length == 1, "workspace grants persist");
			again.revokeDevice("d1");
			check(again.grantsFor("d1", "w1") == null && again.loadDevices()[0].revoked, "a revoked device keeps its pin and reaches nothing");
			check(again.forgetWorkspace("w1") && again.grantsFor("d2", "w1") == null && again.grantsFor("d2", "w2") != null,
				"a deleted workspace is forgotten for every device");
			check(!again.forgetWorkspace("w1"), "forgetting a workspace nobody holds changes nothing");
			var third = new MachineDeviceStore(file);
			check(third.grantsFor("d2", "w1") == null && third.loadDevices()[0].revoked, "a forgotten grant and a revocation persist");
			third.savePendingRelayRevocations(["d1", "d2"]);
			var fourth = new MachineDeviceStore(file);
			check(fourth.loadPendingRelayRevocations().length == 2 && fourth.loadPendingRelayRevocations()[0] == "d1",
				"pending relay revocations persist across restarts");
			fourth.savePendingRelayRevocations([]);
			var fifth = new MachineDeviceStore(file);
			check(fifth.loadPendingRelayRevocations().length == 0, "cleared pending relay revocations persist");
			// A bad entry is skipped, not the whole file; a file of another version is refused and never written.
			sys.io.File.saveContent(file, '{"version":1,"devices":[{"deviceId":"bad","key":"zz"},{"deviceId":"short","key":"0102"},'
				+ '{"deviceId":"good","key":"' + StringTools.lpad("", "0", 64) + '"}],"workspaces":{"good":{"w1":["workspace.read"]},"bad":7}}');
			var tolerant = new MachineDeviceStore(file);
			check(tolerant.loadDevices().length == 1 && tolerant.loadDevices()[0].deviceId == "good" && tolerant.grantsFor("good", "w1") != null,
				"bad device and grant entries are skipped");
			sys.io.File.saveContent(file, '{"version":2,"devices":[]}');
			var refused = false;
			try new MachineDeviceStore(file) catch (_:Dynamic) refused = true;
			check(refused, "a file of another version is refused");
			var unreadable = new MachineDeviceStore(file, false);
			var wrote = true;
			try unreadable.saveDevice({deviceId: "d3", staticPublicKey: key, grants: [], revoked: false}) catch (_:Dynamic) wrote = false;
			check(unreadable.unreadable && !wrote && sys.io.File.getContent(file) == '{"version":2,"devices":[]}',
				"a store over an unreadable file leaves the file alone");
		} catch (error:Dynamic)
			{ check(false, "device store: " + Std.string(error)); Sys.println(haxe.CallStack.toString(haxe.CallStack.exceptionStack())); }
		try sys.FileSystem.deleteFile(file) catch (_:Dynamic) {}
		try sys.FileSystem.deleteDirectory(base) catch (_:Dynamic) {}
	}

	/**
		The relay id per relay: a new relay gets a fresh id, a relay this machine already holds a bearer for under the
		catalog id keeps that id (its devices are paired under it), and a remembered id outlives turning remote access off.
	**/
	static function machineRelayIds():Void {
		var temp = Sys.systemName() == "Windows" ? Sys.getEnv("TEMP") : "/tmp";
		var file = haxe.io.Path.join([temp, "exohost-relay-ids-" + Sys.getPid() + "-" + Std.int(Sys.time()) + ".json"]);
		var legacy = "0123456789abcdef0123456789abcdef", fresh = "fedcba9876543210fedcba9876543210";
		try {
			var ids = new MachineRelayIds(file);
			var made = 0;
			var make = function() {
				made++;
				return fresh;
			};
			check(ids.choose("https://a.example", legacy, function(_) return false, make) == fresh && made == 1,
				"a relay this machine never used gets a fresh id");
			check(ids.choose("https://b.example", legacy, function(id) return id == legacy, make) == legacy && made == 1,
				"a relay holding this machine's bearer under the catalog id keeps that id");
			ids.remember("https://a.example", fresh);
			var again = new MachineRelayIds(file);
			check(again.remembered("https://a.example") == fresh && again.remembered("https://b.example") == null, "a remembered id persists");
			check(again.choose("https://a.example", legacy, function(_) return true, make) == fresh && made == 1,
				"a remembered id wins over the catalog id and over a new one");
			check(again.choose("https://a.example", legacy, function(_) return false, make) == fresh && made == 1,
				"an OS store (maybe locked) keeps a remembered id even when its secrets are not found");
			check(again.choose("https://a.example", legacy, function(id) return id == legacy, make, true) == legacy && made == 1,
				"in the file store a remembered id whose secrets are gone gives way to the catalog id the machine holds secrets under");
			check(again.choose("https://a.example", legacy, function(_) return false, make, true) == fresh && made == 2,
				"in the file store a remembered id whose secrets are gone is not used again: a new one is made");
			check(again.choose("https://a.example", legacy, function(_) return true, make, true) == fresh && made == 2,
				"in the file store a remembered id whose secrets are held is kept");
			var refused = false;
			try again.remember("https://c.example", "machine-1") catch (_:Dynamic) refused = true;
			check(refused, "only a 32-hex-digit id is remembered");
			var bad = false;
			try again.choose("https://d.example", null, function(_) return false, function() return "nope") catch (_:Dynamic) bad = true;
			check(bad, "a malformed fresh id is refused");
			sys.io.File.saveContent(file, "not json");
			check(new MachineRelayIds(file).remembered("https://a.example") == null, "an unreadable file remembers nothing");
		} catch (error:Dynamic)
			check(false, "relay ids: " + Std.string(error));
		try sys.FileSystem.deleteFile(file) catch (_:Dynamic) {}
	}

	/** Where relay secrets go: a test's own directory only with the loopback switch, exohost's files on macOS, else the OS store. */
	static function relayCredentialLocation():Void {
		var home = "/home/credentials";
		check(describe(WorkspaceCredentialStores.locate("Mac", null, null, home)) == "files /home/credentials",
			"macOS keeps relay secrets in exohost's private folder");
		check(describe(WorkspaceCredentialStores.locate("Windows", null, null, home)) == "os"
			&& describe(WorkspaceCredentialStores.locate("Linux", null, null, home)) == "os", "Windows and Linux keep the OS credential store");
		for (system in ["Mac", "Windows", "Linux"]) {
			check(describe(WorkspaceCredentialStores.locate(system, "/t", "1", home)) == "test /t", system + ": a test directory with the loopback switch");
			check(describe(WorkspaceCredentialStores.locate(system, "/t", null, home)).indexOf("test") < 0
				&& describe(WorkspaceCredentialStores.locate(system, "", "1", home)).indexOf("test") < 0,
				system + ": a test directory alone, or an empty one, is ignored");
		}
	}

	static function describe(location:RelayCredentialLocation):String {
		return switch (location) {
			case TestDirectory(directory): "test " + directory;
			case PrivateFiles(directory): "files " + directory;
			case OsStore: "os";
		}
	}

	static function tempBase(name:String):String {
		var temp = Sys.systemName() == "Windows" ? Sys.getEnv("TEMP") : "/tmp";
		return haxe.io.Path.join([temp, name + "-" + Sys.getPid() + "-" + Std.int(Sys.time())]);
	}

	static function removeTree(directory:String):Void {
		if (!sys.FileSystem.exists(directory))
			return;
		for (name in sys.FileSystem.readDirectory(directory)) {
			var path = haxe.io.Path.join([directory, name]);
			if (sys.FileSystem.isDirectory(path)) removeTree(path) else sys.FileSystem.deleteFile(path);
		}
		sys.FileSystem.deleteDirectory(directory);
	}

	/** The private store makes its folder 0700 and its files 0600, and refuses a folder others can read. */
	static function privateCredentialFiles():Void {
		if (Sys.systemName() == "Windows")
			return;
		var base = tempBase("exohost-credentials");
		var folder = haxe.io.Path.join([base, "credentials"]);
		try {
			sys.FileSystem.createDirectory(base);
			var store = FileWorkspaceCredentialStore.privateIn(folder);
			store.write("relay:https://a.example/machine/1", Bytes.ofString("bearer"));
			check(store.read("relay:https://a.example/machine/1").toString() == "bearer" && store.read("other") == null, "a secret round-trips");
			check(sys.FileSystem.stat(folder).mode & 511 == 448, "the folder is 0700");
			var files = sys.FileSystem.readDirectory(folder);
			check(files.length == 1 && sys.FileSystem.stat(haxe.io.Path.join([folder, files[0]])).mode & 511 == 384, "a secret's file is 0600");
			// A file an earlier build left readable by others (its atomic write took the umask) is private once written again.
			var secretFile = haxe.io.Path.join([folder, files[0]]);
			Sys.command("chmod", ["644", secretFile]);
			store.write("relay:https://a.example/machine/1", Bytes.ofString("bearer2"));
			check(sys.FileSystem.stat(secretFile).mode & 511 == 384 && store.read("relay:https://a.example/machine/1").toString() == "bearer2",
				"a secret file readable by others is made 0600 when written again");
			var open = haxe.io.Path.join([base, "open"]);
			sys.FileSystem.createDirectory(open);
			Sys.command("chmod", ["755", open]);
			var refused = false;
			try FileWorkspaceCredentialStore.privateIn(open) catch (_:Dynamic) refused = true;
			check(refused, "a folder others can read is refused");
		} catch (error:Dynamic)
			check(false, "private credential files: " + Std.string(error));
		try removeTree(base) catch (_:Dynamic) {}
	}

	/**
		Moving a relay's secrets out of an older build's keychain: all of them or none, never asking (a reader that would ask
		throws), and once per account, so a keychain that asked anyway asks at most once.
	**/
	static function relayCredentialMigration():Void {
		var base = tempBase("exohost-migration");
		var bearer = "relay:https://a.example/machine/0123", key = "noise-static:0123";
		try {
			sys.FileSystem.createDirectory(base);
			var marker = haxe.io.Path.join([base, RelayCredentialMigration.MARKER]);
			var keychain = [bearer => "b1", key => "k1"];
			var reads = 0;
			var silent = function(account:String):Null<Bytes> {
				reads++;
				return keychain.exists(account) ? Bytes.ofString(keychain.get(account)) : null;
			};
			var store = FileWorkspaceCredentialStore.privateIn(haxe.io.Path.join([base, "moved"]));
			check(RelayCredentialMigration.run([bearer, key], store, silent, marker) == Moved, "secrets the keychain gives silently are moved");
			check(store.read(bearer).toString() == "b1" && store.read(key).toString() == "k1", "the bearer and the key are in the file store");
			check(RelayCredentialMigration.run([bearer, key], store, silent, marker) == NeedsReenable && reads == 2,
				"an account is tried once: the keychain is not read again");

			var asking = FileWorkspaceCredentialStore.privateIn(haxe.io.Path.join([base, "asking"]));
			var other = "relay:https://b.example/machine/0456", otherKey = "noise-static:0456";
			keychain.set(other, "b2");
			var wouldAsk = function(account:String):Null<Bytes> {
				if (account == otherKey)
					throw "the operating-system credential store denied access";
				return silent(account);
			};
			check(RelayCredentialMigration.run([other, otherKey], asking, wouldAsk, marker) == NeedsReenable, "a key the keychain would ask for is not moved");
			check(asking.read(other) == null && asking.read(otherKey) == null, "nor is its bearer: a bearer without its key is a different machine");

			var partial = FileWorkspaceCredentialStore.privateIn(haxe.io.Path.join([base, "partial"]));
			var lone = "relay:https://d.example/machine/0abc", loneKey = "noise-static:0abc";
			keychain.set(lone, "b3");
			check(RelayCredentialMigration.run([lone, loneKey], partial, silent, marker) == NeedsReenable,
				"a bearer whose key the keychain does not hold is not moved");
			check(partial.read(lone) == null && partial.read(loneKey) == null, "nothing is written for a partial keychain");

			var empty = FileWorkspaceCredentialStore.privateIn(haxe.io.Path.join([base, "empty"]));
			check(RelayCredentialMigration.run(["relay:https://c.example/machine/0789", "noise-static:0789"], empty, silent, marker) == Absent
				&& empty.read("relay:https://c.example/machine/0789") == null, "a keychain holding nothing moves nothing");
		} catch (error:Dynamic)
			check(false, "relay credential migration: " + Std.string(error));
		try removeTree(base) catch (_:Dynamic) {}
	}

	static function hexBytes(hex:String):Bytes {
		var result = Bytes.alloc(Std.int(hex.length / 2));
		for (index in 0...result.length)
			result.set(index, Std.parseInt("0x" + hex.substr(index * 2, 2)));
		return result;
	}

	/** The intro a forwarded stream starts with is recognised and checked; a normal client's hello is not one. */
	static function forwardedIntro():Void {
		var intro = ForwardedStream.parse(ForwardedStream.intro("dev", ["workspace.read", "workspace.catalog"]));
		check(intro != null && intro.device == "dev" && intro.grants.length == 2 && intro.grants[1] == "workspace.catalog", "an intro round-trips");
		var hello = hexBytes("8101940101a6746573742f3191ae776f726b73706163652e72656164");
		check(!ForwardedStream.isIntro(hello) && ForwardedStream.parse(hello) == null, "a normal hello is not an intro");
		check(ForwardedStream.isIntro(Bytes.ofString("EXFWnot json")) && ForwardedStream.parse(Bytes.ofString("EXFWnot json")) == null,
			"a malformed intro is an intro that does not parse");
		check(ForwardedStream.parse(Bytes.ofString('EXFW{"version":2,"device":"d","grants":[]}')) == null, "an unknown intro version is refused");
		var pair = MemoryTransport.pair();
		pair.client.send(Bytes.ofString("second"));
		var pushed = new PushbackTransport(Bytes.ofString("first"), pair.server);
		check(pushed.receive().toString() == "first" && pushed.receive().toString() == "second", "a pushed-back message is read before the rest");
	}

	static function machineDeviceSession():Void {
		granted = ["w1" => MachineGrants.preset("read")];
		revision = 1;
		servicePipes = [];
		var host = new FakeMachine();
		var channel = MemoryTransport.pair();
		var clock = function() return Sys.time() * 1000;
		var session = new MachineDeviceSession("dev", channel.server, host, clock);
		var streams = new StreamMultiplexer(channel.client);
		var options = new RpcPeerOptions("test/1", [MachineDirectoryProtocol.CAPABILITY], [], 5000, 65000, 16, 400000);
		var shake = RpcHandshake.client(streams.machineStream(), new ClockTimeSource(clock), options, [MachineDirectoryProtocol.CAPABILITY]);
		var device:Null<RpcConnection> = null;
		function pump(until:Void->Bool):Bool {
			var deadline = Sys.time() + 3;
			while (!until() && Sys.time() < deadline) {
				streams.poll();
				session.poll();
				if (device == null) {
					shake.poll();
					if (shake.isFinished())
						device = shake.connection;
				} else
					device.poll(32, 400000);
			}
			return until();
		}
		check(pump(function() return device != null), "a device completes the machine handshake");
		if (device == null)
			return;
		var directory:Null<MachineDirectory> = null;
		var failure:Null<String> = null;
		RpcCalls.call(device, MachineDirectoryProtocol.DIRECTORY, {machine: null}, 2000, function(value) directory = value, function(error) failure = error.code());
		pump(function() return directory != null || failure != null);
		check(directory != null && directory.machine == "machine-1" && directory.workspaces.length == 1 && directory.workspaces[0].workspace == "w1"
			&& directory.workspaces[0].status == "idle", "the directory lists only the granted workspace");
		directory = null;
		RpcCalls.call(device, MachineDirectoryProtocol.DIRECTORY, {machine: "machine-other"}, 2000, function(value) directory = value, function(error) failure = error.code());
		pump(function() return failure != null);
		check(failure == "machine_mismatch", "a directory for another machine is refused");
		failure = null;
		RpcCalls.call(device, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-1", workspace: "w2"}}, 2000, function(_) {}, function(error) failure = error.code());
		pump(function() return failure != null);
		check(failure == "unknown_workspace", "opening a workspace that is not granted is refused as if it did not exist");
		failure = null;
		RpcCalls.call(device, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-1", workspace: "nope"}}, 2000, function(_) {}, function(error) failure = error.code());
		pump(function() return failure != null);
		check(failure == "unknown_workspace", "opening a workspace that does not exist gives the same answer");
		failure = null;
		RpcCalls.call(device, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-x", workspace: "w1"}}, 2000, function(_) {}, function(error) failure = error.code());
		pump(function() return failure != null);
		check(failure == "machine_mismatch", "a ref to another machine is refused");
		var opened:Null<Int> = null;
		failure = null;
		RpcCalls.call(device, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-1", workspace: "w1"}}, 2000, function(value) opened = value.stream,
			function(error) failure = error.code());
		pump(function() return opened != null || failure != null);
		check(opened != null && opened > 0 && servicePipes.length == 1, "a granted workspace opens a stream to its service");
		if (opened == null)
			return;
		// Frames pass both ways, unread.
		var stream = streams.open(opened);
		var service = servicePipes[0];
		stream.send(Bytes.ofString("to-service"));
		var arrived:Null<String> = null;
		pump(function() {
			var message = service.receive();
			if (message != null)
				arrived = message.toString();
			return arrived != null;
		});
		check(arrived == "to-service", "device frames reach the service unread");
		service.send(Bytes.ofString("from-service"));
		var got:Null<String> = null;
		pump(function() {
			var message = stream.receive();
			if (message != null)
				got = message.toString();
			return got != null;
		});
		check(got == "from-service", "service frames reach the device on the stream");
		// A device holds at most STREAMS_PER_WORKSPACE streams in one workspace, so it cannot fill the service's connections.
		var extra = 0;
		failure = null;
		for (_ in 1...MachineDeviceSession.STREAMS_PER_WORKSPACE) {
			var answered = false;
			RpcCalls.call(device, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-1", workspace: "w1"}}, 2000, function(_) {
				extra++;
				answered = true;
			}, function(error) {
				failure = error.code();
				answered = true;
			});
			pump(function() return answered);
		}
		check(extra == MachineDeviceSession.STREAMS_PER_WORKSPACE - 1 && failure == null, "a device may open several streams to one workspace");
		RpcCalls.call(device, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-1", workspace: "w1"}}, 2000, function(_) {}, function(error) failure = error.code());
		pump(function() return failure != null);
		check(failure == "too_many_streams", "one more stream to that workspace is refused");
		failure = null;
		// Removing the grant closes the stream on both ends.
		granted = new Map<String, Array<String>>();
		revision++;
		pump(function() return !stream.isOpen());
		check(!stream.isOpen() && !service.isOpen(), "removing a grant closes the device's stream and the service's");
		directory = null;
		RpcCalls.call(device, MachineDirectoryProtocol.DIRECTORY, {machine: null}, 2000, function(value) directory = value, function(error) failure = error.code());
		pump(function() return directory != null);
		check(directory != null && directory.workspaces.length == 0, "the directory shrinks with the grants");
		session.close();
		check(!session.isOpen(), "closing the session closes the channel");
	}

	/** Push capability negotiation, immediate CHANGED notifications on revision bumps, and zero notifications while idle. */
	static function pushCapabilityAndIdleSilence():Void {
		granted = ["w1" => MachineGrants.preset("read")];
		revision = 10;
		servicePipes = [];
		var host = new FakeMachine();
		var channel = MemoryTransport.pair();
		var clock = function() return Sys.time() * 1000;
		var session = new MachineDeviceSession("dev", channel.server, host, clock);
		var streams = new StreamMultiplexer(channel.client);
		var offered = [MachineDirectoryProtocol.CAPABILITY, MachineDirectoryProtocol.PUSH_CAPABILITY];
		var options = new RpcPeerOptions("test/1", offered, [MachineDirectoryProtocol.CAPABILITY], 5000, 65000, 16, 400000);
		var shake = RpcHandshake.client(streams.machineStream(), new ClockTimeSource(clock), options, offered);
		var device:Null<RpcConnection> = null;
		var negotiated:Array<String> = [];
		function pump(until:Void->Bool):Bool {
			var deadline = Sys.time() + 3;
			while (!until() && Sys.time() < deadline) {
				streams.poll();
				session.poll();
				if (device == null) {
					shake.poll();
					if (shake.isFinished()) {
						device = shake.connection;
						negotiated = shake.capabilities();
					}
				} else
					device.poll(32, 400000);
			}
			return until();
		}
		check(pump(function() return device != null), "push-capable device completes machine handshake");
		if (device == null) return;
		check(negotiated.indexOf(MachineDirectoryProtocol.PUSH_CAPABILITY) >= 0,
			"MachineDeviceSession negotiates machine.directory.push with push-capable clients");
		var notifications:Array<Int> = [];
		device.onNotification(MachineDirectoryProtocol.CHANGED, MachineDirectoryProtocol.decodeChange, function(change) {
			notifications.push(change.revision);
		});
		var gotDir = false;
		RpcCalls.call(device, MachineDirectoryProtocol.DIRECTORY, {machine: null}, 2000, function(_) gotDir = true, function(_) {});
		check(pump(function() return gotDir), "initial DIRECTORY succeeds");
		// Idle polling must emit zero CHANGED notifications.
		for (_ in 0...60) {
			streams.poll();
			session.poll();
			device.poll(32, 400000);
		}
		check(notifications.length == 0, "idle MachineDeviceSession emits zero CHANGED notifications");
		// Revision bump pushes CHANGED immediately.
		revision = 11;
		check(pump(function() return notifications.length == 1 && notifications[0] == 11),
			"revision bump immediately pushes CHANGED with new revision");
		// Further idle ticks emit nothing more.
		for (_ in 0...40) {
			streams.poll();
			session.poll();
			device.poll(32, 400000);
		}
		check(notifications.length == 1, "no duplicate CHANGED notifications after revision is delivered");
		session.close();
		streams.close();
	}

	/**
		A device that is gone behind a connection that stays open (a killed emulator) is let go, which closes its service
		pipes; one that is only idle stays, also when it knows no PING. Time is the test's own.
	**/
	static function silentDeviceIsLetGo():Void {
		granted = ["w1" => MachineGrants.preset("edit")];
		revision = 1;
		servicePipes = [];
		var now = 1000.0;
		var clock = function() return now;
		var channel = MemoryTransport.pair();
		var session = new MachineDeviceSession("dev", channel.server, new FakeMachine(), clock);
		var streams = new StreamMultiplexer(channel.client);
		var offered = [MachineDirectoryProtocol.CAPABILITY];
		var options = new RpcPeerOptions("test/1", offered, offered, 5000, 65000, 16, 400000);
		var shake = RpcHandshake.client(streams.machineStream(), new ClockTimeSource(clock), options, offered);
		var device:Null<RpcConnection> = null;
		function turn():Void {
			streams.poll();
			var connected = device;
			if (connected != null)
				connected.poll(32, 400000);
			else {
				shake.poll();
				if (shake.isFinished()) device = shake.connection;
			}
			session.poll();
		}
		for (_ in 0...20) turn();
		var connected = device;
		check(connected != null, "device without a PING handler completes the machine handshake");
		if (connected == null) return;
		var opened = false;
		RpcCalls.call(connected, MachineDirectoryProtocol.OPEN, {ref: {machine: "machine-1", workspace: "w1"}, start: true}, 2000,
			function(_) opened = true, function(_) {});
		for (_ in 0...20) turn();
		check(opened && servicePipes.length == 1, "device opens a service stream");

		// Ten idle minutes with the app running: only its RPC peer answers.
		for (_ in 0...600) {
			now += 1000;
			turn();
			turn();
		}
		check(session.isOpen() && servicePipes[0].isOpen(), "an idle device that is there keeps its session and streams");

		// The app is gone, its connection is not: nothing reads or answers any more.
		var goneAt = now;
		while (session.isOpen() && now - goneAt < 600000) {
			now += 1000;
			session.poll();
		}
		var limit = MachineDeviceSession.SILENCE_MS + MachineDeviceSession.ANSWER_MS;
		check(!session.isOpen() && session.unresponsive, "a device that does not answer is let go");
		check(now - goneAt <= limit + 2000, "it is let go within " + limit + " ms, took " + (now - goneAt));
		check(!servicePipes[0].isOpen(), "its service pipe closes, so the service frees what it held");

		// A machine that was not polled for long (a stall) asks first instead of ending the session unasked.
		var second = MemoryTransport.pair();
		var stalled = new MachineDeviceSession("dev", second.server, new FakeMachine(), clock);
		var other = new StreamMultiplexer(second.client);
		var greeting = RpcHandshake.client(other.machineStream(), new ClockTimeSource(clock), options, offered);
		for (_ in 0...20) {
			other.poll();
			if (!greeting.isFinished()) greeting.poll();
			stalled.poll();
		}
		check(greeting.connection != null, "second device completes the machine handshake");
		now += 300000;
		stalled.poll();
		check(stalled.isOpen(), "a stalled machine asks before it lets a device go");
		stalled.close();
		check(!stalled.unresponsive, "a session closed for another reason is not reported as unresponsive");
		other.close();
		streams.close();
	}

	/** Deleting a granted revision==1 workspace (and renaming the machine) strictly bumps revision and pushes CHANGED. */
	static function deleteWorkspaceRevisionMonotonic():Void {
		var base = tempBase("exohost-rev-monotonic");
		try {
			sys.FileSystem.createDirectory(base);
			var catalog = new MachineCatalog(haxe.io.Path.join([base, "machine.json"]));
			var store = new MachineDeviceStore(haxe.io.Path.join([base, "machine-devices.json"]));
			var key = Bytes.alloc(32);
			key.set(0, 3);
			store.saveDevice({deviceId: "dev", staticPublicKey: key, grants: [MachineDirectoryProtocol.CAPABILITY], revoked: false});
			var ws = catalog.create("Alpha", []);
			check(ws.revision == 1, "newly created workspace starts at revision 1");
			var grantsMap = new Map<String, Array<String>>();
			grantsMap.set(ws.id, MachineGrants.preset("read"));
			store.setGrants("dev", grantsMap);
			var host = new CatalogBackedMachine(catalog, store);
			var channel = MemoryTransport.pair();
			var clock = function() return Sys.time() * 1000;
			var session = new MachineDeviceSession("dev", channel.server, host, clock);
			var streams = new StreamMultiplexer(channel.client);
			var offered = [MachineDirectoryProtocol.CAPABILITY, MachineDirectoryProtocol.PUSH_CAPABILITY];
			var options = new RpcPeerOptions("test/1", offered, [MachineDirectoryProtocol.CAPABILITY], 5000, 65000, 16, 400000);
			var shake = RpcHandshake.client(streams.machineStream(), new ClockTimeSource(clock), options, offered);
			var device:Null<RpcConnection> = null;
			function pump(until:Void->Bool):Bool {
				var deadline = Sys.time() + 3;
				while (!until() && Sys.time() < deadline) {
					streams.poll();
					session.poll();
					if (device == null) {
						shake.poll();
						if (shake.isFinished()) device = shake.connection;
					} else
						device.poll(32, 400000);
				}
				return until();
			}
			check(pump(function() return device != null), "catalog-backed device completes handshake");
			var conn = device;
			if (conn == null) {
				session.close();
				streams.close();
				try removeTree(base) catch (_:Dynamic) {}
				return;
			}
			var changes:Array<Int> = [];
			conn.onNotification(MachineDirectoryProtocol.CHANGED, MachineDirectoryProtocol.decodeChange, function(c) changes.push(c.revision));
			var dir:Null<MachineDirectory> = null;
			RpcCalls.call(conn, MachineDirectoryProtocol.DIRECTORY, {machine: null}, 2000, function(v) dir = v, function(_) {});
			check(pump(function() return dir != null), "initial catalog-backed DIRECTORY succeeds");
			var initialDir = dir;
			check(initialDir != null && initialDir.workspaces.length == 1, "granted revision==1 workspace appears in directory");
			var revBeforeDelete = host.revision();
			var catalogRevBeforeDelete = catalog.revision;
			// Exact sequence ExohostDaemon runs on workspace-delete: delete from catalog, then forgetWorkspace in remote store.
			catalog.delete(ws.id);
			host.workspaceDeleted(ws.id);
			check(catalog.revision > catalogRevBeforeDelete, "MachineCatalog.delete strictly bumps catalog.revision");
			check(host.revision() > revBeforeDelete, "deleting a granted revision==1 workspace strictly bumps host revision (no cancellation)");
			check(pump(function() return changes.length == 1 && changes[0] == host.revision()),
				"deleting a granted revision==1 workspace immediately pushes CHANGED");
			dir = null;
			RpcCalls.call(conn, MachineDirectoryProtocol.DIRECTORY, {machine: null}, 2000, function(v) dir = v, function(_) {});
			check(pump(function() return dir != null), "post-delete DIRECTORY succeeds");
			var afterDeleteDir = dir;
			check(afterDeleteDir != null && afterDeleteDir.workspaces.length == 0, "deleted workspace is gone from directory");
			// Renaming the machine also strictly bumps catalog.revision and pushes CHANGED.
			var revBeforeRename = host.revision();
			catalog.renameMachine("RenamedBox");
			check(host.revision() > revBeforeRename, "MachineCatalog.renameMachine strictly bumps revision");
			check(pump(function() return changes.length == 2 && changes[1] == host.revision()),
				"renaming the machine immediately pushes CHANGED");
			session.close();
			streams.close();
		} catch (error:Dynamic)
			check(false, "deleteWorkspaceRevisionMonotonic: " + Std.string(error));
		try removeTree(base) catch (_:Dynamic) {}
	}

	/** Oversized SESSIONS replies are bounded below MachineStreamFrame.MAX_PAYLOAD instead of throwing. */
	static function sessionsResponseFit():Void {
		var entries:Array<workspace.service.MachineDirectoryProtocol.MachineSessionEntry> = [];
		var longText = StringTools.lpad("", "x", 500);
		for (i in 0...300)
			entries.push({
				id: "session-" + i,
				name: "Session " + i,
				workspace: "w1",
				workspaceName: "Workspace One",
				groupPath: ["g1"],
				groupNames: ["Group One"],
				kind: "terminal",
				state: "idle",
				lastActive: i * 1000.0,
				last: longText
			});
		var budget = workspace.service.MachineDirectoryProtocol.MachineStreamFrame.MAX_PAYLOAD - 512;
		var fitted = MachineDeviceSession.fitSessions(entries, ["w-offline"], budget);
		var encoded = MachineDirectoryProtocol.SESSIONS.encodeResponse(fitted);
		check(encoded.length <= budget && fitted.sessions.length > 0 && fitted.unavailable.length == 1,
			"fitSessions bounds oversized SESSIONS replies under the frame limit");
	}

	/** StreamMultiplexer fragments messages > 65487 B up to 256 KiB cleanly and prioritizes CLOSE frames under backpressure. */
	static function streamMultiplexerFragmentationAndClose():Void {
		var pair = MemoryTransport.pair(4 * 1024 * 1024, 128);
		var left = new StreamMultiplexer(pair.client);
		var right = new StreamMultiplexer(pair.server);
		var sLeft = left.open(1);
		var sRight = right.open(1);
		check(sLeft != null && sRight != null, "mux opens stream 1 on both ends");
		if (sLeft == null || sRight == null) return;
		var big = Bytes.alloc(150000);
		for (i in 0...big.length) big.set(i, i & 0xff);
		check(sLeft.send(big), "mux sends a 150 KiB fragmented message");
		for (_ in 0...8) { left.poll(); right.poll(); }
		var received = sRight.receive();
		var same = received != null && received.length == big.length && received.get(0) == 0 && received.get(65487) == (65487 & 0xff)
			&& received.get(big.length - 1) == ((big.length - 1) & 0xff);
		check(same && sLeft.isOpen() && sRight.isOpen(), "mux reassembles fragmented 150 KiB message without closing stream");
		// Single-frame messages continue to round-trip identically.
		var small = Bytes.ofString("hello-single");
		check(sRight.send(small), "mux sends single-frame message");
		left.poll();
		var gotSmall = sLeft.receive();
		check(gotSmall != null && gotSmall.toString() == "hello-single", "mux single-frame message round-trips");
		// CLOSE frame is not dropped even when OUTBOX_FRAMES is full.
		var tightPair = MemoryTransport.pair(1024 * 1024, 1);
		var sender = new StreamMultiplexer(tightPair.client);
		var receiver = new StreamMultiplexer(tightPair.server);
		var a = sender.open(1), b = sender.open(2);
		var ra = receiver.open(1), rb = receiver.open(2);
		check(a != null && b != null && ra != null && rb != null, "tight mux opens two streams");
		if (a != null && b != null && ra != null && rb != null) {
			var payload = Bytes.ofString("fill");
			while (a.send(payload)) {}
			b.close();
			for (_ in 0...128) {
				sender.poll();
				receiver.poll();
				while (ra.receive() != null) {}
				if (!rb.isOpen()) break;
			}
			check(!rb.isOpen(), "CLOSE frame is delivered even when data outbox was full");
		}
		left.close();
		right.close();
		sender.close();
		receiver.close();
	}

	public static function currentRevision():Int
		return revision;

	public static function currentGrants():Map<String, Array<String>>
		return granted;

	public static function addPipe(pipe:MemoryTransport):Void
		servicePipes.push(pipe);
}

/** The machine a device session serves in the unit test: grants come from the test, services are in-memory pipes. */
private class FakeMachine implements MachineSessionHost {
	public function new() {}

	public function machineId():String
		return "machine-1";

	public function revision():Int
		return MachineRemoteUnitTests.currentRevision();

	public function grantsFor(deviceId:String, workspace:String):Null<Array<String>>
		return deviceId == "dev" ? MachineRemoteUnitTests.currentGrants().get(workspace) : null;

	public function directory(deviceId:String):MachineDirectory {
		var listed = [for (workspace => grants in MachineRemoteUnitTests.currentGrants()) {workspace: workspace, name: "Workspace " + workspace, status: "idle", grants: grants}];
		return {machine: "machine-1", name: "test", revision: revision(), workspaces: listed, relay: null};
	}

	public function listSessions(deviceId:String):exohost.remote.DeferredReply {
		var reply = new exohost.remote.DeferredReply();
		reply.resolve({ok: true, sessions: [], unavailable: []});
		return reply;
	}

	public function openService(deviceId:String, workspace:String, grants:Array<String>, start:Bool,
			done:(Null<MessageTransport>, Null<workspace.client.OpenedService>, Null<String>) -> Void):Void {
		var pipe = MemoryTransport.pair();
		MachineRemoteUnitTests.addPipe(pipe.client);
		done(pipe.server, {endpoint: "", generation: StringTools.lpad("", "a", 32), root: "/w/" + workspace}, null);
	}
}

/** Real MachineCatalog + MachineDeviceStore host mirror of MachineRemote.revision() for monotonic delete/rename tests. */
private class CatalogBackedMachine implements MachineSessionHost {
	final catalog:MachineCatalog;
	final store:MachineDeviceStore;
	var version:Int = 0;

	public function new(catalog:MachineCatalog, store:MachineDeviceStore) {
		this.catalog = catalog;
		this.store = store;
	}

	public function workspaceDeleted(workspace:String):Void {
		if (store.forgetWorkspace(workspace))
			version++;
	}

	public function machineId():String
		return catalog.state.id;

	public function revision():Int
		return version + catalog.revision;

	public function grantsFor(deviceId:String, workspace:String):Null<Array<String>>
		return store.grantsFor(deviceId, workspace);

	public function directory(deviceId:String):MachineDirectory {
		var listed:Array<workspace.service.MachineDirectoryProtocol.MachineWorkspaceEntry> = [];
		for (entry in catalog.state.workspaces) {
			var grants = store.grantsFor(deviceId, entry.id);
			if (grants != null)
				listed.push({workspace: entry.id, name: entry.name, status: MachineDirectoryProtocol.IDLE, grants: grants});
		}
		return {machine: catalog.state.id, name: catalog.state.name, revision: revision(), workspaces: listed, relay: null};
	}

	public function listSessions(deviceId:String):exohost.remote.DeferredReply {
		var reply = new exohost.remote.DeferredReply();
		reply.resolve({ok: true, sessions: [], unavailable: []});
		return reply;
	}

	public function openService(deviceId:String, workspace:String, grants:Array<String>, start:Bool,
			done:(Null<MessageTransport>, Null<workspace.client.OpenedService>, Null<String>) -> Void):Void
		done(null, null, "workspace_unavailable");
}
