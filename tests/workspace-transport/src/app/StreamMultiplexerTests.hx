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
		negativeFragmentationAndLimits();
		closePriorityUnderFullOutboxBackpressure();
		streamZeroFailureAndUnknownCloseIsolation();
		boundedEndedEviction();
		Sys.println("PASS: StreamMultiplexer single-frame envelopes, >65 KiB fragmentation over Noise, negative fragmentation limits, CLOSE priority under backpressure, stream-0 failure and bounded ended cleanup");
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

	/**
		Negative fragmentation & bounds checks:
		- >MAX_PARTIAL_FRAMES (17th DATA_PART) closes ONLY that stream and emits CLOSE while keeping the multiplexer open.
		- send() above MAX_MESSAGE_BYTES returns false and closes the stream.
		- A 0-byte DATA_PART frame is malformed and closes the entire channel.
	**/
	static function negativeFragmentationAndLimits():Void {
		// 1. 16 small DATA_PART frames stay open; 17th DATA_PART closes only that stream and emits CLOSE.
		{
			var pair = MemoryTransport.pair(1024 * 1024, 64);
			var serverMux = new StreamMultiplexer(pair.server);
			var serverStream1 = serverMux.open(1);
			var serverStream2 = serverMux.open(2);
			require(serverStream1 != null && serverStream2 != null, "failed to open streams 1 and 2 for partial limit test");

			var oneByte = Bytes.ofString("x");
			for (index in 0...16) {
				require(pair.client.send(MachineStreamFrame.encode(StreamMultiplexer.DATA_PART, 1, oneByte)),
					"failed to send DATA_PART #" + (index + 1));
			}
			serverMux.poll();
			require(serverStream1.isOpen() && serverStream2.isOpen() && serverMux.isOpen(),
				"16 DATA_PART frames should keep stream 1 and multiplexer open");
			require(pair.client.receive() == null, "16 DATA_PART frames must not emit a CLOSE frame");

			require(pair.client.send(MachineStreamFrame.encode(StreamMultiplexer.DATA_PART, 1, oneByte)),
				"failed to send 17th DATA_PART frame");
			serverMux.poll();
			require(!serverStream1.isOpen(), "17th DATA_PART frame must close stream 1");
			require(serverMux.isOpen() && serverStream2.isOpen(),
				"17th DATA_PART frame on stream 1 must keep the multiplexer and stream 2 open");
			var closeFrame = pair.client.receive();
			require(closeFrame != null
				&& MachineStreamFrame.kind(closeFrame) == MachineStreamFrame.CLOSE
				&& MachineStreamFrame.stream(closeFrame) == 1,
				"17th DATA_PART frame must emit a CLOSE frame for stream 1");

			// Stream 2 remains healthy after stream 1 was closed.
			require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, 2, Bytes.ofString("ok"))),
				"failed to send DATA on stream 2");
			serverMux.poll();
			var got2 = serverStream2.receive();
			require(got2 != null && got2.toString() == "ok", "stream 2 stopped receiving after stream 1 partial overflow");

			serverMux.close();
			pair.client.close();
		}

		// 2. stream.send(MAX_MESSAGE_BYTES + 1) returns false and closes the stream (without closing mux).
		{
			var pair = MemoryTransport.pair(1024 * 1024, 64);
			var clientMux = new StreamMultiplexer(pair.client);
			var stream = clientMux.open(1);
			require(stream != null, "failed to open stream 1 for oversized send test");
			var accepted = stream.send(Bytes.alloc(StreamMultiplexer.MAX_MESSAGE_BYTES + 1));
			require(!accepted, "send() above MAX_MESSAGE_BYTES must return false");
			require(!stream.isOpen(), "send() above MAX_MESSAGE_BYTES must close the stream");
			require(clientMux.isOpen(), "oversized send() on non-zero stream must keep the multiplexer open");
			clientMux.poll();
			var closeFrame = pair.server.receive();
			require(closeFrame != null
				&& MachineStreamFrame.kind(closeFrame) == MachineStreamFrame.CLOSE
				&& MachineStreamFrame.stream(closeFrame) == 1,
				"oversized send() must emit CLOSE for the closed stream");
			clientMux.close();
			pair.server.close();
		}

		// 3. A 0-byte DATA_PART frame is invalid framing and closes the whole channel.
		{
			var pair = MemoryTransport.pair(1024 * 1024, 64);
			var serverMux = new StreamMultiplexer(pair.server);
			var serverStream = serverMux.open(1);
			require(serverStream != null, "failed to open stream 1 for zero-byte DATA_PART test");
			require(pair.client.send(MachineStreamFrame.encode(StreamMultiplexer.DATA_PART, 1, Bytes.alloc(0))),
				"failed to send 0-byte DATA_PART frame");
			serverMux.poll();
			require(!serverMux.isOpen() && !serverStream.isOpen() && !serverMux.machineStream().isOpen(),
				"0-byte DATA_PART frame must close the entire channel");
			serverMux.close();
			pair.client.close();
		}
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
		Stream-0 (MACHINE_STREAM) failures must close the entire StreamMultiplexer, and flooding unknown-stream
		DATA frames under full outbox backpressure must not starve real CLOSE_OUTBOX_RESERVE frames.
	**/
	static function streamZeroFailureAndUnknownCloseIsolation():Void {
		// 1. Stream-0 (MACHINE_STREAM) partial-frame overflow closes the entire multiplexer.
		{
			var pair = MemoryTransport.pair(1024 * 1024, 64);
			var serverMux = new StreamMultiplexer(pair.server);
			var otherStream = serverMux.open(1);
			require(otherStream != null, "failed to open stream 1 for stream-0 failure test");

			var oneByte = Bytes.ofString("z");
			for (index in 0...17) {
				require(pair.client.send(MachineStreamFrame.encode(StreamMultiplexer.DATA_PART, MachineStreamFrame.MACHINE_STREAM, oneByte)),
					"failed to send DATA_PART #" + (index + 1) + " on stream 0");
			}
			serverMux.poll();
			require(!serverMux.isOpen() && !serverMux.machineStream().isOpen() && !otherStream.isOpen(),
				"stream-0 (MACHINE_STREAM) failure must close the entire StreamMultiplexer");
			serverMux.close();
			pair.client.close();
		}

		// 2. Oversized send on stream 0 also closes the entire multiplexer.
		{
			var pair = MemoryTransport.pair(1024 * 1024, 64);
			var clientMux = new StreamMultiplexer(pair.client);
			var otherStream = clientMux.open(1);
			require(otherStream != null, "failed to open stream 1 for stream-0 oversized send test");
			require(!clientMux.machineStream().send(Bytes.alloc(StreamMultiplexer.MAX_MESSAGE_BYTES + 1)),
				"oversized send on stream 0 must return false");
			require(!clientMux.isOpen() && !clientMux.machineStream().isOpen() && !otherStream.isOpen(),
				"oversized send on stream 0 must close the entire StreamMultiplexer");
			clientMux.close();
			pair.server.close();
		}

		// 3. Unknown-stream CLOSE responses must not starve real CLOSE_OUTBOX_RESERVE under full backpressure.
		{
			var pair = MemoryTransport.pair(1024 * 1024, 1);
			var serverMux = new StreamMultiplexer(pair.server);
			var serverStream1 = serverMux.open(1);
			var serverStream2 = serverMux.open(2);
			require(serverStream1 != null && serverStream2 != null,
				"failed to open streams 1 and 2 for unknown-stream CLOSE isolation test");

			// Fill serverMux's data outbox completely while pair.client is not draining.
			var sent = 0;
			var blocked = false;
			for (index in 0...(StreamMultiplexer.OUTBOX_FRAMES + 8)) {
				if (serverStream1.send(Bytes.ofString("fill-" + index)))
					sent++;
				else {
					blocked = true;
					break;
				}
			}
			require(blocked && sent >= StreamMultiplexer.OUTBOX_FRAMES,
				"server outbox did not reach full backpressure before unknown-stream flood");

			// Flood > CLOSE_OUTBOX_RESERVE (80 > 64) unknown-stream DATA frames without draining pair.client.
			for (unknownId in 1000...1080) {
				require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, unknownId, Bytes.ofString("u"))),
					"failed to send unknown-stream DATA for stream " + unknownId);
				serverMux.poll();
			}

			// Now close real stream 2; its CLOSE frame must still fit in CLOSE_OUTBOX_RESERVE.
			serverStream2.close();
			require(!serverStream2.isOpen(), "local stream 2 did not close");

			var sawStream2Close = false;
			var receivedCount = 0;
			for (_ in 0...(StreamMultiplexer.OUTBOX_FRAMES * 4 + 128)) {
				serverMux.poll();
				while (true) {
					var frame = pair.client.receive();
					if (frame == null) break;
					var kind = MachineStreamFrame.kind(frame);
					var sid = MachineStreamFrame.stream(frame);
					if (kind == MachineStreamFrame.DATA && sid == 1) {
						require(MachineStreamFrame.payload(frame).toString() == "fill-" + receivedCount,
							"stream 1 data arrived out of order during unknown-stream flood drain");
						receivedCount++;
					} else if (kind == MachineStreamFrame.CLOSE && sid == 2) {
						sawStream2Close = true;
					}
				}
				if (sawStream2Close && receivedCount == sent)
					break;
			}
			require(sawStream2Close,
				"unknown-stream CLOSE responses starved real CLOSE_OUTBOX_RESERVE for stream 2");
			require(receivedCount == sent && serverStream1.isOpen(),
				"stream 1 lost queued messages (" + receivedCount + "/" + sent + ") during unknown-stream flood drain");

			serverMux.close();
			pair.client.close();
		}
	}

	/**
		Opening and closing more than 1024 streams (MAX_ENDED = 1024) must evict old ended ids rather than
		wedging deduplication or leaking ended entries unboundedly.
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

		// Recently closed stream (4200) must still be recorded in `ended`: cannot reopen and DATA elicits 0 CLOSE frames.
		require(serverMux.open(4200) == null,
			"recently closed stream 4200 must still be in ended and must not reopen");
		require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, 4200, Bytes.ofString("late"))),
			"failed to send DATA for recently closed stream 4200");
		serverMux.poll();
		var recentCloseCount = 0;
		while (true) {
			var frame = pair.client.receive();
			if (frame == null) break;
			if (MachineStreamFrame.kind(frame) == MachineStreamFrame.CLOSE && MachineStreamFrame.stream(frame) == 4200)
				recentCloseCount++;
		}
		require(recentCloseCount == 0,
			"recently closed stream 4200 should still be in ended (expected 0 CLOSE frames, got " + recentCloseCount + ")");

		// Evicted old stream (1, outside the 1024-entry MAX_ENDED window) must no longer be in `ended`:
		// DATA elicits a fresh CLOSE, and another evicted id (2) can be reopened.
		require(pair.client.send(MachineStreamFrame.encode(MachineStreamFrame.DATA, 1, Bytes.ofString("evicted"))),
			"failed to send DATA for evicted stream 1");
		serverMux.poll();
		var evictedCloseCount = 0;
		while (true) {
			var frame = pair.client.receive();
			if (frame == null) break;
			if (MachineStreamFrame.kind(frame) == MachineStreamFrame.CLOSE && MachineStreamFrame.stream(frame) == 1)
				evictedCloseCount++;
		}
		require(evictedCloseCount == 1,
			"evicted stream 1 should no longer be in ended (expected 1 fresh CLOSE frame, got " + evictedCloseCount + ")");
		var reopenedEvicted = serverMux.open(2);
		require(reopenedEvicted != null,
			"evicted stream 2 should no longer be in ended and must be reopenable");
		reopenedEvicted.close();
		serverMux.poll();
		while (pair.client.receive() != null) {}

		// Send two DATA frames for an unknown stream id after >1024 closed streams.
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
			"ended map stopped recording new closed ids after 1024 streams (sent " + secondCloseCount + " duplicate CLOSE frames)");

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
