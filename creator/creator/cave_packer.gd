class_name CavePacker
extends RefCounted
## Writes one .cave file from a project, the same as pipeline/package_cave.py does (a zip, or the
## password-protected layout described in cave_crypto.gd). In GDScript, so it works without the converter.
##
## Only the files named here go in: never the scan, its cleaned copy, logs, or creator.json.

const KDF_ITERATIONS := 600_000
const BLOCK := 8 << 20
## The engine's ZIP writer makes a broken file above 4 GB, and a password-protected cave is put together in memory.
const MAX_BYTES := 4_000_000_000
const MAX_LOCKED_BYTES := 2_000_000_000
const FULL := "The file could not be written. Is the disk full?"
## Keys that could tell where the scan was kept or where the cave lies in the real world. The pipeline
## does not write them into cave.json; this is for files somebody edited by hand.
const PRIVATE := ["folder", "scan", "source_file", "source_path", "input", "raw", "centre", "center", "origin", "offset",
		"crs", "srs", "epsg", "wkt", "latitude", "longitude"]


## Returns "" or what went wrong. progress: "done"/"total" (bytes) and "cancel".
static func pack(p: CaveProject, to: String, password: String, progress: Dictionary) -> String:
	var meta := public_meta(p.meta)
	var files := contents(p, meta)
	var total := 0
	for f in files:
		if f[1] is String and not FileAccess.file_exists(f[1]):
			return "%s is missing from the project." % f[0]
		total += FileAccess.get_size(f[1]) if f[1] is String else f[1].size()
	if total > (MAX_LOCKED_BYTES if password != "" else MAX_BYTES):
		return "This cave is %s, and the most that can be saved %s is %s." % [CaveLibrary.human_size(total),
				"with a password" if password != "" else "here", CaveLibrary.human_size(MAX_LOCKED_BYTES if password != "" else MAX_BYTES)]
	progress["total"] = total * (2 if password != "" else 1)
	progress["done"] = 0
	var part := to + ".part"
	var err := _locked(files, meta, part, password, progress) if password != "" else _zip(files, part, progress)
	if err == "":
		err = _check(part, meta, files, password)
	if err == "" and DirAccess.rename_absolute(part, to) != OK:
		err = "The file could not be saved there. Is the old one open in another program?"
	if err != "":
		DirAccess.remove_absolute(part)
	return err


static func public_meta(m: Dictionary) -> Dictionary:
	var out := {}
	for k in CaveProject.clean(m):
		if not str(k).to_lower() in PRIVATE:
			out[k] = m[k]
	out["version"] = int(m.get("version", 1))
	return out


## [[name inside, path or bytes], ...]
static func contents(p: CaveProject, meta: Dictionary) -> Array:
	var out := [["cave.json", JSON.stringify(meta, "  ", false, true).to_utf8_buffer()]]
	if str(meta.get("format", "")) == "tiles-v1":
		for f in ["game/tiles.json", "game/tiles.bin"]:
			out.append([f, p.folder.path_join(f)])
	else:
		var model := str(meta.get("model", "game/cave.glb"))
		out.append([model, p.folder.path_join(model)])
	var thumb := str(meta.get("thumbnail", "thumb.png"))
	if FileAccess.file_exists(p.folder.path_join(thumb)):
		out.append([thumb, p.folder.path_join(thumb)])
	var old := p.folder.path_join("CREDITS.txt")
	out.append(["CREDITS.txt", credits(meta, FileAccess.get_file_as_string(old) if FileAccess.file_exists(old) else "").to_utf8_buffer()])
	var d := DirAccess.open(p.folder.path_join("licence"))
	for f in d.get_files() if d else PackedStringArray():
		out.append(["licence/" + f, p.folder.path_join("licence").path_join(f)])
	return out


## The credits text. What was written below the usual four lines of an opened cave is kept.
static func credits(meta: Dictionary, old: String) -> String:
	var text := "%s\nScan: %s\nLicence: %s\nSource: %s\n" % [meta.get("name", ""), meta.get("credit", "unknown"),
			meta.get("license", "unknown"), meta.get("source_url", "")]
	var lines := old.replace("\r", "").split("\n")
	if lines.size() > 4 and lines[1].begins_with("Scan:") and lines[3].begins_with("Source:"):
		var rest := "\n".join(lines.slice(4)).strip_edges()
		if rest != "":
			text += "\n" + rest + "\n"
	return text


