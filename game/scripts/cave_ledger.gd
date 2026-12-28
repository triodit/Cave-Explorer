class_name CaveLedger
extends Node
## Private caves from CaveLedger (https://caveledger.org): sign in, list the caves this account may
## open, download them. The agreed interface is described in docs/caveledger-api.md.
##
## - Sign-in happens in the player's own browser. The game never sees the password. The browser hands a
##   one-time code to a small listener on this computer (127.0.0.1), and the game trades it for a token
##   (OAuth 2.0 authorization code with PKCE, RFC 8252 and RFC 7636).
## - The token and the list are kept in memory only. Closing the game ends the session.
## - The server decides what an account may open, on every request. The game never does.
##
## Command line (after "--"): --caveledger=http://127.0.0.1:PORT  use a test server on this computer

signal changed                         ## the sign-in state or the list changed: redraw

const CLIENT_ID := "cave-explorer"
const SCOPE := "packages:read"
const HELP_URL := "https://lylewashington.com/help/?topic=caving"
const SIGN_IN_SECONDS := 300.0         ## how long to wait for the browser
const STALL_SECONDS := 30.0            ## no data for this long: the connection is dead
const BUSY_SECONDS := 600.0            ## how long to wait for the server's one-download-at-a-time rule
const RETRIES := 5                     ## tries in a row without any progress
const MAX_LIST_BYTES := 8_000_000
const MAX_PACKAGE_BYTES := 100_000_000_000
const MAX_LOCKED_BYTES := 1_000_000_000
const FORMATS := ["tiles-v1", "model", "locked-v1"]

const ENDED := "Your CaveLedger sign-in has ended. Sign in again to continue."
const DISABLED := "This account can't be used. Contact the CaveLedger administrator."
const OFFLINE := "Can't reach CaveLedger. Caves on this computer still work."
const GONE := "This cave is no longer available to your account."
const BUSY := "This file isn't available right now. Please try again later."

## "out", "waiting" (for the browser), "exchanging", "in"
var state := "out"
var message := ""                      ## what went wrong or happened, for the menu
var message_bad := false
var needs_help := false                ## show the "Get help" button
var display_name := ""
var entries: Array = []                ## caves this account may open, in the shape CaveStore uses
var listed := false                    ## entries is a list the server gave us in this session
var skipped := 0                       ## entries in the list this version could not understand
var loading := false

## How to show the browser. Tests put their own function here.
var open_browser: Callable = OS.shell_open

var _base := ""
var _token := ""
var _token_until := 0.0
var _session := 0                      ## goes up at every sign-in and sign-out; late answers are dropped
var _server: TCPServer
var _peers := []                       ## [{"peer", "text", "since"}]
var _verifier := ""
var _state_word := ""
var _redirect := ""
var _sign_in_url := ""
var _deadline := 0.0


func _ready() -> void:
	_base = str(ProjectSettings.get_setting("cave_explorer/caveledger_url", "")).trim_suffix("/")
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--caveledger="):
			_base = arg.trim_prefix("--caveledger=").trim_suffix("/")
	if not (_base.begins_with("https://") or _base.begins_with("http://127.0.0.1:")):
		if _base != "":
			push_warning("CaveLedger address must start with https://")
		_base = ""


## False when no address is set: the menu then leaves CaveLedger out.
func available() -> bool:
	return _base != ""


static func user_agent() -> String:
	return "CaveExplorer/" + str(ProjectSettings.get_setting("application/config/version", "dev"))


# ---------------------------------------------------------------- signing in

func sign_in() -> void:
	if state == "waiting":
		open_browser.call(_sign_in_url)
		return
	if state != "out" or not available():
		return
	_server = TCPServer.new()
	if _server.listen(0, "127.0.0.1") != OK:
		_server = null
		_say("Could not start signing in: this computer did not allow a local connection.", true)
		return
	_session += 1
	var random := Crypto.new()
	_verifier = _base64url(random.generate_random_bytes(32))
	_state_word = _base64url(random.generate_random_bytes(32))
	_redirect = "http://127.0.0.1:%d/callback" % _server.get_local_port()
	_sign_in_url = _base + "/app/authorize?" + _form({
		"response_type": "code", "client_id": CLIENT_ID, "redirect_uri": _redirect, "scope": SCOPE,
		"state": _state_word, "code_challenge": challenge(_verifier), "code_challenge_method": "S256"})
	_deadline = _now() + SIGN_IN_SECONDS
	state = "waiting"
	_say("")
	open_browser.call(_sign_in_url)


func cancel_sign_in() -> void:
	if state in ["waiting", "exchanging"]:
		_end_session()
		_say("")


