import { DurableObject } from "cloudflare:workers";

const MAX_JSON_BYTES = 4 * 1024;
const MAX_FRAME_BYTES = 64 * 1024;
const MAX_PAIRING_TTL_SECONDS = 5 * 60;
const SOCKET_TICKET_TTL_SECONDS = 60;
/** A registration challenge key lives this long and is used once. */
const REGISTER_CHALLENGE_TTL_SECONDS = 60;
const MAX_REGISTER_CHALLENGES = 8;
/** A challenge younger than this is never evicted: the machine is between its challenge and its register call. */
const REGISTER_CHALLENGE_PROTECT_MS = 10_000;
/** Challenge creation per client address (and machine id, as this is one Durable Object per id): a token bucket. */
const CHALLENGE_BUCKET_BURST = 6;
const CHALLENGE_BUCKET_REFILL_MS = 2_000;
const CHALLENGE_BUCKET_MAX_CLIENTS = 256;
/** docs/mobile/relay-identity.md; MachineKeys.hx computes the same. */
const RELAY_ID_CONTEXT = "exosuit-relay-id/1";
const PROOF_CONTEXT = "exosuit-relay-register/1";
const MAX_PENDING_PAIRINGS = 8;
const MAX_PENDING_TICKETS_PER_PRINCIPAL = 8;
const MAX_ACTIVE_DEVICES = 128;
const MAX_CONNECTED_CLIENTS = 8;
const FRAME_HEADER_BYTES = 17;
const DATA_ENVELOPE = 1;
const RESET_ENVELOPE = 2;
/** Machine to Worker only: close the device or pairing socket on this channel. */
const CLOSE_ENVELOPE = 3;
/** Close code and reason a device or pairing socket gets when its machine disconnects it. */
const DISCONNECTED_BY_HOST_CODE = 4001;
const DISCONNECTED_BY_HOST_REASON = "disconnected_by_host";
/** Close code and reason clients get immediately when the machine socket drops or re-attaches. */
const MACHINE_DISCONNECTED_CODE = 1012;
const MACHINE_DISCONNECTED_REASON = "machine_disconnected";

interface Route {
  machineId: string;
  action: string;
  objectId?: string;
}

interface SocketAttachment {
  role: "machine" | "pairing" | "device";
  channelId?: string;
  deviceId?: string;
  /** Set once the machine has been told this channel ended, so an error and a close send one reset. */
  ended?: boolean;
}

interface PairingRequest {
  channelId: string;
  secret: string;
  ttlSeconds: number;
}

/** A proven registration: the machine's Noise public key, the challenge it answers and the proof (all hex). */
interface ProvenRegistration {
  publicKey?: unknown;
  challenge?: unknown;
  proof?: unknown;
}

interface ChallengeRow {
  [key: string]: SqlStorageValue;
  private_key: string;
  expires_at: number;
}

interface DeviceRequest {
  token: string;
}

interface TicketRequest {
  ticket: string;
  expiresInSeconds: number;
}

interface DeviceRow {
  [key: string]: SqlStorageValue;
  token_hash: string | null;
  revoked_at: number | null;
}

interface PairingRow {
  [key: string]: SqlStorageValue;
  secret_hash: string;
  expires_at: number;
}

interface TicketRow {
  [key: string]: SqlStorageValue;
  role: "machine" | "device";
  device_id: string | null;
  expires_at: number;
}

interface JsonRead<T> {
  ok: true;
  value: T;
}

interface JsonReadError {
  ok: false;
  response: Response;
}

const HEX_16_BYTES = /^[0-9a-f]{32}$/;
const HEX_32_BYTES = /^[0-9a-f]{64}$/;

const worker = {
  async fetch(request: Request, env: Env): Promise<Response> {
    const route = parseRoute(new URL(request.url).pathname);
    if (!route) {
      await discardBody(request);
      return jsonResponse({ error: "not_found" }, 404);
    }

    const origin = request.headers.get("Origin");
    const isTicketRoute = route.action === "tickets";
    if (request.method === "OPTIONS" && isTicketRoute) {
      return preflightResponse(request, env, origin);
    }

    // A request with an Origin header comes from a web page and must come from an allowed origin. A native client
    // (the Android app) sends none; the one-use pairing secret and the device ticket authorise it.
    const browserRequest = origin !== null &&
      (route.action === "pairing" || route.action === "connect" || isTicketRoute);
    if (browserRequest && !isAllowedOrigin(origin, env)) {
      await discardBody(request);
      return jsonResponse({ error: "origin_not_allowed" }, 403);
    }

    if ((route.action === "register" || route.action === "register-challenge") && !isAuthorizedRegistration(request, env)) {
      await discardBody(request);
      return jsonResponse({ error: "unauthorized" }, 401);
    }

    const id = env.MACHINE_RELAY.idFromName(route.machineId);
    const stub = env.MACHINE_RELAY.get(id);
    const response = await stub.fetch(request);
    if (isTicketRoute && origin) return addCorsHeaders(response, origin);
    return response;
  },
};

