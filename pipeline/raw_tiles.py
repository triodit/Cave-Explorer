"""Fidelity tiles straight from the raw scan (for very big caves).

The older route (process_cave.py, then tile_cave.py) thins the scan to a few million
points and builds one surface from them before tiling. That loses detail, cuts holes
wherever the thinned cloud is sparse, and needs the whole cave in memory. This route
works block by block from the ORIGINAL points, so cave size does not matter and every
block is an independent job (several machines can share them):

  1. split   PDAL cuts the raw scan into 10 m columns with 0.5 m overlap (streaming,
             any size). Done once:  pdal tile --length=10 --buffer=0.5 ...
  2. mesh    one job per column: cut into 10 m cubes (+ overlap), clean, estimate
             normals, Poisson surface at the scan's own resolution, keep surface that
             is near real points (so small gaps get filled, big empty areas do not),
             clip to the cube plus a small skirt (neighbours overlap a little instead
             of leaving cracks), colour from the nearest scan points, write tile jobs
             for tile_cave.py (detail levels, textures) and a coverage report.
  3. tiles   tile_cave.py work / merge on those jobs.

    python raw_tiles.py prepare peristerionas        # split + frame (centre, colours)
    python raw_tiles.py build peristerionas --workers 6
    python raw_tiles.py report peristerionas         # holes / coverage summary

Output goes to a separate cave folder, <id>-fidelity, so the current version stays.
"""
from __future__ import annotations

import os
import sys

_env = os.path.dirname(sys.executable)
os.environ["PATH"] = os.pathsep.join([os.path.join(_env, "Library", "bin"), _env, os.environ.get("PATH", "")])

import argparse            # noqa: E402
import json                # noqa: E402
import math                # noqa: E402
import shutil              # noqa: E402
import subprocess          # noqa: E402
import time                # noqa: E402
from pathlib import Path   # noqa: E402

import numpy as np         # noqa: E402
import open3d as o3d       # noqa: E402
from scipy.spatial import cKDTree  # noqa: E402

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import tile_cave as tc     # noqa: E402

DEFAULT_CAVES_ROOT = Path(__file__).resolve().parents[2] / "caves"   # the caves folder next to the repo folder
WORK_ROOT = Path(os.environ.get("RAW_TILES_WORK") or Path(__file__).resolve().parents[2] / "work" / "raw_tiles")
PDAL = Path(sys.executable).parent / "Library" / "bin" / "pdal.exe"
BLOCK = 10.0          # metres, core size of a block (all three axes)
BUFFER = 0.5          # overlap read around each block
SKIRT = float(os.environ.get("RAW_TILES_SKIRT", "0.05"))   # surface kept past the block edge, so neighbours overlap (no cracks)
PROPAGATE_K = int(os.environ.get("RAW_TILES_PROPAGATE_K", "16"))  # smooth normal orientation before meshing (0 = off)
PROPAGATE_VOXEL = float(os.environ.get("RAW_TILES_PROPAGATE_VOXEL", "0.03"))   # thin to this spacing for the propagation
MIN_VOXEL = float(os.environ.get("RAW_TILES_MIN_VOXEL", "0"))     # coarsest allowed mesh grid floor, metres (0 = point spacing)
PIECE_SKIRT = float(os.environ.get("RAW_TILES_PIECE_SKIRT", "0.05"))   # overlap between pieces of one cube
FILL = float(os.environ.get("RAW_TILES_FILL", "0.10"))          # keep surface up to this far from real points: bridges gaps up to ~20 cm
INVENTED = 0.03       # surface farther than this from any point counts as "filled" in the report


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def read_las(path: Path):
    import pdal
    p = pdal.Reader(str(path)).pipeline()
    p.execute()
    return p.arrays[0]


def to_game(xyz, up):
    if up == "y":
        return xyz
    return np.column_stack([xyz[:, 0], xyz[:, 2], -xyz[:, 1]])


def srgb_to_linear(c):
    c = np.clip(c, 0, 1)
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def colours(arr, frame):
    names = arr.dtype.names
    if frame["colour"] == "rgb" and all(n in names for n in ("Red", "Green", "Blue")):
        rgb = np.column_stack([arr["Red"], arr["Green"], arr["Blue"]]).astype(np.float64)
        return srgb_to_linear(rgb / (65535.0 if frame.get("rgb16", True) else 255.0))
    if frame["colour"] == "intensity" and "Intensity" in names:
        i = arr["Intensity"].astype(np.float64)
        g = np.clip((i - frame["intensity_lo"]) / max(frame["intensity_hi"] - frame["intensity_lo"], 1e-9), 0, 1)
        g = 0.30 + 0.55 * g      # same grey mapping as process_cave.py
        # process_cave stores colours linear (glTF); tile_cave bakes from that, so do the same
        return srgb_to_linear(np.column_stack([g, g * 0.97, g * 0.92]))
    return np.full((len(arr), 3), 0.62)


