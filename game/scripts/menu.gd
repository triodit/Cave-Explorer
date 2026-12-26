extends Control
## Main menu: "Cave Explorer" title and one card per cave.
## Each card shows whether the cave is on this computer, lets you download,
## update or delete it, and plays it when it is ready.

signal cave_chosen(cave: Dictionary)

const BG := Color(0.07, 0.08, 0.10)
const CARD := Color(0.14, 0.15, 0.18)
const ACCENT := Color(0.98, 0.78, 0.35)
const DIM := Color(0.62, 0.66, 0.72)
const GOOD := Color(0.55, 0.85, 0.55)
const BAD := Color(0.95, 0.5, 0.45)

var store: CaveStore
var ledger: CaveLedger

var _grid: HFlowContainer
var _status: Label
var _cards := {}      # id -> {"root", "state", "bar", "buttons", "pic", "key"}
var _tick := 0.0
var _notice: Label
var _ledger_row: HBoxContainer
var _stuck := 0


func _ready() -> void:
	# Fill the whole window (this menu has no Control parent to stretch it).
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_fit_window()
	get_viewport().size_changed.connect(_fit_window)

	var bg := ColorRect.new()
	bg.color = BG
	add_child(bg)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var margin := MarginContainer.new()
	for side in ["left", "right", "top", "bottom"]:
		margin.add_theme_constant_override("margin_" + side, 48)
	add_child(margin)
	margin.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)

	var col := VBoxContainer.new()
	col.add_theme_constant_override("separation", 20)
	margin.add_child(col)

	var header := HBoxContainer.new()
	header.add_theme_constant_override("separation", 16)
	col.add_child(header)
	var title := Label.new()
	title.text = "Cave Explorer"
	title.add_theme_font_size_override("font_size", 64)
	title.add_theme_color_override("font_color", ACCENT)
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	header.add_child(title)
	var open_file := Button.new()
	open_file.text = "  Open cave file...  "
	open_file.add_theme_font_size_override("font_size", 24)
	open_file.tooltip_text = "Open a .cave file someone shared with you (works offline)"
	open_file.pressed.connect(_open_file_dialog)
	header.add_child(open_file)
	var open_folder := Button.new()
	open_folder.text = "  Caves folder  "
	open_folder.add_theme_font_size_override("font_size", 24)
	open_folder.tooltip_text = ".cave files you put in this folder show up here automatically:\n" + CaveStore.drop_folder()
	open_folder.pressed.connect(func():
		DirAccess.make_dir_recursive_absolute(CaveStore.drop_folder())
		OS.shell_open(CaveStore.drop_folder()))
	header.add_child(open_folder)
	var refresh := Button.new()
	refresh.text = "  Refresh list  "
	refresh.add_theme_font_size_override("font_size", 24)
	refresh.pressed.connect(func():
		store.refresh_catalog()
		ledger.refresh())
	header.add_child(refresh)
	var quit := Button.new()
	quit.text = "  Quit  "
	quit.add_theme_font_size_override("font_size", 28)
	quit.pressed.connect(func(): get_tree().quit())
	header.add_child(quit)

	_status = _label("Pick a cave to fly through.", 24, Color(0.75, 0.78, 0.82), 0)
	col.add_child(_status)

	_ledger_row = HBoxContainer.new()
	_ledger_row.add_theme_constant_override("separation", 14)
	_ledger_row.visible = ledger.available()
	col.add_child(_ledger_row)

	var scroll := ScrollContainer.new()
	scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
	scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	col.add_child(scroll)

	_grid = HFlowContainer.new()
	_grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_grid.add_theme_constant_override("h_separation", 28)
	_grid.add_theme_constant_override("v_separation", 28)
	scroll.add_child(_grid)

	_notice = _label("", 22, ACCENT, 0)
	_notice.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	_notice.visible = false
	col.add_child(_notice)
	col.move_child(_notice, 2)

	store.catalog_changed.connect(_rebuild)
	ledger.changed.connect(_on_ledger_changed)
	_show_ledger()
	store.thumb_ready.connect(_on_thumb_ready)
	store.import_finished.connect(_on_import_finished)
	store.unlocked.connect(_on_unlocked)
	get_window().files_dropped.connect(_on_files_dropped)
	_rebuild()
	store.scan_drop_folder()
	store.refresh_catalog()


