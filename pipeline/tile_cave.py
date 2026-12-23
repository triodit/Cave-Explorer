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

    python tile_cave.py build peristerionas [--workers 8]    # everything, on this machine
    python tile_cave.py plan peristerionas                    # one input file per tile + jobs.json
    python tile_cave.py work <jobs>/peristerionas/c003.npz    # one tile (any machine)
    python tile_cave.py merge peristerionas                   # join finished tiles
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

DEFAULT_CAVES_ROOT = Path(__file__).resolve().parents[2] / "caves"   # the caves folder next to the repo folder
# per level: largest allowed distance (99th percentile) from the full-detail surface, and texel size
LEVELS = [
    {"error": 0.020, "texel": 0.010},     # near: 2 cm shape error, 1 cm texels (+ normal map detail)
    {"error": 0.060, "texel": 0.030},
    {"error": 0.180, "texel": 0.090},
]
MAX_TEX = 4096


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def progress(stage, done, total):
    """Called as the work goes on. convert_cave.py (Cave Level Creator) puts its own function here."""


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


def simplify_to_error(mesh, sample, err, min_tris=200, steps=2):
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
        for _ in range(steps):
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
    # same brightening as the game's shader for the older models (cave_rock.gdshader: power
    # 1/2.2), not the exact sRGB curve, which differs in dark rock (Joint Mitnor looked 10% darker)
    col_img[M] = np.clip(np.round(np.power(np.clip(col, 0, 1), 1 / 2.2) * 255), 0, 255)
    nrm_img[M] = np.clip(np.round((nrm * 0.5 + 0.5) * 255), 0, 255)
    # Open3D's bake puts v = 0 on the LAST row; the atlas only uses rows up to `height`
    # from there, so keep those rows and give Godot-style coordinates (v = 0 on the top row).
    col_img = col_img.reshape(size, size, 3)[size - height:]
    nrm_img = nrm_img.reshape(size, size, 3)[size - height:]
    # spread each chart's colour into the empty space around it: the game's mipmaps blend
    # neighbouring texels, and empty (black) texels there showed as dark lines along seams
    m = M.reshape(size, size)[size - height:]
    if m.any() and not m.all():
        from scipy.ndimage import distance_transform_edt
        iy, ix = distance_transform_edt(~m, return_distances=False, return_indices=True)
        col_img = col_img[iy, ix]
        nrm_img = nrm_img[iy, ix]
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


# ------------------------------------------------------------------ jobs
# The build is split into independent jobs, one per tile, so it can run on many cores
# here or be spread over several machines later:
#   plan   reads the cave model once, cuts it into tiles and writes one input file per
#          tile (jobs/<id>/tNNN.npz: full-detail mesh + settings) and a job list (jobs.json)
#   work   builds one tile from its input file alone -> tNNN.part (bytes) + tNNN.json (index)
#   merge  joins the finished parts into game/tiles.bin + game/tiles.json
#   build  all three here, with --workers parallel processes; finished tiles are kept,
#          so a stopped build picks up where it left off.

DEFAULT_JOBS_ROOT = Path(__file__).resolve().parents[2] / "work" / "tile_jobs"


def edge_spacing(V, T):
    """Median edge length of the scan mesh: how fine its detail really is."""
    e = np.linalg.norm(V[T[:, 0]] - V[T[:, 1]], axis=1)
    return float(np.median(e))


def tile_levels(spacing, base=LEVELS, fine=False):
    """Per-tile error and texel targets. Fine scans (small caves) get finer limits, so a small
    cave is not blurrier than its scan; coarse scans keep the defaults (their noise is ~1 cm)."""
    levels = [dict(l) for l in base]
    if fine:
        # shape: about one scan edge; colour: half a scan edge (WebP stores colour at half
        # resolution, so this keeps the scan's own colour detail)
        e0 = float(np.clip(spacing, 0.004, base[0]["error"]))
        t0 = float(np.clip(spacing / 2, 0.002, base[0]["texel"]))
        for k, l in enumerate(levels):
            l["error"] = e0 * 3 ** k
            l["texel"] = t0 * 3 ** k
    return levels


def split_for_texture(V, T, texel, budget=MAX_TEX * MAX_TEX * 0.5):
    """Cut a chunk into pieces whose full-detail texture fits one MAX_TEX atlas (about half
    filled), halving along the longest side. Pieces share their border vertices, and borders
    are protected while simplifying, so they still meet without cracks."""
    tri = V[T]
    area = 0.5 * np.linalg.norm(np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0]), axis=1)
    out = []

    def rec(idx, depth):
        need = area[idx].sum() / (texel * texel)
        if need <= budget or depth >= 6 or len(idx) < 2000:
            out.append(idx)
            return
        c = tri[idx].mean(1)
        ax = int(np.argmax(c.max(0) - c.min(0)))
        cut = np.median(c[:, ax])
        rec(idx[c[:, ax] <= cut], depth + 1)
        rec(idx[c[:, ax] > cut], depth + 1)

    rec(np.arange(len(T)), 0)
    return out


