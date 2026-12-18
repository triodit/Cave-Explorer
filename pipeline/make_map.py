"""Printable cave maps made straight from a processed cave's 3D model.

    python make_map.py joint-mitnor                       (all sample sheets)
    python make_map.py elaphes --sheets plan --band -12:-8
    python make_map.py elaphes --sheets slice --slice-at -10 --thickness 0.05
    python make_map.py elaphes --sheets cut --cut 0,0,90 --thickness 1.0

Heights are in metres below the highest point of the scan (0 m = top of the scan; we
do not know where the entrance or real datum is). Map coordinates are metres from the
middle of the scan; north is the scan's grid north (not checked against a compass).

Sheets (PDF to print, layered SVG for Inkscape/Illustrator, DXF line work for CAD/Therion):
  plan      whole cave flattened into one plan, all levels. Floor depth shading plus
            wall outlines traced every --level-step metres, coloured by height so upper
            and lower passages stay distinguishable. With --band LOW:HIGH only that band.
  slice     a thin horizontal cut at --slice-at (thickness --thickness), whole cave greyed behind.
  profile   extended profile along an automatic centreline (unrolled, floor and ceiling),
            with cross-sections every --section-every metres, marked on a small plan.
  cut       vertical cut through the cave along a line: --cut E,N,AZIMUTH (degrees from
            north) or --cut E1,N1,E2,N2. Thin (--thickness 0.05) or a band (e.g. 1.0) shown
            with depth colour.

Output: D:\\CaveGame\\maps\\<id>\\<id>_<sheet>.pdf/.svg/.dxf  (maps are made from scan data:
they follow the cave's licence and privacy rules, like the cave itself).
"""
from __future__ import annotations

import os
import sys

# numpy's maths library (MKL) loads some DLLs late, from PATH. When the conda env is not
# "activated" they are not found and Python dies without a message, so add them here.
_env = os.path.dirname(sys.executable)
os.environ["PATH"] = os.pathsep.join([os.path.join(_env, "Library", "bin"), _env, os.environ.get("PATH", "")])

import argparse
import json
import math
import re
import struct
import time
import zlib
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt                     # noqa: E402
import numpy as np                                  # noqa: E402
from matplotlib.collections import LineCollection   # noqa: E402
from matplotlib.colors import LightSource, Normalize  # noqa: E402
from scipy import ndimage                           # noqa: E402
from scipy.sparse import coo_matrix                 # noqa: E402
from scipy.sparse.csgraph import dijkstra           # noqa: E402
from scipy.spatial import cKDTree                   # noqa: E402

DEFAULT_CAVES_ROOT = Path(__file__).resolve().parents[2] / "caves"   # the caves folder next to the repo folder
DEFAULT_OUT = Path(__file__).resolve().parents[2] / "maps"
PAPER_MM = {"A4": (297, 210), "A3": (420, 297), "A2": (594, 420), "A1": (841, 594),
            "letter": (279.4, 215.9), "tabloid": (431.8, 279.4)}
SCALES = [25, 50, 75, 100, 150, 200, 250, 300, 400, 500, 750, 1000, 1500, 2000, 2500, 5000,
          7500, 10000, 15000, 20000, 25000, 50000]
MAX_VERTS = 40_000_000     # tiled caves with more points than this are thinned while loading
DEPTH_CMAP = "turbo_r"     # shallow = red/yellow, deep = blue
INK = "#1b1b1b"


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


# ------------------------------------------------------------------ loading

def _read_tiles(args):
    """Worker: read a run of tiles from tiles.bin -> (vertices float32 game axes, triangles).
    With thin > 0, points are merged on a grid of that size (metres) lined up for the whole cave."""
    bin_path, lods, thin = args
    verts, tris, base = [], [], 0
    with open(bin_path, "rb") as f:
        for l in lods:
            def part(name):
                f.seek(l["parts"][name][0])
                return zlib.decompress(f.read(l["parts"][name][1]))
            q = np.frombuffer(part("pos"), np.uint16).reshape(-1, 3)
            v = q / 65535.0 * np.array(l["size"]) + np.array(l["lo"])
            raw = part("idx")
            t = np.frombuffer(raw, np.uint16 if len(raw) == l["tris"] * 6 else np.uint32).reshape(-1, 3).astype(np.int64)
            if thin:
                _, inv, n = np.unique(np.floor(v / thin).astype(np.int64) @ np.array([1, 1 << 21, 1 << 42]),
                                      return_inverse=True, return_counts=True)
                v = np.column_stack([np.bincount(inv, v[:, k]) / n for k in range(3)])
                t = inv[t]
                t = t[(t[:, 0] != t[:, 1]) & (t[:, 1] != t[:, 2]) & (t[:, 0] != t[:, 2])]
            verts.append(v.astype(np.float32))
            tris.append((t + base).astype(np.int32))
            base += len(v)
    return np.concatenate(verts), np.concatenate(tris)


def load_tiles(cave_dir: Path, lod: int, cell: float | None):
    """Read one detail level of a tiled cave (tiles-v1). Very large caves are thinned to the
    map's own cell size as they load, so a cave of any length fits in memory."""
    idx = json.loads((cave_dir / "game" / "tiles.json").read_text(encoding="utf-8"))
    tiles = idx["tiles"]
    lod = min(lod, len(idx["levels"]) - 1)
    lods = [t["lods"][lod] for t in tiles]
    total = sum(l["verts"] for l in lods)
    thin = 0.0
    if total > MAX_VERTS:
        lo = np.min([t["lo"] for t in tiles], 0)
        hi = np.max([t["hi"] for t in tiles], 0)
        thin = cell or auto_cell(max(hi[0] - lo[0], hi[2] - lo[2]))
        log(f"  {total:,} points at detail level {lod}: thinning to the map cell ({thin * 100:.0f} cm)")
    keep = [{k: l[k] for k in ("parts", "size", "lo", "tris")} for l in lods]
    jobs = [(str(cave_dir / "game" / "tiles.bin"), keep[i:i + 32], thin) for i in range(0, len(keep), 32)]
    verts, tris, base = [], [], 0
    with ProcessPoolExecutor(min(8, os.cpu_count() or 1)) as ex:
        for v, t in ex.map(_read_tiles, jobs):
            verts.append(v)
            tris.append(t.astype(np.int64) + base)
            base += len(v)
    return np.concatenate(verts).astype(np.float64), np.concatenate(tris)


