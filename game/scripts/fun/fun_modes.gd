class_name FunModes
extends RefCounted
## The hidden extras. Click the title on the cave list five times to show or hide them.

const FILE := "user://fun.cfg"
const NAMES := {"walk": "Walk", "scanner": "Scanner", "explorer": "Explorer"}
const ABOUT := {
	"walk": "On foot, with solid rock. The cave is lit.",
	"scanner": "Pitch black. Paint the cave with your lidar to see it.",
	"explorer": "A headlamp, a few batteries, glowsticks and candles.",
}


static func unlocked() -> bool:
	if "--fun-menu" in OS.get_cmdline_user_args():
		return true
	var c := ConfigFile.new()
	return c.load(FILE) == OK and bool(c.get_value("fun", "unlocked", false))


static func set_unlocked(on: bool) -> void:
	var c := ConfigFile.new()
	c.load(FILE)
	c.set_value("fun", "unlocked", on)
	c.save(FILE)
