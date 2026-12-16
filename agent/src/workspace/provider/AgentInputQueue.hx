package workspace.provider;

import haxe.crypto.Sha256;
import haxe.io.Bytes;
import std.wire.MessagePack;
import workspace.service.WorkspaceAgentProtocol;

/**
 * Bounded durable outbox for queued follow-ups and mid-turn steering across agent providers.
 * Stores receipts on `AgentRecord` (`inputSerial`, `inputMessages`, `queuePaused`) using
 * monotonic idempotency tokens so daemon restarts pause pending follow-ups without silent replay.
 */
class AgentInputQueue {
	public static inline final MAX_PENDING:Int = 8;
	public static inline final MAX_BYTES:Int = 4096;
	public static inline final MAX_RECEIPTS:Int = 16;
	public static inline final MAX_RECORD_BYTES:Int = 16000;

	final record:AgentRecord;
	final tokenPrefix:String;
	public final messages:Array<AgentInputMessage>;

	public function new(record:AgentRecord, tokenPrefix:String = "agent") {
		this.record = record;
		this.tokenPrefix = tokenPrefix;
		var initialSerial = record.inputSerial;
		if (initialSerial == null || initialSerial < 0) {
			record.inputSerial = 0;
		}
		var existing = record.inputMessages;
		if (existing == null) {
			existing = [];
			record.inputMessages = existing;
		}
		var cleaned:Array<AgentInputMessage> = [];
		var seen:Map<String, Bool> = [];
		var totalBytes = 0;
		var activeCount = 0;
		for (m in existing) {
			if (cleaned.length >= MAX_RECEIPTS) break;
			if (m == null || m.id == null || m.id.length == 0 || m.id.length > 128 || seen.exists(m.id)) continue;
			if (m.fingerprint == null || m.fingerprint.length != 64) continue;
			if (m.kind != "queue" && m.kind != "steer") continue;
			if (!validState(m.state) || m.text == null || !validImages(m.imageIds)) continue;
			var msgBytes = Bytes.ofString(m.text).length;
			if (totalBytes + msgBytes > MAX_BYTES) continue;
			var isPending = !isTerminal(m.state);
			if (isPending && activeCount >= MAX_PENDING) continue;
			if (m.state == "sending" || m.state == "steering") {
				m.state = "uncertain";
				m.error = null;
			}
			var err = m.error;
			if (err != null && err.length > 256) m.error = err.substr(0, 256);
			seen.set(m.id, true);
			totalBytes += msgBytes;
			if (isPending) activeCount++;
			cleaned.push(m);
		}
		record.inputMessages = cleaned;
		messages = cleaned;
		// Reconnecting a process is not authorization to replay unsent work automatically.
		if (pending().length > 0) record.queuePaused = true;
	}

	static function validState(v:String):Bool
		return v == "queued" || v == "sending" || v == "steering" || v == "sent"
			|| v == "handled" || v == "cancelled" || v == "uncertain" || v == "rejected";

	static function isTerminal(state:String):Bool
		return state == "sent" || state == "handled" || state == "cancelled";

	static function validImages(ids:Null<Array<String>>):Bool {
		if (ids == null) return true;
		if (ids.length > 2) return false;
		var seen:Map<String, Bool> = [];
		for (id in ids) {
			if (id == null || id.length < 24 || id.length > 256 || !~/^[A-Za-z0-9_-]+$/.match(id) || seen.exists(id))
				return false;
			seen.set(id, true);
		}
		return true;
	}

	public function token():String {
		var rawSerial = record.inputSerial;
		var serial:Int = rawSerial == null ? 0 : rawSerial;
		return tokenPrefix + "-input-" + Sha256.encode(record.id).substr(0, 16) + "-" + Std.string(serial);
	}

	public static function fingerprint(kind:String, text:String, ?ids:Array<String>):String
		return ids == null || ids.length == 0
			? Sha256.encode(kind + "\n" + text)
			: Sha256.encode(kind + "\n" + text + "\n" + haxe.Json.stringify(ids));

	public function find(id:Null<String>):Null<AgentInputMessage> {
		if (id != null) {
			for (m in messages) if (m.id == id) return m;
		}
		return null;
	}

