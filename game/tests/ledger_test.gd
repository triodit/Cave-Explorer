extends SceneTree
## Signs in to the mock CaveLedger and goes through what a player can meet: approve, deny, downloads,
## dropped connections, revoked access, sign-out. Uses the game's real menu, store and connection.
##
##   python tools/caveledger-mock/make_test_caves.py CAVES && python tools/caveledger-mock/mock_server.py CAVES
##   Godot --path game --script res://tests/ledger_test.gd -- --no-dev-caves --catalog=EMPTY.json
##         --caveledger=http://127.0.0.1:8777 [--pictures=FOLDER]
## EMPTY.json holds {"caves": []}. Start the mock server fresh for every run. Use an empty user folder: it deletes CaveLedger caves.

var main: Node
var store: CaveStore
var ledger: CaveLedger
var base := ""
var pictures := ""
var failed := 0
var passed := 0
var browser_url := ""


func _initialize() -> void:
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--caveledger="):
			base = arg.trim_prefix("--caveledger=")
		elif arg.begins_with("--pictures="):
			pictures = arg.trim_prefix("--pictures=")
	_run.call_deferred()


func check(what: String, ok: bool, detail: Variant = "") -> void:
	passed += int(ok)
	failed += int(not ok)
	print("%s  %s%s" % ["PASS" if ok else "FAIL", what, "" if ok else "   (%s)" % str(detail)])


func until(test: Callable, seconds := 20.0) -> bool:
	var end := Time.get_ticks_msec() + seconds * 1000
	while Time.get_ticks_msec() < end:
		if test.call():
			return true
		await process_frame
	return false


## The browser's part: one request, redirects not followed. Returns [status, headers, body].
func web(url: String, form := "") -> Array:
	var http := HTTPRequest.new()
	http.max_redirects = 0
	http.timeout = 10
	root.add_child(http)
	http.request(url, ["Content-Type: application/x-www-form-urlencoded"], HTTPClient.METHOD_POST if form != "" else HTTPClient.METHOD_GET, form)
	var r: Array = await http.request_completed
	http.queue_free()
	var to := ""
	for h in r[2]:
		if h.to_lower().begins_with("location:"):
			to = h.substr(9).strip_edges()
	return [r[1], to, r[3].get_string_from_utf8()]


func mock(settings: String) -> Dictionary:
	return JSON.parse_string((await web(base + "/mock/set", settings))[2])


func answer(user: String, choice := "approve") -> String:
	var form := browser_url.get_slice("?", 1) + "&user=%s&choice=%s" % [user, choice]
	return (await web(base + "/app/authorize", form))[1]


func sign_in(user: String) -> bool:
	ledger.sign_in()
	await web(await answer(user))
	return await until(func(): return ledger.state == "in" and ledger.listed)


func state_of(id: String) -> String:
	for e in store.caves():
		if e["id"] == id:
			return e["state"]
	return "absent"


func settle(id: String) -> bool:
	return await until(func(): return store.job(id).is_empty() or store.job(id)["state"] == "failed", 60)


func picture(name: String) -> void:
	if pictures == "" or DisplayServer.get_name() == "headless":
		return
	await create_timer(0.5).timeout
	await RenderingServer.frame_post_draw
	DirAccess.make_dir_recursive_absolute(pictures)
	root.get_texture().get_image().save_png(pictures.path_join(name + ".png"))


func opens(info: Dictionary) -> bool:
	var view = main._open_cave(info)
	var done := [false]
	view.loaded.connect(func(): done[0] = true)
	var ok := await until(func(): return done[0], 30)
	await picture("in_" + str(info["id"]).trim_prefix("ledger."))
	main._show_menu()
	return ok


func start() -> void:
	main = load("res://main.tscn").instantiate()
	root.add_child(main)
	await process_frame
	store = main.store
	ledger = main.ledger
	ledger.open_browser = func(url): browser_url = url


