"""Streamed tile format for long caves (prototype, "tiles-v1").

Takes a cave already processed by process_cave.py (its game/cave.glb, full-detail chunks)
and rebuilds every chunk as a streamable tile:

  * levels of detail chosen by GEOMETRIC ERROR (how far, in mm, the lighter mesh may
    stray from the full-detail surface), not by a fixed share of triangles;
  * colour and fine shape detail baked into two textures per tile and level
    (colour, and an object-space normal map), so the mesh itself can be much lighter;
  * tight packing: positions and texture coordinates as 16-bit integers inside the
    tile's box, deflate-compressed; textures as WebP;
  * one file of tiles (game/tiles.bin) plus an index (game/tiles.json) so the game can
    read any tile at any detail level on its own, while you fly.

Seams: tiles keep the small overlap they were built with, and borders are protected
while simplifying, so neighbours (and different detail levels of neighbours) still meet.

    python tile_cave.py peristerionas              # all tiles
    python tile_cave.py peristerionas --only 3     # one tile, for testing
"""
from __future__ import annotations

import os
import sys

_env = os.path.dirname(sys.executable)
os.environ["PATH"] = os.pathsep.join([os.path.join(_env, "Library", "bin"), _env, os.environ.get("PATH", "")])

import argparse        # noqa: E402
import io              # noqa: E402
import json            # noqa: E402
import math            # noqa: E402
import struct          # noqa: E402
import time            # noqa: E402
import zlib            # noqa: E402
from pathlib import Path  # noqa: E402

import numpy as np     # noqa: E402
import open3d as o3d   # noqa: E402
from PIL import Image  # noqa: E402

DEFAULT_CAVES_ROOT = Path(r"D:\CaveGame\caves")
# per level: largest allowed distance (99th percentile) from the full-detail surface, and texel size
LEVELS = [
    {"error": 0.020, "texel": 0.010},     # near: 2 cm shape error, 1 cm texels (+ normal map detail)
    {"error": 0.060, "texel": 0.030},
    {"error": 0.180, "texel": 0.090},
]
MAX_TEX = 4096


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


# ------------------------------------------------------------------ reading the current model

def read_chunks(glb: Path, lod=0):
    data = glb.read_bytes()
    jlen = struct.unpack_from("<I", data, 12)[0]
    g = json.loads(data[20:20 + jlen])
    bin0 = 20 + jlen + 8

    def acc(i, dtype, width):
        a = g["accessors"][i]
        bv = g["bufferViews"][a["bufferView"]]
        off = bin0 + bv.get("byteOffset", 0) + a.get("byteOffset", 0)
        arr = np.frombuffer(data, dtype, a["count"] * width, off)
        return arr.reshape(a["count"], width) if width > 1 else arr

    out = {}
    for n in g["nodes"]:
        name = n.get("name", "")
        if "mesh" not in n or not name.endswith(f"_l{lod}"):
            continue
        prim = g["meshes"][n["mesh"]]["primitives"][0]
        at = prim["attributes"]
        t = np.array(n.get("translation", [0, 0, 0]))
        V = acc(at["POSITION"], np.float32, 3).astype(np.float64) + t
        N = acc(at["NORMAL"], np.float32, 3).astype(np.float64)
        C = acc(at["COLOR_0"], np.uint8, 4)[:, :3].astype(np.float64) / 255.0      # linear
        T = acc(prim["indices"], np.uint32, 1).reshape(-1, 3).astype(np.int64)
        out[name[:-3]] = (V, N, C, T)
    return out


def linear_to_srgb(c):
    return np.where(c <= 0.0031308, c * 12.92, 1.055 * np.power(np.clip(c, 0, None), 1 / 2.4) - 0.055)


# ------------------------------------------------------------------ simplify by error

def legacy(V, T):
    m = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(V), o3d.utility.Vector3iVector(T.astype(np.int32)))
    return m


def error_of(mesh, sample):
    scene = o3d.t.geometry.RaycastingScene()
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(mesh))
    d = scene.compute_distance(o3d.core.Tensor(sample.astype(np.float32))).numpy()
    return float(np.percentile(d, 99))


