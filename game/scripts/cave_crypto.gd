class_name CaveCrypto
extends RefCounted
## Password-protected .cave files.
##
## Layout (all numbers little-endian):
##   "CAVE"  magic (4 bytes)
##   u8      format version (1)
##   u8      flags (bit 0: encrypted)
##   u32     length of the public header
##   ...     public header: UTF-8 JSON with id, name, credit, licence, version and
##           "lock": {kdf, iterations, salt, iv} (+ optional "thumb_png" base64)
##   ...     payload: AES-256-CBC (PKCS#7) of the inner pack
##   32 B    HMAC-SHA256 over everything before it (encrypt-then-MAC)
## Keys: master = PBKDF2-HMAC-SHA256(password, salt, iterations, 32 bytes);
##       enc = HMAC(master, "cave-enc"), mac = HMAC(master, "cave-mac").
## Inner pack: "CPK1", u32 count, then per file: u16 name length, name,
##       u64 original size, u64 stored size, deflate-compressed bytes.
##
## Note: this keeps a cave private from people without the password. Anyone who has
## the password can of course see (and with effort extract) the cave.

const MAGIC := "CAVE"
const FLAG_ENCRYPTED := 1


static func hmac_sha256(key: PackedByteArray, msg: PackedByteArray) -> PackedByteArray:
	var h := HMACContext.new()
	h.start(HashingContext.HASH_SHA256, key)
	h.update(msg)
	return h.finish()


## PBKDF2-HMAC-SHA256 producing 32 bytes (one block).
static func pbkdf2_sha256(password: PackedByteArray, salt: PackedByteArray, iterations: int) -> PackedByteArray:
	var block := salt.duplicate()
	block.append_array(PackedByteArray([0, 0, 0, 1]))
	var u := hmac_sha256(password, block)
	var out := u.duplicate()
	# XOR as 4 x 64-bit words for speed.
	var acc := [out.decode_s64(0), out.decode_s64(8), out.decode_s64(16), out.decode_s64(24)]
	var h := HMACContext.new()
	for i in range(1, iterations):
		h.start(HashingContext.HASH_SHA256, password)
		h.update(u)
		u = h.finish()
		acc[0] ^= u.decode_s64(0)
		acc[1] ^= u.decode_s64(8)
		acc[2] ^= u.decode_s64(16)
		acc[3] ^= u.decode_s64(24)
	for k in 4:
		out.encode_s64(k * 8, acc[k])
	return out


## True if this file starts with the CAVE header (an encrypted pack).
static func is_locked_file(path: String) -> bool:
	var f := FileAccess.open(path, FileAccess.READ)
	return f != null and f.get_length() > 10 and f.get_buffer(4).get_string_from_ascii() == MAGIC


## Read the public header of a locked .cave. Returns {} if it is not one.
static func read_public(path: String) -> Dictionary:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null or f.get_length() < 10 or f.get_buffer(4).get_string_from_ascii() != MAGIC:
		return {}
	var version := f.get_8()
	var flags := f.get_8()
	var n := f.get_32()
	if version != 1 or n > 16_000_000 or 10 + n + 32 > f.get_length():
		return {}
	var pub = JSON.parse_string(f.get_buffer(n).get_string_from_utf8())
	if typeof(pub) != TYPE_DICTIONARY or typeof(pub.get("lock")) != TYPE_DICTIONARY:
		return {}
	pub["_flags"] = flags
	pub["_payload_offset"] = 10 + n
	pub["_payload_size"] = f.get_length() - 10 - n - 32
	return pub


## Work out the master key from a password (about a second on purpose).
static func master_key(pub: Dictionary, password: String) -> PackedByteArray:
	var lock: Dictionary = pub["lock"]
	return pbkdf2_sha256(password.to_utf8_buffer(), str(lock["salt"]).hex_decode(), int(lock["iterations"]))


## Check and decrypt a locked .cave in memory. progress: Dictionary with "done"/"total".
## Returns {"error": "", "files": {name: PackedByteArray}}. Nothing is written to disk.
static func unlock(path: String, pub: Dictionary, master: PackedByteArray, progress := {}) -> Dictionary:
	var enc_key := hmac_sha256(master, "cave-enc".to_utf8_buffer())
	var mac_key := hmac_sha256(master, "cave-mac".to_utf8_buffer())
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return {"error": "file not found"}
	var off: int = pub["_payload_offset"]
	var size: int = pub["_payload_size"]
	if size <= 0 or size % 16 != 0:
		return {"error": "wrong password or damaged file"}
	var total := off + size
	progress["total"] = total * 2
	# 1) check the HMAC over header + payload before decrypting anything
	var mac := HMACContext.new()
	mac.start(HashingContext.HASH_SHA256, mac_key)
	f.seek(0)
	while f.get_position() < total:
		mac.update(f.get_buffer(mini(8 << 20, total - f.get_position())))
		progress["done"] = f.get_position()
	var expected := f.get_buffer(32)
	if mac.finish() != expected:
		return {"error": "wrong password or damaged file"}
	# 2) decrypt
	var aes := AESContext.new()
	aes.start(AESContext.MODE_CBC_DECRYPT, enc_key, str(pub["lock"]["iv"]).hex_decode())
	var parts: Array[PackedByteArray] = []
	f.seek(off)
	while f.get_position() < total:
		parts.append(aes.update(f.get_buffer(mini(8 << 20, total - f.get_position()))))
		progress["done"] = total + f.get_position()
	aes.finish()
	var plain := PackedByteArray()
	for p in parts:
		plain.append_array(p)
	parts.clear()
	var pad := plain[plain.size() - 1] if plain.size() > 0 else 0
	if pad < 1 or pad > 16:
		return {"error": "wrong password or damaged file"}
	plain.resize(plain.size() - pad)
	return _read_inner(plain)


static func _read_inner(b: PackedByteArray) -> Dictionary:
	if b.size() < 8 or b.slice(0, 4).get_string_from_ascii() != "CPK1":
		return {"error": "damaged file (bad inner pack)"}
	var count := b.decode_u32(4)
	var pos := 8
	var files := {}
	for i in count:
		if pos + 2 > b.size():
			return {"error": "damaged file"}
		var nl := b.decode_u16(pos)
		var name := b.slice(pos + 2, pos + 2 + nl).get_string_from_utf8()
		pos += 2 + nl
		var orig := b.decode_u64(pos)
		var stored := b.decode_u64(pos + 8)
		pos += 16
		if pos + stored > b.size():
			return {"error": "damaged file"}
		var data := b.slice(pos, pos + stored)
		pos += stored
		if stored != orig:
			data = data.decompress(orig, FileAccess.COMPRESSION_DEFLATE)
			if data.size() != orig:
				return {"error": "damaged file (could not unpack %s)" % name}
		files[name] = data
	return {"error": "", "files": files}
