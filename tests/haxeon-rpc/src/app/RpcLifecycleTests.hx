package app;

import haxeon.rpc.*;
import haxe.io.Bytes;
import std.wire.WireError;
import workspace.transport.RpcCalls;
import workspace.transport.ClockTimeSource;

private class Attempt implements RpcConnectAttempt {
	public var cancelled:Bool = false;

	public function new() {}

	public function cancel():Void {
		cancelled = true;
	}
}

private class Connector implements RpcConnector {
	public final callbacks:Array<Result<MessageTransport, RpcError>->Void> = [];
	public final attempts:Array<Attempt> = [];

	public function new() {}

	public function connect(complete:Result<MessageTransport, RpcError>->Void):RpcConnectAttempt {
		callbacks.push(complete);
		var attempt = new Attempt();
		attempts.push(attempt);
		return attempt;
	}
}

class RpcLifecycleTests {
	static function require(value:Bool, message:String):Void {
		if (!value)
			throw message;
	}

	/** The Welcome a server offering `offered` sends a client that offered the same, as raw bytes. */
	static function capturedWelcome(clock:Void->Float, offered:Array<String>):Bytes {
		var toServer = MemoryTransport.pair(4096, 16), fromServer = MemoryTransport.pair(4096, 16);
		var client = RpcHandshake.client(toServer.client, new ClockTimeSource(clock),
			new RpcPeerOptions("client/1", offered, [], 50, 1024, 4, 4096), offered);
		client.poll();
		var hello = toServer.server.receive();
		require(hello != null, "client sent no Hello");
		var server = RpcHandshake.server(fromServer.server, new ClockTimeSource(clock),
			new RpcPeerOptions(WELCOME_APPLICATION, offered, [], 50, 1024, 4, 4096));
		fromServer.client.send(hello);
		for (_ in 0...4)
			server.poll();
		var welcome = fromServer.client.receive();
		require(welcome != null, "server sent no Welcome");
		return welcome;
	}

	static final WELCOME_APPLICATION = "server/w";

	/**
		`welcome` with its protocol and codec versions raised by `protocolStep` and `codecStep`. They are encoded as the
		two positive fixints just before the application name's fixstr, which is found by its bytes. (haxeon keeps
		RpcProtocol, its encoder and its version constants, internal.)
	**/
	static function versioned(welcome:Bytes, protocolStep:Int, codecStep:Int):Bytes {
		var name = Bytes.ofString(WELCOME_APPLICATION);
		for (at in 2...welcome.length - name.length) {
			var protocol = welcome.get(at - 2), codec = welcome.get(at - 1);
			if (welcome.get(at) != 0xA0 + name.length || protocol < 1 || protocol > 0x7E || codec < 1 || codec > 0x7E
				|| welcome.sub(at + 1, name.length).compare(name) != 0)
				continue;
			var copy = welcome.sub(0, welcome.length);
			copy.set(at - 2, protocol + protocolStep);
			copy.set(at - 1, codec + codecStep);
			return copy;
		}
		throw "the captured Welcome has no protocol and codec versions before its application name";
	}

	/** How a client offering `options` refuses `welcome`; throws when it does not, or publishes a connection. */
	static function welcomeRefused(clock:Void->Float, options:RpcPeerOptions, welcome:Bytes):RpcError {
		var pair = MemoryTransport.pair(4096, 16);
		var negotiating = RpcHandshake.client(pair.client, new ClockTimeSource(clock), options, options.offered());
		negotiating.poll();
		require(pair.server.receive() != null, "client sent no Hello");
		pair.server.send(welcome);
		for (_ in 0...4)
			negotiating.poll();
		require(negotiating.connection == null, "a refused Welcome published a connection");
		if (negotiating.failure == null)
			throw "the client accepted a Welcome it must refuse";
		return negotiating.failure;
	}

	/** When the client wants its next poll, on the test's millisecond clock, or null. */
	static function wakeAt(client:RpcClient):Null<Float> {
		var at = client.nextWakeAt();
		return at == null ? null : ClockTimeSource.milliseconds(at);
	}

	/** Whether the client wants its next poll at `expected` on the test's clock (an Instant keeps it to rounding). */
	static function wakesAt(client:RpcClient, expected:Float):Bool {
		var at = wakeAt(client);
		return at != null && Math.abs(at - expected) < 1e-3;
	}

	static function pump(client:RpcClient, server:RpcHandshake):Void {
		for (index in 0...8) {
			client.poll();
			server.poll();
		}
	}

