import { env } from "cloudflare:workers";
import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import worker from "../src/index";

const ORIGIN = "https://client.test";
const sockets: WebSocket[] = [];
let machineSequence = 0;

afterEach(() => {
  for (const socket of sockets.splice(0)) {
    try {
      socket.close(1000, "test cleanup");
    } catch {
      // Ignore sockets already closed by the test.
    }
  }
});

describe("machine enrollment and browser origin checks", () => {
  it("enrolls one machine credential and rejects a different claimant", async () => {
    const id = nextMachineId();
    const ownerToken = secret(1);
    const otherToken = secret(2);

    const first = await call(id, "register", {
      method: "POST",
      headers: bearer(ownerToken),
    });
    expect(first.status).toBe(201);

    const repeat = await call(id, "register", {
      method: "POST",
      headers: bearer(ownerToken),
    });
    expect(repeat.status).toBe(204);

    const claimant = await call(id, "register", {
      method: "POST",
      headers: bearer(otherToken),
    });
    expect(claimant.status).toBe(409);
  });

  it("requires a one-use HTTPS ticket for the machine WebSocket", async () => {
    const id = nextMachineId();
    const machineToken = secret(35);
    await registerMachine(id, machineToken);

    const direct = await call(id, "connect", {
      headers: websocketHeaders(machineToken),
    });
    expect(direct.status).toBe(401);

    const ticket = await issueMachineTicket(id, machineToken);
    const connected = await connectSocket(id, ticket);
    expect(connected.status).toBe(101);
    socketOf(connected);
    expect((await connectSocket(id, ticket)).status).toBe(401);
  });

  it("requires an allowed browser origin for ticket exchange and preflight", async () => {
    const id = nextMachineId();
    const noOrigin = await call(id, "tickets", {
      method: "POST",
      headers: bearer(secret(3)),
      body: JSON.stringify({}),
    });
    expect(noOrigin.status).toBe(401);

    await registerMachine(id, secret(3));
    const nativeTicket = await call(id, "tickets", {
      method: "POST",
      headers: bearer(secret(3)),
    });
    expect(nativeTicket.status).toBe(201);

    const wrongOrigin = await call(id, "tickets", {
      method: "POST",
      headers: { ...bearer(secret(3)), Origin: "https://other.test" },
      body: JSON.stringify({}),
    });
    expect(wrongOrigin.status).toBe(403);

    const preflight = await call(id, "tickets", {
      method: "OPTIONS",
      headers: {
        Origin: ORIGIN,
        "Access-Control-Request-Method": "POST",
        "Access-Control-Request-Headers": "authorization, content-type",
      },
    });
    expect(preflight.status).toBe(204);
    expect(preflight.headers.get("Access-Control-Allow-Origin")).toBe(ORIGIN);
  });

  it("keeps browser credentials and invitations out of response caching", async () => {
    const id = nextMachineId();
    const machineToken = secret(4);
    await registerMachine(id, machineToken);
    const response = await call(id, "pairings", {
      method: "POST",
      headers: jsonHeaders(machineToken),
      body: JSON.stringify({ channelId: idFromNumber(900), secret: secret(5), ttlSeconds: 60 }),
    });
    expect(response.status).toBe(201);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
  });

  it("bounds the number of unconsumed pairing invitations", async () => {
    const id = nextMachineId();
    const machineToken = secret(20);
    await registerMachine(id, machineToken);

    for (let index = 0; index < 8; index += 1) {
      await createPairing(id, machineToken, idFromNumber(1000 + index), secret(21 + index), 60);
    }
    const overflow = await call(id, "pairings", {
      method: "POST",
      headers: jsonHeaders(machineToken),
      body: JSON.stringify({ channelId: idFromNumber(1100), secret: secret(31), ttlSeconds: 60 }),
    });
    expect(overflow.status).toBe(429);
  });
});

