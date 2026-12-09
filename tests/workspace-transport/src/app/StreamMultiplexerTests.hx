package app;

import haxe.io.Bytes;
import haxeon.rpc.MemoryTransport;
import noisekit.NoiseSession;
import workspace.service.MachineDirectoryProtocol.MachineStreamFrame;
import workspace.transport.NoiseClientHandshake;
import workspace.transport.NoiseMessageTransport;
import workspace.transport.NoisePrologue;
import workspace.transport.NoiseServerHandshake;
import workspace.transport.StreamMultiplexer;
import workspace.transport.StreamMultiplexer.MuxStream;

/**
	Framing, fragmentation, backpressure CLOSE delivery, and bounded ended-stream eviction tests for
	StreamMultiplexer over NoiseMessageTransport (P0-18, P1-28).
**/
class StreamMultiplexerTests {
	static function require(value:Bool, message:String):Void {
		if (!value)
			throw 'StreamMultiplexer test failed: ${message}';
	}

	static function pattern(length:Int, seed:Int):Bytes {
		var bytes = Bytes.alloc(length);
		for (index in 0...length)
			bytes.set(index, (index * 31 + seed) & 0xff);
		return bytes;
	}

	static function equal(left:Null<Bytes>, right:Bytes):Bool {
		if (left == null || left.length != right.length)
			return false;
		var diff = 0;
		for (index in 0...left.length)
			diff |= left.get(index) ^ right.get(index);
		return diff == 0;
	}

	static function wipe(bytes:Bytes):Void {
		for (index in 0...bytes.length)
			bytes.set(index, 0);
	}

	static function noisePair(maxBytes:Int = 4 * 1024 * 1024, maxMessages:Int = 256):{
		server:NoiseMessageTransport,
		client:NoiseMessageTransport,
		cleanup:Void->Void
	} {
		var machineKeys = NoiseSession.generateKeypair();
		var deviceKeys = NoiseSession.generateKeypair();
		var prologue = NoisePrologue.encode("0123456789abcdef0123456789abcdef", "fedcba9876543210fedcba9876543210");
		var pair = MemoryTransport.pair(maxBytes, maxMessages);
		var now = 0.0;
		var serverSecure:Null<NoiseMessageTransport> = null;
		var clientSecure:Null<NoiseMessageTransport> = null;
		var serverHandshake = new NoiseServerHandshake(pair.server, machineKeys.privateKey, deviceKeys.publicKey,
			prologue, function() return now, function(t) serverSecure = t);
		var clientHandshake = new NoiseClientHandshake(pair.client, deviceKeys.privateKey, machineKeys.publicKey,
			prologue, function() return now, function(t) clientSecure = t);
		for (_ in 0...16) {
			serverHandshake.poll();
			clientHandshake.poll();
			if (serverHandshake.finished && clientHandshake.finished)
				break;
		}
		require(serverSecure != null && clientSecure != null, "Noise XX handshake for StreamMultiplexer test failed");
		return {
			server: cast serverSecure,
			client: cast clientSecure,
			cleanup: function() {
				wipe(machineKeys.privateKey);
				wipe(deviceKeys.privateKey);
			}
		};
	}

	static function roundTrip(senderMux:StreamMultiplexer, sender:MuxStream, receiverMux:StreamMultiplexer,
			receiver:MuxStream, payload:Bytes, label:String):Void {
		var accepted = false;
		var received:Null<Bytes> = null;
		for (_ in 0...512) {
			if (!accepted) {
				require(sender.isOpen() && senderMux.isOpen(), label + ": sender stream closed before accepting message");
				accepted = sender.send(payload);
				require(sender.isOpen() && senderMux.isOpen(), label + ": sender silently closed stream on send()");
			}
			senderMux.poll();
			receiverMux.poll();
			received = receiver.receive();
			if (received != null)
				break;
		}
		require(accepted, label + ": message was never accepted by send()");
		require(received != null, label + ": message was never received");
		require(equal(received, payload), label + ": received payload differed from sent payload");
		require(sender.isOpen() && receiver.isOpen() && senderMux.isOpen() && receiverMux.isOpen(),
			label + ": stream or multiplexer closed after round-trip");
	}