static func challenge(verifier: String) -> String:
	return _base64url(verifier.sha256_buffer())


static func _base64url(b: PackedByteArray) -> String:
	return Marshalls.raw_to_base64(b).replace("+", "-").replace("/", "_").rstrip("=")


static func _form(fields: Dictionary) -> String:
	var parts := PackedStringArray()
	for k in fields:
		parts.append(str(k).uri_encode() + "=" + str(fields[k]).uri_encode())
	return "&".join(parts)


static func _now() -> float:
	return Time.get_ticks_msec() / 1000.0


func _process(_delta: float) -> void:
	if state == "in" and _now() > _token_until:
		_session_ended(ENDED)
	if _server == null:
		return
	if state == "waiting" and _now() > _deadline:
		_end_session()
		_say("Signing in took too long. Please try again.", true)
		return
	while _server and _server.is_connection_available():
		_peers.append({"peer": _server.take_connection(), "text": "", "since": _now()})
	for p in _peers.duplicate():
		_serve(p)
		if _server == null:
			return


## Read one browser request to our listener. Browsers also open spare connections and ask for icons:
## only a callback with our own state word counts, everything else is ignored.
func _serve(p: Dictionary) -> void:
	var peer: StreamPeerTCP = p["peer"]
	peer.poll()
	if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED or _now() - p["since"] > 20.0:
		_peers.erase(p)
		return
	var n := peer.get_available_bytes()
	if n > 0:
		p["text"] += peer.get_data(mini(n, 8192))[1].get_string_from_ascii()
	if p["text"].length() > 16384:
		_peers.erase(p)
		peer.disconnect_from_host()
		return
	if not p["text"].contains("\r\n\r\n"):
		return
	_peers.erase(p)
	var request: PackedStringArray = p["text"].get_slice("\r\n", 0).split(" ")
	var target := request[1] if request.size() == 3 and request[0] == "GET" else ""
	var q := {}
	if target.get_slice("?", 0) == "/callback":
		for pair in target.substr(target.find("?") + 1).split("&"):
			q[pair.get_slice("=", 0).uri_decode()] = pair.substr(pair.find("=") + 1).replace("+", " ").uri_decode()
	if state != "waiting" or q.get("state", "") != _state_word:
		_answer(peer, "404 Not Found", "Nothing to see here", "Go back to Cave Explorer and sign in from there.")
		return
	if str(q.get("code", "")) != "" and not q.has("error"):
		_answer(peer, "200 OK", "Almost done", "Go back to Cave Explorer. You can close this tab.")
		_stop_listening()
		_exchange(q["code"])
		return
	_answer(peer, "200 OK", "Not signed in", "Nothing was shared with Cave Explorer. You can close this tab.")
	_end_session()
	DisplayServer.window_request_attention()
	_say("Sign-in was cancelled in the browser." if q.get("error", "") == "access_denied" else "CaveLedger could not sign you in. Please try again.",
			q.get("error", "") != "access_denied")


static func _answer(peer: StreamPeerTCP, status: String, title: String, text: String) -> void:
	var body := ("<!doctype html><html lang=\"en\"><meta charset=\"utf-8\"><title>Cave Explorer</title>" +
		"<body style=\"font:20px sans-serif;background:#121419;color:#eee;text-align:center;padding-top:20vh\">" +
		"<h1 style=\"color:#fac759\">%s</h1><p>%s</p></body></html>") % [title, text]
	var head := ("HTTP/1.1 %s\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nCache-Control: no-store\r\n" +
		"Referrer-Policy: no-referrer\r\nConnection: close\r\n\r\n") % [status, body.to_utf8_buffer().size()]
	peer.put_data((head + body).to_utf8_buffer())
	peer.disconnect_from_host()


func _stop_listening() -> void:
	if _server:
		_server.stop()
	_server = null
	_peers.clear()


func _exchange(code: String) -> void:
	state = "exchanging"
	changed.emit()
	var mine := _session
	var r := await _call("/api/v1/token", HTTPClient.METHOD_POST, _form({
		"grant_type": "authorization_code", "client_id": CLIENT_ID, "code": code,
		"redirect_uri": _redirect, "code_verifier": _verifier}))
	if mine != _session:
		return
	_verifier = ""
	var d: Dictionary = r["json"]
	if r["code"] != 200 or str(d.get("access_token", "")) == "" or str(d.get("token_type", "")).to_lower() != "bearer":
		_end_session()
		if r["code"] == 403:
			_disabled()
		else:
			_say(OFFLINE if r["code"] == 0 else "CaveLedger could not sign you in. Please try again.", true)
		return
	_token = str(d["access_token"])
	_token_until = _now() + clampf(_number(d.get("expires_in")), 60.0, 86400.0)
	display_name = _line(d.get("display_name", ""), 60)
	state = "in"
	_say("")
	DisplayServer.window_request_attention()
	refresh()