describe("single-use pairing and device tickets", () => {
  it("does not consume a valid pairing invitation while the machine is offline", async () => {
    const id = nextMachineId();
    const machineToken = secret(6);
    const channelId = idFromNumber(901);
    const inviteSecret = secret(7);
    await registerMachine(id, machineToken);
    await createPairing(id, machineToken, channelId, inviteSecret, 60);

    const offline = await connectPairing(id, channelId, inviteSecret);
    expect(offline.status).toBe(503);

    await openMachine(id, machineToken);
    const connected = await connectPairing(id, channelId, inviteSecret);
    expect(connected.status).toBe(101);
    socketOf(connected);

    const replay = await connectPairing(id, channelId, inviteSecret);
    expect(replay.status).toBe(401);
  });

  it("expires pairing invitations and rejects invalid lifetimes", async () => {
    const id = nextMachineId();
    const machineToken = secret(8);
    const channelId = idFromNumber(902);
    const inviteSecret = secret(9);
    await registerMachine(id, machineToken);
    await openMachine(id, machineToken);

    const invalidLifetime = await call(id, "pairings", {
      method: "POST",
      headers: jsonHeaders(machineToken),
      body: JSON.stringify({ channelId, secret: inviteSecret, ttlSeconds: 301 }),
    });
    expect(invalidLifetime.status).toBe(400);

    await createPairing(id, machineToken, channelId, inviteSecret, 1);
    await new Promise((resolve) => setTimeout(resolve, 1100));
    const expired = await connectPairing(id, channelId, inviteSecret);
    expect(expired.status).toBe(401);
  });

  it("exchanges a paired device credential for a one-use socket ticket", async () => {
    const id = nextMachineId();
    const machineToken = secret(10);
    const deviceId = idFromNumber(903);
    const deviceToken = secret(11);
    await registerMachine(id, machineToken);
    await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    const ticketResponse = await call(id, "tickets", {
      method: "POST",
      headers: { ...bearer(deviceToken), Origin: ORIGIN },
    });
    expect(ticketResponse.status).toBe(201);
    expect(ticketResponse.headers.get("Access-Control-Allow-Origin")).toBe(ORIGIN);
    expect(ticketResponse.headers.get("Cache-Control")).toBe("no-store");
    const ticket = await ticketResponse.json() as { ticket: string; expiresInSeconds: number };
    expect(ticket.ticket).toMatch(/^[0-9a-f]{64}$/);
    expect(ticket.expiresInSeconds).toBe(60);

    const connected = await connectDevice(id, ticket.ticket);
    expect(connected.status).toBe(101);
    const replay = await connectDevice(id, ticket.ticket);
    expect(replay.status).toBe(401);
  });

  it("bounds unconsumed socket tickets per device", async () => {
    const id = nextMachineId();
    const machineToken = secret(32);
    const deviceId = idFromNumber(909);
    const deviceToken = secret(33);
    await registerMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    for (let index = 0; index < 8; index += 1) {
      const response = await call(id, "tickets", {
        method: "POST",
        headers: { ...bearer(deviceToken), Origin: ORIGIN },
      });
      expect(response.status).toBe(201);
    }
    const overflow = await call(id, "tickets", {
      method: "POST",
      headers: { ...bearer(deviceToken), Origin: ORIGIN },
    });
    expect(overflow.status).toBe(429);
  });

  it("revokes a device and closes its active socket", async () => {
    const id = nextMachineId();
    const machineToken = secret(12);
    const deviceId = idFromNumber(904);
    const deviceToken = secret(13);
    await registerMachine(id, machineToken);
    await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const ticket = await issueTicket(id, deviceToken);
    const socketResponse = await connectDevice(id, ticket);
    const close = waitForClose(socketOf(socketResponse));

    const revoked = await call(id, `devices/${deviceId}`, {
      method: "DELETE",
      headers: bearer(machineToken),
    });
    expect(revoked.status).toBe(204);
    expect(await close).toBe(1008);

    const newTicket = await call(id, "tickets", {
      method: "POST",
      headers: { ...bearer(deviceToken), Origin: ORIGIN },
    });
    expect(newTicket.status).toBe(401);
  });
});

