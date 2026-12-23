package app;

import exohost.MachineCatalog.MachineState;
import exohost.MachineCatalog.MachineWorkspace;
import haxe.Int64;
import haxe.Json;
import haxe.io.Bytes;
import haxeon.platform.app.Runtime;
import std.rpc.MemoryTransport;
import std.rpc.MessageTransport;
import std.rpc.RpcConnectAttempt;
import std.rpc.RpcConnection;
import std.rpc.RpcConnector;
import std.rpc.RpcError;
import std.rpc.RpcHandshake;
import std.rpc.RpcPeerOptions;
import haxeon.ui.core.RenderNode;
import noisekit.NoiseSession;
import sys.FileSystem;
import testing.TestEndpoint;
import ui.ExosuitApp;
import ui.ExosuitPalette;
import ui.TerminalPane;
import ui.WorkbenchMachine;
import ui.WorkbenchMachineView;
import ui.shell.phone.PhoneCore;
import ui.shell.phone.PhoneShell;
import ui.shell.phone.SessionList;
import workspace.client.DeviceMachine;
import workspace.client.DevicePairing;
import workspace.client.DevicePairing.PairedMachine;
import workspace.client.DevicePairing.PairedMachines;
import workspace.client.MachineClient;
import workspace.client.PairingLink;
import workspace.client.RemoteMachines;
import workspace.client.RpcWorkspaceWorkbenchClient;
import workspace.client.WorkspaceLink;
import workspace.client.WorkspaceWorkbenchClient;
import workspace.service.MachineDirectoryProtocol;
import workspace.service.MachineDirectoryProtocol.MachineDirectory;
import workspace.service.MachineDirectoryProtocol.MachineStreamFrame;
import workspace.service.WorkspaceAgentProtocol;
import workspace.service.WorkspaceTerminalProtocol;
import workspace.service.WorkspaceTerminalProtocol.TerminalInfo;
import workspace.service.WorkspaceTerminalProtocol.TerminalRecord;
import workspace.sessions.SessionIndex;
import workspace.sessions.SessionIndex.SessionEntry;
import workspace.sessions.SessionIndex.SessionKind;
import workspace.sessions.SessionIndex.SessionSectioning;
import workspace.sessions.SessionIndex.SessionState;
import workspace.transport.ClockTimeSource;
import workspace.transport.MachineKeys;
import workspace.transport.NativeRpcHub;
import workspace.transport.NoiseClientHandshake;
import workspace.transport.NoiseMessageTransport;
import workspace.transport.NoisePairingCode;
import workspace.transport.NoisePrologue;
import workspace.transport.NoiseServerHandshake;
import workspace.transport.StreamMultiplexer;

/** In-memory PairedMachines store with configurable write failure for DevicePairing & RemoteMachines tests. */
private class MemoryPairedStore implements PairedMachines {
	public var list:Array<PairedMachine> = [];
	public var failPut = false;
	public var removed:Array<String> = [];

	public function new(?initial:Array<PairedMachine>) {
		if (initial != null) list = initial.copy();
	}

	public function paired():Array<PairedMachine> return list;

	public function put(device:PairedMachine, done:Bool->Void):Void {
		if (failPut) {
			done(false);
			return;
		}
		list = [for (entry in list) if (entry.machineId != device.machineId || entry.deviceId != device.deviceId) entry];
		list.push(device);
		done(true);
	}

	public function remove(machineId:String, deviceId:String, done:Bool->Void):Void {
		removed.push(machineId + ":" + deviceId);
		list = [for (entry in list) if (entry.machineId != machineId || entry.deviceId != deviceId) entry];
		done(true);
	}

	public function learn(machineId:String, deviceId:String, name:String):Void {
		for (entry in list)
			if (entry.machineId == machineId && entry.deviceId == deviceId)
				entry.name = name;
	}
}

private class DoneAttempt implements RpcConnectAttempt {
	public function new() {}
	public function cancel():Void {}
}

/** Scripted RpcConnector for headless DeviceMachine tests (connects, disconnects, and terminal refusals). */
private class ScriptedConnector implements RpcConnector {
	public var nextTransport:Null<MessageTransport>;
	public var nextError:Null<RpcError>;
	public var attempts = 0;

	public function new() {}

	public function connect(complete:Result<MessageTransport, RpcError>->Void):RpcConnectAttempt {
		attempts++;
		var transport = nextTransport;
		nextTransport = null;
		if (transport != null) {
			complete(Ok(transport));
			return new DoneAttempt();
		}
		var err = nextError;
		complete(Err(err != null ? err : Disconnected(true)));
		return new DoneAttempt();
	}
}

/** Headless WorkbenchMachine backing PhoneShell & PhoneCore tests without desktop exohost. */
private class FakePhoneWorkbenchMachine implements WorkbenchMachine {
	public final machineState:MachineState;
	public final index:SessionIndex = new SessionIndex();
	public var openId:Null<String> = null;
	public var openedRequests:Array<String> = [];
	public var clients:Map<String, WorkspaceWorkbenchClient> = [];
	public var revision = 1;

	public function new(name:String, workspaces:Array<MachineWorkspace>) {
		machineState = {id: "machine-1", name: name, workspaces: workspaces};
	}

	public function view():WorkbenchMachineView
		return {machine: machineState, error: null, openWorkspace: openId, revision: revision, manages: false};

	public function workspaceById(id:Null<String>):Null<MachineWorkspace> {
		if (id == null) return null;
		for (ws in machineState.workspaces) if (ws.id == id) return ws;
		return null;
	}

	public function current():Null<String> return openId;

	public function open(entry:MachineWorkspace):Void {
		openedRequests.push(entry.id);
		openId = entry.id;
		revision++;
	}

	public function linkOf(id:String):Null<WorkspaceLink> return null;
	public function useLink(entry:MachineWorkspace):Null<WorkspaceLink> return null;
	public function readLink(entry:MachineWorkspace):Void {}
	public function shown(id:String):Null<WorkspaceWorkbenchClient> return clients.get(id);
	public function exohost():Null<MachineClient> return null;
	public function sessionIndex():SessionIndex return index;
}

@:access(workspace.client.DevicePairing)
@:access(ui.ExosuitApp)
@:access(ui.TerminalTabs)
class PhoneClientTestMain {
	static function require(ok:Bool, message:String):Void {
		if (!ok) throw message;
	}

	static function repeat(ch:String, count:Int):String {
		var buf = new StringBuf();
		for (_ in 0...count) buf.add(ch);
		return buf.toString();
	}

	static function wipe(bytes:Null<Bytes>):Void {
		if (bytes != null) for (index in 0...bytes.length) bytes.set(index, 0);
	}

	static function removeTree(folder:String):Void {
		if (!FileSystem.exists(folder)) return;
		for (name in FileSystem.readDirectory(folder)) {
			var path = folder + "/" + name;
			if (FileSystem.isDirectory(path)) removeTree(path);
			else FileSystem.deleteFile(path);
		}
		FileSystem.deleteDirectory(folder);
	}

	static function drainHostBridge():Void {
		while (HostBridge.take() != null) {}
	}

	static function takeHostFrame():Null<{kind:Int, id:Int, payload:Bytes}> {
		var frame = HostBridge.take();
		if (frame == null) return null;
		require(frame.length >= 5, "HostBridge frame shorter than 5-byte header");
		var kind = frame.get(0);
		var id = (frame.get(1) << 24) | (frame.get(2) << 16) | (frame.get(3) << 8) | frame.get(4);
		return {kind: kind, id: id, payload: frame.sub(5, frame.length - 5)};
	}

	static function collectText(root:RenderNode):String {
		var parts:Array<String> = [];
		root.walk(function(node) {
			if (node.text != null && node.text.length > 0) parts.push(node.text);
			if (node.semantics != null && node.semantics.label != null && node.semantics.label.length > 0) parts.push(node.semantics.label);
		});
		return parts.join("\n");
	}

	static function findByLabel(root:RenderNode, label:String):Null<RenderNode> {
		var found:Null<RenderNode> = null;
		root.walk(function(node) {
			if (found == null && node.semantics != null && node.semantics.label == label) found = node;
		});
		return found;
	}

	static function withCleanup(cleanup:Void->Void, body:Void->Void):Void {
		try {
			body();
		} catch (error:Dynamic) {
			cleanup();
			throw error;
		}
		cleanup();
	}

	static function withTempDir(body:String->Void):Void {
		var base = Sys.getEnv("TEMP");
		if (base == null || base.length == 0) base = Sys.getEnv("TMPDIR");
		if (base == null || base.length == 0) base = "/tmp";
		var folder = base + "/exosuit-phone-client-" + Std.int(Sys.time()) + "-" + Std.random(1000000);
		FileSystem.createDirectory(folder);
		withCleanup(function() removeTree(folder), function() body(folder));
	}

	static function main():Int {
		try {
			withTempDir(function(folder) {
				testPairingLink();
				testPhoneCredentials();
				testDevicePairing();
				testDeviceMachineAndRemoteMachines();
				testDeviceMachinePushAndFallback();
				testAgentViewPushAndFallback();
				testPhoneShellAndCore(folder);
			});
		} catch (error:Dynamic) {
			Sys.println("FAIL: " + Std.string(error) + haxe.CallStack.toString(haxe.CallStack.exceptionStack()));
			return 1;
		}
		Sys.println("PASS: phone client PairingLink, PhoneCredentials, DevicePairing, DeviceMachine, RemoteMachines, PhoneCore, PhoneShell and MachinesScreen");
		return 0;
	}

	// ---- 1. PairingLink & SAS derivation