# ------------------------------------------------------------------ prepare

def prepare(cid, caves_root):
    src_dir = caves_root / cid
    meta = json.loads((src_dir / "cave.json").read_text(encoding="utf-8"))
    raw = next(f for f in (src_dir / "raw").iterdir() if f.suffix.lower() in (".laz", ".las"))
    work = WORK_ROOT / cid
    blocks = work / "blocks"
    blocks.mkdir(parents=True, exist_ok=True)
    frame_path = work / "frame.json"
    if not frame_path.exists():
        raise SystemExit(f"{frame_path} missing: run the centre finder first (offset between raw scan and game)")
    frame = json.loads(frame_path.read_text())
    import pdal
    info = next(iter(pdal.Reader(str(raw)).pipeline().quickinfo.values()))
    b = info["bounds"]
    frame.update({"up": meta.get("pipeline", {}).get("up_axis", "z"),
                  "colour": meta.get("pipeline", {}).get("colour", "intensity"),
                  "origin_x": math.floor(b["minx"] / BLOCK) * BLOCK,
                  "origin_y": math.floor(b["miny"] / BLOCK) * BLOCK})
    frame_path.write_text(json.dumps(frame, indent=1))
    if not any(blocks.iterdir()):
        t = time.time()
        subprocess.run([str(PDAL), "tile", f"--length={BLOCK}", f"--buffer={BUFFER}",
                        f"--origin_x={frame['origin_x']}", f"--origin_y={frame['origin_y']}",
                        str(raw), str(blocks / "b_#.laz")], check=True)
        log(f"{cid}: split into {len(list(blocks.iterdir()))} columns ({time.time() - t:.0f} s)")
    # the fidelity cave folder (shows in the game's cave list next to the original)
    out = caves_root / f"{cid}-fidelity"
    (out / "game").mkdir(parents=True, exist_ok=True)
    m2 = {k: v for k, v in meta.items() if k not in ("model", "lod_ranges")}
    m2.update(id=f"{cid}-fidelity", name=meta.get("name", cid) + " (fidelity test)", format="tiles-v1")
    (out / "cave.json").write_text(json.dumps(m2, indent=1, ensure_ascii=False), encoding="utf-8")
    if (src_dir / "thumb.png").exists():
        shutil.copyfile(src_dir / "thumb.png", out / "thumb.png")


# ------------------------------------------------------------------ mesh one column

def noise_floor(P, k=24, n=20000):
    """RMS distance of points from their local plane: the scanner's noise, in metres."""
    rng = np.random.default_rng(0)
    idx = rng.choice(len(P), min(n, len(P)), replace=False)
    _, nb = cKDTree(P).query(P[idx], k=k, workers=-1)
    Q = P[nb] - P[nb].mean(1, keepdims=True)
    ev = np.linalg.eigvalsh(np.einsum("nki,nkj->nij", Q, Q) / k)
    return float(np.median(np.sqrt(np.clip(ev[:, 0], 0, None))))


def orient_inward(pcd, q_voxel=0.12, k=48):
    """Point normals into the open cave (same idea as process_cave.orient_normals_inward:
    nearby walls wrap around the passage, so their average position lies out in it),
    with memory bounded for dense raw scans: votes are worked out on a light query cloud,
    in slices, then copied to every point."""
    pts = np.asarray(pcd.points)
    nrm = np.asarray(pcd.normals)
    diag = float(np.linalg.norm(pts.max(0) - pts.min(0)))
    q = np.asarray(pcd.voxel_down_sample(q_voxel).points)
    vote = np.zeros_like(q)
    radii = [r for r in (0.5, 1.0, 2.0, 4.0, 8.0) if r < diag / 3] or [diag / 6]
    for r in radii:
        c = np.asarray(pcd.voxel_down_sample(max(r / 6, q_voxel / 2)).points)
        tree = cKDTree(c)
        for s0 in range(0, len(q), 50000):
            qq = q[s0:s0 + 50000]
            dist, idx = tree.query(qq, k=min(k, len(c)), distance_upper_bound=r, workers=-1)
            ok = np.isfinite(dist)
            idx = np.where(ok, idx, 0)
            cnt = ok.sum(1, keepdims=True).clip(min=1)
            centroid = (c[idx] * ok[..., None]).sum(1) / cnt
            d = centroid - qq
            vote[s0:s0 + 50000] += d / np.linalg.norm(d, axis=1, keepdims=True).clip(min=1e-9)
    _, nearest = cKDTree(q).query(pts, k=1, workers=-1)
    flip = np.einsum("ij,ij->i", nrm, vote[nearest]) < 0
    nrm[flip] *= -1
    pcd.normals = o3d.utility.Vector3dVector(nrm)