describe("bounded channel forwarding", () => {
  it("routes both ways after hibernation eviction with live sockets", async () => {
    const id = nextMachineId();
    const machineToken = secret(38);
    const deviceId = idFromNumber(1211);
    const deviceToken = secret(39);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    const initialReset = waitForMessage(machine);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    expect([...new Uint8Array(await initialReset)]).toEqual([...resetFrame(deviceId)]);

    const stub = env.MACHINE_RELAY.get(env.MACHINE_RELAY.idFromName(id));
    await evictDurableObject(stub);
    expect(machine.readyState).toBe(WebSocket.OPEN);
    expect(device.readyState).toBe(WebSocket.OPEN);

    const toMachine = waitForMessage(machine);
    device.send(frame(deviceId, [0xa1, 0xa2]).buffer);
    expect([...new Uint8Array(await toMachine)]).toEqual([...frame(deviceId, [0xa1, 0xa2])]);

    const toDevice = waitForMessage(device);
    machine.send(frame(deviceId, [0xb1, 0xb2]).buffer);
    expect([...new Uint8Array(await toDevice)]).toEqual([...frame(deviceId, [0xb1, 0xb2])]);
  });

  it("resets the machine-side device route before accepting a reconnect", async () => {
    const id = nextMachineId();
    const machineToken = secret(36);
    const deviceId = idFromNumber(1210);
    const deviceToken = secret(37);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    const initialReset = waitForMessage(machine);
    const firstDevice = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    expect([...new Uint8Array(await initialReset)]).toEqual([...resetFrame(deviceId)]);

    const reset = waitForMessage(machine);
    const replaced = waitForClose(firstDevice);
    const secondDevice = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    expect(await replaced).toBe(1012);
    expect([...new Uint8Array(await reset)]).toEqual([...resetFrame(deviceId)]);
    secondDevice.close();
  });

  it("resets the machine-side route when a device socket closes", async () => {
    const id = nextMachineId();
    const machineToken = secret(38);
    const deviceId = idFromNumber(1211);
    const deviceToken = secret(39);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    const initialReset = waitForMessage(machine);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    expect([...new Uint8Array(await initialReset)]).toEqual([...resetFrame(deviceId)]);

    const closed = waitForMessage(machine);
    device.close(1000, "done");
    expect([...new Uint8Array(await closed)]).toEqual([...resetFrame(deviceId)]);
    machine.close();
  });

  it("resets the machine-side route when a pairing socket closes", async () => {
    const id = nextMachineId();
    const machineToken = secret(60);
    const channelId = idFromNumber(1311);
    const inviteSecret = secret(61);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await createPairing(id, machineToken, channelId, inviteSecret, 60);
    const pairing = socketOf(await connectPairing(id, channelId, inviteSecret));

    const closed = waitForMessage(machine);
    pairing.close(1000, "done");
    expect([...new Uint8Array(await closed)]).toEqual([...resetFrame(channelId)]);
    await expectNoMessage(machine);
    machine.close();
  });

  it("accepts a native pairing socket without an Origin, and refuses a page from an unlisted origin", async () => {
    const id = nextMachineId();
    const machineToken = secret(62);
    const channelId = idFromNumber(1312);
    const inviteSecret = secret(63);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await createPairing(id, machineToken, channelId, inviteSecret, 60);
    const url = `${machinePath(id, `pair/${channelId}`)}?secret=${inviteSecret}`;
    const page = await worker.fetch(new Request(url, { headers: websocketHeaders(undefined, "https://evil.test") }), env);
    expect(page.status).toBe(403);
    const native = await worker.fetch(new Request(url, { headers: websocketHeaders(undefined) }), env);
    expect(native.status).toBe(101);
    socketOf(native).close(1000, "done");
    machine.close();
  });

  it("closes a device socket the machine disconnects, without a reset back", async () => {
    const id = nextMachineId();
    const machineToken = secret(62);
    const deviceId = idFromNumber(1312);
    const deviceToken = secret(63);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const initialReset = waitForMessage(machine);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initialReset;

    const closed = waitForCloseEvent(device);
    machine.send(closeFrame(deviceId).buffer);
    expect(await closed).toEqual({ code: 4001, reason: "disconnected_by_host" });
    await expectNoMessage(machine);

    // The device may connect again; the machine decides whether to accept it.
    const reconnectReset = waitForMessage(machine);
    socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    expect([...new Uint8Array(await reconnectReset)]).toEqual([...resetFrame(deviceId)]);
    machine.close();
  });

  it("closes a pairing socket the machine disconnects", async () => {
    const id = nextMachineId();
    const machineToken = secret(64);
    const channelId = idFromNumber(1313);
    const inviteSecret = secret(65);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await createPairing(id, machineToken, channelId, inviteSecret, 60);
    const pairing = socketOf(await connectPairing(id, channelId, inviteSecret));

    const closed = waitForCloseEvent(pairing);
    machine.send(closeFrame(channelId).buffer);
    expect(await closed).toEqual({ code: 4001, reason: "disconnected_by_host" });
    await expectNoMessage(machine);
    machine.close();
  });

  it("accepts the close envelope only from the machine, and only without payload", async () => {
    const id = nextMachineId();
    const machineToken = secret(66);
    const deviceId = idFromNumber(1314);
    const deviceToken = secret(67);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));

    const deviceClosed = waitForClose(device);
    device.send(closeFrame(deviceId).buffer);
    expect(await deviceClosed).toBe(1002);

    const machineClosed = waitForClose(machine);
    const oversized = new Uint8Array(18);
    oversized.set(closeFrame(deviceId));
    machine.send(oversized.buffer);
    expect(await machineClosed).toBe(1002);
  });

  it("caps the number of connected browser channels", async () => {
    const id = nextMachineId();
    const machineToken = secret(34);
    await registerMachine(id, machineToken);
    await openMachine(id, machineToken);

    for (let index = 0; index < 9; index += 1) {
      const channelId = idFromNumber(1200 + index);
      const inviteSecret = secret(40 + index);
      await createPairing(id, machineToken, channelId, inviteSecret, 60);
      const response = await connectPairing(id, channelId, inviteSecret);
      if (index < 8) {
        expect(response.status).toBe(101);
        socketOf(response);
      } else {
        expect(response.status).toBe(429);
      }
    }
  });

  it("routes opaque binary frames in both directions within their channel", async () => {
    const id = nextMachineId();
    const machineToken = secret(14);
    const deviceId = idFromNumber(905);
    const deviceToken = secret(15);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const ticket = await issueTicket(id, deviceToken);
    const device = socketOf(await connectDevice(id, ticket));

    const machineMessage = waitForMessage(machine);
    device.send(frame(deviceId, [0xde, 0xad, 0xbe, 0xef]).buffer);
    expect([...new Uint8Array(await machineMessage)]).toEqual([...frame(deviceId, [0xde, 0xad, 0xbe, 0xef])]);

    const deviceMessage = waitForMessage(device);
    machine.send(frame(deviceId, [0x91, 0x92, 0x93]).buffer);
    expect([...new Uint8Array(await deviceMessage)]).toEqual([...frame(deviceId, [0x91, 0x92, 0x93])]);
  });

  it("closes a device that tries to send into another device channel", async () => {
    const id = nextMachineId();
    const machineToken = secret(16);
    const deviceId = idFromNumber(906);
    const otherChannel = idFromNumber(907);
    const deviceToken = secret(17);
    await registerMachine(id, machineToken);
    await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    const close = waitForClose(device);

    device.send(frame(otherChannel, [0x01]).buffer);
    expect(await close).toBe(1008);
  });

  it("closes oversized frames before forwarding", async () => {
    const id = nextMachineId();
    const machineToken = secret(18);
    const deviceId = idFromNumber(908);
    const deviceToken = secret(19);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    const close = waitForClose(device);
    const oversized = new Uint8Array(64 * 1024 + 1);
    oversized.set(frame(deviceId, []));

    device.send(oversized.buffer);
    expect(await close).toBe(1009);
  });

  it("answers hibernation-safe text ping with pong on machine and device sockets", async () => {
    const id = nextMachineId();
    const machineToken = secret(70);
    const deviceId = idFromNumber(1401);
    const deviceToken = secret(71);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    const initialReset = waitForMessage(machine);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initialReset;

    const machinePong = waitForTextMessage(machine);
    machine.send("ping");
    expect(await machinePong).toBe("pong");

    const devicePong = waitForTextMessage(device);
    device.send("ping");
    expect(await devicePong).toBe("pong");

    // Non-ping text frames are still rejected with 1003.
    const textClosed = waitForClose(device);
    device.send("hello");
    expect(await textClosed).toBe(1003);
    machine.close();
  });

  it("closes attached device and pairing sockets immediately when the machine disconnects", async () => {
    const id = nextMachineId();
    const machineToken = secret(72);
    const deviceId = idFromNumber(1402);
    const deviceToken = secret(73);
    const pairingChannel = idFromNumber(1403);
    const inviteSecret = secret(74);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);
    await createPairing(id, machineToken, pairingChannel, inviteSecret, 60);

    const initialReset = waitForMessage(machine);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initialReset;
    const pairing = socketOf(await connectPairing(id, pairingChannel, inviteSecret));

    const deviceClosed = waitForCloseEvent(device);
    const pairingClosed = waitForCloseEvent(pairing);
    machine.close(1000, "machine going away");
    expect(await deviceClosed).toEqual({ code: 1012, reason: "machine_disconnected" });
    expect(await pairingClosed).toEqual({ code: 1012, reason: "machine_disconnected" });
  });

  it("closes attached device sockets immediately when a new machine socket replaces the old one", async () => {
    const id = nextMachineId();
    const machineToken = secret(75);
    const deviceId = idFromNumber(1404);
    const deviceToken = secret(76);
    await registerMachine(id, machineToken);
    const firstMachine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    const initialReset = waitForMessage(firstMachine);
    const firstDevice = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initialReset;

    const oldMachineClosed = waitForClose(firstMachine);
    const oldDeviceClosed = waitForCloseEvent(firstDevice);
    const secondMachine = await openMachine(id, machineToken);
    expect(await oldMachineClosed).toBe(1012);
    expect(await oldDeviceClosed).toEqual({ code: 1012, reason: "machine_disconnected" });

    // A device that connects to the new machine stays open and exchanges frames cleanly.
    const nextReset = waitForMessage(secondMachine);
    const secondDevice = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    expect([...new Uint8Array(await nextReset)]).toEqual([...resetFrame(deviceId)]);
    const delivered = waitForMessage(secondDevice);
    secondMachine.send(frame(deviceId, [0x42]).buffer);
    expect([...new Uint8Array(await delivered)]).toEqual([...frame(deviceId, [0x42])]);
    secondMachine.close();
  });

  it("routes frames cleanly via WebSocket tags across multiple devices", async () => {
    const id = nextMachineId();
    const machineToken = secret(77);
    const deviceA = idFromNumber(1405);
    const deviceB = idFromNumber(1406);
    const tokenA = secret(78);
    const tokenB = secret(79);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceA, tokenA);
    await registerDevice(id, machineToken, deviceB, tokenB);

    const resetA = waitForMessage(machine);
    const socketA = socketOf(await connectDevice(id, await issueTicket(id, tokenA)));
    await resetA;
    const resetB = waitForMessage(machine);
    const socketB = socketOf(await connectDevice(id, await issueTicket(id, tokenB)));
    await resetB;

    const toB = waitForMessage(socketB);
    machine.send(frame(deviceB, [0xbb]).buffer);
    expect([...new Uint8Array(await toB)]).toEqual([...frame(deviceB, [0xbb])]);

    const toA = waitForMessage(socketA);
    machine.send(frame(deviceA, [0xaa]).buffer);
    expect([...new Uint8Array(await toA)]).toEqual([...frame(deviceA, [0xaa])]);
    machine.close();
  });

  it("avoids repeated deserializeAttachment and getWebSockets calls during steady-state forwarding and warms lazily after hibernation", async () => {
    const id = nextMachineId();
    const machineToken = secret(80);
    const deviceA = idFromNumber(1407);
    const deviceB = idFromNumber(1408);
    const tokenA = secret(81);
    const tokenB = secret(82);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceA, tokenA);
    await registerDevice(id, machineToken, deviceB, tokenB);

    const resetA = waitForMessage(machine);
    const socketA = socketOf(await connectDevice(id, await issueTicket(id, tokenA)));
    await resetA;
    const resetB = waitForMessage(machine);
    const socketB = socketOf(await connectDevice(id, await issueTicket(id, tokenB)));
    await resetB;

    const stub = env.MACHINE_RELAY.get(env.MACHINE_RELAY.idFromName(id));
    let getWebSocketsSpy: ReturnType<typeof vi.spyOn> | undefined;
    await runInDurableObject(stub, (_instance, state) => {
      getWebSocketsSpy = vi.spyOn(state, "getWebSockets");
    });
    const deserializeSpy = vi.spyOn(WebSocket.prototype, "deserializeAttachment");
    try {
      // Warm DO: forwarding multiple frames in both directions across both devices needs zero
      // deserializeAttachment() or getWebSockets() calls.
      for (let seq = 0; seq < 5; seq += 1) {
        const aToM = waitForMessage(machine);
        socketA.send(frame(deviceA, [0x10 + seq]).buffer);
        expect([...new Uint8Array(await aToM)]).toEqual([...frame(deviceA, [0x10 + seq])]);

        const mToA = waitForMessage(socketA);
        machine.send(frame(deviceA, [0x20 + seq]).buffer);
        expect([...new Uint8Array(await mToA)]).toEqual([...frame(deviceA, [0x20 + seq])]);

        const bToM = waitForMessage(machine);
        socketB.send(frame(deviceB, [0x30 + seq]).buffer);
        expect([...new Uint8Array(await bToM)]).toEqual([...frame(deviceB, [0x30 + seq])]);

        const mToB = waitForMessage(socketB);
        machine.send(frame(deviceB, [0x40 + seq]).buffer);
        expect([...new Uint8Array(await mToB)]).toEqual([...frame(deviceB, [0x40 + seq])]);
      }
      expect(deserializeSpy).toHaveBeenCalledTimes(0);
      expect(getWebSocketsSpy).toHaveBeenCalledTimes(0);

      // Hibernation eviction clears in-memory caches; waking deserializes each surviving socket at most once
      // and only queries getWebSockets(tag) on initial cold misses.
      getWebSocketsSpy?.mockRestore();
      await evictDurableObject(stub);
      await runInDurableObject(stub, (_instance, state) => {
        getWebSocketsSpy = vi.spyOn(state, "getWebSockets");
      });
      deserializeSpy.mockClear();

      for (let seq = 0; seq < 5; seq += 1) {
        const aToM = waitForMessage(machine);
        socketA.send(frame(deviceA, [0x50 + seq]).buffer);
        expect([...new Uint8Array(await aToM)]).toEqual([...frame(deviceA, [0x50 + seq])]);

        const mToA = waitForMessage(socketA);
        machine.send(frame(deviceA, [0x60 + seq]).buffer);
        expect([...new Uint8Array(await mToA)]).toEqual([...frame(deviceA, [0x60 + seq])]);

        const bToM = waitForMessage(machine);
        socketB.send(frame(deviceB, [0x70 + seq]).buffer);
        expect([...new Uint8Array(await bToM)]).toEqual([...frame(deviceB, [0x70 + seq])]);

        const mToB = waitForMessage(socketB);
        machine.send(frame(deviceB, [0x80 + seq]).buffer);
        expect([...new Uint8Array(await mToB)]).toEqual([...frame(deviceB, [0x80 + seq])]);
      }
      // 20 frames forwarded across 3 sockets -> 3 deserializations (1 per socket on wake) and 1 tagged lookup.
      expect(deserializeSpy).toHaveBeenCalledTimes(3);
      expect(getWebSocketsSpy).toHaveBeenCalledTimes(1);
      expect(getWebSocketsSpy).toHaveBeenCalledWith("machine");
    } finally {
      getWebSocketsSpy?.mockRestore();
      deserializeSpy.mockRestore();
      machine.close();
    }
  });

  it("evicts non-OPEN cached client and machine sockets cleanly before forwarding", async () => {
    const id = nextMachineId();
    const machineToken = secret(86);
    const deviceA = idFromNumber(1411);
    const deviceB = idFromNumber(1412);
    const tokenA = secret(87);
    const tokenB = secret(88);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceA, tokenA);
    await registerDevice(id, machineToken, deviceB, tokenB);

    const resetA = waitForMessage(machine);
    const socketA = socketOf(await connectDevice(id, await issueTicket(id, tokenA)));
    await resetA;
    const resetB = waitForMessage(machine);
    const socketB = socketOf(await connectDevice(id, await issueTicket(id, tokenB)));
    await resetB;

    // Close the server-side socket for deviceA directly so readyState leaves OPEN without markEnded().
    const stub = env.MACHINE_RELAY.get(env.MACHINE_RELAY.idFromName(id));
    const closedA = waitForClose(socketA);
    await runInDurableObject(stub, (_instance, state) => {
      const [serverA] = state.getWebSockets(`channel:${deviceA}`);
      expect(serverA).toBeDefined();
      serverA.close(1001, "peer dropped");
    });
    expect(await closedA).toBe(1001);

    // Forwarding to deviceA evicts the non-OPEN cached entry cleanly while deviceB keeps routing.
    machine.send(frame(deviceA, [0xaa]).buffer);
    const toB = waitForMessage(socketB);
    machine.send(frame(deviceB, [0xbb]).buffer);
    expect([...new Uint8Array(await toB)]).toEqual([...frame(deviceB, [0xbb])]);

    // Closing the server-side machine socket directly evicts the non-OPEN cached machine socket cleanly.
    const closedMachine = waitForClose(machine);
    await runInDurableObject(stub, (_instance, state) => {
      const [serverMachine] = state.getWebSockets("machine");
      expect(serverMachine).toBeDefined();
      serverMachine.close(1001, "machine dropped");
    });
    expect(await closedMachine).toBe(1001);

    // Sending from deviceB while cachedMachineSocket is non-OPEN does not throw or crash the socket.
    socketB.send(frame(deviceB, [0xcc]).buffer);
    await expectNoMessage(socketB);
    socketB.close();
  });

  it("keeps cached tag routing consistent across post-hibernation device replacement and host disconnect", async () => {
    const id = nextMachineId();
    const machineToken = secret(83);
    const deviceA = idFromNumber(1409);
    const deviceB = idFromNumber(1410);
    const tokenA = secret(84);
    const tokenB = secret(85);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceA, tokenA);
    await registerDevice(id, machineToken, deviceB, tokenB);

    const resetA = waitForMessage(machine);
    const firstA = socketOf(await connectDevice(id, await issueTicket(id, tokenA)));
    await resetA;
    const resetB = waitForMessage(machine);
    const socketB = socketOf(await connectDevice(id, await issueTicket(id, tokenB)));
    await resetB;

    const stub = env.MACHINE_RELAY.get(env.MACHINE_RELAY.idFromName(id));
    await evictDurableObject(stub);

    // Warm the post-hibernation caches with one frame per device.
    const warmA = waitForMessage(firstA);
    machine.send(frame(deviceA, [0x01]).buffer);
    expect([...new Uint8Array(await warmA)]).toEqual([...frame(deviceA, [0x01])]);
    const warmB = waitForMessage(socketB);
    machine.send(frame(deviceB, [0x02]).buffer);
    expect([...new Uint8Array(await warmB)]).toEqual([...frame(deviceB, [0x02])]);

    // Replace deviceA: old socket closes 1012, machine gets one reset, deviceB is untouched.
    const oldAClosed = waitForClose(firstA);
    const replaceReset = waitForMessage(machine);
    const secondA = socketOf(await connectDevice(id, await issueTicket(id, tokenA)));
    expect(await oldAClosed).toBe(1012);
    expect([...new Uint8Array(await replaceReset)]).toEqual([...resetFrame(deviceA)]);
    expect(socketB.readyState).toBe(WebSocket.OPEN);

    // Frames for deviceA route to the replacement socket; frames for deviceB still route to socketB.
    const toSecondA = waitForMessage(secondA);
    machine.send(frame(deviceA, [0xaa]).buffer);
    expect([...new Uint8Array(await toSecondA)]).toEqual([...frame(deviceA, [0xaa])]);
    const fromSecondA = waitForMessage(machine);
    secondA.send(frame(deviceA, [0xab]).buffer);
    expect([...new Uint8Array(await fromSecondA)]).toEqual([...frame(deviceA, [0xab])]);

    const toB = waitForMessage(socketB);
    machine.send(frame(deviceB, [0xbb]).buffer);
    expect([...new Uint8Array(await toB)]).toEqual([...frame(deviceB, [0xbb])]);

    // Closing the replacement socket sends a reset for deviceA without affecting deviceB.
    const closeResetA = waitForMessage(machine);
    secondA.close(1000, "bye");
    expect([...new Uint8Array(await closeResetA)]).toEqual([...resetFrame(deviceA)]);
    const stillB = waitForMessage(socketB);
    machine.send(frame(deviceB, [0xbc]).buffer);
    expect([...new Uint8Array(await stillB)]).toEqual([...frame(deviceB, [0xbc])]);

    // Host-initiated disconnect of deviceB evicts its cache entry and sends no reset back.
    const closedB = waitForCloseEvent(socketB);
    machine.send(closeFrame(deviceB).buffer);
    expect(await closedB).toEqual({ code: 4001, reason: "disconnected_by_host" });
    await expectNoMessage(machine);

    // Sending to the now-closed channel is safely dropped.
    machine.send(frame(deviceB, [0xbd]).buffer);
    await expectNoMessage(machine);
    machine.close();
  });
});

