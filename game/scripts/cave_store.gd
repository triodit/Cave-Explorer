class_name CaveStore
extends Node
## Knows which caves exist and which are on this computer.
##
## - The online catalog (catalog.json, made by pipeline/make_catalog.py) lists every
##   cave with its download link, size and sha256. The last copy is saved so the menu
##   still works offline.
## - Downloaded caves live in user://caves/<id>/ (on Windows:
##   %APPDATA%\Godot\app_userdata\Cave Explorer\caves).
## - Developers can also see the processed caves in D:\CaveGame\caves
##   (setting cave_explorer/use_dev_caves, off in exported builds).
##
## Command line (after "--"): --catalog=URL  --no-dev-caves

signal catalog_changed
signal thumb_ready(id: String)

const USER_CAVES := "user://caves"
const DOWNLOADS := "user://downloads"
const THUMBS := "user://thumbs"
const CATALOG_CACHE := "user://catalogs"   # last copy of each list, for offline use
## Caves from CaveLedger are filed under this plus their package id. The dot cannot occur in the id
## inside a .cave file, so a private cave and a cave with any other origin never overwrite each other.
const PART_DAYS := 14                      # an unfinished CaveLedger download is kept this long
const LEDGER_KEY := "ledger."
const DELETING := "deleting.txt"             # in a cave's folder: the player deleted it, whatever is still there has to go
const DELETE_AGAIN_MS := 500
const EXTRA_SOURCES := "user://catalog_sources.txt"

## Catalog entries (Dictionaries, see make_catalog.py).
var catalog: Array = []
## "online", "saved" (offline, using the last copy), "none" or "loading".
var catalog_status := "none"
var catalog_error := ""

## The CaveLedger connection (cave_ledger.gd), or null where it is not used.
var ledger: Node

var _jobs := {}          # id -> Dictionary describing a download in progress
var _partials := {}      # CaveLedger downloads that are not finished: id -> sha256 of the whole file
var _deleting := {}      # deleted caves with files still in use: id -> when that began (ms)
var _delete_again := 0   # when to try those again (ms)
var _thumbs := {}        # id -> Texture2D
var _thumb_requests := {}


func _ready() -> void:
	DirAccess.make_dir_recursive_absolute(USER_CAVES)
	DirAccess.make_dir_recursive_absolute(DOWNLOADS)
	DirAccess.make_dir_recursive_absolute(THUMBS)
	_find_partials()
	_clean_leftovers()
	_load_saved_catalog()


## Where cave lists come from, in priority order (first list wins if two list the same id):
##   --catalog=URL on the command line (replaces the rest, for testing), otherwise
##   the cave_explorer/catalog_urls project setting (the public list), plus one URL per
##   line in user://catalog_sources.txt (planned: private lists for caving groups).
static func catalog_urls() -> PackedStringArray:
	var urls := PackedStringArray()
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--catalog="):
			urls.append(arg.trim_prefix("--catalog="))
	if not urls.is_empty():
		return urls
	for u in ProjectSettings.get_setting("cave_explorer/catalog_urls", PackedStringArray()):
		urls.append(u)
	if FileAccess.file_exists(EXTRA_SOURCES):
		for line in FileAccess.get_file_as_string(EXTRA_SOURCES).split("\n"):
			line = line.strip_edges()
			if line != "" and not line.begins_with("#") and not line in urls:
				urls.append(line)
	return urls


static func use_dev_caves() -> bool:
	if "--no-dev-caves" in OS.get_cmdline_user_args() or OS.has_feature("template"):
		return false   # exported builds never look at the developer's folder
	return ProjectSettings.get_setting("cave_explorer/use_dev_caves", false)


# ---------------------------------------------------------------- catalog

var _lists := {}      # url -> Array of entries (latest good copy)
var _pending := 0
var _errors := PackedStringArray()


func refresh_catalog() -> void:
	if _pending > 0:
		return
	var urls := catalog_urls()
	_errors.clear()
	if urls.is_empty():
		catalog_error = "no cave list address set"
		catalog_changed.emit()
		return
	if catalog.is_empty():
		catalog_status = "loading"
	_pending = urls.size()
	for url in urls:
		if not url.begins_with("http"):
			# A plain file path (handy for testing).
			_accept_catalog(FileAccess.get_file_as_string(url), url)
			continue
		var http := HTTPRequest.new()
		http.timeout = 20.0
		http.max_redirects = 10
		add_child(http)
		http.request_completed.connect(func(result: int, code: int, _h, body: PackedByteArray):
			http.queue_free()
			if result == HTTPRequest.RESULT_SUCCESS and code == 200:
				_accept_catalog(body.get_string_from_utf8(), url)
			else:
				_list_failed(url, "HTTP %d" % code if result == HTTPRequest.RESULT_SUCCESS else _result_text(result)))
		if http.request(url) != OK:
			http.queue_free()
			_list_failed(url, "could not start")


func _accept_catalog(text: String, url: String) -> void:
	var entries := _parse_catalog(text)
	if entries.is_empty() and typeof(JSON.parse_string(text)) != TYPE_DICTIONARY:
		_list_failed(url, "not a valid cave list")
		return
	_lists[url] = entries
	var f := FileAccess.open(_cache_path(url), FileAccess.WRITE)
	if f:
		f.store_string(text)
	_list_done()


