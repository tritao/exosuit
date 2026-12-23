package workspace.transport;

import haxe.crypto.Sha256;
import haxe.io.Bytes;
import std.crypto.Hmac;
import std.encoding.Hex;

/**
	Values derived from a machine's Noise static public key (32 bytes). exohost, the phone and the relay Worker
	(`relay/worker/src/index.ts`) compute the same ones; `docs/mobile/relay-identity.md` describes them.

	- `fingerprint`: what an invitation carries (`#mk=` in its URL) so the phone can check, after the handshake, that it
	  reached the machine that made the invitation. The first 16 bytes of SHA-256(key), as 32 hex digits.
	- `relayId`: the id a machine takes on a relay. The first 16 bytes of SHA-256("exosuit-relay-id/1" + key), as 32 hex
	  digits, so a relay can check that a registration comes from the key's holder (`registrationProof`).
	- `registrationProof`: HMAC-SHA256, keyed with the X25519 secret the machine's key shares with the relay's one-use
	  challenge key, over "exosuit-relay-register/1", the relay id, the challenge key and SHA-256 of the bearer being
	  registered. Only the holder of the machine's private key can make it, and it is bound to that bearer.
**/
class MachineKeys {
	public static inline final RELAY_ID_CONTEXT = "exosuit-relay-id/1";
	public static inline final PROOF_CONTEXT = "exosuit-relay-register/1";
	/** What an invitation URL puts before the fingerprint. */
	public static inline final URL_FRAGMENT = "#mk=";

	public static function fingerprint(publicKey:Bytes):String {
		requireKey(publicKey);
		return hex(Sha256.make(publicKey), 16);
	}

	public static function relayId(publicKey:Bytes):String {
		requireKey(publicKey);
		return hex(Sha256.make(concat([Bytes.ofString(RELAY_ID_CONTEXT), publicKey])), 16);
	}

	/** Whether `relayId` was derived from this key (relays set up before ids were derived keep the catalog id, which was not). */
	public static function derived(relayId:String, publicKey:Bytes):Bool
		return publicKey != null && publicKey.length == 32 && relayId != null
			&& Hmac.constantTimeEquals(Bytes.ofString(relayId), Bytes.ofString(MachineKeys.relayId(publicKey)));

	/** True for 32 lowercase hex digits, the shape of a fingerprint. */
	public static function isFingerprint(value:Null<String>):Bool
		return value != null && ~/^[0-9a-f]{32}$/.match(value);

	/** `shared` is the X25519 result of the machine's private key and the challenge key; `machineToken` the bearer (64 hex digits). */
	public static function registrationProof(shared:Bytes, relayId:String, challenge:Bytes, machineToken:String):String {
		if (shared == null || shared.length != 32 || challenge == null || challenge.length != 32 || !~/^[0-9a-f]{32}$/.match(relayId))
			throw "Invalid relay registration proof input";
		var message = concat([Bytes.ofString(PROOF_CONTEXT), fromHex(relayId), challenge, Sha256.make(Bytes.ofString(machineToken))]);
		return hex(hmacSha256(shared, message), 32);
	}

	/** HMAC-SHA256 (RFC 2104) for a key of at most one block. */
	public static function hmacSha256(key:Bytes, message:Bytes):Bytes {
		if (key == null || key.length > 64)
			throw "Invalid HMAC key";
		return Hmac.sha256(key, message);
	}

	public static function hex(bytes:Bytes, length:Int):String {
		if (length <= 0)
			return "";
		return Hex.encode(length == bytes.length ? bytes : Bytes.view(bytes, 0, length));
	}

	public static function fromHex(value:String):Bytes {
		if (value == null || !~/^[0-9a-f]*$/.match(value))
			throw "invalid_hex_bytes";
		return switch Hex.decode(value) {
			case Ok(bytes): bytes;
			case Err(_): throw "invalid_hex_bytes";
		};
	}

	static function requireKey(publicKey:Bytes):Void {
		if (publicKey == null || publicKey.length != 32)
			throw "A machine key is 32 bytes";
	}

	static function concat(parts:Array<Bytes>):Bytes {
		var total = 0;
		for (part in parts)
			total += part.length;
		var result = Bytes.alloc(total);
		var at = 0;
		for (part in parts) {
			result.blit(at, part, 0, part.length);
			at += part.length;
		}
		return result;
	}
}