	/**
		retryNow, for a host that learned the network changed: a client waiting out a grown backoff dials at the next poll
		and its backoff starts again at the base; without redial a connected client is left alone, with redial it is dropped
		(its calls fail) and dials again; a closed client stays closed.
	**/
	static function retryNow(options:RpcPeerOptions):Void {
		var now = 0.0;
		var clock = function() return now;
		var connector = new Connector();
		var ready:Array<RpcConnection> = [];
		var client = new RpcClient(connector, new ClockTimeSource(clock), function() return 1.0, options, function(connection, _, _) ready.push(connection), 10, 40, 30);
		var wake = function():Float {
			var at = wakeAt(client);
			if (at == null) throw "retryNow fixture: no wake time";
			return at;
		};
		var offline = function(index:Int) connector.callbacks[index](Err(ConnectFailed("offline", true)));
		// Three failed dials grow the backoff to its cap (10, 20, 40).
		for (index in 0...3) {
			client.poll();
			require(connector.callbacks.length == index + 1, "retryNow fixture: no dial");
			offline(index);
			if (index < 2)
				now = wake() + 1e-4;
		}
		require(client.state == Disconnected && wakesAt(client, now + 40), "retryNow fixture: backoff did not grow");
		now += 5;
		client.poll();
		require(connector.callbacks.length == 3, "A client dialed during its backoff");
		client.retryNow();
		client.poll();
		require(connector.callbacks.length == 4 && client.state == Connecting, "retryNow did not dial at the next poll");
		offline(3);
		require(wakesAt(client, now + 10), "retryNow did not reset the backoff: next wait " + (wake() - now));

		// Connected: retryNow() leaves the connection alone; retryNow(true) drops it and the next poll dials again.
		now = wake() + 1e-4;
		client.poll();
		var pair = MemoryTransport.pair(4096, 16);
		connector.callbacks[4](Ok(pair.client));
		var server = RpcHandshake.server(pair.server, new ClockTimeSource(clock), new RpcPeerOptions("server/2", ["read"], [], 50, 1024, 4, 4096));
		pump(client, server);
		require(client.state == Connected && ready.length == 1, "retryNow fixture: no connection");
		var connection = ready[0];
		var service = server.connection;
		if (service == null)
			throw "missing server connection";
		var method = new RpcMethod<String, String>(100, function(value:String) return Bytes.ofString(value), function(bytes:Bytes):Result<String, WireError> return Ok(bytes.toString()), function(value:String) return Bytes.ofString(value),
			function(bytes:Bytes):Result<String, WireError> return Ok(bytes.toString()));
		service.register(method, function(_, _) {});
		var failed:Null<RpcError> = null;
		RpcCalls.call(connection, method, "pending", 1000, function(_) throw "A dropped call completed", function(error) failed = error);
		service.poll();
		client.retryNow(false);
		client.poll();
		require(client.state == Connected && client.current() == connection && connection.isOpen() && connector.callbacks.length == 5
			&& failed == null, "retryNow without redial touched a healthy connection");
		client.retryNow(true);
		require(failed != null && !connection.isOpen() && client.current() == null && client.state == Disconnected,
			"retryNow(true) kept the connection or its call");
		client.poll();
		require(connector.callbacks.length == 6 && client.state == Connecting, "retryNow(true) did not dial at the next poll");
		var next = MemoryTransport.pair(4096, 16);
		connector.callbacks[5](Ok(next.client));
		pump(client, RpcHandshake.server(next.server, new ClockTimeSource(clock), new RpcPeerOptions("server/2", ["read"], [], 50, 1024, 4, 4096)));
		require(client.state == Connected && ready.length == 2 && client.current() == ready[1] && ready[1] != connection,
			"retryNow(true) did not reconnect");

		// Closed: nothing.
		client.close();
		client.retryNow(true);
		client.retryNow();
		now += 1000;
		client.poll();
		require(client.state == Closed && connector.callbacks.length == 6, "retryNow reopened a closed client");
	}