func _list_failed(url: String, why: String) -> void:
	_errors.append(why)
	_list_done()


func _list_done() -> void:
	_pending -= 1
	if _pending > 0:
		return
	_merge()
	catalog_status = "online" if _errors.is_empty() else ("saved" if not catalog.is_empty() else "none")
	catalog_error = "" if _errors.is_empty() else "could not reach the cave list: " + ", ".join(_errors)
	catalog_changed.emit()


func _merge() -> void:
	catalog = []
	var seen := {}
	for url in catalog_urls():
		for c in _lists.get(url, []):
			if not seen.has(c["id"]):
				seen[c["id"]] = true
				var e: Dictionary = c.duplicate()
				e["catalog"] = url
				catalog.append(e)


static func _parse_catalog(text: String) -> Array:
	var out := []
	var data = JSON.parse_string(text)
	if typeof(data) != TYPE_DICTIONARY or typeof(data.get("caves")) != TYPE_ARRAY:
		return out
	for c in data["caves"]:
		if typeof(c) == TYPE_DICTIONARY and _safe_id(str(c.get("id", ""))):
			out.append(c)
	return out


static func _cache_path(url: String) -> String:
	return CATALOG_CACHE.path_join(url.md5_text() + ".json")


func _load_saved_catalog() -> void:
	DirAccess.make_dir_recursive_absolute(CATALOG_CACHE)
	for url in catalog_urls():
		var p := _cache_path(url)
		if FileAccess.file_exists(p):
			_lists[url] = _parse_catalog(FileAccess.get_file_as_string(p))
	_merge()
	if not catalog.is_empty():
		catalog_status = "saved"


func catalog_entry(id: String) -> Dictionary:
	for c in catalog + (ledger.entries if ledger else []):
		if c.get("id", "") == id:
			return c
	return {}


# ---------------------------------------------------------------- what to show

## Every cave for the menu, each a Dictionary with the catalog/cave.json fields plus
## "state": local | ready | update | remote | downloading | verifying | installing | failed
func caves() -> Array:
	var out := {}
	# Caves already on disk as plain folders: the dev caves folder, or a
	# "caves" folder next to the game's .exe (see CaveLibrary).
	for c in CaveLibrary.find_caves():
		c = c.duplicate()
		c["state"] = "local"
		out[c["id"]] = c
	for c in catalog + (ledger.entries if ledger else []):
		var id: String = c["id"]
		if out.has(id):
			continue
		var e: Dictionary = c.duplicate()
		var installed := installed_info(id)
		if not installed.is_empty():
			e["installed_version"] = int(installed.get("version", 1))
		if is_ledger(id) and _partials.get(id, "") == e["sha256"]:
			e["partial"] = CaveLedger.size_of(_part_path(id))
		out[id] = e
	# Downloaded caves that are no longer (or not yet) in the list.
	var dir := DirAccess.open(USER_CAVES)
	if dir:
		for id in dir.get_directories():
			if out.has(id) or not _safe_key(id):
				continue
			var info := installed_info(id)
			if not info.is_empty():
				info["installed_version"] = int(info.get("version", 1))
				if is_ledger(id) and ledger and ledger.listed:
					info["unlisted"] = true
				out[id] = info
	for id in out:
		var e: Dictionary = out[id]
		if e.get("state", "") == "local":
			continue
		if _jobs.has(id):
			e["state"] = _jobs[id]["state"]
		elif _origin(id).get("source", "") == "file" and not e.has("download_url"):
			e["state"] = "file"
		elif e.has("installed_version"):
			e["state"] = "update" if int(e.get("version", 0)) > int(e["installed_version"]) else "ready"
		else:
			e["state"] = "remote"
	var list := out.values()
	list.sort_custom(func(a, b): return str(a.get("name", "")).naturalnocasecmp_to(str(b.get("name", ""))) < 0)
	return list


## The installed cave.json (with "folder" set), or {} if not downloaded.
func installed_info(id: String) -> Dictionary:
	var folder := USER_CAVES.path_join(id)
	if FileAccess.file_exists(folder.path_join(DELETING)):
		return {}
	var path := folder.path_join("cave.json")
	if not FileAccess.file_exists(path):
		path = folder.path_join("locked.json")
	if not FileAccess.file_exists(path):
		return {}
	var data = JSON.parse_string(FileAccess.get_file_as_string(path))
	if typeof(data) != TYPE_DICTIONARY:
		return {}
	data["id"] = id
	data["folder"] = ProjectSettings.globalize_path(folder)
	if is_ledger(id):      # CaveLedger's own title and revision, not what the file says about itself
		var o := _origin(id)
		data["source"] = "ledger"
		data["version"] = int(o.get("revision", 1))
		for k in ["name", "variant"]:
			if str(o.get(k, "")) != "":
				data[k] = o[k]
	return data


## What to hand to the cave view to play this cave.
func playable(entry: Dictionary) -> Dictionary:
	if entry.get("state", "") == "local":
		return entry
	return installed_info(entry["id"])


