"""Pack processed caves into one .cave file each, to download or share directly.

A .cave file works on its own: email it, put it on a USB stick or a private drive, and
players open it with "Open cave file..." (or drop it in Documents\\Cave Explorer\\caves).

    python package_cave.py mescla joint-mitnor     (or --all)

For every cave folder D:\\CaveGame\\caves\\<id>\\ this writes into dist\\caves\\:
    <id>-v<version>.cave    one shareable file per cave (a zip inside):: cave.json, game\\cave.glb,
                            thumb.png, CREDITS.txt (+ licence files shipped with the scan)
    <id>-thumb.png          small picture so the menu can show the cave before download
    <id>-v<version>.json    size and sha256 of the zip (read by make_catalog.py)

--tiles packs the streamed tile format instead (game\\tiles.json + tiles.bin, made by
tile_cave.py) into dist\\caves-tiles\\.
It uses game\\tiles.gpu.json + tiles.gpu.bin (GPU-ready textures, made by tiles_to_gpu.gd)
when present, packed under the usual names.

A pack can be any size: tiles.bin goes in as one uncompressed piece, which the game copies out block by
block. Above 2 GB it takes Cave Explorer 0.8 or newer to open. With --password the limit is 2 GB.

Never includes raw\\ or master\\ data. The version comes from "version" in
cave.json (default 1); bump it when you rebuild a cave so players get "Update available".
"""
from __future__ import annotations

import argparse
import base64
import getpass
import os
import struct
import hashlib
import json
import shutil
import sys
import time
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_CAVES_ROOT = Path(__file__).resolve().parents[2] / "caves"   # the caves folder next to the repo folder
DEFAULT_DIST = HERE.parent / "dist"
# The game decrypts a protected pack in memory, all at once. Packs without a password have no such limit.
MAX_LOCKED_BYTES = 2_000_000_000
LICENCE_HINTS = ("licen", "license", "copying", "readme")