export class MachineRelay extends DurableObject<Env> {
  /**
   * In-memory Hibernation caches populated eagerly on accept and lazily on first
   * wake from Hibernation via `deserializeAttachment()` / `getWebSockets(tag)`.
   * Cleared automatically when the DO instance is evicted.
   */
  private readonly attachments = new WeakMap<WebSocket, SocketAttachment>();
  private cachedMachineSocket: WebSocket | undefined = undefined;
  private readonly channelSockets = new Map<string, WebSocket>();

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS machine_credential (singleton INTEGER PRIMARY KEY CHECK (singleton = 1), token_hash TEXT NOT NULL)",
    );
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS pairing (channel_id TEXT PRIMARY KEY, secret_hash TEXT NOT NULL, expires_at INTEGER NOT NULL)",
    );
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS device (device_id TEXT PRIMARY KEY, token_hash TEXT, revoked_at INTEGER)",
    );
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS socket_ticket (token_hash TEXT PRIMARY KEY, role TEXT NOT NULL, device_id TEXT, expires_at INTEGER NOT NULL)",
    );
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS register_challenge (public_key TEXT PRIMARY KEY, private_key TEXT NOT NULL, expires_at INTEGER NOT NULL)",
    );
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS challenge_bucket (client TEXT PRIMARY KEY, tokens REAL NOT NULL, updated_at INTEGER NOT NULL)",
    );
    ctx.storage.sql.exec(
      "CREATE TABLE IF NOT EXISTS machine_key (singleton INTEGER PRIMARY KEY CHECK (singleton = 1), public_key TEXT NOT NULL)",
    );
  }

  async fetch(request: Request): Promise<Response> {
    const route = parseRoute(new URL(request.url).pathname);
    if (!route) {
      await discardBody(request);
      return jsonResponse({ error: "not_found" }, 404);
    }

    if (route.action === "register" && request.method === "POST") {
      return this.registerMachine(request, route.machineId);
    }
    if (route.action === "register-challenge" && request.method === "POST") {
      return this.createRegisterChallenge(request);
    }

    if (!(await this.authorizeMachine(request))) {
      if (route.action === "connect" && request.headers.has("Authorization")) {
        await discardBody(request);
        return jsonResponse({ error: "unauthorized" }, 401);
      }
      if (["pairings", "devices"].includes(route.action)) {
        await discardBody(request);
        return jsonResponse({ error: "unauthorized" }, 401);
      }
    }

    switch (route.action) {
      case "pairings":
        if (request.method === "POST") return this.createPairing(request);
        break;
      case "devices":
        if (!route.objectId) break;
        if (request.method === "PUT") return this.registerDevice(request, route.objectId);
        if (request.method === "DELETE") {
          await discardBody(request);
          return this.revokeDevice(route.objectId);
        }
        break;
      case "tickets":
        if (request.method === "POST") return this.createSocketTicket(request);
        break;
      case "connect":
        if (request.method === "GET") return this.connectTicket(request);
        break;
      case "pairing":
        if (request.method === "GET") return this.connectPairing(request, route.objectId ?? "");
        break;
      default:
        break;
    }

    await discardBody(request);
    return jsonResponse({ error: "method_not_allowed" }, 405);
  }

  webSocketMessage(socket: WebSocket, message: string | ArrayBuffer): void {
    const attachment = this.readAttachment(socket);
    if (!attachment) {
      closeSocket(socket, 1008, "missing connection state");
      return;
    }
    if (attachment.ended) return;

    if (typeof message === "string") {
      this.channelEnded(socket);
      closeSocket(socket, 1003, "binary frames required");
      return;
    }

    const bytes = new Uint8Array(message);
    if (bytes.byteLength > MAX_FRAME_BYTES) {
      this.channelEnded(socket);
      closeSocket(socket, 1009, "frame too large");
      return;
    }
    const closing = attachment.role === "machine" && bytes[0] === CLOSE_ENVELOPE;
    if (bytes.byteLength < FRAME_HEADER_BYTES || (bytes[0] !== DATA_ENVELOPE && !closing) ||
      (closing && bytes.byteLength !== FRAME_HEADER_BYTES)) {
      this.channelEnded(socket);
      closeSocket(socket, 1002, "invalid frame envelope");
      return;
    }

    const channelId = bytesToHex(bytes, 1, FRAME_HEADER_BYTES);
    if (closing) {
      if (!this.cachedMachineSocket && socket.readyState === WebSocket.OPEN) this.cachedMachineSocket = socket;
      this.disconnectChannel(channelId);
      return;
    }
    if (attachment.role !== "machine" && channelId !== attachment.channelId) {
      this.channelEnded(socket);
      closeSocket(socket, 1008, "channel mismatch");
      return;
    }

    if (attachment.role !== "machine") {
      if (attachment.channelId && !this.channelSockets.has(attachment.channelId) && socket.readyState === WebSocket.OPEN) {
        this.channelSockets.set(attachment.channelId, socket);
      }
      const machine = this.activeMachineSocket(socket);
      if (!machine) return;
      this.sendFrame(machine, bytes);
      return;
    }

    if (!this.cachedMachineSocket && socket.readyState === WebSocket.OPEN) this.cachedMachineSocket = socket;
    const target = this.activeClientSocket(channelId, socket);
    if (target) this.sendFrame(target, bytes);
  }

  webSocketError(socket: WebSocket): void {
    this.channelEnded(socket);
    closeSocket(socket, 1011, "relay socket error");
  }

  /**
   * The machine disconnected a client: its sockets on the channel close with
   * DISCONNECTED_BY_HOST_CODE, which the app shows. The machine gets no reset for
   * a channel it closed itself. The client may connect again; the machine decides
   * whether to accept it, and revoking the device is the permanent cut-off.
   */
  private disconnectChannel(channelId: string): void {
    this.channelSockets.delete(channelId);
    for (const candidate of this.ctx.getWebSockets(`channel:${channelId}`)) {
      const current = this.readAttachment(candidate);
      if (!current || current.role === "machine" || current.channelId !== channelId) continue;
      this.markEnded(candidate, current);
      closeSocket(candidate, DISCONNECTED_BY_HOST_CODE, DISCONNECTED_BY_HOST_REASON);
    }
  }

  webSocketClose(socket: WebSocket): void {
    this.channelEnded(socket);
    closeSocket(socket, 1000, "closed");
  }

  /**
   * Tells the machine that a device or pairing channel has no socket left, with the same reset
   * envelope a reconnect sends, so the machine can end that channel's session at once. A socket
   * replaced by a reconnect sends nothing: its successor already reset the route. When the machine
   * socket itself ends without a replacement, every attached client socket is closed immediately so
   * phones never hang on a black-holed connection.
   */
  private channelEnded(socket: WebSocket): void {
    const attachment = this.readAttachment(socket);
    if (!attachment || attachment.ended) return;
    this.markEnded(socket, attachment);
    if (attachment.role === "machine") {
      if (!this.activeMachineSocket(socket)) this.closeAttachedClients();
      return;
    }
    if (!attachment.channelId) return;
    if (this.activeClientSocket(attachment.channelId, socket) !== undefined) return;
    const machine = this.activeMachineSocket(socket);
    if (machine) this.sendFrame(machine, resetFrame(attachment.channelId));
  }

  private sendFrame(socket: WebSocket, bytes: Uint8Array): void {
    try {
      socket.send(bytes);
    } catch {
      this.channelEnded(socket);
      closeSocket(socket, 1011, "relay delivery failed");
    }
  }

  private closeAttachedClients(): void {
    this.channelSockets.clear();
    for (const client of this.ctx.getWebSockets("client")) {
      const current = this.readAttachment(client);
      if (current) this.markEnded(client, current);
      closeSocket(client, MACHINE_DISCONNECTED_CODE, MACHINE_DISCONNECTED_REASON);
    }
  }

  private activeMachineSocket(exclude?: WebSocket): WebSocket | undefined {
    const cached = this.cachedMachineSocket;
    if (cached && cached !== exclude) {
      if (cached.readyState === WebSocket.OPEN) {
        const current = this.readAttachment(cached);
        if (current?.role === "machine" && current.ended !== true) return cached;
      }
      this.cachedMachineSocket = undefined;
    }
    for (const candidate of this.ctx.getWebSockets("machine")) {
      if (candidate === exclude || candidate.readyState !== WebSocket.OPEN) continue;
      const current = this.readAttachment(candidate);
      if (current?.role === "machine" && current.ended !== true) {
        this.cachedMachineSocket = candidate;
        return candidate;
      }
    }
    return undefined;
  }

  private activeClientSocket(channelId: string, exclude?: WebSocket): WebSocket | undefined {
    const cached = this.channelSockets.get(channelId);
    if (cached && cached !== exclude) {
      if (cached.readyState === WebSocket.OPEN) {
        const current = this.readAttachment(cached);
        if (current && current.role !== "machine" && current.channelId === channelId && current.ended !== true) {
          return cached;
        }
      }
      this.channelSockets.delete(channelId);
    }
    for (const candidate of this.ctx.getWebSockets(`channel:${channelId}`)) {
      if (candidate === exclude || candidate.readyState !== WebSocket.OPEN) continue;
      const current = this.readAttachment(candidate);
      if (current && current.role !== "machine" && current.channelId === channelId && current.ended !== true) {
        this.channelSockets.set(channelId, candidate);
        return candidate;
      }
    }
    return undefined;
  }

  private readAttachment(socket: WebSocket): SocketAttachment | null {
    const cached = this.attachments.get(socket);
    if (cached !== undefined) return cached;
    try {
      const value = socket.deserializeAttachment() as SocketAttachment | null;
      if (!value || (value.role !== "machine" && value.role !== "pairing" && value.role !== "device")) {
        return null;
      }
      this.attachments.set(socket, value);
      return value;
    } catch {
      return null;
    }
  }

  private markEnded(socket: WebSocket, attachment: SocketAttachment): void {
    if (this.cachedMachineSocket === socket) this.cachedMachineSocket = undefined;
    if (attachment.channelId && this.channelSockets.get(attachment.channelId) === socket) {
      this.channelSockets.delete(attachment.channelId);
    }
    if (attachment.ended) return;
    const ended: SocketAttachment = { ...attachment, ended: true };
    this.attachments.set(socket, ended);
    try {
      socket.serializeAttachment(ended);
    } catch {
      // A socket that is already closing keeps its last attachment.
    }
  }

  /**
   * A one-use X25519 key for a proven registration (docs/mobile/relay-identity.md). Anyone may ask; a challenge proves
   * nothing by itself, so the endpoint is bounded instead: at most MAX_REGISTER_CHALLENGES live at once, and one client
   * address (CF-Connecting-IP) gets a small token bucket per machine id. A full table gives way to its oldest challenge
   * only once that is older than REGISTER_CHALLENGE_PROTECT_MS, so a flood cannot evict the challenge the machine is about
   * to register with; when every slot is that young the answer is 429 with Retry-After, which the machine retries.
   */
  private async createRegisterChallenge(request: Request): Promise<Response> {
    // The body means nothing here; it is read (bounded) so the runtime does not fail on an unread request stream.
    await discardBody(request);
    const now = Date.now();
    const sql = this.ctx.storage.sql;
    sql.exec("DELETE FROM register_challenge WHERE expires_at <= ?", now);

    const client = request.headers.get("CF-Connecting-IP")?.slice(0, 64) || "unknown";
    sql.exec("DELETE FROM challenge_bucket WHERE updated_at <= ?", now - CHALLENGE_BUCKET_BURST * CHALLENGE_BUCKET_REFILL_MS);
    const bucket = sql.exec<{ tokens: number; updated_at: number }>(
      "SELECT tokens, updated_at FROM challenge_bucket WHERE client = ?",
      client,
    ).toArray()[0];
    const tokens = Math.min(
      CHALLENGE_BUCKET_BURST,
      (bucket?.tokens ?? CHALLENGE_BUCKET_BURST) + Math.max(0, now - (bucket?.updated_at ?? now)) / CHALLENGE_BUCKET_REFILL_MS,
    );
    if (tokens < 1) {
      return rateLimited(Math.ceil((1 - tokens) * CHALLENGE_BUCKET_REFILL_MS / 1000));
    }

    const count = sql.exec<{ total: number }>("SELECT COUNT(*) AS total FROM register_challenge").toArray()[0]?.total ?? 0;
    if (count >= MAX_REGISTER_CHALLENGES) {
      // expires_at orders by age: every challenge lives the same time. Only unprotected (old enough) ones may go.
      const protectedFrom = now + (REGISTER_CHALLENGE_TTL_SECONDS * 1000 - REGISTER_CHALLENGE_PROTECT_MS);
      const evictable = sql.exec<{ public_key: string }>(
        "SELECT public_key FROM register_challenge WHERE expires_at <= ? ORDER BY expires_at ASC, rowid ASC LIMIT ?",
        protectedFrom,
        count - MAX_REGISTER_CHALLENGES + 1,
      ).toArray();
      if (evictable.length < count - MAX_REGISTER_CHALLENGES + 1) {
        const oldest = sql.exec<{ oldest: number }>("SELECT MIN(expires_at) AS oldest FROM register_challenge").toArray()[0]?.oldest ?? protectedFrom;
        return rateLimited(Math.max(1, Math.ceil((oldest - protectedFrom) / 1000)));
      }
      for (const row of evictable) sql.exec("DELETE FROM register_challenge WHERE public_key = ?", row.public_key);
    }

    // Spend the token only for a challenge that is issued.
    const clients = sql.exec<{ total: number }>("SELECT COUNT(*) AS total FROM challenge_bucket").toArray()[0]?.total ?? 0;
    if (clients >= CHALLENGE_BUCKET_MAX_CLIENTS && !bucket) {
      sql.exec("DELETE FROM challenge_bucket WHERE client IN (SELECT client FROM challenge_bucket ORDER BY updated_at ASC LIMIT 1)");
    }
    sql.exec(
      "INSERT INTO challenge_bucket (client, tokens, updated_at) VALUES (?, ?, ?) " +
        "ON CONFLICT(client) DO UPDATE SET tokens = excluded.tokens, updated_at = excluded.updated_at",
      client,
      tokens - 1,
      now,
    );
    const pair = await crypto.subtle.generateKey({ name: "X25519" }, true, ["deriveBits"]) as CryptoKeyPair;
    const publicKey = bytesToHex(new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey) as ArrayBuffer));
    const privateKey = bytesToHex(new Uint8Array(await crypto.subtle.exportKey("pkcs8", pair.privateKey) as ArrayBuffer));
    this.ctx.storage.sql.exec(
      "INSERT INTO register_challenge (public_key, private_key, expires_at) VALUES (?, ?, ?)",
      publicKey,
      privateKey,
      now + REGISTER_CHALLENGE_TTL_SECONDS * 1000,
    );
    return jsonResponse({ challenge: publicKey, expiresInSeconds: REGISTER_CHALLENGE_TTL_SECONDS }, 201);
  }

  /**
   * Plain registration: the first bearer claims the id, the same bearer again is idempotent, another gets 409. Proven
   * registration (a JSON body with publicKey, challenge and proof) also checks that the id is derived from the key and
   * the proof made with it; it then claims the id even from another bearer, ending every pairing, device and socket of
   * the previous claimant. Afterwards plain registration answers only to the proven bearer.
   */
  private async registerMachine(request: Request, machineId: string): Promise<Response> {
    const token = readBearer(request);
    if (!token) {
      await discardBody(request);
      return jsonResponse({ error: "invalid_credential" }, 401);
    }
    const tokenHash = await sha256Hex(token);
    const proven = await readProvenRegistration(request);
    if (proven instanceof Response) return proven;
    if (proven) return this.registerProven(machineId, token, tokenHash, proven);
    const existing = this.ctx.storage.sql.exec<{ token_hash: string }>(
      "SELECT token_hash FROM machine_credential WHERE singleton = 1",
    ).toArray()[0];

    if (!existing) {
      this.ctx.storage.sql.exec(
        "INSERT INTO machine_credential (singleton, token_hash) VALUES (1, ?)",
        tokenHash,
      );
      return jsonResponse({ registered: true }, 201);
    }

    if (!constantTimeEqual(existing.token_hash, tokenHash)) {
      return jsonResponse({ error: "machine_already_registered" }, 409);
    }
    return emptyResponse(204);
  }

  private async registerProven(
    machineId: string,
    token: string,
    tokenHash: string,
    value: ProvenRegistration,
  ): Promise<Response> {
    const { publicKey, challenge, proof } = value;
    if (typeof publicKey !== "string" || !isHexSecret(publicKey) || typeof challenge !== "string" ||
      !isHexSecret(challenge) || typeof proof !== "string" || !isHexSecret(proof)) {
      return jsonResponse({ error: "invalid_registration" }, 400);
    }
    const keyBytes = hexToBytes(publicKey);
    if (await relayIdOf(keyBytes) !== machineId) return jsonResponse({ error: "machine_id_not_derived" }, 400);
    const row = this.ctx.storage.sql.exec<ChallengeRow>(
      "SELECT private_key, expires_at FROM register_challenge WHERE public_key = ?",
      challenge,
    ).toArray()[0];
    this.ctx.storage.sql.exec("DELETE FROM register_challenge WHERE public_key = ?", challenge);
    if (!row || row.expires_at <= Date.now()) return jsonResponse({ error: "invalid_challenge" }, 401);

    let expected: string | null = null;
    try {
      const shared = await x25519(hexToBytes(row.private_key), keyBytes);
      if (!shared.every((byte) => byte === 0)) {
        expected = await registrationProof(shared, machineId, hexToBytes(challenge), token);
      }
    } catch {
      expected = null;
    }
    if (expected === null || !constantTimeEqual(expected, proof)) return jsonResponse({ error: "invalid_proof" }, 401);

    const existing = this.ctx.storage.sql.exec<{ token_hash: string }>(
      "SELECT token_hash FROM machine_credential WHERE singleton = 1",
    ).toArray()[0];
    this.ctx.storage.sql.exec(
      "INSERT INTO machine_key (singleton, public_key) VALUES (1, ?) ON CONFLICT (singleton) DO UPDATE SET public_key = excluded.public_key",
      publicKey,
    );
    if (existing && constantTimeEqual(existing.token_hash, tokenHash)) return emptyResponse(204);
    if (existing) {
      // The id was claimed by a bearer that never proved the key: everything it set up goes.
      this.ctx.storage.sql.exec("UPDATE machine_credential SET token_hash = ? WHERE singleton = 1", tokenHash);
      this.ctx.storage.sql.exec("DELETE FROM pairing");
      this.ctx.storage.sql.exec("DELETE FROM device");
      this.ctx.storage.sql.exec("DELETE FROM socket_ticket");
      this.cachedMachineSocket = undefined;
      this.channelSockets.clear();
      for (const socket of this.ctx.getWebSockets()) {
        const current = this.readAttachment(socket);
        if (current) this.markEnded(socket, current);
        closeSocket(socket, 1008, "machine identity reclaimed");
      }
      return jsonResponse({ registered: true, reclaimed: true }, 201);
    }
    this.ctx.storage.sql.exec("INSERT INTO machine_credential (singleton, token_hash) VALUES (1, ?)", tokenHash);
    return jsonResponse({ registered: true }, 201);
  }

  private async authorizeMachine(request: Request): Promise<boolean> {
    const token = readBearer(request);
    if (!token) return false;
    const tokenHash = await sha256Hex(token);
    const row = this.ctx.storage.sql.exec<{ token_hash: string }>(
      "SELECT token_hash FROM machine_credential WHERE singleton = 1",
    ).toArray()[0];
    return !!row && constantTimeEqual(row.token_hash, tokenHash);
  }

  private async createPairing(request: Request): Promise<Response> {
    const parsed = await readJson<PairingRequest>(request);
    if (!parsed.ok) return parsed.response;
    const { channelId, secret, ttlSeconds } = parsed.value;
    if (!isHexId(channelId) || !isHexSecret(secret) || !Number.isInteger(ttlSeconds) ||
      ttlSeconds < 1 || ttlSeconds > MAX_PAIRING_TTL_SECONDS) {
      return jsonResponse({ error: "invalid_pairing" }, 400);
    }

    const secretHash = await sha256Hex(secret);
    const now = Date.now();
    this.ctx.storage.sql.exec("DELETE FROM pairing WHERE expires_at <= ?", now);
    const count = this.ctx.storage.sql.exec<{ total: number }>(
      "SELECT COUNT(*) AS total FROM pairing",
    ).toArray()[0]?.total ?? 0;
    if (count >= MAX_PENDING_PAIRINGS) {
      return jsonResponse({ error: "pairing_limit" }, 429);
    }

    const existing = this.ctx.storage.sql.exec<{ channel_id: string }>(
      "SELECT channel_id FROM pairing WHERE channel_id = ?",
      channelId,
    ).toArray()[0];
    if (existing) return jsonResponse({ error: "channel_already_exists" }, 409);
    this.ctx.storage.sql.exec(
      "INSERT INTO pairing (channel_id, secret_hash, expires_at) VALUES (?, ?, ?)",
      channelId,
      secretHash,
      now + ttlSeconds * 1000,
    );
    return jsonResponse({ expiresInSeconds: ttlSeconds }, 201);
  }

  private async registerDevice(request: Request, deviceId: string): Promise<Response> {
    if (!isHexId(deviceId)) {
      await discardBody(request);
      return jsonResponse({ error: "invalid_device_id" }, 400);
    }
    const parsed = await readJson<DeviceRequest>(request);
    if (!parsed.ok) return parsed.response;
    if (!isHexSecret(parsed.value.token)) return jsonResponse({ error: "invalid_device" }, 400);

    const tokenHash = await sha256Hex(parsed.value.token);
    const current = this.ctx.storage.sql.exec<DeviceRow>(
      "SELECT token_hash, revoked_at FROM device WHERE device_id = ?",
      deviceId,
    ).toArray()[0];
    if (current) {
      if (current.revoked_at !== null || current.token_hash === null) {
        return jsonResponse({ error: "device_revoked" }, 410);
      }
      return constantTimeEqual(current.token_hash, tokenHash)
        ? emptyResponse(204)
        : jsonResponse({ error: "device_already_registered" }, 409);
    }

    const duplicate = this.ctx.storage.sql.exec<{ device_id: string }>(
      "SELECT device_id FROM device WHERE token_hash = ? AND revoked_at IS NULL",
      tokenHash,
    ).toArray()[0];
    if (duplicate) return jsonResponse({ error: "credential_already_registered" }, 409);

    const count = this.ctx.storage.sql.exec<{ total: number }>(
      "SELECT COUNT(*) AS total FROM device WHERE revoked_at IS NULL",
    ).toArray()[0]?.total ?? 0;
    if (count >= MAX_ACTIVE_DEVICES) return jsonResponse({ error: "device_limit" }, 429);

    this.ctx.storage.sql.exec(
      "INSERT INTO device (device_id, token_hash, revoked_at) VALUES (?, ?, NULL)",
      deviceId,
      tokenHash,
    );
    return jsonResponse({ registered: true }, 201);
  }

  private revokeDevice(deviceId: string): Response {
    if (!isHexId(deviceId)) return jsonResponse({ error: "invalid_device_id" }, 400);
    const result = this.ctx.storage.sql.exec(
      "UPDATE device SET token_hash = NULL, revoked_at = ? WHERE device_id = ? AND revoked_at IS NULL",
      Date.now(),
      deviceId,
    );
    if (result.rowsWritten === 0) return jsonResponse({ error: "device_not_found" }, 404);

    this.ctx.storage.sql.exec("DELETE FROM socket_ticket WHERE device_id = ?", deviceId);
    this.channelSockets.delete(deviceId);
    for (const socket of this.ctx.getWebSockets(`device:${deviceId}`)) {
      const attachment = this.readAttachment(socket);
      if (attachment) this.markEnded(socket, attachment);
      closeSocket(socket, 1008, "device revoked");
    }
    return emptyResponse(204);
  }

  private async createSocketTicket(request: Request): Promise<Response> {
    await discardBody(request);
    const token = readBearer(request);
    if (!token) return jsonResponse({ error: "unauthorized" }, 401);
    const tokenHash = await sha256Hex(token);
    const machine = this.ctx.storage.sql.exec<{ token_hash: string }>(
      "SELECT token_hash FROM machine_credential WHERE singleton = 1",
    ).toArray()[0];
    let role: "machine" | "device";
    let deviceId: string | null = null;
    if (machine && constantTimeEqual(machine.token_hash, tokenHash)) {
      role = "machine";
    } else {
      const device = this.ctx.storage.sql.exec<{ device_id: string }>(
      "SELECT device_id FROM device WHERE token_hash = ? AND revoked_at IS NULL",
      tokenHash,
      ).toArray()[0];
      if (!device) return jsonResponse({ error: "unauthorized" }, 401);
      role = "device";
      deviceId = device.device_id;
    }

    const rawTicket = randomHex(32);
    const ticketHash = await sha256Hex(rawTicket);
    const expiresAt = Date.now() + SOCKET_TICKET_TTL_SECONDS * 1000;
    this.ctx.storage.sql.exec("DELETE FROM socket_ticket WHERE expires_at <= ?", Date.now());
    const pendingCount = role === "machine"
      ? this.ctx.storage.sql.exec<{ total: number }>(
        "SELECT COUNT(*) AS total FROM socket_ticket WHERE role = 'machine'",
      ).toArray()[0]?.total ?? 0
      : this.ctx.storage.sql.exec<{ total: number }>(
        "SELECT COUNT(*) AS total FROM socket_ticket WHERE device_id = ?",
        deviceId,
      ).toArray()[0]?.total ?? 0;
    if (pendingCount >= MAX_PENDING_TICKETS_PER_PRINCIPAL) {
      return jsonResponse({ error: "ticket_limit" }, 429);
    }
    this.ctx.storage.sql.exec(
      "INSERT INTO socket_ticket (token_hash, role, device_id, expires_at) VALUES (?, ?, ?, ?)",
      ticketHash,
      role,
      deviceId,
      expiresAt,
    );
    return jsonResponse({ ticket: rawTicket, expiresInSeconds: SOCKET_TICKET_TTL_SECONDS }, 201);
  }

  private async connectPairing(request: Request, channelId: string): Promise<Response> {
    if (!isHexId(channelId)) return jsonResponse({ error: "invalid_channel_id" }, 400);
    if (!isWebSocketUpgrade(request)) return jsonResponse({ error: "websocket_required" }, 426);

    const secret = new URL(request.url).searchParams.get("secret");
    if (!secret || !isHexSecret(secret)) return jsonResponse({ error: "invalid_invitation" }, 401);
    const secretHash = await sha256Hex(secret);
    const row = this.ctx.storage.sql.exec<PairingRow>(
      "SELECT secret_hash, expires_at FROM pairing WHERE channel_id = ?",
      channelId,
    ).toArray()[0];
    if (!row || row.expires_at <= Date.now() || !constantTimeEqual(row.secret_hash, secretHash)) {
      return jsonResponse({ error: "invalid_invitation" }, 401);
    }
    if (!this.hasMachineSocket()) return jsonResponse({ error: "machine_offline" }, 503);

    return this.acceptConnection(request, { role: "pairing", channelId }, () => {
      this.ctx.storage.sql.exec("DELETE FROM pairing WHERE channel_id = ?", channelId);
    });
  }

  private async connectTicket(request: Request): Promise<Response> {
    if (!isWebSocketUpgrade(request)) return jsonResponse({ error: "websocket_required" }, 426);
    const rawTicket = new URL(request.url).searchParams.get("ticket");
    if (!rawTicket || !isHexSecret(rawTicket)) return jsonResponse({ error: "invalid_ticket" }, 401);
    const ticketHash = await sha256Hex(rawTicket);
    const ticket = this.ctx.storage.sql.exec<TicketRow>(
      "SELECT role, device_id, expires_at FROM socket_ticket WHERE token_hash = ?",
      ticketHash,
    ).toArray()[0];
    if (!ticket || ticket.expires_at <= Date.now()) {
      if (ticket) this.ctx.storage.sql.exec("DELETE FROM socket_ticket WHERE token_hash = ?", ticketHash);
      return jsonResponse({ error: "invalid_ticket" }, 401);
    }

    if (ticket.role === "machine") {
      return this.acceptConnection(request, { role: "machine" }, () => {
        this.ctx.storage.sql.exec("DELETE FROM socket_ticket WHERE token_hash = ?", ticketHash);
      });
    }

    if (!this.hasMachineSocket()) return jsonResponse({ error: "machine_offline" }, 503);
    if (!ticket.device_id) return jsonResponse({ error: "invalid_ticket" }, 401);
    const device = this.ctx.storage.sql.exec<{ token_hash: string | null; revoked_at: number | null }>(
      "SELECT token_hash, revoked_at FROM device WHERE device_id = ?",
      ticket.device_id,
    ).toArray()[0];
    if (!device || device.revoked_at !== null || device.token_hash === null) {
      this.ctx.storage.sql.exec("DELETE FROM socket_ticket WHERE token_hash = ?", ticketHash);
      return jsonResponse({ error: "device_revoked" }, 401);
    }

    return this.acceptConnection(request, {
      role: "device",
      deviceId: ticket.device_id,
      channelId: ticket.device_id,
    }, () => {
      this.ctx.storage.sql.exec("DELETE FROM socket_ticket WHERE token_hash = ?", ticketHash);
    });
  }

  private acceptConnection(
    request: Request,
    attachment: SocketAttachment,
    beforeAccept?: () => void,
  ): Response {
    if (attachment.role === "machine") {
      // Close every attached client and any previous machine socket so clients reconnect cleanly with a fresh handshake.
      this.closeAttachedClients();
      this.cachedMachineSocket = undefined;
      for (const socket of this.ctx.getWebSockets("machine")) {
        const current = this.readAttachment(socket);
        if (current) this.markEnded(socket, current);
        closeSocket(socket, 1012, "machine reconnected");
      }
    } else {
      const existing = attachment.channelId
        ? this.ctx.getWebSockets(`channel:${attachment.channelId}`).filter((socket) => {
          const current = this.readAttachment(socket);
          return current !== null && current.role !== "machine" && current.ended !== true;
        })
        : [];
      if (attachment.role === "pairing" && existing.length > 0) {
        return jsonResponse({ error: "channel_already_connected" }, 409);
      }
      const clientCount = this.ctx.getWebSockets("client").filter((socket) => {
        if (existing.includes(socket)) return false;
        const current = this.readAttachment(socket);
        return current !== null && current.ended !== true;
      }).length;
      if (clientCount >= MAX_CONNECTED_CLIENTS) {
        return jsonResponse({ error: "connection_limit" }, 429);
      }

      if (attachment.role === "device" && existing.length > 0) {
        for (const socket of existing) {
          const current = this.readAttachment(socket);
          if (current) this.markEnded(socket, current);
          closeSocket(socket, 1012, "device reconnected");
        }
      }

      if (attachment.role === "device" && attachment.deviceId) {
        const machine = this.activeMachineSocket();
        if (machine) this.sendFrame(machine, resetFrame(attachment.deviceId));
        if (!this.hasMachineSocket()) return jsonResponse({ error: "machine_offline" }, 503);
      }
    }

    beforeAccept?.();
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair) as [WebSocket, WebSocket];
    this.ctx.acceptWebSocket(server, socketTags(attachment));
    server.serializeAttachment(attachment);
    this.attachments.set(server, attachment);
    if (attachment.role === "machine") {
      this.cachedMachineSocket = server;
    } else if (attachment.channelId) {
      this.channelSockets.set(attachment.channelId, server);
    }
    return new Response(null, { status: 101, webSocket: client });
  }

  private hasMachineSocket(): boolean {
    return this.activeMachineSocket() !== undefined;
  }
}

