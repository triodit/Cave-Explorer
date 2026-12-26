extends CanvasLayer
## A guided test against a real CaveLedger test site, for a person who types the passwords in the browser.
## The game does the checking and writes a report. Only in test builds: "tests" is left out of releases.
##
##   CaveExplorer.exe -- --caveledger=https://test.caveledger.org --ledger-session
##
##   CaveExplorer.exe -- --ledger-live        the short check on the live site: one account that sees exactly the five
##                                            test caves: those of tools/caveledger-mock and Joint Mitnor, 40 MB (it stops for any other account)
##
##   CaveExplorer.exe -- --ledger-delete      only the last step of that check: sign out and delete, right after a cave was open
##
## The long test expects the accounts test-both, test-none, test-expiring and test-disable. It deletes the CaveLedger caves
## it downloaded, and nothing else. The report holds no password, code or token.

signal picked(what: String)

var main: Node
var store: CaveStore
var ledger: CaveLedger
var _title: Label
var _text: Label
var _row: HBoxContainer
var _lines := PackedStringArray()
var _failed := 0
var _passed := 0
var _skipped := 0
var _link := ""
var _last_state := ""
var _file := OS.get_system_dir(OS.SYSTEM_DIR_DOCUMENTS).path_join("CaveLedger test report.txt")


func _ready() -> void:
	layer = 100
	if "--ledger-delete" in OS.get_cmdline_user_args():
		_file = _file.get_base_dir().path_join("CaveLedger delete report.txt")
	elif "--ledger-live" in OS.get_cmdline_user_args():
		_file = _file.get_base_dir().path_join("CaveLedger live report.txt")
	for arg in OS.get_cmdline_user_args():
		if arg.begins_with("--report="):
			_file = arg.trim_prefix("--report=")
	var panel := PanelContainer.new()
	var box := StyleBoxFlat.new()
	box.bg_color = Color(0.05, 0.16, 0.24, 0.97)
	box.border_color = Color(0.98, 0.78, 0.35)
	box.set_border_width_all(3)
	box.set_content_margin_all(18)
	panel.add_theme_stylebox_override("panel", box)
	add_child(panel)
	panel.set_anchors_and_offsets_preset(Control.PRESET_BOTTOM_WIDE)
	panel.grow_vertical = Control.GROW_DIRECTION_BEGIN
	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 10)
	panel.add_child(col)
	_title = Label.new()
	_title.add_theme_font_size_override("font_size", 28)
	_title.add_theme_color_override("font_color", Color(0.98, 0.78, 0.35))
	col.add_child(_title)
	_text = Label.new()
	_text.add_theme_font_size_override("font_size", 22)
	_text.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	col.add_child(_text)
	_row = HBoxContainer.new()
	_row.add_theme_constant_override("separation", 14)
	col.add_child(_row)
	if "--ledger-delete" in OS.get_cmdline_user_args():
		_live_delete.call_deferred()
	elif "--ledger-live-2" in OS.get_cmdline_user_args():
		_live_2.call_deferred()
	elif "--ledger-live" in OS.get_cmdline_user_args():
		_live_1.call_deferred()
	else:
		_run.call_deferred()


func _show(title: String, text: String, buttons := []) -> void:
	_title.text = title
	_text.text = text
	for c in _row.get_children():
		c.queue_free()
	for b in buttons:
		var btn := Button.new()
		btn.text = "  %s  " % b
		btn.add_theme_font_size_override("font_size", 22)
		btn.pressed.connect(func():
			if b == "Copy the link":
				DisplayServer.clipboard_set(_link)
			else:
				picked.emit(b))
		_row.add_child(btn)
	if "--autopress" in OS.get_cmdline_user_args() and not buttons.is_empty() and not _text.text.begins_with("Waiting") and not "the server computer, in" in _text.text:
		get_tree().create_timer(0.5).timeout.connect(func(): picked.emit(buttons[0]))     # dry runs without a person