func _fit_window() -> void:
	position = Vector2.ZERO
	size = get_viewport_rect().size


func _process(delta: float) -> void:
	_tick += delta
	if _tick < 0.15:
		return
	_tick = 0.0
	var current := {}
	for e in store.caves():
		current[e["id"]] = e
	if store.stuck_deletes() != _stuck or current.size() != _cards.size() or not current.keys().all(func(k): return _cards.has(k)):
		_rebuild()
		return
	for id in current:
		_update_card(current[id])


func _rebuild() -> void:
	for c in _grid.get_children():
		c.queue_free()
	_cards.clear()
	var caves := store.caves()
	var here := 0
	for e in caves:
		_grid.add_child(_make_card(e))
		if e["state"] != "remote":
			here += 1
	var line := "Pick a cave to fly through."
	match store.catalog_status:
		"online":
			line += "  %d caves available, %d on this computer." % [store.catalog.size() + ledger.entries.size(), here]
		"saved":
			line += "  Offline: showing the saved cave list (%s)." % store.catalog_error
		"loading":
			line += "  Getting the cave list..."
		_:
			if store.catalog_error != "":
				line += "  (Online cave list: %s.)" % store.catalog_error
	_stuck = store.stuck_deletes()
	if _stuck > 0:
		line += "  A deleted cave is still in use by another program. Cave Explorer keeps trying to remove it, also the next time it starts."
	if store.importing():
		line += "  Opening a cave file..."
	_status.text = line
	if caves.is_empty():
		var none := _label("No caves yet. Check your internet connection and press Refresh list.", 26, Color.WHITE, 0)
		_grid.add_child(none)


func _make_card(e: Dictionary) -> Control:
	var id: String = e["id"]
	var card := PanelContainer.new()
	card.custom_minimum_size = Vector2(440, 560)
	card.add_theme_stylebox_override("panel", _box(CARD))

	var inner := VBoxContainer.new()
	inner.add_theme_constant_override("separation", 8)
	card.add_child(inner)

	var pic := TextureButton.new()
	pic.custom_minimum_size = Vector2(408, 255)
	pic.ignore_texture_size = true
	pic.stretch_mode = TextureButton.STRETCH_KEEP_ASPECT_CENTERED
	pic.texture_normal = store.thumbnail(e)
	pic.pressed.connect(func(): _primary(id))
	inner.add_child(pic)

	if e.get("source", "") == "ledger" and pic.texture_normal == null:
		var no_pic := _label("Private cave" + ("" if e.has("installed_version") else "\nThe picture comes with the download"), 20, DIM)
		no_pic.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		no_pic.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		pic.add_child(no_pic)
		no_pic.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	card.tooltip_text = str(e.get("description", ""))

	var name_label := _label(e.get("name", id), 26, Color.WHITE)
	name_label.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	inner.add_child(name_label)

	var credit := _label("Scan: %s  ·  %s" % [e.get("credit", "unknown"), e.get("license", "licence unknown")],
		18, Color(0.80, 0.82, 0.86))
	credit.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	credit.max_lines_visible = 2
	inner.add_child(credit)

	inner.add_child(_label(_size_text(e), 18, DIM))

	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	inner.add_child(spacer)

	var state := _label("", 20, DIM)
	inner.add_child(state)
	var bar := ProgressBar.new()
	bar.custom_minimum_size = Vector2(408, 16)
	bar.show_percentage = false
	bar.max_value = 1.0
	inner.add_child(bar)
	var buttons := HBoxContainer.new()
	buttons.add_theme_constant_override("separation", 10)
	inner.add_child(buttons)

	_cards[id] = {"root": card, "state": state, "bar": bar, "buttons": buttons, "pic": pic, "key": ""}
	_update_card(e)
	return card