function parseRoute(pathname: string): Route | null {
  const parts = pathname.split("/").filter(Boolean);
  if (parts.length < 3 || parts[0] !== "v1" || parts[1] !== "machines" || !isHexId(parts[2])) {
    return null;
  }
  if (parts.length === 4 && parts[3] === "register") {
    return { machineId: parts[2], action: "register" };
  }
  if (parts.length === 5 && parts[3] === "register" && parts[4] === "challenge") {
    return { machineId: parts[2], action: "register-challenge" };
  }
  if (parts.length === 4 && parts[3] === "pairings") {
    return { machineId: parts[2], action: "pairings" };
  }
  if (parts.length === 4 && parts[3] === "tickets") {
    return { machineId: parts[2], action: "tickets" };
  }
  if (parts.length === 4 && parts[3] === "connect") {
    return { machineId: parts[2], action: "connect" };
  }
  if (parts.length === 5 && parts[3] === "pair") {
    return { machineId: parts[2], action: "pairing", objectId: parts[4] };
  }
  if (parts.length === 5 && parts[3] === "devices") {
    return { machineId: parts[2], action: "devices", objectId: parts[4] };
  }
  return null;
}

function isAllowedOrigin(origin: string | null, env: Env): boolean {
  if (!origin) return false;
  const allowed = (env.ALLOWED_ORIGINS ?? "").split(",").map((item) => item.trim()).filter(Boolean);
  return allowed.includes(origin);
}