func _note(line: String) -> void:
	line = Time.get_time_string_from_system() + "  " + line
	_lines.append(line)
	print(line)
	var f := FileAccess.open(_file, FileAccess.WRITE)     # after every line, so a crash leaves the rest
	if f:
		f.store_string("\n".join(_lines) + "\n")


func check(what: String, ok: bool, detail: Variant = "") -> void:
	_passed += int(ok)
	_failed += int(not ok)
	_note("%s  %s%s" % ["PASS" if ok else "FAIL", what, "" if ok or str(detail) == "" else "   (%s)" % str(detail)])


func until(test: Callable, seconds := 30.0) -> bool:
	var end := Time.get_ticks_msec() + seconds * 1000
	while Time.get_ticks_msec() < end:
		if test.call():
			return true
		await get_tree().process_frame
	return false


func _state_of(id: String) -> String:
	for e in store.caves():
		if e["id"] == id:
			return e["state"]
	return "absent"


func _settle(id: String) -> void:
	await until(func(): return store.job(id).is_empty() or store.job(id)["state"] == "failed", 1800)


## Ask for one sign-in. The browser opens only when the person presses the button, and a step that did not go
## as planned can be tried again: nothing moves on by itself. want: "in" or "out" (Deny).
## Returns true when it went as planned, false when the step was skipped.
func _ask(title: String, account: String, press: String, want := "in") -> bool:
	var before := ""
	while true:
		_show(title, before + "Press the button below. Your browser opens the CaveLedger test site.\n" +
			"There, sign in as  %s  and press  %s.\n" % [account, press.to_upper()] +
			"If the page shows another account, sign out there first, come back here and press the button again.", ["Open the browser", "Skip this step"])
		if await picked == "Skip this step":
			_skipped += 1
			_note("SKIP  " + title)
			return false
		ledger.sign_in()
		_link = ledger._sign_in_url
		_show(title, "Waiting for the browser: sign in as  %s  and press  %s.\nThen come back here." % [account, press.to_upper()],
				["Start this step again", "Copy the link"])
		var again := [false]
		var press_again := func(b): again[0] = b == "Start this step again"
		picked.connect(press_again)
		while not again[0] and ledger.state in ["waiting", "exchanging"]:
			await get_tree().process_frame
		picked.disconnect(press_again)
		if again[0]:
			ledger.cancel_sign_in()
			_note("      started this step again")
			before = ""
			continue
		if ledger.state == "in":
			await until(func(): return not ledger.loading)
			_note("      signed in as \"%s\"" % ledger.display_name)
			if want == "in" and _plain(account) in _plain(ledger.display_name):
				return true
			var ask := "The app is now signed in as \"%s\"." % ledger.display_name
			_show(title, ask + ("\nThis step needed DENY." if want == "out" else "\nThis step needs  %s. Is that the same account?" % account),
					["Try this step again"] + (["Yes, go on"] if want == "in" else []))
			if await picked == "Yes, go on":
				return true
			await _out()
			before = ""
			continue
		_note("      not signed in: %s" % ledger.message)
		if want == "out" and "cancelled" in ledger.message:
			return true
		before = "That did not sign in. The app says: %s\n" % ledger.message
	return false


static func _plain(s: String) -> String:
	return s.to_lower().replace("-", "").replace("_", "").replace(" ", "")


func _opens(info: Dictionary) -> bool:
	var view = main._open_cave(info)
	var done := [false]
	view.loaded.connect(func(): done[0] = true)
	var ok := await until(func(): return done[0], 60)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	await get_tree().create_timer(5.0).timeout
	main._show_menu()
	return ok


func _out() -> void:
	main.current._sign_out(true)
	await get_tree().create_timer(1.0).timeout


## Does the server still take this token?
func _token_works(old: String) -> int:
	return (await ledger._call("/api/v1/packages", HTTPClient.METHOD_GET, "", old))["code"]