func _size_text(e: Dictionary) -> String:
	var parts := PackedStringArray()
	if e.get("source", "") == "ledger":
		parts.append("CaveLedger")
		if str(e.get("variant", "")) != "":
			parts.append(e["variant"])
	if e.get("state", "") == "local":
		parts.append("%s (dev folder)" % CaveLibrary.human_size(int(e.get("download_bytes", 0))))
	elif e.has("size_bytes"):
		parts.append("%s download" % CaveLibrary.human_size(int(e["size_bytes"])))
	var tris := int(e.get("triangle_count", 0))
	if tris >= 1_000_000:
		parts.append("%.1fM triangles" % (tris / 1e6))
	elif tris > 0:
		parts.append("%dk triangles" % (tris / 1000))
	return "  ·  ".join(parts)


## Refresh one card's status line, progress bar and buttons.
func _update_card(e: Dictionary) -> void:
	var id: String = e["id"]
	if not _cards.has(id):
		return
	var c: Dictionary = _cards[id]
	var s: String = e["state"]
	var j := store.job(id)
	var label: Label = c["state"]
	var bar: ProgressBar = c["bar"]
	bar.visible = s in ["queued", "downloading", "verifying", "installing"]
	match s:
		"local":
			_set_state(label, "Ready (from the dev caves folder)", GOOD)
		"ready":
			if store.unlocking.has(id):
				_set_state(label, "Unlocking...", Color.WHITE)
			elif e.has("unlisted"):
				_set_state(label, "Ready  ·  no longer listed on CaveLedger", ACCENT)
			elif store.is_locked(id):
				_set_state(label, "Password protected  ·  on this computer", ACCENT)
			else:
				_set_state(label, "Ready  ·  on this computer", GOOD)
		"file":
			if store.unlocking.has(id):
				_set_state(label, "Unlocking...", Color.WHITE)
			elif store.is_locked(id):
				_set_state(label, "Password protected  ·  local file", ACCENT)
			else:
				_set_state(label, "Ready  ·  local file (stays on this computer)", GOOD)
		"update":
			_set_state(label, "Update available (v%d → v%d)" % [int(e.get("installed_version", 1)), int(e.get("version", 1))], ACCENT)
		"remote":
			if int(e.get("partial", 0)) > 0:
				_set_state(label, "Paused  %s / %s" % [CaveLibrary.human_size(e["partial"]), CaveLibrary.human_size(int(e["size_bytes"]))], ACCENT)
			else:
				_set_state(label, "Not downloaded" if str(e.get("unsupported", "")) == "" else e["unsupported"], DIM)
		"queued":
			bar.value = float(j.get("done", 0)) / maxi(int(j.get("total", 1)), 1)
			_set_state(label, "Waiting for the other download", Color.WHITE)
		"downloading":
			var done := int(j.get("done", 0))
			var total := int(j.get("total", 0))
			bar.value = float(done) / total if total > 0 else 0.0
			var what := "Downloading" if str(j.get("note", "")) == "" else str(j["note"])
			var left := float(j.get("left", 0.0)) if what == "Downloading" else 0.0
			_set_state(label, "%s  %s / %s%s" % [what, CaveLibrary.human_size(done), CaveLibrary.human_size(total),
				"  ·  %s left" % ("under a minute" if left < 60 else "%d min" % ceili(left / 60)) if left > 0 else ""], Color.WHITE)
		"verifying":
			var total2 := maxi(int(j.get("total", 1)), 1)
			bar.value = float(j.get("done", 0)) / total2
			_set_state(label, "Checking the file...", Color.WHITE)
		"installing":
			var total3 := maxi(int(j.get("total", 1)), 1)
			bar.value = float(j.get("done", 0)) / total3
			_set_state(label, "Unpacking...", Color.WHITE)
		"failed":
			_set_state(label, "Problem: %s" % j.get("error", "unknown"), BAD)
	# Rebuild the buttons only when the state changes (keeps hover/clicks smooth).
	var paused := s in ["remote", "update"] and int(e.get("partial", 0)) > 0
	var key := s + ("+" if paused else "")
	if c["key"] == key:
		return
	c["key"] = key
	var row: HBoxContainer = c["buttons"]
	for b in row.get_children():
		b.queue_free()
	match s:
		"local", "ready", "file":
			_button(row, "Play", func(): _primary(id), true)
			if s == "ready":
				_button(row, "Delete download", func(): _confirm_delete(e))
			elif s == "file":
				_button(row, "Remove", func(): _confirm_delete(e))
		"update":
			_button(row, "Play", func(): _primary(id), true)
			_button(row, "Continue update" if paused else "Update (%s)" % CaveLibrary.human_size(int(e.get("size_bytes", 0))), func(): _download(e))
			_button(row, "Delete", func(): _confirm_delete(e))
		"remote":
			if paused:
				_button(row, "Continue download", func(): _download(e), true)
				_button(row, "Discard", func(): store.discard_partial(id))
			elif str(e.get("unsupported", "")) == "":
				_button(row, "Download (%s)" % CaveLibrary.human_size(int(e.get("size_bytes", 0))), func(): _download(e), true)
		"queued", "downloading", "verifying", "installing":
			_button(row, "Cancel", func(): store.cancel(id))
		"failed":
			_button(row, "Try again", func(): store.retry(id), true)
			_button(row, "Dismiss", func(): store.cancel(id))
	c["pic"].texture_normal = store.thumbnail(e)
	for n in c["pic"].get_children():       # the words that stand in for a private cave's picture
		n.visible = c["pic"].texture_normal == null
		if e.has("installed_version"):
			n.text = "Private cave"