def orient_smooth(pcd, P):
    # The cave-facing vote above gets the side right on average, but ~10% of points end up
    # facing the opposite way to their neighbours; Poisson then wraps the wall in a thin
    # closed sheet with see-through tunnels (the pinholes). Propagating the orientation
    # smoothly from point to point removes them; then each connected piece takes the side
    # most of its points voted for.
    # Done on a thinned copy (PROPAGATE_VOXEL) for speed, then copied to every point.
    vote = np.asarray(pcd.normals).copy()
    sub = pcd.voxel_down_sample(PROPAGATE_VOXEL) if PROPAGATE_VOXEL > 0 else pcd
    Ps = np.asarray(sub.points)
    _, near = cKDTree(Ps).query(P, k=1, workers=-1)
    # thinned normals re-estimated, seeded with the cave vote, then propagated smoothly
    sub.estimate_normals(o3d.geometry.KDTreeSearchParamKNN(30))
    sv = np.zeros((len(Ps), 3)); np.add.at(sv, near, vote)
    sn = np.asarray(sub.normals).copy(); sn[np.einsum("ij,ij->i", sn, sv) < 0] *= -1
    sub.normals = o3d.utility.Vector3dVector(sn)
    sub.orient_normals_consistent_tangent_plane(PROPAGATE_K)
    sn = np.asarray(sub.normals).copy()
    from scipy.sparse import coo_matrix
    from scipy.sparse.csgraph import connected_components
    dk, nb = cKDTree(Ps).query(Ps, k=PROPAGATE_K, workers=-1)
    ok = dk < 0.10
    rows = np.repeat(np.arange(len(Ps)), PROPAGATE_K)[ok.ravel()]
    ncomp, comp = connected_components(coo_matrix((np.ones(len(rows)), (rows, nb.ravel()[ok.ravel()])), shape=(len(Ps), len(Ps))), directed=False)
    agree = np.bincount(comp, weights=np.einsum("ij,ij->i", sn, sv), minlength=ncomp)
    sn[agree[comp] < 0] *= -1
    nrm = vote.copy()
    nrm[np.einsum("ij,ij->i", nrm, sn[near]) < 0] *= -1
    pcd.normals = o3d.utility.Vector3dVector(nrm)