func job(id: String) -> Dictionary:
	return _jobs.get(id, {})


# ---------------------------------------------------------------- thumbnails

func thumbnail(entry: Dictionary) -> Texture2D:
	var id: String = entry.get("id", "")
	if _thumbs.has(id):
		return _thumbs[id]
	var path := ""
	if entry.has("folder"):
		path = str(entry["folder"]).path_join(entry.get("thumbnail", "thumb.png"))
	elif not installed_info(id).is_empty():
		var info := installed_info(id)
		path = str(info["folder"]).path_join(info.get("thumbnail", "thumb.png"))
	else:
		path = THUMBS.path_join("%s-v%d.png" % [id, int(entry.get("version", 1))])
		if not FileAccess.file_exists(path):
			_fetch_thumb(entry, path)
			return null
	if not FileAccess.file_exists(path):
		return null
	var img := Image.load_from_file(path)
	if img == null:
		return null
	_thumbs[id] = ImageTexture.create_from_image(img)
	return _thumbs[id]


func _fetch_thumb(entry: Dictionary, path: String) -> void:
	var id: String = entry["id"]
	var url: String = entry.get("thumb_url", "")
	if url == "" or _thumb_requests.has(id) or not url.begins_with("http"):
		return
	var http := HTTPRequest.new()
	http.timeout = 20.0
	http.max_redirects = 10
	http.body_size_limit = 4_000_000
	http.download_file = path + ".part"
	add_child(http)
	_thumb_requests[id] = http
	http.request_completed.connect(func(result: int, code: int, _h, _b):
		http.queue_free()
		_thumb_requests.erase(id)
		if result == HTTPRequest.RESULT_SUCCESS and code == 200:
			DirAccess.rename_absolute(path + ".part", path)
			thumb_ready.emit(id)
		else:
			DirAccess.remove_absolute(path + ".part"))
	if http.request(url) != OK:
		http.queue_free()
		_thumb_requests.erase(id)


# ---------------------------------------------------------------- downloads

## Start downloading (or updating) a cave from the catalog.
func download(id: String) -> void:
	var entry := catalog_entry(id)
	if entry.is_empty() or _jobs.has(id):
		return
	if is_ledger(id):
		_download_ledger(id, entry)
		return
	var url: String = entry.get("download_url", "")
	if not url.begins_with("http"):
		_fail(id, "no download address")
		return
	var part := DOWNLOADS.path_join("%s.cave.part" % id)
	DirAccess.remove_absolute(part)
	var room := _room_for(int(entry.get("size_bytes", 0)) * 2)
	if room != "":
		_fail(id, room)
		return
	var http := HTTPRequest.new()
	http.download_file = part
	http.use_threads = true
	http.download_chunk_size = 1 << 20
	http.max_redirects = 10
	http.timeout = 0.0          # big files: no overall time limit
	add_child(http)
	_jobs[id] = {
		"state": "downloading", "http": http, "part": part,
		"done": 0, "total": int(entry.get("size_bytes", 0)),
		"sha256": str(entry.get("sha256", "")).to_lower(),
		"version": int(entry.get("version", 1)), "error": "", "cancel": false,
	}
	http.request_completed.connect(_on_download_done.bind(id))
	var err := http.request(url)
	if err != OK:
		_fail(id, "could not start the download (error %d)" % err)


func cancel(id: String) -> void:
	if not _jobs.has(id):
		return
	var j: Dictionary = _jobs[id]
	j["cancel"] = true
	if j["state"] == "failed":
		DirAccess.remove_absolute(_part_path(id))
	if j["state"] == "queued":
		_forget_partial(id)
		_jobs.erase(id)
		return
	if j["state"] == "downloading" and is_ledger(id):
		return                  # its worker thread sees "cancel", stops and tidies up
	if j["state"] == "downloading":
		var http: HTTPRequest = j["http"]
		http.cancel_request()
		http.queue_free()
		DirAccess.remove_absolute(j["part"])
		_jobs.erase(id)
	elif j["state"] == "failed":
		_jobs.erase(id)
	# verifying / installing: the worker thread sees "cancel" and stops.


## Try a failed download again. What a CaveLedger download already has is kept.
func retry(id: String) -> void:
	if job(id).get("state", "") == "failed":
		_jobs.erase(id)
		download(id)


## CaveLedger caves are not filled in from the public list: they need the sign-in, and carry on after a
## dropped connection and after the game was closed. One at a time: the others wait their turn. The old copy
## of a cave stays until the new one has passed its check.
func _download_ledger(id: String, entry: Dictionary) -> void:
	if entry["unsupported"] != "":
		return
	var part := _part_path(id)
	if _partials.get(id, "") != entry["sha256"]:      # left from another revision
		DirAccess.remove_absolute(part)
	var room := _room_for(entry["size_bytes"] * 2 - CaveLedger.size_of(part))      # the file, and the unpacked copy
	if room != "":
		_fail(id, room)
		return
	_remember_partial(id, entry["sha256"])
	_jobs[id] = {
		"state": "queued", "http": null, "part": part, "done": CaveLedger.size_of(part), "total": entry["size_bytes"],
		"sha256": entry["sha256"], "version": entry["version"], "error": "", "note": "", "cancel": false,
		"embedded_id": entry["embedded_id"],
		"origin": {"source": "ledger", "package_id": entry["package_id"], "revision": entry["version"],
			"name": entry["name"], "variant": entry["variant"]},
		"entry": entry,
	}