def simplify_to_error(mesh, sample, err, min_tris=200):
    """Halve the triangle count until the error limit is passed, then search between."""
    best = mesh
    best_err = 0.0
    cur = mesh
    lo_n, hi_n = None, len(mesh.triangles)
    while len(cur.triangles) > min_tris:
        target = len(cur.triangles) // 2
        cand = cur.simplify_quadric_decimation(target, float("inf"), 1000.0)
        cand.remove_degenerate_triangles()
        cand.remove_unreferenced_vertices()
        if len(cand.triangles) > 0.9 * len(cur.triangles):
            break             # cannot get much lighter (mostly protected border): stop here
        e = error_of(cand, sample)
        if e > err:
            lo_n = len(cand.triangles)
            break
        best, best_err, cur = cand, e, cand
        hi_n = len(cand.triangles)
    if lo_n is not None:      # two more steps between the last good count and the failed one
        for _ in range(2):
            target = (lo_n + hi_n) // 2
            cand = best.simplify_quadric_decimation(target, float("inf"), 1000.0)
            cand.remove_degenerate_triangles()
            cand.remove_unreferenced_vertices()
            e = error_of(cand, sample)
            if e <= err:
                best, best_err, hi_n = cand, e, len(cand.triangles)
            else:
                lo_n = target
    return best, best_err


# ------------------------------------------------------------------ atlas and bake

def split_bowties(V, T):
    """A vertex shared by two fans of triangles that only touch at that point ("bow-tie")
    is non-manifold. Give each extra fan its own copy of the vertex (no visible change)."""
    V = V.copy()
    T = T.copy()
    for _ in range(3):
        nv = len(V)
        # incident triangles per vertex
        tv = T.reshape(-1)
        tri_of = np.repeat(np.arange(len(T)), 3)
        order = np.argsort(tv, kind="stable")
        tv_s, tri_s = tv[order], tri_of[order]
        starts = np.searchsorted(tv_s, np.arange(nv + 1))
        # quick screen: vertex is suspicious if its fan's edge graph isn't connected
        new_v, changed = [], False
        for v in range(nv):
            a, b = starts[v], starts[v + 1]
            if b - a < 2:
                continue
            tris = tri_s[a:b]
            # neighbours of v in each triangle
            others = [tuple(int(x) for x in T[t] if x != v) for t in tris]
            parent = list(range(len(tris)))

            def find(i):
                while parent[i] != i:
                    parent[i] = parent[parent[i]]
                    i = parent[i]
                return i
            seen = {}
            for i, oth in enumerate(others):
                for u in oth:
                    if u in seen:
                        parent[find(i)] = find(seen[u])
                    else:
                        seen[u] = i
            roots = {}
            for i in range(len(tris)):
                roots.setdefault(find(i), []).append(i)
            if len(roots) < 2:
                continue
            for k, grp in enumerate(list(roots.values())[1:]):
                nid = nv + len(new_v)
                new_v.append(v)
                for i in grp:
                    row = T[tris[i]]
                    row[row == v] = nid
                changed = True
        if new_v:
            V = np.vstack([V, V[np.array(new_v)]])
        if not changed:
            break
    return V, T


def make_manifold(mesh):
    mesh.remove_duplicated_vertices()
    mesh.remove_degenerate_triangles()
    mesh.remove_duplicated_triangles()
    mesh.remove_non_manifold_edges()
    mesh.remove_unreferenced_vertices()
    V, T = split_bowties(np.asarray(mesh.vertices), np.asarray(mesh.triangles).astype(np.int64))
    return legacy(V, T)


def pow2(x):
    return 1 << max(6, int(math.ceil(math.log2(max(x, 1)))))