func _run() -> void:
	store = main.store
	ledger = main.ledger
	for id in store.ledger_caves():
		store.delete_download(id)
	main._show_menu()
	_note("CaveLedger test, %s, Cave Explorer %s on %s %s" % [Time.get_datetime_string_from_system(), CaveLedger.user_agent(), OS.get_name(), OS.get_version()])
	_note("Site: %s   Graphics: %s" % [ledger._base, RenderingServer.get_video_adapter_name()])
	_show("CaveLedger test", "This checks Cave Explorer against the CaveLedger test site: five short steps, about ten minutes.\n" +
		"The browser opens only when you press a button here. Have their passwords ready.\n" +
		"Steps 4 and 5 also need a command run on the server computer. You can skip any step.", ["Start"])
	await picked

	_note("-- 1. Two caves")
	if await _ask("Step 1 of 5: two caves", "test-both", "Approve"):
		check("Approve signs in", ledger.state == "in")
		await _two_caves()

	_note("-- 2. Deny")
	if await _ask("Step 2 of 5: say no", "test-both", "Deny", "out"):
		check("Deny signs nobody in, and the app says so", ledger.state == "out" and "cancelled" in ledger.message, ledger.message)

	_note("-- 3. No caves, and closing the game")
	if await _ask("Step 3 of 5: an account without caves", "test-none", "Approve"):
		check("the list is empty, without an error", ledger.listed and ledger.entries.is_empty() and ledger.skipped == 0 and not ledger.message_bad,
				"%d caves, %s" % [ledger.entries.size(), ledger.message])
		var old := ledger.token()
		var t0 := Time.get_ticks_msec()
		ledger._exit_tree()          # what closing the game does
		var ms := Time.get_ticks_msec() - t0
		check("closing the game signs out on the server (%d ms)" % ms, await _token_works(old) == 401)
		ledger._end_session()

	_note("-- 4. Access that ends")
	if await _ask("Step 4 of 5: access that ends", "test-expiring", "Approve"):
		await _ends("Now run this on the server computer, in the folder with manage_test.py:\n\n    python .\\manage_test.py arm-expiry --seconds 120\n\n" +
			"The app then waits for the access to end by itself.", false)

	_note("-- 5. An account that is turned off")
	if await _ask("Step 5 of 5: an account that is turned off", "test-disable", "Approve"):
		await _ends("Now run this on the server computer, in the folder with manage_test.py:\n\n    python .\\manage_test.py disable\n\nThe app notices by itself.", true)

	for id in store.ledger_caves():
		store.delete_download(id)
	_note("%d passed, %d failed, %d steps skipped" % [_passed, _failed, _skipped])
	_show("All done: %d passed, %d failed, %d steps skipped" % [_passed, _failed, _skipped],
		"The report is saved as\n%s\nPlease send it to Claude. It holds no passwords." % _file, ["Close", "Show the report"])
	while await picked != "Close":
		OS.shell_show_in_file_manager(_file)
	get_tree().quit(mini(_failed, 100))


