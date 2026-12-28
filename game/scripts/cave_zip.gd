class_name CaveZip
extends RefCounted
## Reads .cave files (ordinary ZIPs) of any size, a few megabytes at a time.
##
## Godot's own ZIPReader cannot open a ZIP above 4 GB, cannot read a file inside one above 2 GB, and holds
## each file in memory whole. Big caves are bigger than all three.

const BLOCK := 4 << 20
const MAX_DIRECTORY := 16 << 20        ## the ZIP's table of contents
const DAMAGED := "this cave file is damaged"
const FULL := "could not write the cave (disk full?)"

## name -> {"size", "packed", "method", "crc", "at": where its header begins}. Empty if this is not a ZIP we can read.
var files := {}
var _f: FileAccess


func open(path: String) -> bool:
	files = {}
	_f = FileAccess.open(path, FileAccess.READ)
	if _f == null:
		return false
	var length := _f.get_length()
	# the end record: the last thing in the file, apart from an optional comment
	var tail_at := maxi(length - 65557, 0)
	_f.seek(tail_at)
	var tail := _f.get_buffer(length - tail_at)
	var e := tail.size() - 22
	while e >= 0 and tail.decode_u32(e) != 0x06054b50:
		e -= 1
	if e < 0:
		return false
	var count := tail.decode_u16(e + 10)
	var bytes := tail.decode_u32(e + 12)
	var at := tail.decode_u32(e + 16)
	if count == 0xFFFF or bytes == 0xFFFFFFFF or at == 0xFFFFFFFF:      # ZIP64: the real numbers are in a record before it
		if e < 20 or tail.decode_u32(e - 20) != 0x07064b50:
			return false
		var at64 := tail.decode_s64(e - 12)
		if at64 < 0 or at64 > length - 56:
			return false
		_f.seek(at64)
		var r := _f.get_buffer(56)
		if r.decode_u32(0) != 0x06064b50:
			return false
		count = r.decode_s64(32)
		bytes = r.decode_s64(40)
		at = r.decode_s64(48)
	if count < 1 or bytes < 46 or bytes > MAX_DIRECTORY or at < 0 or at > length - bytes:
		return false
	_f.seek(at)
	var d := _f.get_buffer(bytes)
	var p := 0
	for i in count:
		if p + 46 > d.size() or d.decode_u32(p) != 0x02014b50:
			return _bad()
		var n := d.decode_u16(p + 28)
		var extra := d.decode_u16(p + 30)
		var next := p + 46 + n + extra + d.decode_u16(p + 32)
		if next > d.size():
			return _bad()
		var info := {"method": d.decode_u16(p + 10) if d.decode_u16(p + 8) & 1 == 0 else -1, "crc": d.decode_u32(p + 16),
				"packed": d.decode_u32(p + 20), "size": d.decode_u32(p + 24), "at": d.decode_u32(p + 42)}
		var q := p + 46 + n
		while q + 4 <= p + 46 + n + extra:
			var end := q + 4 + d.decode_u16(q + 2)
			if end > p + 46 + n + extra:
				return _bad()
			if d.decode_u16(q) == 1:                                    # ZIP64: holds only the numbers that did not fit
				var v := q + 4
				for k in ["size", "packed", "at"]:
					if info[k] == 0xFFFFFFFF:
						if v + 8 > end:
							return _bad()
						info[k] = d.decode_s64(v)
						v += 8
			q = end
		if info["size"] < 0 or info["packed"] < 0 or info["at"] < 0 or info["packed"] > length or info["at"] > length - info["packed"]:
			return _bad()
		files[d.slice(p + 46, p + 46 + n).get_string_from_utf8()] = info
		p = next
	return true


func _bad() -> bool:
	files = {}
	return false


func close() -> void:
	_f = null


## A small file, whole. Empty when it is damaged or bigger than most.
func read(name: String, most := 16 << 20) -> PackedByteArray:
	var got: Array[PackedByteArray] = [PackedByteArray()]
	if files[name]["size"] > most:
		return got[0]
	var err := _each(files[name], func(b: PackedByteArray) -> bool:
		got[0].append_array(b)
		return true, {})
	return got[0] if err == "" else PackedByteArray()


## Unpack one file to dest. Returns "" or what went wrong. j: "done" goes up by the bytes written, "cancel" is watched.
func extract(name: String, dest: String, j: Dictionary) -> String:
	var out := FileAccess.open(dest, FileAccess.WRITE)
	if out == null:
		return FULL
	return _each(files[name], func(b: PackedByteArray) -> bool:
		j["done"] += b.size()
		return out.store_buffer(b), j)


## Hands the unpacked bytes to sink, block by block. Everything goes through the engine's gzip reader, because
## that also compares the checksum: a ZIP's compressed data is the same as gzip's, and stored data only needs a
## 5-byte header in front of every 65,535 bytes.
func _each(info: Dictionary, sink: Callable, j: Dictionary) -> String:
	_f.seek(info["at"])
	var h := _f.get_buffer(30)
	if h.size() < 30 or h.decode_u32(0) != 0x04034b50 or not info["method"] in [0, 8]:
		return DAMAGED
	var stored: bool = info["method"] == 0
	var from: int = info["at"] + 30 + h.decode_u16(26) + h.decode_u16(28)
	var left: int = info["packed"]
	if from + left > _f.get_length() or stored and left != info["size"]:
		return DAMAGED
	_f.seek(from)
	var gz := StreamPeerGZIP.new()
	if gz.start_decompression(false, BLOCK * 2) != OK:
		return "not enough memory"
	var feed := PackedByteArray([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 255])
	var room: int = info["size"]
	var ended := false
	while true:
		if j.get("cancel", false):
			return "cancelled"
		var at := 0
		while at < feed.size():
			var r := gz.put_partial_data(feed.slice(at) if at > 0 else feed)
			if r[0] != OK:
				return DAMAGED
			at += r[1]
			var n := gz.get_available_bytes()
			if n == 0 and r[1] == 0:
				return DAMAGED
			if n > 0:
				room -= n
				if room < 0:
					return DAMAGED
				if not sink.call(gz.get_partial_data(n)[1]):
					return FULL
		if ended:
			return "" if room == 0 else DAMAGED
		if left > 0:
			feed = _f.get_buffer(mini(BLOCK, left))
			if feed.is_empty():
				return DAMAGED
			left -= feed.size()
			if stored:
				feed = _framed(feed)
		else:
			feed = PackedByteArray([1, 0, 0, 255, 255]) if stored else PackedByteArray()       # an empty last block
			feed.resize(feed.size() + 8)
			feed.encode_u32(feed.size() - 8, info["crc"])
			feed.encode_u32(feed.size() - 4, info["size"] & 0xFFFFFFFF)
			ended = true
	return DAMAGED


static func _framed(b: PackedByteArray) -> PackedByteArray:
	var out := PackedByteArray()
	for at in range(0, b.size(), 65535):
		var n := mini(65535, b.size() - at)
		out.append_array(PackedByteArray([0, n & 255, n >> 8, ~n & 255, (~n >> 8) & 255]))
		out.append_array(b.slice(at, at + n))
	return out
