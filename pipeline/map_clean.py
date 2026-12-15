"""Clean base maps: accurate, true-scale geometry meant to be finished by hand in
Inkscape or Illustrator (names, symbols, notes). No legend, no title block, no symbols:
plain passage fill, crisp wall lines, a simple scale bar and north arrow, one SVG layer
per element so each can be hidden, recoloured or deleted.

Layers in every SVG (Inkscape shows them in Layers and Objects):
  fill, walls, levels (where passages stack: upper over lower), slice, sections,
  section-lines, centreline, grid, scalebar, north, caption (one small line: cave name,
  sheet, scale, scan credit and licence; the licence of the scan may require the credit).

Used by make_map.py (--style clean, the default).
"""
from __future__ import annotations

import math
from pathlib import Path

import numpy as np
import matplotlib.pyplot as plt
from matplotlib.collections import LineCollection
from matplotlib.patches import Polygon
from scipy import ndimage
from scipy.spatial import cKDTree

import make_map as mm

FT = 3.28084
INK = "#111111"
FILL = "#d6d6d6"
LEVEL = "#7fb3e0"
plt.rcParams["svg.fonttype"] = "none"          # text stays editable text in Inkscape
LAYERS = ["fill", "levels", "walls", "slice", "context", "section-lines", "sections", "centreline",
          "grid", "scalebar", "north", "caption"]


class Units:
    def __init__(self, name):
        self.feet = name.lower().startswith("f")
        self.k = FT if self.feet else 1.0
        self.name = "feet" if self.feet else "metres"
        self.short = "ft" if self.feet else "m"

    def n(self, metres, nd=0):
        return f"{metres * self.k:.{nd}f}"


# ------------------------------------------------------------------ geometry helpers

def keep_pillars(raw, cell, min_hole_m2=0.3):
    """Close scan speckle, but keep real pillars and islands open."""
    r = max(1, int(round(0.25 / cell)))
    st = ndimage.generate_binary_structure(2, 1)
    m = ndimage.binary_closing(raw, st, iterations=r) | raw
    holes = ndimage.binary_fill_holes(m) & ~m
    lab, n = ndimage.label(holes)
    if n:
        area = ndimage.sum(holes, lab, range(1, n + 1)) * cell * cell
        m |= np.r_[False, area < min_hole_m2][lab]
    m = ndimage.binary_opening(m, st, iterations=1)
    lab, n = ndimage.label(m)
    if n > 1:
        area = ndimage.sum(m, lab, range(1, n + 1)) * cell * cell
        m &= np.r_[False, area >= 0.2][lab]
    return m


def stacked_levels(V, extent, cell, shape, lc=0.4, gap=0.5):
    """Where one passage runs over another: columns that meet floor, ceiling, then another
    floor and ceiling going up (rock at least `gap` thick, upper passage at least 1 m high)."""
    u0, u1, v0, v1 = extent
    nx = int((u1 - u0) / lc) + 1
    ny = int((v1 - v0) / lc) + 1
    cid = np.clip(((V[:, 1] - v0) / lc).astype(np.int64), 0, ny - 1) * nx + \
        np.clip(((V[:, 0] - u0) / lc).astype(np.int64), 0, nx - 1)
    z = V[:, 2]
    for _ in range(3):
        order = np.lexsort((z, cid))
        cid, z = cid[order], z[order]
        newcell = np.r_[True, cid[1:] != cid[:-1]]
        clu = np.cumsum(newcell | np.r_[True, np.diff(z) > gap]) - 1
        cnt = np.bincount(clu)
        keep = cnt[clu] >= 4
        if keep.all():
            break
        cid, z = cid[keep], z[keep]
    cell_idx = np.cumsum(newcell) - 1
    rank = clu - clu[newcell][cell_idx]
    nclu = clu[-1] + 1
    zmean = np.bincount(clu, z, nclu) / np.bincount(clu, minlength=nclu)
    crank = np.zeros(nclu, np.int64)
    crank[clu] = rank
    ccell = np.zeros(nclu, np.int64)
    ccell[clu] = cid
    L = np.full((4, ny * nx), np.nan)
    for r in range(4):
        s = crank == r
        L[r, ccell[s]] = zmean[s]
    L = L.reshape(4, ny, nx)
    count = np.bincount(ccell, minlength=nx * ny).reshape(ny, nx)
    with np.errstate(invalid="ignore"):
        st = (count >= 4) & (L[2] - L[1] > gap) & (L[3] - L[2] > 1.0)
    st = ndimage.binary_opening(st, iterations=1)
    lab, n = ndimage.label(st)
    if n:
        area = ndimage.sum(st, lab, range(1, n + 1)) * lc * lc
        st &= np.r_[False, area >= 2.0][lab]
    iy = np.minimum(((np.arange(shape[0]) + 0.5) * cell / lc).astype(int), ny - 1)
    ix = np.minimum(((np.arange(shape[1]) + 0.5) * cell / lc).astype(int), nx - 1)
    return st[iy[:, None], ix[None, :]]