function isAuthorizedRegistration(request: Request, env: Env): boolean {
  const required = env.RELAY_ADMIN_TOKEN?.trim();
  if (!required) return true;
  const headerToken = request.headers.get("X-Relay-Admin-Token");
  if (headerToken !== null && constantTimeEqual(headerToken, required)) return true;
  const auth = request.headers.get("Authorization");
  if (auth !== null && auth.startsWith("Bearer ")) {
    return constantTimeEqual(auth.slice("Bearer ".length), required);
  }
  return false;
}

function socketTags(attachment: SocketAttachment): string[] {
  if (attachment.role === "machine") return ["machine"];
  const tags = ["client", attachment.role];
  if (attachment.channelId) tags.push(`channel:${attachment.channelId}`);
  if (attachment.deviceId) tags.push(`device:${attachment.deviceId}`);
  return tags;
}

function preflightResponse(request: Request, env: Env, origin: string | null): Response {
  if (!isAllowedOrigin(origin, env)) return jsonResponse({ error: "origin_not_allowed" }, 403);
  const method = request.headers.get("Access-Control-Request-Method");
  const headers = request.headers.get("Access-Control-Request-Headers")?.toLowerCase() ?? "";
  if (method !== "POST" || headers.split(/\s*,\s*/).some((header) =>
    header !== "authorization" && header !== "content-type")) {
    return jsonResponse({ error: "preflight_not_allowed" }, 403);
  }
  return new Response(null, {
    status: 204,
    headers: corsHeaders(origin!),
  });
}