def auto_cell(span: float) -> float:
    return float(np.clip(span / 900, 0.03, 0.25))


def load_cave(cave_dir: Path, lod: int, cell: float | None = None):
    """Read the game model (one detail level of every chunk) into map axes:
    columns East, North, Height (metres). Returns vertices, triangles, cave.json."""
    meta = json.loads((cave_dir / "cave.json").read_text(encoding="utf-8"))
    if meta.get("format") == "tiles-v1" and (cave_dir / "game" / "tiles.json").exists():
        v, t = load_tiles(cave_dir, lod, cell)
        enh = np.column_stack([v[:, 0], -v[:, 2], v[:, 1]])
        enh[:, 2] -= enh[:, 2].max()
        return enh, t, meta
    path = cave_dir / meta.get("model", "game/cave.glb")
    data = path.read_bytes()
    jlen = struct.unpack_from("<I", data, 12)[0]
    g = json.loads(data[20:20 + jlen])
    bin0 = 20 + jlen + 8

    def acc(i, dtype, width):
        a = g["accessors"][i]
        bv = g["bufferViews"][a["bufferView"]]
        off = bin0 + bv.get("byteOffset", 0) + a.get("byteOffset", 0)
        return np.frombuffer(data, dtype, a["count"] * width, off).reshape(a["count"], width) if width > 1 \
            else np.frombuffer(data, dtype, a["count"], off)

    want = f"_l{lod}"
    nodes = [n for n in g["nodes"] if "mesh" in n and n.get("name", "").endswith(want)]
    if not nodes:                      # old single-mesh caves
        nodes = [n for n in g["nodes"] if "mesh" in n]
    verts, tris, base = [], [], 0
    for n in nodes:
        prim = g["meshes"][n["mesh"]]["primitives"][0]
        v = acc(prim["attributes"]["POSITION"], np.float32, 3).astype(np.float64) + np.array(n.get("translation", [0, 0, 0]))
        t = acc(prim["indices"], np.uint32, 1).reshape(-1, 3).astype(np.int64) + base
        verts.append(v)
        tris.append(t)
        base += len(v)
    v = np.concatenate(verts)
    enh = np.column_stack([v[:, 0], -v[:, 2], v[:, 1]])     # game (x, y-up, -z north) -> E, N, H
    enh[:, 2] -= enh[:, 2].max()                              # 0 m = highest point
    return enh, np.concatenate(tris), meta


# ------------------------------------------------------------------ geometry

def slice_segments(V, T, normal, offset):
    """Cut the mesh with the plane dot(p, normal) = offset. Returns (k, 2, 3) segments."""
    s = V @ normal - offset
    st = s[T]
    hit = (st.min(1) < 0) & (st.max(1) > 0)
    if not hit.any():
        return np.zeros((0, 2, 3))
    T, st = T[hit], st[hit]
    P = V[T]
    pts, ok = [], []
    for a, b in ((0, 1), (1, 2), (2, 0)):
        sa, sb = st[:, a], st[:, b]
        cross = (sa < 0) != (sb < 0)
        with np.errstate(divide="ignore", invalid="ignore"):
            f = np.where(cross, sa / (sa - sb), 0.0)
        pts.append(P[:, a] + (P[:, b] - P[:, a]) * f[:, None])
        ok.append(cross)
    pts, ok = np.stack(pts, 1), np.stack(ok, 1)
    first = np.argmax(ok, 1)
    ok2 = ok.copy()
    ok2[np.arange(len(ok)), first] = False
    second = np.argmax(ok2, 1)
    good = ok2.any(1)
    r = np.arange(len(ok))
    return np.stack([pts[r, first], pts[r, second]], 1)[good]


def raster(points_uv, values, cell, extent, reduce="min"):
    """Grid points into cells. Returns (grid of reduced values or nan), mask."""
    u0, u1, v0, v1 = extent
    nx = int(math.ceil((u1 - u0) / cell)) + 1
    ny = int(math.ceil((v1 - v0) / cell)) + 1
    ix = np.clip(((points_uv[:, 0] - u0) / cell).astype(np.int64), 0, nx - 1)
    iy = np.clip(((points_uv[:, 1] - v0) / cell).astype(np.int64), 0, ny - 1)
    flat = iy * nx + ix
    grid = np.full(nx * ny, np.inf if reduce == "min" else -np.inf)
    (np.minimum if reduce == "min" else np.maximum).at(grid, flat, values)
    grid = grid.reshape(ny, nx)
    mask = np.isfinite(grid)
    grid[~mask] = np.nan
    return grid, mask


def tidy_mask(mask, cell):
    """Close small gaps between scan points so passages read as solid areas."""
    r = max(1, int(round(0.25 / cell)))
    st = ndimage.generate_binary_structure(2, 1)
    m = ndimage.binary_closing(mask, st, iterations=r)
    m = ndimage.binary_fill_holes(m) & ndimage.binary_dilation(m, st, iterations=r)
    return m | mask


def fill_grid(grid, mask):
    """Fill empty cells inside the mask with the nearest value (for shading)."""
    if not np.isnan(grid[mask]).any():
        return grid
    idx = ndimage.distance_transform_edt(np.isnan(grid), return_distances=False, return_indices=True)
    out = grid[tuple(idx)]
    out[~mask] = np.nan
    return out


def skeleton(mask):
    """Zhang-Suen thinning of a boolean image."""
    img = np.pad(mask.astype(np.uint8), 1)
    while True:
        changed = False
        for step in (0, 1):
            p = [np.roll(np.roll(img, -dy, 0), -dx, 1) for dy, dx in
                 ((-1, 0), (-1, 1), (0, 1), (1, 1), (1, 0), (1, -1), (0, -1), (-1, -1))]
            b = sum(p)
            a = sum(((p[i] == 0) & (p[(i + 1) % 8] == 1)).astype(np.uint8) for i in range(8))
            if step == 0:
                c = (p[0] * p[2] * p[4] == 0) & (p[2] * p[4] * p[6] == 0)
            else:
                c = (p[0] * p[2] * p[6] == 0) & (p[0] * p[4] * p[6] == 0)
            rm = (img == 1) & (b >= 2) & (b <= 6) & (a == 1) & c
            if rm.any():
                img[rm] = 0
                changed = True
        if not changed:
            return img[1:-1, 1:-1].astype(bool)