def charts_atlas(low, texel, gutter=2):
    """Simple, robust texture atlas: triangles grouped by which of the 6 axis directions
    they face (using smoothed normals) and by connectivity; each group is flattened onto
    the plane facing its average normal and the groups are packed onto shelves."""
    from scipy.sparse import coo_matrix
    from scipy.sparse.csgraph import connected_components
    V = np.asarray(low.vertices)
    T = np.asarray(low.triangles).astype(np.int64)
    low.compute_vertex_normals()
    vn = np.asarray(low.vertex_normals)
    tn = vn[T].sum(1)
    tn /= np.linalg.norm(tn, axis=1, keepdims=True) + 1e-12
    ax = np.argmax(np.abs(tn), 1)
    cls = ax * 2 + (tn[np.arange(len(T)), ax] < 0)
    # edge adjacency between triangles of the same class
    e = np.sort(np.stack([T[:, [0, 1]], T[:, [1, 2]], T[:, [2, 0]]], 1).reshape(-1, 2), 1)
    tri = np.repeat(np.arange(len(T)), 3)
    key = e[:, 0] * (len(V) + 1) + e[:, 1]
    order = np.argsort(key, kind="stable")
    ks, ts = key[order], tri[order]
    same = ks[1:] == ks[:-1]
    a, b = ts[:-1][same], ts[1:][same]
    # smooth the direction classes over neighbouring triangles (fewer, larger charts)
    nb = np.full((len(T), 3), -1, np.int64)
    pairs = np.concatenate([np.stack([a, b], 1), np.stack([b, a], 1)])
    pairs = pairs[np.argsort(pairs[:, 0], kind="stable")]
    first = np.searchsorted(pairs[:, 0], np.arange(len(T)))
    slot = np.arange(len(pairs)) - first[pairs[:, 0]]
    keep = slot < 3
    nb[pairs[keep, 0], slot[keep]] = pairs[keep, 1]
    for _ in range(4):
        votes = np.zeros((len(T), 6))
        votes[np.arange(len(T)), cls] += 1.5
        for k in range(3):
            has = nb[:, k] >= 0
            votes[np.flatnonzero(has), cls[nb[has, k]]] += 1
        cls = np.argmax(votes, 1)
    ok = cls[a] == cls[b]
    g = coo_matrix((np.ones(ok.sum()), (a[ok], b[ok])), shape=(len(T), len(T)))
    nchart, lab = connected_components(g, directed=False)
    # flatten each chart onto the plane facing its average normal
    order = np.argsort(lab, kind="stable")
    starts = np.searchsorted(lab[order], np.arange(nchart + 1))
    area_w = np.linalg.norm(np.cross(V[T[:, 1]] - V[T[:, 0]], V[T[:, 2]] - V[T[:, 0]]), axis=1)
    cn = np.zeros((nchart, 3))
    np.add.at(cn, lab, tn * area_w[:, None])
    ln = np.linalg.norm(cn, axis=1, keepdims=True)
    cn = np.where(ln > 1e-9, cn / np.maximum(ln, 1e-12), np.array([[0.0, 0.0, 1.0]]))
    helper = np.where(np.abs(cn[:, [0]]) < 0.9, np.array([[1.0, 0, 0]]), np.array([[0, 1.0, 0]]))
    bu = np.cross(cn, helper)
    bu /= np.linalg.norm(bu, axis=1, keepdims=True)
    bv = np.cross(cn, bu)
    P = V[T]                                            # (ntri, 3, 3)
    uv = np.stack([np.einsum("tkc,tc->tk", P, bu[lab]), np.einsum("tkc,tc->tk", P, bv[lab])], -1)
    # cut big or curved charts into pieces at most ~256 texels across (much less wasted space)
    cell = 256 * texel
    cen = uv.mean(1) / cell
    gx = np.floor(cen[:, 0]).astype(np.int64)
    gy = np.floor(cen[:, 1]).astype(np.int64)
    key = (lab.astype(np.int64) << 32) + ((gx - gx.min()) << 16) + (gy - gy.min())
    _, lab = np.unique(key, return_inverse=True)
    nchart = int(lab.max()) + 1
    cmin = np.full((nchart, 2), np.inf)
    cmax = np.full((nchart, 2), -np.inf)
    np.minimum.at(cmin, lab, uv.min(1))
    np.maximum.at(cmax, lab, uv.max(1))
    ext = cmax - cmin                                   # metres

    def pack(texel):
        wh = np.ceil(ext / texel).astype(np.int64) + 2 * gutter
        total = (wh[:, 0] * wh[:, 1]).sum()
        W = pow2(math.sqrt(total * 1.15))
        while True:
            if wh[:, 0].max() > W:
                W *= 2
                continue
            idx = np.argsort(-wh[:, 1], kind="stable")
            pos = np.zeros((nchart, 2), np.int64)
            x = y = shelf = 0
            for i in idx:
                w, h = wh[i]
                if x + w > W:
                    y += shelf
                    x = shelf = 0
                pos[i] = (x, y)
                x += w
                shelf = max(shelf, h)
            H = y + shelf
            if H <= W:
                return W, pos, H
            W *= 2

    t = texel
    while True:
        size, pos, used = pack(t)
        if size <= MAX_TEX:
            break
        t *= 1.25
    uvt = (uv - cmin[lab][:, None, :]) / t + gutter + pos[lab][:, None, :]
    uvs = (uvt / size).astype(np.float32)
    height = min(size, int(math.ceil((used + 4) / 64.0)) * 64)     # crop unused rows later
    return uvs, size, height, {"charts": int(nchart), "texel_mm": round(t * 1000, 1)}