def plan(cave_id, caves_root, jobs_root, fine, split, quality):
    cave_dir = caves_root / cave_id
    meta = json.loads((cave_dir / "cave.json").read_text(encoding="utf-8"))
    t0 = time.time()
    chunks = read_chunks(cave_dir / meta.get("model", "game/cave.glb"))
    jdir = jobs_root / cave_id
    jdir.mkdir(parents=True, exist_ok=True)
    jobs = []
    for name in sorted(chunks):
        V, N, C, T = chunks[name]
        levels = tile_levels(edge_spacing(V, T), fine=fine)
        pieces = split_for_texture(V, T, levels[0]["texel"]) if split else [np.arange(len(T))]
        for pi, tri_idx in enumerate(pieces):
            Tp = T[tri_idx]
            used, Tn = np.unique(Tp.reshape(-1), return_inverse=True)
            tname = name if len(pieces) == 1 else f"{name}_{pi}"
            job = {"name": tname, "input": f"{tname}.npz", "levels": levels, "quality": quality,
                   "tris": int(len(Tp))}
            np.savez(jdir / job["input"], V=V[used], N=N[used], C=C[used], T=Tn.reshape(-1, 3).astype(np.int32),
                     job=json.dumps(job))
            jobs.append(job)
    (jdir / "jobs.json").write_text(json.dumps({"cave": cave_id, "format": "tiles-v1", "jobs": jobs}, indent=1))
    log(f"{cave_id}: {len(chunks)} chunks -> {len(jobs)} tile jobs in {jdir} ({time.time() - t0:.0f} s)")
    return jdir


def work(job_file: Path, test_images=False):
    """Build one tile from its input file. Writes <name>.part and <name>.json beside it."""
    t = time.time()
    z = np.load(job_file)
    job = json.loads(str(z["job"]))
    V, N, C, T = z["V"], z["N"], z["C"], z["T"].astype(np.int64)
    hi = legacy(V, T)
    hi_scene = o3d.t.geometry.RaycastingScene()
    hi_scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(hi))
    rng = np.random.default_rng(1)
    sample = V[rng.choice(len(V), min(len(V), 60000), replace=False)]
    tile = {"name": job["name"], "lo": V.min(0).round(4).tolist(), "hi": V.max(0).round(4).tolist(),
            "full_tris": int(len(T)), "lods": []}
    blobs, offset = [], 0
    cur = hi
    for li, lv in enumerate(job["levels"]):
        cur, err = simplify_to_error(cur, sample, lv["error"], steps=job.get("search_steps", 4))
        low = make_manifold(o3d.geometry.TriangleMesh(cur))
        uvs, col, nrm, size, info = atlas_and_bake(low, hi_scene, N, C, T, lv["texel"])
        Vq, UV, Tq = unweld(low, uvs)
        parts, m = encode(Vq, UV, Tq, col, nrm, job["quality"])
        m.update({"error_mm": round(err * 1000, 1), "tex": size, **info, "parts": {}})
        for k, b in parts.items():
            blobs.append(b)
            m["parts"][k] = [offset, len(b)]      # offsets inside this tile's .part
            offset += len(b)
        tile["lods"].append(m)
        if test_images:
            Image.fromarray(col).save(job_file.with_name(f"{job['name']}_l{li}_col.png"))
            Image.fromarray(nrm).save(job_file.with_name(f"{job['name']}_l{li}_nrm.png"))
    part = job_file.with_suffix(".part")
    tmp = part.with_suffix(".part.tmp")
    tmp.write_bytes(b"".join(blobs))
    tmp.replace(part)
    tile["seconds"] = round(time.time() - t, 1)
    job_file.with_suffix(".json").write_text(json.dumps(tile))    # written last: marks the job done
    sizes = [sum(p[1] for p in l["parts"].values()) for l in tile["lods"]]
    log(f"  {job['name']}: {len(T):,} full tris -> " + ", ".join(
        f"L{i} {l['tris']:,} tris {l['error_mm']} mm tex {l['tex']}x{l['tex_h']} @{l['texel_mm']} mm ({s / 1e6:.1f} MB)"
        for i, (l, s) in enumerate(zip(tile["lods"], sizes))) + f"  [{tile['seconds']:.0f} s]")
    return tile


def merge(cave_id, caves_root, jobs_root, out_name="tiles"):
    jdir = jobs_root / cave_id
    jl = json.loads((jdir / "jobs.json").read_text())
    out_dir = caves_root / cave_id / "game"
    index = {"format": "tiles-v1", "tiles": [],
             "levels": [{"error_m": l["error"], "texel_m": l["texel"]} for l in jl["jobs"][0]["levels"]]}
    offset = 0
    tris = [0] * len(index["levels"])
    tmp = out_dir / f"{out_name}.bin.tmp"
    with open(tmp, "wb") as fb:
        for job in jl["jobs"]:
            stem = jdir / Path(job["input"]).stem
            tile = json.loads(stem.with_suffix(".json").read_text())
            fb.write(stem.with_suffix(".part").read_bytes())
            for li, l in enumerate(tile["lods"]):
                for k in l["parts"]:
                    l["parts"][k][0] += offset
                tris[li] += l["tris"]
            offset += sum(p[1] for l in tile["lods"] for p in l["parts"].values())
            tile.pop("seconds", None)
            index["tiles"].append(tile)
    index["bytes"] = offset
    tmp.replace(out_dir / f"{out_name}.bin")
    (out_dir / f"{out_name}.json").write_text(json.dumps(index, indent=1))
    log(f"{cave_id}: merged {len(index['tiles'])} tiles, {offset / 1e6:.1f} MB, triangles per level {tris}")


