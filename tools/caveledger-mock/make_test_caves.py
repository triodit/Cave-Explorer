"""Make small made-up caves for testing CaveLedger and the game. No real place, no real scan.

    python make_test_caves.py FOLDER

Writes into FOLDER (needs numpy, and cryptography for the locked one):
    test-tunnel-small.cave   a short tunnel
    test-tunnel-v2.cave      the same cave rebuilt longer: use it as revision 2
    test-tunnel-other.cave   a DIFFERENT cave whose cave.json has the same id, "test-tunnel"
    test-tunnel-locked.cave  password protected; the password is: test-password
"""
import io
import json
import struct
import sys
import zipfile
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "pipeline"))
from package_cave import write_locked  # noqa: E402

PASSWORD = "test-password"


def tunnel(length: float, colour, seed: int) -> bytes:
    """A bumpy tube you look at from the inside, as a .glb with vertex colours."""
    rng = np.random.default_rng(seed)
    rings, sides = int(length * 4), 48
    z = -np.linspace(0, length, rings)
    a = np.linspace(0, 2 * np.pi, sides, endpoint=False)
    r = 2 + 0.25 * rng.random((rings, sides))
    bend = np.sin(z / 5) * 1.5
    pos = np.stack([np.cos(a) * r + bend[:, None], np.sin(a) * r, np.repeat(z[:, None], sides, 1)], -1).reshape(-1, 3).astype("<f4")
    normal = -np.stack([np.tile(np.cos(a), rings), np.tile(np.sin(a), rings), np.zeros(rings * sides)], -1).astype("<f4")
    shade = (0.7 + 0.3 * rng.random((len(pos), 1))) * np.array(colour)
    col = np.concatenate([shade, np.ones((len(pos), 1))], 1).astype("<f4")
    i, k = np.meshgrid(np.arange(rings - 1), np.arange(sides), indexing="ij")
    p, q = i * sides + k, i * sides + (k + 1) % sides
    idx = np.stack([p, q, p + sides, q, q + sides, p + sides], -1).reshape(-1).astype("<u4")
    parts = [pos.tobytes(), normal.tobytes(), col.tobytes(), idx.tobytes()]
    views, off = [], 0
    for n, b in enumerate(parts):
        views.append({"buffer": 0, "byteOffset": off, "byteLength": len(b), "target": 34963 if n == 3 else 34962})
        off += len(b)
    g = {"asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
         "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "NORMAL": 1, "COLOR_0": 2}, "indices": 3}]}],
         "buffers": [{"byteLength": off}], "bufferViews": views,
         "accessors": [
             {"bufferView": 0, "componentType": 5126, "count": len(pos), "type": "VEC3",
              "min": pos.min(0).tolist(), "max": pos.max(0).tolist()},
             {"bufferView": 1, "componentType": 5126, "count": len(pos), "type": "VEC3"},
             {"bufferView": 2, "componentType": 5126, "count": len(pos), "type": "VEC4"},
             {"bufferView": 3, "componentType": 5125, "count": len(idx), "type": "SCALAR"}]}
    j = json.dumps(g).encode()
    j += b" " * (-len(j) % 4)
    b = b"".join(parts)
    return (struct.pack("<4sII", b"glTF", 2, 28 + len(j) + len(b)) + struct.pack("<I4s", len(j), b"JSON") + j
            + struct.pack("<I4s", len(b), b"BIN\0") + b)


def files(cid: str, name: str, version: int, length: float, colour, seed: int) -> list:
    glb = tunnel(length, colour, seed)
    meta = {"id": cid, "name": name, "credit": "Cave Explorer (made-up test cave)", "license": "CC0 1.0", "source_url": "",
            "version": version, "model": "game/cave.glb", "start_position": [0, 0, -2], "start_look": [0, 0, -1],
            "bounds_min": [-4, -3, -length], "bounds_max": [4, 3, 0]}
    return [("cave.json", json.dumps(meta, indent=2).encode()), ("game/cave.glb", glb),
            ("CREDITS.txt", b"Made-up test cave. Not a real place.\n")]


def pack(path: Path, contents: list) -> None:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for name, data in contents:
            z.writestr(zipfile.ZipInfo(name, (2026, 1, 1, 0, 0, 0)), data)
    path.write_bytes(buf.getvalue())


def main() -> None:
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    pack(out / "test-tunnel-small.cave", files("test-tunnel", "Test tunnel", 1, 30, (0.6, 0.45, 0.3), 1))
    pack(out / "test-tunnel-v2.cave", files("test-tunnel", "Test tunnel", 1, 60, (0.6, 0.45, 0.3), 2))
    pack(out / "test-tunnel-other.cave", files("test-tunnel", "Another tunnel", 1, 40, (0.3, 0.45, 0.6), 3))
    locked = files("test-locked", "Locked test tunnel", 1, 30, (0.5, 0.5, 0.4), 4)
    public = {"id": "test-locked", "name": "Locked test tunnel", "credit": "Cave Explorer (made-up test cave)",
              "license": "CC0 1.0", "source_url": "", "version": 1, "password_required": True}
    write_locked(out / "test-tunnel-locked.cave", public, locked, PASSWORD)
    for f in sorted(out.glob("test-*.cave")):
        print(f"{f.name}  {f.stat().st_size} bytes")


if __name__ == "__main__":
    main()