def mesh_cube(P, Cc, core_lo, core_hi, report):
    """Surface for the points P (core cube + overlap). Returns V, N, C, T clipped to the core + skirt."""
    pcd = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(P))
    pcd.colors = o3d.utility.Vector3dVector(Cc)
    pcd = pcd.remove_duplicated_points()
    pcd, keep = pcd.remove_statistical_outlier(nb_neighbors=12, std_ratio=2.5)
    P = np.asarray(pcd.points)
    if len(P) < 500:
        return None
    Cc = np.asarray(pcd.colors)
    d, _ = cKDTree(P).query(P[:: max(1, len(P) // 50000)], k=2, workers=-1)
    dd = d[:, 1]
    spacing = float(np.median(dd[dd > 1e-4])) if (dd > 1e-4).any() else 0.01   # ignore duplicate points
    pcd.estimate_normals(o3d.geometry.KDTreeSearchParamKNN(30))
    orient_inward(pcd)
    if PROPAGATE_K:
        orient_smooth(pcd, P)
    ext = float((P.max(0) - P.min(0)).max())
    depth = int(np.clip(math.ceil(math.log2(ext / max(spacing, MIN_VOXEL, 0.002))), 7, 12))
    mesh, dens = o3d.geometry.TriangleMesh.create_from_point_cloud_poisson(pcd, depth=depth, n_threads=4)
    tree = cKDTree(P)
    V = np.asarray(mesh.vertices)
    dv, _ = tree.query(V, k=1, workers=-1)
    mesh.remove_vertices_by_mask(dv > FILL)
    # clip to the core cube + skirt (by triangle centre)
    V = np.asarray(mesh.vertices)
    T = np.asarray(mesh.triangles)
    if len(T) == 0:
        return None
    cen = V[T].mean(1)
    inside = np.all((cen >= core_lo - SKIRT) & (cen < core_hi + SKIRT), axis=1)
    mesh.remove_triangles_by_mask(~inside)
    mesh.remove_unreferenced_vertices()
    tcl, cn, _ = mesh.cluster_connected_triangles()
    tcl = np.asarray(tcl)
    cn = np.asarray(cn)
    mesh.remove_triangles_by_mask(cn[tcl] < 40)
    mesh.remove_unreferenced_vertices()
    if len(mesh.triangles) == 0:
        return None
    mesh.compute_vertex_normals()
    V = np.asarray(mesh.vertices)
    T = np.asarray(mesh.triangles).astype(np.int64)
    N = np.asarray(mesh.vertex_normals)
    # colour from the nearest real points (average of 6, distance weighted)
    dk, ik = tree.query(V, k=6, workers=-1)
    w = 1.0 / np.maximum(dk, 1e-4)
    C = (Cc[ik] * w[..., None]).sum(1) / w.sum(1, keepdims=True)
    # report: core points only
    core = np.all((P >= core_lo) & (P < core_hi), axis=1)
    Pc = P[core]
    if len(Pc):
        sc = o3d.t.geometry.RaycastingScene()
        sc.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(mesh))
        samp = Pc[:: max(1, len(Pc) // 200000)]
        dp = sc.compute_distance(o3d.core.Tensor(samp.astype(np.float32))).numpy()
        tri = V[T]
        area = 0.5 * np.linalg.norm(np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0]), axis=1)
        dcen, _ = tree.query(tri.mean(1), k=1, workers=-1)
        incore = np.all((tri.mean(1) >= core_lo) & (tri.mean(1) < core_hi), axis=1)
        report["points"] += int(len(Pc))
        report["sampled"] += int(len(samp))
        report["far_1cm"] += int((dp > 0.01).sum())
        report["far_2cm"] += int((dp > 0.02).sum())
        report["far_5cm"] += int((dp > 0.05).sum())
        report["area_m2"] += float(area[incore].sum())
        report["filled_m2"] += float(area[incore & (dcen > max(INVENTED, 3 * spacing))].sum())
        report["spacing_mm"].append(round(spacing * 1000, 2))
        report["noise_mm"].append(round(noise_floor(Pc) * 1000, 2) if len(Pc) > 1000 else None)
    return V, N, C, T, spacing


def mesh_column(block: Path, cid: str, profile: dict):
    """One job: a raw column file -> tile job files (npz) + a report (json)."""
    t0 = time.time()
    work = WORK_ROOT / cid
    frame = json.loads((work / "frame.json").read_text())
    jobs_dir = work / "jobs"
    jobs_dir.mkdir(exist_ok=True)
    done = jobs_dir / f"{block.stem}.mesh.json"
    if done.exists():
        return json.loads(done.read_text())
    arr = read_las(block)
    xyz = np.column_stack([arr["X"], arr["Y"], arr["Z"]]).astype(np.float64) - np.array(frame["centre"])
    col = colours(arr, frame)
    # column index -> core square in scan x/y (before the centre shift)
    _, ix, iy = block.stem.split("_")
    x0 = frame["origin_x"] + int(ix) * BLOCK - frame["centre"][0]
    y0 = frame["origin_y"] + int(iy) * BLOCK - frame["centre"][1]
    report = {"block": block.stem, "points": 0, "sampled": 0, "far_1cm": 0, "far_2cm": 0, "far_5cm": 0,
              "area_m2": 0.0, "filled_m2": 0.0, "spacing_mm": [], "noise_mm": [], "tiles": []}
    zmin, zmax = xyz[:, 2].min(), xyz[:, 2].max()
    z0 = math.floor(zmin / BLOCK) * BLOCK
    for kz in range(int(math.ceil((zmax - z0) / BLOCK)) + 1):
        lo_s = np.array([x0, y0, z0 + kz * BLOCK])
        hi_s = lo_s + BLOCK
        sel = np.all((xyz >= lo_s - BUFFER) & (xyz < hi_s + BUFFER), axis=1)
        if sel.sum() < 2000:
            continue
        # work in game axes from here on
        P = to_game(xyz[sel], frame["up"])
        corners = to_game(np.array([lo_s, hi_s]), frame["up"])
        core_lo, core_hi = corners.min(0), corners.max(0)
        r = mesh_cube(P, col[sel], core_lo, core_hi, report)
        if r is None:
            continue
        V, N, C, T, spacing = r
        noise = report["noise_mm"][-1] / 1000 if report["noise_mm"] and report["noise_mm"][-1] else 0.005
        e0 = float(np.clip(2.0 * noise, profile["min_error"], profile["max_error"]))
        t0x = float(np.clip(spacing / 2, profile["min_texel"], 0.010))
        levels = [{"error": e0 * 3 ** k, "texel": t0x * 3 ** k} for k in range(3)]
        pieces = tc.split_for_texture(V, T, levels[0]["texel"])
        if len(pieces) > 1 and PIECE_SKIRT > 0:
            # pieces of one cube meet edge to edge and each is simplified and stored on its own;
            # let each piece overlap its neighbours a little so they cannot open up at the seam.
            cen = V[T].mean(1)
            grown = []
            for tri_idx in pieces:
                lo = cen[tri_idx].min(0) - PIECE_SKIRT
                hi = cen[tri_idx].max(0) + PIECE_SKIRT
                grown.append(np.flatnonzero(np.all((cen >= lo) & (cen <= hi), axis=1)))
            pieces = grown
        for pi, tri_idx in enumerate(pieces):
            Tp = T[tri_idx]
            used, Tn = np.unique(Tp.reshape(-1), return_inverse=True)
            name = f"{block.stem}_{kz}" + (f"_{pi}" if len(pieces) > 1 else "")
            job = {"name": name, "input": f"{name}.npz", "levels": levels, "quality": profile["quality"],
                   "tris": int(len(Tp)), "search_steps": 4}
            np.savez(jobs_dir / job["input"], V=V[used], N=N[used], C=C[used],
                     T=Tn.reshape(-1, 3).astype(np.int32), job=json.dumps(job))
            report["tiles"].append(job)
    report["seconds"] = round(time.time() - t0, 1)
    done.write_text(json.dumps(report))
    log(f"  {block.stem}: {report['points']:,} pts -> {len(report['tiles'])} tiles, "
        f"{sum(j['tris'] for j in report['tiles']):,} tris, filled {report['filled_m2']:.1f} of "
        f"{report['area_m2']:.1f} m2  [{report['seconds']:.0f} s]")
    return report


def _mesh_entry(args):
    try:
        return mesh_column(*args), ""
    except Exception as e:
        import traceback
        return None, f"{args[0].name}: {type(e).__name__}: {e}\n{traceback.format_exc()}"


def _tile_entry(path):
    try:
        tc.work(Path(path))
        return path, ""
    except Exception as e:
        return path, f"{type(e).__name__}: {e}"


PROFILES = {
    # shape kept to about twice the scanner's noise (never finer than 3 mm), colour at
    # half the point spacing, high WebP quality: for gaming PCs
    "fidelity": {"min_error": 0.003, "max_error": 0.020, "min_texel": 0.002, "quality": 90},
}


def build(cid, caves_root, workers, profile_name, only=None):
    import multiprocessing as mp
    profile = PROFILES[profile_name]
    work = WORK_ROOT / cid
    blocks = sorted((work / "blocks").glob("b_*.laz"), key=lambda p: -p.stat().st_size)
    if only:
        blocks = [b for b in blocks if b.stem in only]
    t0 = time.time()
    log(f"{cid}: meshing {len(blocks)} raw columns on {workers} workers")
    reports, failed = [], []
    with mp.get_context("spawn").Pool(workers, maxtasksperchild=2) as pool:
        for rep, err in pool.imap_unordered(_mesh_entry, [(b, cid, profile) for b in blocks]):
            if err:
                failed.append(err)
                log("  FAILED " + err.splitlines()[0])
            else:
                reports.append(rep)
    if failed:
        raise SystemExit(f"{len(failed)} columns failed (finished ones are kept): " + failed[0])
    log(f"{cid}: meshing done ({time.time() - t0:.0f} s)")
    jobs = [j for r in sorted(reports, key=lambda r: r["block"]) for j in r["tiles"]]
    jdir = work / "jobs"
    (jdir / "jobs.json").write_text(json.dumps({"cave": f"{cid}-fidelity", "format": "tiles-v1", "jobs": jobs}, indent=1))
    todo = [str(jdir / j["input"]) for j in sorted(jobs, key=lambda j: -j["tris"])
            if not (jdir / Path(j["input"]).stem).with_suffix(".json").exists()]
    log(f"{cid}: {len(jobs)} tile jobs, {len(todo)} to build")
    with mp.get_context("spawn").Pool(workers, maxtasksperchild=4) as pool:
        for path, err in pool.imap_unordered(_tile_entry, todo):
            if err:
                failed.append(path)
                log(f"  FAILED {Path(path).name}: {err}")
    if failed:
        raise SystemExit(f"{len(failed)} tiles failed (finished ones are kept)")
    merge_into(cid, caves_root, jdir, jobs)
    report(cid)
    log(f"{cid}: fidelity build done in {time.time() - t0:.0f} s")


def merge_into(cid, caves_root, jdir, jobs):
    out_dir = caves_root / f"{cid}-fidelity" / "game"
    index = {"format": "tiles-v1", "tiles": [],
             "levels": [{"error_m": l["error"], "texel_m": l["texel"]} for l in jobs[0]["levels"]]}
    offset = 0
    tmp = out_dir / "tiles.bin.tmp"
    with open(tmp, "wb") as fb:
        for job in jobs:
            stem = jdir / Path(job["input"]).stem
            tile = json.loads(stem.with_suffix(".json").read_text())
            fb.write(stem.with_suffix(".part").read_bytes())
            for l in tile["lods"]:
                for k in l["parts"]:
                    l["parts"][k][0] += offset
            offset += sum(p[1] for l in tile["lods"] for p in l["parts"].values())
            tile.pop("seconds", None)
            index["tiles"].append(tile)
    index["bytes"] = offset
    tmp.replace(out_dir / "tiles.bin")
    (out_dir / "tiles.json").write_text(json.dumps(index, indent=1))
    tris = [sum(t["lods"][i]["tris"] for t in index["tiles"]) for i in range(3)]
    log(f"{cid}-fidelity: {len(index['tiles'])} tiles, {offset / 1e6:.1f} MB, triangles per level {tris}")


def report(cid):
    jdir = WORK_ROOT / cid / "jobs"
    reps = [json.loads(f.read_text()) for f in jdir.glob("*.mesh.json")]
    tot = {k: sum(r[k] for r in reps) for k in ("points", "sampled", "far_1cm", "far_2cm", "far_5cm", "area_m2", "filled_m2")}
    sp = [s for r in reps for s in r["spacing_mm"]]
    nz = [s for r in reps for s in r["noise_mm"] if s]
    out = {
        "scan_points": tot["points"],
        "point_spacing_mm_median": float(np.median(sp)) if sp else None,
        "scan_noise_mm_median": float(np.median(nz)) if nz else None,
        "points_farther_than_1cm_pct": round(100 * tot["far_1cm"] / max(tot["sampled"], 1), 2),
        "points_farther_than_2cm_pct": round(100 * tot["far_2cm"] / max(tot["sampled"], 1), 2),
        "points_farther_than_5cm_pct": round(100 * tot["far_5cm"] / max(tot["sampled"], 1), 2),
        "surface_m2": round(tot["area_m2"], 1),
        "filled_gap_m2": round(tot["filled_m2"], 1),
        "filled_gap_pct": round(100 * tot["filled_m2"] / max(tot["area_m2"], 1e-9), 2),
    }
    (WORK_ROOT / cid / "report.json").write_text(json.dumps(out, indent=1))
    log(f"{cid} coverage: " + json.dumps(out))
    return out


def main():
    ap = argparse.ArgumentParser(description="Fidelity tiles straight from the raw scan.")
    ap.add_argument("cmd", choices=["prepare", "build", "report"])
    ap.add_argument("id")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--workers", type=int, default=6)
    ap.add_argument("--profile", default="fidelity", choices=sorted(PROFILES))
    ap.add_argument("--only", nargs="*", help="column names (b_X_Y) to build, for testing")
    a = ap.parse_args()
    if a.cmd == "prepare":
        prepare(a.id, a.caves_root)
    elif a.cmd == "build":
        build(a.id, a.caves_root, a.workers, a.profile, a.only)
    else:
        report(a.id)


if __name__ == "__main__":
    main()