	static function testPairingLink():Void {
		var relayId = "0123456789abcdef0123456789abcdef";
		var deviceId = "fedcba9876543210fedcba9876543210";
		var secret = repeat("a", 64);
		var machineKeys = NoiseSession.generateKeypair();
		var otherKeys = NoiseSession.generateKeypair();
		var fp = MachineKeys.fingerprint(machineKeys.publicKey);
		require(MachineKeys.isFingerprint(fp), "MachineKeys.fingerprint must return 32 lowercase hex digits");

		// Valid wss:// link with #mk= fingerprint.
		var rawWss = 'wss://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}';
		var pinned = PairingLink.parse(rawWss + MachineKeys.URL_FRAGMENT + fp);
		if (pinned == null) throw "valid wss:// link with #mk= must parse";
		require(pinned.socketUrl == rawWss, "socketUrl must strip #mk= so the relay never sees the fingerprint");
		require(pinned.origin == "https://relay.example", "wss:// must derive https:// origin");
		require(pinned.relayId == relayId && pinned.deviceId == deviceId && pinned.machineKey == fp,
			"parsed relayId, deviceId, or machineKey did not match");
		require(pinned.admits(machineKeys.publicKey), "admits() must accept matching machine public key");
		require(!pinned.admits(otherKeys.publicKey), "admits() must reject a different machine public key");
		require(!pinned.admits(Bytes.alloc(16)), "admits() must reject short keys");

		// Explicit port preservation and P2-9 loopback ws:// gating.
		var withPort = PairingLink.parse('wss://relay.example:8443/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}#mk=${fp}');
		require(withPort != null && withPort.origin == "https://relay.example:8443", "custom WSS port must be preserved");
		var loopbackUrl = 'ws://127.0.0.1:8787/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}#mk=${fp}';
		var loopbackHostUrl = 'ws://localhost:8787/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}';
		require(PairingLink.parse(loopbackUrl, false) == null,
			"P2-9: ws://127.0.0.1 must be rejected when allowLoopbackHttp=false");
		var explicitLoopback = PairingLink.parse(loopbackUrl, true);
		require(explicitLoopback != null && explicitLoopback.origin == "http://127.0.0.1:8787",
			"ws://127.0.0.1 must parse when allowLoopbackHttp=true");
		var priorLoopback = Sys.getEnv("EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP");
		withCleanup(function() Sys.putEnv("EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP", priorLoopback == null ? "" : priorLoopback), function() {
			Sys.putEnv("EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP", "");
			#if !debug
			require(PairingLink.parse(loopbackUrl) == null,
				"P2-9: ws://127.0.0.1 must be rejected without EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP=1");
			#end
			Sys.putEnv("EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP", "1");
			var loopbackIp = PairingLink.parse(loopbackUrl);
			require(loopbackIp != null && loopbackIp.origin == "http://127.0.0.1:8787", "ws://127.0.0.1 must parse when EXOSUIT_RELAY_ALLOW_LOOPBACK_HTTP=1");
			var loopbackHost = PairingLink.parse(loopbackHostUrl);
			if (loopbackHost == null) throw "ws://localhost without #mk= must parse as legacy link";
			require(loopbackHost.origin == "http://localhost:8787" && loopbackHost.machineKey == null,
				"ws://localhost without #mk= must parse as legacy link");
			require(loopbackHost.admits(otherKeys.publicKey), "legacy link without #mk= admits any key (code check only)");
		});

		// Raw exosuit:// deep-link scheme must not pass PairingLink.parse directly.
		require(PairingLink.parse('exosuit://pair?u=wss%3A%2F%2Frelay.example%2Fv1%2Fmachines%2F${relayId}%2Fpair%2F${deviceId}%3Fsecret%3D${secret}%23mk%3D${fp}') == null,
			"raw exosuit:// scheme must not pass PairingLink.parse directly");

		// Reject malformed links, malformed #mk=, and untrusted schemes.
		var rejected = [
			null,
			"",
			"not a url",
			'ws://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}#mk=${fp}',
			'https://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}#mk=${fp}',
			'http://127.0.0.1:8787/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}',
			'ftp://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}',
			'javascript:alert(1)',
			rawWss + "#mk=",
			rawWss + "#mk=deadbeef",
			rawWss + "#mk=" + fp.toUpperCase(),
			rawWss + "#other=" + fp,
			'wss://relay.example:0/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}',
			'wss://relay.example:65536/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}',
			'wss://relay.example/v1/machines/${relayId.toUpperCase()}/pair/${deviceId}?secret=${secret}',
			'wss://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=short'
		];
		for (bad in rejected)
			require(PairingLink.parse(bad) == null, "malformed or untrusted link was accepted: " + Std.string(bad));

		// SAS code derivation consistency across a real Noise XX handshake.
		var hash = Bytes.alloc(32);
		for (i in 0...32) hash.set(i, i + 1);
		var sas1 = NoisePairingCode.fromHandshakeHash(hash);
		var sas2 = NoisePairingCode.fromHandshakeHash(hash);
		require(sas1 == sas2 && ~/^[0-9]{3} [0-9]{3}$/.match(sas1), "SAS code must be deterministic 6-digit format: " + sas1);
		var threw = false;
		try NoisePairingCode.fromHandshakeHash(Bytes.alloc(16)) catch (_:Dynamic) threw = true;
		require(threw, "NoisePairingCode must reject short transcript hashes");

		var deviceKeys = NoiseSession.generateKeypair();
		var pair = MemoryTransport.pair();
		var prologue = NoisePrologue.encode(relayId, deviceId);
		var sTransport:Null<NoiseMessageTransport> = null, cTransport:Null<NoiseMessageTransport> = null;
		var sShake = new NoiseServerHandshake(pair.server, machineKeys.privateKey, null, prologue, function() return 0.0, function(t) sTransport = t);
		var cShake = new NoiseClientHandshake(pair.client, deviceKeys.privateKey, null, prologue, function() return 0.0, function(t) cTransport = t);
		for (_ in 0...16) { sShake.poll(); cShake.poll(); }
		var sHash = sShake.transcriptHash, cHash = cShake.transcriptHash, cRemote = cShake.remoteStaticKey;
		if (sHash == null || cHash == null) throw "Noise XX handshake did not produce transcript hashes";
		require(NoisePairingCode.fromHandshakeHash(sHash) == NoisePairingCode.fromHandshakeHash(cHash),
			"Noise XX peers must derive identical SAS codes");
		require(cRemote != null && pinned.admits(cRemote),
			"PairingLink.admits() must accept remote static key from Noise handshake");
		if (sTransport != null) sTransport.close();
		if (cTransport != null) cTransport.close();
		wipe(machineKeys.privateKey);
		wipe(otherKeys.privateKey);
		wipe(deviceKeys.privateKey);
	}

	// ---- 2. PhoneCredentials & HostBridge vault persistence

	static function testPhoneCredentials():Void {
		drainHostBridge();
		var creds = new PhoneCredentials();
		creds.load(null, false);
		require(creds.paired().length == 0 && !creds.unreadable, "empty load must start clean");

		var dev1:PairedMachine = {
			machineId: "11111111111111111111111111111111",
			deviceId: "22222222222222222222222222222222",
			relayOrigin: "https://relay.example",
			staticPrivateKey: repeat("a", 64),
			deviceToken: repeat("b", 64),
			machineStaticPublicKey: repeat("c", 64),
			name: null
		};
		var putOk:Null<Bool> = null;
		creds.put(dev1, function(ok) putOk = ok);
		var saveFrame = takeHostFrame();
		if (saveFrame == null) throw "put() must queue KIND_SAVE_CREDENTIALS on HostBridge";
		require(saveFrame.kind == HostBridge.KIND_SAVE_CREDENTIALS, "put() must queue KIND_SAVE_CREDENTIALS on HostBridge");
		HostBridge.result(saveFrame.id, true);
		require(putOk == true && creds.paired().length == 1, "accepted put() must keep pairing");

		// Reload from the saved payload into a fresh PhoneCredentials instance.
		var reloaded = new PhoneCredentials();
		reloaded.load(saveFrame.payload, false);
		require(!reloaded.unreadable && reloaded.paired().length == 1, "reloaded credentials must restore saved device");
		var loaded = reloaded.find(dev1.machineId, dev1.deviceId);
		require(loaded != null && loaded.relayOrigin == dev1.relayOrigin && loaded.deviceToken == dev1.deviceToken
			&& loaded.staticPrivateKey == dev1.staticPrivateKey && loaded.machineStaticPublicKey == dev1.machineStaticPublicKey,
			"reloaded device fields did not round-trip");

		// learn() persists a newly discovered machine name once and skips redundant saves.
		reloaded.learn(dev1.machineId, dev1.deviceId, "Workstation");
		var learnFrame = takeHostFrame();
		if (learnFrame == null) throw "learn() must persist new name";
		require(learnFrame.kind == HostBridge.KIND_SAVE_CREDENTIALS, "learn() must persist new name");
		HostBridge.result(learnFrame.id, true);
		reloaded.learn(dev1.machineId, dev1.deviceId, "Workstation");
		require(takeHostFrame() == null, "learn() with unchanged name must not trigger extra save");
		var afterLearn = new PhoneCredentials();
		afterLearn.load(learnFrame.payload, false);
		var learned = afterLearn.find(dev1.machineId, dev1.deviceId);
		require(learned != null && learned.name == "Workstation", "learned name did not persist");

		// Failed vault write rolls back both inserts and replacements.
		var dev2:PairedMachine = {
			machineId: "33333333333333333333333333333333",
			deviceId: "44444444444444444444444444444444",
			relayOrigin: "https://relay.example",
			staticPrivateKey: repeat("d", 64),
			deviceToken: repeat("e", 64),
			machineStaticPublicKey: repeat("f", 64),
			name: "Second"
		};
		putOk = null;
		reloaded.put(dev2, function(ok) putOk = ok);
		var failInsert = takeHostFrame();
		if (failInsert == null) throw "failed insert must still request save";
		HostBridge.result(failInsert.id, false);
		require(putOk == false && reloaded.paired().length == 1 && reloaded.find(dev2.machineId, dev2.deviceId) == null,
			"failed vault insert must roll back the new entry");

		var dev1Replaced:PairedMachine = {
			machineId: dev1.machineId, deviceId: dev1.deviceId, relayOrigin: "https://other.example",
			staticPrivateKey: dev1.staticPrivateKey, deviceToken: dev1.deviceToken,
			machineStaticPublicKey: dev1.machineStaticPublicKey, name: "Replaced"
		};
		putOk = null;
		reloaded.put(dev1Replaced, function(ok) putOk = ok);
		var failReplace = takeHostFrame();
		if (failReplace == null) throw "failed replacement must still request save";
		HostBridge.result(failReplace.id, false);
		var restored = reloaded.find(dev1.machineId, dev1.deviceId);
		require(putOk == false && restored != null && restored.relayOrigin == "https://relay.example",
			"failed vault replacement must restore the previous entry");

		// remove() (forget) removes device and persists empty list.
		var removedOk:Null<Bool> = null;
		reloaded.remove(dev1.machineId, dev1.deviceId, function(ok) removedOk = ok);
		var removeFrame = takeHostFrame();
		if (removeFrame == null) throw "remove() must save updated document";
		require(removeFrame.kind == HostBridge.KIND_SAVE_CREDENTIALS, "remove() must save updated document");
		HostBridge.result(removeFrame.id, true);
		require(removedOk == true && reloaded.paired().length == 0, "remove() must clear forgotten device");

		// Unavailable / corrupted vault error surfacing.
		var vaultFailed = new PhoneCredentials();
		vaultFailed.load(null, true);
		require(vaultFailed.unreadable && vaultFailed.paired().length == 0, "host unreadable flag must surface as unreadable");
		require(takeHostFrame() == null, "host-reported unreadable vault needs no echo request");

		var corrupt = new PhoneCredentials();
		corrupt.load(Bytes.ofString("{not-valid-json"), false);
		var unreadableFrame = takeHostFrame();
		if (unreadableFrame == null) throw "corrupted JSON must notify host via KIND_CREDENTIALS_UNREADABLE";
		require(corrupt.unreadable && corrupt.paired().length == 0 && unreadableFrame.kind == HostBridge.KIND_CREDENTIALS_UNREADABLE,
			"corrupted JSON must mark unreadable and notify host via KIND_CREDENTIALS_UNREADABLE");
		HostBridge.result(unreadableFrame.id, true);

		var unknownVersion = new PhoneCredentials();
		unknownVersion.load(Bytes.ofString('{"version":99,"devices":[]}'), false);
		var unknownFrame = takeHostFrame();
		if (unknownFrame == null) throw "unknown credentials version must notify host via KIND_CREDENTIALS_UNREADABLE";
		require(unknownVersion.unreadable && unknownFrame.kind == HostBridge.KIND_CREDENTIALS_UNREADABLE,
			"unknown credentials version must mark unreadable");
		HostBridge.result(unknownFrame.id, true);

		var legacyV1 = new PhoneCredentials();
		legacyV1.load(Bytes.ofString('{"version":1,"devices":[]}'), false);
		require(!legacyV1.unreadable && legacyV1.paired().length == 0 && takeHostFrame() == null,
			"version 1 credentials must cleanly reset to empty without unreadable error");

		// Malformed device entries inside a valid v2 envelope are skipped while valid ones load.
		var mixed = new PhoneCredentials();
		mixed.load(Bytes.ofString(Json.stringify({
			version: PhoneCredentials.VERSION,
			devices: [
				{machineId: "INVALID", deviceId: dev1.deviceId, relayOrigin: dev1.relayOrigin,
					staticPrivateKey: dev1.staticPrivateKey, deviceToken: dev1.deviceToken, machineStaticPublicKey: dev1.machineStaticPublicKey},
				dev1
			]
		})), false);
		require(!mixed.unreadable && mixed.paired().length == 1, "valid entries must load while malformed ones are filtered");
		drainHostBridge();
	}

	// ---- 3. DevicePairing state transitions, SAS verification, error & refusal handling