# ---------------------------------------------------------------- the list

func refresh() -> void:
	if state != "in" or loading:
		return
	loading = true
	changed.emit()
	var mine := _session
	var r := await _call("/api/v1/packages")
	if mine != _session:
		return
	loading = false
	if r["code"] == 200 and r["json"].get("packages") is Array:
		_read_list(r["json"]["packages"])
		listed = true
		_say("")
	else:
		_problem(r["code"], r["json"])


func _read_list(packages: Array) -> void:
	entries = []
	skipped = 0
	var seen := {}
	for p in packages:
		var e := read_entry(p)
		if e.is_empty() or seen.has(e["id"]):
			skipped += 1
			continue
		seen[e["id"]] = true
		entries.append(e)


## One package from the server as a CaveStore entry, or {} if something required is missing or wrong.
static func read_entry(p: Variant) -> Dictionary:
	if not p is Dictionary:
		return {}
	var pid := str(p.get("package_id", ""))
	var inside := str(p.get("embedded_id", ""))
	var sha := str(p.get("sha256", ""))
	var size := int(_number(p.get("size_bytes")))
	var revision := int(_number(p.get("revision")))
	var title := _line(p.get("title"), 120)
	var format := str(p.get("pack_format", ""))
	if pid.length() > 40 or not CaveStore._safe_id(pid) or not CaveStore._safe_id(inside) or title == "":
		return {}
	if sha.length() != 64 or not sha.is_valid_hex_number() or sha != sha.to_lower() or revision < 1 or size < 1:
		return {}
	var e := {
		"id": CaveStore.LEDGER_KEY + pid, "source": "ledger", "package_id": pid, "cave_id": str(p.get("cave_id", "")),
		"embedded_id": inside, "name": title, "credit": _line(p.get("credit"), 200, "not supplied"),
		"license": _line(p.get("license"), 200, "Private, do not redistribute"), "version": revision,
		"size_bytes": size, "sha256": sha, "variant": _line(p.get("variant"), 40),
		"description": str(p.get("description") if p.get("description") is String else "").left(1000), "unsupported": "",
	}
	if not format in FORMATS or _newer(str(p.get("min_app_version") if p.get("min_app_version") is String else "")):
		e["unsupported"] = "Needs a newer version of Cave Explorer"
	elif size > (MAX_LOCKED_BYTES if format == "locked-v1" else MAX_PACKAGE_BYTES):
		e["unsupported"] = "Too big for this version of Cave Explorer"
	return e


static func _line(v: Variant, most: int, empty := "") -> String:
	var s := (v as String).replace("\n", " ").replace("\r", " ").replace("\t", " ").strip_escapes().strip_edges().left(most) if v is String else ""
	return s if s != "" else empty


static func _number(v: Variant) -> float:
	return float(v) if (v is float or v is int) and is_finite(v) else 0.0


## Is this version number ("0.7.0") above the game's own?
static func _newer(wanted: String) -> bool:
	var a := wanted.get_slice("-", 0).split(".")
	var b := str(ProjectSettings.get_setting("application/config/version", "0")).get_slice("-", 0).split(".")
	for i in 3:
		var x := int(a[i]) if i < a.size() else 0
		var y := int(b[i]) if i < b.size() else 0
		if x != y:
			return x > y
	return false


# ---------------------------------------------------------------- ending the session

## Signs out here at once, and tells the server so the token stops working there too.
func sign_out() -> void:
	if state != "in":
		return
	var old := _token
	_end_session()
	_say("Signed out of CaveLedger.")
	_call("/api/v1/logout", HTTPClient.METHOD_POST, "", old)


func _end_session() -> void:
	_stop_listening()
	_session += 1
	_token = ""
	_verifier = ""
	_state_word = ""
	_sign_in_url = ""
	display_name = ""
	entries = []
	listed = false
	loading = false
	skipped = 0
	state = "out"


func _session_ended(why: String) -> void:
	_end_session()
	_say(why, true)


func _disabled() -> void:
	_session_ended(DISABLED)
	needs_help = true
	changed.emit()


func _say(text: String, bad := false) -> void:
	message = text
	message_bad = bad
	needs_help = false
	changed.emit()