func _two_caves() -> void:
	const TITLE := "Step 1 of 5: two caves"
	_show(TITLE, "Signed in. The app downloads both caves, breaks one download on purpose, and opens them. Nothing to do for you.")
	check("two caves are listed, all understood", ledger.entries.size() == 2 and ledger.skipped == 0, "%d listed, %d not understood" % [ledger.entries.size(), ledger.skipped])
	for e in ledger.entries:
		_note("      %s, revision %d, %d bytes, %s, %s%s" % [e["name"], e["version"], e["size_bytes"], e["credit"], e["license"], "" if e["unsupported"] == "" else "  UNSUPPORTED"])
	check("credit and licence are filled in", ledger.entries.all(func(e): return e["credit"] != "not supplied" and not "Private" in e["license"]))
	var list := ledger.entries.duplicate()
	list.sort_custom(func(a, b): return a["size_bytes"] < b["size_bytes"])
	for e in list:
		var id: String = e["id"]
		var from := 0
		if e == list[-1]:
			# break the connection part way, then let the game carry on
			var j := {"done": 0, "note": "", "cancel": false}
			var part := CaveStore._part_path(id)
			var t := Thread.new()
			var word := ledger.token()
			t.start(func(): return ledger.fetch(e, part, j, word))
			await until(func(): return j["done"] > e["size_bytes"] / 3 or not t.is_alive(), 600)
			j["cancel"] = true
			t.wait_to_finish()
			from = CaveLedger.size_of(part)
			store._partials[id] = e["sha256"]
			check("the download broke off part way", from > 0 and from < e["size_bytes"], from)
		var t0 := Time.get_ticks_msec()
		var lowest := [1 << 40]
		store.download(id)
		await until(func():
			if store.job(id).get("state", "") == "downloading" and store.job(id)["done"] > 0:
				lowest[0] = mini(lowest[0], store.job(id)["done"])
			return store.job(id).is_empty() or store.job(id)["state"] == "failed", 1800)
		var s := (Time.get_ticks_msec() - t0) / 1000.0
		check("%s downloads, passes its check and installs (%.1f s, %.1f MB/s)" % [e["name"], s, (e["size_bytes"] - from) / 1e6 / s],
				_state_of(id) == "ready", store.job(id).get("error", _state_of(id)))
		if from > 0:
			check("it carried on at %d bytes instead of starting over" % from, lowest[0] >= from, lowest[0])
		if _state_of(id) == "ready":
			check("%s opens" % e["name"], await _opens(store.installed_info(id)))
	var r := await ledger._call("/api/v1/packages/p-does-not-exist/download?revision=1")
	check("an unknown cave gives 404 not_available", r["code"] == 404 and _word(r) == "not_available", r)
	r = await ledger._call("/api/v1/packages/%s/download?revision=9999" % list[0]["package_id"])
	check("a wrong revision gives 409 revision_changed", r["code"] == 409 and _word(r) == "revision_changed", r)
	check("no token gives 401", await _token_works("") == 401)
	var old := ledger.token()
	main.current._sign_out(false)
	check("sign-out clears the list and keeps the caves", ledger.state == "out" and ledger.entries.is_empty() and store.ledger_caves().size() == 2)
	await get_tree().create_timer(1.5).timeout
	check("the server refuses the old token", await _token_works(old) == 401)
	check("a cave still opens when signed out", store.ledger_caves().size() > 0 and await _opens(store.installed_info(store.ledger_caves()[0])))


static func _word(r: Dictionary) -> String:
	return str(r["json"]["error"].get("code", "")) if r["json"].get("error") is Dictionary else ""


## Wait for access to stop: the caves leave the list, or the account is turned off.
func _ends(what: String, disabled: bool) -> void:
	var r := [""]
	var press := func(b): r[0] = b
	picked.connect(press)
	var had := ledger.entries.duplicate()
	var old := ledger.token()
	var end := Time.get_ticks_msec() + 15 * 60 * 1000
	_show(_title.text, what, ["Skip this step"])
	var ended := false
	while r[0] == "" and Time.get_ticks_msec() < end and not ended and ledger.state == "in":
		await get_tree().create_timer(3.0).timeout
		ledger.refresh()
		await until(func(): return not ledger.loading)
		if not disabled:
			if ledger.entries.size() > had.size() or (had.is_empty() and not ledger.entries.is_empty()):
				had = ledger.entries.duplicate()
			ended = not had.is_empty() and ledger.listed and ledger.entries.is_empty()
			if not had.is_empty() and not ended:
				_text.text = what + "\n\n%d cave listed. Waiting for the access to end..." % had.size()
	picked.disconnect(press)
	if r[0] != "":
		_skipped += 1
		_note("SKIP  " + _title.text)
	elif disabled:
		check("the app signs out and says the account can't be used", ledger.state == "out" and ledger.message == CaveLedger.DISABLED and ledger.needs_help, ledger.message)
		check("the server says 403 for the old token", await _token_works(old) == 403)
	else:
		check("the cave leaves the list when access ends", ended, "%d listed" % ledger.entries.size())
		if ended:
			var g := await ledger._call("/api/v1/packages/%s/download?revision=%d" % [had[0]["package_id"], had[0]["version"]])
			check("and can no longer be downloaded", g["code"] == 404 and _word(g) == "not_available", g)
	if ledger.state == "in":
		await _out()