def contour_segments(cs):
    out = []
    for path in cs.get_paths():
        for poly in path.to_polygons(closed_only=False):
            if len(poly) > 1:
                out.append(np.stack([poly[:-1], poly[1:]], 1))
    return np.concatenate(out) if out else np.zeros((0, 2, 2))


# ------------------------------------------------------------------ page

class Page:
    def __init__(self, paper, a):
        w, h = mm.PAPER_MM[paper]
        self.w, self.h = w, h
        self.a = a
        self.fig = plt.figure(figsize=(w / 25.4, h / 25.4))
        self.box = (12, 22, w - 24, h - 34)     # map area; furniture goes in the bottom strip

    def axes(self, extent, scale, box=None):
        bx, by, bw, bh = box or self.box
        u0, u1, v0, v1 = extent
        w = (u1 - u0) * 1000 / scale
        h = (v1 - v0) * 1000 / scale
        ax = self.fig.add_axes([(bx + (bw - w) / 2) / self.w, (by + (bh - h) / 2) / self.h, w / self.w, h / self.h])
        ax.set_xlim(u0, u1)
        ax.set_ylim(v0, v1)
        ax.set_aspect("equal", adjustable="box")
        ax.set_axis_off()
        ax.patch.set_alpha(0)
        return ax

    def strip(self):
        ax = self.fig.add_axes([0, 0, 1, 20 / self.h])
        ax.set_xlim(0, self.w)
        ax.set_ylim(0, 20)
        ax.set_axis_off()
        ax.patch.set_alpha(0)
        return ax

    def save(self, base: Path):
        base.parent.mkdir(parents=True, exist_ok=True)
        self.fig.patch.set_alpha(0 if self.a.transparent else 1)
        self.fig.savefig(mm.outpath(base, ".pdf"), dpi=300)
        self.fig.savefig(mm.outpath(base, ".png"), dpi=self.a.png_dpi, transparent=self.a.transparent)
        svg = mm.outpath(base, ".svg")
        self.fig.savefig(svg, dpi=200, transparent=True)
        merge_layers(svg)
        plt.close(self.fig)


def merge_layers(svg: Path):
    """Gather every element tagged with a layer name into ONE Inkscape layer per name."""
    import re
    import xml.etree.ElementTree as ET
    ns = {"svg": "http://www.w3.org/2000/svg", "xlink": "http://www.w3.org/1999/xlink",
          "inkscape": "http://www.inkscape.org/namespaces/inkscape"}
    for k, v in ns.items():
        ET.register_namespace("" if k == "svg" else k, v)
    tree = ET.parse(svg)
    root = tree.getroot()
    parent = {c: p for p in root.iter() for c in p}
    pat = re.compile(r"^(%s)(_\d+)?$" % "|".join(map(re.escape, LAYERS)))
    groups = {}
    for el in list(root.iter("{%s}g" % ns["svg"])):
        m = pat.match(el.get("id", ""))
        if not m or any(pat.match(a.get("id", "")) for a in _ancestors(el, parent)):
            continue
        groups.setdefault(m.group(1), []).append(el)
    for name in [n for n in LAYERS if n in groups]:
        layer = ET.SubElement(root, "{%s}g" % ns["svg"], {
            "id": f"layer-{name}", "{%s}groupmode" % ns["inkscape"]: "layer", "{%s}label" % ns["inkscape"]: name})
        for el in groups[name]:
            parent[el].remove(el)
            layer.append(el)
    tree.write(svg, encoding="utf-8", xml_declaration=True)