def centreline(mask, cell, extent):
    """Longest path through the plan's skeleton, as (k, 2) E,N points every ~0.5 m."""
    big = mask
    lab, n = ndimage.label(mask)
    if n > 1:
        sizes = ndimage.sum(mask, lab, range(1, n + 1))
        big = lab == (1 + int(np.argmax(sizes)))
    sk = skeleton(ndimage.binary_opening(big, iterations=1) | big)
    ys, xs = np.nonzero(sk)
    if len(xs) < 2:
        return None
    index = -np.ones(sk.shape, np.int64)
    index[ys, xs] = np.arange(len(xs))
    rows, cols, w = [], [], []
    for dy, dx in ((0, 1), (1, 0), (1, 1), (1, -1)):
        y2, x2 = ys + dy, xs + dx
        ok = (y2 >= 0) & (y2 < sk.shape[0]) & (x2 >= 0) & (x2 < sk.shape[1])
        ok[ok] = sk[y2[ok], x2[ok]]
        rows.append(np.nonzero(ok)[0])
        cols.append(index[y2[ok], x2[ok]])
        w.append(np.full(ok.sum(), math.hypot(dx, dy)))
    rows, cols, w = map(np.concatenate, (rows, cols, w))
    G = coo_matrix((w, (rows, cols)), shape=(len(xs), len(xs))).tocsr()
    d0 = dijkstra(G, directed=False, indices=0)
    a = int(np.nanargmax(np.where(np.isinf(d0), -1, d0)))
    da, pred = dijkstra(G, directed=False, indices=a, return_predecessors=True)
    b = int(np.nanargmax(np.where(np.isinf(da), -1, da)))
    path = [b]
    while path[-1] != a and pred[path[-1]] >= 0:
        path.append(pred[path[-1]])
    pts = np.column_stack([extent[0] + (xs[path] + 0.5) * cell, extent[2] + (ys[path] + 0.5) * cell])
    # smooth and resample
    k = max(1, int(round(1.5 / cell)))
    if len(pts) > 2 * k + 1:
        ker = np.ones(2 * k + 1) / (2 * k + 1)
        pts = np.column_stack([np.convolve(np.pad(pts[:, i], k, mode="edge"), ker, "valid") for i in (0, 1)])
    seg = np.r_[0, np.cumsum(np.linalg.norm(np.diff(pts, axis=0), axis=1))]
    s = np.arange(0, seg[-1], 0.5)
    return np.column_stack([np.interp(s, seg, pts[:, 0]), np.interp(s, seg, pts[:, 1])])


# ------------------------------------------------------------------ sheet layout

class Sheet:
    """A paper sheet with a true-scale map frame on the left and a side column."""

    def __init__(self, paper: str, landscape=True, side_mm=105):
        w, h = PAPER_MM[paper]
        if not landscape:
            w, h = h, w
        self.w_mm, self.h_mm, self.side_mm, self.margin = w, h, side_mm, 12
        self.fig = plt.figure(figsize=(w / 25.4, h / 25.4))
        self.layers = []
        # thin border
        ax = self.fig.add_axes([0, 0, 1, 1])
        ax.set_axis_off()
        m = self.margin / 2
        ax.add_patch(plt.Rectangle((m / w, m / h), 1 - 2 * m / w, 1 - 2 * m / h, fill=False, lw=1.2, ec=INK))

    @property
    def frame_mm(self):
        """Usable map area (x, y, w, h) in mm."""
        m = self.margin
        return m, m, self.w_mm - self.side_mm - 2 * m, self.h_mm - 2 * m

    def map_axes(self, extent, scale, box_mm=None):
        """Axes at true scale: 1 m on the ground = 1000/scale mm on paper, centred in box_mm."""
        bx, by, bw, bh = box_mm or self.frame_mm
        u0, u1, v0, v1 = extent
        w = (u1 - u0) * 1000 / scale
        h = (v1 - v0) * 1000 / scale
        x = bx + (bw - w) / 2
        y = by + (bh - h) / 2
        ax = self.fig.add_axes([x / self.w_mm, y / self.h_mm, w / self.w_mm, h / self.h_mm])
        ax.set_xlim(u0, u1)
        ax.set_ylim(v0, v1)
        ax.set_aspect("equal", adjustable="box")
        ax.tick_params(labelsize=6, length=2, colors="#666666")
        for sp in ax.spines.values():
            sp.set_visible(False)
        return ax

    def side_axes(self, y_mm, h_mm):
        x = self.w_mm - self.side_mm - 2
        ax = self.fig.add_axes([x / self.w_mm, y_mm / self.h_mm, (self.side_mm - 8) / self.w_mm, h_mm / self.h_mm])
        ax.set_axis_off()
        ax.set_xlim(0, 1)
        ax.set_ylim(0, 1)
        return ax

    def save(self, base: Path, layer_names):
        base.parent.mkdir(parents=True, exist_ok=True)
        self.fig.savefig(outpath(base, ".pdf"), dpi=300)
        self.fig.savefig(outpath(base, ".png"), dpi=110)      # quick preview
        svg = outpath(base, ".svg")
        self.fig.savefig(svg, dpi=200)
        _make_inkscape_layers(svg, layer_names)
        plt.close(self.fig)


def outpath(base: Path, suffix: str) -> Path:
    return base.parent / (base.name + suffix)


def tag_height(h: float) -> str:
    return (f"{h:.1f}".replace("-", "minus").replace(".", "p")) + "m"


def fit_scale(extent, box_mm, wanted=None):
    if wanted:
        return wanted
    w = extent[1] - extent[0]
    h = extent[3] - extent[2]
    for s in SCALES:
        if w * 1000 / s <= box_mm[2] and h * 1000 / s <= box_mm[3]:
            return s
    return SCALES[-1]


def pad_extent(lo, hi, frac=0.06, minimum=1.0):
    p = np.maximum((hi - lo) * frac, minimum)
    return float(lo[0] - p[0]), float(hi[0] + p[0]), float(lo[1] - p[1]), float(hi[1] + p[1])


def nice(x):
    e = 10 ** math.floor(math.log10(x))
    for m in (1, 2, 5, 10):
        if m * e >= x:
            return m * e
    return 10 * e