# ---------------------------------------------------------------- the short check on the live site

const TEST_CAVES := ["joint-mitnor", "mescla", "test-locked", "test-tunnel", "test-tunnel"]      # by the id inside the file
const LIVE_ACCOUNT := "the live test account"


## Sign in, and go on only with the account that has the five test caves. Somebody's own caves are neither
## touched nor named in the report.
func _ask_live(title: String) -> bool:
	var before := ""
	while true:
		_show(title, before + "Press the button below. Your browser opens CaveLedger.\nThere, sign in as  %s  and press  APPROVE.\n" % LIVE_ACCOUNT +
			"If the page shows your own account, sign out there first.", ["Open the browser"])
		await picked
		ledger.sign_in()
		_link = ledger._sign_in_url
		_show(title, "Waiting for the browser: sign in as  %s  and press  APPROVE.\nThen come back here." % LIVE_ACCOUNT, ["Start this step again", "Copy the link"])
		var again := [false]
		var press_again := func(b): again[0] = b == "Start this step again"
		picked.connect(press_again)
		while not again[0] and ledger.state in ["waiting", "exchanging"]:
			await get_tree().process_frame
		picked.disconnect(press_again)
		if again[0]:
			ledger.cancel_sign_in()
			before = ""
			continue
		await until(func(): return not ledger.loading)
		if ledger.state != "in" or not ledger.listed:
			_note("      not signed in: %s" % ledger.message)
			before = "That did not work. The app says: %s\n" % ledger.message
			if ledger.state == "in":
				main.current._sign_out(false)
			continue
		var inside := ledger.entries.map(func(e): return e["embedded_id"])
		inside.sort()
		if inside == TEST_CAVES and ledger.skipped == 0:
			return true
		_note("      an account with other caves (%d listed, %d not understood): signed out again" % [inside.size(), ledger.skipped])
		before = "That account does not have exactly the five test caves (%d listed). The app signed out again.\n" % inside.size()
		main.current._sign_out(false)
	return false


func _begin() -> void:
	store = main.store
	ledger = main.ledger
	main._show_menu()