	static function testDevicePairing():Void {
		var runtime = Runtime.start();
		var hub = new NativeRpcHub(runtime.events);
		var now = 1000.0;
		var clock = function() return now;
		var relayId = "0123456789abcdef0123456789abcdef";
		var deviceId = "fedcba9876543210fedcba9876543210";
		var secret = repeat("9", 64);

		function driveNoise(pairing:DevicePairing, url:String, serverPriv:Bytes):{
			server:Null<NoiseMessageTransport>,
			serverShake:NoiseServerHandshake,
			pair:{client:MemoryTransport, server:MemoryTransport},
			devicePriv:Bytes
		} {
			var parsed = PairingLink.parse(url);
			if (parsed == null) throw "test URL must parse";
			var deviceKeys = NoiseSession.generateKeypair();
			var pair = MemoryTransport.pair(1024 * 1024, 32);
			var prologue = NoisePrologue.encode(parsed.relayId, parsed.deviceId);
			var serverTransport:Null<NoiseMessageTransport> = null;
			var serverShake = new NoiseServerHandshake(pair.server, serverPriv, null, prologue, clock, function(t) serverTransport = t);
			pairing.reset();
			pairing.invitation = parsed;
			pairing.active = true;
			pairing.deadline = clock() + 600000;
			pairing.privateKey = deviceKeys.privateKey;
			pairing.handshake = new NoiseClientHandshake(pair.client, deviceKeys.privateKey, null, prologue, clock, pairing.noiseReady);
			for (_ in 0...16) {
				serverShake.poll();
				pairing.poll();
			}
			return {server: serverTransport, serverShake: serverShake, pair: pair, devicePriv: deviceKeys.privateKey};
		}

		withCleanup(function() {
			hub.dispose();
			runtime.dispose();
		}, function() {
			var store = new MemoryPairedStore();
			var pairing = new DevicePairing(hub, clock, store);
			var lastFailure:Null<String> = null;
			var pairedDevice:Null<PairedMachine> = null;
			var pairedTransport:Null<MessageTransport> = null;
			pairing.failed = function(msg) lastFailure = msg;
			pairing.paired = function(dev, transport, _) { pairedDevice = dev; pairedTransport = transport; };

			// 3a. Invalid URL fails cleanly.
			require(!pairing.begin("https://not-a-pairing-link"), "begin() must reject invalid URL");
			require(!pairing.active && lastFailure != null && pairing.revision > 0, "failed begin() must notify failure");

			// 3b. Full happy path with #mk= pinning, SAS verification, approval, and confirmation receipt.
			var machineKeys = NoiseSession.generateKeypair();
			var fp = MachineKeys.fingerprint(machineKeys.publicKey);
			var validUrl = 'wss://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}#mk=${fp}';
			lastFailure = null;
			var run1 = driveNoise(pairing, validUrl, machineKeys.privateKey);
			var srv1 = run1.server;
			var hash1 = run1.serverShake.transcriptHash;
			if (srv1 == null || hash1 == null) throw "verified handshake did not finish";
			require(pairing.active && pairing.machineKeyVerified && !pairing.machineKeyChanged,
				"verified handshake must set machineKeyVerified and stay active");
			require(pairing.authenticationCode == NoisePairingCode.fromHandshakeHash(hash1),
				"DevicePairing SAS code must match machine handshake transcript");
			require(!pairing.codeConfirmed, "code must not be confirmed before confirmCode()");

			pairing.confirmCode();
			require(pairing.codeConfirmed && pairing.status.indexOf("Waiting") >= 0,
				"confirmCode() must mark code confirmed and wait for machine approval");

			var challenge = repeat("7", 64);
			var token = repeat("8", 64);
			require(srv1.send(Bytes.ofString(Json.stringify({
				version: 1, type: "pairing-approved", deviceId: deviceId,
				challenge: challenge, deviceToken: token, grants: [MachineDirectoryProtocol.CAPABILITY]
			}))), "server could not send approval");
			pairing.poll();
			var doneTransport = pairedTransport;
			if (pairedDevice == null || doneTransport == null) throw "valid approval after confirmCode must complete pairing and hand off transport";
			require(lastFailure == null && !pairing.active,
				"valid approval after confirmCode must complete pairing without error");
			require(store.paired().length == 1 && store.paired()[0].deviceToken == token,
				"completed pairing must persist device credentials");
			var receiptBytes = srv1.receive();
			if (receiptBytes == null) throw "machine must receive encrypted pairing-confirmed receipt";
			var receipt:Dynamic = Json.parse(receiptBytes.toString());
			require(receipt.type == "pairing-confirmed" && receipt.deviceId == deviceId && receipt.challenge == challenge,
				"pairing-confirmed receipt did not match approval challenge");
			doneTransport.close();
			srv1.close();

			// 3b (reverse order). pairing-approved arriving before confirmCode() waits, then completes cleanly on confirmCode().
			lastFailure = null;
			pairedDevice = null;
			pairedTransport = null;
			var runRev = driveNoise(pairing, validUrl, machineKeys.privateKey);
			var srvRev = runRev.server;
			if (srvRev == null) throw "server handshake for reverse-order approval case did not finish";
			var revChallenge = repeat("6", 64);
			var revToken = repeat("5", 64);
			require(srvRev.send(Bytes.ofString(Json.stringify({
				version: 1, type: "pairing-approved", deviceId: deviceId,
				challenge: revChallenge, deviceToken: revToken, grants: [MachineDirectoryProtocol.CAPABILITY]
			}))), "server could not send pre-confirmation approval");
			pairing.poll();
			require(pairing.active && !pairing.codeConfirmed && pairedDevice == null && pairedTransport == null && lastFailure == null,
				"approval arriving before confirmCode() must wait for user confirmation");
			require(pairing.status.indexOf("Confirm the matching code") >= 0,
				"pre-confirmation approval must prompt user to confirm matching code");
			require(srvRev.receive() == null && store.paired()[0].deviceToken == token,
				"pre-confirmation approval must not store credentials or send receipt before confirmCode()");
			pairing.confirmCode();
			var revDoneTransport = pairedTransport;
			if (pairedDevice == null || revDoneTransport == null)
				throw "confirmCode() after pre-received approval must complete pairing and hand off transport";
			require(lastFailure == null && !pairing.active,
				"confirmCode() after pre-received approval must complete pairing without error");
			require(store.paired().length == 1 && store.paired()[0].deviceToken == revToken,
				"reverse-order pairing must persist updated device credentials");
			var revReceiptBytes = srvRev.receive();
			if (revReceiptBytes == null) throw "machine must receive encrypted pairing-confirmed receipt after reverse-order confirmCode()";
			var revReceipt:Dynamic = Json.parse(revReceiptBytes.toString());
			require(revReceipt.type == "pairing-confirmed" && revReceipt.deviceId == deviceId && revReceipt.challenge == revChallenge,
				"reverse-order pairing-confirmed receipt did not match approval challenge");
			revDoneTransport.close();
			srvRev.close();

			// 3c. #mk= mismatch rejects immediately before showing code or storing credentials.
			var wrongMachineKeys = NoiseSession.generateKeypair();
			lastFailure = null;
			var runMismatch = driveNoise(pairing, validUrl, wrongMachineKeys.privateKey);
			var mismatchErr = lastFailure;
			require(!pairing.active && pairing.authenticationCode == null && mismatchErr != null && mismatchErr.indexOf("does not match") >= 0,
				"machine key fingerprint mismatch must abort pairing immediately");
			if (runMismatch.server != null) runMismatch.server.close();

			// 3d. Re-pairing same machineId with a different key flags machineKeyChanged.
			var newFp = MachineKeys.fingerprint(wrongMachineKeys.publicKey);
			var changedUrl = 'wss://relay.example/v1/machines/${relayId}/pair/${deviceId}?secret=${secret}#mk=${newFp}';
			lastFailure = null;
			var runChanged = driveNoise(pairing, changedUrl, wrongMachineKeys.privateKey);
			require(pairing.active && pairing.machineKeyChanged && pairing.machineKeyVerified && pairing.authenticationCode != null,
				"different key for an already-paired machineId must set machineKeyChanged");
			pairing.cancel();
			require(!pairing.active && pairing.authenticationCode == null && !pairing.machineKeyChanged,
				"cancel() must reset pairing state");
			if (runChanged.server != null) runChanged.server.close();

			// 3e. Invalid approval (missing directory grant) fails cleanly.
			lastFailure = null;
			var runBadApproval = driveNoise(pairing, validUrl, machineKeys.privateKey);
			var srvBad = runBadApproval.server;
			if (srvBad == null) throw "server handshake for invalid-approval case did not finish";
			pairing.confirmCode();
			srvBad.send(Bytes.ofString(Json.stringify({
				version: 1, type: "pairing-approved", deviceId: deviceId,
				challenge: challenge, deviceToken: token, grants: ["wrong.capability"]
			})));
			pairing.poll();
			var badApprovalErr = lastFailure;
			require(!pairing.active && badApprovalErr != null && badApprovalErr.indexOf("invalid approval") >= 0,
				"approval without machine.directory grant must fail");
			srvBad.close();

			// 3f. Credential store failure fails pairing cleanly.
			store.failPut = true;
			lastFailure = null;
			var runStoreFail = driveNoise(pairing, validUrl, machineKeys.privateKey);
			var srvStore = runStoreFail.server;
			if (srvStore == null) throw "server handshake for store-fail case did not finish";
			pairing.confirmCode();
			srvStore.send(Bytes.ofString(Json.stringify({
				version: 1, type: "pairing-approved", deviceId: deviceId,
				challenge: challenge, deviceToken: token, grants: [MachineDirectoryProtocol.CAPABILITY]
			})));
			pairing.poll();
			var storeErr = lastFailure;
			require(!pairing.active && storeErr != null && storeErr.indexOf("Could not store") >= 0,
				"vault write failure must surface error and abort pairing");
			store.failPut = false;
			srvStore.close();

			// 3g. Remote refusal / channel close before approval surfaces refusal error.
			lastFailure = null;
			var runClosed = driveNoise(pairing, validUrl, machineKeys.privateKey);
			var srvClosed = runClosed.server;
			if (srvClosed == null) throw "server handshake for remote-close case did not finish";
			srvClosed.close();
			pairing.poll();
			var closedErr = lastFailure;
			require(!pairing.active && closedErr != null && closedErr.indexOf("declined") >= 0,
				"machine closing pairing channel must surface refusal/expiry message");

			// 3h. Deadline timeout abandons stalled pairing.
			lastFailure = null;
			var runTimeout = driveNoise(pairing, validUrl, machineKeys.privateKey);
			var srvTimeout = runTimeout.server;
			if (srvTimeout == null) throw "server handshake for timeout case did not finish";
			now += 600001;
			pairing.poll();
			var timeoutErr = lastFailure;
			require(!pairing.active && timeoutErr != null && timeoutErr.indexOf("too long") >= 0,
				"pairing past deadline must time out and fail");
			srvTimeout.close();

			wipe(machineKeys.privateKey);
			wipe(wrongMachineKeys.privateKey);
			wipe(run1.devicePriv);
			wipe(runRev.devicePriv);
			wipe(runMismatch.devicePriv);
			wipe(runChanged.devicePriv);
			wipe(runBadApproval.devicePriv);
			wipe(runStoreFail.devicePriv);
			wipe(runClosed.devicePriv);
			wipe(runTimeout.devicePriv);
		});
	}

	// ---- 4. DeviceMachine & RemoteMachines lifecycle, refusal, offline/online, forget