	public function pending():Array<AgentInputMessage>
		return [for (m in messages) if (!isTerminal(m.state)) m];

	public function pendingCopies():Array<AgentInputMessage> {
		var out:Array<AgentInputMessage> = [];
		for (m in messages) {
			if (isTerminal(m.state)) continue;
			var imgs = m.imageIds;
			out.push({
				id: m.id,
				kind: m.kind,
				text: m.text,
				fingerprint: m.fingerprint,
				state: m.state,
				error: m.error,
				imageIds: imgs == null ? null : imgs.copy()
			});
		}
		return out;
	}

	public function next():Null<AgentInputMessage> {
		for (m in messages) if (m.state == "queued") return m;
		return null;
	}

	public function hasActiveDelivery():Bool {
		for (m in messages) if (m.state == "sending" || m.state == "steering") return true;
		return false;
	}

	public function hasHeldImages():Bool {
		for (m in messages) {
			var imgs = m.imageIds;
			if (!isTerminal(m.state) && imgs != null && imgs.length > 0) return true;
		}
		return false;
	}

	public function canAdd(text:String, kind:String = "queue", ?ids:Array<String>):Bool {
		if (!validImages(ids)) return false;
		var bytes = Bytes.ofString(text).length;
		var count = 0;
		for (m in messages) {
			bytes += Bytes.ofString(m.text).length;
			if (!isTerminal(m.state)) count++;
		}
		var rawSerial = record.inputSerial;
		var serial:Int = rawSerial == null ? 0 : rawSerial;
		if (bytes > MAX_BYTES || count >= MAX_PENDING || serial >= 2147483647) return false;
		var candidate = messages.copy();
		if (candidate.length >= MAX_RECEIPTS) {
			for (m in candidate) if (isTerminal(m.state)) {
				candidate.remove(m);
				break;
			}
		}
		if (candidate.length >= MAX_RECEIPTS) return false;
		candidate.push({
			id: token(),
			kind: kind,
			text: text,
			fingerprint: fingerprint(kind, text, ids),
			state: kind == "queue" ? "queued" : "sending",
			imageIds: ids == null ? null : ids.copy()
		});
		var savedReplay = record.replay;
		var savedMessages = record.inputMessages;
		record.replay = [];
		record.inputMessages = candidate;
		var size = MessagePack.encode(record).length;
		record.replay = savedReplay;
		record.inputMessages = savedMessages;
		return size <= MAX_RECORD_BYTES;
	}

	public function add(id:String, kind:String, text:String, ?ids:Array<String>, ?initialState:String):AgentInputMessage {
		if (id != token() || !canAdd(text, kind, ids)) throw "Agent input token or limit changed";
		if (messages.length >= MAX_RECEIPTS) {
			for (m in messages) if (isTerminal(m.state)) {
				messages.remove(m);
				break;
			}
		}
		var state = initialState != null ? initialState : (kind == "queue" ? "queued" : "sending");
		var m:AgentInputMessage = {
			id: id,
			kind: kind,
			text: text,
			fingerprint: fingerprint(kind, text, ids),
			state: state,
			imageIds: ids == null ? null : ids.copy()
		};
		messages.push(m);
		var rawSerial = record.inputSerial;
		var serial:Int = rawSerial == null ? 0 : rawSerial;
		record.inputSerial = serial + 1;
		return m;
	}

	public function requeue(m:AgentInputMessage):Void {
		m.state = "queued";
		m.error = null;
	}

	public function rollback(m:AgentInputMessage):Void {
		if (messages.remove(m)) {
			var rawSerial = record.inputSerial;
			var serial:Int = rawSerial == null ? 0 : rawSerial;
			if (serial > 0) record.inputSerial = serial - 1;
		}
	}

	public function clearPauseIfEmpty():Void {
		if (pending().length == 0) record.queuePaused = false;
	}

	public function finish(m:AgentInputMessage, state:String, ?error:String):Void {
		m.state = state;
		m.error = error == null ? null : error.substr(0, 256);
		if (isTerminal(state)) {
			m.text = "";
			m.imageIds = null;
		}
	}

	public function pause():Void {
		for (m in messages) {
			if (m.state == "sending" || m.state == "steering") finish(m, "uncertain");
		}
		if (pending().length > 0) record.queuePaused = true;
	}
}
