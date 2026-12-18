"""Write dist\\catalog.json: the list of caves the game shows in its menu.

    python make_catalog.py [--base-url URL]

Run package_cave.py first. Reads every dist\\caves\\<id>-v<version>.json (newest version
per cave) plus the cave's cave.json, and points download/thumbnail links at base_url
(from release.json, or --base-url, e.g. http://127.0.0.1:8765/caves/ for local testing).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_CAVES_ROOT = Path(__file__).resolve().parents[2] / "caves"   # the caves folder next to the repo folder
DEFAULT_DIST = HERE.parent / "dist"
CATALOG_FORMAT = 1


def region_of(meta: dict) -> str:
    if meta.get("region"):
        return meta["region"]
    m = re.search(r"\(([^)]+)\)\s*$", meta.get("name", ""))
    return m.group(1) if m else ""


def main() -> None:
    ap = argparse.ArgumentParser(description="Write dist/catalog.json for the game menu.")
    ap.add_argument("--base-url", default=None, help="URL folder holding the zips and thumbnails")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--dist", type=Path, default=DEFAULT_DIST)
    ap.add_argument("--out", type=Path, default=None, help="default: dist/catalog.json")
    ap.add_argument("--packs", default="caves",
                    help="folder in dist with the packs: caves (model format) or caves-tiles (streamed tiles)")
    a = ap.parse_args()
    base = a.base_url or json.loads((HERE / "release.json").read_text(encoding="utf-8"))["base_url"]
    if not base.endswith("/"):
        base += "/"

    newest: dict[str, dict] = {}
    for f in sorted((a.dist / a.packs).glob("*-v*.json")):
        info = json.loads(f.read_text(encoding="utf-8"))
        if info["id"] not in newest or info["version"] > newest[info["id"]]["version"]:
            newest[info["id"]] = info

    caves = []
    for cid, info in sorted(newest.items()):
        meta_path = a.caves_root / cid / "cave.json"
        meta = json.loads(meta_path.read_text(encoding="utf-8")) if meta_path.exists() else {}
        tiles_path = a.caves_root / cid / "game" / "tiles.json"
        if info.get("format") == "tiles-v1" and tiles_path.exists():
            # streamed tiles: counts from the tile index (full detail = level 0)
            tiles = json.loads(tiles_path.read_text())["tiles"]
            meta = dict(meta, triangle_count=sum(t["lods"][0]["tris"] for t in tiles),
                        triangle_count_all_lods=sum(l["tris"] for t in tiles for l in t["lods"]),
                        chunk_count=len(tiles))
        caves.append({
            "id": cid,
            "name": meta.get("name", cid),
            "region": region_of(meta),
            "credit": meta.get("credit", ""),
            "license": meta.get("license", ""),
            "source_url": meta.get("source_url", ""),
            "version": info["version"],
            "file": info["file"],
            "size_bytes": info["size_bytes"],
            "installed_bytes": info.get("model_bytes", 0),
            "sha256": info["sha256"],
            "download_url": base + info["file"],
            "thumb_url": base + info["thumb_file"] if info.get("thumb_file") else "",
            "triangle_count": meta.get("triangle_count", 0),
            "triangle_count_all_lods": meta.get("triangle_count_all_lods", 0),
            "chunk_count": meta.get("chunk_count", 1),
            **({"format": info["format"]} if info.get("format") else {}),
        })
    catalog = {
        "format": CATALOG_FORMAT,
        "generated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "base_url": base,
        "caves": caves,
    }
    out = a.out or a.dist / "catalog.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(catalog, indent=2, ensure_ascii=False), encoding="utf-8")
    total = sum(c["size_bytes"] for c in caves)
    print(f"{out}: {len(caves)} caves, {total / 1e9:.2f} GB in all")
    for c in caves:
        print(f"  {c['id']:16s} v{c['version']}  {c['size_bytes'] / 1e6:8.1f} MB  {c['name']}")


if __name__ == "__main__":
    sys.exit(main())
