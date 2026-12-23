extends Control
## The first screen: make a new cave, open a finished one, or go on with one of yours.

var app                          ## creator.gd
var _notice: Label
var _opener := CaveOpener.new()
var _opening := ""               ## the file being opened
var _buttons: Array[Button] = []


func _ready() -> void:
	var col := CreatorUI.page(self)
	var head := CreatorUI.row(col, 14)
	var titles := CreatorUI.column(head, 2)
	titles.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	CreatorUI.label(titles, "Cave Level Creator", 48, CreatorUI.ACCENT)
	CreatorUI.label(titles, "Turn a cave scan into a level for Cave Explorer.", 20, CreatorUI.DIM)
	for b in [CreatorUI.button(head, "Open a finished cave...", _pick_cave), CreatorUI.button(head, "New cave from a scan...", func(): app.show_new(), true)]:
		b.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		b.add_theme_font_size_override("font_size", 22)
		_buttons.append(b)
	_buttons[0].tooltip_text = "Change the start, tags or details of a .cave file. The file itself is not changed;\nyou export a new one."
	_notice = CreatorUI.label(col, "", 19, CreatorUI.ACCENT, true)
	_notice.visible = false

	var list := CaveProject.all()
	if list.is_empty():
		_first_steps(col)
	else:
		var line := CreatorUI.row(col)
		CreatorUI.label(line, "Your caves", 24).size_flags_horizontal = Control.SIZE_EXPAND_FILL
		var b := CreatorUI.button(line, "Show the folder", func(): OS.shell_open(CaveProject.root()))
		b.tooltip_text = CaveProject.root()
		var scroll := ScrollContainer.new()
		scroll.size_flags_vertical = Control.SIZE_EXPAND_FILL
		scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
		col.add_child(scroll)
		var grid := HFlowContainer.new()
		grid.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		grid.add_theme_constant_override("h_separation", 18)
		grid.add_theme_constant_override("v_separation", 18)
		scroll.add_child(grid)
		for p in list:
			_card(grid, p)
	_opener.done.connect(_on_opened)


func _exit_tree() -> void:
	_opener.close()


func _first_steps(col: VBoxContainer) -> void:
	var middle := CenterContainer.new()
	middle.size_flags_vertical = Control.SIZE_EXPAND_FILL
	col.add_child(middle)
	var c := CreatorUI.card(middle)
	c.custom_minimum_size.x = 720
	CreatorUI.label(c, "How it works", 26)
	for s in ["1.  Pick a scan (.las or .laz) and give the cave a name.",
			"2.  The scan is turned into a cave you can fly through. Small scans take a minute, big ones an hour or more.",
			"3.  Fly through it, choose where players start, and put tags on things worth seeing.",
			"4.  Export one .cave file. Players open it in Cave Explorer."]:
		CreatorUI.label(c, s, 20, Color(0.86, 0.9, 0.92), true)
	CreatorUI.label(c, "You can also drop a scan or a .cave file on this window.", 17, CreatorUI.DIM)


func _card(grid: Control, p: CaveProject) -> void:
	var c := CreatorUI.card(grid)
	c.custom_minimum_size = Vector2(330, 330)
	var pic := TextureRect.new()
	pic.custom_minimum_size = Vector2(330, 190)
	pic.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	pic.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	var file := p.folder.path_join(str(p.meta.get("thumbnail", "thumb.png")))
	if p.built() and FileAccess.file_exists(file):
		var img := Image.load_from_file(file)
		if img:
			pic.texture = ImageTexture.create_from_image(img)
	c.add_child(pic)
	var name := CreatorUI.label(c, str(p.meta.get("name", "?")), 22)
	name.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	if p.built():
		var tags := CaveTags.of(p.meta).size()
		CreatorUI.label(c, "Ready to edit  ·  %d tag%s" % [tags, "" if tags == 1 else "s"], 16, CreatorUI.GOOD)
	else:
		CreatorUI.label(c, "Not finished building", 16, CreatorUI.WARN)
	CreatorUI.spacer(c)
	var r := CreatorUI.row(c)
	if p.built():
		CreatorUI.button(r, "Edit", func(): app.show_editor(p), true)
	else:
		CreatorUI.button(r, "Continue building", func(): app.show_build(p), true)
	CreatorUI.spacer(r)
	CreatorUI.button(r, "Delete", _ask_delete.bind(p))


func _ask_delete(p: CaveProject) -> void:
	CreatorUI.ask(self, "Delete %s?" % p.meta.get("name", ""), "The project moves to the recycle bin. Your scan and .cave files you exported are not touched.",
			[["Delete", func():
				if p.trash():
					app.show_home()
				else:
					say("The project could not be moved to the recycle bin. Is a file in it open in another program?", true)], ["Keep it", func(): pass]])


func say(text: String, bad := false) -> void:
	_notice.text = text
	_notice.add_theme_color_override("font_color", CreatorUI.BAD if bad else CreatorUI.ACCENT)
	_notice.visible = text != ""


func _pick_cave() -> void:
	CreatorUI.pick_file(self, "Open a finished cave", PackedStringArray(["*.cave, cave.json ; Caves"]), take_file)


## A file picked or dropped on the window.
func take_file(path: String) -> void:
	if _opening != "":
		return
	var ext := path.get_extension().to_lower()
	if ext == "cave" or path.get_file().to_lower() == "cave.json" or DirAccess.dir_exists_absolute(path):
		_open(path)
	elif ext in ScanInfo.FORMATS:
		app.show_new(path)
	else:
		say("%s is not a scan or a .cave file." % path.get_file(), true)


func _open(path: String, password := "") -> void:
	_opening = path
	say("Opening %s ..." % path.get_file())
	for b in _buttons:
		b.disabled = true
	_opener.open(path, password)


func _on_opened(p: CaveProject, error: String) -> void:
	var path := _opening
	_opening = ""
	for b in _buttons:
		b.disabled = false
	if error == "password":
		say("")
		_ask_password(path, _tried)
		_tried = true
	elif error != "":
		say(error, true)
	else:
		app.show_editor(p)


var _tried := false


func _ask_password(path: String, wrong: bool) -> void:
	var d := CreatorUI.dialog(self, "%s has a password" % path.get_file(), 560)
	if wrong:
		CreatorUI.label(d[1], "That password is not right.", 18, CreatorUI.BAD)
	CreatorUI.label(d[1], "To change this cave it is unpacked on this PC without its password. Set a password again when you export it.", 17, CreatorUI.DIM, true)
	var e := CreatorUI.field(d[1], "", "Password")
	e.secret = true
	var go := func():
		if e.text != "":
			d[0].queue_free()
			_open(path, e.text)
	e.text_submitted.connect(func(_t): go.call())
	var r := CreatorUI.row(d[1])
	r.alignment = BoxContainer.ALIGNMENT_END
	CreatorUI.button(r, "Cancel", func():
		_tried = false
		d[0].queue_free())
	CreatorUI.button(r, "Open", go, true)
	e.grab_focus.call_deferred()