def _ancestors(el, parent):
    while el in parent:
        el = parent[el]
        yield el


def furniture(pg: Page, u: Units, scale, caption, north=True):
    ax = pg.strip()
    # scale bar in the chosen unit (and the other one underneath, thin)
    max_mm = 80
    for row, (k, name) in enumerate([(u.k, u.name), (FT if not u.feet else 1.0, "metres" if u.feet else "feet")]):
        L = nice_down(max_mm * scale / 1000 * k)
        length = L / k * 1000 / scale
        y = 11 if row == 0 else 4
        lw = 0.8 if row == 0 else 0.5
        ax.plot([14, 14 + length], [y, y], color=INK, lw=lw, gid="scalebar")
        for t in (0, L / 2, L):
            x = 14 + t / k * 1000 / scale
            ax.plot([x, x], [y, y + 1.5], color=INK, lw=lw, gid="scalebar")
            ax.text(x, y + 2, f"{t:g}", ha="center", va="bottom", fontsize=6 if row == 0 else 5, gid="scalebar")
        ax.text(14 + length + 2, y, name, va="center", fontsize=6 if row == 0 else 5, gid="scalebar")
    if north:
        x0 = 14 + max_mm + 32
        ax.add_patch(Polygon([(x0, 15.5), (x0 - 1.6, 9), (x0, 10.5), (x0 + 1.6, 9)], closed=True, fc=INK,
                             ec=INK, lw=0.4, gid="north"))
        ax.text(x0, 16.2, "N", ha="center", va="bottom", fontsize=7, weight="bold", gid="north")
        ax.text(x0, 7.6, "grid north\n(not verified)", ha="center", va="top", fontsize=4.5, color="#555555",
                gid="north")
    ax.text(pg.w - 12, 4, caption, ha="right", va="bottom", fontsize=5.5, color="#444444", gid="caption")


def nice_down(x):
    e = 10 ** math.floor(math.log10(x))
    for m in (5, 2, 1):
        if m * e <= x:
            return m * e
    return e


def grid(ax, extent, u: Units, vertical=False, datum=0.0):
    """Light grid in the chosen unit. Plans: east/north from the scan centre. Profiles and
    cuts: distance along and height from the top of the scan (datum)."""
    u0, u1, v0, v1 = extent
    g = mm.nice(max(u1 - u0, v1 - v0) * u.k / 10)
    gy = mm.nice((v1 - v0) * u.k / 6) if vertical else g
    xs = np.arange(math.ceil(u0 * u.k / g) * g, u1 * u.k, g) / u.k
    ys = np.arange(math.ceil((v0 - datum) * u.k / gy) * gy, (v1 - datum) * u.k, gy) / u.k + datum
    segs = [[(x, v0), (x, v1)] for x in xs] + [[(u0, y), (u1, y)] for y in ys]
    ax.add_collection(LineCollection(segs, colors="#9a9a9a", linewidths=0.25, linestyles=(0, (2, 2)), zorder=0,
                                     gid="grid"))
    for x in xs:
        ax.text(x, v0, f"{x * u.k:g}", ha="center", va="top", fontsize=4.8, color="#777777", gid="grid")
    for y in ys:
        ax.text(u0, y, f"{(y - datum) * u.k:g} ", ha="right", va="center", fontsize=4.8, color="#777777", gid="grid")
    lab = (f"height ({u.short}, 0 = top of scan)" if vertical else f"north ({u.short})")
    ax.text(u0, v1, lab, ha="left", va="bottom", fontsize=4.8, color="#777777", gid="grid")


def write_dxf(path: Path, layers: dict, u: Units):
    mm.write_dxf(path, {k: np.asarray(v) * u.k for k, v in layers.items() if len(v)})
    if u.feet:      # mark the drawing units as feet
        s = path.read_text(encoding="ascii").replace("$INSUNITS\n70\n6", "$INSUNITS\n70\n2", 1)
        path.write_text(s, encoding="ascii")