static func _zip(files: Array, to: String, progress: Dictionary) -> String:
	var z := ZIPPacker.new()
	if z.open(to) != OK:
		return "The file could not be written there. Pick another folder."
	for f in files:
		z.compression_level = 0 if f[0].ends_with(".bin") else 1       # tiles are compressed already
		if z.start_file(f[0]) != OK:
			return FULL
		var err := ""
		if f[1] is PackedByteArray:
			err = "" if z.write_file(f[1]) == OK else FULL
			progress["done"] += f[1].size()
		else:
			var from := FileAccess.open(f[1], FileAccess.READ)
			if from == null:
				err = "%s could not be read." % f[0]
			while err == "" and from.get_position() < from.get_length():
				var b := from.get_buffer(mini(BLOCK, from.get_length() - from.get_position()))
				progress["done"] += b.size()
				err = "Cancelled." if progress.get("cancel", false) else ("" if z.write_file(b) == OK else FULL)
		z.close_file()
		if err != "":
			z.close()
			return err
	return "" if z.close() == OK else FULL


static func _u(n: int, bytes: int) -> PackedByteArray:
	var b := PackedByteArray()
	b.resize(8)
	b.encode_u64(0, n)
	return b.slice(0, bytes)


static func _locked(files: Array, meta: Dictionary, to: String, password: String, progress: Dictionary) -> String:
	# inner pack
	var plain := "CPK1".to_ascii_buffer()
	plain.append_array(_u(files.size(), 4))
	for f in files:
		var data: PackedByteArray = f[1] if f[1] is PackedByteArray else FileAccess.get_file_as_bytes(f[1])
		var small := data.compress(FileAccess.COMPRESSION_DEFLATE)
		if small.size() >= data.size() or small.is_empty():
			small = data
		var name: PackedByteArray = f[0].to_utf8_buffer()
		plain.append_array(_u(name.size(), 2))
		plain.append_array(name)
		plain.append_array(_u(data.size(), 8))
		plain.append_array(_u(small.size(), 8))
		plain.append_array(small)
		progress["done"] += data.size()
		if progress.get("cancel", false):
			return "Cancelled."
	var pad := 16 - plain.size() % 16
	for i in pad:
		plain.append(pad)
	# keys, and the header anyone can read
	var random := Crypto.new()
	var salt := random.generate_random_bytes(16)
	var iv := random.generate_random_bytes(16)
	var public := {}
	for k in ["id", "name", "credit", "license", "source_url"]:
		public[k] = str(meta.get(k, ""))
	public["version"] = meta["version"]
	public["triangle_count"] = meta.get("triangle_count", 0)
	public["password_required"] = true
	public["lock"] = {"kdf": "pbkdf2-sha256", "iterations": KDF_ITERATIONS, "salt": salt.hex_encode(),
			"cipher": "aes-256-cbc", "iv": iv.hex_encode()}
	var master := CaveCrypto.master_key(public, password)
	var pub := JSON.stringify(public).to_utf8_buffer()
	var head := CaveCrypto.MAGIC.to_ascii_buffer()
	head.append_array(PackedByteArray([1, CaveCrypto.FLAG_ENCRYPTED]))
	head.append_array(_u(pub.size(), 4))
	head.append_array(pub)
	var f := FileAccess.open(to, FileAccess.WRITE)
	if f == null:
		return "The file could not be written there. Pick another folder."
	var mac := HMACContext.new()
	mac.start(HashingContext.HASH_SHA256, CaveCrypto.hmac_sha256(master, "cave-mac".to_utf8_buffer()))
	mac.update(head)
	var ok := f.store_buffer(head)
	var aes := AESContext.new()
	aes.start(AESContext.MODE_CBC_ENCRYPT, CaveCrypto.hmac_sha256(master, "cave-enc".to_utf8_buffer()), iv)
	var half: int = progress["total"] / 2
	for at in range(0, plain.size(), BLOCK):
		if progress.get("cancel", false):
			return "Cancelled."
		var b := aes.update(plain.slice(at, mini(at + BLOCK, plain.size())))
		mac.update(b)
		ok = ok and f.store_buffer(b)
		progress["done"] = half + int(float(at) / plain.size() * half)
	aes.finish()
	ok = ok and f.store_buffer(mac.finish())
	f.close()
	return "" if ok else FULL


## Open what was written, the way the game would.
static func _check(path: String, meta: Dictionary, files: Array, password: String) -> String:
	const BROKEN := "The file came out wrong and was not kept. Please try again."
	if password != "":
		return "" if CaveCrypto.read_public(path).get("id", "") == meta["id"] else BROKEN
	var z := CaveZip.new()
	if not z.open(path):
		return BROKEN
	var inside := z.files
	var m = JSON.parse_string(z.read("cave.json").get_string_from_utf8())
	z.close()
	var complete := files.all(func(f): return f[0] in inside)
	return "" if complete and m is Dictionary and m.get("id") == meta["id"] else BROKEN
