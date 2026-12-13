"""
process_cave.py - turn one raw cave scan into a small, game-ready cave.

Run it from the "cave" Python environment, for example:

    python process_cave.py "D:\\CaveGame\\caves\\_incoming\\mescla\\Mescla.las" ^
        --id mescla --name "Mescla Cave passage" ^
        --credit "Jacek Szczygiel" --license "CC BY 4.0" ^
        --source-url "https://doi.org/10.5281/zenodo.15077190"

What it makes, inside D:\\CaveGame\\caves\\<id>\\ :
    raw\\               an untouched copy of the scan you gave it
    master\\cave.copc.laz   cleaned, thinned point cloud (kept for later re-processing)
    game\\cave.glb      the small 3D model the game loads
    thumb.png          picture for the cave menu
    cave.json          name, credit, licence, sizes and where the player starts

Steps, in order:
    1. copy the original scan into raw\\
    2. PDAL: read it, thin it to one point per 1-2 cm cube, drop stray "noise"
       points, move it so the middle of the cave sits at 0,0,0, save master copy
    3. Open3D: work out which way each bit of wall faces (towards the open
       cave, so you see it from inside), wrap a surface over the points
       (Poisson), cut off the "bubble" Poisson adds where there was no data,
       colour it from the scan, and reduce it to about 300,000 triangles
    4. write the model as .glb, tidy it with gltfpack, make the thumbnail,
       pick a start spot inside the cave, write cave.json
"""

import argparse
import datetime
import json
import math
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

import numpy as np
import open3d as o3d
import pdal
from scipy.spatial import cKDTree

DEFAULT_CAVES_ROOT = Path(r"D:\CaveGame\caves")
DEFAULT_GLTFPACK = Path(r"D:\CaveGame\tools\gltfpack\gltfpack.exe")

# How many points we let Poisson work on. More = more detail but slower.
MESH_POINT_BUDGET = 4_000_000


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


# ---------------------------------------------------------------- step 1
def copy_raw(src: Path, cave_dir: Path):
    raw_dir = cave_dir / "raw"
    raw_dir.mkdir(parents=True, exist_ok=True)
    dst = raw_dir / src.name
    if dst.exists() and dst.stat().st_size == src.stat().st_size:
        log(f"raw copy already there: {dst}")
    else:
        log(f"copying original to {dst}")
        shutil.copy2(src, dst)
    # Keep the licence/source note with the data if there is one.
    note = src.parent / "SOURCE.txt"
    if note.exists():
        shutil.copy2(note, raw_dir / "SOURCE.txt")
    return dst


# ---------------------------------------------------------------- step 2
def pick_voxel(point_count):
    """Thinning cube size in metres: 1 cm for small scans, up to 2 cm for big ones."""
    if point_count <= 10_000_000:
        return 0.01
    if point_count <= 100_000_000:
        return 0.015
    return 0.02


def pdal_clean(src: Path, master_path: Path, voxel=None):
    """Read, thin, de-noise and recentre the scan. Returns points, colours, info."""
    info = pdal.Reader(str(src)).pipeline().quickinfo
    reader_info = next(iter(info.values()))
    raw_count = int(reader_info.get("num_points", 0))
    if voxel is None:
        voxel = pick_voxel(raw_count)
    log(f"input has {raw_count:,} points; thinning to one point per {voxel*100:.1f} cm")

    pipe = (
        pdal.Reader(str(src))
        # keep the first point that lands in each small cube
        | pdal.Filter.voxeldownsize(cell=voxel, mode="first")
        # statistical outlier removal: points far from their neighbours get class 7...
        | pdal.Filter.outlier(method="statistical", mean_k=12, multiplier=2.5)
        # ...and then we throw class 7 away
        | pdal.Filter.range(limits="Classification![7:7]")
    )
    t = time.time()
    pipe.execute()
    arr = pipe.arrays[0]
    log(f"PDAL kept {len(arr):,} points ({time.time()-t:.0f} s)")

    xyz = np.column_stack([arr["X"], arr["Y"], arr["Z"]]).astype(np.float64)
    centre = (xyz.min(0) + xyz.max(0)) / 2.0
    xyz -= centre

    # Colour: real RGB if the scanner recorded it, otherwise intensity as grey.
    names = arr.dtype.names
    if all(n in names for n in ("Red", "Green", "Blue")) and arr["Red"].max() > 0:
        rgb = np.column_stack([arr["Red"], arr["Green"], arr["Blue"]]).astype(np.float64)
        rgb /= 65535.0 if rgb.max() > 255 else 255.0
        colour_source = "rgb"
    elif "Intensity" in names and arr["Intensity"].max() > 0:
        i = arr["Intensity"].astype(np.float64)
        lo, hi = np.percentile(i, [2, 98])
        g = np.clip((i - lo) / max(hi - lo, 1e-9), 0, 1)
        rgb = np.column_stack([g, g, g])
        colour_source = "intensity"
    else:
        rgb = np.full((len(xyz), 3), 0.6)
        colour_source = "none"
    log(f"colour taken from: {colour_source}")

    # Save the cleaned master copy as COPC (cloud-optimised, compressed LAZ).
    out = arr.copy()
    out["X"], out["Y"], out["Z"] = xyz[:, 0], xyz[:, 1], xyz[:, 2]
    master_path.parent.mkdir(parents=True, exist_ok=True)
    w = pdal.Writer.copc(
        filename=str(master_path),
        scale_x=0.0001, scale_y=0.0001, scale_z=0.0001,
        offset_x=0, offset_y=0, offset_z=0,
        forward="all",
    ).pipeline(out)
    w.execute()
    log(f"master cloud written: {master_path} ({master_path.stat().st_size/1e6:.1f} MB)")
    return xyz, rgb, {"raw_count": raw_count, "voxel": voxel,
                      "master_count": len(xyz), "centre": centre.tolist(),
                      "colour_source": colour_source}