func _start_next_ledger() -> void:
	var next := ""
	for id in _jobs:
		if is_ledger(id) and _jobs[id]["state"] == "downloading":
			return
		if next == "" and is_ledger(id) and _jobs[id]["state"] == "queued":
			next = id
	if next == "":
		return
	if ledger.state != "in":
		_fail(next, CaveLedger.ENDED)
		return
	var j: Dictionary = _jobs[next]
	j["state"] = "downloading"
	var t := Thread.new()
	j["thread"] = t
	var word: String = ledger.token()
	t.start(func():
		var r: Dictionary = ledger.fetch(j["entry"], j["part"], j, word)
		_on_ledger_done.call_deferred(next, r))


func _on_ledger_done(id: String, r: Dictionary) -> void:
	if not _jobs.has(id):
		return
	var j: Dictionary = _jobs[id]
	(j["thread"] as Thread).wait_to_finish()
	if j["cancel"]:
		_forget_partial(id)
		_jobs.erase(id)
		if j.has("delete"):
			delete_download(id)
		return
	if r["code"] != 200:
		_fail(id, r["error"] if r["code"] == -1 else ledger._problem(r["code"], r["json"]))
		return
	j["state"] = "verifying"
	j["done"] = 0
	var t := Thread.new()
	j["thread"] = t
	t.start(_install_worker.bind(id, j))


## Throw away what is there of an unfinished download.
func _forget_partial(id: String) -> void:
	_partials.erase(id)
	DirAccess.remove_absolute(_part_path(id))
	DirAccess.remove_absolute(_part_path(id) + ".json")


func discard_partial(id: String) -> void:
	if not _jobs.has(id):
		_forget_partial(id)


## Which file a half download belongs to, so that it can carry on when the game is opened again.
## It takes a sign-in and the server's permission to get the rest.
func _remember_partial(id: String, sha: String) -> void:
	_partials[id] = sha
	var f := FileAccess.open(_part_path(id) + ".json", FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify({"sha256": sha}))


func _find_partials() -> void:
	for f in DirAccess.get_files_at(DOWNLOADS):
		var id := f.trim_suffix(".cave.part")
		if id == f or not is_ledger(id) or not _safe_key(id):
			continue
		var path := _part_path(id)
		var about = JSON.parse_string(FileAccess.get_file_as_string(path + ".json")) if FileAccess.file_exists(path + ".json") else null
		if about is Dictionary and Time.get_unix_time_from_system() - FileAccess.get_modified_time(path) < PART_DAYS * 86400:
			_partials[id] = str(about.get("sha256", ""))


func has_partials() -> bool:
	return not _partials.is_empty()


static func _part_path(id: String) -> String:
	return DOWNLOADS.path_join("%s.cave.part" % id)


static func is_ledger(id: String) -> bool:
	return id.begins_with(LEDGER_KEY)


## After signing out: stop CaveLedger downloads and throw away what was only half there.
func stop_ledger_downloads() -> void:
	for id in _jobs.keys():
		if is_ledger(id):
			cancel(id)
	for id in _partials.keys():
		if not _jobs.has(id):
			_forget_partial(id)


## The caves on this computer that came from CaveLedger.
func ledger_caves() -> PackedStringArray:
	var out := PackedStringArray()
	for id in DirAccess.get_directories_at(USER_CAVES):
		if is_ledger(id) and _safe_key(id):
			out.append(id)
	return out


## The game is closing: stop CaveLedger downloads before the threads' world goes away. What they have stays.
func _exit_tree() -> void:
	for id in _jobs:
		if is_ledger(id):
			_jobs[id]["cancel"] = true
	for id in _jobs:
		if is_ledger(id) and _jobs[id].get("thread") and _jobs[id]["thread"].is_started():
			_jobs[id]["thread"].wait_to_finish()
			if _jobs[id].has("delete"):
				_delete_folder(id)


## Remove a downloaded cave from this computer.
func delete_download(id: String) -> void:
	if not _safe_key(id) or _jobs.has(id) and _jobs[id]["state"] != "failed":
		return
	_jobs.erase(id)
	_delete_folder(id)
	_thumbs.erase(id)


## After signing out, when the player wants that: nothing from CaveLedger stays on this computer.
func delete_ledger_caves() -> void:
	stop_ledger_downloads()
	for id in _jobs:
		if is_ledger(id):
			_jobs[id]["delete"] = true      # its thread is still stopping: delete when it has
	for id in ledger_caves():
		delete_download(id)


## Windows does not delete a file that is open, and a cave that was just on screen, or a virus scanner, can still
## hold one. The mark stays until everything is gone: until then the cave is not listed, and deleting is tried
## again, also when the game starts the next time.
func _delete_folder(id: String) -> void:
	var path := USER_CAVES.path_join(id)
	if not DirAccess.dir_exists_absolute(path):
		return
	_mark_deleting(path)
	if not _remove_tree(path) and not _deleting.has(id):
		_deleting[id] = Time.get_ticks_msec()


