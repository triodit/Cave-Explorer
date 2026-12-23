extends Control
## The converter at work: what it is doing, how far it is, and a way to stop.

## [stage names of convert_cave.py, what the user reads, share of the bar]
const STEPS := [
	[["start", "read"], "Reading and cleaning the scan", 0.12],
	[["surface"], "Building the walls", 0.55],
	[["model", "tiles"], "Making it light enough to fly through", 0.28],
	[["textures", "finish"], "Preparing it for the graphics card", 0.05],
]

var app                          ## creator.gd
var project: CaveProject
var converter := Converter.new()
var _rows: Array = []            ## per step: [mark, text, count]
var _bar: ProgressBar
var _time: Label
var _box: VBoxContainer
var _result: VBoxContainer
var _buttons: HBoxContainer
var _log: TextEdit
var _t0 := 0
var _asked: Control = null


func _ready() -> void:
	var col := CreatorUI.page(self, 820)
	CreatorUI.label(col, "Building %s" % project.meta.get("name", ""), 34, CreatorUI.ACCENT)
	_box = CreatorUI.card(col)
	for s in STEPS:
		var r := CreatorUI.row(_box, 14)
		var mark := CreatorUI.label(r, "○", 24, CreatorUI.DIM)
		mark.custom_minimum_size.x = 26
		var text := CreatorUI.label(r, s[1], 21, CreatorUI.DIM)
		text.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		_rows.append([mark, text, CreatorUI.label(r, "", 18, CreatorUI.DIM)])
	_bar = ProgressBar.new()
	_bar.custom_minimum_size.y = 18
	_bar.show_percentage = false
	_bar.max_value = 1.0
	_box.add_child(_bar)
	_time = CreatorUI.label(_box, "", 17, CreatorUI.DIM)
	_result = CreatorUI.column(col, 8)
	_buttons = CreatorUI.row(col)
	_log = TextEdit.new()
	_log.editable = false
	_log.visible = false
	_log.size_flags_vertical = Control.SIZE_EXPAND_FILL
	_log.add_theme_font_size_override("font_size", 14)
	col.add_child(_log)
	converter.changed.connect(_on_changed)
	converter.ended.connect(_on_ended)
	_begin()


func _begin() -> void:
	for box in [_result, _buttons]:
		for c in box.get_children():
			c.queue_free()
	_bar.value = 0.0
	_t0 = Time.get_ticks_msec()
	_show_step(0, {})
	var scan := str(project.side.get("scan", ""))
	if not FileAccess.file_exists(scan):
		_failed("The scan is not where it was.", "It was here: %s. Put it back, or start a new cave." % scan)
		return
	var err := converter.start(project)
	if err != "":
		_failed("The build could not start.", err)
		return
	CreatorUI.button(_buttons, "Stop", _stop)
	CreatorUI.spacer(_buttons)
	_details_button()


func _details_button() -> void:
	CreatorUI.button(_buttons, "Hide details" if _log.visible else "Show details", func(): pass).pressed.connect(_toggle_log)


func _toggle_log() -> void:
	_log.visible = not _log.visible
	for b in _buttons.get_children():
		if b is Button and b.text.ends_with("details"):
			b.text = "Hide details" if _log.visible else "Show details"
	_fill_log()


func _fill_log() -> void:
	if not _log.visible:
		return
	var f := project.folder.path_join("build/build.log")
	var all := FileAccess.get_file_as_string(f).replace("\r", "").strip_edges().split("\n") if FileAccess.file_exists(f) else PackedStringArray()
	var text := "\n".join(all.slice(maxi(0, all.size() - 300)))
	if text != _log.text:
		_log.text = text
		_log.scroll_vertical = 1e6


var _tick := 0.0


func _process(delta: float) -> void:
	converter.poll(delta)
	_tick += delta
	if converter.running() and _tick > 0.5:
		_tick = 0.0
		_time.text = "%s so far. You can keep using the PC; big scans take a while." % CreatorUI.duration((Time.get_ticks_msec() - _t0) / 1000.0)
		_fill_log()


func _on_changed(s: Dictionary) -> void:
	for i in STEPS.size():
		if s.get("stage", "") in STEPS[i][0]:
			_show_step(i, s)


func _show_step(at: int, s: Dictionary) -> void:
	var before := 0.0
	var done := float(s.get("done", 0))
	var total := float(s.get("total", 0))
	for i in STEPS.size():
		var r: Array = _rows[i]
		r[0].text = "✓" if i < at else ("●" if i == at else "○")
		r[0].add_theme_color_override("font_color", CreatorUI.GOOD if i < at else (CreatorUI.ACCENT if i == at else CreatorUI.DIM))
		r[1].add_theme_color_override("font_color", Color.WHITE if i == at else CreatorUI.DIM)
		r[2].text = "part %d of %d" % [mini(int(done) + 1, int(total)), int(total)] if i == at and total > 1 else ""
		if i < at:
			before += STEPS[i][2]
	if at < STEPS.size():
		_bar.value = maxf(_bar.value, before + STEPS[at][2] * (done / total if total > 0 else 0.0))


func _on_ended(s: Dictionary) -> void:
	if _asked != null:
		_asked.queue_free()
		_asked = null
	match s["state"]:
		"done":
			if project.finish_build():
				app.show_editor(project)
			else:
				_failed("The built cave could not be read.", "Try again. If it keeps happening, the details may say more.")
		"cancelled":
			app.show_home("Building %s was stopped. You can go on with it later; what was finished is kept." % project.meta.get("name", ""))
		_:
			_failed(s.get("error", ""), s.get("hint", ""))


func _failed(error: String, hint: String) -> void:
	for box in [_result, _buttons]:
		for c in box.get_children():
			c.queue_free()
	_time.text = ""
	for r in _rows:
		if r[0].text == "●":
			r[0].text = "✕"
			r[0].add_theme_color_override("font_color", CreatorUI.BAD)
	CreatorUI.label(_result, error, 24, CreatorUI.BAD, true)
	CreatorUI.label(_result, hint, 19, Color(0.86, 0.9, 0.92), true)
	CreatorUI.button(_buttons, "Back to the list", func(): app.show_home())
	CreatorUI.button(_buttons, "Try again", _begin, true)
	CreatorUI.spacer(_buttons)
	_details_button()
	_fill_log()


func _stop() -> void:
	if _asked == null:
		_asked = CreatorUI.ask(self, "Stop building?", "What is finished is kept, so you can go on later.",
				[["Stop", func():
					_asked = null
					converter.cancel()], ["Keep building", func(): _asked = null]])


## The window's close button was pressed.
func may_close() -> bool:
	if not converter.running():
		return true
	if _asked == null:
		_asked = CreatorUI.ask(self, "Stop building and close?", "What is finished is kept, so you can go on later.",
				[["Stop and close", func():
					_asked = null
					converter.ended.disconnect(_on_ended)
					converter.cancel()
					get_tree().quit()], ["Keep building", func(): _asked = null]])
	return false


func _exit_tree() -> void:
	if converter.running():
		converter.ended.disconnect(_on_ended)
		converter.cancel()