def decorate_map(ax, extent, scale, north=True, grid=True):
    u0, u1, v0, v1 = extent
    span = max(u1 - u0, v1 - v0)
    if grid:
        g = nice(span / 8)
        ax.set_xticks(np.arange(math.ceil(u0 / g) * g, u1, g))
        ax.set_yticks(np.arange(math.ceil(v0 / g) * g, v1, g))
        ax.grid(True, color="#bbbbbb", lw=0.3, ls=(0, (2, 2)))
        ax.set_axisbelow(True)
    # scale bar (bottom left), about 1/5 of the frame
    L = nice((u1 - u0) / 6)
    x0 = u0 + (u1 - u0) * 0.03
    y0 = v0 + (v1 - v0) * 0.04
    th = (v1 - v0) * 0.008
    n = 4 if L / 4 == int(L / 4) or L < 4 else 5
    for i in range(n):
        ax.add_patch(plt.Rectangle((x0 + i * L / n, y0), L / n, th, fc=INK if i % 2 == 0 else "white",
                                   ec=INK, lw=0.5, gid="scalebar"))
    ax.text(x0, y0 + th * 2.2, "0", fontsize=6, ha="center", gid="scalebar")
    ax.text(x0 + L, y0 + th * 2.2, f"{L:g} m", fontsize=6, ha="center", gid="scalebar")
    ax.text(x0 + L / 2, y0 - th * 2.5, f"Scale 1:{scale}", fontsize=6.5, ha="center", va="top", gid="scalebar")
    if north:
        xa = u1 - (u1 - u0) * 0.05
        ya = v1 - (v1 - v0) * 0.12
        ln = (v1 - v0) * 0.07
        ax.annotate("", xy=(xa, ya + ln), xytext=(xa, ya), gid="north",
                    arrowprops=dict(arrowstyle="-|>", color=INK, lw=1.2, mutation_scale=12))
        ax.text(xa, ya + ln * 1.15, "N", ha="center", va="bottom", fontsize=10, weight="bold", gid="north")
        ax.text(xa, ya - ln * 0.15, "grid north\n(not verified)", ha="center", va="top", fontsize=5,
                color="#555555", gid="north")


def title_block(sheet, meta, title, lines, y_mm=None, h_mm=None):
    h = h_mm or 78
    ax = sheet.side_axes(sheet.margin, h)
    ax.add_patch(plt.Rectangle((0, 0), 1, 1, fill=False, ec=INK, lw=0.8))
    ax.text(0.05, 0.93, meta.get("name", meta.get("id", "")), fontsize=11, weight="bold", va="top", wrap=True)
    ax.text(0.05, 0.80, title, fontsize=8.5, va="top")
    y = 0.68
    for ln in lines:
        ax.text(0.05, y, ln, fontsize=6.2, va="top", color="#222222")
        y -= 0.075
    ax.text(0.05, 0.12, f"Scan: {meta.get('credit', 'unknown')}", fontsize=5.6, va="top", wrap=True)
    ax.text(0.05, 0.055, f"Licence: {meta.get('license', '?')}   Made with Cave Explorer, {time.strftime('%Y-%m-%d')}",
            fontsize=5.3, va="top", color="#444444")
    ax.set_gid("title")
    return ax


def colour_key(sheet, norm, label, y_mm, cmap=DEPTH_CMAP):
    ax = sheet.fig.add_axes([(sheet.w_mm - sheet.side_mm + 6) / sheet.w_mm, y_mm / sheet.h_mm,
                             (sheet.side_mm - 30) / sheet.w_mm, 4 / sheet.h_mm])
    cb = sheet.fig.colorbar(plt.cm.ScalarMappable(norm=norm, cmap=cmap), cax=ax, orientation="horizontal")
    cb.ax.tick_params(labelsize=6)
    cb.set_label(label, fontsize=6.5)
    ax.set_gid("key")


def _make_inkscape_layers(svg: Path, names):
    """Turn matplotlib's <g id="name"> groups into Inkscape layers with readable labels."""
    s = svg.read_text(encoding="utf-8")
    if "xmlns:inkscape" not in s:
        s = s.replace("<svg ", '<svg xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" ', 1)
    for n in names:
        s = re.sub(rf'<g id="{n}(_\d+)?"', lambda m: f'<g id="{m.group(0)[7:-1]}" inkscape:groupmode="layer" '
                   f'inkscape:label="{n}"', s)
    svg.write_text(s, encoding="utf-8")


def write_dxf(path: Path, layers: dict):
    """Minimal DXF (R12) with LINE entities. layers: name -> (k, 2, 2) segments in metres."""
    out = ["0", "SECTION", "2", "HEADER", "9", "$INSUNITS", "70", "6", "0", "ENDSEC",
           "0", "SECTION", "2", "TABLES", "0", "TABLE", "2", "LAYER", "70", str(len(layers))]
    for i, name in enumerate(layers):
        out += ["0", "LAYER", "2", name.upper(), "70", "0", "62", str(1 + i % 7), "6", "CONTINUOUS"]
    out += ["0", "ENDTAB", "0", "ENDSEC", "0", "SECTION", "2", "ENTITIES"]
    for name, segs in layers.items():
        for (x1, y1), (x2, y2) in np.asarray(segs).reshape(-1, 2, 2):
            out += ["0", "LINE", "8", name.upper(), "10", f"{x1:.3f}", "20", f"{y1:.3f}", "30", "0",
                    "11", f"{x2:.3f}", "21", f"{y2:.3f}", "31", "0"]
    out += ["0", "ENDSEC", "0", "EOF"]
    path.write_text("\n".join(out) + "\n", encoding="ascii")


# ------------------------------------------------------------------ sheets