func _run() -> void:
	await start()
	for id in store.ledger_caves():
		store.delete_download(id)
	const SMALL := "ledger.p-small"
	const OTHER := "ledger.p-other"
	const LOCKED := "ledger.p-locked"
	const MESCLA := "ledger.p-mescla"

	print("-- signing in")
	check("PKCE matches the example in RFC 7636", CaveLedger.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
	check("starts signed out", ledger.state == "out" and store.caves().is_empty(), store.caves())
	await picture("1_signed_out")
	ledger.sign_in()
	check("the browser gets the approval page", (await web(browser_url))[0] == 200)
	await picture("2_waiting")
	var here := browser_url.uri_decode().get_slice("redirect_uri=", 1).get_slice("&", 0).uri_decode()
	check("a callback with the wrong state is ignored", (await web(here + "?code=x&state=wrong"))[0] == 404 and ledger.state == "waiting")
	check("other pages of the listener show nothing", (await web(here.replace("/callback", "/favicon.ico")))[0] == 404 and ledger.state == "waiting")
	await web(await answer("ann", "deny"))
	check("Deny signs nobody in", ledger.state == "out" and "cancelled" in ledger.message, ledger.message)
	ledger.sign_in()
	ledger.cancel_sign_in()
	check("Cancel stops the listener", ledger.state == "out" and (await web(here))[0] == 0)
	ledger.sign_in()
	ledger._deadline = 0
	await process_frame
	await process_frame
	check("a closed browser times out", ledger.state == "out" and "too long" in ledger.message)
	ledger.sign_in()
	var back := await answer("ann")
	await web(back)
	check("Approve signs in and lists the caves", await until(func(): return ledger.state == "in" and ledger.listed), ledger.message)
	check("the account name shows", ledger.display_name == "Ann (test)")
	check("the used callback no longer answers", (await web(back))[0] == 0)
	check("all permitted caves are listed", ledger.entries.size() >= 4 and state_of(SMALL) == "remote", ledger.entries.size())
	var code := back.get_slice("code=", 1).get_slice("&", 0)
	check("a used code cannot be used again", (await web(base + "/api/v1/token", "grant_type=authorization_code&code=" + code))[0] == 400)
	await picture("3_signed_in")

	print("-- downloads")
	store.download(SMALL)
	await settle(SMALL)
	check("a cave downloads and installs", state_of(SMALL) == "ready", store.job(SMALL))
	store.download(OTHER)
	await settle(OTHER)
	check("a different cave with the same inside id is kept apart", state_of(OTHER) == "ready" and store.installed_info(OTHER)["name"] == "Another tunnel"
			and store.installed_info(SMALL)["name"] == "Test tunnel")
	check("both open", await opens(store.playable(store.installed_info(SMALL))) and await opens(store.installed_info(OTHER)))
	store.download(LOCKED)
	await settle(LOCKED)
	check("a password-protected cave downloads and stays locked", state_of(LOCKED) == "ready" and store.is_locked(LOCKED), store.job(LOCKED))
	store.unlock(LOCKED, "wrong", false)
	check("a wrong password is refused", (await store.unlocked)[2] != "")
	store.unlock(LOCKED, "test-password", false)
	await until(func(): return main.current.get_script() != main.MenuScript, 30)
	check("the right password opens it", main.current.get_script() != main.MenuScript)
	await create_timer(1.0).timeout
	main._show_menu()

	print("-- bad connections")
	await mock("drop_after=300000&drops=3")
	store.download(MESCLA)
	await settle(MESCLA)
	var log: Array = JSON.parse_string((await web(base + "/mock/log"))[2])
	var ranges := log.filter(func(l): return "p-mescla" in l["path"]).map(func(l): return l["range"])
	check("a dropped download carries on where it was", state_of(MESCLA) == "ready" and ranges.size() == 4 and ranges[0] == "" and ranges[1] != "", [store.job(MESCLA), ranges])
	check("the resumed cave opens", await opens(store.installed_info(MESCLA)))
	store.delete_download(MESCLA)
	await mock("slow=0.05")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 100000)
	await picture("4_downloading")
	await mock("fail=503&drops=1&drop_after=1")
	await settle(MESCLA)
	check("a server problem is told, and what came stays", store.job(MESCLA).get("error", "") == CaveLedger.BUSY and CaveLedger.size_of(store._part_path(MESCLA)) > 100000, store.job(MESCLA))
	await mock("fail=0&slow=0")
	store.retry(MESCLA)
	await settle(MESCLA)
	check("Try again finishes it", state_of(MESCLA) == "ready", store.job(MESCLA))
	store.delete_download(MESCLA)
	await mock("slow=0.05")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 50000)
	store.cancel(MESCLA)
	await settle(MESCLA)
	check("Cancel leaves nothing behind", state_of(MESCLA) == "remote" and CaveLedger.size_of(store._part_path(MESCLA)) == 0)
	await mock("slow=0&corrupt=1")
	store.download(MESCLA)
	await settle(MESCLA)
	check("a damaged file is refused", "sha256" in store.job(MESCLA).get("error", "") and store.installed_info(MESCLA).is_empty(), store.job(MESCLA))
	await mock("corrupt=0")
	store.retry(MESCLA)
	await settle(MESCLA)
	check("and downloads again from the start", state_of(MESCLA) == "ready", store.job(MESCLA))

	if state_of("ledger.p-big") == "remote":        # any larger real package, put in the caves folder as big.cave
		await mock("drop_after=15000000&drops=2")
		var t0 := Time.get_ticks_msec()
		store.download("ledger.p-big")
		await settle("ledger.p-big")
		check("a bigger cave, dropped twice (%.1f s)" % ((Time.get_ticks_msec() - t0) / 1000.0), state_of("ledger.p-big") == "ready", store.job("ledger.p-big"))

	print("-- one at a time")
	for id in [MESCLA, OTHER, LOCKED]:
		store.delete_download(id)
	await mock("slow=0.01")
	for id in [MESCLA, OTHER, LOCKED]:
		store.download(id)
	await until(func(): return store.job(MESCLA).get("done", 0) > 0)
	check("a second download waits for the first", store.job(MESCLA)["state"] == "downloading" and store.job(OTHER)["state"] == "queued")
	await picture("4b_queued")
	store.cancel(LOCKED)
	check("a waiting one can be cancelled", state_of(LOCKED) == "remote")
	store.download(LOCKED)
	for id in [MESCLA, OTHER, LOCKED]:
		await settle(id)
	await create_timer(0.4).timeout
	check("a picture replaces the words that stood in for it", main.current._cards[MESCLA]["pic"].get_children().all(func(n): return not n.visible))
	check("then they all arrive", [MESCLA, OTHER, LOCKED].all(func(id): return state_of(id) == "ready"), store._jobs)
	store.delete_download(MESCLA)
	await mock("slow=0")
	await mock("linger=3&drop_after=300000&drops=1")
	store.download(MESCLA)
	check("told to wait after a dropped connection, it says so", await until(func(): return "Waiting" in str(store.job(MESCLA).get("note", ""))))
	await settle(MESCLA)
	check("and carries on by itself", state_of(MESCLA) == "ready", store.job(MESCLA))
	await mock("linger=0")
	await create_timer(3.0).timeout

	print("-- closing the game half way")
	store.delete_download(MESCLA)
	await mock("slow=0.05")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 100000)
	main.free()                              # what quitting does to the game
	check("closing signs out", (await mock("slow=0"))["tokens"] == 0)
	await start()
	var kept := CaveLedger.size_of(store._part_path(MESCLA))
	check("the half download is still there, but nothing can be got without signing in", kept > 100000 and state_of(MESCLA) == "absent" and ledger.state == "out", kept)
	await sign_in("ben")
	check("another account without access does not see it", state_of(MESCLA) == "absent")
	ledger._end_session()
	await sign_in("ann")
	check("after signing in it shows as paused", store.caves().any(func(e): return e["id"] == MESCLA and e.get("partial", 0) == kept))
	await picture("4c_paused")
	store.download(MESCLA)
	await settle(MESCLA)
	log = JSON.parse_string((await web(base + "/mock/log"))[2])
	check("Continue gets only the rest", state_of(MESCLA) == "ready" and log.filter(func(l): return "p-mescla" in l["path"])[-1]["range"] == "bytes=%d-" % kept, store.job(MESCLA))
	check("and leaves nothing behind", DirAccess.get_files_at(CaveStore.DOWNLOADS).is_empty(), DirAccess.get_files_at(CaveStore.DOWNLOADS))

	print("-- a new revision")
	await mock("replace=p-small:test-tunnel-v2.cave")
	store.delete_download(SMALL)
	store.download(SMALL)
	await settle(SMALL)
	check("an old revision is refused and the list reloads", "updated" in store.job(SMALL).get("error", "") and await until(func(): return store.catalog_entry(SMALL).get("version") == 2), store.job(SMALL))
	store.retry(SMALL)
	await settle(SMALL)
	check("then the new one downloads", state_of(SMALL) == "ready" and store.installed_info(SMALL)["version"] == 2, store.job(SMALL))
	await mock("replace=p-small:test-tunnel-small.cave")
	ledger.refresh()
	await until(func(): return state_of(SMALL) == "update")
	check("a newer revision shows as an update", state_of(SMALL) == "update")
	await mock("corrupt=1")
	store.download(SMALL)
	await settle(SMALL)
	check("a failed update keeps the old copy", store.installed_info(SMALL).get("version") == 2 and store.job(SMALL)["state"] == "failed")
	await mock("corrupt=0")
	store.retry(SMALL)
	await settle(SMALL)
	check("a good update replaces it", state_of(SMALL) == "ready" and store.installed_info(SMALL)["version"] == 3, store.job(SMALL))

	print("-- lists with odd entries")
	await mock("extra=" + JSON.stringify([
		{"package_id": "../evil"}, "text", {"package_id": "p-other", "title": "again"},
		{"package_id": "p-new", "embedded_id": "x", "title": "From the future", "revision": 1, "size_bytes": 5, "sha256": "a".repeat(64), "pack_format": "tiles-v9"},
		{"package_id": "p-huge", "embedded_id": "x", "title": "Huge", "revision": 1, "size_bytes": 100000000001, "sha256": "a".repeat(64), "pack_format": "tiles-v1", "license": null},
		{"package_id": "p-large", "embedded_id": "x", "title": "Large", "revision": 1, "size_bytes": 7800000000, "sha256": "a".repeat(64), "pack_format": "tiles-v1"},
		{"package_id": "p-large-locked", "embedded_id": "x", "title": "Large locked", "revision": 1, "size_bytes": 1000000001, "sha256": "a".repeat(64), "pack_format": "locked-v1"},
	]).uri_encode())
	ledger.refresh()
	await until(func(): return ledger.skipped > 0)
	check("broken entries are left out", ledger.skipped == 3, ledger.skipped)
	check("a missing licence reads as private", store.catalog_entry("ledger.p-huge").get("license") == "Private, do not redistribute")
	check("unknown formats and too big files cannot be downloaded", store.catalog_entry("ledger.p-new")["unsupported"] != "" and store.catalog_entry("ledger.p-huge")["unsupported"] != "")
	store.download("ledger.p-new")
	check("above 2 GB is fine, except with a password", store.catalog_entry("ledger.p-large")["unsupported"] == "" and store.catalog_entry("ledger.p-large-locked")["unsupported"] != "")
	check("... also not by force", store.job("ledger.p-new").is_empty())
	await picture("5_odd_entries")
	await mock("extra=[]")

	print("-- access changes")
	store.delete_download(MESCLA)
	await mock("revoke=ann:p-mescla")
	await mock("revoke=ann:p-other")
	store.download(MESCLA)
	await settle(MESCLA)
	check("revoked access stops a new download", store.job(MESCLA).get("error", "") == CaveLedger.GONE, store.job(MESCLA))
	store.cancel(MESCLA)
	await until(func(): return state_of(MESCLA) == "absent")
	check("the revoked cave leaves the list, a downloaded one stays", state_of(MESCLA) == "absent" and state_of(OTHER) == "ready"
			and store.caves().any(func(e): return e["id"] == OTHER and e.has("unlisted")))
	await picture("6_revoked")
	await mock("grant_seconds=ann:p-mescla:2")
	ledger.refresh()
	check("a grant with an end shows", await until(func(): return state_of(MESCLA) == "remote"))
	await create_timer(2.2).timeout
	ledger.refresh()
	check("and goes when it ends", await until(func(): return state_of(MESCLA) == "absent"))
	await mock("grant=ann:p-mescla&slow=0.05")
	ledger.refresh()
	await until(func(): return state_of(MESCLA) == "remote")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 100000)
	await mock("expire_tokens=1&drops=1&drop_after=1")
	await settle(MESCLA)
	check("an ended session is told, and the half download stays", ledger.state == "out" and ledger.message == CaveLedger.ENDED and CaveLedger.size_of(store._part_path(MESCLA)) > 100000, ledger.message)
	await picture("7_session_ended")
	await mock("slow=0")
	check("signing in again works", await sign_in("ann"))
	store.retry(MESCLA)
	await settle(MESCLA)
	log = JSON.parse_string((await web(base + "/mock/log"))[2])
	check("and the download carries on", state_of(MESCLA) == "ready" and log.filter(func(l): return "p-mescla" in l["path"])[-1]["range"] != "", store.job(MESCLA))
	check("without a token nothing is given out", (await web(base + "/api/v1/packages"))[0] == 401 and (await web(base + "/api/v1/packages/p-small/download?revision=3"))[0] == 401)

	print("-- signing out")
	store.delete_download(MESCLA)
	await mock("slow=0.05")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 50000)
	main.current._sign_out(false)
	await settle(MESCLA)
	check("sign-out clears the list and half downloads", ledger.state == "out" and ledger.entries.is_empty() and ledger.token() == "" and CaveLedger.size_of(store._part_path(MESCLA)) == 0)
	check("downloaded caves stay", state_of(SMALL) == "ready" and state_of(OTHER) == "ready")
	await create_timer(0.5).timeout
	check("the server forgot the token", (await mock("slow=0"))["tokens"] == 0)
	check("nothing about the session is on disk", not _on_disk("access_token") and not _on_disk("Ann (test)"))
	check("another account sees only its own cave", await sign_in("ben") and ledger.entries.size() == 1 and ledger.entries[0]["package_id"] == "p-other")
	main.current._sign_out(true)
	check("sign out and delete removes them", store.ledger_caves().is_empty())

	print("-- deleting")
	await sign_in("ann")
	store.download(SMALL)
	await settle(SMALL)
	await mock("slow=0.05")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 50000)
	main.current._sign_out(true)
	await mock("slow=0")
	await settle(MESCLA)
	check("nothing stays when a download was running", store.ledger_caves().is_empty() and not store.has_partials())
	await sign_in("ann")
	store.download(SMALL)
	await settle(SMALL)
	store.download(MESCLA)
	await settle(MESCLA)
	var folder := CaveStore.USER_CAVES.path_join(MESCLA)
	var was := state_of(MESCLA)
	CaveStore._mark_deleting(folder)               # as when a file was still open, and the game was closed then
	check("a cave that is being deleted is not listed", was == "ready" and state_of(MESCLA) == "remote", state_of(MESCLA))
	var half := CaveStore.USER_CAVES.path_join("ledger.p-half")
	DirAccess.make_dir_recursive_absolute(half.path_join("game"))
	FileAccess.open(half.path_join("game/tiles.bin"), FileAccess.WRITE).store_string("left by an older version")
	store._clean_leftovers()
	check("the next start removes the rest, and only that", store.ledger_caves() == PackedStringArray([SMALL]) and state_of(SMALL) == "ready", store.ledger_caves())
	CaveStore._mark_deleting(CaveStore.USER_CAVES.path_join(SMALL))
	store._deleting[SMALL] = 0
	store.delete_download(SMALL)
	store.download(SMALL)
	await settle(SMALL)
	await create_timer(1.0).timeout
	check("a cave downloaded again after deleting stays", state_of(SMALL) == "ready" and store.stuck_deletes() == 0, state_of(SMALL))
	main.current._sign_out(true)
	check("an account without caves is not an error", await sign_in("new") and ledger.entries.is_empty() and not ledger.message_bad)
	await picture("8_no_caves")
	main.current._sign_out(false)
	await sign_in("off")
	await mock("disable=off")
	ledger.refresh()
	await until(func(): return ledger.state == "out")
	check("a disabled account is told, with help", ledger.message == CaveLedger.DISABLED and ledger.needs_help, ledger.message)
	await picture("9_disabled")
	await sign_in("ann")
	var real := ledger._base
	ledger._base = "http://127.0.0.1:1"
	ledger.refresh()
	await until(func(): return not ledger.loading)
	check("no connection is told, the session stays", ledger.message == CaveLedger.OFFLINE and ledger.state == "in", ledger.message)
	ledger._base = real

	await mock("slow=0.05")
	store.download(MESCLA)
	await until(func(): return store.job(MESCLA).get("done", 0) > 50000)
	print("%d passed, %d failed. Closing now, signed in and downloading: it must sign out." % [passed, failed])
	quit(mini(failed, 100))


func _on_disk(text: String, folder := "user://") -> bool:
	for f in DirAccess.get_files_at(folder):
		if not f.get_extension() in ["log", "bin"] and FileAccess.get_file_as_bytes(folder.path_join(f)).get_string_from_utf8().contains(text):
			return true
	for d in DirAccess.get_directories_at(folder):
		if _on_disk(text, folder.path_join(d)):
			return true
	return false