function addCorsHeaders(response: Response, origin: string): Response {
  const headers = new Headers(response.headers);
  corsHeaders(origin).forEach((value, name) => headers.set(name, value));
  headers.set("Cache-Control", "no-store");
  return new Response(response.body, { status: response.status, headers });
}

function corsHeaders(origin: string): Headers {
  return new Headers({
    "Access-Control-Allow-Origin": origin,
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Access-Control-Allow-Headers": "Authorization, Content-Type",
    "Access-Control-Max-Age": "300",
    "Vary": "Origin",
  });
}

function rateLimited(retryAfterSeconds: number): Response {
  const response = jsonResponse({ error: "rate_limited", retryAfterSeconds }, 429);
  response.headers.set("Retry-After", String(retryAfterSeconds));
  return response;
}

function jsonResponse(value: unknown, status = 200): Response {
  return new Response(JSON.stringify(value), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}

function emptyResponse(status: number): Response {
  return new Response(null, { status, headers: { "Cache-Control": "no-store" } });
}

function readBearer(request: Request): string | null {
  const value = request.headers.get("Authorization");
  const match = value?.match(/^Bearer ([0-9a-f]{64})$/i);
  return match?.[1].toLowerCase() ?? null;
}

function isHexId(value: string): boolean {
  return HEX_16_BYTES.test(value);
}

function isHexSecret(value: string): boolean {
  return HEX_32_BYTES.test(value);
}

function isWebSocketUpgrade(request: Request): boolean {
  return request.headers.get("Upgrade")?.toLowerCase() === "websocket";
}

async function readJson<T>(request: Request): Promise<JsonRead<T> | JsonReadError> {
  const mediaType = (request.headers.get("Content-Type") ?? "").split(";", 1)[0].trim().toLowerCase();
  if (mediaType !== "application/json") {
    await discardBody(request);
    return { ok: false, response: jsonResponse({ error: "json_required" }, 415) };
  }
  if (!request.body) return { ok: false, response: jsonResponse({ error: "invalid_json" }, 400) };

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let length = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      length += value.byteLength;
      if (length > MAX_JSON_BYTES) {
        await reader.cancel();
        return { ok: false, response: jsonResponse({ error: "body_too_large" }, 413) };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, response: jsonResponse({ error: "invalid_json" }, 400) };
  }

  const bytes = new Uint8Array(length);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    const value: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes));
    if (typeof value !== "object" || value === null || Array.isArray(value)) {
      return { ok: false, response: jsonResponse({ error: "json_object_required" }, 400) };
    }
    return { ok: true, value: value as T };
  } catch {
    return { ok: false, response: jsonResponse({ error: "invalid_json" }, 400) };
  }
}