# ---------------------------------------------------------------- step 3
def median_spacing(xyz, sample=200_000):
    idx = np.random.default_rng(0).choice(len(xyz), min(sample, len(xyz)), replace=False)
    d, _ = cKDTree(xyz).query(xyz[idx], k=2, workers=-1)
    return float(np.median(d[:, 1]))


def orient_normals_inward(pcd, spacing):
    """
    Point every normal towards the open space of the cave.

    Idea: seen from any bit of wall, the surrounding cave walls wrap around
    the empty passage, so the average position of nearby wall points lies out
    in the passage. We look at several neighbourhood sizes (small, medium,
    large) so that bumps like stalactites don't fool it, and flip each normal
    to point towards that average.
    """
    pts = np.asarray(pcd.points)
    nrm = np.asarray(pcd.normals)
    diag = float(np.linalg.norm(pts.max(0) - pts.min(0)))

    # Do the expensive part on a lighter "query" cloud, then copy the answer
    # to every point from its nearest query point.
    q_voxel = max(spacing * 4, diag / 1500)
    qcloud = pcd.voxel_down_sample(q_voxel)
    q = np.asarray(qcloud.points)
    vote = np.zeros_like(q)

    radii = [r for r in (0.5, 1.0, 2.0, 4.0, 8.0) if r < diag / 3] or [diag / 6]
    for r in radii:
        c = np.asarray(pcd.voxel_down_sample(r / 6).points)
        tree = cKDTree(c)
        dist, idx = tree.query(q, k=120, distance_upper_bound=r, workers=-1)
        ok = np.isfinite(dist)
        idx = np.where(ok, idx, 0)
        nb = c[idx] * ok[..., None]
        cnt = ok.sum(1, keepdims=True).clip(min=1)
        centroid = nb.sum(1) / cnt
        d = centroid - q
        d /= np.linalg.norm(d, axis=1, keepdims=True).clip(min=1e-9)
        vote += d
    _, nearest = cKDTree(q).query(pts, k=1, workers=-1)
    v = vote[nearest]
    flip = np.einsum("ij,ij->i", nrm, v) < 0
    nrm[flip] *= -1
    pcd.normals = o3d.utility.Vector3dVector(nrm)
    log(f"normals pointed into the cave ({len(radii)} neighbourhood sizes, {flip.mean()*100:.0f}% flipped)")