func _live_1() -> void:
	_begin()
	for id in store.ledger_caves():
		if store.installed_info(id).get("name", "") in ["Test tunnel", "Another tunnel", "Locked test tunnel", "Mescla Cave passage"]:
			store.delete_download(id)
	_note("CaveLedger live check, %s, %s on %s %s" % [Time.get_datetime_string_from_system(), CaveLedger.user_agent(), OS.get_name(), OS.get_version()])
	_note("Site: %s   Graphics: %s" % [ledger._base, RenderingServer.get_video_adapter_name()])
	_show("CaveLedger live check", "This checks the app on the real CaveLedger site, with test caves only. About five minutes, and two sign-ins.\n" +
		"Half way, the app closes and opens again by itself. That is part of the test.", ["Start"])
	await picked
	_note("-- 1. Five test caves")
	if not await _ask_live("Step 1 of 2"):
		return
	check("Approve signs in and lists exactly the five test caves", true)
	_show("Step 1 of 2", "Signed in. The app downloads and opens the test caves. Nothing to do for you.")
	for e in ledger.entries:                 # left from an earlier try
		store.delete_download(e["id"])
		store.discard_partial(e["id"])
	var small := ledger.entries.filter(func(e): return e["embedded_id"] != "joint-mitnor")
	for e in small:
		store.download(e["id"])
	var most := [0]
	var queued := [store._jobs.values().any(func(j): return j["state"] == "queued")]
	await until(func():
		var states := store._jobs.values().map(func(j): return j["state"])
		most[0] = maxi(most[0], states.count("downloading"))
		queued[0] = queued[0] or "queued" in states
		return states.is_empty() or states.all(func(x): return x == "failed"), 900)
	check("four downloads take turns", most[0] <= 1 and queued[0], most[0])
	for e in small:
		check("%s installs" % e["name"], _state_of(e["id"]) == "ready", store.job(e["id"]).get("error", ""))
	var twins := small.filter(func(e): return e["embedded_id"] == "test-tunnel")
	check("two caves with the same inside id stay apart", store.installed_info(twins[0]["id"]).get("bounds_min") != store.installed_info(twins[1]["id"]).get("bounds_min"))
	for e in small:
		if e["embedded_id"] != "test-locked":
			check("%s opens" % e["name"], await _opens(store.installed_info(e["id"])))
		else:
			store.unlock(e["id"], "test-password", false)
			var u: Array = await store.unlocked
			check("the password opens %s" % e["name"], u[2] == "", u[2])
			await get_tree().create_timer(5.0).timeout
			Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
			main._show_menu()
	_show("Step 1 of 2", "Now the app starts a download and closes half way. It opens again by itself: please wait.")
	var big: Dictionary = ledger.entries.filter(func(e): return e["embedded_id"] == "joint-mitnor")[0]
	store.download(big["id"])
	await until(func(): return store.job(big["id"]).get("done", 0) > big["size_bytes"] / 10 or store.job(big["id"]).get("state", "") in ["", "failed", "verifying"], 300)
	_note("      closing at %d of %d bytes" % [store.job(big["id"]).get("done", 0), big["size_bytes"]])
	var args := OS.get_cmdline_args()
	var cut := args.find("--")
	args = args.slice(0, cut) if cut >= 0 else args
	OS.create_process(OS.get_executable_path(), args + PackedStringArray(["--"]) + OS.get_cmdline_user_args() + PackedStringArray(["--ledger-live-2"]))
	get_tree().quit()


func _live_2() -> void:
	await get_tree().create_timer(3.0).timeout          # the first one may still be closing
	_begin()
	store._find_partials()
	for line in FileAccess.get_file_as_string(_file).split("\n", false):
		_lines.append(line)
		_passed += int("  PASS  " in line)
		_failed += int("  FAIL  " in line)
	_note("-- 2. After closing and opening the app")
	var parts := store._partials.keys()
	check("the half download is still there", parts.size() == 1 and CaveLedger.size_of(CaveStore._part_path(parts[0])) > 0, parts.size())
	check("the app is signed out", ledger.state == "out" and ledger.entries.is_empty())
	check("the downloaded caves are there without signing in", store.ledger_caves().size() == 4, store.ledger_caves().size())
	if not await _ask_live("Step 2 of 2"):
		return
	var big: Dictionary = ledger.entries.filter(func(e): return e["embedded_id"] == "joint-mitnor")[0]
	var id: String = big["id"]
	var from := CaveLedger.size_of(CaveStore._part_path(id))
	check("it shows as paused", store.caves().any(func(e): return e["id"] == id and e.get("partial", 0) > 0))
	_show("Step 2 of 2", "Signed in. The app continues the download. CaveLedger may take up to two minutes to let it: please wait.")
	var t0 := Time.get_ticks_msec()
	var lowest := [1 << 40]
	var waited := [false]
	store.download(id)
	await until(func():
		var j := store.job(id)
		if j.get("state", "") == "downloading" and j["done"] > 0:
			lowest[0] = mini(lowest[0], j["done"])
		waited[0] = waited[0] or "Waiting" in str(j.get("note", ""))
		return j.is_empty() or j["state"] == "failed", 900)
	if not waited[0] and from > 0:
		_note("      speed: %.1f MB/s" % ((big["size_bytes"] - from) / 1000.0 / maxf(Time.get_ticks_msec() - t0, 1)))
	check("the download continues and finishes (%.0f s%s)" % [(Time.get_ticks_msec() - t0) / 1000.0, ", had to wait for CaveLedger" if waited[0] else ""],
			_state_of(id) == "ready", store.job(id).get("error", _state_of(id)))
	check("it carried on at %d bytes instead of starting over" % from, from > 0 and lowest[0] >= from, lowest[0])
	if _state_of(id) == "ready":
		check("%s opens" % big["name"], await _opens(store.installed_info(id)))
	await _delete_all()