	public static function run():Void {
		var now = 0.0;
		var clock = function() return now;
		var connector = new Connector();
		var offers = ["read", "events"];
		var options = new RpcPeerOptions("client/1", offers, ["read"], 50, 1024, 4, 4096);
		offers.push("secret");
		var ready:Array<RpcConnection> = [],
			generations:Array<Int> = [],
			capabilities:Array<Array<String>> = [];
		var client = new RpcClient(connector, new ClockTimeSource(clock), function() return 1.0, options, function(connection, generation, accepted) {
			ready.push(connection);
			generations.push(generation);
			capabilities.push(accepted);
			accepted.push("mutated-hook");
		}, 10, 40, 30);
		require(client.state == Disconnected && wakesAt(client, 0), "initial scheduling");
		client.poll();
		require(client.state == Connecting && connector.callbacks.length == 1 && client.generation == 1, "connect not started");
		var pair = MemoryTransport.pair(4096, 16);
		connector.callbacks[0](Ok(pair.client));
		connector.callbacks[0](Ok(pair.client));
		require(pair.client.isOpen(), "duplicate callback closed adopted transport");
		require(client.state == Handshaking && client.current() == null, "privileged connection exposed before handshake");
		var server = RpcHandshake.server(pair.server, new ClockTimeSource(clock), new RpcPeerOptions("server/2", ["read", "events", "secret"], [], 50, 1024, 4, 4096));
		pump(client, server);
		require(client.state == Connected && ready.length == 1 && generations[0] == 1 && client.remoteApplication == "server/2", "handshake did not establish");
		require(client.capabilities().length == 2
			&& client.capabilities().indexOf("secret") < 0
			&& client.capabilities().indexOf("mutated-hook") < 0,
			"policy widened or hook mutated it");
		var first = ready[0];
		require(client.isCurrent(1), "fresh generation guard false");
		var method = new RpcMethod<String, String>(100, function(value:String) return Bytes.ofString(value), function(bytes:Bytes):Result<String, WireError> return Ok(bytes.toString()), function(value:String) return Bytes.ofString(value),
			function(bytes:Bytes):Result<String, WireError> return Ok(bytes.toString()));
		var service = server.connection;
		if (service == null)
			throw "missing server connection";
		var retained:Array<RpcContext<String>> = [];
		service.register(method, function(request, context) {
			retained.push(context);
		});
		var failures = 0, ambiguous = false;
		RpcCalls.call(first, method, "mutation", 25, function(value) {
			throw "old request completed";
		}, function(error) {
			failures++;
			ambiguous = error.mayHaveRun();
		});
		require(wakesAt(client, 25), "host timer missed pending call deadline");
		service.poll();
		require(retained.length == 1, "request did not reach handler");
		pair.server.close();
		client.poll();
		service.poll();
		require(failures == 1 && ambiguous && !retained[0].respond("late") && !client.isCurrent(1), "old generation callback resurrected mutation");
		require(client.state == Disconnected && client.current() == null && !first.isOpen() && wakesAt(client, 10), "disconnect lifecycle");
		client.poll();
		require(connector.callbacks.length == 1, "backoff ignored");
		now = 10 + 1e-4;
		client.poll();
		require(client.generation == 2, "new generation missing");
		var second = MemoryTransport.pair(4096, 16);
		connector.callbacks[1](Ok(second.client));
		var reducedServer = RpcHandshake.server(second.server, new ClockTimeSource(clock), new RpcPeerOptions("server/2", ["read"], [], 50, 1024, 4, 4096));
		pump(client, reducedServer);
		require(ready.length == 2 && client.capabilities().length == 1 && generations[1] == 2, "capability reduction lost");
		require(ready[1].pendingCalls() == 0 && reducedServer.connection != null && reducedServer.connection.activeRequests() == 0,
			"old request replayed after reconnect");
		var late = MemoryTransport.pair();
		connector.callbacks[0](Ok(late.client));
		require(!late.client.isOpen() && client.current() == ready[1], "stale connect callback replaced generation");
		second.server.close();
		client.poll();
		now = 30 + 1e-4;
		client.poll();
		var third = MemoryTransport.pair(4096, 16);
		connector.callbacks[2](Ok(third.client));
		pump(client, RpcHandshake.server(third.server, new ClockTimeSource(clock), new RpcPeerOptions("server/3", ["read", "events"], [], 50, 1024, 4, 4096)));
		require(client.capabilities().length == 1 && client.capabilities()[0] == "read", "reconnect silently regained capability");
		client.close();
		now = 1000;
		client.poll();
		require(client.state == Closed && client.current() == null && wakeAt(client) == null && connector.callbacks.length == 3, "explicit close retried");

		// Timeout cancels its attempt; late completion loses ownership immediately.
		connector = new Connector();
		client = new RpcClient(connector, new ClockTimeSource(clock), function() return 0.0, options, function(_, _, _) {}, 10, 40, 30);
		client.poll();
		now = 1030 + 1e-4;
		client.poll();
		require(connector.attempts[0].cancelled && client.state == Disconnected && wakesAt(client, 1035), "connect timeout or jitter ignored");
		late = MemoryTransport.pair();
		connector.callbacks[0](Ok(late.client));
		require(!late.client.isOpen(), "timed-out attempt leaked transport");
		// The retry is due at 1035 to an Instant's rounding, which can put it a hair after the millisecond.
		now = 1035 + 1e-4;
		client.poll();
		client.close();
		require(connector.attempts[1].cancelled, "close did not cancel pending attempt");
		late = MemoryTransport.pair();
		connector.callbacks[1](Ok(late.client));
		require(!late.client.isOpen(), "closed client accepted late transport");

		// Backoff doubles to a cap; non-retryable refusal is visible and terminal.
		now = 0;
		connector = new Connector();
		client = new RpcClient(connector, new ClockTimeSource(clock), function() return 1.0, options, function(_, _, _) {}, 10, 40, 30);
		for (index in 0...4) {
			client.poll();
			connector.callbacks[index](Err(ConnectFailed("offline", true)));
			var expected = index == 0 ? 10.0 : index == 1 ? 20.0 : 40.0;
			require(wakesAt(client, now + expected), "backoff failed to double/cap");
			now += expected + 1e-4;
		}
		client.poll();
		connector.callbacks[4](Err(ConnectFailed("authentication_refused", false)));
		require(client.state == Closed
			&& client.lastError != null
			&& client.lastError.match(ConnectFailed("authentication_refused", false)), "authentication refusal retried");
		client.poll();
		require(connector.callbacks.length == 5, "terminal refusal attempted reconnect");

		// An unanswered Hello expires without publishing a connection.
		now = 0;
		connector = new Connector();
		client = new RpcClient(connector, new ClockTimeSource(clock), function() return 1.0, options, function(_, _, _) {
			throw "timeout established";
		}, 10, 40, 30);
		client.poll();
		pair = MemoryTransport.pair();
		connector.callbacks[0](Ok(pair.client));
		client.poll();
		now = 50 + 1e-4;
		client.poll();
		require(client.state == Disconnected
			&& client.lastError != null
			&& client.lastError.match(HandshakeTimeout)
			&& !pair.client.isOpen(),
			"handshake timeout leaked connection");
		client.close();

		// Application authorization refusal travels across the handshake.
		now = 0;
		pair = MemoryTransport.pair();
		var negotiating = RpcHandshake.client(pair.client, new ClockTimeSource(clock), options, options.offered());
		server = RpcHandshake.server(pair.server, new ClockTimeSource(clock), options, function(_, _) return Err(AuthorizationFailed("denied")));
		for (index in 0...8) {
			negotiating.poll();
			server.poll();
		}
		require(negotiating.failure != null
			&& negotiating.failure.match(AuthorizationFailed("denied"))
			&& negotiating.connection == null
			&& server.isFinished(),
			"authorization refusal lost");

		// Required capabilities cannot disappear.
		pair = MemoryTransport.pair();
		negotiating = RpcHandshake.client(pair.client, new ClockTimeSource(clock), options, options.offered());
		server = RpcHandshake.server(pair.server, new ClockTimeSource(clock), new RpcPeerOptions("peer", [], [], 50, 1024, 4, 4096));
		for (index in 0...8) {
			negotiating.poll();
			server.poll();
		}
		require(negotiating.failure != null && negotiating.failure.match(MissingCapability("read")), "compatibility gate failed");

		// A Welcome the client must refuse. RpcProtocol.encode is internal to haxeon, so the Welcome comes from a real
		// handshake of a client that offered more, and is replayed (altered for the version checks) to one that offered less.
		var welcome = capturedWelcome(clock, ["read", "secret"]);
		var narrow = new RpcPeerOptions("client/1", ["read"], ["read"], 50, 1024, 4, 4096);
		require(welcomeRefused(clock, narrow, welcome).match(HandshakeFailed("capability_widening")), "forged Welcome widened policy");
		require(welcomeRefused(clock, narrow, versioned(welcome, 1, 0))
			.match(HandshakeFailed("unsupported_protocol")), "incompatible protocol version not refused");
		require(welcomeRefused(clock, narrow, versioned(welcome, 0, 1))
			.match(HandshakeFailed("unsupported_codec")), "codec gate failed");
		retryNow(options);

		Sys.println("PASS: RPC handshake, capability ceiling, reconnect, jitter, attempt cancellation and stale-generation fencing");
	}
}