def sha256_of(path: Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(8 * 1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


# ---------------------------------------------------------------- password-protected packs
# Format: see game/scripts/cave_crypto.gd (the game side). Short version:
#   "CAVE" u8 version u8 flags u32 n | public JSON (n bytes) | AES-256-CBC payload | HMAC-SHA256
KDF_ITERATIONS = 600_000   # about 0.7 s to unlock on a fast PC, a few seconds on a slow one


def _inner_pack(files: list[tuple[str, bytes]]) -> bytes:
    import zlib
    out = [b"CPK1", struct.pack("<I", len(files))]
    for name, data in files:
        comp = zlib.compress(data, 1)
        if len(comp) >= len(data):
            comp = data
        nb = name.encode("utf-8")
        out += [struct.pack("<H", len(nb)), nb, struct.pack("<QQ", len(data), len(comp)), comp]
    return b"".join(out)


def write_locked(path: Path, public: dict, files: list[tuple[str, bytes]], password: str) -> None:
    import hmac
    import os
    from cryptography.hazmat.primitives import padding
    from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
    salt, iv = os.urandom(16), os.urandom(16)
    master = hashlib.pbkdf2_hmac("sha256", password.encode("utf-8"), salt, KDF_ITERATIONS, 32)
    enc_key = hmac.new(master, b"cave-enc", hashlib.sha256).digest()
    mac_key = hmac.new(master, b"cave-mac", hashlib.sha256).digest()
    public = dict(public, lock={"kdf": "pbkdf2-sha256", "iterations": KDF_ITERATIONS,
                                "salt": salt.hex(), "cipher": "aes-256-cbc", "iv": iv.hex()})
    pub = json.dumps(public, ensure_ascii=False).encode("utf-8")
    head = b"CAVE" + struct.pack("<BBI", 1, 1, len(pub)) + pub
    padder = padding.PKCS7(128).padder()
    enc = Cipher(algorithms.AES(enc_key), modes.CBC(iv)).encryptor()
    body = enc.update(padder.update(_inner_pack(files)) + padder.finalize()) + enc.finalize()
    tag = hmac.new(mac_key, head + body, hashlib.sha256).digest()
    path.write_bytes(head + body + tag)


def package(cave_dir: Path, out_dir: Path, password: str = "", public_thumb: bool = False,
            tiles: bool = False) -> dict:
    meta = json.loads((cave_dir / "cave.json").read_text(encoding="utf-8"))
    cid = meta["id"]
    version = int(meta.get("version", 1))
    thumb = cave_dir / meta.get("thumbnail", "thumb.png")
    if tiles:
        # streamed tile format (tile_cave.py): tiles.json + tiles.bin instead of the .glb model
        # GPU-ready textures (tiles_to_gpu.gd) when made: exported games cannot compress
        # textures themselves, so these keep video memory low; else the WebP originals
        g = cave_dir / "game"
        stem = "tiles.gpu" if (g / "tiles.gpu.json").exists() and (g / "tiles.gpu.bin").exists() else "tiles"
        if stem == "tiles":
            print(f"  note: {cid} has no GPU-ready textures (run tiles_to_gpu.gd); packing WebP tiles")
        parts = [("game/tiles.json", g / f"{stem}.json"),
                 ("game/tiles.bin", g / f"{stem}.bin")]
        meta = {k: v for k, v in meta.items() if k not in ("model", "lod_ranges")}
        meta["format"] = "tiles-v1"
    else:
        parts = [(meta.get("model", "game/cave.glb"), cave_dir / meta.get("model", "game/cave.glb"))]
    for _, f in parts:
        if not f.exists():
            raise SystemExit(f"{cid}: missing {f}" + (" (run tile_cave.py first)" if tiles else ""))
    model = parts[-1][1]

    out_dir.mkdir(parents=True, exist_ok=True)
    zip_path = out_dir / f"{cid}-v{version}.cave"
    if password:
        return _package_locked(cave_dir, meta, parts, thumb, zip_path, password, public_thumb)
    tmp = zip_path.with_suffix(".cave.part")
    t0 = time.time()
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1,
                         allowZip64=True) as z:
        packed = dict(meta, version=version)
        z.writestr("cave.json", json.dumps(packed, indent=2, ensure_ascii=False))
        for arc, f in parts:
            # tiles.bin is already compressed inside: store it as is (faster to open)
            z.write(f, arc, compress_type=zipfile.ZIP_STORED if arc.endswith(".bin") else zipfile.ZIP_DEFLATED)
        if thumb.exists():
            z.write(thumb, meta.get("thumbnail", "thumb.png"))
        source = cave_dir / "raw" / "SOURCE.txt"
        credits = (f"{meta.get('name', cid)}\n"
                   f"Scan: {meta.get('credit', 'unknown')}\n"
                   f"Licence: {meta.get('license', 'unknown')}\n"
                   f"Source: {meta.get('source_url', '')}\n")
        if source.exists():
            credits += "\n" + source.read_text(encoding="utf-8", errors="replace")
        z.writestr("CREDITS.txt", credits)
        # Licence texts that came with the scan (small files only, never scan data).
        raw = cave_dir / "raw"
        if raw.is_dir():
            for f in raw.iterdir():
                if (f.is_file() and f.stat().st_size < 5_000_000
                        and any(h in f.name.lower() for h in LICENCE_HINTS)
                        and f.suffix.lower() in (".pdf", ".txt", ".md", ".html")):
                    z.write(f, "licence/" + f.name)
    tmp.replace(zip_path)

    if thumb.exists():
        shutil.copyfile(thumb, out_dir / f"{cid}-thumb.png")
    info = {
        "id": cid,
        "version": version,
        "file": zip_path.name,
        "size_bytes": zip_path.stat().st_size,
        "sha256": sha256_of(zip_path),
        "thumb_file": f"{cid}-thumb.png" if thumb.exists() else "",
        "model_bytes": sum(f.stat().st_size for _, f in parts),
    }
    if tiles:
        info["format"] = "tiles-v1"
    (out_dir / f"{cid}-v{version}.json").write_text(json.dumps(info, indent=2), encoding="utf-8")
    print(f"{cid}: {zip_path.name}  {info['size_bytes'] / 1e6:.1f} MB "
          f"(model {info['model_bytes'] / 1e6:.1f} MB)  sha256 {info['sha256'][:16]}...  "
          f"{time.time() - t0:.0f} s")
    return info


def _credits_text(cave_dir: Path, meta: dict) -> str:
    cid = meta["id"]
    text = (f"{meta.get('name', cid)}\nScan: {meta.get('credit', 'unknown')}\n"
            f"Licence: {meta.get('license', 'unknown')}\nSource: {meta.get('source_url', '')}\n")
    source = cave_dir / "raw" / "SOURCE.txt"
    if source.exists():
        text += "\n" + source.read_text(encoding="utf-8", errors="replace")
    return text


def _package_locked(cave_dir, meta, parts, thumb, out_path, password, public_thumb) -> dict:
    t0 = time.time()
    cid = meta["id"]
    version = int(meta.get("version", 1))
    total = sum(f.stat().st_size for _, f in parts)
    if total > MAX_LOCKED_BYTES:
        raise SystemExit(f"{cid}: {total / 1e9:.1f} GB is too big for a password. The game keeps a protected cave in "
                         f"memory, so the limit is {MAX_LOCKED_BYTES / 1e9:.0f} GB. Pack it without --password.")
    files = [("cave.json", json.dumps(dict(meta, version=version), indent=2, ensure_ascii=False).encode("utf-8")),
             *[(arc, f.read_bytes()) for arc, f in parts],
             ("CREDITS.txt", _credits_text(cave_dir, meta).encode("utf-8"))]
    if thumb.exists():
        files.append((meta.get("thumbnail", "thumb.png"), thumb.read_bytes()))
    public = {k: meta.get(k, "") for k in ("id", "name", "credit", "license", "source_url")}
    public.update(version=version, triangle_count=meta.get("triangle_count", 0), password_required=True)
    if public_thumb and thumb.exists():
        public["thumb_png"] = base64.b64encode(thumb.read_bytes()).decode("ascii")
    write_locked(out_path, public, files, password)
    info = {"id": cid, "version": version, "file": out_path.name, "size_bytes": out_path.stat().st_size,
            "sha256": sha256_of(out_path), "thumb_file": "",
            "model_bytes": sum(f.stat().st_size for _, f in parts),
            "password_required": True}
    (out_path.parent / f"{cid}-v{version}.json").write_text(json.dumps(info, indent=2), encoding="utf-8")
    print(f"{cid}: {out_path.name}  {info['size_bytes'] / 1e6:.1f} MB, password protected  {time.time() - t0:.0f} s")
    return info


def main() -> None:
    ap = argparse.ArgumentParser(description="Pack processed caves into release zips.")
    ap.add_argument("ids", nargs="*", help="cave ids (folder names)")
    ap.add_argument("--all", action="store_true", help="every cave in the caves folder")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--dist", type=Path, default=DEFAULT_DIST)
    ap.add_argument("--password", action="store_true",
                    help="protect the pack with a password (asked for, never typed on the command line; "
                         "or set CAVE_PASSWORD). Players need it to open the cave.")
    ap.add_argument("--public-thumbnail", action="store_true",
                    help="with --password: still show the thumbnail before unlocking")
    ap.add_argument("--tiles", action="store_true",
                    help="pack the streamed tile format (from tile_cave.py) instead of the .glb model; "
                         "written to dist/caves-tiles unless --dist is given")
    a = ap.parse_args()
    ids = list(a.ids)
    if a.all:
        ids = sorted(p.name for p in a.caves_root.iterdir()
                     if p.is_dir() and not p.name.startswith("_") and (p / "cave.json").exists())
    if not ids:
        ap.error("give cave ids or --all")
    password = ""
    if a.password:
        password = os.environ.get("CAVE_PASSWORD", "")
        if not password:
            password = getpass.getpass("Password for the cave pack: ")
            if password != getpass.getpass("Same password again: "):
                raise SystemExit("Passwords do not match.")
        if len(password) < 6:
            raise SystemExit("Please use a password of at least 6 characters.")
    for cid in ids:
        package(a.caves_root / cid, a.dist / ("caves-tiles" if a.tiles else "caves"), password,
                a.public_thumbnail, a.tiles)


if __name__ == "__main__":
    sys.exit(main())
