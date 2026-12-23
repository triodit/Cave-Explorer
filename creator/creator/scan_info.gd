class_name ScanInfo
extends RefCounted
## A quick look at a scan file before it is converted: is it what it says it is, how many points, how
## big is the cave, and will this PC manage it. Only LAS and LAZ headers are read; the other formats
## are checked by the converter itself.

const FORMATS := ["las", "laz", "e57", "ply", "glb", "stl", "txt", "xyz", "pts", "csv", "asc"]
## Most memory and time the converter used in tests (README.md): 0.1 million points 0.7 GB and half a minute,
## 2.9 million 4.3 GB and 7 minutes, 20 million 7.9 GB and 24 minutes. Rounded up: it differs between caves.


## {"ok", "error", "points" (0 = unknown), "size" (Vector3 metres, scan axes, or null), "bytes"}
static func read(path: String) -> Dictionary:
	var r := {"ok": false, "error": "", "points": 0, "size": null, "bytes": 0}
	var ext := path.get_extension().to_lower()
	if not ext in FORMATS:
		r["error"] = "This kind of file (.%s) cannot be used. Export the scan as .las or .laz." % ext
		return r
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		r["error"] = "The file could not be opened. Is it still there, or in use by another program?"
		return r
	r["bytes"] = f.get_length()
	if f.get_length() == 0:
		r["error"] = "The file is empty."
		return r
	if ext in ["las", "laz"]:
		var h := f.get_buffer(375)
		if h.size() < 227 or h.slice(0, 4).get_string_from_ascii() != "LASF":
			r["error"] = "This is not a real .%s file. It may be damaged or not completely downloaded." % ext
			return r
		var n := h.decode_u32(107)
		if h[24] == 1 and h[25] >= 4 and h.size() >= 255:
			n = maxi(n, h.decode_u64(247))
		r["points"] = n
		if n <= 0:
			r["error"] = "This scan has no points in it."
			return r
		var size := Vector3(h.decode_double(179) - h.decode_double(187), h.decode_double(195) - h.decode_double(203),
				h.decode_double(211) - h.decode_double(219))
		if size.is_finite() and size.length() > 0.0:
			r["size"] = size
		if ext == "las" and f.get_length() < h.decode_u32(96) + n * h.decode_u16(105):
			r["error"] = "This file is cut off: the last part of the scan is missing. Copy or download it again."
			return r
	r["ok"] = true
	return r


static func memory_needed_gb(points: int) -> float:
	return minf(1.0 + points / 1e6 * 1.25, 4.0 + points / 1e6 * 0.2)


## In words, or "" if the number of points is not known.
static func time_advice(points: int) -> String:
	if points <= 0:
		return ""
	var minutes := minf(0.5 + points / 1e6 * 2.3, 4.0 + points / 1e6 * 1.1)
	if minutes < 1.5:
		return "builds in about a minute"
	return "builds in roughly %d minutes" % roundi(minutes) if minutes < 50.0 else "builds in roughly %d hour%s" % [roundi(minutes / 60.0), "" if roundi(minutes / 60.0) == 1 else "s"]


static func memory_total_gb() -> float:
	return float(OS.get_memory_info().get("physical", 0)) / 1073741824.0


static func memory_free_gb() -> float:
	return float(OS.get_memory_info().get("free", 0)) / 1073741824.0


## [how bad (0 fine, 1 tight, 2 too big), what to tell the user]
static func memory_advice(points: int) -> Array:
	var need := memory_needed_gb(points)
	var total := memory_total_gb()
	if points <= 0 or total <= 0.0:
		return [0, ""]
	if need > total * 0.85:
		return [2, "This scan is probably too big for this PC. It needs about %d GB of memory and this PC has %d GB. Thin it out first (for example with CloudCompare, to one point per 1 or 2 cm), or use a PC with more memory." % [ceili(need), roundi(total)]]
	if need > memory_free_gb():
		return [1, "This is a big scan for this PC: it needs about %d GB of memory, and %d GB of %d GB is free now. Close other programs first." % [ceili(need), int(memory_free_gb()), roundi(total)]]
	return [0, ""]


## Does the size look like a cave in metres? "" if yes.
static func size_advice(size: Variant) -> String:
	if size == null:
		return ""
	var longest: float = maxf(size.x, maxf(size.y, size.z))
	if longest > 20000.0:
		return "That is very big for a cave. The scan may be in millimetres or centimetres; it should be in metres."
	if longest < 0.5:
		return "That is very small for a cave. Check that the scan is in metres."
	return ""