def atlas_and_bake(low, hi_scene, hi_N, hi_C, hi_T, texel):
    uvs, size, height, info = charts_atlas(low, texel)
    tm = o3d.t.geometry.TriangleMesh.from_legacy(low)
    tm.triangle.texture_uvs = o3d.core.Tensor(uvs)
    tm.vertex["ones"] = o3d.core.Tensor(np.ones((len(low.vertices), 1), np.float32))
    tm.vertex["positions"] = tm.vertex.positions.to(o3d.core.float32)
    tex = tm.bake_vertex_attr_textures(size, {"positions", "ones"}, margin=3.0, fill=0.0, update_material=False)
    P = tex["positions"].numpy().reshape(-1, 3)
    M = tex["ones"].numpy().reshape(-1) > 0.5
    ans = hi_scene.compute_closest_points(o3d.core.Tensor(P[M].astype(np.float32)))
    pid = ans["primitive_ids"].numpy().astype(np.int64)
    buv = ans["primitive_uvs"].numpy()
    w = np.column_stack([1 - buv[:, 0] - buv[:, 1], buv[:, 0], buv[:, 1]])
    tri = hi_T[pid]
    nrm = np.einsum("ij,ijk->ik", w, hi_N[tri])
    nrm /= np.linalg.norm(nrm, axis=1, keepdims=True) + 1e-12
    col = np.einsum("ij,ijk->ik", w, hi_C[tri])
    col_img = np.zeros((size * size, 3), np.uint8)
    nrm_img = np.full((size * size, 3), 128, np.uint8)
    col_img[M] = np.clip(np.round(linear_to_srgb(col) * 255), 0, 255)
    nrm_img[M] = np.clip(np.round((nrm * 0.5 + 0.5) * 255), 0, 255)
    # Open3D's bake puts v = 0 on the LAST row; the atlas only uses rows up to `height`
    # from there, so keep those rows and give Godot-style coordinates (v = 0 on the top row).
    col_img = col_img.reshape(size, size, 3)[size - height:]
    nrm_img = nrm_img.reshape(size, size, 3)[size - height:]
    uvs = uvs.copy()
    uvs[..., 1] = 1.0 - uvs[..., 1] * size / height
    info["fill_pct"] = round(float(M.reshape(size, size)[size - height:].mean()) * 100, 1)
    info["tex_h"] = height
    return uvs, col_img, nrm_img, size, info


def unweld(low, uvs):
    """One vertex per distinct (position, uv) pair."""
    T = np.asarray(low.triangles).reshape(-1)
    V = np.asarray(low.vertices)
    uv = uvs.reshape(-1, 2)
    q = np.round(uv * 65535).astype(np.int64)
    key = (T.astype(np.int64) << 34) | (q[:, 0] << 17) | q[:, 1]
    uniq, inv = np.unique(key, return_inverse=True)
    first = np.zeros(len(uniq), np.int64)
    first[inv[::-1]] = np.arange(len(inv))[::-1]
    return V[T[first]], uv[first], inv.reshape(-1, 3)


def encode(V, UV, T, col_img, nrm_img, quality):
    lo = V.min(0)
    size = np.maximum(V.max(0) - lo, 1e-6)
    qpos = np.round((V - lo) / size * 65535).astype("<u2")
    quv = np.round(np.clip(UV, 0, 1) * 65535).astype("<u2")
    idx = T.astype("<u2" if len(V) <= 65536 else "<u4")   # Godot: 16-bit indices up to 65536 vertices
    parts = {}
    parts["pos"] = zlib.compress(qpos.tobytes(), 9)
    parts["uv"] = zlib.compress(quv.tobytes(), 9)
    parts["idx"] = zlib.compress(idx.tobytes(), 9)
    for name, img, q in (("col", col_img, quality), ("nrm", nrm_img, min(100, quality + 8))):
        b = io.BytesIO()
        Image.fromarray(img).save(b, "WEBP", quality=q, method=6)
        parts[name] = b.getvalue()
    meta = {"lo": [round(float(x), 6) for x in lo], "size": [round(float(x), 6) for x in size],
            "verts": int(len(V)), "tris": int(len(T)),
            "raw": {"pos": qpos.nbytes, "uv": quv.nbytes, "idx": idx.nbytes}}
    return parts, meta