static func _mark_deleting(path: String) -> void:
	var f := FileAccess.open(path.path_join(DELETING), FileAccess.WRITE)
	if f:
		f.store_string("This cave was deleted. Cave Explorer removes the rest of this folder.")


func _delete_rest() -> void:
	if _deleting.is_empty() or Time.get_ticks_msec() < _delete_again:
		return
	_delete_again = Time.get_ticks_msec() + DELETE_AGAIN_MS
	for id in _deleting.keys():
		if _jobs.has(id):
			continue                 # being downloaded again: that replaces the folder
		var path := USER_CAVES.path_join(id)
		# without the mark it is a new copy, downloaded since
		if not FileAccess.file_exists(path.path_join(DELETING)) or _remove_tree(path):
			_deleting.erase(id)


## How many deleted caves are still partly on this computer because something keeps their files open.
func stuck_deletes() -> int:
	return _deleting.values().filter(func(t): return Time.get_ticks_msec() - t > 3000).size()


func _process(_delta: float) -> void:
	_delete_rest()
	if ledger:
		_start_next_ledger()
	for id in _jobs:
		var j: Dictionary = _jobs[id]
		if j["state"] == "downloading" and j["http"]:
			var http: HTTPRequest = j["http"]
			j["done"] = http.get_downloaded_bytes()
			if http.get_body_size() > 0:
				j["total"] = http.get_body_size()


func _on_download_done(result: int, code: int, _headers, _body, id: String) -> void:
	if not _jobs.has(id):
		return
	var j: Dictionary = _jobs[id]
	(j["http"] as HTTPRequest).queue_free()
	j["http"] = null
	if result != HTTPRequest.RESULT_SUCCESS or code != 200:
		DirAccess.remove_absolute(j["part"])
		_fail(id, "download failed (%s)" % ("HTTP %d" % code if result == HTTPRequest.RESULT_SUCCESS else _result_text(result)))
		return
	j["state"] = "verifying"
	j["done"] = 0
	var t := Thread.new()
	j["thread"] = t
	t.start(_install_worker.bind(id, j))


## Runs on a worker thread: check the sha256, then unpack into user://caves/<id>.
func _install_worker(id: String, j: Dictionary) -> void:
	var part: String = j["part"]
	var err := _verify(part, j)
	if err == "":
		j["state"] = "installing"
		var inside: String = j.get("embedded_id", id)
		var r := _import_locked(part, j, inside, id) if CaveCrypto.is_locked_file(part) else _unpack(part, j, inside, id)
		err = r[0]
	if not (j.get("keep", false) and is_ledger(id)):
		DirAccess.remove_absolute(part)
	call_deferred("_on_install_done", id, err)


func _verify(part: String, j: Dictionary) -> String:
	var f := FileAccess.open(part, FileAccess.READ)
	if f == null:
		return "downloaded file is missing"
	j["total"] = f.get_length()
	var ctx := HashingContext.new()
	ctx.start(HashingContext.HASH_SHA256)
	while f.get_position() < f.get_length():
		if j["cancel"]:
			return "cancelled"
		ctx.update(f.get_buffer(8 << 20))
		j["done"] = f.get_position()
	var digest := ctx.finish().hex_encode()
	if j["sha256"] != "" and digest != j["sha256"]:
		return "file check failed (sha256 does not match), please try again"
	return ""


const MAX_FILES := 5000
const SPARE_BYTES := 500_000_000        # never fill the disk to the last byte
const ALLOWED_EXT := ["json", "glb", "bin", "png", "jpg", "txt", "md", "pdf", "html"]