describe("optional RELAY_ADMIN_TOKEN registration gate", () => {
  it("requires admin token on /register/challenge and /register when RELAY_ADMIN_TOKEN is configured", async () => {
    const id = nextMachineId();
    const adminToken = secret(90);
    const machineToken = secret(91);
    const gatedEnv: Env = { ...env, RELAY_ADMIN_TOKEN: adminToken };

    // Missing or wrong token is rejected with 401 before touching the DO.
    const noChallengeAuth = await worker.fetch(
      new Request(machinePath(id, "register/challenge"), { method: "POST", headers: { "Content-Type": "application/json" }, body: "{}" }),
      gatedEnv,
    );
    expect(noChallengeAuth.status).toBe(401);

    const wrongChallengeAuth = await worker.fetch(
      new Request(machinePath(id, "register/challenge"), {
        method: "POST",
        headers: { ...bearer(secret(92)), "Content-Type": "application/json" },
        body: "{}",
      }),
      gatedEnv,
    );
    expect(wrongChallengeAuth.status).toBe(401);

    const noRegisterAuth = await worker.fetch(
      new Request(machinePath(id, "register"), { method: "POST", headers: bearer(machineToken) }),
      gatedEnv,
    );
    expect(noRegisterAuth.status).toBe(401);

    // Bearer admin token authorizes /register/challenge.
    const challengeOk = await worker.fetch(
      new Request(machinePath(id, "register/challenge"), {
        method: "POST",
        headers: { ...bearer(adminToken), "Content-Type": "application/json" },
        body: "{}",
      }),
      gatedEnv,
    );
    expect(challengeOk.status).toBe(201);

    // X-Relay-Admin-Token authorizes /register alongside the machine's own bearer credential.
    const registerWithHeader = await worker.fetch(
      new Request(machinePath(id, "register"), {
        method: "POST",
        headers: { ...bearer(machineToken), "X-Relay-Admin-Token": adminToken },
      }),
      gatedEnv,
    );
    expect(registerWithHeader.status).toBe(201);

    // Once enrolled, the machine requests /tickets directly with its own bearer without an admin token.
    const ticketWithoutAdmin = await worker.fetch(
      new Request(machinePath(id, "tickets"), { method: "POST", headers: bearer(machineToken) }),
      gatedEnv,
    );
    expect(ticketWithoutAdmin.status).toBe(201);

    // Bearer admin token also authorizes /register directly when used as the credential.
    const id2 = nextMachineId();
    const registerWithBearer = await worker.fetch(
      new Request(machinePath(id2, "register"), { method: "POST", headers: bearer(adminToken) }),
      gatedEnv,
    );
    expect(registerWithBearer.status).toBe(201);
  });
});