def _work_entry(path):
    # each worker process keeps Open3D's own threading modest, so many tiles run side by side
    try:
        work(Path(path))
        return path, ""
    except Exception as e:      # report and carry on with the other tiles
        return path, f"{type(e).__name__}: {e}"


def build(cave_id, caves_root, jobs_root, workers, fine, split, quality, replan=False):
    t0 = time.time()
    jdir = jobs_root / cave_id
    if replan or not (jdir / "jobs.json").exists():
        if jdir.exists():
            for f in jdir.iterdir():
                if f.suffix in (".npz", ".part", ".json", ".png", ".tmp"):
                    f.unlink()
        plan(cave_id, caves_root, jobs_root, fine, split, quality)
    jl = json.loads((jdir / "jobs.json").read_text())
    todo = [str(jdir / j["input"]) for j in jl["jobs"]
            if not (jdir / Path(j["input"]).stem).with_suffix(".json").exists()]
    # biggest tiles first, so the last few workers are not left waiting on one huge tile
    size_of = {str(jdir / j["input"]): j["tris"] for j in jl["jobs"]}
    todo.sort(key=lambda p: -size_of[p])
    log(f"{cave_id}: {len(jl['jobs']) - len(todo)} of {len(jl['jobs'])} tiles already built, "
        f"{len(todo)} to go on {workers} workers")
    failed = []
    finished = len(jl["jobs"]) - len(todo)
    progress("tiles", finished, len(jl["jobs"]))
    if todo:
        import multiprocessing as mp
        with mp.get_context("spawn").Pool(workers, maxtasksperchild=4) as pool:
            for path, err in pool.imap_unordered(_work_entry, todo):
                finished += 1
                progress("tiles", finished, len(jl["jobs"]))
                if err:
                    failed.append(path)
                    log(f"  FAILED {Path(path).name}: {err}")
    if failed:
        raise SystemExit(f"{len(failed)} tiles failed; fix and run again (finished tiles are kept)")
    merge(cave_id, caves_root, jobs_root)
    log(f"{cave_id}: built in {time.time() - t0:.0f} s")


# ------------------------------------------------------------------ main

def main():
    ap = argparse.ArgumentParser(description="Build the streamed tile format (tiles-v1) for a processed cave.")
    sub = ap.add_subparsers(dest="cmd")
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    common.add_argument("--jobs-root", type=Path, default=DEFAULT_JOBS_ROOT)
    settings = argparse.ArgumentParser(add_help=False)
    settings.add_argument("--quality", type=int, default=82, help="WebP quality for the colour texture")
    settings.add_argument("--coarse", action="store_true",
                          help="fixed 2/6/18 cm levels for every tile (the first version), "
                               "instead of following the scan's own detail")
    settings.add_argument("--no-split", action="store_true",
                          help="never split a tile; coarsen its texture instead when it gets too big")
    b = sub.add_parser("build", parents=[common, settings], help="plan + work + merge on this machine")
    b.add_argument("ids", nargs="+")
    b.add_argument("--workers", type=int, default=max(1, (os.cpu_count() or 4) // 4))
    b.add_argument("--replan", action="store_true", help="start over (new settings)")
    p = sub.add_parser("plan", parents=[common, settings], help="write one input file per tile + jobs.json")
    p.add_argument("ids", nargs="+")
    w = sub.add_parser("work", help="build one tile from its input file (any machine)")
    w.add_argument("job_files", nargs="+", type=Path)
    w.add_argument("--images", action="store_true", help="also save the textures as PNG")
    m = sub.add_parser("merge", parents=[common], help="join finished tiles into game/tiles.bin + tiles.json")
    m.add_argument("ids", nargs="+")
    a = ap.parse_args()
    if a.cmd == "build":
        for cid in a.ids:
            build(cid, a.caves_root, a.jobs_root, a.workers, not a.coarse, not a.no_split, a.quality, a.replan)
    elif a.cmd == "plan":
        for cid in a.ids:
            plan(cid, a.caves_root, a.jobs_root, not a.coarse, not a.no_split, a.quality)
    elif a.cmd == "work":
        for f in a.job_files:
            work(f, a.images)
    elif a.cmd == "merge":
        for cid in a.ids:
            merge(cid, a.caves_root, a.jobs_root)
    else:
        ap.print_help()


if __name__ == "__main__":
    main()