## The last step of the live check, right after a cave was on screen: its files may still be open then.
func _delete_all() -> void:
	var old := ledger.token()
	main.current._sign_out(true)
	await get_tree().create_timer(1.5).timeout
	check("the live server refuses the old token", await _token_works(old) == 401)
	check("sign out and delete removes the test caves", store.ledger_caves().is_empty() and not store.has_partials(), _left())
	_note("%d passed, %d failed" % [_passed, _failed])
	_show("All done: %d passed, %d failed" % [_passed, _failed],
		"The report is saved as\n%s\nPlease send it to Claude. It holds no passwords." % _file, ["Close", "Show the report"])
	while await picked != "Close":
		OS.shell_show_in_file_manager(_file)
	get_tree().quit(mini(_failed, 100))


## Only the sign out and delete step: one sign-in, five downloads, one cave opened.
func _live_delete() -> void:
	_begin()
	_note("CaveLedger delete check, %s, %s on %s %s" % [Time.get_datetime_string_from_system(), CaveLedger.user_agent(), OS.get_name(), OS.get_version()])
	_note("Site: %s   Graphics: %s" % [ledger._base, RenderingServer.get_video_adapter_name()])
	_show("CaveLedger delete check", "This checks one thing: that signing out can delete the test caves from this computer.\nAbout two minutes, and one sign-in.", ["Start"])
	await picked
	check("nothing is left from the last check", store.ledger_caves().is_empty(), _left())
	if not await _ask_live("Sign in"):
		return
	_show("Please wait", "Signed in. The app downloads the five test caves, opens one, signs out and deletes them. Nothing to do for you.")
	for e in ledger.entries:
		store.download(e["id"])
	await until(func(): return store._jobs.values().all(func(j): return j["state"] == "failed"), 900)
	check("the five test caves are on this computer", ledger.entries.all(func(e): return _state_of(e["id"]) == "ready"), _left())
	var big: Dictionary = ledger.entries.filter(func(e): return e["embedded_id"] == "joint-mitnor")[0]
	var held: String = ledger.entries.filter(func(e): return e["embedded_id"] != "joint-mitnor")[0]["id"]
	var folder := CaveStore.USER_CAVES.path_join(held)
	var open_file := FileAccess.open(folder.path_join("origin.json"), FileAccess.READ)
	store.delete_download(held)
	if OS.get_name() == "Windows":
		check("a cave with an open file is hidden at once", DirAccess.dir_exists_absolute(folder) and _state_of(held) == "remote", _state_of(held))
		await until(func(): return store.stuck_deletes() == 1, 5)
		check("the app knows that it could not delete it yet", store.stuck_deletes() == 1)
	open_file = null
	check("it is deleted once the file is free", await until(func(): return not DirAccess.dir_exists_absolute(folder), 5))
	check("%s opens" % big["name"], await _opens(store.installed_info(big["id"])))
	await _delete_all()


## What is still on disk from CaveLedger, for the report.
func _left() -> String:
	var out := PackedStringArray()
	for id in store.ledger_caves():
		var folder := CaveStore.USER_CAVES.path_join(id)
		out.append("%s: %s" % [id, ", ".join(DirAccess.get_files_at(folder) +
			(DirAccess.get_files_at(folder.path_join("game")) if DirAccess.dir_exists_absolute(folder.path_join("game")) else PackedStringArray()))])
	return "; ".join(out)