describe("error path cleanup and body draining", () => {
  it("drains unread request bodies on early-return error and plain-registration paths", async () => {
    const id = nextMachineId();
    const machineToken = secret(95);

    const notFoundReq = new Request("https://relay.test/unknown/path", {
      method: "POST",
      body: "ignored-404-body",
    });
    const notFoundRes = await worker.fetch(notFoundReq, env);
    expect(notFoundRes.status).toBe(404);
    expect(notFoundReq.bodyUsed).toBe(true);
    await notFoundRes.arrayBuffer();

    const plainRegisterReq = new Request(machinePath(id, "register"), {
      method: "POST",
      headers: bearer(machineToken),
      body: new ReadableStream({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("plain-body-without-content-type"));
          controller.close();
        },
      }),
    });
    const plainRegisterRes = await worker.fetch(plainRegisterReq, env);
    expect(plainRegisterRes.status).toBe(201);
    expect(plainRegisterReq.bodyUsed).toBe(true);
    await plainRegisterRes.arrayBuffer();

    const connectAuthReq = new Request(machinePath(id, "connect"), {
      method: "POST",
      headers: bearer(secret(96)),
      body: "ignored-401-body",
    });
    const connectAuthRes = await worker.fetch(connectAuthReq, env);
    expect(connectAuthRes.status).toBe(401);
    expect(connectAuthReq.bodyUsed).toBe(true);
    await connectAuthRes.arrayBuffer();

    const invalidDeviceReq = new Request(machinePath(id, "devices/not-a-hex-id"), {
      method: "PUT",
      headers: jsonHeaders(machineToken),
      body: JSON.stringify({ token: secret(97) }),
    });
    const invalidDeviceRes = await worker.fetch(invalidDeviceReq, env);
    expect(invalidDeviceRes.status).toBe(400);
    expect(invalidDeviceReq.bodyUsed).toBe(true);
    await invalidDeviceRes.arrayBuffer();

    const nonJsonReq = new Request(machinePath(id, "pairings"), {
      method: "POST",
      headers: { ...bearer(machineToken), "Content-Type": "text/plain" },
      body: "not-json-body",
    });
    const nonJsonRes = await worker.fetch(nonJsonReq, env);
    expect(nonJsonRes.status).toBe(415);
    expect(nonJsonReq.bodyUsed).toBe(true);
    await nonJsonRes.arrayBuffer();
  });

  it("resets the machine route when a device socket closes due to a frame error", async () => {
    const id = nextMachineId();
    const machineToken = secret(98);
    const deviceId = idFromNumber(1501);
    const otherChannel = idFromNumber(1502);
    const deviceToken = secret(99);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    // 1. Text frame error -> 1003 + RESET to machine.
    const initReset1 = waitForMessage(machine);
    const dev1 = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initReset1;
    const reset1 = waitForMessage(machine);
    const close1 = waitForClose(dev1);
    dev1.send("not-binary");
    expect(await close1).toBe(1003);
    expect([...new Uint8Array(await reset1)]).toEqual([...resetFrame(deviceId)]);

    // 2. Oversized frame error -> 1009 + RESET to machine.
    const initReset2 = waitForMessage(machine);
    const dev2 = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initReset2;
    const reset2 = waitForMessage(machine);
    const close2 = waitForClose(dev2);
    const oversized = new Uint8Array(64 * 1024 + 1);
    oversized.set(frame(deviceId, []));
    dev2.send(oversized.buffer);
    expect(await close2).toBe(1009);
    expect([...new Uint8Array(await reset2)]).toEqual([...resetFrame(deviceId)]);

    // 3. Invalid envelope error -> 1002 + RESET to machine.
    const initReset3 = waitForMessage(machine);
    const dev3 = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initReset3;
    const reset3 = waitForMessage(machine);
    const close3 = waitForClose(dev3);
    dev3.send(new Uint8Array([99, 1, 2, 3]).buffer);
    expect(await close3).toBe(1002);
    expect([...new Uint8Array(await reset3)]).toEqual([...resetFrame(deviceId)]);

    // 4. Channel mismatch error -> 1008 + RESET to machine.
    const initReset4 = waitForMessage(machine);
    const dev4 = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initReset4;
    const reset4 = waitForMessage(machine);
    const close4 = waitForClose(dev4);
    dev4.send(frame(otherChannel, [0x01]).buffer);
    expect(await close4).toBe(1008);
    expect([...new Uint8Array(await reset4)]).toEqual([...resetFrame(deviceId)]);

    machine.close();
  });

  it("closes attached clients with 1012 when the machine socket closes due to a frame error", async () => {
    const id = nextMachineId();
    const machineToken = secret(100);
    const deviceId = idFromNumber(1503);
    const deviceToken = secret(101);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);
    await registerDevice(id, machineToken, deviceId, deviceToken);

    const initReset = waitForMessage(machine);
    const device = socketOf(await connectDevice(id, await issueTicket(id, deviceToken)));
    await initReset;

    const machineClosed = waitForClose(machine);
    const deviceClosed = waitForCloseEvent(device);
    machine.send("invalid-text-frame");
    expect(await machineClosed).toBe(1003);
    expect(await deviceClosed).toEqual({ code: 1012, reason: "machine_disconnected" });
  });

  it("enforces client connection limit without disrupting existing device sockets", async () => {
    const id = nextMachineId();
    const machineToken = secret(102);
    await registerMachine(id, machineToken);
    const machine = await openMachine(id, machineToken);

    const deviceIds: string[] = [];
    const deviceTokens: string[] = [];
    const deviceSockets: WebSocket[] = [];
    for (let index = 0; index < 8; index += 1) {
      const devId = idFromNumber(1600 + index);
      const devToken = secret(110 + index);
      await registerDevice(id, machineToken, devId, devToken);
      const reset = waitForMessage(machine);
      const response = await connectDevice(id, await issueTicket(id, devToken));
      expect(response.status).toBe(101);
      deviceSockets.push(socketOf(response));
      await reset;
      deviceIds.push(devId);
      deviceTokens.push(devToken);
    }

    // A 9th distinct device is rejected with 429 while all 8 existing sockets stay open.
    const ninthId = idFromNumber(1699);
    const ninthToken = secret(129);
    await registerDevice(id, machineToken, ninthId, ninthToken);
    const overflow = await connectDevice(id, await issueTicket(id, ninthToken));
    expect(overflow.status).toBe(429);
    await overflow.arrayBuffer();
    for (const sock of deviceSockets) {
      expect(sock.readyState).toBe(WebSocket.OPEN);
    }

    // Reconnecting an already-connected device at the 8-client cap still replaces its own socket cleanly.
    const oldFirstClosed = waitForClose(deviceSockets[0]);
    const reconnectReset = waitForMessage(machine);
    const replaced = await connectDevice(id, await issueTicket(id, deviceTokens[0]));
    expect(replaced.status).toBe(101);
    const newFirst = socketOf(replaced);
    expect(await oldFirstClosed).toBe(1012);
    expect([...new Uint8Array(await reconnectReset)]).toEqual([...resetFrame(deviceIds[0])]);
    expect(newFirst.readyState).toBe(WebSocket.OPEN);

    machine.close();
  });
});