async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return bytesToHex(new Uint8Array(digest));
}

/** The proven-registration fields; null for a plain registration (no JSON body, or one without a proof); or an error. */
async function readProvenRegistration(request: Request): Promise<ProvenRegistration | null | Response> {
  if (!request.body) return null;
  if (!request.headers.get("Content-Type")) {
    await discardBody(request);
    return null;
  }
  const parsed = await readJson<ProvenRegistration>(request);
  if (!parsed.ok) return parsed.response;
  return parsed.value.proof === undefined ? null : parsed.value;
}

async function discardBody(request: Request): Promise<void> {
  if (!request.body) return;
  const reader = request.body.getReader();
  let length = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) return;
      length += value.byteLength;
      if (length > MAX_JSON_BYTES) {
        await reader.cancel();
        return;
      }
    }
  } catch {
    // A body that fails to arrive changes nothing.
  }
}

function hexToBytes(value: string): Uint8Array<ArrayBuffer> {
  const bytes = new Uint8Array(value.length / 2);
  for (let index = 0; index < bytes.length; index += 1) {
    bytes[index] = Number.parseInt(value.slice(index * 2, index * 2 + 2), 16);
  }
  return bytes;
}

function concatBytes(...parts: Uint8Array<ArrayBuffer>[]): Uint8Array<ArrayBuffer> {
  const result = new Uint8Array(parts.reduce((total, part) => total + part.byteLength, 0));
  let offset = 0;
  for (const part of parts) {
    result.set(part, offset);
    offset += part.byteLength;
  }
  return result;
}