## Clicking the picture: play if ready, otherwise start the download.
func _primary(id: String) -> void:
	for e in store.caves():
		if e["id"] != id:
			continue
		match e["state"]:
			"local", "ready", "update", "file":
				if store.is_locked(id):
					_play_locked(e)
					return
				var cave := store.playable(e)
				if not cave.is_empty():
					cave_chosen.emit(cave)
			"remote":
				_download(e)
		return


func _confirm_delete(e: Dictionary) -> void:
	var d := ConfirmationDialog.new()
	d.title = "Delete download"
	d.dialog_text = "Remove %s from this computer?\nYou can download it again later." % e.get("name", e["id"])
	if e.has("unlisted"):
		d.dialog_text = "Remove %s from this computer?\nYour CaveLedger account can no longer download it again." % e.get("name", e["id"])
	if e.get("state", "") == "file":
		d.dialog_text = ("Remove %s from the game?\nYour .cave file is not touched. If it is in the caves folder,\n" +
			"it will be added again next time; delete it there to remove it for good.") % e.get("name", e["id"])
	d.ok_button_text = "Delete"
	add_child(d)
	d.confirmed.connect(func(): store.delete_download(e["id"]); _rebuild())
	d.canceled.connect(d.queue_free)
	d.popup_centered()


func _on_thumb_ready(id: String) -> void:
	if _cards.has(id):
		for e in store.caves():
			if e["id"] == id:
				_cards[id]["pic"].texture_normal = store.thumbnail(e)


func _set_state(l: Label, text: String, color: Color) -> void:
	l.text = text
	l.add_theme_color_override("font_color", color)


func _button(row: HBoxContainer, text: String, action: Callable, main := false) -> Button:
	var b := Button.new()
	b.text = "  %s  " % text
	b.add_theme_font_size_override("font_size", 22)
	if main:
		b.add_theme_color_override("font_color", ACCENT)
	b.pressed.connect(action)
	row.add_child(b)
	return b