function nextMachineId(): string {
  machineSequence += 1;
  return idFromNumber(machineSequence);
}

function idFromNumber(value: number): string {
  return value.toString(16).padStart(32, "0");
}

function secret(value: number): string {
  return value.toString(16).padStart(2, "0").repeat(32);
}

function bearer(token: string): Record<string, string> {
  return { Authorization: `Bearer ${token}` };
}

function jsonHeaders(token: string): Record<string, string> {
  return { ...bearer(token), "Content-Type": "application/json" };
}

function machinePath(id: string, endpoint: string): string {
  return `https://relay.test/v1/machines/${id}/${endpoint}`;
}

function call(id: string, endpoint: string, init: RequestInit = {}): Promise<Response> {
  return worker.fetch(new Request(machinePath(id, endpoint), init), env);
}

async function registerMachine(id: string, machineToken: string): Promise<void> {
  const response = await call(id, "register", { method: "POST", headers: bearer(machineToken) });
  expect([201, 204]).toContain(response.status);
  // Consume the DO-backed response before tests request instance eviction.
  await response.arrayBuffer();
}

async function createPairing(
  id: string,
  machineToken: string,
  channelId: string,
  inviteSecret: string,
  ttlSeconds: number,
): Promise<void> {
  const response = await call(id, "pairings", {
    method: "POST",
    headers: jsonHeaders(machineToken),
    body: JSON.stringify({ channelId, secret: inviteSecret, ttlSeconds }),
  });
  expect(response.status).toBe(201);
}

