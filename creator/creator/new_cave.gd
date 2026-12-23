extends Control
## New cave: pick the scan, check what it is, fill in the details, build.

const LICENCES := ["CC BY 4.0", "CC BY-SA 4.0", "CC BY-NC 4.0", "CC0 1.0 (public domain)", "Private: do not share", "Something else..."]
const DETAIL := [["Full detail (recommended)", 0], ["Lighter: faster to build, smaller file", 4_000_000]]

var app                          ## creator.gd
var info := {}                   ## ScanInfo.read of the chosen file
var _scan := ""
var _file: Label
var _facts: Label
var _warning: Label
var _name: LineEdit
var _credit: LineEdit
var _source: LineEdit
var _licence: OptionButton
var _own_licence: LineEdit
var _up: OptionButton
var _detail: OptionButton
var _problem: Label
var _build: Button


func _ready() -> void:
	var col := CreatorUI.page(self, 900)
	var head := CreatorUI.row(col)
	CreatorUI.button(head, "‹  Back", func(): app.show_home())
	CreatorUI.label(head, "New cave", 34, CreatorUI.ACCENT)

	var c := CreatorUI.card(col)
	var r := CreatorUI.row(c, 16)
	var texts := CreatorUI.column(r, 4)
	texts.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_file = CreatorUI.label(texts, "Pick the scan of the cave", 22)
	_file.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	_facts = CreatorUI.label(texts, "A .las or .laz file. Also .e57, .ply, .glb, .stl and text files with points. Or drop it on this window.", 17, CreatorUI.DIM, true)
	CreatorUI.button(r, "Pick a scan...", _pick).size_flags_vertical = Control.SIZE_SHRINK_CENTER
	_warning = CreatorUI.label(c, "", 18, CreatorUI.WARN, true)
	_warning.visible = false

	var f := CreatorUI.card(col)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 18)
	grid.add_theme_constant_override("v_separation", 12)
	f.add_child(grid)
	_label(grid, "Name of the cave")
	_name = CreatorUI.field(grid, "", "What players see in the list", 80)
	_label(grid, "Who made the scan")
	_credit = CreatorUI.field(grid, "", "Shown to players with the cave", 200)
	_label(grid, "Licence")
	var lic := CreatorUI.row(grid)
	_licence = OptionButton.new()
	_licence.focus_mode = Control.FOCUS_NONE
	for l in LICENCES:
		_licence.add_item(l)
	_licence.select(-1)
	_licence.text = "Choose..."
	lic.add_child(_licence)
	_own_licence = CreatorUI.field(lic, "", "Write the licence", 100)
	_own_licence.visible = false
	_licence.item_selected.connect(func(i):
		_own_licence.visible = i == LICENCES.size() - 1
		_check())
	_label(grid, "Link to the scan")
	_source = CreatorUI.field(grid, "", "Optional, for example a DOI or web page", 300)

	var adv := CreatorUI.card(col)
	var a := CreatorUI.row(adv, 18)
	_label(a, "Up in the scan is")
	_up = _options(a, ["Z (usual for .las and .laz)", "Y (some phone and 3D programs)"])
	_label(a, "Detail")
	_detail = _options(a, DETAIL.map(func(d): return d[0]))

	_problem = CreatorUI.label(col, "", 18, CreatorUI.DIM, true)
	var end := CreatorUI.row(col)
	end.alignment = BoxContainer.ALIGNMENT_END
	_build = CreatorUI.button(end, "Build the cave", _start, true)
	_build.add_theme_font_size_override("font_size", 24)
	for e in [_name, _credit, _own_licence]:
		e.text_changed.connect(func(_t): _check())
	_check()


func _label(parent: Node, text: String) -> void:
	CreatorUI.label(parent, text, 18, CreatorUI.DIM).size_flags_vertical = Control.SIZE_SHRINK_CENTER