def draw_area(ax, mask, ext, cell, fill=True, lw=0.8):
    ny, nx = mask.shape
    xg = ext[0] + (np.arange(nx) + 0.5) * cell
    yg = ext[2] + (np.arange(ny) + 0.5) * cell
    # smooth the cell edges away (about 1.5 cells), then trace: fill and wall are the same vector outline
    smooth = ndimage.gaussian_filter(mask.astype(float), 1.5)
    if fill:
        ax.contourf(xg, yg, smooth, levels=[0.5, 2.0], colors=[FILL], zorder=1).set_gid("fill")
    cs = ax.contour(xg, yg, smooth, levels=[0.5], colors=INK, linewidths=lw, zorder=3)
    cs.set_gid("walls")
    return contour_segments(cs)


def caption(cave, what, scale, u):
    m = cave.meta
    return (f"{m.get('name', cave.id)}  ·  {what}  ·  1:{scale}, {u.name}  ·  scan: {m.get('credit', '?')}, "
            f"licence {m.get('license', '?')}")


# ------------------------------------------------------------------ sheets

def plan(cave, a, u: Units, band=None, tag="plan"):
    cell, e0 = cave.cell, cave.extent
    V = cave.V
    if band:
        V = V[(V[:, 2] >= band[0]) & (V[:, 2] <= band[1])]
    _, raw = mm.raster(V[:, :2], V[:, 2], cell, e0, "min")
    mask = keep_pillars(raw, cell)
    if not mask.any():
        mm.log(f"  nothing between {band[0]} and {band[1]} m")
        return None
    ys, xs = np.nonzero(mask)
    lo = np.array([e0[0] + xs.min() * cell, e0[2] + ys.min() * cell])
    hi = np.array([e0[0] + (xs.max() + 1) * cell, e0[2] + (ys.max() + 1) * cell])
    pad = np.maximum((hi - lo) * 0.05, 1.0)
    ext = (lo[0] - pad[0], hi[0] + pad[0], lo[1] - pad[1], hi[1] + pad[1])
    pg = Page(a.paper, a)
    scale = mm.fit_scale(ext, pg.box, a.scale)
    ax = pg.axes(ext, scale)
    walls = draw_area(ax, mask, e0, cell)
    st = stacked_levels(V, e0, cell, mask.shape) & mask
    if st.any():
        rgba = np.zeros(mask.shape + (4,))
        rgba[st] = list(plt.matplotlib.colors.to_rgba(LEVEL, 0.45))
        ax.imshow(rgba, extent=(e0[0], e0[0] + mask.shape[1] * cell, e0[2], e0[2] + mask.shape[0] * cell),
                  origin="lower", interpolation="nearest", zorder=2).set_gid("levels")
    if a.grid:
        grid(ax, ext, u)
    what = (f"plan, only passage between {u.n(band[0], 1)} and {u.n(band[1], 1)} {u.short}" if band
            else "plan, all levels") + " (heights: 0 = top of scan)"
    furniture(pg, u, scale, caption(cave, what, scale, u))
    base = Path(a.out) / cave.id / f"{cave.id}_{tag}"
    pg.save(base)
    write_dxf(mm.outpath(base, ".dxf"), {"walls": walls}, u)
    mm.log(f"  {base.name}: 1:{scale}, stacked levels on {st.sum() / mask.sum() * 100:.0f}% of the plan")
    return base