	static function testDeviceMachineAndRemoteMachines():Void {
		var relayId = "0123456789abcdef0123456789abcdef";
		// answersFor() identity validation.
		require(DeviceMachine.answersFor({machine: "machine-1", name: "Dev", revision: 1, workspaces: [], relay: relayId}, relayId, null),
			"answersFor must accept matching relay id");
		require(!DeviceMachine.answersFor({machine: "machine-1", name: "Dev", revision: 1, workspaces: [], relay: "ffffffffffffffffffffffffffffffff"}, relayId, null),
			"answersFor must reject mismatched relay id");
		require(!DeviceMachine.answersFor({machine: "machine-2", name: "Dev", revision: 2, workspaces: [], relay: relayId}, relayId, "machine-1"),
			"answersFor must reject machine id change after pinning");
		require(DeviceMachine.answersFor({machine: "machine-" + relayId, name: "Dev", revision: 1, workspaces: [], relay: null}, relayId, null),
			"answersFor must accept legacy machine-<relayId> without relay field");

		// In-memory DeviceMachine <-> fake machine directory RPC server.
		var now = 1000.0;
		var clock = function() return now;
		var connector = new ScriptedConnector();
		var pair1 = MemoryTransport.pair(1024 * 1024, 64);
		connector.nextTransport = pair1.client;

		var serverMux = new StreamMultiplexer(pair1.server);
		var serverOpts = new RpcPeerOptions(MachineDirectoryProtocol.APPLICATION, [MachineDirectoryProtocol.CAPABILITY], [],
			30000, MachineStreamFrame.MAX_PAYLOAD, 16, 4 * MachineStreamFrame.MAX_PAYLOAD);
		var serverHandshake = RpcHandshake.server(serverMux.machineStream(), new ClockTimeSource(clock), serverOpts);
		var serverConn:Null<RpcConnection> = null;
		var directoryRev = 1;
		var workspaceName = "Alpha";

		var deviceMachine = new DeviceMachine(connector, relayId, clock, function() return 0.5);
		function stepMachine():Void {
			serverMux.poll();
			if (serverConn == null) {
				serverHandshake.poll();
				if (serverHandshake.isFinished() && serverHandshake.connection != null) {
					serverConn = serverHandshake.connection;
					serverConn.register(MachineDirectoryProtocol.DIRECTORY, function(_, ctx) {
						ctx.respond({
							machine: "machine-1",
							name: "DevBox",
							revision: directoryRev,
							workspaces: [
								{workspace: "w1", name: workspaceName, status: MachineDirectoryProtocol.RUNNING, grants: []},
								{workspace: "w2", name: "Beta", status: MachineDirectoryProtocol.IDLE, grants: []}
							],
							relay: relayId
						});
					});
					serverConn.register(MachineDirectoryProtocol.SESSIONS, function(_, ctx) {
						ctx.respond({
							sessions: [
								{id: "s-anti", name: "Antigravity task", workspace: "w1", workspaceName: workspaceName,
									groupPath: ["g1"], groupNames: ["Core"], kind: "antigravity", state: "working", lastActive: now, last: "Running"},
								{id: "s-open", name: "OpenCode task", workspace: "w1", workspaceName: workspaceName,
									groupPath: [], groupNames: [], kind: "opencode", state: "attention", lastActive: now, last: "Waiting"}
							],
							unavailable: []
						});
					});
				}
			}
			if (serverConn != null) serverConn.poll();
			deviceMachine.poll();
		}

		for (_ in 0...32) {
			stepMachine();
			if (deviceMachine.directory != null && deviceMachine.sessions != null) break;
		}
		require(deviceMachine.connected() && deviceMachine.machineId == "machine-1" && deviceMachine.error == null,
			"DeviceMachine must connect and pin machineId");
		var firstW1 = deviceMachine.workspaceById("w1");
		require(deviceMachine.workspaces().length == 2 && firstW1 != null && firstW1.name == "Alpha",
			"DeviceMachine must load directory workspaces");
		var listedSessions = deviceMachine.sessions;
		require(listedSessions != null && listedSessions.length == 2
			&& listedSessions[0].kind == SessionKind.Antigravity
			&& listedSessions[1].kind == SessionKind.OpenCode,
			"DeviceMachine SESSIONS must decode Antigravity and OpenCode kinds");

		// CHANGED notification updates directory.
		directoryRev = 2;
		workspaceName = "Alpha Renamed";
		var revBefore = deviceMachine.revision;
		var activeServerConn = serverConn;
		if (activeServerConn == null) throw "server machine RPC connection was not established";
		activeServerConn.notify(MachineDirectoryProtocol.CHANGED, {revision: 2}, MachineDirectoryProtocol.encodeChange);
		for (_ in 0...24) {
			stepMachine();
			var dir = deviceMachine.directory;
			if (dir != null && dir.revision == 2) break;
		}
		var renamedW1 = deviceMachine.workspaceById("w1");
		require(deviceMachine.revision > revBefore && renamedW1 != null && renamedW1.name == "Alpha Renamed",
			"CHANGED notification must trigger directory refresh");

		// Offline transition retains last cached directory.
		serverMux.close();
		for (_ in 0...8) deviceMachine.poll();
		require(!deviceMachine.connected() && deviceMachine.directory != null && deviceMachine.workspaces().length == 2,
			"disconnecting must mark machine offline while retaining cached directory");

		// Terminal refusal transitions DeviceMachine into refusal state.
		connector.nextError = ConnectFailed("device_revoked", false);
		deviceMachine.retryNow(false);
		for (_ in 0...16) {
			now += 5000;
			deviceMachine.poll();
			if (deviceMachine.refusal != null) break;
		}
		require(deviceMachine.refusal == "device_revoked" && deviceMachine.error == "device_revoked",
			"non-retryable ConnectFailed must populate refusal and error");
		deviceMachine.dispose();

		// RemoteMachines: unreadable vault, damaged pairing, invalid pairing URL, and forget cleanup.
		var runtime = Runtime.start();
		withCleanup(function() runtime.dispose(), function() {
			var emptyStore = new MemoryPairedStore();
			var unreadableRemote = new RemoteMachines(runtime.events, clock, emptyStore, function() {});
			unreadableRemote.connectSaved(true);
			var unreadableErr = unreadableRemote.panelError();
			require(unreadableErr != null && unreadableErr.indexOf("could not be opened") >= 0
				&& unreadableRemote.panelStatus() == "Remote access needs attention.",
				"RemoteMachines.connectSaved(true) must surface vault error");
			require(!unreadableRemote.beginPairing("not-a-pairing-url") && unreadableRemote.panelError() != null,
				"RemoteMachines.beginPairing() with bad URL must fail and set panelError");
			unreadableRemote.dispose();

			var damagedStore = new MemoryPairedStore([{
				machineId: relayId, deviceId: "fedcba9876543210fedcba9876543210",
				relayOrigin: "https://relay.example", staticPrivateKey: "not-hex",
				deviceToken: repeat("b", 64), machineStaticPublicKey: repeat("c", 64), name: "Broken"
			}]);
			var damagedRemote = new RemoteMachines(runtime.events, clock, damagedStore, function() {});
			damagedRemote.connectSaved(false);
			var damagedErr = damagedRemote.panelError();
			require(damagedErr != null && damagedErr.indexOf("damaged") >= 0,
				"damaged saved pairing must surface error instead of crashing");
			damagedRemote.dispose();

			var machineKeys = NoiseSession.generateKeypair();
			var deviceKeys = NoiseSession.generateKeypair();
			var goodStore = new MemoryPairedStore([{
				machineId: relayId, deviceId: "fedcba9876543210fedcba9876543210",
				relayOrigin: "https://relay.example", staticPrivateKey: DevicePairing.hex(deviceKeys.privateKey),
				deviceToken: repeat("b", 64), machineStaticPublicKey: DevicePairing.hex(machineKeys.publicKey), name: "Office PC"
			}]);
			var goodRemote = new RemoteMachines(runtime.events, clock, goodStore, function() {});
			goodRemote.connectSaved(false);
			require(goodRemote.pairedMachines().length == 1 && goodRemote.pairedMachines()[0].name == "Office PC",
				"connectSaved() must load valid paired machine card");
			goodRemote.forget(relayId, "fedcba9876543210fedcba9876543210");
			require(goodRemote.pairedMachines().length == 0 && goodStore.paired().length == 0
				&& goodStore.removed.indexOf(relayId + ":fedcba9876543210fedcba9876543210") >= 0,
				"forget() must remove machine card and delete from credential store");
			goodRemote.dispose();
			wipe(machineKeys.privateKey);
			wipe(deviceKeys.privateKey);
		});
	}

	// ---- 4b. DeviceMachine push-mode idle silence, immediate CHANGED push, reconnect, and legacy fallback

	static function testDeviceMachinePushAndFallback():Void {
		var relayId = "0123456789abcdef0123456789abcdef";
		var now = 1000.0;
		var clock = function() return now;
		var connector = new ScriptedConnector();
		var dirCalls = 0;
		var sessionCalls = 0;
		var directoryRev = 1;
		var workspaceName = "Alpha";
		var sessionName = "First";
		var holdNextSessions = false;
		var heldSessionsReply:Null<Void->Void> = null;
		var failNextSessionsError:Null<RpcError> = null;
		var serverMux:Null<StreamMultiplexer> = null;
		var serverHandshake:Null<RpcHandshake> = null;
		var serverConn:Null<RpcConnection> = null;

		function attachServer(targetConnector:ScriptedConnector, advertisePush:Bool):Void {
			var pair = MemoryTransport.pair(1024 * 1024, 64);
			targetConnector.nextTransport = pair.client;
			var mux = new StreamMultiplexer(pair.server);
			serverMux = mux;
			var caps = advertisePush
				? [MachineDirectoryProtocol.CAPABILITY, MachineDirectoryProtocol.PUSH_CAPABILITY]
				: [MachineDirectoryProtocol.CAPABILITY];
			var opts = new RpcPeerOptions(MachineDirectoryProtocol.APPLICATION, caps, [],
				30000, MachineStreamFrame.MAX_PAYLOAD, 16, 4 * MachineStreamFrame.MAX_PAYLOAD);
			serverHandshake = RpcHandshake.server(mux.machineStream(), new ClockTimeSource(clock), opts);
			serverConn = null;
		}

		var deviceMachine = new DeviceMachine(connector, relayId, clock, function() return 0.5);
		function step():Void {
			var mux = serverMux;
			if (mux != null) mux.poll();
			var shake = serverHandshake;
			if (serverConn == null && shake != null) {
				shake.poll();
				if (shake.isFinished() && shake.connection != null) {
					var conn = shake.connection;
					serverConn = conn;
					conn.register(MachineDirectoryProtocol.DIRECTORY, function(_, ctx) {
						dirCalls++;
						ctx.respond({
							machine: "machine-1", name: "DevBox", revision: directoryRev,
							workspaces: [{workspace: "w1", name: workspaceName, status: MachineDirectoryProtocol.RUNNING, grants: []}],
							relay: relayId
						});
					});
					conn.register(MachineDirectoryProtocol.SESSIONS, function(_, ctx) {
						sessionCalls++;
						if (failNextSessionsError != null) {
							var err = failNextSessionsError;
							failNextSessionsError = null;
							ctx.fail(err);
							return;
						}
						var label = sessionName;
						var respond = function() {
							ctx.respond({
								sessions: [{
									id: "sess-" + sessionCalls, name: label, workspace: "w1", workspaceName: workspaceName,
									groupPath: [], groupNames: [], kind: "codex", state: "idle", lastActive: now, last: label
								}],
								unavailable: []
							});
						};
						if (holdNextSessions) {
							holdNextSessions = false;
							heldSessionsReply = respond;
						} else {
							respond();
						}
					});
				}
			}
			var active = serverConn;
			if (active != null) active.poll();
			deviceMachine.poll();
		}

		// Push-capable server: initial read, then 10 minutes idle = 0 extra DIRECTORY/SESSIONS RPCs.
		attachServer(connector, true);
		for (_ in 0...32) {
			step();
			var s = deviceMachine.sessions;
			if (dirCalls == 1 && sessionCalls == 1 && s != null && s.length == 1 && s[0].id == "sess-1") break;
		}
		require(deviceMachine.connected() && deviceMachine.pushEnabled && dirCalls == 1 && sessionCalls == 1,
			"Push-capable DeviceMachine must negotiate pushEnabled and perform initial DIRECTORY + SESSIONS read");

		for (_ in 0...10) {
			now += 60000.0;
			step();
		}
		require(dirCalls == 1 && sessionCalls == 1,
			"Push-enabled DeviceMachine must send zero idle DIRECTORY/SESSIONS polls across 10 minutes");

		// CHANGED notification updates directory and sessions immediately without advancing clock.
		directoryRev = 2;
		workspaceName = "Alpha Pushed";
		var conn1 = serverConn;
		if (conn1 == null) throw "missing push server connection";
		conn1.notify(MachineDirectoryProtocol.CHANGED, {revision: 2}, MachineDirectoryProtocol.encodeChange);
		for (_ in 0...16) {
			step();
			var s = deviceMachine.sessions;
			if (dirCalls == 2 && sessionCalls == 2 && s != null && s.length == 1 && s[0].id == "sess-2") break;
		}
		var pushedW1 = deviceMachine.workspaceById("w1");
		require(dirCalls == 2 && sessionCalls == 2 && pushedW1 != null && pushedW1.name == "Alpha Pushed",
			"CHANGED notification must trigger immediate DIRECTORY + SESSIONS refresh");

		// Explicit refresh() / foreground probe still refreshes immediately.
		deviceMachine.refresh();
		for (_ in 0...16) {
			step();
			var s = deviceMachine.sessions;
			if (dirCalls == 3 && sessionCalls == 3 && s != null && s.length == 1 && s[0].id == "sess-3") break;
		}
		require(dirCalls == 3 && sessionCalls == 3, "explicit DeviceMachine.refresh() must refresh immediately");

		// CHANGED arriving while SESSIONS is in flight sets sessionsDirty and triggers a follow-up SESSIONS read.
		holdNextSessions = true;
		sessionName = "Stale";
		directoryRev = 4;
		conn1.notify(MachineDirectoryProtocol.CHANGED, {revision: 4}, MachineDirectoryProtocol.encodeChange);
		for (_ in 0...16) { step(); if (dirCalls == 4 && heldSessionsReply != null) break; }
		require(dirCalls == 4 && sessionCalls == 4 && heldSessionsReply != null,
			"CHANGED must start DIRECTORY + SESSIONS (held in flight)");
		sessionName = "FreshAfterConcurrentChanged";
		directoryRev = 5;
		conn1.notify(MachineDirectoryProtocol.CHANGED, {revision: 5}, MachineDirectoryProtocol.encodeChange);
		for (_ in 0...16) {
			step();
			var curDir = deviceMachine.directory;
			if (dirCalls == 5 && curDir != null && curDir.revision == 5) break;
		}
		require(dirCalls == 5 && sessionCalls == 4,
			"concurrent CHANGED during in-flight SESSIONS must defer follow-up SESSIONS via sessionsDirty");
		var releaseSessions = heldSessionsReply;
		heldSessionsReply = null;
		if (releaseSessions == null) throw "missing held SESSIONS reply";
		releaseSessions();
		for (_ in 0...16) {
			step();
			var curSessions = deviceMachine.sessions;
			if (sessionCalls == 5 && curSessions != null && curSessions.length == 1
				&& curSessions[0].name == "FreshAfterConcurrentChanged") break;
		}
		var freshSessions = deviceMachine.sessions;
		require(sessionCalls == 5 && freshSessions != null && freshSessions.length == 1
			&& freshSessions[0].name == "FreshAfterConcurrentChanged",
			"completing in-flight SESSIONS must drain sessionsDirty and fetch latest sessions");

		// Transient SESSIONS failure in push mode arms refreshAt and recovers automatically without spin-looping.
		failNextSessionsError = Remote("unavailable", "Temporary sessions error", false);
		sessionName = "RecoveredAfterTransientFailure";
		directoryRev = 6;
		conn1.notify(MachineDirectoryProtocol.CHANGED, {revision: 6}, MachineDirectoryProtocol.encodeChange);
		for (_ in 0...16) { step(); if (dirCalls == 6 && sessionCalls == 6) break; }
		var staleAfterFail = deviceMachine.sessions;
		require(dirCalls == 6 && sessionCalls == 6 && staleAfterFail != null && staleAfterFail.length == 1
			&& staleAfterFail[0].name == "FreshAfterConcurrentChanged",
			"failed SESSIONS must keep previous sessions until retry succeeds");
		now += 1000.0;
		step();
		require(dirCalls == 6 && sessionCalls == 6,
			"transient SESSIONS failure must wait for REFRESH_MS instead of spin-looping");
		now += DeviceMachine.REFRESH_MS;
		for (_ in 0...16) {
			step();
			var curSessions = deviceMachine.sessions;
			if (dirCalls == 7 && sessionCalls == 7 && curSessions != null && curSessions.length == 1
				&& curSessions[0].name == "RecoveredAfterTransientFailure") break;
		}
		var recoveredSessions = deviceMachine.sessions;
		require(dirCalls == 7 && sessionCalls == 7 && recoveredSessions != null && recoveredSessions.length == 1
			&& recoveredSessions[0].name == "RecoveredAfterTransientFailure",
			"transient SESSIONS failure in push mode must arm refreshAt and recover automatically");
		now += 300000.0;
		step();
		require(dirCalls == 7 && sessionCalls == 7,
			"after SESSIONS recovery, push-enabled DeviceMachine must return to idle silence");

		// Legacy UnknownMethod on SESSIONS must not arm timer polling in push mode.
		failNextSessionsError = RpcError.UnknownMethod;
		directoryRev = 7;
		conn1.notify(MachineDirectoryProtocol.CHANGED, {revision: 7}, MachineDirectoryProtocol.encodeChange);
		for (_ in 0...16) { step(); if (dirCalls == 8 && sessionCalls == 8) break; }
		require(dirCalls == 8 && sessionCalls == 8, "UnknownMethod SESSIONS check should run once");
		now += DeviceMachine.REFRESH_MS + 1000.0;
		for (_ in 0...8) step();
		require(dirCalls == 8 && sessionCalls == 8,
			"UnknownMethod SESSIONS failure must not arm timer polling in push mode");

		// Reconnect reconciles DIRECTORY + SESSIONS cleanly, then returns to idle silence.
		var oldMux = serverMux;
		if (oldMux != null) oldMux.close();
		for (_ in 0...8) deviceMachine.poll();
		require(!deviceMachine.connected() && !deviceMachine.pushEnabled, "disconnect must clear connected and pushEnabled");
		directoryRev = 8;
		workspaceName = "Alpha Reconnected";
		attachServer(connector, true);
		deviceMachine.retryNow(false);
		for (_ in 0...32) { step(); if (dirCalls == 9 && sessionCalls == 9) break; }
		var reconW1 = deviceMachine.workspaceById("w1");
		require(deviceMachine.connected() && deviceMachine.pushEnabled && dirCalls == 9 && sessionCalls == 9
			&& reconW1 != null && reconW1.name == "Alpha Reconnected",
			"reconnect must reconcile DIRECTORY + SESSIONS cleanly");
		now += 300000.0;
		step();
		require(dirCalls == 9 && sessionCalls == 9, "reconnected push-enabled DeviceMachine must stay silent while idle");
		deviceMachine.dispose();

		// Legacy server (no PUSH_CAPABILITY): falls back to REFRESH_MS timer polling.
		dirCalls = 0;
		sessionCalls = 0;
		var legacyConnector = new ScriptedConnector();
		attachServer(legacyConnector, false);
		var legacyMachine = new DeviceMachine(legacyConnector, relayId, clock, function() return 0.5);
		function stepLegacy():Void {
			var mux = serverMux;
			if (mux != null) mux.poll();
			var shake = serverHandshake;
			if (serverConn == null && shake != null) {
				shake.poll();
				if (shake.isFinished() && shake.connection != null) {
					var conn = shake.connection;
					serverConn = conn;
					conn.register(MachineDirectoryProtocol.DIRECTORY, function(_, ctx) {
						dirCalls++;
						ctx.respond({
							machine: "machine-1", name: "LegacyBox", revision: 1,
							workspaces: [{workspace: "w1", name: "Alpha", status: MachineDirectoryProtocol.RUNNING, grants: []}],
							relay: relayId
						});
					});
					conn.register(MachineDirectoryProtocol.SESSIONS, function(_, ctx) {
						sessionCalls++;
						if (failNextSessionsError != null) {
							var err = failNextSessionsError;
							failNextSessionsError = null;
							ctx.fail(err);
							return;
						}
						var label = sessionName;
						var respond = function() {
							ctx.respond({
								sessions: [{
									id: "sess-" + sessionCalls, name: label, workspace: "w1", workspaceName: workspaceName,
									groupPath: [], groupNames: [], kind: "codex", state: "idle", lastActive: now, last: label
								}],
								unavailable: []
							});
						};
						if (holdNextSessions) {
							holdNextSessions = false;
							heldSessionsReply = respond;
						} else {
							respond();
						}
					});
				}
			}
			var active = serverConn;
			if (active != null) active.poll();
			legacyMachine.poll();
		}
		for (_ in 0...32) { stepLegacy(); if (dirCalls == 1 && sessionCalls == 1) break; }
		require(legacyMachine.connected() && !legacyMachine.pushEnabled && dirCalls == 1 && sessionCalls == 1,
			"Legacy DeviceMachine must report pushEnabled=false");
		now += DeviceMachine.REFRESH_MS + 100.0;
		for (_ in 0...16) { stepLegacy(); if (dirCalls == 2 && sessionCalls == 2) break; }
		require(dirCalls == 2 && sessionCalls == 2,
			"Legacy server without PUSH_CAPABILITY must fall back to REFRESH_MS polling");
		legacyMachine.dispose();
	}