/** X25519 of a PKCS #8 private key and a raw public key. */
export async function x25519(privatePkcs8: Uint8Array<ArrayBuffer>, publicRaw: Uint8Array<ArrayBuffer>): Promise<Uint8Array<ArrayBuffer>> {
  const ownKey = await crypto.subtle.importKey("pkcs8", privatePkcs8, { name: "X25519" }, false, ["deriveBits"]);
  const peerKey = await crypto.subtle.importKey("raw", publicRaw, { name: "X25519" }, false, []);
  const algorithm = { name: "X25519", public: peerKey } as unknown as SubtleCryptoDeriveKeyAlgorithm;
  return new Uint8Array(await crypto.subtle.deriveBits(algorithm, ownKey, 256));
}

/** The relay id a machine key gives: the first 16 bytes of SHA-256("exosuit-relay-id/1" + key), as hex. */
export async function relayIdOf(publicKey: Uint8Array<ArrayBuffer>): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", concatBytes(new TextEncoder().encode(RELAY_ID_CONTEXT), publicKey));
  return bytesToHex(new Uint8Array(digest).subarray(0, 16));
}

/** HMAC-SHA256 keyed with the X25519 secret over the context, relay id, challenge key and SHA-256 of the bearer. */
export async function registrationProof(
  shared: Uint8Array<ArrayBuffer>,
  relayId: string,
  challenge: Uint8Array<ArrayBuffer>,
  token: string,
): Promise<string> {
  const tokenDigest = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)));
  const key = await crypto.subtle.importKey("raw", shared, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const message = concatBytes(new TextEncoder().encode(PROOF_CONTEXT), hexToBytes(relayId), challenge, tokenDigest);
  return bytesToHex(new Uint8Array(await crypto.subtle.sign("HMAC", key, message)));
}