def slice_sheet(cave, a, u: Units, h, t):
    cell, e0 = cave.cell, cave.extent
    pg = Page(a.paper, a)
    _, raw_all = mm.raster(cave.V[:, :2], cave.V[:, 2], cell, e0, "min")
    all_mask = keep_pillars(raw_all, cell)
    scale = mm.fit_scale(e0, pg.box, a.scale)
    ax = pg.axes(e0, scale)
    # faint outline of the whole cave for context (own layer, easy to hide)
    xg = e0[0] + (np.arange(all_mask.shape[1]) + 0.5) * cell
    yg = e0[2] + (np.arange(all_mask.shape[0]) + 0.5) * cell
    ax.contour(xg, yg, ndimage.gaussian_filter(all_mask.astype(float), 0.8), levels=[0.5], colors="#aaaaaa",
               linewidths=0.35, linestyles="dashed", zorder=1).set_gid("context")
    heights = [h] if t <= 0.05 else np.arange(h - t / 2, h + t / 2 + 1e-9, max(t / 6, 0.02))
    segs = [s[:, :, :2] for hh in heights if len(s := mm.slice_segments(cave.V, cave.T, np.array([0, 0, 1.0]), hh))]
    segs = np.concatenate(segs) if segs else np.zeros((0, 2, 2))
    if t > 0.05:       # a thick slice: fill what lies in the slab as well
        V = cave.V[np.abs(cave.V[:, 2] - h) <= t / 2]
        _, raw = mm.raster(V[:, :2], V[:, 2], cell, e0, "min")
        draw_area(ax, keep_pillars(raw, cell), e0, cell, lw=0.5)
    ax.add_collection(LineCollection(segs, colors=INK, linewidths=0.8, zorder=4, gid="slice"))
    if a.grid:
        grid(ax, e0, u)
    what = f"horizontal slice at {u.n(h, 1)} {u.short}" + (f", {u.n(t, 1)} {u.short} thick" if t > 0.05 else "")
    furniture(pg, u, scale, caption(cave, what + " (0 = top of scan)", scale, u))
    base = Path(a.out) / cave.id / f"{cave.id}_slice_{mm.tag_height(h)}"
    pg.save(base)
    write_dxf(mm.outpath(base, ".dxf"), {"slice": segs}, u)
    mm.log(f"  {base.name}: {len(segs):,} wall segments")
    return base


def profile_mask(s, z, cell, ext):
    _, m = mm.raster(np.column_stack([s, z]), z, cell, ext, "min")
    return keep_pillars(m, cell)