def build_mesh(xyz, rgb, target_tris):
    pcd = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(xyz))
    pcd.colors = o3d.utility.Vector3dVector(rgb)

    spacing = median_spacing(xyz)
    if len(xyz) > MESH_POINT_BUDGET:
        # Surface points: count goes with 1/size^2, so scale the cube accordingly.
        v = spacing * math.sqrt(len(xyz) / MESH_POINT_BUDGET)
        pcd = pcd.voxel_down_sample(v)
        spacing = median_spacing(np.asarray(pcd.points))
        log(f"meshing on {len(pcd.points):,} points (spacing {spacing*100:.1f} cm)")

    t = time.time()
    pcd.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=spacing * 6, max_nn=30))
    orient_normals_inward(pcd, spacing)
    log(f"normals done ({time.time()-t:.0f} s)")

    pts = np.asarray(pcd.points)
    diag = float(np.linalg.norm(pts.max(0) - pts.min(0)))
    # Octree depth so the finest cell is about the point spacing.
    depth = int(np.clip(math.ceil(math.log2(diag / max(spacing, 1e-4))), 8, 12))
    t = time.time()
    log(f"Poisson surface, depth {depth} ...")
    mesh, dens = o3d.geometry.TriangleMesh.create_from_point_cloud_poisson(
        pcd, depth=depth, n_threads=-1)
    dens = np.asarray(dens)
    log(f"Poisson made {len(mesh.triangles):,} triangles ({time.time()-t:.0f} s)")

    # Trim: Poisson closes the surface everywhere, even where there was no scan.
    # Remove surface that is far from any real point, and the lowest-density bits.
    tree = cKDTree(pts)
    dist, _ = tree.query(np.asarray(mesh.vertices), k=1, workers=-1)
    far = dist > spacing * 4
    thin = dens < np.quantile(dens, 0.03)
    mesh.remove_vertices_by_mask(far | thin)
    # Drop little floating scraps.
    tri_cluster, cluster_n, _ = mesh.cluster_connected_triangles()
    tri_cluster = np.asarray(tri_cluster)
    cluster_n = np.asarray(cluster_n)
    keep_min = max(200, int(0.002 * len(tri_cluster)))
    mesh.remove_triangles_by_mask(cluster_n[tri_cluster] < keep_min)
    mesh.remove_unreferenced_vertices()
    log(f"after trimming: {len(mesh.triangles):,} triangles")

    # TODO(LOD): one level of detail is fine for the prototype. For big caves,
    # cut the mesh into chunks and make 2-3 detail levels per chunk so the game
    # only draws full detail near the player.
    if len(mesh.triangles) > target_tris:
        t = time.time()
        mesh = mesh.simplify_quadric_decimation(target_number_of_triangles=target_tris)
        mesh.remove_degenerate_triangles()
        mesh.remove_unreferenced_vertices()
        log(f"simplified to {len(mesh.triangles):,} triangles ({time.time()-t:.0f} s)")

    # Colour each vertex from the nearest real scan point (sharper than Poisson's blend).
    _, nn = tree.query(np.asarray(mesh.vertices), k=1, workers=-1)
    mesh.vertex_colors = o3d.utility.Vector3dVector(np.asarray(pcd.colors)[nn])
    mesh.compute_vertex_normals()
    return mesh, spacing


# ---------------------------------------------------------------- step 4
def to_game_axes(v, up):
    """Scans are usually Z-up; Godot and glTF are Y-up."""
    if up == "y":
        return v.copy()
    return np.column_stack([v[:, 0], v[:, 2], -v[:, 1]])


def srgb_to_linear(c):
    return np.where(c <= 0.04045, c / 12.92, ((c + 0.055) / 1.055) ** 2.4)


def write_glb(path: Path, pos, nrm, col, tris):
    """Minimal glTF 2.0 binary writer: one mesh, vertex colours, double-sided rough material."""
    pos = pos.astype(np.float32)
    nrm = nrm.astype(np.float32)
    rgba = np.empty((len(col), 4), np.uint8)
    rgba[:, :3] = np.clip(np.round(srgb_to_linear(col) * 255), 0, 255)  # glTF colours are linear
    rgba[:, 3] = 255
    idx = tris.astype(np.uint32).ravel()

    blobs = [pos.tobytes(), nrm.tobytes(), rgba.tobytes(), idx.tobytes()]
    views, offset = [], 0
    for i, b in enumerate(blobs):
        views.append({"buffer": 0, "byteOffset": offset, "byteLength": len(b),
                      "target": 34963 if i == 3 else 34962})
        offset += (len(b) + 3) & ~3
    bin_data = b"".join(b + b"\0" * (((len(b) + 3) & ~3) - len(b)) for b in blobs)

    gltf = {
        "asset": {"version": "2.0", "generator": "CaveGame process_cave.py"},
        "scene": 0,
        "scenes": [{"nodes": [0]}],
        "nodes": [{"mesh": 0, "name": "Cave"}],
        "meshes": [{"name": "Cave", "primitives": [{
            "attributes": {"POSITION": 0, "NORMAL": 1, "COLOR_0": 2},
            "indices": 3, "material": 0, "mode": 4}]}],
        "materials": [{"name": "CaveRock", "doubleSided": True,
                       "pbrMetallicRoughness": {"baseColorFactor": [1, 1, 1, 1],
                                                "metallicFactor": 0.0, "roughnessFactor": 1.0}}],
        "buffers": [{"byteLength": len(bin_data)}],
        "bufferViews": views,
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": len(pos), "type": "VEC3",
             "min": pos.min(0).tolist(), "max": pos.max(0).tolist()},
            {"bufferView": 1, "componentType": 5126, "count": len(nrm), "type": "VEC3"},
            {"bufferView": 2, "componentType": 5121, "normalized": True, "count": len(rgba), "type": "VEC4"},
            {"bufferView": 3, "componentType": 5125, "count": len(idx), "type": "SCALAR"},
        ],
    }
    js = json.dumps(gltf, separators=(",", ":")).encode()
    js += b" " * ((4 - len(js) % 4) % 4)
    total = 12 + 8 + len(js) + 8 + len(bin_data)
    with open(path, "wb") as f:
        f.write(struct.pack("<III", 0x46546C67, 2, total))
        f.write(struct.pack("<II", len(js), 0x4E4F534A) + js)
        f.write(struct.pack("<II", len(bin_data), 0x004E4942) + bin_data)


