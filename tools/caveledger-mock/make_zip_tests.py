"""Make .cave files for game/tests/zip_test.gd: ordinary, big, damaged and odd ones. Made-up data, no real cave.

    python make_zip_tests.py FOLDER [--small]       about 12 GB; --small leaves out the big ones

Python's own library only. expected.json says what each file should give: hashes of the unpacked files, or the error.
"""
import hashlib
import json
import random
import sys
import zipfile
from pathlib import Path

out = Path(sys.argv[1])
out.mkdir(parents=True, exist_ok=True)
rng = random.Random(1)
NOISE = rng.randbytes(8_000_000)
expected = {}


def cave(name, cid, tiles_bytes, method=zipfile.ZIP_STORED, level=None, comment=b"", meta=None):
    """One pack with made-up tile data. Every block starts with its number, so mixed-up offsets show."""
    h, left, i = hashlib.sha256(), tiles_bytes, 0
    js = json.dumps(meta or {"id": cid, "format": "tiles-v1"})
    with zipfile.ZipFile(out / name, "w", zipfile.ZIP_DEFLATED, compresslevel=level) as z:
        z.comment = comment
        z.writestr("cave.json", js)
        z.writestr("game/tiles.json", "{}" * 50_000)
        info = zipfile.ZipInfo("game/tiles.bin")
        info.compress_type = method
        with z.open(info, "w", force_zip64=tiles_bytes > 2_000_000_000) as f:
            while left > 0:
                b = (i.to_bytes(8, "little") + NOISE[8:])[:left]
                h.update(b)
                f.write(b)
                left -= len(b)
                i += 1
        z.writestr("CREDITS.txt", "")         # an empty file, after the big one
    expected[name] = {"cave.json": hashlib.sha256(js.encode()).hexdigest(), "game/tiles.bin": h.hexdigest(),
                      "game/tiles.json": hashlib.sha256(b"{}" * 50_000).hexdigest(), "CREDITS.txt": hashlib.sha256(b"").hexdigest()}


def broken(name, error, change):
    b = bytearray((out / "stored.cave").read_bytes())
    (out / name).write_bytes(change(b) or b)
    expected[name] = error


def flip(b, at):
    b[at] ^= 1


cave("stored.cave", "zip-stored", 9_000_001)
cave("deflated.cave", "zip-deflated", 9_000_001, zipfile.ZIP_DEFLATED)
cave("comment.cave", "zip-comment", 65_535, comment=b"PK and a comment")
cave("empty-tiles.cave", "zip-empty", 0)
broken("flipped.cave", "damaged", lambda b: flip(b, 5_000_000))
broken("cut-off.cave", "not a cave file", lambda b: b[:6_000_000])
broken("not-a-zip.cave", "not a cave file", lambda b: b"CAVES are nice" * 9)
# the table of contents claims the tile data is one byte longer than it is
broken("wrong-size.cave", "damaged", lambda b: flip(b, b.rfind(b"game/tiles.bin") - 46 + 24))
for name, files, error in [("unsafe.cave", ["cave.json", "../evil.txt"], "unsafe"), ("program.cave", ["cave.json", "run.exe"], "unexpected"),
                           ("no-json.cave", ["thumb.png"], "no cave.json")]:
    with zipfile.ZipFile(out / name, "w") as z:
        for f in files:
            z.writestr(f, '{"id": "x"}')
    expected[name] = error
if "--small" not in sys.argv:
    cave("stored-2.5gb.cave", "zip-mid", 2_500_000_000)
    cave("stored-5gb.cave", "zip-big", 5_000_000_000)
    cave("deflated-4.5gb.cave", "zip-packed", 4_500_000_000, zipfile.ZIP_DEFLATED, 1)
(out / "expected.json").write_text(json.dumps(expected, indent=1))
print(f"{len(expected)} files in {out}")