	public static function run():Void {
		require(MachineStreamFrame.MAX_PAYLOAD == NoiseMessageTransport.MAX_PLAINTEXT_BYTES - MachineStreamFrame.HEADER_BYTES,
			"MachineStreamFrame.MAX_PAYLOAD does not match Noise plaintext bound minus header");
		singleFrameBoundaries();
		fragmentedLargeMessagesOverNoise();
		closePriorityUnderFullOutboxBackpressure();
		boundedEndedEviction();
		Sys.println("PASS: StreamMultiplexer single-frame envelopes, >65 KiB fragmentation over Noise, CLOSE priority under backpressure and bounded ended cleanup");
	}

	/** Single-frame envelopes up to the exact 65487 B boundary round-trip bidirectionally over Noise. */
	static function singleFrameBoundaries():Void {
		var channel = noisePair();
		var clientMux = new StreamMultiplexer(channel.client);
		var serverMux = new StreamMultiplexer(channel.server);
		var clientStream = clientMux.open(1);
		var serverStream = serverMux.open(1);
		require(clientStream != null && serverStream != null, "failed to open stream 1");
		for (size in [0, 1, 1024, MachineStreamFrame.MAX_PAYLOAD]) {
			roundTrip(clientMux, clientStream, serverMux, serverStream, pattern(size, 7 + size),
				"client->server single-frame " + size + " B");
			roundTrip(serverMux, serverStream, clientMux, clientStream, pattern(size, 19 + size),
				"server->client single-frame " + size + " B");
		}
		clientMux.close();
		serverMux.close();
		channel.cleanup();
	}

	/** Messages > 65487 B (96 KiB and 200 KiB) fragment and reassemble cleanly over Noise without closing the stream. */
	static function fragmentedLargeMessagesOverNoise():Void {
		var channel = noisePair(4 * 1024 * 1024, 256);
		var clientMux = new StreamMultiplexer(channel.client);
		var serverMux = new StreamMultiplexer(channel.server);
		var clientStream1 = clientMux.open(1);
		var serverStream1 = serverMux.open(1);
		var clientStream2 = clientMux.open(2);
		var serverStream2 = serverMux.open(2);
		require(clientStream1 != null && serverStream1 != null && clientStream2 != null && serverStream2 != null,
			"failed to open streams 1 and 2");

		var large96k = pattern(96 * 1024, 41);
		var large200k = pattern(200 * 1024, 83);
		var control = Bytes.ofString("interleaved-stream-2-payload");
		var machinePayload = pattern(96 * 1024, 113);

		// Send 96 KiB on stream 1 and interleave stream 2 on the same Noise channel.
		require(clientStream1.send(large96k), "96 KiB send on stream 1 was rejected");
		require(clientStream1.isOpen() && clientMux.isOpen(), "96 KiB send silently closed stream 1");
		require(clientStream2.send(control), "interleaved send on stream 2 was rejected");

		var got1:Null<Bytes> = null;
		var got2:Null<Bytes> = null;
		for (_ in 0...512) {
			clientMux.poll();
			serverMux.poll();
			if (got1 == null) got1 = serverStream1.receive();
			if (got2 == null) got2 = serverStream2.receive();
			if (got1 != null && got2 != null) break;
		}
		require(got1 != null && equal(got1, large96k), "96 KiB payload did not reassemble byte-for-byte on stream 1");
		require(got2 != null && equal(got2, control), "interleaved stream 2 message was lost or corrupted");
		require(clientStream1.isOpen() && serverStream1.isOpen() && clientStream2.isOpen() && serverStream2.isOpen(),
			"streams did not stay open after 96 KiB fragmented transfer");

		// 200 KiB server -> client on stream 1.
		roundTrip(serverMux, serverStream1, clientMux, clientStream1, large200k, "server->client 200 KiB");

		// 96 KiB on stream 0 (machineStream) must not tear down the Noise channel.
		roundTrip(clientMux, clientMux.machineStream(), serverMux, serverMux.machineStream(), machinePayload,
			"client->server 96 KiB on stream 0");

		// Follow-up small message confirms stream 1 and stream 0 remain healthy and ordered.
		roundTrip(clientMux, clientStream1, serverMux, serverStream1, Bytes.ofString("after-large-transfer"),
			"follow-up message on stream 1");

		clientMux.close();
		serverMux.close();
		channel.cleanup();
	}