## Check a .cave pack and unpack it into user://caves/<id>. Returns [error, id];
## error is "" when it worked. expected_id: the id the catalog promised ("" for files).
## file_as: the folder name, when it is not the id inside the pack.
func _unpack(pack: String, j: Dictionary, expected_id := "", file_as := "") -> Array:
	var zip := CaveZip.new()
	if not zip.open(pack):
		return ["this is not a cave file (it could not be opened as a .cave / zip)", ""]
	var files := zip.files
	if files.size() > MAX_FILES:
		zip.close()
		return ["this cave file has too many files inside", ""]
	if not "cave.json" in files:
		zip.close()
		return ["this cave file has no cave.json inside", ""]
	for name in files:
		if not name.ends_with("/") and not _safe_zip_path(name):
			zip.close()
			return ["this cave file contains an unsafe file name (%s)" % name.left(60), ""]
		if not name.ends_with("/") and not name.get_extension().to_lower() in ALLOWED_EXT:
			zip.close()
			return ["this cave file contains an unexpected file (%s)" % name.left(60), ""]
	var meta = JSON.parse_string(zip.read("cave.json").get_string_from_utf8())
	if typeof(meta) != TYPE_DICTIONARY:
		zip.close()
		return ["the cave.json inside this file is broken", ""]
	var id := str(meta.get("id", ""))
	if not _safe_id(id):
		zip.close()
		return ["the cave.json inside this file has no valid id", ""]
	if expected_id != "" and id != expected_id:
		zip.close()
		return ["downloaded file is a different cave (%s)" % id, id]
	if file_as != "":
		id = file_as
	var model := str(meta.get("model", "game/cave.glb"))
	var tiled := str(meta.get("format", "")) == "tiles-v1"
	if tiled and not ("game/tiles.json" in files and "game/tiles.bin" in files):
		zip.close()
		return ["this cave file is missing its tile data", id]
	if not tiled and (not model in files or model.get_extension().to_lower() != "glb"):
		zip.close()
		return ["this cave file has no 3D model (%s)" % model, id]

	var staging := USER_CAVES.path_join(".%s.new" % id)
	_remove_tree(staging)
	j["total"] = 0
	j["done"] = 0
	for name in files:
		j["total"] += files[name]["size"]
	var room := _room_for(j["total"])
	if room != "":
		zip.close()
		j["keep"] = true        # a download is still good: try again once there is room
		return [room, id]
	DirAccess.make_dir_recursive_absolute(staging)
	for name in files:
		if name.ends_with("/"):
			continue
		var dest := staging.path_join(name)
		DirAccess.make_dir_recursive_absolute(dest.get_base_dir())
		var err := zip.extract(name, dest, j)
		if err == "" and name.get_extension().to_lower() == "glb" and not _is_glb(dest):
			err = "the 3D model inside is broken"
		if err != "":
			zip.close()
			_remove_tree(staging)
			return [err, id]
	zip.close()
	_save_origin(staging, j)
	return [_move_into_place(staging, USER_CAVES.path_join(id)), id]


static func _is_glb(path: String) -> bool:
	var f := FileAccess.open(path, FileAccess.READ)
	return f != null and f.get_length() >= 20 and f.get_buffer(4).get_string_from_ascii() == "glTF"


## "" when this many bytes fit on the disk where caves are kept, otherwise what to tell the player.
static func _room_for(bytes: int) -> String:
	var d := DirAccess.open("user://")
	var free := d.get_space_left() if d else 0
	if free <= 0 or bytes + SPARE_BYTES <= free:       # 0: the system did not say
		return ""
	return "not enough disk space. This cave needs %s free, and there is %s" % [
			CaveLibrary.human_size(bytes + SPARE_BYTES), CaveLibrary.human_size(free)]


static func _move_into_place(staging: String, final: String) -> String:
	if not _remove_tree(final):
		_mark_deleting(final)      # what is left of the old copy is of no use any more
		_remove_tree(staging)
		return "the old copy is still in use. Close other copies of the game and try again"
	if DirAccess.rename_absolute(staging, final) != OK:
		return "could not move the cave into place"
	return ""


# ---------------------------------------------------------------- local .cave files
# Caves can be shared as single .cave files (email, USB stick, private group drive).
# Opening one copies it into user://caves/<id>/; nothing is uploaded or reported anywhere.

signal import_finished(id: String, error: String, file: String)

var imports := {}      # file path -> {"state", "done", "total", "cancel", "error"}


## The drop-in folder: .cave files put here show up in the menu automatically.
static func drop_folder() -> String:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--drop-folder="):
			return arg.trim_prefix("--drop-folder=")
	return OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS).path_join("Cave Explorer").path_join("caves")


## Import any .cave in the drop-in folder that is new or changed since last time.
func scan_drop_folder() -> void:
	var folder := drop_folder()
	DirAccess.make_dir_recursive_absolute(folder)
	var d := DirAccess.open(folder)
	if d == null:
		return
	var seen := _imported_files()
	for f in d.get_files():
		if f.get_extension().to_lower() != "cave":
			continue
		var path := folder.path_join(f)
		var stamp := "%d:%d" % [FileAccess.get_modified_time(path), FileAccess.get_size(path)]
		if seen.get(path, "") != stamp:
			import_file(path)


## Open a .cave file from anywhere (file dialog, drag and drop, double-click).
func import_file(path: String) -> void:
	if imports.has(path) and imports[path]["state"] == "importing":
		return
	if not FileAccess.file_exists(path):
		import_finished.emit("", "file not found", path)
		return
	var j := {"state": "importing", "done": 0, "total": 1, "cancel": false, "error": ""}
	imports[path] = j
	var t := Thread.new()
	j["thread"] = t
	t.start(_import_worker.bind(path, j))


func _import_worker(path: String, j: Dictionary) -> void:
	var r := _import_locked(path, j) if CaveCrypto.is_locked_file(path) else _unpack(path, j)
	if r[0] == "":
		var info := {"source": "file", "file": path,
			"stamp": "%d:%d" % [FileAccess.get_modified_time(path), FileAccess.get_size(path)]}
		var f := FileAccess.open(USER_CAVES.path_join(r[1]).path_join("origin.json"), FileAccess.WRITE)
		if f:
			f.store_string(JSON.stringify(info))
	call_deferred("_on_import_done", path, r[0], r[1])


func _on_import_done(path: String, err: String, id: String) -> void:
	var j: Dictionary = imports[path]
	(j["thread"] as Thread).wait_to_finish()
	_thumbs.erase(id)
	if err == "":
		imports.erase(path)
	else:
		j["state"] = "failed"
		j["error"] = err
	import_finished.emit(id, err, path)