async function openMachine(id: string, machineToken: string): Promise<WebSocket> {
  const ticket = await issueMachineTicket(id, machineToken);
  const response = await connectSocket(id, ticket);
  expect(response.status).toBe(101);
  return socketOf(response);
}

async function connectPairing(id: string, channelId: string, inviteSecret: string): Promise<Response> {
  return worker.fetch(new Request(
    `${machinePath(id, `pair/${channelId}`)}?secret=${inviteSecret}`,
    { headers: websocketHeaders(undefined, ORIGIN) },
  ), env);
}

async function registerDevice(
  id: string,
  machineToken: string,
  deviceId: string,
  deviceToken: string,
): Promise<void> {
  const response = await call(id, `devices/${deviceId}`, {
    method: "PUT",
    headers: jsonHeaders(machineToken),
    body: JSON.stringify({ token: deviceToken }),
  });
  expect([201, 204]).toContain(response.status);
  await response.arrayBuffer();
}

async function issueTicket(id: string, deviceToken: string): Promise<string> {
  const response = await call(id, "tickets", {
    method: "POST",
    headers: { ...bearer(deviceToken), Origin: ORIGIN },
  });
  expect(response.status).toBe(201);
  return (await response.json() as { ticket: string }).ticket;
}

function connectDevice(id: string, ticket: string): Promise<Response> {
  return connectSocket(id, ticket, ORIGIN);
}