class Cave:
    def __init__(self, cave_dir: Path, lod: int, cell: float | None):
        t = time.time()
        self.V, self.T, self.meta = load_cave(cave_dir, lod, cell)
        self.id = self.meta["id"]
        lo, hi = self.V.min(0), self.V.max(0)
        self.lo, self.hi = lo, hi
        span = max(hi[0] - lo[0], hi[1] - lo[1])
        self.cell = cell or auto_cell(span)
        log(f"{self.id}: {len(self.T):,} triangles, {hi[0]-lo[0]:.1f} x {hi[1]-lo[1]:.1f} m, "
            f"{-lo[2]:.1f} m deep, map cell {self.cell * 100:.0f} cm ({time.time() - t:.1f} s)")
        self.extent = pad_extent(lo[:2], hi[:2])
        self._plan = None

    def plan_grids(self, band=None):
        V = self.V
        if band:
            keep = (V[:, 2] >= band[0]) & (V[:, 2] <= band[1])
            V = V[keep]
        floor, mask = raster(V[:, :2], V[:, 2], self.cell, self.extent, "min")
        mask = tidy_mask(mask, self.cell)
        floor = fill_grid(floor, mask)
        return floor, mask

    def level_slices(self, lo_h, hi_h, step):
        out = []
        for h in np.arange(math.floor(hi_h / step) * step - step / 2, lo_h, -step):
            seg = slice_segments(self.V, self.T, np.array([0, 0, 1.0]), h)
            if len(seg):
                out.append((h, seg))
        return out


def sheet_plan(cave: Cave, a, band=None, tag="plan"):
    lo_h, hi_h = (band if band else (float(cave.lo[2]), 0.0))
    floor, mask = cave.plan_grids(band)
    if not mask.any():
        log(f"  nothing in band {band}")
        return None
    ys, xs = np.nonzero(mask)
    e0 = cave.extent
    sub_lo = np.array([e0[0] + xs.min() * cave.cell, e0[2] + ys.min() * cave.cell])
    sub_hi = np.array([e0[0] + (xs.max() + 1) * cave.cell, e0[2] + (ys.max() + 1) * cave.cell])
    sheet = Sheet(a.paper)
    extent = pad_extent(sub_lo, sub_hi) if band else e0
    scale = fit_scale(extent, sheet.frame_mm, a.scale)
    ax = sheet.map_axes(extent, scale)
    norm = Normalize(lo_h, hi_h)
    # depth shading of the floor, with hill shading so slopes and boulders read
    ls = LightSource(azdeg=315, altdeg=45)
    rgb = ls.shade(np.nan_to_num(floor, nan=lo_h), cmap=plt.get_cmap(DEPTH_CMAP), norm=norm,
                   blend_mode="soft", vert_exag=1, dx=cave.cell, dy=cave.cell)
    rgba = np.dstack([rgb[..., :3], np.where(mask, 0.55, 0.0)])
    im = ax.imshow(rgba, extent=(e0[0], e0[0] + mask.shape[1] * cave.cell, e0[2], e0[2] + mask.shape[0] * cave.cell),
                   origin="lower", interpolation="bilinear", zorder=1)
    im.set_gid("depth-shading")
    # wall outlines traced at several heights, coloured by height (upper levels drawn last, on top)
    dxf_walls = []
    slices = cave.level_slices(lo_h, hi_h, a.level_step)
    cm = plt.get_cmap(DEPTH_CMAP)
    for h, seg in sorted(slices, key=lambda t: t[0]):
        lc = LineCollection(seg[:, :, :2], colors=[cm(norm(h))], linewidths=0.35, zorder=3)
        lc.set_gid("walls-by-height")
        ax.add_collection(lc)
        dxf_walls.append(seg[:, :, :2])
    # overall outline of the band
    xg = e0[0] + (np.arange(mask.shape[1]) + 0.5) * cave.cell
    yg = e0[2] + (np.arange(mask.shape[0]) + 0.5) * cave.cell
    cs = ax.contour(xg, yg, ndimage.binary_opening(mask).astype(float), levels=[0.5], colors=INK,
                    linewidths=0.9, zorder=4)
    cs.set_gid("outline")
    decorate_map(ax, extent, scale)
    what = (f"Band {band[0]:g} m to {band[1]:g} m: only passage in this height range" if band
            else "Whole cave, all levels flattened into one plan")
    title_block(sheet, cave.meta, "Plan" + (" (height band)" if band else ""), [
        what,
        f"Fill: floor depth (lowest floor in the {'band' if band else 'cave'}), hill-shaded",
        f"Lines: walls traced every {a.level_step:g} m, coloured by height;",
        "  upper levels are drawn on top of lower ones",
        "Heights: 0 m = highest point of the scan",
        f"Scale 1:{scale} on {a.paper}. Grid in metres.",
    ])
    colour_key(sheet, norm, "height of traced walls / floor (m)", sheet.margin + 86)
    base = Path(a.out) / cave.id / f"{cave.id}_{tag}"
    sheet.save(base, ["depth-shading", "walls-by-height", "outline", "scalebar", "north", "title", "key"])
    if dxf_walls:
        write_dxf(outpath(base, ".dxf"), {"walls": np.concatenate(dxf_walls)})
    log(f"  {base.name}: 1:{scale}, {len(slices)} wall levels")
    return base


def sheet_slice(cave: Cave, a):
    h = a.slice_at if a.slice_at is not None else round(float(cave.lo[2] / 2), 1)
    t = max(a.thickness, 0.0)
    sheet = Sheet(a.paper)
    scale = fit_scale(cave.extent, sheet.frame_mm, a.scale)
    ax = sheet.map_axes(cave.extent, scale)
    _, mask_all = cave.plan_grids()
    e0 = cave.extent
    ax.imshow(np.where(mask_all, 0.88, 1.0), cmap="gray", vmin=0, vmax=1, origin="lower",
              extent=(e0[0], e0[0] + mask_all.shape[1] * cave.cell, e0[2], e0[2] + mask_all.shape[0] * cave.cell),
              zorder=1).set_gid("whole-cave")
    segs = []
    for hh in ([h] if t <= 0.05 else np.arange(h - t / 2, h + t / 2 + 1e-9, max(t / 5, 0.02))):
        s = slice_segments(cave.V, cave.T, np.array([0, 0, 1.0]), hh)
        if len(s):
            segs.append(s[:, :, :2])
    if segs:
        lc = LineCollection(np.concatenate(segs), colors=INK, linewidths=0.8, zorder=3)
        lc.set_gid("slice")
        ax.add_collection(lc)
    decorate_map(ax, cave.extent, scale)
    title_block(sheet, cave.meta, f"Horizontal slice at {h:g} m", [
        f"Cut through the rock at {h:g} m" + (f", {t:g} m thick" if t > 0.05 else " (thin cut)"),
        "Black: walls where the cut meets rock",
        "Grey: the rest of the cave (all levels) for reference",
        "Heights: 0 m = highest point of the scan",
        f"Scale 1:{scale} on {a.paper}. Grid in metres.",
    ])
    base = Path(a.out) / cave.id / f"{cave.id}_slice_{tag_height(h)}"
    sheet.save(base, ["whole-cave", "slice", "scalebar", "north", "title"])
    if segs:
        write_dxf(outpath(base, ".dxf"), {"slice": np.concatenate(segs)})
    log(f"  {base.name}: {sum(len(s) for s in segs):,} wall segments")
    return base