def run_gltfpack(gltfpack: Path, src: Path, dst: Path, mode: str):
    """
    mode "plain" (default): only reorders data for faster drawing, no glTF extensions.
    mode "quantize": stores numbers in fewer bits (KHR_mesh_quantization), about half the size,
        BUT Godot 4.8's runtime loader refuses it (tested 2026-12-13). Only for other viewers.
    We never use -c (EXT_meshopt_compression): Godot 4.8 cannot read that at runtime either.
    """
    args = [str(gltfpack), "-i", str(src), "-o", str(dst), "-kv"]
    if mode == "plain":
        args.append("-noq")
    subprocess.run(args, check=True, capture_output=True)


def make_thumbnail(path: Path, v, c, size=(512, 320)):
    """Top-down picture of the cave (looking straight down), lit by height."""
    W, H = size
    x, y, z = v[:, 0], v[:, 1], v[:, 2]   # game axes: y is up
    sx = min((W - 1) / ((x.max() - x.min()) * 1.08), (H - 1) / ((z.max() - z.min()) * 1.08))
    px = ((x - (x.min() + x.max()) / 2) * sx + W / 2).astype(int).clip(0, W - 1)
    pz = ((z - (z.min() + z.max()) / 2) * sx + H / 2).astype(int).clip(0, H - 1)
    # Show the floor (lowest surface) so you see the passage shape and its colours.
    order = np.argsort(-y)              # draw high first, low last -> lowest wins
    img = np.zeros((H, W, 3), np.float32)
    img[:] = (0.06, 0.07, 0.09)
    shade = 0.55 + 0.45 * (y - y.min()) / max(y.max() - y.min(), 1e-6)
    img[pz[order], px[order]] = c[order] * shade[order, None]
    out = (np.clip(img, 0, 1) * 255).astype(np.uint8)
    o3d.io.write_image(str(path), o3d.geometry.Image(np.ascontiguousarray(out)))


def find_start(mesh_game: o3d.geometry.TriangleMesh):
    """Pick a spot out in the open passage, facing the longest clear view."""
    scene = o3d.t.geometry.RaycastingScene()
    scene.add_triangles(o3d.t.geometry.TriangleMesh.from_legacy(mesh_game))
    v = np.asarray(mesh_game.vertices)
    n = np.asarray(mesh_game.vertex_normals)
    rng = np.random.default_rng(1)
    cand = rng.choice(len(v), min(600, len(v)), replace=False)

    # Step 1: from wall points, look along the wall normal to the opposite wall
    # and take the half-way point.
    rays = np.hstack([v[cand] + n[cand] * 0.01, n[cand]]).astype(np.float32)
    hit = scene.cast_rays(o3d.core.Tensor(rays))["t_hit"].numpy()
    ok = np.isfinite(hit) & (hit > 0.3)
    if not ok.any():
        ok = np.isfinite(hit)
    starts = v[cand][ok] + n[cand][ok] * (hit[ok, None] / 2)

    # Step 2: score each spot by how open it is in 26 directions.
    dirs = np.array([[a, b, c] for a in (-1, 0, 1) for b in (-1, 0, 1) for c in (-1, 0, 1)
                     if (a, b, c) != (0, 0, 0)], np.float32)
    dirs /= np.linalg.norm(dirs, axis=1, keepdims=True)
    best, best_score, best_look = None, -1, None
    for s in starts:
        r = np.hstack([np.repeat(s[None], len(dirs), 0), dirs]).astype(np.float32)
        t = scene.cast_rays(o3d.core.Tensor(r))["t_hit"].numpy()
        if (~np.isfinite(t)).sum() > 4:      # too many escapes -> probably outside the cave
            continue
        tf = np.where(np.isfinite(t), t, 0)
        score = np.median(tf) + 0.25 * tf.min()
        if score > best_score:
            flat = np.abs(dirs[:, 1]) < 0.5   # look roughly level
            j = np.argmax(np.where(flat, tf, -1))
            best, best_score, best_look = s, score, dirs[j]
    if best is None:
        c = (v.min(0) + v.max(0)) / 2
        ext = v.max(0) - v.min(0)
        look = np.zeros(3); look[0 if ext[0] >= ext[2] else 2] = 1
        return c.tolist(), look.tolist()
    return [float(a) for a in best], [float(a) for a in best_look]