## Password-protected .cave: keep it encrypted. Copy it to user://caves/<id>/cave.locked
## and save only its public header (name, credit, optional thumbnail) in the clear.
func _import_locked(path: String, j: Dictionary, expected_id := "", file_as := "") -> Array:
	var pub := CaveCrypto.read_public(path)
	if pub.is_empty():
		return ["this password-protected cave file is damaged", ""]
	var id := str(pub.get("id", ""))
	if not _safe_id(id):
		return ["this cave file has no valid id", ""]
	if expected_id != "" and id != expected_id:
		return ["downloaded file is a different cave (%s)" % id, id]
	if file_as != "":
		id = file_as
	var staging := USER_CAVES.path_join(".%s.new" % id)
	_remove_tree(staging)
	var room := _room_for(CaveLedger.size_of(path))
	if room != "":
		j["keep"] = true
		return [room, id]
	DirAccess.make_dir_recursive_absolute(staging)
	if DirAccess.copy_absolute(path, staging.path_join("cave.locked")) != OK:
		_remove_tree(staging)
		return ["could not copy the cave file (disk full?)", id]
	if pub.has("thumb_png"):
		var png := Marshalls.base64_to_raw(str(pub["thumb_png"]))
		if png.size() > 8 and png.slice(1, 4).get_string_from_ascii() == "PNG":
			var tf := FileAccess.open(staging.path_join("thumb.png"), FileAccess.WRITE)
			tf.store_buffer(png)
			pub["thumbnail"] = "thumb.png"
	pub.erase("thumb_png")
	for k in pub.keys():
		if str(k).begins_with("_"):
			pub.erase(k)
	pub["locked"] = true
	var f := FileAccess.open(staging.path_join("locked.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify(pub, "  "))
	f.close()
	_save_origin(staging, j)
	return [_move_into_place(staging, USER_CAVES.path_join(id)), id]


# ---------------------------------------------------------------- unlocking

signal unlocked(id: String, cave: Dictionary, error: String)

var unlocking := {}    # id -> progress {"done", "total"}


func is_locked(id: String) -> bool:
	return FileAccess.file_exists(USER_CAVES.path_join(id).path_join("cave.locked"))


func has_saved_key(id: String) -> bool:
	return FileAccess.file_exists(USER_CAVES.path_join(id).path_join("key.txt"))


func forget_key(id: String) -> void:
	DirAccess.remove_absolute(USER_CAVES.path_join(id).path_join("key.txt"))


## Unlock a password-protected cave in memory. password "" = use the remembered key.
## Emits unlocked(id, cave, error); cave carries the model bytes in "_model_bytes"
## (or, for tiled caves, the tile data in "_tiles_index" and "_tiles_bin").
func unlock(id: String, password: String, remember: bool) -> void:
	if unlocking.has(id):
		return
	var j := {"done": 0, "total": 1}
	unlocking[id] = j
	var t := Thread.new()
	j["thread"] = t
	t.start(_unlock_worker.bind(id, password, remember, j))


func _unlock_worker(id: String, password: String, remember: bool, j: Dictionary) -> void:
	var folder := USER_CAVES.path_join(id)
	var path := folder.path_join("cave.locked")
	var pub := CaveCrypto.read_public(path)
	var result := {}
	var err := ""
	if pub.is_empty():
		err = "the cave file is damaged"
	else:
		var master: PackedByteArray
		if password == "" and has_saved_key(id):
			master = FileAccess.get_file_as_string(folder.path_join("key.txt")).strip_edges().hex_decode()
		else:
			master = CaveCrypto.master_key(pub, password)
		var r := CaveCrypto.unlock(path, pub, master, j)
		err = r["error"]
		if err == "":
			var files: Dictionary = r["files"]
			var meta = JSON.parse_string(files.get("cave.json", PackedByteArray()).get_string_from_utf8())
			var model_name := str(meta.get("model", "game/cave.glb")) if typeof(meta) == TYPE_DICTIONARY else ""
			var tiled := files.has("game/tiles.json") and files.has("game/tiles.bin")
			if typeof(meta) != TYPE_DICTIONARY or not (tiled or files.has(model_name)):
				err = "the cave inside is incomplete"
			else:
				result = meta
				result["id"] = id
				result["folder"] = ProjectSettings.globalize_path(folder)
				if tiled:   # streamed tile format: kept in memory, never written to disk
					result["_tiles_index"] = files["game/tiles.json"].get_string_from_utf8()
					result["_tiles_bin"] = files["game/tiles.bin"]
					result["_notes_key"] = CaveCrypto.hmac_sha256(master, "cave-notes".to_utf8_buffer())
				else:
					result["_model_bytes"] = files[model_name]
				if remember:
					var kf := FileAccess.open(folder.path_join("key.txt"), FileAccess.WRITE)
					kf.store_string(master.hex_encode())
		elif password == "" and has_saved_key(id):
			err = "the remembered password no longer works"
	call_deferred("_on_unlock_done", id, result, err)


func _on_unlock_done(id: String, cave: Dictionary, err: String) -> void:
	(unlocking[id]["thread"] as Thread).wait_to_finish()
	unlocking.erase(id)
	if err != "" and has_saved_key(id):
		forget_key(id)
	unlocked.emit(id, cave, err)


func importing() -> bool:
	for p in imports:
		if imports[p]["state"] == "importing":
			return true
	return false


## file path -> stamp, for caves that came from .cave files.
func _imported_files() -> Dictionary:
	var out := {}
	var d := DirAccess.open(USER_CAVES)
	if d:
		for id in d.get_directories():
			var o := _origin(id)
			if o.get("source", "") == "file":
				out[o.get("file", "")] = o.get("stamp", "")
	return out


## Saved with the new copy, before it takes the old one's place.
static func _save_origin(folder: String, j: Dictionary) -> void:
	if not j.has("origin"):
		return
	var f := FileAccess.open(folder.path_join("origin.json"), FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(j["origin"]))


func _origin(id: String) -> Dictionary:
	var p := USER_CAVES.path_join(id).path_join("origin.json")
	if not FileAccess.file_exists(p):
		return {}
	var o = JSON.parse_string(FileAccess.get_file_as_string(p))
	return o if typeof(o) == TYPE_DICTIONARY else {}


func _on_install_done(id: String, err: String) -> void:
	if not _jobs.has(id):
		return
	var j: Dictionary = _jobs[id]
	(j["thread"] as Thread).wait_to_finish()
	_thumbs.erase(id)
	if is_ledger(id) and not j.get("keep", false):
		_forget_partial(id)
	if err == "" and not is_ledger(id):
		var f := FileAccess.open(USER_CAVES.path_join(id).path_join("origin.json"), FileAccess.WRITE)
		if f:
			f.store_string(JSON.stringify({"source": "catalog", "catalog": catalog_entry(id).get("catalog", "")}))
	if j.has("delete"):
		_jobs.erase(id)
		delete_download(id)
	elif err == "" or err == "cancelled":
		_jobs.erase(id)
	else:
		_fail(id, err)


func _fail(id: String, message: String) -> void:
	if not _jobs.has(id):
		_jobs[id] = {"cancel": false}
	var j: Dictionary = _jobs[id]
	var http = j.get("http")
	if http is HTTPRequest:
		http.queue_free()
	j["http"] = null
	j["state"] = "failed"
	j["error"] = message
	push_warning("Cave %s: %s" % [id, message])


# ---------------------------------------------------------------- helpers

func _clean_leftovers() -> void:
	var d := DirAccess.open(DOWNLOADS)
	if d:
		for f in d.get_files():
			if not _partials.has(f.trim_suffix(".json").trim_suffix(".cave.part")):
				d.remove(f)
	d = DirAccess.open(USER_CAVES)
	if d:
		d.include_hidden = true
		for sub in d.get_directories():
			var path := USER_CAVES.path_join(sub)
			if sub.begins_with("."):
				_remove_tree(path)
			elif _safe_key(sub) and (d.file_exists(sub.path_join(DELETING)) or is_ledger(sub)
					and not d.file_exists(sub.path_join("cave.json")) and not d.file_exists(sub.path_join("locked.json"))):
				_delete_folder(sub)


static func _safe_id(id: String) -> bool:
	if id == "" or id.length() > 64:
		return false
	for ch in id:
		if not (ch in "abcdefghijklmnopqrstuvwxyz0123456789-_"):
			return false
	return true


## A folder name this game makes: a cave's id, or a CaveLedger package id with its prefix.
static func _safe_key(key: String) -> bool:
	return _safe_id(key.trim_prefix(LEDGER_KEY))


static func _safe_zip_path(name: String) -> bool:
	if name.begins_with("/") or name.begins_with("\\") or name.contains(":") or name.contains("\\"):
		return false
	for part in name.split("/"):
		if part == ".." or part == ".":
			return false
	return true


## Delete a folder and everything in it (only ever used inside user://). False when something is still there.
static func _remove_tree(path: String) -> bool:
	if not path.begins_with("user://"):
		return false
	if not DirAccess.dir_exists_absolute(path):
		return true
	var d := DirAccess.open(path)
	if d == null:
		return false
	d.include_hidden = true
	var all_gone := true
	for f in d.get_files():
		if f != DELETING:
			all_gone = d.remove(f) == OK and all_gone
	for sub in d.get_directories():
		all_gone = _remove_tree(path.path_join(sub)) and all_gone
	if not all_gone:
		return false
	if d.file_exists(DELETING):          # last, so that an unfinished delete can be told from a cave
		d.remove(DELETING)
	return DirAccess.remove_absolute(path) == OK


static func _result_text(result: int) -> String:
	match result:
		HTTPRequest.RESULT_CANT_CONNECT, HTTPRequest.RESULT_CANT_RESOLVE:
			return "no connection"
		HTTPRequest.RESULT_TIMEOUT:
			return "timed out"
		HTTPRequest.RESULT_DOWNLOAD_FILE_WRITE_ERROR:
			return "could not save the file (disk full?)"
		HTTPRequest.RESULT_TLS_HANDSHAKE_ERROR:
			return "secure connection failed"
		_:
			return "network error %d" % result