def sheet_profile(cave: Cave, a):
    floor, mask = cave.plan_grids()
    cl = centreline(mask, cave.cell, cave.extent)
    if cl is None or len(cl) < 4:
        log("  no centreline found")
        return None
    seg_len = np.r_[0, np.cumsum(np.linalg.norm(np.diff(cl, axis=0), axis=1))]
    total = seg_len[-1]
    # passage half-width along the line from the plan's distance transform
    dist = ndimage.distance_transform_edt(mask) * cave.cell
    e0 = cave.extent
    ci = np.clip(((cl[:, 0] - e0[0]) / cave.cell).astype(int), 0, mask.shape[1] - 1)
    cj = np.clip(((cl[:, 1] - e0[2]) / cave.cell).astype(int), 0, mask.shape[0] - 1)
    halfw = dist[cj, ci]
    # unroll: each vertex goes to its nearest centreline point if it lies within the passage
    tree = cKDTree(cl)
    d, idx = tree.query(cave.V[:, :2])
    keep = d <= halfw[idx] * 1.4 + 1.0
    # distance along the line: nearest centreline point plus the projection onto its direction
    tang = np.gradient(cl, axis=0)
    tang /= np.linalg.norm(tang, axis=1, keepdims=True) + 1e-12
    ik = idx[keep]
    s = seg_len[ik] + np.einsum("ij,ij->i", cave.V[keep, :2] - cl[ik], tang[ik])
    hgt = cave.V[keep, 2]
    side = d[keep]
    prof_ext = (-total * 0.03, total * 1.03, float(cave.lo[2]) - 1.0, 1.0)
    pgrid, pmask = raster(np.column_stack([s, hgt]), side, cave.cell, prof_ext, "min")
    pmask = tidy_mask(pmask, cave.cell)

    sheet = Sheet(a.paper)
    fx, fy, fw, fh = sheet.frame_mm
    sec_h = fh * 0.42
    scale = fit_scale(prof_ext, (fx, fy + sec_h, fw, fh - sec_h), a.scale)
    ax = sheet.map_axes(prof_ext, scale, (fx, fy + sec_h, fw, fh - sec_h))
    shade = np.where(pmask, np.clip(np.nan_to_num(fill_grid(pgrid, pmask), nan=0) / max(halfw.max(), 1), 0, 1), np.nan)
    ax.imshow(shade, cmap="Greys_r", vmin=-0.4, vmax=1.4, origin="lower", alpha=0.9, zorder=1,
              extent=(prof_ext[0], prof_ext[0] + pmask.shape[1] * cave.cell,
                      prof_ext[2], prof_ext[2] + pmask.shape[0] * cave.cell)).set_gid("profile-fill")
    xg = prof_ext[0] + (np.arange(pmask.shape[1]) + 0.5) * cave.cell
    yg = prof_ext[2] + (np.arange(pmask.shape[0]) + 0.5) * cave.cell
    ax.contour(xg, yg, ndimage.binary_opening(pmask).astype(float), levels=[0.5], colors=INK,
               linewidths=0.9, zorder=3).set_gid("profile-outline")
    decorate_map(ax, prof_ext, scale, north=False)
    ax.set_xlabel("distance along the passage (m)", fontsize=6.5)
    ax.set_ylabel("height (m)", fontsize=6.5)

    # cross-sections every N metres
    step = a.section_every or nice(total / 8)
    stations = np.arange(step / 2, total, step)[:12]
    names = [chr(ord("A") + i) for i in range(len(stations))]
    sec_data = []
    for st, nm in zip(stations, names):
        k = int(np.searchsorted(seg_len, st))
        k = min(max(k, 1), len(cl) - 2)
        p = cl[k]
        tvec = cl[k + 1] - cl[k - 1]
        tvec /= np.linalg.norm(tvec) + 1e-12
        nrm = np.array([tvec[0], tvec[1], 0.0])
        R = halfw[k] * 1.6 + 1.5
        near = np.linalg.norm(cave.V[:, :2] - p, axis=1) < R
        tri_ok = near[cave.T].all(1)
        sg = slice_segments(cave.V, cave.T[tri_ok], nrm, float(nrm[:2] @ p))
        perp = np.array([-tvec[1], tvec[0]])
        uv = np.stack([(sg[:, :, :2] - p) @ perp, sg[:, :, 2]], -1) if len(sg) else np.zeros((0, 2, 2))
        sec_data.append((nm, st, p, perp, uv, halfw[k]))
        ax.axvline(st, color="#c0392b", lw=0.5, ls=(0, (3, 2)), zorder=4).set_gid("section-marks")
        ax.text(st, prof_ext[3] - 0.3, nm, color="#c0392b", fontsize=7, ha="center", va="top", weight="bold",
                gid="section-marks")
    # sections laid out in a row under the profile, all at the same scale
    if sec_data:
        n = len(sec_data)
        cols = min(n, 6)
        rows = math.ceil(n / cols)
        cw, rh = fw / cols, sec_h / rows
        boxes = []
        for nm, st, p, perp, uv, hw in sec_data:
            if len(uv):
                boxes.append((uv[:, :, 0].min() - 0.5, uv[:, :, 0].max() + 0.5,
                              uv[:, :, 1].min() - 0.5, uv[:, :, 1].max() + 0.5))
            else:
                boxes.append(None)
        # one scale for every section, so they can be compared by eye
        sc = max(fit_scale(b, (0, 0, cw - 6, rh - 10)) for b in boxes if b) if any(boxes) else scale
        for i, ((nm, st, p, perp, uv, hw), box) in enumerate(zip(sec_data, boxes)):
            r, c = divmod(i, cols)
            if box is None:
                continue
            sax = sheet.map_axes(box, sc, (fx + c * cw, fy + (rows - 1 - r) * rh, cw, rh - 6))
            lc = LineCollection(uv, colors=INK, linewidths=0.6)
            lc.set_gid("cross-sections")
            sax.add_collection(lc)
            sax.set_xticks([])
            sax.set_yticks([])
            sax.set_title(f"{nm}–{nm}'  at {st:.0f} m  (1:{sc})", fontsize=6.5, pad=2)
    # little key plan with the centreline and section marks
    kax = sheet.side_axes(sheet.margin + 90, sheet.h_mm - sheet.margin * 2 - 96)
    kax.set_xlim(cave.extent[0], cave.extent[1])
    kax.set_ylim(cave.extent[2], cave.extent[3])
    kax.set_aspect("equal")
    kax.imshow(np.where(mask, 0.8, 1.0), cmap="gray", vmin=0, vmax=1, origin="lower",
               extent=(e0[0], e0[0] + mask.shape[1] * cave.cell, e0[2], e0[2] + mask.shape[0] * cave.cell))
    kax.plot(cl[:, 0], cl[:, 1], color="#2c6fbb", lw=0.8, gid="centreline")
    kax.plot(*cl[0], "o", color="#2c6fbb", ms=2.5)
    kax.text(*cl[0], " 0 m", fontsize=5, color="#2c6fbb")
    for nm, st, p, perp, uv, hw in sec_data:
        a1, a2 = p - perp * (hw + 0.8), p + perp * (hw + 0.8)
        kax.plot([a1[0], a2[0]], [a1[1], a2[1]], color="#c0392b", lw=0.7, gid="section-marks")
        kax.text(*a2, nm, fontsize=5.5, color="#c0392b", weight="bold")
    kax.set_title("Key plan: centreline (blue) and sections (red)", fontsize=6)
    title_block(sheet, cave.meta, "Extended profile and cross-sections", [
        f"Profile unrolled along an automatic centreline ({total:.0f} m)",
        "Fill: darker = closer to the centreline",
        f"Cross-sections every {step:g} m, looking along the line, all at one scale",
        "Side passages may fold onto the main line",
        "Heights: 0 m = highest point of the scan",
        f"Profile scale 1:{scale} on {a.paper}",
    ])
    base = Path(a.out) / cave.id / f"{cave.id}_profile"
    sheet.save(base, ["profile-fill", "profile-outline", "section-marks", "cross-sections", "centreline",
                      "scalebar", "title"])
    write_dxf(outpath(base, ".dxf"), {"centreline": np.stack([cl[:-1], cl[1:]], 1),
                                         **{f"section_{nm}": uv for nm, _, _, _, uv, _ in sec_data if len(uv)}})
    log(f"  {base.name}: centreline {total:.0f} m, {len(sec_data)} sections, 1:{scale}")
    return base


