extends SceneTree
# Measures how fast GDScript can run PBKDF2-HMAC-SHA256 (for tuning .cave password iterations).
func _init() -> void:
	var t := Time.get_ticks_usec()
	var key := CaveCrypto.pbkdf2_sha256("correct horse".to_utf8_buffer(), "saltsaltsaltsalt".to_utf8_buffer(), 20000)
	var dt := (Time.get_ticks_usec() - t) / 1e6
	print("20000 iterations: %.3f s -> %.0f per second; key %s" % [dt, 20000 / dt, key.hex_encode()])
	quit()