	/** CLOSE frames must still be delivered even when the data outbox is 100% full under backpressure. */
	static function closePriorityUnderFullOutboxBackpressure():Void {
		var pair = MemoryTransport.pair(1024 * 1024, 1);
		var clientMux = new StreamMultiplexer(pair.client);
		var serverMux = new StreamMultiplexer(pair.server);
		var clientStream1 = clientMux.open(1);
		var serverStream1 = serverMux.open(1);
		var clientStream2 = clientMux.open(2);
		var serverStream2 = serverMux.open(2);
		require(clientStream1 != null && serverStream1 != null && clientStream2 != null && serverStream2 != null,
			"failed to open backpressure streams");

		var sent = 0;
		var blocked = false;
		for (index in 0...(StreamMultiplexer.OUTBOX_FRAMES + 8)) {
			if (clientStream1.send(Bytes.ofString("fill-" + index)))
				sent++;
			else {
				blocked = true;
				break;
			}
		}
		require(blocked && sent >= StreamMultiplexer.OUTBOX_FRAMES,
			"outbox did not reach full backpressure before CLOSE test");

		// Close stream 2 while the data outbox is completely full.
		clientStream2.close();
		require(!clientStream2.isOpen(), "local stream 2 did not close");

		var receivedCount = 0;
		for (_ in 0...(StreamMultiplexer.OUTBOX_FRAMES * 4 + 64)) {
			serverMux.poll();
			while (true) {
				var msg = serverStream1.receive();
				if (msg == null) break;
				require(msg.toString() == "fill-" + receivedCount,
					"stream 1 data arrived out of order during backpressure drain");
				receivedCount++;
			}
			clientMux.poll();
			if (!serverStream2.isOpen() && receivedCount == sent)
				break;
		}
		require(!serverStream2.isOpen(),
			"CLOSE frame for stream 2 was dropped under full outbox backpressure");
		require(receivedCount == sent && serverStream1.isOpen(),
			"stream 1 lost queued messages (" + receivedCount + "/" + sent + ") during backpressure drain");

		clientMux.close();
		serverMux.close();
	}

	/**
		Opening and closing more than 4096 streams must evict old ended ids rather than wedging deduplication
		or leaking ended entries unboundedly.
	**/
	static function boundedEndedEviction():Void {
		var pair = MemoryTransport.pair(4 * 1024 * 1024, 512);
		var serverMux = new StreamMultiplexer(pair.server);

		for (id in 1...4201) {
			var stream = serverMux.open(id);
			require(stream != null, "failed to open stream " + id);
			stream.close();
			if (id % 32 == 0) {
				while (pair.client.receive() != null) {}
				serverMux.poll();
			}
		}
		serverMux.poll();
		while (pair.client.receive() != null) {}
		require(serverMux.isOpen() && serverMux.count() == 1,
			"multiplexer should remain open with only stream 0 after 4200 stream lifecycles");

		// Send two DATA frames for an unknown stream id after >4096 closed streams.
		// With bounded eviction, the id is recorded in `ended` so only ONE CLOSE response is sent.
		var unknownId = 99999;
		require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, unknownId, Bytes.ofString("a"))),
			"failed to send first unknown-stream DATA frame");
		serverMux.poll();
		var firstCloseCount = 0;
		while (true) {
			var frame = pair.client.receive();
			if (frame == null) break;
			if (MachineStreamFrame.kind(frame) == MachineStreamFrame.CLOSE && MachineStreamFrame.stream(frame) == unknownId)
				firstCloseCount++;
		}
		require(firstCloseCount == 1, "expected exactly 1 CLOSE frame for first unknown-stream DATA, got " + firstCloseCount);

		require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, unknownId, Bytes.ofString("b"))),
			"failed to send second unknown-stream DATA frame");
		serverMux.poll();
		var secondCloseCount = 0;
		while (true) {
			var frame = pair.client.receive();
			if (frame == null) break;
			if (MachineStreamFrame.kind(frame) == MachineStreamFrame.CLOSE && MachineStreamFrame.stream(frame) == unknownId)
				secondCloseCount++;
		}
		require(secondCloseCount == 0,
			"ended map stopped recording new closed ids after 4096 streams (sent " + secondCloseCount + " duplicate CLOSE frames)");

		// Verify fresh streams still work cleanly after eviction.
		var fresh = serverMux.open(50000);
		require(fresh != null, "failed to open stream 50000 after 4200 lifecycles");
		require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, 50000, Bytes.ofString("alive"))),
			"failed to send DATA to stream 50000");
		serverMux.poll();
		var delivered = fresh.receive();
		require(delivered != null && delivered.toString() == "alive", "stream 50000 did not receive payload after eviction");

		serverMux.close();
		pair.client.close();
	}
}