# ------------------------------------------------------------------ main

def main():
    ap = argparse.ArgumentParser(description="Build the streamed tile format (tiles-v1) for a processed cave.")
    ap.add_argument("id")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--only", type=int, help="build just this tile number (test)")
    ap.add_argument("--quality", type=int, default=82, help="WebP quality for the colour texture")
    ap.add_argument("--errors", help="comma list of error limits in mm per level, e.g. 10,35,120")
    a = ap.parse_args()
    levels = [dict(l) for l in LEVELS]
    if a.errors:
        for l, e in zip(levels, a.errors.split(",")):
            l["error"] = float(e) / 1000
    cave_dir = a.caves_root / a.id
    meta = json.loads((cave_dir / "cave.json").read_text(encoding="utf-8"))
    t0 = time.time()
    chunks = read_chunks(cave_dir / meta.get("model", "game/cave.glb"))
    names = sorted(chunks)
    if a.only is not None:
        names = [names[a.only]]
    log(f"{a.id}: {len(chunks)} chunks read ({time.time() - t0:.0f} s)")
    out_dir = cave_dir / "game"
    bin_path = out_dir / ("tiles.bin" if a.only is None else "tiles_test.bin")
    index = {"format": "tiles-v1", "levels": [{"error_m": l["error"], "texel_m": l["texel"]} for l in levels],
             "tiles": []}
    offset = 0
    totals = {"bytes": 0, "tris": [0] * len(levels)}
    with open(bin_path, "wb") as fb:
        for name in names:
            t = time.time()
            V, N, C, T = chunks[name]
            hi = legacy(V, T)
            hi_t = o3d.t.geometry.TriangleMesh.from_legacy(hi)
            hi_scene = o3d.t.geometry.RaycastingScene()
            hi_scene.add_triangles(hi_t)
            rng = np.random.default_rng(1)
            sample = V[rng.choice(len(V), min(len(V), 60000), replace=False)]
            tile = {"name": name, "lo": V.min(0).round(4).tolist(), "hi": V.max(0).round(4).tolist(),
                    "full_tris": int(len(T)), "lods": []}
            cur = hi
            for li, lv in enumerate(levels):
                cur, err = simplify_to_error(cur, sample, lv["error"])
                low = make_manifold(o3d.geometry.TriangleMesh(cur))
                uvs, col, nrm, size, info = atlas_and_bake(low, hi_scene, N, C, T, lv["texel"])
                Vq, UV, Tq = unweld(low, uvs)
                parts, m = encode(Vq, UV, Tq, col, nrm, a.quality)
                m.update({"error_mm": round(err * 1000, 1), "tex": size, **info, "parts": {}})
                for k, b in parts.items():
                    fb.write(b)
                    m["parts"][k] = [offset, len(b)]
                    offset += len(b)
                tile["lods"].append(m)
                totals["tris"][li] += m["tris"]
                if a.only is not None:
                    Image.fromarray(col).save(out_dir / f"test_{name}_l{li}_col.png")
                    Image.fromarray(nrm).save(out_dir / f"test_{name}_l{li}_nrm.png")
            index["tiles"].append(tile)
            sizes = [sum(p[1] for p in l["parts"].values()) for l in tile["lods"]]
            if a.only is not None:
                for i, l in enumerate(tile["lods"]):
                    log(f"    L{i} parts: " + ", ".join(f"{k} {v[1] / 1e6:.2f} MB" for k, v in l["parts"].items())
                        + f"; charts {l['charts']}, fill {l['fill_pct']}%, texel {l['texel_mm']} mm")
            log(f"  {name}: {len(T):,} full tris -> " + ", ".join(
                f"L{i} {l['tris']:,} tris {l['error_mm']} mm tex {l['tex']} ({s / 1e6:.1f} MB)"
                for i, (l, s) in enumerate(zip(tile["lods"], sizes))) + f"  [{time.time() - t:.0f} s]")
    index["bytes"] = offset
    (out_dir / ("tiles.json" if a.only is None else "tiles_test.json")).write_text(json.dumps(index, indent=1))
    log(f"done: {offset / 1e6:.1f} MB in {len(index['tiles'])} tiles, triangles per level {totals['tris']} "
        f"({time.time() - t0:.0f} s)")


if __name__ == "__main__":
    main()