## Act on a failed answer, and return what to tell the player.
func _problem(code: int, body: Dictionary) -> String:
	var err = body.get("error")
	var word := str(err.get("code", "")) if err is Dictionary else ""
	if code == 401:
		_session_ended(ENDED)
		return ENDED
	if code == 403 and word == "account_disabled":
		_disabled()
		return DISABLED
	var text := BUSY
	if code == 0:
		text = OFFLINE
	elif code == 429:
		text = "CaveLedger allows one download at a time. Please try again in a few minutes."
	elif code == 404:
		text = GONE
	elif code == 409:
		text = "This cave was just updated. Please try again."
	elif code == 403:
		text = "CaveLedger refused the request. Please try again later."
	if code in [404, 409]:
		refresh()
	elif code == 0 or not listed:
		_say(text if code != 404 else "CaveLedger does not offer app sign-in yet.", true)
	return text


## The game is closing: tell the server, but never hold the game up for more than two seconds.
func _exit_tree() -> void:
	_stop_listening()
	if _token == "":
		return
	var http := HTTPClient.new()
	var where := _split(_base)
	var until := _now() + 2.0
	http.connect_to_host(where["host"], where["port"], TLSOptions.client() if where["tls"] else null)
	var sent := false
	while _now() < until:
		http.poll()
		var s := http.get_status()
		if s == HTTPClient.STATUS_CONNECTED and not sent:
			http.request(HTTPClient.METHOD_POST, where["path"] + "/api/v1/logout", _headers(_token), "")
			sent = true
		elif not s in [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING, HTTPClient.STATUS_REQUESTING]:
			break
		OS.delay_msec(5)
	_token = ""


# ---------------------------------------------------------------- talking to the server

static func _split(url: String) -> Dictionary:
	var tls := url.begins_with("https://")
	var rest := url.get_slice("://", 1)
	var host := rest.get_slice("/", 0)
	return {"tls": tls, "host": host.get_slice(":", 0), "path": rest.substr(host.length()),
		"port": int(host.get_slice(":", 1)) if host.contains(":") else (443 if tls else 80)}


static func _headers(token: String) -> PackedStringArray:
	var h := PackedStringArray(["User-Agent: " + user_agent(), "Accept: application/json"])
	if token != "":
		h.append("Authorization: Bearer " + token)
	return h


## One small request. Returns {"code": HTTP status or 0 without an answer, "json": Dictionary}.
## Redirects are not followed: the engine would send the token along to wherever they lead.
func _call(path: String, method := HTTPClient.METHOD_GET, form := "", token := _token) -> Dictionary:
	var http := HTTPRequest.new()
	http.timeout = 20.0
	http.max_redirects = 0
	http.body_size_limit = MAX_LIST_BYTES
	add_child(http)
	var headers := _headers(token)
	if form != "":
		headers.append("Content-Type: application/x-www-form-urlencoded")
	if http.request(_base + path, headers, method, form) != OK:
		http.queue_free()
		return {"code": 0, "json": {}}
	var r: Array = await http.request_completed
	http.queue_free()
	var code: int = r[1] if r[0] == HTTPRequest.RESULT_SUCCESS else (500 if r[1] != 0 else 0)
	return {"code": code, "json": _json(r[3])}


static func _json(b: PackedByteArray) -> Dictionary:
	var parser := JSON.new()
	return parser.data if parser.parse(b.get_string_from_utf8()) == OK and parser.data is Dictionary else {}


# ---------------------------------------------------------------- downloading (runs on a worker thread)

func token() -> String:
	return _token


## Download a package to the file part, carrying on from what is already there.
## Returns {"code": 200 when complete, otherwise the HTTP status, 0 for no connection, -1 for a problem
## on this side, "json": the error answer, "error": text for code -1}.
## j: "done" and "note" are updated, "cancel" is watched.
func fetch(entry: Dictionary, part: String, j: Dictionary, with_token: String) -> Dictionary:
	var tries := 0
	var give_up := 0.0
	while true:
		var before := size_of(part)
		var r := _fetch_once(entry, part, j, with_token)
		if r["code"] == 429 and not j["cancel"]:
			# Another download on this account, or our own from before a dropped connection, which the
			# server has not noticed yet: wait as long as it asks, and carry on.
			if give_up == 0.0:
				give_up = _now() + BUSY_SECONDS
			if _now() < give_up:
				j["note"] = "Waiting for your other download to end"
				_pause(clampf(r["wait"], 1.0, 60.0), j)
				continue
			return r
		give_up = 0.0
		if r["code"] != 0 or j["cancel"]:
			return r
		tries = 0 if size_of(part) > before else tries + 1
		if tries > RETRIES:
			return r
		j["note"] = "Connection lost, trying again"
		_pause(pow(2.0, tries) * 0.5, j)
	return {}