function connectSocket(id: string, ticket: string, origin?: string): Promise<Response> {
  return worker.fetch(new Request(
    `${machinePath(id, "connect")}?ticket=${ticket}`,
    { headers: websocketHeaders(undefined, origin) },
  ), env);
}

async function issueMachineTicket(id: string, machineToken: string): Promise<string> {
  const response = await call(id, "tickets", {
    method: "POST",
    headers: bearer(machineToken),
  });
  expect(response.status).toBe(201);
  return (await response.json() as { ticket: string }).ticket;
}

function websocketHeaders(token?: string, origin?: string): Record<string, string> {
  return {
    Upgrade: "websocket",
    Connection: "Upgrade",
    ...(token ? bearer(token) : {}),
    ...(origin ? { Origin: origin } : {}),
  };
}

function socketOf(response: Response): WebSocket {
  const socket = (response as Response & { webSocket?: WebSocket }).webSocket;
  if (!socket) throw new Error("Worker returned no WebSocket endpoint");
  socket.accept();
  socket.binaryType = "arraybuffer";
  sockets.push(socket);
  return socket;
}

function frame(channelId: string, payload: number[]): Uint8Array {
  const bytes = new Uint8Array(17 + payload.length);
  bytes[0] = 1;
  for (let index = 0; index < 16; index += 1) {
    bytes[index + 1] = Number.parseInt(channelId.slice(index * 2, index * 2 + 2), 16);
  }
  bytes.set(payload, 17);
  return bytes;
}

function resetFrame(channelId: string): Uint8Array {
  const bytes = new Uint8Array(17);
  bytes[0] = 2;
  for (let index = 0; index < 16; index += 1) {
    bytes[index + 1] = Number.parseInt(channelId.slice(index * 2, index * 2 + 2), 16);
  }
  return bytes;
}

function closeFrame(channelId: string): Uint8Array {
  const bytes = resetFrame(channelId);
  bytes[0] = 3;
  return bytes;
}

/** Fails if the socket receives a message within `milliseconds`. */
function expectNoMessage(socket: WebSocket, milliseconds = 200): Promise<void> {
  return new Promise((resolve, reject) => {
    const listener = (): void => {
      clearTimeout(timeout);
      reject(new Error("relay sent an unexpected frame"));
    };
    const timeout = setTimeout(() => {
      socket.removeEventListener("message", listener);
      resolve();
    }, milliseconds);
    socket.addEventListener("message", listener, { once: true });
  });
}

function waitForCloseEvent(socket: WebSocket): Promise<{ code: number; reason: string }> {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("timed out waiting for WebSocket close")), 1000);
    socket.addEventListener("close", (event) => {
      clearTimeout(timeout);
      resolve({ code: event.code, reason: event.reason });
    }, { once: true });
  });
}

function waitForMessage(socket: WebSocket): Promise<ArrayBuffer> {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("timed out waiting for routed frame")), 1000);
    socket.addEventListener("message", (event) => {
      clearTimeout(timeout);
      const data = event.data;
      if (data instanceof ArrayBuffer) resolve(data);
      else if (ArrayBuffer.isView(data)) resolve(data.buffer as ArrayBuffer);
      else if (data instanceof Blob) void data.arrayBuffer().then(resolve, reject);
      else reject(new Error(`relay delivered unexpected data (${Object.prototype.toString.call(data)})`));
    }, { once: true });
  });
}

function waitForTextMessage(socket: WebSocket): Promise<string> {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("timed out waiting for text frame")), 1000);
    socket.addEventListener("message", (event) => {
      clearTimeout(timeout);
      if (typeof event.data === "string") resolve(event.data);
      else reject(new Error(`relay delivered non-text data (${Object.prototype.toString.call(event.data)})`));
    }, { once: true });
  });
}

function waitForClose(socket: WebSocket): Promise<number> {
  return new Promise((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("timed out waiting for WebSocket close")), 1000);
    socket.addEventListener("close", (event) => {
      clearTimeout(timeout);
      resolve(event.code);
    }, { once: true });
  });
}