def main():
    ap = argparse.ArgumentParser(description="Turn a raw cave scan into a game-ready cave.")
    ap.add_argument("input", type=Path, help="scan file: .las .laz .e57 .ply")
    ap.add_argument("--id", required=True, help="short folder name, e.g. mescla")
    ap.add_argument("--name", required=True, help="name shown in the game menu")
    ap.add_argument("--credit", required=True, help="who made the scan (shown in game)")
    ap.add_argument("--license", required=True, help='e.g. "CC BY 4.0"')
    ap.add_argument("--source-url", default="", help="where the scan came from")
    ap.add_argument("--up", choices=["z", "y"], default="z", help="which axis is up in the scan (usually z)")
    ap.add_argument("--voxel", type=float, default=None, help="thinning size in metres (default: automatic)")
    ap.add_argument("--triangles", type=int, default=300_000, help="triangle budget for the game model")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--gltfpack", type=Path, default=DEFAULT_GLTFPACK)
    ap.add_argument("--pack", choices=["plain", "quantize"], default="plain",
                    help="gltfpack mode; keep 'plain' for Godot 4.8")
    a = ap.parse_args()

    t0 = time.time()
    cave_dir = a.caves_root / a.id
    (cave_dir / "game").mkdir(parents=True, exist_ok=True)

    raw = copy_raw(a.input, cave_dir)
    xyz, rgb, info = pdal_clean(raw, cave_dir / "master" / "cave.copc.laz", a.voxel)
    mesh, spacing = build_mesh(xyz, rgb, a.triangles)

    gv = to_game_axes(np.asarray(mesh.vertices), a.up)
    gn = to_game_axes(np.asarray(mesh.vertex_normals), a.up)
    gc = np.asarray(mesh.vertex_colors)
    tris = np.asarray(mesh.triangles)

    unpacked = cave_dir / "game" / "cave.unpacked.glb"
    final = cave_dir / "game" / "cave.glb"
    write_glb(unpacked, gv, gn, gc, tris)
    run_gltfpack(a.gltfpack, unpacked, final, a.pack)
    unpacked.unlink()
    log(f"game model: {final} ({final.stat().st_size/1e6:.1f} MB)")

    make_thumbnail(cave_dir / "thumb.png", gv, gc)

    game_mesh = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(gv), o3d.utility.Vector3iVector(tris))
    game_mesh.compute_vertex_normals()
    start, look = find_start(game_mesh)

    meta = {
        "id": a.id,
        "name": a.name,
        "credit": a.credit,
        "license": a.license,
        "source_url": a.source_url,
        "point_count": info["raw_count"],
        "master_point_count": info["master_count"],
        "triangle_count": int(len(tris)),
        "download_bytes": final.stat().st_size,
        "processed_date": datetime.date.today().isoformat(),
        "model": "game/cave.glb",
        "thumbnail": "thumb.png",
        "start_position": start,
        "start_look": look,
        # Scans here have no real-world orientation, so the compass treats the
        # scan's +Y as north (that is game -Z). Change this once scans are georeferenced.
        "north_reference": "assumed: scan +Y = north (game -Z); not georeferenced" if a.up == "z"
                           else "assumed: game -Z = north; not georeferenced",
        "bounds_min": gv.min(0).tolist(),
        "bounds_max": gv.max(0).tolist(),
        "pipeline": {"voxel_m": info["voxel"], "mesh_spacing_m": spacing,
                     "colour": info["colour_source"], "up_axis": a.up, "gltfpack": a.pack,
                     "seconds": round(time.time() - t0)},
    }
    (cave_dir / "cave.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8")
    log(f"done in {time.time()-t0:.0f} s -> {cave_dir}")


if __name__ == "__main__":
    main()