func _label(text: String, size: int, color: Color, min_width := 408) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	l.custom_minimum_size.x = min_width
	return l


func _box(color: Color, border := Color(0, 0, 0, 0)) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = color
	s.set_corner_radius_all(14)
	s.content_margin_left = 16; s.content_margin_right = 16
	s.content_margin_top = 16; s.content_margin_bottom = 16
	if border.a > 0:
		s.set_border_width_all(3)
		s.border_color = border
	return s


# ---------------------------------------------------------------- CaveLedger (private caves)

func _on_ledger_changed() -> void:
	_show_ledger()
	_rebuild()


func _show_ledger() -> void:
	for c in _ledger_row.get_children():
		_ledger_row.remove_child(c)
		c.queue_free()
	var text := "Have a CaveLedger account? Sign in to see the private caves shared with you."
	match ledger.state:
		"waiting":
			text = "Finish signing in to CaveLedger in your browser."
		"exchanging":
			text = "Signing in to CaveLedger..."
		"in":
			text = "CaveLedger: signed in as %s." % ledger.display_name if ledger.display_name != "" else "CaveLedger: signed in."
			if ledger.loading:
				text += "  Getting your caves..."
			elif ledger.listed and ledger.entries.is_empty() and ledger.skipped == 0:
				text += "  No caves are shared with this account yet."
			elif ledger.listed:
				text += "  %d private cave%s." % [ledger.entries.size(), "" if ledger.entries.size() == 1 else "s"]
			if ledger.skipped > 0:
				text += "  %d could not be shown." % ledger.skipped
	if ledger.message != "":
		text = ledger.message if ledger.state != "in" else text + "  " + ledger.message
	var line := _label(text, 22, BAD if ledger.message_bad else Color(0.75, 0.78, 0.82), 0)
	line.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	line.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	line.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_ledger_row.add_child(line)
	if ledger.needs_help:
		_button(_ledger_row, "Get help", func(): OS.shell_open(CaveLedger.HELP_URL))
	match ledger.state:
		"out":
			_button(_ledger_row, "Sign in to CaveLedger", ledger.sign_in, true)
		"waiting":
			_button(_ledger_row, "Open the browser again", ledger.sign_in)
			_button(_ledger_row, "Cancel", ledger.cancel_sign_in)
		"in":
			_button(_ledger_row, "Sign out", _confirm_sign_out)


func _download(e: Dictionary) -> void:
	var id: String = e["id"]
	if e.get("source", "") != "ledger" or _seen_offline_note():
		store.download(id)
		return
	var d := ConfirmationDialog.new()
	d.title = "Before you download"
	d.dialog_text = ("This cave will stay on this computer, even if your access to it ends later.\n" +
		"Anyone who uses your Windows account can open it.\n\nPlease only share it if you have permission.")
	d.ok_button_text = "Download"
	add_child(d)
	d.confirmed.connect(func():
		var cfg := ConfigFile.new()
		cfg.load("user://settings.cfg")
		cfg.set_value("caveledger", "offline_note_seen", true)
		cfg.save("user://settings.cfg")
		store.download(id)
		d.queue_free())
	d.canceled.connect(d.queue_free)
	d.popup_centered()


func _seen_offline_note() -> bool:
	var cfg := ConfigFile.new()
	cfg.load("user://settings.cfg")
	return cfg.get_value("caveledger", "offline_note_seen", false)


