package workspace.transport;

import haxeon.platform.event.EventPump;

/** Gets a one-use machine ticket, then opens the single outbound relay socket. */
class RelayMachineConnector {
	final hub:NativeRpcHub;
	final tickets:RelayTicketClient;
	final attempts:Array<RelayMachineConnectAttempt> = [];
	var disposed:Bool = false;
	/** Proves the machine's key when its relay id turns out registered by someone else (null: no proof possible). */
	public var prover:Null<RelayRegistrationProver> = null;

	public function new(events:EventPump, hub:NativeRpcHub, allowLoopbackHttp:Bool = false) {
		if (hub == null)
			throw "Relay machine connector requires the native transport hub";
		this.hub = hub;
		tickets = new RelayTicketClient(events, allowLoopbackHttp);
	}

	/** How long the relay asked us to wait after refusing a registration challenge (0: it did not). */
	public var retryAfterMilliseconds(get, never):Int;

	function get_retryAfterMilliseconds():Int
		return tickets.retryAfterMilliseconds;

	public function connect(endpoint:RelayMachineEndpoint, machineToken:String,
		complete:RelaySocketLink->Null<String>->Void):RelayMachineConnectAttempt {
		if (complete == null)
			throw "Relay connection callback cannot be null";
		var attempt = new RelayMachineConnectAttempt(function(item) attempts.remove(item));
		if (disposed) {
			attempt.finish();
			complete(null, "relay_connector_closed");
			return attempt;
		}
		if (attempts.length >= 8) {
			attempt.finish();
			complete(null, "relay_connection_limit");
			return attempt;
		}
		attempts.push(attempt);
		var proving = prover;
		var registered:Null<String>->Void = null;
		var requestTicket:Bool->Void = null;
		requestTicket = function(allowRegister:Bool) {
			var ticketAttempt = tickets.request(endpoint, machineToken, function(ticket, ticketError) {
				if (!attempt.isActive())
					return;
				if (ticket == null) {
					if (allowRegister && ticketError == "relay_unauthorized") {
						attempt.useTicket(tickets.register(endpoint, machineToken, registered));
						return;
					}
					if (attempt.finish())
						complete(null, ticketError == null ? "ticket_request_failed" : ticketError);
					return;
				}
				// Keep the connect attempt cancellable until NativeKit reports WebSocket ready.
				var options = NativeRpcHub.websocketUrl(endpoint.websocketUrl(ticket));
				var socketAttempt = hub.connectBytes(options, function(stream, connectError) {
					if (stream == null) {
						if (attempt.finish())
							complete(null, connectError == null ? "relay_connect_failed" : connectError);
						return;
					}
					if (!attempt.finish()) {
						stream.close();
						return;
					}
					try
						complete(new RelaySocketLink(stream), null)
					catch (failure:Dynamic) {
						stream.close();
						throw failure;
					}
				});
				attempt.useSocket(socketAttempt);
			});
			attempt.useTicket(ticketAttempt);
		};
		registered = function(error) {
			if (!attempt.isActive())
				return;
			// Someone else registered this machine's relay id first: a machine whose id is derived from its key proves the key
			// and takes the id back. A relay that cannot check proofs keeps the conflict.
			if (error == "machine_identity_conflict" && proving != null) {
				var proof = proving;
				proving = null;
				attempt.useTicket(tickets.registerProven(endpoint, machineToken, proof, function(provenError) {
					registered(provenError == "relay_registration_unproven" ? "machine_identity_conflict" : provenError);
				}));
				return;
			}
			if (error != null) {
				if (attempt.finish())
					complete(null, error);
				return;
			}
			requestTicket(false);
		};
		requestTicket(true);
		return attempt;
	}

	public function createPairing(endpoint:RelayMachineEndpoint, machineToken:String, channelId:String,
		secret:String, ttlSeconds:Int, complete:Null<String>->Void):RelayTicketAttempt
		return tickets.createPairing(endpoint, machineToken, channelId, secret, ttlSeconds, complete);

	public function registerDevice(endpoint:RelayMachineEndpoint, machineToken:String, deviceId:String,
		deviceToken:String, complete:Null<String>->Void):RelayTicketAttempt
		return tickets.registerDevice(endpoint, machineToken, deviceId, deviceToken, complete);

	public function revokeDevice(endpoint:RelayMachineEndpoint, machineToken:String, deviceId:String,
		complete:Null<String>->Void):RelayTicketAttempt
		return tickets.revokeDevice(endpoint, machineToken, deviceId, complete);

	public function dispose():Void {
		if (disposed)
			return;
		disposed = true;
		for (attempt in attempts.copy())
			attempt.cancel();
		tickets.dispose();
	}
}