func _options(parent: Node, items: Array) -> OptionButton:
	var o := OptionButton.new()
	o.focus_mode = Control.FOCUS_NONE
	for i in items:
		o.add_item(i)
	parent.add_child(o)
	return o


func _pick() -> void:
	CreatorUI.pick_file(self, "Pick the scan", PackedStringArray(["*." + ", *.".join(ScanInfo.FORMATS) + " ; Cave scans"]), use_scan)


func take_file(path: String) -> void:
	use_scan(path)


func use_scan(path: String) -> void:
	info = ScanInfo.read(path)
	_scan = path if info["ok"] else ""
	_file.text = path.get_file()
	_file.tooltip_text = path
	_file.mouse_filter = Control.MOUSE_FILTER_PASS
	var warn := []
	if not info["ok"]:
		_facts.text = ""
		_warning.add_theme_color_override("font_color", CreatorUI.BAD)
		warn.append(info["error"])
	else:
		_warning.add_theme_color_override("font_color", CreatorUI.WARN)
		var facts := [CaveLibrary.human_size(info["bytes"])]
		if info["points"] > 0:
			facts.append("%s points" % CreatorUI.number(info["points"]))
		if info["size"] != null:
			facts.append("%.0f × %.0f × %.0f m" % [info["size"].x, info["size"].y, info["size"].z] if info["size"].length() > 30.0
					else "%.1f × %.1f × %.1f m" % [info["size"].x, info["size"].y, info["size"].z])
		if info["points"] > 0:
			facts.append(ScanInfo.time_advice(info["points"]))
		_facts.text = "  ·  ".join(facts)
		warn = [ScanInfo.memory_advice(info["points"])[1], ScanInfo.size_advice(info["size"]), _disk_advice()].filter(func(t): return t != "")
	_warning.text = "\n".join(warn)
	_warning.visible = not warn.is_empty()
	_check()


## Building needs room for a cleaned copy and in-between files.
func _disk_advice() -> String:
	DirAccess.make_dir_recursive_absolute(CaveProject.root())
	var d := DirAccess.open(CaveProject.root())
	var need: int = 1_000_000_000 + maxi(info["bytes"], info["points"] * 40)
	if d == null or d.get_space_left() > need:
		return ""
	return "There may not be enough room on the disk: building needs up to %s, and %s is free." % [CaveLibrary.human_size(need), CaveLibrary.human_size(d.get_space_left())]


func licence() -> String:
	if _licence.selected < 0:
		return ""
	return _own_licence.text.strip_edges() if _licence.selected == LICENCES.size() - 1 else LICENCES[_licence.selected]


func _check() -> void:
	var missing := []
	for m in [[_scan, "a scan"], [_name.text.strip_edges(), "a name"], [_credit.text.strip_edges(), "who made the scan"], [licence(), "a licence"]]:
		if m[0] == "":
			missing.append(m[1])
	_build.disabled = not missing.is_empty()
	_problem.text = "" if missing.is_empty() else "Still needed: %s." % ", ".join(missing)


func _start() -> void:
	if ScanInfo.memory_advice(info["points"])[0] == 2:
		CreatorUI.ask(self, "This scan is probably too big for this PC", "Building it may take hours and then stop. The program stops the build before Windows runs out of memory, but save your other work first.",
				[["Try it anyway", _go], ["Go back", func(): pass]])
	else:
		_go()


func _go() -> void:
	if Converter.find().is_empty():
		CreatorUI.ask(self, "The converter is missing", Converter.MISSING, [["OK", func(): pass]])
		return
	var details := {"name": _name.text.strip_edges(), "credit": _credit.text.strip_edges(), "license": licence(), "source_url": _source.text.strip_edges()}
	var p := CaveProject.create(_scan, details, "y" if _up.selected == 1 else "z", DETAIL[_detail.selected][1])
	if p == null:
		_problem.text = "The project could not be saved in %s. Is the disk full?" % CaveProject.root()
		return
	app.show_build(p)