	// ---- 4c. RpcWorkspaceWorkbenchClient push-based AgentView updates, idle silence, dirty coalescing, reconnect, and legacy fallback

	static function testAgentViewPushAndFallback():Void {
		var now = 1000.0;
		var clock = function() return now;

		function makeRecord(state:String):AgentRecord
			return {id: "s1", name: "Session 1", group: "g1", cwd: "/tmp", thread: "t1", state: state, turn: "turn-1", workspaceRoot: "/tmp"};

		function makeView(state:String, text:String, ?itemsNext:String):AgentView
			return {
				record: makeRecord(state), activity: text, requests: [], error: null,
				items: [{id: "m1", turn: "turn-1", kind: "agentMessage", title: "Agent", text: text, detail: "", state: "inProgress", truncated: false}],
				itemsNext: itemsNext, historyEpoch: "ep-1"
			};

		// Part 1: Push-enabled server (notifications: true, WATCH + CHANGED).
		var pair1 = MemoryTransport.pair(1024 * 1024, 64);
		var conn1 = new RpcConnection(pair1.client, new ClockTimeSource(clock));
		var srv1 = new RpcConnection(pair1.server, new ClockTimeSource(clock));
		var watchCalls = 0;
		var watchedIds:Array<String> = [];
		var readCalls = 0;
		var viewText = "initial";
		var viewItemsNext:Null<String> = "cursor-1";
		var holdNextRead = false;
		var failNextRead = false;
		var heldReadReply:Null<Void->Void> = null;
		var heldPromptFail:Null<Void->Void> = null;
		var holdNextOlder = false;
		var heldOlderReply:Null<Void->Void> = null;

		function registerPushServer(srv:RpcConnection):Void {
			srv.register(WorkspaceAgentProtocol.LIST, function(_, ctx) {
				ctx.respond({instance: "owner", root: "/tmp", records: [makeRecord("working")], status: "ok", notifications: true});
			});
			srv.register(WorkspaceAgentProtocol.WATCH, function(q, ctx) {
				watchCalls++;
				watchedIds = q.ids.copy();
				ctx.respond({watching: true, count: q.ids.length});
			});
			srv.register(WorkspaceAgentProtocol.ACTION, function(q, ctx) {
				if (q.action == "read" && q.after != null) {
					var olderPage:AgentView = {
						record: makeRecord("working"), activity: viewText, requests: [], error: null,
						items: [{id: "m0", turn: "turn-0", kind: "userMessage", title: "You", text: "older", detail: "", state: "completed", truncated: false}],
						itemsNext: null, historyEpoch: "ep-1"
					};
					if (holdNextOlder) {
						holdNextOlder = false;
						heldOlderReply = function() ctx.respond(olderPage);
						return;
					}
					ctx.respond(olderPage);
					return;
				}
				if (q.action == "read") {
					readCalls++;
					if (failNextRead) {
						failNextRead = false;
						ctx.fail(Remote("temporary_error", "Transient read error", false));
						return;
					}
					if (holdNextRead) {
						holdNextRead = false;
						var snapshotText = viewText;
						var snapshotNext = viewItemsNext;
						heldReadReply = function() ctx.respond(makeView("working", snapshotText, snapshotNext));
						return;
					}
					ctx.respond(makeView("working", viewText, viewItemsNext));
					return;
				}
				if (q.action == "prompt") {
					heldPromptFail = function() ctx.fail(Remote("provider_error", "Prompt rejected", false));
					return;
				}
			});
		}
		registerPushServer(srv1);

		var endpoint = new TestEndpoint(conn1);
		endpoint.root = "/tmp";
		endpoint.generation = "owner";
		endpoint.grants = [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL];
		var client = new RpcWorkspaceWorkbenchClient(endpoint, clock);
		function step1():Void { srv1.poll(); conn1.poll(); client.poll(); }

		client.showAgents(["s1"]);
		for (_ in 0...16) { step1(); if (client.agentPushActive() && client.agentView("s1") != null) break; }
		require(client.agentPushActive() && watchCalls == 1 && watchedIds.length == 1 && watchedIds[0] == "s1",
			"Push-enabled client must register WATCH for shown session");
		var vInitial = client.agentView("s1");
		require(readCalls == 1 && vInitial != null && vInitial.activity == "initial",
			"Initial showAgents must read AgentView once");

		// 60 seconds in 'working' state with no CHANGED push = ZERO AgentView poll RPCs.
		for (_ in 0...60) {
			now += 1000.0;
			step1();
		}
		require(readCalls == 1,
			"Push-active client must send zero active-turn AgentView poll RPCs while unchanged");

		// CHANGED notification triggers immediate AgentView read without waiting for any poll timer.
		viewText = "streamed token 1";
		srv1.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 2},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...12) { step1(); if (readCalls == 2) break; }
		var vPush1 = client.agentView("s1");
		require(readCalls == 2 && vPush1 != null && vPush1.activity == "streamed token 1",
			"CHANGED notification must immediately refresh AgentView");

		// CHANGED arriving while a read is in flight marks dirty and drains exactly once when that read finishes.
		holdNextRead = true;
		viewText = "streamed token 2";
		srv1.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 3},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...8) { step1(); if (heldReadReply != null) break; }
		require(readCalls == 3 && heldReadReply != null, "in-flight read should start on CHANGED");
		viewText = "streamed token 3";
		srv1.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 4},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...4) step1();
		require(readCalls == 3, "concurrent CHANGED must coalesce while read is in flight");
		var release = heldReadReply;
		heldReadReply = null;
		if (release == null) throw "missing held read reply";
		release();
		for (_ in 0...16) {
			step1();
			var cur = client.agentView("s1");
			if (readCalls == 4 && cur != null && cur.activity == "streamed token 3") break;
		}
		var vPush3 = client.agentView("s1");
		require(readCalls == 4 && vPush3 != null && vPush3.activity == "streamed token 3",
			"dirty flag must drain immediately after in-flight read completes");

		// CHANGED arriving during a failed mutation must drain immediately once the mutation fails (never stranded).
		client.agentAction("s1", "prompt", "hello", null);
		for (_ in 0...8) { step1(); if (heldPromptFail != null) break; }
		require(heldPromptFail != null, "prompt mutation should be in flight");
		viewText = "after failed prompt";
		srv1.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 5},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...4) step1();
		require(readCalls == 4, "CHANGED during in-flight mutation must defer via agentReadDirty");
		var failPrompt = heldPromptFail;
		heldPromptFail = null;
		if (failPrompt == null) throw "missing held prompt fail";
		failPrompt();
		for (_ in 0...16) {
			step1();
			var cur = client.agentView("s1");
			if (readCalls == 5 && cur != null && cur.activity == "after failed prompt") break;
		}
		var vAfterFailPrompt = client.agentView("s1");
		require(readCalls == 5 && vAfterFailPrompt != null && vAfterFailPrompt.activity == "after failed prompt",
			"agentReadDirty must drain immediately after a failed mutation");

		// CHANGED arriving during loadOlderAgentItems must drain immediately when history loading finishes.
		holdNextOlder = true;
		var olderDone = false;
		client.loadOlderAgentItems("s1", function(_) olderDone = true);
		for (_ in 0...8) { step1(); if (heldOlderReply != null) break; }
		require(heldOlderReply != null, "loadOlderAgentItems should be in flight");
		viewText = "after older load";
		srv1.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 6},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...4) step1();
		require(readCalls == 5, "CHANGED during loadOlderAgentItems must defer via agentReadDirty");
		var releaseOlder = heldOlderReply;
		heldOlderReply = null;
		if (releaseOlder == null) throw "missing held older reply";
		releaseOlder();
		for (_ in 0...16) {
			step1();
			var cur = client.agentView("s1");
			if (olderDone && readCalls == 6 && cur != null && cur.activity == "after older load") break;
		}
		var vAfterOlder = client.agentView("s1");
		require(olderDone && readCalls == 6 && vAfterOlder != null && vAfterOlder.activity == "after older load",
			"agentReadDirty must drain immediately after loadOlderAgentItems completes");

		// Transient ACTION("read") failure in push mode schedules a bounded retry that recovers cleanly.
		failNextRead = true;
		viewText = "recovered after read error";
		srv1.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 7},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...12) { step1(); if (readCalls == 7) break; }
		require(readCalls == 7, "failed read should have run once");
		now += 500.0;
		step1();
		require(readCalls == 7, "failed read must wait out bounded retry backoff instead of spin-looping");
		now += 2000.0;
		for (_ in 0...16) {
			step1();
			var cur = client.agentView("s1");
			if (readCalls == 8 && cur != null && cur.activity == "recovered after read error") break;
		}
		var vRecovered = client.agentView("s1");
		require(readCalls == 8 && vRecovered != null && vRecovered.activity == "recovered after read error",
			"transient ACTION(read) failure in push mode must recover via bounded retry");
		now += 60000.0;
		step1();
		require(readCalls == 8, "after transient retry succeeds, push client returns to zero idle reads");

		// Reconnect re-registers WATCH and reconciles AgentView cleanly.
		var pair2 = MemoryTransport.pair(1024 * 1024, 64);
		var conn2 = new RpcConnection(pair2.client, new ClockTimeSource(clock));
		var srv2 = new RpcConnection(pair2.server, new ClockTimeSource(clock));
		registerPushServer(srv2);
		viewText = "after reconnect";
		endpoint.connection = conn2;
		function step2():Void { srv2.poll(); conn2.poll(); client.poll(); }
		for (_ in 0...24) {
			step2();
			var cur = client.agentView("s1");
			if (client.agentPushActive() && cur != null && cur.activity == "after reconnect") break;
		}
		var vRecon = client.agentView("s1");
		require(client.agentPushActive() && watchCalls == 2 && readCalls == 9 && vRecon != null && vRecon.activity == "after reconnect",
			"reconnect must re-register WATCH and reconcile AgentView");
		now += 60000.0;
		step2();
		require(readCalls == 9, "reconnected push client must remain silent while unchanged");

		// Unwatching all shown sessions clears agentWatchActive cleanly.
		client.showAgents([]);
		for (_ in 0...12) { step2(); if (!client.agentPushActive() && watchCalls == 3) break; }
		require(!client.agentPushActive() && watchCalls == 3 && watchedIds.length == 0,
			"showAgents([]) must unwatch on server and clear agentWatchActive");

		client.dispose();
		conn1.close(); srv1.close();
		conn2.close(); srv2.close();

		// Part 2: Legacy server (no notifications flag in LIST) falls back to timer polling without calling WATCH.
		var legPair = MemoryTransport.pair(1024 * 1024, 64);
		var legConn = new RpcConnection(legPair.client, new ClockTimeSource(clock));
		var legSrv = new RpcConnection(legPair.server, new ClockTimeSource(clock));
		var legReads = 0;
		var legWatchCalled = false;
		var legHoldNextRead = false;
		var legHeldReply:Null<Void->Void> = null;
		var legFailError:Null<RpcError> = null;
		legSrv.register(WorkspaceAgentProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", root: "/tmp", records: [makeRecord("working")], status: "ok"});
		});
		legSrv.register(WorkspaceAgentProtocol.WATCH, function(_, ctx) {
			legWatchCalled = true;
			ctx.fail(RpcError.UnknownMethod);
		});
		legSrv.register(WorkspaceAgentProtocol.ACTION, function(q, ctx) {
			if (q.action == "read") {
				legReads++;
				if (legFailError != null) {
					ctx.fail(legFailError);
					return;
				}
				var snapshot = makeView("working", "legacy-" + legReads);
				if (legHoldNextRead) {
					legHoldNextRead = false;
					legHeldReply = function() ctx.respond(snapshot);
					return;
				}
				ctx.respond(snapshot);
			}
		});
		var legEndpoint = new TestEndpoint(legConn);
		legEndpoint.root = "/tmp";
		legEndpoint.generation = "owner";
		legEndpoint.grants = [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL];
		var legClient = new RpcWorkspaceWorkbenchClient(legEndpoint, clock);
		function stepLeg():Void { legSrv.poll(); legConn.poll(); legClient.poll(); }
		legClient.showAgents(["s1"]);
		for (_ in 0...16) { stepLeg(); if (legReads == 1) break; }
		require(!legClient.agentPushActive() && !legWatchCalled && legReads == 1,
			"Legacy server must not receive WATCH and must report agentPushActive=false");
		now += 250.0;
		for (_ in 0...12) { stepLeg(); if (legReads == 2) break; }
		var vLeg = legClient.agentView("s1");
		require(legReads == 2 && vLeg != null && vLeg.activity == "legacy-2",
			"Legacy server without push notifications must retain active-turn fallback polling");

		// 2a. Legacy slow read (> ACTIVE_READ_MS) must not manufacture spurious dirty back-to-back reads.
		legHoldNextRead = true;
		now += 250.0;
		for (_ in 0...12) { stepLeg(); if (legReads == 3 && legHeldReply != null) break; }
		require(legReads == 3 && legHeldReply != null, "Legacy slow read should be held in flight");
		now += 250.0;
		for (_ in 0...4) stepLeg();
		now += 250.0;
		for (_ in 0...4) stepLeg();
		require(legReads == 3, "Legacy timer polls during slow read must not start overlapping reads");
		var releaseLeg = legHeldReply;
		legHeldReply = null;
		if (releaseLeg == null) throw "missing held legacy read reply";
		releaseLeg();
		for (_ in 0...8) stepLeg();
		var vLegSlow = legClient.agentView("s1");
		require(legReads == 3 && vLegSlow != null && vLegSlow.activity == "legacy-3",
			"Completing a slow legacy read (> ACTIVE_READ_MS) must not trigger an immediate back-to-back read");

		// 2b. Legacy transient error backs off exponentially and holds a max-retry cooldown instead of spinning at 200ms.
		legFailError = Remote("temporary_error", "Legacy transient failure", false);
		now += 250.0;
		for (_ in 0...12) { stepLeg(); if (legReads == 4) break; }
		require(legReads == 4, "Legacy transient failure initial read should run once");
		for (_ in 0...6) { now += 250.0; stepLeg(); }
		require(legReads == 4, "Legacy transient error must back off instead of polling at 200ms");
		now += 500.0;
		for (_ in 0...12) { stepLeg(); if (legReads == 5) break; }
		require(legReads == 5, "Legacy transient error must retry after 2s backoff");
		var legDelays = [4000.0, 8000.0, 16000.0, 16000.0];
		for (i in 0...legDelays.length) {
			var expectedBefore = 5 + i;
			now += legDelays[i] - 100.0;
			for (_ in 0...4) stepLeg();
			require(legReads == expectedBefore, "Legacy transient retry must not fire before backoff expires (step " + i + ")");
			now += 100.0;
			for (_ in 0...12) { stepLeg(); if (legReads == expectedBefore + 1) break; }
			require(legReads == expectedBefore + 1, "Legacy transient retry must fire when backoff expires (step " + i + ")");
		}
		// After AGENT_READ_MAX_RETRIES exhaustion, legacy mode keeps a 16s cooldown (does not spin at 200ms).
		for (_ in 0...20) { now += 500.0; stepLeg(); }
		require(legReads == 9, "Legacy max-retry exhaustion must hold 16s cooldown instead of spinning at 200ms");
		legFailError = null;
		now += 6000.0;
		for (_ in 0...12) { stepLeg(); if (legReads == 10) break; }
		var vLegRecovered = legClient.agentView("s1");
		require(legReads == 10 && vLegRecovered != null && vLegRecovered.activity == "legacy-10",
			"Legacy mode must recover cleanly once max-retry cooldown expires");

		// 2c. Legacy permanent unknown_agent failure suppresses timer polling until tab reopen/user action.
		legFailError = Remote("unknown_agent", "Unknown agent", false);
		now += 250.0;
		for (_ in 0...12) { stepLeg(); if (legReads == 11) break; }
		require(legReads == 11, "Legacy permanent error check should execute one read");
		for (_ in 0...120) { now += 500.0; stepLeg(); }
		require(legReads == 11, "Legacy permanent unknown_agent failure must stay silent across 60 seconds");
		legFailError = null;
		legClient.showAgents([]);
		for (_ in 0...4) stepLeg();
		legClient.showAgents(["s1"]);
		for (_ in 0...12) { stepLeg(); if (legReads == 12) break; }
		var vLegReopened = legClient.agentView("s1");
		require(legReads == 12 && vLegReopened != null && vLegReopened.activity == "legacy-12",
			"Reopening a tab in legacy mode must clear permanent error suppression and read again");

		legClient.dispose();
		legConn.close(); legSrv.close();

		// Part 3: Multi-tab reconciliation (>4 tabs), tab switch during in-flight read, permanent error suppression, and per-session backoff isolation.
		var pair3 = MemoryTransport.pair(1024 * 1024, 64);
		var conn3 = new RpcConnection(pair3.client, new ClockTimeSource(clock));
		var srv3 = new RpcConnection(pair3.server, new ClockTimeSource(clock));
		var tabIds = ["s1", "s2", "s3", "s4", "s5", "s6"];
		var tabTexts:Map<String, String> = [for (id in tabIds) id => "init-" + id];
		var tabReads:Map<String, Int> = [for (id in tabIds) id => 0];
		var failById:Map<String, RpcError> = [];
		var holdReads = true;
		var heldReads:Array<{id:String, reply:Void->Void}> = [];
		function makeTabRecord(id:String):AgentRecord
			return {id: id, name: "Session " + id, group: "g1", cwd: "/tmp", thread: "t-" + id, state: "working", turn: "turn-1", workspaceRoot: "/tmp"};
		srv3.register(WorkspaceAgentProtocol.LIST, function(_, ctx) {
			ctx.respond({instance: "owner", root: "/tmp", records: [for (id in tabIds) makeTabRecord(id)], status: "ok", notifications: true});
		});
		srv3.register(WorkspaceAgentProtocol.WATCH, function(q, ctx) {
			ctx.respond({watching: true, count: q.ids.length});
		});
		srv3.register(WorkspaceAgentProtocol.ACTION, function(q, ctx) {
			if (q.action == "read") {
				var prev = tabReads.get(q.id);
				tabReads.set(q.id, (prev == null ? 0 : prev) + 1);
				var err = failById.get(q.id);
				if (err != null) {
					ctx.fail(err);
					return;
				}
				var id = q.id;
				var text = tabTexts.get(id);
				var body = text == null ? "" : text;
				var snapshot:AgentView = {
					record: makeTabRecord(id), activity: body, requests: [], error: null,
					items: [{id: "m-" + id, turn: "turn-1", kind: "agentMessage", title: "Agent", text: body, detail: "", state: "inProgress", truncated: false}],
					itemsNext: null, historyEpoch: "ep-1"
				};
				if (holdReads) heldReads.push({id: id, reply: function() ctx.respond(snapshot)});
				else ctx.respond(snapshot);
			}
		});
		var ep3 = new TestEndpoint(conn3);
		ep3.root = "/tmp";
		ep3.generation = "owner";
		ep3.grants = [WorkspaceAgentProtocol.READ, WorkspaceAgentProtocol.CONTROL];
		var client3 = new RpcWorkspaceWorkbenchClient(ep3, clock);
		function step3():Void { srv3.poll(); conn3.poll(); client3.poll(); }

		// 3a. >4 shown tabs (6 tabs) on initial connect/watch all complete reading via agentReadDirty drain.
		client3.showAgents(tabIds);
		for (_ in 0...16) { step3(); if (heldReads.length == 4 && client3.agentPushActive()) break; }
		require(client3.agentPushActive() && heldReads.length == 4,
			"Initial connect with 6 shown tabs must dispatch 4 concurrent reads and queue the remaining 2");
		var guard = 0;
		while (heldReads.length > 0 && guard++ < 16) {
			var next = heldReads.shift();
			if (next != null) next.reply();
			for (_ in 0...8) step3();
		}
		for (id in tabIds) {
			var v = client3.agentView(id);
			require(v != null && v.activity == "init-" + id,
				"All 6 shown tabs must finish reading via agentReadDirty drain (missing/stale: " + id + ")");
		}

		// 3b. Tab switch back during an in-flight read still reconciles to newer revision via agentReadDirty.
		holdReads = false;
		client3.showAgents(["s1"]);
		for (_ in 0...8) step3();
		holdReads = true;
		tabTexts.set("s1", "stale-s1");
		srv3.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 2},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...8) { step3(); if (heldReads.length == 1) break; }
		require(heldReads.length == 1 && heldReads[0].id == "s1", "s1 read should be held in flight");
		client3.showAgents(["s2"]);
		for (_ in 0...8) step3();
		tabTexts.set("s1", "newer-s1");
		holdReads = false;
		client3.showAgents(["s1"]);
		for (_ in 0...4) step3();
		while (heldReads.length > 0) {
			var next = heldReads.shift();
			if (next != null) next.reply();
		}
		for (_ in 0...16) {
			step3();
			var cur = client3.agentView("s1");
			if (cur != null && cur.activity == "newer-s1") break;
		}
		var vSwitched = client3.agentView("s1");
		require(vSwitched != null && vSwitched.activity == "newer-s1",
			"Switching back to a tab during an in-flight read must reconcile to the newer revision via agentReadDirty");

		// 3c. Permanent unknown_agent read error does not trigger a 2s retry loop over 60s.
		client3.showAgents(["s1", "s2"]);
		for (_ in 0...12) step3();
		failById.set("s1", Remote("unknown_agent", "Unknown agent", false));
		var s1BeforePerm = tabReads.get("s1");
		var permBase = s1BeforePerm == null ? 0 : s1BeforePerm;
		srv3.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 3},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...12) {
			step3();
			var curCount = tabReads.get("s1");
			if (curCount != null && curCount == permBase + 1) break;
		}
		require(tabReads.get("s1") == permBase + 1, "Permanent error test should execute one read");
		for (_ in 0...30) {
			now += 2000.0;
			step3();
		}
		require(tabReads.get("s1") == permBase + 1,
			"Permanent unknown_agent read error must not retry over 60 seconds");
		failById.remove("s1");

		// 3d. Cross-session backoff isolation: s1 fails transiently (Busy), s2 completes 50ms later, s1 waits out its backoff.
		failById.set("s1", Remote("busy", "Server busy", false));
		var s1BeforeBusy = tabReads.get("s1");
		var busyBase = s1BeforeBusy == null ? 0 : s1BeforeBusy;
		var s2BeforeIso = tabReads.get("s2");
		var s2Base = s2BeforeIso == null ? 0 : s2BeforeIso;
		srv3.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 4},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...12) {
			step3();
			var curCount = tabReads.get("s1");
			if (curCount != null && curCount == busyBase + 1) break;
		}
		require(tabReads.get("s1") == busyBase + 1, "s1 transient Busy read should have executed once");
		failById.remove("s1");
		tabTexts.set("s1", "s1-after-backoff");
		now += 50.0;
		tabTexts.set("s2", "s2-during-s1-backoff");
		srv3.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s2", revision: 2},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...12) {
			step3();
			var v2 = client3.agentView("s2");
			if (v2 != null && v2.activity == "s2-during-s1-backoff") break;
		}
		var v2Iso = client3.agentView("s2");
		require(tabReads.get("s2") == s2Base + 1 && v2Iso != null && v2Iso.activity == "s2-during-s1-backoff",
			"s2 read must succeed while s1 is in retry backoff");
		require(tabReads.get("s1") == busyBase + 1,
			"s2 read completion must not bypass s1 per-session backoff");
		now += 2000.0;
		for (_ in 0...16) {
			step3();
			var v1 = client3.agentView("s1");
			if (v1 != null && v1.activity == "s1-after-backoff") break;
		}
		var v1Recovered = client3.agentView("s1");
		require(tabReads.get("s1") == busyBase + 2 && v1Recovered != null && v1Recovered.activity == "s1-after-backoff",
			"s1 must retry and recover once its per-session backoff expires");

		// 3e. Push mode exponential retry progression (2s -> 4s -> 8s -> 16s -> 16s), AGENT_READ_MAX_RETRIES exhaustion,
		// and fresh retry budget on subsequent explicit user refresh.
		failById.set("s1", Remote("temporary_error", "Flaky push read", false));
		var s1BeforeExp = tabReads.get("s1");
		var expBase = s1BeforeExp == null ? 0 : s1BeforeExp;
		srv3.notify(WorkspaceAgentProtocol.CHANGED, {workspace: "workspace", instance: "owner", id: "s1", revision: 5},
			WorkspaceAgentProtocol.encodeChange);
		for (_ in 0...12) {
			step3();
			var curCount = tabReads.get("s1");
			if (curCount != null && curCount == expBase + 1) break;
		}
		require(tabReads.get("s1") == expBase + 1, "Exponential backoff test should execute initial read once");
		var expDelays = [2000.0, 4000.0, 8000.0, 16000.0, 16000.0];
		for (i in 0...expDelays.length) {
			var expectedBefore = expBase + 1 + i;
			now += expDelays[i] - 100.0;
			for (_ in 0...4) step3();
			require(tabReads.get("s1") == expectedBefore,
				"Push retry must not fire before exponential backoff delay " + expDelays[i] + "ms (step " + i + ")");
			now += 100.0;
			for (_ in 0...12) {
				step3();
				var curCount = tabReads.get("s1");
				if (curCount != null && curCount == expectedBefore + 1) break;
			}
			require(tabReads.get("s1") == expectedBefore + 1,
				"Push retry must fire after exponential backoff delay " + expDelays[i] + "ms (step " + i + ")");
		}
		// Exhausted after AGENT_READ_MAX_RETRIES (5 retries = 6 total attempts): must remain silent over 60s.
		for (_ in 0...30) { now += 2000.0; step3(); }
		require(tabReads.get("s1") == expBase + 6,
			"Push mode must stop retrying once AGENT_READ_MAX_RETRIES is exhausted");
		// Subsequent explicit user refresh gets a fresh retry budget (starts again at 2s backoff).
		client3.agentAction("s1", "read", "", null);
		for (_ in 0...12) {
			step3();
			var curCount = tabReads.get("s1");
			if (curCount != null && curCount == expBase + 7) break;
		}
		require(tabReads.get("s1") == expBase + 7, "Explicit user refresh after exhaustion should execute once");
		failById.remove("s1");
		tabTexts.set("s1", "s1-fresh-budget-recovered");
		now += 1900.0;
		for (_ in 0...4) step3();
		require(tabReads.get("s1") == expBase + 7,
			"Fresh retry budget after exhaustion must wait out initial 2s backoff");
		now += 100.0;
		for (_ in 0...12) {
			step3();
			var v1Fresh = client3.agentView("s1");
			if (v1Fresh != null && v1Fresh.activity == "s1-fresh-budget-recovered") break;
		}
		var v1FreshDone = client3.agentView("s1");
		require(tabReads.get("s1") == expBase + 8 && v1FreshDone != null && v1FreshDone.activity == "s1-fresh-budget-recovered",
			"Explicit user refresh after max-retry exhaustion must get a fresh retry budget and recover");

		client3.dispose();
		conn3.close(); srv3.close();
	}

	// ---- 5. PhoneCore, PhoneShell, MachinesScreen & SessionList

	static function testPhoneShellAndCore(folder:String):Void {
		// 5a. SessionList.kindLabel covers every SessionKind (including Antigravity & OpenCode).
		var allKinds = [SessionKind.Claude, SessionKind.Codex, SessionKind.Antigravity, SessionKind.OpenCode, SessionKind.Terminal, SessionKind.Chat, SessionKind.Other];
		for (kind in allKinds) {
			var label = SessionList.kindLabel(kind);
			require(label != null && label.length > 0, "SessionList.kindLabel returned null/empty for " + Std.string(kind));
		}
		require(SessionList.kindLabel(SessionKind.Antigravity) == "Antigravity", "kindLabel(Antigravity) must be Antigravity");
		require(SessionList.kindLabel(SessionKind.OpenCode) == "OpenCode", "kindLabel(OpenCode) must be OpenCode");

		// 5b. SessionIndex filtering & sectioning.
		var nowMs = Date.now().getTime();
		var entries:Array<SessionEntry> = [
			{id: "s-claude", name: "Claude fix", machineId: "machine-1", workspaceId: "w1", workspaceName: "Alpha",
				groupPath: ["g1"], groupNames: ["Work"], kind: SessionKind.Claude, state: SessionState.Working, lastActive: nowMs, last: "Editing"},
			{id: "s-codex", name: "Codex review", machineId: "machine-1", workspaceId: "w1", workspaceName: "Alpha",
				groupPath: ["g1", "g2"], groupNames: ["Work", "Sub"], kind: SessionKind.Codex, state: SessionState.Idle, lastActive: nowMs - 1000, last: "Done"},
			{id: "s-anti", name: "Antigravity audit", machineId: "machine-1", workspaceId: "w1", workspaceName: "Alpha",
				groupPath: ["g1", "g2"], groupNames: ["Work", "Sub"], kind: SessionKind.Antigravity, state: SessionState.Attention, lastActive: nowMs - 2000, last: "Needs input"},
			{id: "s-open", name: "OpenCode refactor", machineId: "machine-1", workspaceId: "w2", workspaceName: "Beta",
				groupPath: [], groupNames: [], kind: SessionKind.OpenCode, state: SessionState.Working, lastActive: nowMs - 3000, last: "Refactoring"},
			{id: "term-1", name: "Build shell", machineId: "machine-1", workspaceId: "w1", workspaceName: "Alpha",
				groupPath: ["g1"], groupNames: ["Work"], kind: SessionKind.Terminal, state: SessionState.Idle, lastActive: nowMs - 4000, last: "$ cargo test"}
		];
		var idx = new SessionIndex();
		idx.replace(entries);
		var antiOnly = idx.query({kinds: [SessionKind.Antigravity], sectioning: SessionSectioning.None});
		require(antiOnly.length == 1 && antiOnly[0].entries.length == 1 && antiOnly[0].entries[0].id == "s-anti",
			"SessionIndex must filter Antigravity sessions");
		var openOnly = idx.query({kinds: [SessionKind.OpenCode], sectioning: SessionSectioning.None});
		require(openOnly.length == 1 && openOnly[0].entries.length == 1 && openOnly[0].entries[0].id == "s-open",
			"SessionIndex must filter OpenCode sessions");
		var parentGroup = idx.query({groups: ["g1"], sectioning: SessionSectioning.None});
		require(parentGroup.length == 1 && parentGroup[0].entries.length == 4,
			"filtering by parent group must include nested child-group sessions");
		var byState = idx.query({sectioning: SessionSectioning.State});
		require(byState.length == 3 && byState[0].id == "attention" && byState[1].id == "working" && byState[2].id == "recent",
			"State sectioning must order Needs you -> Working -> Recent");

		// 5c. Headless PhoneShell + PhoneCore + MachinesScreen tests.
		var appFolder = folder + "/phone-app";
		FileSystem.createDirectory(appFolder);
		Sys.putEnv("PRAGTICAL_PORTABLE", appFolder);

		var fonts = haxeon.ui.FontCollection.create();
		fonts.add(testing.TestFonts.sans());
		var clock = function() return Sys.time() * 1000;
		var pair = MemoryTransport.pair(1024 * 1024, 64);
		var conn = new RpcConnection(pair.client, new ClockTimeSource(clock));
		var server = new RpcConnection(pair.server, new ClockTimeSource(clock));
		var endpoint = new TestEndpoint(conn);
		endpoint.root = "/tmp";
		endpoint.generation = "owner";
		endpoint.grants = null;

		// The lease and the size, as the service keeps them.
		var controlled:Map<String, Bool> = [];
		var termColumns = 80, termRows = 24;
		function termInfo(id:String):TerminalInfo {
			var held = controlled.get(id) == true;
			return {id: id, name: "Build shell", cwd: "/tmp", state: "running", exitCode: 0, columns: termColumns, rows: termRows,
				start: Int64.ofInt(0), end: Int64.ofInt(0), restartable: true, historyAvailable: true, controller: held, controlled: held, notifications: true};
		}
		var termRecord:TerminalRecord = {id: "term-1", name: "Build shell", group: "g1", cwd: "/tmp", workspaceRoot: "/tmp",
			instance: "owner", state: "running", exitCode: 0, available: true, revision: Int64.ofInt(1)};
		server.register(WorkspaceTerminalProtocol.LIST, function(_, ctx) ctx.respond({
			instance: "owner", workspaceRoot: "/tmp", terminals: [termRecord], next: null,
			agentProviders: ["claude", "codex", "antigravity", "opencode"],
			groups: [
				{id: "g1", name: "Work", cwd: "/tmp", revision: 1, parent: null},
				{id: "g2", name: "Sub", cwd: "/tmp", revision: 1, parent: "g1"}
			]
		}));
		server.register(WorkspaceTerminalProtocol.OPEN, function(q, ctx) {
			if (q.noControl != true) controlled.set(q.id, true);
			ctx.respond(termInfo(q.id));
		});
		server.register(WorkspaceTerminalProtocol.SNAPSHOT, function(q, ctx) {
			var emulator = terminalkit.Emulator.open(termColumns, termRows);
			var screen = emulator.screenSnapshot();
			emulator.close();
			ctx.respond({terminal: termInfo(q.id), data: screen, cursor: Int64.ofInt(0)});
		});
		server.register(WorkspaceTerminalProtocol.REPLAY, function(q, ctx) ctx.respond({terminal: termInfo(q.id), events: [], next: Int64.ofInt(0), end: Int64.ofInt(0)}));
		server.register(WorkspaceTerminalProtocol.SET_CONTROL, function(q, ctx) {
			controlled.set(q.id, q.claim);
			ctx.respond(termInfo(q.id));
		});
		server.register(WorkspaceTerminalProtocol.RESIZE, function(q, ctx) {
			termColumns = q.columns;
			termRows = q.rows;
			ctx.respond(termInfo(q.id));
		});
		server.register(WorkspaceTerminalProtocol.UNWATCH, function(q, ctx) ctx.respond(q));

		var client = new RpcWorkspaceWorkbenchClient(endpoint, clock);
		client.poll();
		client.refreshTerminals(true);
		for (_ in 0...20) { server.poll(); conn.poll(); client.poll(); }

		var runtime = Runtime.start();
		var app = new ExosuitApp(fonts, ExosuitPalette.theme(false), null, null, null, null, false, null,
			function(id, cwd, restored, requestFrame, palette, group, directory)
				return TerminalPane.openRemote(function() return endpoint, id, cwd, restored, requestFrame, palette, group, directory, fonts, true));
		app.ui.diagnose(haxeon.ui.core.UiDiagnostics.parse(Sys.getEnv));
		app.formFactorOverride = "phone";

		function submitPhone():RenderNode {
			var root:RenderNode = null;
			for (_ in 0...3) {
				server.poll();
				conn.poll();
				client.poll();
				app.terminalTabs.pollTerminals();
				root = app.submit(new haxeon.ui.LayoutFrame(390, 800) { deltaSeconds = 0.016 }); // the time lets page slides end
			}
			return root;
		}

		withCleanup(function() {
			PhoneShell.remoteMachines = null;
			app.detachWorkbench(client);
			app.dispose();
			client.dispose();
			conn.close();
			server.close();
			runtime.dispose();
			fonts.dispose();
		}, function() {
			// Empty state renders cleanly with bottom navigation tabs.
			var emptyRoot = submitPhone();
			app.focusView("sessions");
			emptyRoot = submitPhone();
			var phoneShell = Std.downcast(app.shell, PhoneShell);
			if (phoneShell == null) throw "formFactorOverride='phone' must mount PhoneShell";
			var emptyText = collectText(emptyRoot);
			require(findByLabel(emptyRoot, "Sessions") != null && findByLabel(emptyRoot, "Files") != null
				&& findByLabel(emptyRoot, "Search") != null && findByLabel(emptyRoot, "Machines") != null,
				"PhoneShell bottom bar must expose Sessions, Files, Search, and Machines");
			require(emptyText.indexOf("No sessions") >= 0 || emptyText.indexOf("Pair") >= 0 || emptyText.indexOf("offline") >= 0,
				"Empty sessions screen must render an empty-state message: " + emptyText);

			// Attach FakePhoneWorkbenchMachine and verify rendering & filtering of all kinds (including Antigravity & OpenCode).
			var fakeMachine = new FakePhoneWorkbenchMachine("DevBox", [
				{id: "w1", name: "Alpha", folders: ["/tmp"], scratch: null, revision: 1},
				{id: "w2", name: "Beta", folders: [], scratch: null, revision: 1}
			]);
			fakeMachine.index.replace(entries);
			fakeMachine.openId = "w1";
			fakeMachine.clients.set("w1", client);
			app.attachWorkbenchMachine(fakeMachine);
			app.attachWorkbench(client);
			phoneShell.state().workspace = null;
			phoneShell.showTab("sessions");
			var allRoot = submitPhone();
			var allText = collectText(allRoot);
			for (expected in ["Claude fix", "Codex review", "Antigravity audit", "OpenCode refactor", "Build shell"])
				require(allText.indexOf(expected) >= 0, "AllSessionsScreen missing session: " + expected);

			phoneShell.state().kinds = [SessionKind.Antigravity];
			phoneShell.refresh();
			var antiText = collectText(submitPhone());
			require(antiText.indexOf("Antigravity audit") >= 0 && antiText.indexOf("Claude fix") < 0 && antiText.indexOf("Build shell") < 0,
				"Kind filter for Antigravity must show only Antigravity sessions");

			phoneShell.state().kinds = [SessionKind.OpenCode];
			phoneShell.refresh();
			var openText = collectText(submitPhone());
			require(openText.indexOf("OpenCode refactor") >= 0 && openText.indexOf("Antigravity audit") < 0,
				"Kind filter for OpenCode must show only OpenCode sessions");
			phoneShell.state().kinds = [];
			phoneShell.refresh();

			// Snackbar non-blocking check (P0-10): snack-holder must have hitTestSelf == false and not swallow bottom-bar taps.
			phoneShell.notice("Opening workspace…");
			var snackRoot = submitPhone();
			require(collectText(snackRoot).indexOf("Opening workspace…") >= 0, "Snackbar text did not render");
			var snackHolder:Null<RenderNode> = null;
			snackRoot.walk(function(node) {
				if (snackHolder == null && node.styleId == "snack-holder") snackHolder = node;
			});
			if (snackHolder == null) {
				snackRoot.walk(function(node) {
					if (snackHolder == null && node.styleId == "phone-snack") snackHolder = node.parent;
				});
			}
			if (snackHolder == null) {
				snackRoot.walk(function(node) {
					if (snackHolder == null && node.text == "Opening workspace…" && node.parent != null) snackHolder = node.parent.parent;
				});
			}
			var holder = snackHolder;
			if (holder == null) throw "Could not locate snackbar overlay holder in render tree";
			require(!holder.hitTestSelf, "P0-10 regression: snackbar holder must have hitTestSelf == false so it does not swallow touches");

			var filesTab = findByLabel(snackRoot, "Files");
			if (filesTab == null) throw "Files bottom bar item missing while snackbar shown";
			var filesBounds = filesTab.globalBounds();
			app.ui.pointerDown(filesBounds.x + filesBounds.width / 2, filesBounds.y + filesBounds.height / 2, 0);
			app.ui.pointerUp(filesBounds.x + filesBounds.width / 2, filesBounds.y + filesBounds.height / 2, 0);
			submitPhone();
			require(phoneShell.focusedView() == "files",
				"P0-10 regression: tapping Files bottom bar tab while snackbar is visible was swallowed");

			// MachinesScreen visible error & status surfacing (P0-12) using a real RemoteMachines instance.
			var errRemote = new RemoteMachines(runtime.events, clock, new MemoryPairedStore(), phoneShell.refresh);
			errRemote.connectSaved(true);
			PhoneShell.remoteMachines = errRemote;
			phoneShell.showTab("machines");
			phoneShell.refresh();
			var errMachinesText = collectText(submitPhone());
			require(errMachinesText.indexOf("Saved pairings could not be opened") >= 0,
				"P0-12 regression: MachinesScreen must surface Keystore/vault error without expanding pairing");

			errRemote.beginPairing("invalid-pairing-url");
			phoneShell.refresh();
			var badUrlText = collectText(submitPhone());
			require(badUrlText.indexOf("Enter the complete one-time pairing URL") >= 0,
				"MachinesScreen must surface pairing URL error");
			errRemote.dispose();

			var mKeys = NoiseSession.generateKeypair();
			var dKeys = NoiseSession.generateKeypair();
			var cardStore = new MemoryPairedStore([{
				machineId: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
				deviceId: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
				relayOrigin: "https://relay.example",
				staticPrivateKey: DevicePairing.hex(dKeys.privateKey),
				deviceToken: repeat("5", 64),
				machineStaticPublicKey: DevicePairing.hex(mKeys.publicKey),
				name: "Studio Mac"
			}]);
			var cardRemote = new RemoteMachines(runtime.events, clock, cardStore, phoneShell.refresh);
			cardRemote.connectSaved(false);
			PhoneShell.remoteMachines = cardRemote;
			phoneShell.refresh();
			var cardText = collectText(submitPhone());
			require(cardText.indexOf("Studio Mac") >= 0, "MachinesScreen must render paired machine card");
			cardRemote.forget("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb");
			phoneShell.refresh();
			var afterForgetText = collectText(submitPhone());
			require(afterForgetText.indexOf("Studio Mac") < 0, "MachinesScreen must drop machine card after forget()");
			cardRemote.dispose();
			PhoneShell.remoteMachines = null;
			phoneShell.refresh();
			wipe(mKeys.privateKey);
			wipe(dKeys.privateKey);

			// PhoneCore creation & selection flow (P0-9).
			var core:PhoneCore = phoneShell.core();
			require(core.machineName() == "DevBox" && core.workspaces().length == 2, "PhoneCore did not read machine & workspaces");
			require(core.workspaceName("w1") == "Alpha" && core.workspaceName(null) == "All workspaces", "PhoneCore.workspaceName mismatch");
			require(core.sessionCount(null) == 5 && core.sessionCount("w1") == 4, "PhoneCore.sessionCount mismatch");

			var groups = core.groupsOf("w1");
			require(groups.length == 2 && groups[0].id == "g1" && groups[0].depth == 0
				&& groups[1].id == "g2" && groups[1].depth == 1,
				"PhoneCore.groupsOf must return parent before child with nesting depth");

			// Opening a session in an unopened workspace triggers openWorkspace() and stays pending until cancelled.
			var betaOpen = core.open(entries[3]);
			require(betaOpen == null && fakeMachine.openedRequests.indexOf("w2") >= 0,
				"PhoneCore.open() on unopened workspace must request opening that workspace");
			core.cancelPending();
			require(core.pollPending() == null, "cancelPending() must clear pending session open");

			// Restore open workspace w1 and open existing catalog terminal term-1.
			fakeMachine.openId = "w1";
			var termEntry = entries[4];
			require(core.canOperate(termEntry), "PhoneCore.canOperate() must be true for controllable catalog terminal");
			var termView = core.open(termEntry);
			require(termView != null && core.panelLive(termView), "PhoneCore.open() must return live view for catalog terminal");

			// Leaving a terminal's screen gives its control back, by a tab or by Back; its pane stays open.
			var termPane = Std.downcast(termView, TerminalPane);
			if (termPane == null) throw "The catalog terminal's view is not a TerminalPane";
			function untilControl(want:Bool, message:String):Void {
				for (_ in 0...40) {
					submitPhone();
					// As ExosuitApp.pollBackground does; not in submitPhone, because it also consumes core.pollNew().
					phoneShell.poll();
					if (termPane.controlling() == want) return;
				}
				throw message + ": " + termPane.controlStatus() + " (shown: " + phoneShell.focusedView() + ")";
			}
			phoneShell.openSession(termEntry);
			untilControl(true, "The shown terminal did not get control");
			phoneShell.showTab("machines");
			untilControl(false, "A terminal left for the Machines tab kept control");
			require(controlled.get("term-1") == false && core.panelLive(termPane), "Leaving must release control and keep the pane open");
			phoneShell.showTab("sessions");
			phoneShell.openSession(termEntry);
			untilControl(true, "The terminal shown again did not claim control");
			phoneShell.back();
			untilControl(false, "A terminal left with Back kept control");

			// Creating a Terminal session resolves via pollNew().
			core.create(SessionKind.Terminal);
			var createdTerm = core.pollNew();
			if (createdTerm == null) throw "PhoneCore.create(Terminal) -> pollNew() returned null";
			require(core.panelLive(createdTerm.view),
				"PhoneCore.create(Terminal) -> pollNew() must return a live terminal view");

			// Creating a Claude session in default agentSessionMode='terminal' must also resolve via pollNew() (P0-9).
			require(core.create(SessionKind.Claude), "PhoneCore.create(Claude) returned false: " + core.takeFailure());
			var createdClaude = core.pollNew();
			for (_ in 0...20) {
				if (createdClaude != null) break;
				server.poll(); conn.poll(); client.poll();
				app.terminalTabs.pollTerminals();
				createdClaude = core.pollNew();
			}
			if (createdClaude == null) throw "P0-9 regression: PhoneCore.create(Claude) in terminal session mode did not resolve via pollNew()";
			require(core.panelLive(createdClaude.view),
				"P0-9 regression: PhoneCore.create(Claude) -> pollNew() must return a live view");
		});
	}
}