def sheet_cut(cave: Cave, a, spec=None, thickness=None, tag=None):
    spec = spec or a.cut
    t = a.thickness if thickness is None else thickness
    if spec:
        nums = [float(x) for x in spec.split(",")]
    else:   # default: along the cave's longest horizontal direction, through the middle
        xy = cave.V[::max(1, len(cave.V) // 200000), :2]
        c = xy.mean(0)
        w, vec = np.linalg.eigh(np.cov((xy - c).T))
        d = vec[:, -1]
        nums = [c[0], c[1], math.degrees(math.atan2(d[0], d[1])) % 180]
    if len(nums) == 3:
        p = np.array(nums[:2])
        az = math.radians(nums[2])
        dirv = np.array([math.sin(az), math.cos(az)])
    else:
        p = np.array(nums[:2])
        dirv = np.array(nums[2:4]) - p
        dirv /= np.linalg.norm(dirv)
        az = math.atan2(dirv[0], dirv[1])
    nrm2 = np.array([-dirv[1], dirv[0]])
    nrm = np.array([nrm2[0], nrm2[1], 0.0])
    off = float(nrm2 @ p)
    u_all = (cave.V[:, :2] - p) @ dirv
    dist = cave.V[:, :2] @ nrm2 - off
    u_rng = (float(u_all.min()) - 1, float(u_all.max()) + 1)
    ext = (u_rng[0], u_rng[1], float(cave.lo[2]) - 1.0, 1.0)
    sheet = Sheet(a.paper)
    scale = fit_scale(ext, sheet.frame_mm, a.scale)
    ax = sheet.map_axes(ext, scale)
    layers = ["scalebar", "title"]
    dxf = {}
    if t > 0.05:
        keep = np.abs(dist) <= t / 2
        g, m = raster(np.column_stack([u_all[keep], cave.V[keep, 2]]), np.abs(dist[keep]), cave.cell, ext, "min")
        m = tidy_mask(m, cave.cell)
        g = fill_grid(g, m)
        norm = Normalize(0, t / 2)
        ax.imshow(np.where(m, g, np.nan), cmap="viridis", norm=norm, origin="lower", alpha=0.85, zorder=1,
                  extent=(ext[0], ext[0] + m.shape[1] * cave.cell, ext[2], ext[2] + m.shape[0] * cave.cell)
                  ).set_gid("band")
        colour_key(sheet, norm, "distance from the cut line (m)", sheet.margin + 86, cmap="viridis")
        layers.insert(0, "band")
    sg = slice_segments(cave.V, cave.T, nrm, off)
    if len(sg):
        uv = np.stack([(sg[:, :, :2] - p) @ dirv, sg[:, :, 2]], -1)
        lc = LineCollection(uv, colors=INK, linewidths=0.8, zorder=3)
        lc.set_gid("cut")
        ax.add_collection(lc)
        layers.insert(0, "cut")
        dxf["cut"] = uv
    decorate_map(ax, ext, scale, north=False)
    ax.set_xlabel("distance along the cut line (m)", fontsize=6.5)
    ax.set_ylabel("height (m)", fontsize=6.5)
    azd = math.degrees(az) % 360
    # key plan with the cut line
    _, mask = cave.plan_grids()
    e0 = cave.extent
    kax = sheet.side_axes(sheet.margin + 96, sheet.h_mm - sheet.margin * 2 - 102)
    kax.set_xlim(e0[0], e0[1])
    kax.set_ylim(e0[2], e0[3])
    kax.set_aspect("equal")
    kax.imshow(np.where(mask, 0.8, 1.0), cmap="gray", vmin=0, vmax=1, origin="lower",
               extent=(e0[0], e0[0] + mask.shape[1] * cave.cell, e0[2], e0[2] + mask.shape[0] * cave.cell))
    a1, a2 = p + dirv * u_rng[0], p + dirv * u_rng[1]
    kax.plot([a1[0], a2[0]], [a1[1], a2[1]], color="#c0392b", lw=0.8)
    if t > 0.05:
        for sgn in (-1, 1):
            o = nrm2 * sgn * t / 2
            kax.plot([a1[0] + o[0], a2[0] + o[0]], [a1[1] + o[1], a2[1] + o[1]], color="#c0392b", lw=0.3, ls=":")
    kax.text(*a1, "start", fontsize=5, color="#c0392b")
    kax.set_title("Key plan: where the cut is (red)", fontsize=6)
    title_block(sheet, cave.meta, "Vertical cut" + (f", {t:g} m band" if t > 0.05 else ", thin"), [
        f"Cut line through E {p[0]:.1f}, N {p[1]:.1f}, bearing {azd:.0f} deg (grid)",
        "Black: rock walls where the vertical plane cuts the cave",
        (f"Colour: passage within {t / 2:g} m either side, by distance" if t > 0.05
         else "Thin cut: only the exact plane"),
        "Heights: 0 m = highest point of the scan",
        f"Scale 1:{scale} on {a.paper}",
    ])
    base = Path(a.out) / cave.id / f"{cave.id}_{tag or 'cut'}"
    sheet.save(base, layers)
    if dxf:
        write_dxf(outpath(base, ".dxf"), dxf)
    log(f"  {base.name}: bearing {azd:.0f} deg, {t:g} m, 1:{scale}")
    return base


# ------------------------------------------------------------------ main

def parse_band(s):
    lo, hi = (float(x) for x in s.split(":"))
    return (min(lo, hi), max(lo, hi))


def main() -> None:
    ap = argparse.ArgumentParser(description="Printable maps (PDF, layered SVG, DXF) from a processed cave.")
    ap.add_argument("id", help="cave id (folder in the caves folder)")
    ap.add_argument("--sheets", default="samples",
                    help="comma list of plan, band, slice, profile, cut, cutband, or 'samples' for all")
    ap.add_argument("--band", type=parse_band, help="height band LOW:HIGH in metres, e.g. -12:-8")
    ap.add_argument("--slice-at", type=float, help="height of the horizontal slice (m)")
    ap.add_argument("--thickness", type=float, default=0.05, help="slice/cut thickness in metres (0.05 = thin)")
    ap.add_argument("--cut", help="vertical cut: E,N,AZIMUTH or E1,N1,E2,N2 (metres, degrees from north)")
    ap.add_argument("--level-step", type=float, default=1.0, help="height step for wall outlines on plans (m)")
    ap.add_argument("--section-every", type=float, help="metres between cross-sections (default automatic)")
    ap.add_argument("--scale", type=int, help="map scale, e.g. 100 for 1:100 (default: largest that fits)")
    ap.add_argument("--paper", default="A3", choices=list(PAPER_MM), help="paper size (landscape)")
    ap.add_argument("--lod", type=int, default=1, help="detail level of the model to use (0 = full)")
    ap.add_argument("--cell", type=float, help="raster cell size in metres (default automatic)")
    ap.add_argument("--style", default="clean", choices=["clean", "technical"],
                    help="clean (default): plain base maps for finishing in Inkscape; technical: depth colours")
    ap.add_argument("--units", default="feet", choices=["feet", "metres"], help="units for scale bar, grid, DXF")
    ap.add_argument("--no-grid", dest="grid", action="store_false", help="leave out the grid layer")
    ap.add_argument("--transparent", action="store_true", help="PNG with a transparent background")
    ap.add_argument("--png-dpi", type=int, default=200, help="PNG resolution (default 200)")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--out", type=Path, default=DEFAULT_OUT)
    a = ap.parse_args()
    t0 = time.time()
    cave = Cave(a.caves_root / a.id, a.lod, a.cell)
    sheets = a.sheets.split(",")
    if "samples" in sheets:
        sheets = ["plan", "band", "slice", "profile", "cut", "cutband"]
    depth = float(-cave.lo[2])
    if a.style == "clean":
        import map_clean as mc
        u = mc.Units(a.units)
        if "samples" in a.sheets.split(","):
            sheets = ["plan", "band", "slice", "profile", "cut", "cutband"]
        for s in sheets:
            if s == "plan":
                mc.plan(cave, a, u, a.band, "plan_band" if a.band else "plan")
            elif s == "band":
                band = a.band or (round(-depth * 0.6, 1), round(-depth * 0.3, 1))
                mc.plan(cave, a, u, band, f"plan_band_{tag_height(band[0])}_to_{tag_height(band[1])}")
            elif s == "slice":
                h = a.slice_at if a.slice_at is not None else round(-depth / 2, 1)
                mc.slice_sheet(cave, a, u, h, a.thickness)
            elif s in ("profile", "sections"):
                mc.profiles(cave, a, u)
            elif s == "cut":
                mc.cut(cave, a, u, a.cut, a.thickness, "cut_thin" if a.thickness <= 0.05 else "cut")
            elif s == "cutband":
                mc.cut(cave, a, u, a.cut, max(a.thickness, 1.0), "cut_band")
            else:
                log(f"unknown sheet {s}")
        log(f"done in {time.time() - t0:.0f} s -> {a.out / cave.id}")
        return
    for s in sheets:
        if s == "plan":
            sheet_plan(cave, a, a.band if a.band else None, "plan_band" if a.band else "plan")
        elif s == "band":
            band = a.band or (round(-depth * 0.6, 1), round(-depth * 0.3, 1))
            sheet_plan(cave, a, band, f"plan_band_{tag_height(band[0])}_to_{tag_height(band[1])}")
        elif s == "slice":
            sheet_slice(cave, a)
        elif s == "profile":
            sheet_profile(cave, a)
        elif s == "cut":
            sheet_cut(cave, a, thickness=a.thickness, tag="cut_thin")
        elif s == "cutband":
            sheet_cut(cave, a, thickness=max(a.thickness, 1.0), tag="cut_band")
        else:
            log(f"unknown sheet {s}")
    log(f"done in {time.time() - t0:.0f} s -> {a.out / cave.id}")


if __name__ == "__main__":
    sys.exit(main())
