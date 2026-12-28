extends "res://tests/ledger_test.gd"
## Downloads one big cave from the mock CaveLedger, with the connection dropped after 4.5 GB, and opens it.
## Put any streamed .cave above 5 GB in the caves folder as big.cave, and start both as for ledger_test.gd.

const BIG := "ledger.p-big"


func _run() -> void:
	await start()
	store.delete_download(BIG)
	check("signs in", await sign_in("ann"))
	var size: int = store.catalog_entry(BIG).get("size_bytes", 0)
	check("a big cave can be downloaded", size > 5_000_000_000 and store.catalog_entry(BIG)["unsupported"] == "", store.catalog_entry(BIG))
	check("no room on the disk is told in numbers", "disk space" in CaveStore._room_for(1 << 60) and CaveStore._room_for(1) == "", CaveStore._room_for(1 << 60))
	await mock("drop_after=4500000000&drops=1")
	var t := Time.get_ticks_msec()
	store.download(BIG)
	for s in ["verifying", "installing", ""]:
		check("%s at %.0f s" % [s if s != "" else "finished", (Time.get_ticks_msec() - t) / 1000.0],
				await until(func(): return store.job(BIG).get("state", "") in [s, "failed"], 600) and store.job(BIG).get("state", "") == s, store.job(BIG))
		print("      ... %.0f s" % ((Time.get_ticks_msec() - t) / 1000.0))
	var log: Array = JSON.parse_string((await web(base + "/mock/log"))[2])
	var ranges := log.filter(func(l): return "p-big" in l["path"]).map(func(l): return l["range"])
	check("it carried on above 4 GB after the drop", ranges.size() == 2 and int(ranges[1].trim_prefix("bytes=")) > 4_294_967_296, ranges)
	check("it opens", state_of(BIG) == "ready" and await opens(store.installed_info(BIG)))
	store.delete_download(BIG)
	await create_timer(2.0).timeout
	check("and can be deleted", store.ledger_caves().is_empty())
	print("%d passed, %d failed" % [passed, failed])
	quit(mini(failed, 1))