function constantTimeEqual(left: string, right: string): boolean {
  const maxLength = Math.max(left.length, right.length);
  let difference = left.length ^ right.length;
  for (let index = 0; index < maxLength; index += 1) {
    difference |= (left.charCodeAt(index) || 0) ^ (right.charCodeAt(index) || 0);
  }
  return difference === 0;
}

function randomHex(bytes: number): string {
  const random = new Uint8Array(bytes);
  crypto.getRandomValues(random);
  return bytesToHex(random);
}

const HEX_BYTES: readonly string[] = Array.from(
  { length: 256 },
  (_, value) => value.toString(16).padStart(2, "0"),
);

function bytesToHex(bytes: Uint8Array, start = 0, end = bytes.length): string {
  let result = "";
  for (let index = start; index < end; index += 1) result += HEX_BYTES[bytes[index]];
  return result;
}

function closeSocket(socket: WebSocket, code: number, reason: string): void {
  try {
    socket.close(code, reason);
  } catch {
    // The peer may have disconnected between enumeration and close.
  }
}

function resetFrame(channelId: string): Uint8Array {
  const frame = new Uint8Array(17);
  frame[0] = RESET_ENVELOPE;
  for (let index = 0; index < 16; index += 1)
    frame[index + 1] = Number.parseInt(channelId.slice(index * 2, index * 2 + 2), 16);
  return frame;
}

export default worker;