def profiles(cave, a, u: Units):
    """Projected profile (whole cave seen side-on) and extended profile (unrolled along
    the automatic centreline), plus cross-sections every N metres on a separate sheet."""
    cell, V = cave.cell, cave.V
    xy = V[::max(1, len(V) // 200000), :2]
    w, vec = np.linalg.eigh(np.cov((xy - xy.mean(0)).T))
    d = vec[:, -1] if vec[0, -1] >= 0 else -vec[:, -1]
    bearing = math.degrees(math.atan2(d[0], d[1])) % 360
    pu = V[:, :2] @ d
    zext = (float(cave.lo[2]) - 1, float(cave.hi[2]) + 1)
    pext = (float(pu.min()) - 1, float(pu.max()) + 1) + zext
    pmask = profile_mask(pu, V[:, 2], cell, pext)
    floor, plan_mask = cave.plan_grids()
    cl = mm.centreline(plan_mask, cell, cave.extent)
    out = []
    # projected
    pg = Page(a.paper, a)
    scale = mm.fit_scale(pext, pg.box, a.scale)
    ax = pg.axes(pext, scale)
    walls = draw_area(ax, pmask, pext, cell)
    if a.grid:
        grid(ax, pext, u, vertical=True, datum=float(cave.hi[2]))
    furniture(pg, u, scale, caption(cave, f"projected profile, looking {(bearing + 90) % 360:.0f}° "
                                          f"(cave axis {bearing:.0f}°)", scale, u), north=False)
    base = Path(a.out) / cave.id / f"{cave.id}_profile_projected"
    pg.save(base)
    write_dxf(mm.outpath(base, ".dxf"), {"walls": walls}, u)
    out.append(base)
    if cl is None or len(cl) < 4:
        return out
    # extended
    seg = np.r_[0, np.cumsum(np.linalg.norm(np.diff(cl, axis=0), axis=1))]
    total = float(seg[-1])
    dist = ndimage.distance_transform_edt(plan_mask) * cell
    e0 = cave.extent
    ci = np.clip(((cl[:, 0] - e0[0]) / cell).astype(int), 0, plan_mask.shape[1] - 1)
    cj = np.clip(((cl[:, 1] - e0[2]) / cell).astype(int), 0, plan_mask.shape[0] - 1)
    halfw = dist[cj, ci]
    tree = cKDTree(cl)
    dd, idx = tree.query(V[:, :2])
    keep = dd <= halfw[idx] * 1.4 + 1.0
    tang = np.gradient(cl, axis=0)
    tang /= np.linalg.norm(tang, axis=1, keepdims=True) + 1e-12
    ik = idx[keep]
    s = seg[ik] + np.einsum("ij,ij->i", V[keep, :2] - cl[ik], tang[ik])
    eext = (-1.0, total + 1) + zext
    emask = profile_mask(s, V[keep, 2], cell, eext)
    step = a.section_every or mm.nice(total / 8)
    stations = np.arange(step / 2, total, step)[:26]
    names = [chr(ord("A") + i) for i in range(len(stations))]
    pg = Page(a.paper, a)
    scale = mm.fit_scale(eext, pg.box, a.scale)
    ax = pg.axes(eext, scale)
    walls = draw_area(ax, emask, eext, cell)
    for st_, nm in zip(stations, names):
        ax.plot([st_, st_], [zext[0], zext[1]], color="#b03030", lw=0.4, ls=(0, (3, 2)), gid="section-lines")
        ax.text(st_, zext[1], nm, ha="center", va="bottom", fontsize=6, color="#b03030", gid="section-lines")
    if a.grid:
        grid(ax, eext, u, vertical=True, datum=float(cave.hi[2]))
    furniture(pg, u, scale, caption(cave, f"extended profile along automatic centreline, {u.n(total)} {u.short}",
                                    scale, u), north=False)
    base = Path(a.out) / cave.id / f"{cave.id}_profile_extended"
    pg.save(base)
    write_dxf(mm.outpath(base, ".dxf"), {"walls": walls}, u)
    out.append(base)
    # cross-sections: plan with centreline and section lines, sections on their own sheet
    secs = []
    for st_, nm in zip(stations, names):
        k = min(max(int(np.searchsorted(seg, st_)), 1), len(cl) - 2)
        p = cl[k]
        t = cl[k + 1] - cl[k - 1]
        t /= np.linalg.norm(t) + 1e-12
        nrm = np.array([t[0], t[1], 0.0])
        R = halfw[k] * 1.6 + 1.5
        near = np.linalg.norm(V[:, :2] - p, axis=1) < R
        sg = mm.slice_segments(V, cave.T[near[cave.T].all(1)], nrm, float(nrm[:2] @ p))
        perp = np.array([-t[1], t[0]])
        uv = np.stack([(sg[:, :, :2] - p) @ perp, sg[:, :, 2]], -1) if len(sg) else np.zeros((0, 2, 2))
        secs.append((nm, st_, p, perp, uv, halfw[k]))
    # sheet 1: plan outline + centreline + section lines
    pg = Page(a.paper, a)
    ext = cave.extent
    scale = mm.fit_scale(ext, pg.box, a.scale)
    ax = pg.axes(ext, scale)
    _, raw = mm.raster(V[:, :2], V[:, 2], cell, ext, "min")
    pw = draw_area(ax, keep_pillars(raw, cell), ext, cell)
    ax.plot(cl[:, 0], cl[:, 1], color="#2c6fbb", lw=0.6, gid="centreline")
    lines = []
    for nm, st_, p, perp, uv, hw in secs:
        a1, a2 = p - perp * (hw + 0.6), p + perp * (hw + 0.6)
        ax.plot([a1[0], a2[0]], [a1[1], a2[1]], color="#b03030", lw=0.6, gid="section-lines")
        ax.text(*a2, f" {nm}", fontsize=6, color="#b03030", va="center", gid="section-lines")
        lines.append([a1, a2])
    if a.grid:
        grid(ax, ext, u)
    furniture(pg, u, scale, caption(cave, f"plan with centreline and section lines every {u.n(step)} {u.short}",
                                    scale, u))
    base = Path(a.out) / cave.id / f"{cave.id}_sections_key"
    pg.save(base)
    write_dxf(mm.outpath(base, ".dxf"), {"walls": pw, "centreline": np.stack([cl[:-1], cl[1:]], 1),
                                        "section_lines": np.array(lines)}, u)
    out.append(base)
    # sheet 2: the sections, all at one scale, in a grid
    boxes = [(uv[..., 0].min() - 0.3, uv[..., 0].max() + 0.3, uv[..., 1].min() - 0.3, uv[..., 1].max() + 0.3)
             for *_, uv, _ in secs if len(uv)]
    if boxes:
        pg = Page(a.paper, a)
        bx, by, bw, bh = pg.box
        n = len(secs)
        cols = min(n, max(1, math.ceil(math.sqrt(n * bw / bh))))
        rows = math.ceil(n / cols)
        cw, rh = bw / cols, bh / rows
        sc = max(mm.fit_scale(b, (0, 0, cw - 6, rh - 10)) for b in boxes)
        if a.scale:
            sc = max(sc, a.scale)
        dxf = {}
        for i, (nm, st_, p, perp, uv, hw) in enumerate(secs):
            if not len(uv):
                continue
            r, c = divmod(i, cols)
            b = (uv[..., 0].min() - 0.3, uv[..., 0].max() + 0.3, uv[..., 1].min() - 0.3, uv[..., 1].max() + 0.3)
            sax = pg.axes(b, sc, (bx + c * cw, by + (rows - 1 - r) * rh, cw, rh - 7))
            sax.add_collection(LineCollection(uv, colors=INK, linewidths=0.7, gid="sections"))
            sax.text((b[0] + b[1]) / 2, b[3], f"{nm}  ({u.n(st_)} {u.short})", ha="center", va="bottom",
                     fontsize=6.5, gid="section-lines")
            dxf[f"section_{nm}"] = uv
        furniture(pg, u, sc, caption(cave, "cross-sections, looking along the centreline, all at one scale",
                                     sc, u), north=False)
        base = Path(a.out) / cave.id / f"{cave.id}_sections"
        pg.save(base)
        write_dxf(mm.outpath(base, ".dxf"), dxf, u)
        out.append(base)
    mm.log(f"  profiles: projected and extended ({total:.0f} m), {len(secs)} cross-sections")
    return out


def cut(cave, a, u: Units, spec, t, tag):
    V = cave.V
    if spec:
        nums = [float(x) for x in spec.split(",")]
    else:
        xy = V[::max(1, len(V) // 200000), :2]
        c = xy.mean(0)
        w, vec = np.linalg.eigh(np.cov((xy - c).T))
        dv = vec[:, -1]
        nums = [c[0], c[1], math.degrees(math.atan2(dv[0], dv[1])) % 180]
    p = np.array(nums[:2])
    if len(nums) == 3:
        az = math.radians(nums[2])
        dirv = np.array([math.sin(az), math.cos(az)])
    else:
        dirv = np.array(nums[2:4]) - p
        dirv /= np.linalg.norm(dirv)
    n2 = np.array([-dirv[1], dirv[0]])
    off = float(n2 @ p)
    uu = (V[:, :2] - p) @ dirv
    dist = V[:, :2] @ n2 - off
    ext = (float(uu.min()) - 1, float(uu.max()) + 1, float(cave.lo[2]) - 1, float(cave.hi[2]) + 1)
    pg = Page(a.paper, a)
    scale = mm.fit_scale(ext, pg.box, a.scale)
    ax = pg.axes(ext, scale)
    if t > 0.05:
        keep = np.abs(dist) <= t / 2
        draw_area(ax, profile_mask(uu[keep], V[keep, 2], cave.cell, ext), ext, cave.cell, lw=0.5)
    sg = mm.slice_segments(V, cave.T, np.array([n2[0], n2[1], 0.0]), off)
    uv = np.stack([(sg[:, :, :2] - p) @ dirv, sg[:, :, 2]], -1) if len(sg) else np.zeros((0, 2, 2))
    ax.add_collection(LineCollection(uv, colors=INK, linewidths=0.8, zorder=4, gid="slice"))
    if a.grid:
        grid(ax, ext, u, vertical=True, datum=float(cave.hi[2]))
    azd = math.degrees(math.atan2(dirv[0], dirv[1])) % 360
    what = (f"vertical cut through E {u.n(p[0], 1)}, N {u.n(p[1], 1)} {u.short}, bearing {azd:.0f}°"
            + (f", {u.n(t, 1)} {u.short} band" if t > 0.05 else ", thin"))
    furniture(pg, u, scale, caption(cave, what, scale, u), north=False)
    base = Path(a.out) / cave.id / f"{cave.id}_{tag}"
    pg.save(base)
    write_dxf(mm.outpath(base, ".dxf"), {"cut": uv}, u)
    mm.log(f"  {base.name}: bearing {azd:.0f} deg, {t:g} m, 1:{scale}")
    return base