static func _pause(seconds: float, j: Dictionary) -> void:
	var until := _now() + seconds
	while _now() < until and not j["cancel"]:
		OS.delay_msec(50)


static func _header(headers: PackedStringArray, name: String) -> String:
	for line in headers:
		if line.get_slice(":", 0).strip_edges().to_lower() == name:
			return line.substr(line.find(":") + 1).strip_edges()
	return ""


static func size_of(path: String) -> int:
	return FileAccess.get_size(path) if FileAccess.file_exists(path) else 0


func _fetch_once(entry: Dictionary, part: String, j: Dictionary, with_token: String) -> Dictionary:
	const LOST := {"code": 0, "json": {}}
	var size: int = entry["size_bytes"]
	var have := size_of(part)
	if have == size:
		return {"code": 200, "json": {}}
	if have > size:
		DirAccess.remove_absolute(part)
		have = 0
	j["done"] = have
	var where := _split(_base)
	var http := HTTPClient.new()
	http.read_chunk_size = 1 << 20
	if http.connect_to_host(where["host"], where["port"], TLSOptions.client() if where["tls"] else null) != OK:
		return LOST
	if not _wait_while(http, [HTTPClient.STATUS_RESOLVING, HTTPClient.STATUS_CONNECTING], j) or http.get_status() != HTTPClient.STATUS_CONNECTED:
		return LOST
	var headers := _headers(with_token)
	headers.append("Accept-Encoding: identity")
	if have > 0:
		headers.append("Range: bytes=%d-" % have)
		headers.append("If-Range: \"%s\"" % entry["sha256"])
	var path := "%s/api/v1/packages/%s/download?revision=%d" % [where["path"], entry["package_id"], entry["version"]]
	if http.request(HTTPClient.METHOD_GET, path, headers) != OK:
		return LOST
	if not _wait_while(http, [HTTPClient.STATUS_REQUESTING], j) or not http.has_response():
		return LOST
	var code := http.get_response_code()
	var answered := http.get_response_headers()        # the engine gives them only once
	var wait := _header(answered, "retry-after")
	var range_sent := _header(answered, "content-range")
	if code != 200 and code != 206:
		var body := PackedByteArray()
		while http.get_status() == HTTPClient.STATUS_BODY and body.size() < 65536 and not j["cancel"]:
			http.poll()
			var b := http.read_response_body_chunk()
			if b.is_empty():
				OS.delay_msec(2)
			body.append_array(b)
		if code == 416:                   # what we have does not fit the file: start over next time
			DirAccess.remove_absolute(part)
		return {"code": code, "json": _json(body), "wait": float(wait) if wait.is_valid_int() else 10.0}
	if code == 200:
		have = 0                          # the server sends all of it, also when we asked for the rest
	else:
		if range_sent != "bytes %d-%d/%d" % [have, size - 1, size]:
			DirAccess.remove_absolute(part)
			return {"code": -1, "error": "CaveLedger sent the wrong part of the file, please try again"}
	if http.get_response_body_length() >= 0 and http.get_response_body_length() != size - have:
		return {"code": -1, "error": "the file on CaveLedger is not the size it should be"}
	var f := FileAccess.open(part, FileAccess.READ_WRITE if code == 206 else FileAccess.WRITE)
	if f == null:
		return {"code": -1, "error": "could not save the file (disk full?)"}
	f.seek_end()
	j["note"] = ""
	j["done"] = have
	var last := _now()
	var begun := last
	var first := have
	while have < size:
		if j["cancel"]:
			return LOST
		http.poll()
		if http.get_status() != HTTPClient.STATUS_BODY:
			return LOST
		var b := http.read_response_body_chunk()
		if b.is_empty():
			if _now() - last > STALL_SECONDS:
				return LOST
			OS.delay_msec(2)
			continue
		last = _now()
		have += b.size()
		if have > size:
			f.close()
			DirAccess.remove_absolute(part)
			return {"code": -1, "error": "the file on CaveLedger is not the size it should be"}
		if not f.store_buffer(b):
			return {"code": -1, "error": "could not save the file (disk full?)"}
		j["done"] = have
		if last - begun > 4.0:            # seconds still to go, at the speed so far
			j["left"] = (size - have) * (last - begun) / (have - first)
	f.close()
	return {"code": 200, "json": {}}


static func _wait_while(http: HTTPClient, busy: Array, j: Dictionary) -> bool:
	var until := _now() + STALL_SECONDS
	while http.get_status() in busy:
		if j["cancel"] or _now() > until:
			return false
		http.poll()
		OS.delay_msec(2)
	return true