func _confirm_sign_out() -> void:
	var d := ConfirmationDialog.new()
	d.title = "Sign out of CaveLedger"
	d.dialog_text = "Caves you downloaded stay on this computer and work offline.\nSigning out does not delete them."
	if store.has_partials():
		d.dialog_text += "\nUnfinished downloads are thrown away. To finish them another day, just close the game instead."
	d.ok_button_text = "Sign out"
	var here := store.ledger_caves()
	if not here.is_empty():
		d.add_button("Sign out and delete %s" % ("them" if here.size() > 1 else "it"), false, "delete")
	add_child(d)
	d.confirmed.connect(func(): _sign_out(false); d.queue_free())
	d.custom_action.connect(func(_a): _sign_out(true); d.queue_free())
	d.canceled.connect(d.queue_free)
	d.popup_centered()


func _sign_out(delete_caves: bool) -> void:
	ledger.sign_out()
	if delete_caves:
		store.delete_ledger_caves()
	else:
		store.stop_ledger_downloads()
	_rebuild()


# ---------------------------------------------------------------- .cave files

func _open_file_dialog() -> void:
	var fd := FileDialog.new()
	fd.file_mode = FileDialog.FILE_MODE_OPEN_FILES
	fd.access = FileDialog.ACCESS_FILESYSTEM
	fd.filters = PackedStringArray(["*.cave ; Cave files"])
	fd.use_native_dialog = true
	fd.title = "Open cave file"
	add_child(fd)
	fd.files_selected.connect(func(paths: PackedStringArray):
		for p in paths:
			_import(p)
		fd.queue_free())
	fd.canceled.connect(fd.queue_free)
	fd.popup_centered_ratio(0.7)


func _on_files_dropped(paths: PackedStringArray) -> void:
	for p in paths:
		if p.get_extension().to_lower() == "cave":
			_import(p)
		else:
			_show_notice("%s is not a .cave file." % p.get_file(), BAD)


func _import(path: String) -> void:
	_show_notice("Opening %s ..." % path.get_file(), Color.WHITE)
	store.import_file(path)
	_rebuild()


func _on_import_finished(id: String, error: String, file: String) -> void:
	if error == "":
		var name := id
		var info := store.installed_info(id)
		if not info.is_empty():
			name = info.get("name", id)
		_show_notice("Added %s from %s." % [name, file.get_file()], GOOD)
	else:
		_show_notice("Could not open %s: %s." % [file.get_file(), error], BAD)
	_rebuild()


func _show_notice(text: String, color: Color) -> void:
	_notice.text = text
	_notice.add_theme_color_override("font_color", color)
	_notice.visible = true


# ---------------------------------------------------------------- password-protected caves

func _play_locked(e: Dictionary) -> void:
	var id: String = e["id"]
	if store.unlocking.has(id):
		return
	if store.has_saved_key(id):
		_show_notice("Unlocking %s ..." % e.get("name", id), Color.WHITE)
		store.unlock(id, "", false)
		return
	var d := ConfirmationDialog.new()
	d.title = "Password needed"
	d.ok_button_text = "Unlock"
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 10)
	var msg := Label.new()
	msg.text = "%s is password protected.\nAsk the people who shared it for the password." % e.get("name", id)
	box.add_child(msg)
	var pw := LineEdit.new()
	pw.secret = true
	pw.placeholder_text = "Password"
	pw.custom_minimum_size = Vector2(420, 0)
	box.add_child(pw)
	var remember := CheckBox.new()
	remember.text = "Remember on this PC"
	remember.button_pressed = false
	box.add_child(remember)
	d.add_child(box)
	add_child(d)
	pw.text_submitted.connect(func(_t): d.get_ok_button().emit_signal("pressed"))
	d.confirmed.connect(func():
		_show_notice("Unlocking %s ..." % e.get("name", id), Color.WHITE)
		store.unlock(id, pw.text, remember.button_pressed)
		d.queue_free())
	d.canceled.connect(d.queue_free)
	d.popup_centered()
	pw.grab_focus()


func _on_unlocked(id: String, cave: Dictionary, error: String) -> void:
	if error != "":
		_show_notice("Could not unlock: %s." % error, BAD)
		_rebuild()
		return
	_show_notice("", Color.WHITE)
	cave_chosen.emit(cave)
