"""
process_cave.py - turn one raw cave scan into a small, game-ready cave.

Run it from the "cave" Python environment, for example:

    python process_cave.py "D:\\CaveGame\\caves\\_incoming\\mescla\\Mescla.las" ^
        --id mescla --name "Mescla Cave passage" ^
        --credit "Jacek Szczygiel" --license "CC BY 4.0" ^
        --source-url "https://doi.org/10.5281/zenodo.15077190"

What it makes, inside D:\\CaveGame\\caves\\<id>\\ :
    raw\\               an untouched copy of the scan you gave it
                       (meshes and text files also get a converted .las here)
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

DEFAULT_CAVES_ROOT = Path(__file__).resolve().parents[2] / "caves"   # the caves folder next to the repo folder
DEFAULT_GLTFPACK = Path(__file__).resolve().parents[2] / "tools" / "gltfpack" / "gltfpack.exe"

# Most points we turn into surface for one cave. Caves with more cleaned points
# than this are thinned evenly first (about 20M points -> ~0.5-0.8 GB download).
MESH_POINT_BUDGET = 11_000_000   # ~28M full-detail triangles, keeps the download under ~1 GB
# Caves are cut into chunks of about this many points (~400-600k triangles at full
# detail), each built separately at full resolution and given 3 levels of detail.
CHUNK_POINTS = 600_000
LOD_SHARES = (1.0, 0.25, 0.0625)   # full, quarter, sixteenth of the triangles


def log(msg):
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def progress(stage, done, total):
    """Called as the work goes on. convert_cave.py (Cave Level Creator) puts its own function here."""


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
    if note.exists() and note.resolve() != (raw_dir / "SOURCE.txt").resolve():
        shutil.copy2(note, raw_dir / "SOURCE.txt")
    return dst


# ---------------------------------------------------------------- step 1b
POINT_FORMATS = {".las", ".laz", ".e57", ".copc"}
MESH_FORMATS = {".glb", ".gltf", ".obj", ".stl", ".off"}
TEXT_FORMATS = {".txt", ".xyz", ".pts", ".csv", ".asc"}


def write_las(path: Path, xyz, rgb01=None, intensity=None):
    """Save points (and colours 0..1, or intensity) as a LAS 1.4 file PDAL can read."""
    import laspy
    hdr = laspy.LasHeader(point_format=7 if rgb01 is not None else 6, version="1.4")
    hdr.offsets = xyz.min(0)
    hdr.scales = [0.0001] * 3
    las = laspy.LasData(hdr)
    las.x, las.y, las.z = xyz[:, 0], xyz[:, 1], xyz[:, 2]
    if rgb01 is not None:
        c = (np.clip(rgb01, 0, 1) * 65535).astype(np.uint16)
        las.red, las.green, las.blue = c[:, 0], c[:, 1], c[:, 2]
    if intensity is not None:
        las.intensity = intensity.astype(np.uint16)
    las.write(str(path))


def read_gltf(src: Path):
    """
    Small glTF/.glb reader for scan meshes (Open3D drops their textures).
    Returns vertices (world space, node transforms applied), triangles,
    per-vertex UVs (or None), per-triangle texture index, and the texture images.
    """
    import base64
    import tempfile

    def uri_bytes(uri):                      # a file next to it, or the data itself written as text
        return base64.b64decode(uri.split(",", 1)[1]) if uri.startswith("data:") else (src.parent / uri).read_bytes()
    data = src.read_bytes()
    if data[:4] == b"glTF":
        jlen = struct.unpack("<I", data[12:16])[0]
        js = json.loads(data[20:20 + jlen])
        if len(data) >= 28 + jlen:
            blen = struct.unpack("<I", data[20 + jlen:24 + jlen])[0]
            buffers = [data[28 + jlen:28 + jlen + blen]]
        else:
            buffers = [uri_bytes(b["uri"]) for b in js["buffers"]]
    else:
        js = json.loads(data)
        buffers = [uri_bytes(b["uri"]) for b in js["buffers"]]
    if js.get("extensionsRequired"):
        raise SystemExit(f"{src.name} needs glTF extensions we can't read: {js['extensionsRequired']}")
    ctype = {5120: np.int8, 5121: np.uint8, 5122: np.int16, 5123: np.uint16, 5125: np.uint32, 5126: np.float32}
    ncomp = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}

    def view_bytes(vi):
        bv = js["bufferViews"][vi]
        b = buffers[bv.get("buffer", 0)]
        o = bv.get("byteOffset", 0)
        return b[o:o + bv["byteLength"]], bv.get("byteStride")

    def accessor(ai):
        a = js["accessors"][ai]
        dt = np.dtype(ctype[a["componentType"]]); k = ncomp[a["type"]]
        raw, stride = view_bytes(a["bufferView"])
        off = a.get("byteOffset", 0)
        if stride and stride != dt.itemsize * k:
            arr = np.ndarray((a["count"], k), dt, raw, off, (stride, dt.itemsize))
        else:
            arr = np.frombuffer(raw, dt, a["count"] * k, off).reshape(a["count"], k)
        arr = arr.astype(np.float64)
        if a.get("normalized"):
            arr /= np.iinfo(dt).max
        return arr

    images = []
    tmp = Path(tempfile.mkdtemp(prefix="cavetex_"))
    for i, im in enumerate(js.get("images", [])):
        if "bufferView" in im:
            raw, _ = view_bytes(im["bufferView"])
        else:
            raw = uri_bytes(im["uri"])
        f = tmp / f"img{i}.{'png' if raw[:4] == b'\x89PNG' else 'jpg'}"
        f.write_bytes(raw)
        images.append(np.asarray(o3d.io.read_image(str(f))))
    shutil.rmtree(tmp, ignore_errors=True)

    def node_matrix(n):
        if "matrix" in n:
            return np.array(n["matrix"], np.float64).reshape(4, 4).T
        m = np.eye(4)
        if "scale" in n: m = np.diag([*n["scale"], 1.0]) @ m
        if "rotation" in n:
            x, y, z, w = n["rotation"]
            r = np.array([[1-2*(y*y+z*z), 2*(x*y-z*w), 2*(x*z+y*w)],
                          [2*(x*y+z*w), 1-2*(x*x+z*z), 2*(y*z-x*w)],
                          [2*(x*z-y*w), 2*(y*z+x*w), 1-2*(x*x+y*y)]])
            rm = np.eye(4); rm[:3, :3] = r; m = rm @ m
        if "translation" in n:
            t = np.eye(4); t[:3, 3] = n["translation"]; m = t @ m
        return m

    Vs, Ts, UVs, Ms = [], [], [], []
    count = 0
    def walk(ni, parent):
        nonlocal count
        n = js["nodes"][ni]
        m = parent @ node_matrix(n)
        if "mesh" in n:
            for prim in js["meshes"][n["mesh"]]["primitives"]:
                if prim.get("mode", 4) != 4:
                    continue
                pos = accessor(prim["attributes"]["POSITION"])
                pos = (np.c_[pos, np.ones(len(pos))] @ m.T)[:, :3]
                idx = accessor(prim["indices"]).astype(np.int64).reshape(-1, 3) if "indices" in prim \
                    else np.arange(len(pos)).reshape(-1, 3)
                uv = accessor(prim["attributes"]["TEXCOORD_0"]) if "TEXCOORD_0" in prim["attributes"] else None
                tex = -1
                if "material" in prim:
                    pbr = js["materials"][prim["material"]].get("pbrMetallicRoughness", {})
                    if "baseColorTexture" in pbr and uv is not None:
                        tex = js["textures"][pbr["baseColorTexture"]["index"]].get("source", -1)
                Vs.append(pos); Ts.append(idx + count); count += len(pos)
                UVs.append(uv if uv is not None else np.zeros((len(pos), 2)))
                Ms.append(np.full(len(idx), tex))
        for c in n.get("children", []):
            walk(c, m)
    scene = js["scenes"][js.get("scene", 0)]
    for ni in scene["nodes"]:
        walk(ni, np.eye(4))
    return np.vstack(Vs), np.vstack(Ts), np.vstack(UVs), np.concatenate(Ms), images


def mesh_to_points(src: Path):
    """
    Some scans are shared as finished meshes (e.g. phone scans). We scatter points
    over the surface (about one per 8 mm, max 8 million), taking each point's colour
    from the mesh texture or vertex colours, and then treat it like any other scan.
    """
    gltf = src.suffix.lower() in (".glb", ".gltf")
    if gltf:
        V, T, UVv, tri_tex, images = read_gltf(src)
    else:
        mesh = o3d.io.read_triangle_mesh(str(src), enable_post_processing=False)
        V = np.asarray(mesh.vertices)
        T = np.asarray(mesh.triangles)
    if len(T) == 0:
        raise SystemExit(f"{src} has no triangles")
    a, b, c = V[T[:, 0]], V[T[:, 1]], V[T[:, 2]]
    area = 0.5 * np.linalg.norm(np.cross(b - a, c - a), axis=1)
    n = int(np.clip(area.sum() / 0.008 ** 2, 300_000, 8_000_000))
    rng = np.random.default_rng(0)
    tri = rng.choice(len(T), n, p=area / area.sum())
    r1 = np.sqrt(rng.random(n))
    r2 = rng.random(n)
    w = np.column_stack([1 - r1, r1 * (1 - r2), r1 * r2])   # barycentric weights
    pts = w[:, :1] * a[tri] + w[:, 1:2] * b[tri] + w[:, 2:] * c[tri]

    rgb = None
    colour_kind = "no colour"
    if gltf and images and (tri_tex >= 0).any():
        uv = (w[:, :, None] * UVv[T[tri]]).sum(1)
        rgb = np.full((n, 3), 0.6)
        for m, img in enumerate(images):
            sel = tri_tex[tri] == m
            if not sel.any() or img.size == 0:
                continue
            img = img[..., :3].astype(np.float64) / 255.0 if img.ndim == 3 else np.repeat(img[..., None], 3, 2) / 255.0
            h, wd = img.shape[:2]
            x = np.clip((uv[sel, 0] % 1.0) * (wd - 1), 0, wd - 1).astype(int)
            y = np.clip((uv[sel, 1] % 1.0) * (h - 1), 0, h - 1).astype(int)
            rgb[sel] = img[y, x]
        colour_kind = "texture"
    elif gltf:
        pass
    elif mesh.has_textures() and len(np.asarray(mesh.triangle_uvs)) == 3 * len(T):
        uvs = np.asarray(mesh.triangle_uvs)
        colour_kind = "texture"
        uv = uvs.reshape(-1, 3, 2)[tri]
        uv = (w[:, :, None] * uv).sum(1)
        mats = np.asarray(mesh.triangle_material_ids)[tri] if mesh.has_triangle_material_ids() else np.zeros(n, int)
        rgb = np.full((n, 3), 0.6)
        for m, tex in enumerate(mesh.textures):
            img = np.asarray(tex)
            if img.size == 0:
                continue
            sel = mats == m
            if not sel.any():
                continue
            img = img[..., :3].astype(np.float64) / (65535.0 if img.dtype == np.uint16 else 255.0)
            h, wd = img.shape[:2]
            x = np.clip((uv[sel, 0] % 1.0) * (wd - 1), 0, wd - 1).astype(int)
            y = np.clip((1.0 - uv[sel, 1] % 1.0) * (h - 1), 0, h - 1).astype(int)   # OBJ: v=0 is the bottom
            rgb[sel] = img[y, x]
    elif mesh.has_vertex_colors():
        C = np.asarray(mesh.vertex_colors)
        rgb = w[:, :1] * C[T[tri, 0]] + w[:, 1:2] * C[T[tri, 1]] + w[:, 2:] * C[T[tri, 2]]
        colour_kind = "vertex colours"
    log(f"mesh {src.name}: {len(T):,} triangles, {area.sum():.0f} m2 -> {n:,} sample points ({colour_kind})")
    return pts, rgb


def text_to_points(src: Path):
    """Plain text point files: x y z [r g b] or x y z intensity [r g b], spaces or commas."""
    with open(src, "r", errors="ignore") as f:
        head = [f.readline() for _ in range(5)]
    skip = 0
    while skip < len(head) and not head[skip].replace(",", " ").split()[0].lstrip("-").replace(".", "", 1).replace("e", "", 1).isdigit():
        skip += 1
    sep = "," if "," in head[skip] else None
    data = np.loadtxt(src, delimiter=sep, skiprows=skip, dtype=np.float64)
    cols = data.shape[1]
    xyz = data[:, :3]
    rgb = intensity = None
    if cols >= 7:      # x y z intensity r g b  (common for .pts / CloudCompare)
        intensity, rgb = data[:, 3], data[:, 4:7]
    elif cols == 6:    # x y z r g b
        rgb = data[:, 3:6]
    elif cols == 4:
        intensity = data[:, 3]
    if rgb is not None:
        rgb = rgb / (255.0 if rgb.max() > 1.0 else 1.0)
    if intensity is not None:
        lo, hi = np.percentile(intensity, [1, 99])
        intensity = np.clip((intensity - lo) / max(hi - lo, 1e-9) * 65535, 0, 65535)
    log(f"text file {src.name}: {len(xyz):,} points, {cols} columns")
    return xyz, rgb, intensity


def prepare_input(raw: Path) -> Path:
    """Return a file PDAL can read. Meshes and text files get converted to LAS next to the raw copy."""
    ext = raw.suffix.lower()
    if ext in POINT_FORMATS:
        return raw
    if ext == ".ply":
        # A .ply can be a point cloud (fine for PDAL) or a mesh (sample it).
        with open(raw, "rb") as f:
            header = f.read(4096).decode("latin-1")
        if "element face" not in header or "element face 0" in header:
            return raw
    out = raw.with_suffix(".converted.las")
    if out.exists() and out.stat().st_mtime > raw.stat().st_mtime:
        return out
    if ext in TEXT_FORMATS:
        xyz, rgb, inten = text_to_points(raw)
        write_las(out, xyz, rgb, inten)
    else:
        pts, rgb = mesh_to_points(raw)
        write_las(out, pts, rgb)
    return out


# ---------------------------------------------------------------- step 2
def pick_voxel(point_count):
    """Thinning cube size in metres: 1 cm for small scans, up to 2 cm for big ones."""
    if point_count <= 10_000_000:
        return 0.01
    if point_count <= 100_000_000:
        return 0.015
    return 0.02


def colours_from(arr):
    """Colour: real RGB if the scanner recorded it, otherwise intensity as grey."""
    names = arr.dtype.names
    has_rgb = all(n in names for n in ("Red", "Green", "Blue")) and arr["Red"].max() > 0
    if has_rgb:
        # Some exports paint each scan station one flat "false colour" instead of
        # real photo colour. Real colour has thousands of different values.
        idx = np.random.default_rng(0).choice(len(arr), min(500_000, len(arr)), replace=False)
        packed = (arr["Red"][idx].astype(np.int64) << 32) | (arr["Green"][idx].astype(np.int64) << 16) | arr["Blue"][idx]
        n_colours = len(np.unique(packed))
        if n_colours < 256:
            log(f"RGB has only {n_colours} different colours: looks like per-scan false colour, ignoring it")
            has_rgb = False
    if has_rgb:
        rgb = np.column_stack([arr["Red"], arr["Green"], arr["Blue"]]).astype(np.float64)
        rgb /= 65535.0 if rgb.max() > 255 else 255.0
        return rgb, "rgb"
    if "Intensity" in names and arr["Intensity"].max() > 0:
        i = arr["Intensity"].astype(np.float64)
        lo, hi = np.percentile(i, [2, 98])
        g = np.clip((i - lo) / max(hi - lo, 1e-9), 0, 1)
        g = 0.30 + 0.55 * g          # keep it in a rock-like mid grey range, never black
        return np.column_stack([g, g * 0.97, g * 0.92]), "intensity"   # slightly warm grey
    return np.full((len(arr), 3), 0.62), "none"


def pdal_clean(src: Path, master_path: Path, voxel=None, reuse=False):
    """Read, thin, de-noise and recentre the scan. Returns points, colours, info."""
    info = pdal.Reader(str(src)).pipeline().quickinfo
    reader_info = next(iter(info.values()))
    raw_count = int(reader_info.get("num_points", 0))
    if voxel is None:
        voxel = pick_voxel(raw_count)

    if reuse and master_path.exists() and master_path.stat().st_mtime > src.stat().st_mtime:
        # The slow cleaning step was already done: start from the saved master cloud.
        t = time.time()
        pipe = pdal.Reader.copc(filename=str(master_path)).pipeline()
        pipe.execute()
        arr = pipe.arrays[0]
        xyz = np.column_stack([arr["X"], arr["Y"], arr["Z"]]).astype(np.float64)
        rgb, colour_source = colours_from(arr)
        log(f"re-using master cloud: {len(arr):,} points ({time.time()-t:.0f} s), colour from {colour_source}")
        return xyz, rgb, {"raw_count": raw_count, "voxel": voxel, "master_count": len(xyz),
                          "centre": None, "colour_source": colour_source}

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

    rgb, colour_source = colours_from(arr)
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


def split_into_boxes(pts, max_pts):
    """Cut space into boxes holding at most max_pts points each (split the longest side at the median)."""
    out = []
    stack = [(np.arange(len(pts)), pts.min(0) - 1e-3, pts.max(0) + 1e-3)]
    while stack:
        ii, lo, hi = stack.pop()
        ax = int(np.argmax(hi - lo))
        if len(ii) <= max_pts:
            out.append((lo, hi, len(ii)))
            continue
        cut = float(np.median(pts[ii, ax]))
        m = pts[ii, ax] < cut
        if m.all() or not m.any():
            out.append((lo, hi, len(ii)))
            continue
        lhi = hi.copy(); lhi[ax] = cut
        rlo = lo.copy(); rlo[ax] = cut
        stack.append((ii[m], lo, lhi))
        stack.append((ii[~m], rlo, hi))
    return out


def build_chunks(xyz, rgb):
    """
    Build the cave surface in chunks at (close to) the scan's real resolution.

    For each chunk: Poisson surface from that chunk's points plus a margin of its
    neighbours' points, keep the surface where there is scan data (small scan
    "shadows" up to a few cm across are filled, large unscanned areas stay open),
    cut it to the chunk's box, smooth away scanner noise, then make three levels
    of detail. Chunk borders are protected while simplifying so neighbours still meet.
    """
    progress("surface", 0, 0)
    pcd = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(xyz))
    pcd.colors = o3d.utility.Vector3dVector(rgb)
    spacing = median_spacing(xyz)
    if len(xyz) > MESH_POINT_BUDGET:
        v = spacing * math.sqrt(len(xyz) / MESH_POINT_BUDGET)
        full = pcd
        for _ in range(5):
            pcd = full.voxel_down_sample(v)
            if len(pcd.points) <= MESH_POINT_BUDGET * 1.1:
                break
            v *= math.sqrt(len(pcd.points) / MESH_POINT_BUDGET)
        del full
        spacing = median_spacing(np.asarray(pcd.points))
    log(f"meshing {len(pcd.points):,} points (spacing {spacing*100:.1f} cm)")

    t = time.time()
    pcd.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=spacing * 6, max_nn=30))
    orient_normals_inward(pcd, spacing)
    log(f"normals done ({time.time()-t:.0f} s)")

    pts = np.asarray(pcd.points)
    nrm = np.asarray(pcd.normals)
    cols = np.asarray(pcd.colors)
    tree = cKDTree(pts)
    boxes = split_into_boxes(pts, CHUNK_POINTS)
    margin = max(12 * spacing, 0.15)   # neighbours' points used so chunk edges are solid
    fill = max(8 * spacing, 0.08)      # scan holes narrower than ~2x this get filled
    overlap = 1.5 * spacing            # chunks overlap a hair so no cracks show
    log(f"{len(boxes)} chunks, margin {margin*100:.0f} cm, gap filling up to {fill*100:.0f} cm from data")

    chunks = []
    stats = {"poisson": 0, "trimmed_area_pct": [], "lod0": 0, "all": 0}
    t_all = time.time()
    for k, (lo, hi, n_core) in enumerate(boxes):
        progress("surface", k, len(boxes))
        sel = np.all((pts >= lo - margin) & (pts <= hi + margin), axis=1)
        sub = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(pts[sel]))
        sub.normals = o3d.utility.Vector3dVector(nrm[sel])
        ext = float((hi - lo + 2 * margin).max())
        depth = int(np.clip(math.ceil(math.log2(ext / spacing)), 6, 12))
        mesh, dens = o3d.geometry.TriangleMesh.create_from_point_cloud_poisson(sub, depth=depth, n_threads=-1)
        stats["poisson"] += len(mesh.triangles)
        V = np.asarray(mesh.vertices)
        outside = np.any((V < lo - overlap) | (V > hi + overlap), axis=1)
        mesh.remove_vertices_by_mask(outside)
        inside_area = mesh.get_surface_area()
        V = np.asarray(mesh.vertices)
        d, _ = cKDTree(pts[sel]).query(V, k=1, workers=-1)
        mesh.remove_vertices_by_mask(d > fill)
        if len(mesh.triangles) == 0:
            continue
        if inside_area > 0:
            stats["trimmed_area_pct"].append((1 - mesh.get_surface_area() / inside_area) * 100)
        tc, cn, _ = mesh.cluster_connected_triangles()
        tc = np.asarray(tc); cn = np.asarray(cn)
        mesh.remove_triangles_by_mask(cn[tc] < 40)        # only drop tiny floating crumbs
        mesh.remove_unreferenced_vertices()
        if len(mesh.triangles) == 0:
            continue
        mesh = mesh.filter_smooth_taubin(number_of_iterations=4)   # remove scanner "fuzz", keep shape

        lods = []
        cur = mesh
        target = max(len(mesh.triangles) // 2, 100)   # Poisson oversamples ~2x; halve losslessly-ish
        for li, share in enumerate(LOD_SHARES):
            want = max(int(target * share), 60)
            if want < len(cur.triangles):
                cur = cur.simplify_quadric_decimation(want, float("inf"), 1000.0)   # borders protected
                cur.remove_degenerate_triangles()
                cur.remove_unreferenced_vertices()
            cur.compute_vertex_normals()
            Vl = np.asarray(cur.vertices)
            _, nn = tree.query(Vl, k=1, workers=-1)
            lods.append((Vl.copy(), np.asarray(cur.vertex_normals).copy(), cols[nn], np.asarray(cur.triangles).copy()))
        stats["lod0"] += len(lods[0][3])
        stats["all"] += sum(len(l[3]) for l in lods)
        chunks.append({"name": f"c{k:03d}", "lo": lo, "hi": hi, "lods": lods})
        if (k + 1) % 10 == 0 or k + 1 == len(boxes):
            log(f"  chunk {k+1}/{len(boxes)}  ({time.time()-t_all:.0f} s, {stats['lod0']:,} full-detail triangles so far)")
    tp = stats["trimmed_area_pct"]
    log(f"Poisson made {stats['poisson']:,} triangles; areas with no scan data nearby removed: "
        f"{np.mean(tp) if tp else 0:.1f}% of surface on average")
    return chunks, spacing, stats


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


def write_glb_chunks(path: Path, chunks, up):
    """
    One .glb with a node per chunk per detail level, named c012_l0 / c012_l1 / c012_l2.
    Each node sits at its chunk's centre (the game measures detail-switch distance from there).
    """
    blobs, views, accessors, meshes, nodes = [], [], [], [], []
    offset = 0

    def add(arr, target, ctype, typ, normalized=False, minmax=False):
        nonlocal offset
        b = arr.tobytes()
        views.append({"buffer": 0, "byteOffset": offset, "byteLength": len(b), "target": target})
        pad = (4 - len(b) % 4) % 4
        blobs.append(b + b"\0" * pad)
        offset += len(b) + pad
        acc = {"bufferView": len(views) - 1, "componentType": ctype, "count": len(arr), "type": typ}
        if normalized:
            acc["normalized"] = True
        if minmax:
            acc["min"] = arr.min(0).tolist(); acc["max"] = arr.max(0).tolist()
        accessors.append(acc)
        return len(accessors) - 1

    ranges = {}
    for ch in chunks:
        centre = to_game_axes(((ch["lo"] + ch["hi"]) / 2)[None], up)[0]
        diag = float(np.linalg.norm(ch["hi"] - ch["lo"]))
        r0 = 0.75 * diag + 4.0           # full detail while within ~1 chunk
        r1 = 2.5 * r0                     # quarter detail out to here, then sixteenth
        ranges[ch["name"]] = [round(r0, 2), round(r1, 2)]
        for li, (V, N, C, T) in enumerate(ch["lods"]):
            pos = (to_game_axes(V, up) - centre).astype(np.float32)
            nrm = to_game_axes(N, up).astype(np.float32)
            rgba = np.empty((len(C), 4), np.uint8)
            rgba[:, :3] = np.clip(np.round(srgb_to_linear(C) * 255), 0, 255)
            rgba[:, 3] = 255
            idx = T.astype(np.uint32).ravel()
            prim = {"attributes": {"POSITION": add(pos, 34962, 5126, "VEC3", minmax=True),
                                   "NORMAL": add(nrm, 34962, 5126, "VEC3"),
                                   "COLOR_0": add(rgba, 34962, 5121, "VEC4", normalized=True)},
                    "indices": add(idx, 34963, 5125, "SCALAR"), "material": 0, "mode": 4}
            meshes.append({"name": f"{ch['name']}_l{li}", "primitives": [prim]})
            nodes.append({"mesh": len(meshes) - 1, "name": f"{ch['name']}_l{li}",
                          "translation": [float(x) for x in centre]})
    bin_data = b"".join(blobs)
    gltf = {
        "asset": {"version": "2.0", "generator": "CaveGame process_cave.py (chunked)"},
        "scene": 0, "scenes": [{"nodes": list(range(len(nodes)))}],
        "nodes": nodes, "meshes": meshes,
        "materials": [{"name": "CaveRock", "doubleSided": True,
                       "pbrMetallicRoughness": {"baseColorFactor": [1, 1, 1, 1],
                                                "metallicFactor": 0.0, "roughnessFactor": 1.0}}],
        "buffers": [{"byteLength": len(bin_data)}],
        "bufferViews": views, "accessors": accessors,
    }
    js = json.dumps(gltf, separators=(",", ":")).encode()
    js += b" " * ((4 - len(js) % 4) % 4)
    with open(path, "wb") as f:
        f.write(struct.pack("<III", 0x46546C67, 2, 12 + 8 + len(js) + 8 + len(bin_data)))
        f.write(struct.pack("<II", len(js), 0x4E4F534A) + js)
        f.write(struct.pack("<II", len(bin_data), 0x004E4942))
        f.write(bin_data)
    return ranges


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


def make_thumbnail(path: Path, v, c, tris, size=(512, 320)):
    """
    Top-down "map" picture of the cave for the menu: every triangle's floor-facing
    surface, lit from the north-west like a shaded relief map. Pure numpy, no GPU.
    """
    W, H = size
    ss = 2                                   # draw at 2x and shrink, for smooth edges
    W2, H2 = W * ss, H * ss
    x, y, z = v[:, 0], v[:, 1], v[:, 2]      # game axes: y is up
    s = min((W2 - 1) / ((x.max() - x.min()) * 1.08 + 1e-9), (H2 - 1) / ((z.max() - z.min()) * 1.08 + 1e-9))
    px = (x - (x.min() + x.max()) / 2) * s + W2 / 2
    pz = (z - (z.min() + z.max()) / 2) * s + H2 / 2

    # Face normals and a relief light; floors face up (+y) when seen from inside.
    a, b, cc = v[tris[:, 0]], v[tris[:, 1]], v[tris[:, 2]]
    fn = np.cross(b - a, cc - a)
    fn /= np.linalg.norm(fn, axis=1, keepdims=True).clip(min=1e-12)
    light = np.array([-0.45, 0.75, -0.45]); light /= np.linalg.norm(light)
    shade = 0.35 + 0.65 * np.clip(np.abs(fn @ light), 0, 1)
    fc = (c[tris[:, 0]] + c[tris[:, 1]] + c[tris[:, 2]]) / 3 * shade[:, None]
    fy = (y[tris[:, 0]] + y[tris[:, 1]] + y[tris[:, 2]]) / 3

    # Splat many points per triangle (a cheap rasteriser): lowest surface wins,
    # so you see the floor plan rather than the outside of the roof.
    img = np.zeros((H2, W2, 3), np.float32); img[:] = (0.06, 0.07, 0.09)
    depth = np.full((H2, W2), np.inf)
    rng = np.random.default_rng(0)
    for _ in range(6):
        r1 = np.sqrt(rng.random(len(tris))); r2 = rng.random(len(tris))
        w0, w1, w2 = 1 - r1, r1 * (1 - r2), r1 * r2
        sx = (w0 * px[tris[:, 0]] + w1 * px[tris[:, 1]] + w2 * px[tris[:, 2]]).astype(int).clip(0, W2 - 1)
        sz = (w0 * pz[tris[:, 0]] + w1 * pz[tris[:, 1]] + w2 * pz[tris[:, 2]]).astype(int).clip(0, H2 - 1)
        order = np.argsort(-fy)              # high first, low last -> lowest wins
        sx, sz, oy = sx[order], sz[order], fy[order]
        better = oy < depth[sz, sx]
        img[sz[better], sx[better]] = fc[order][better]
        depth[sz[better], sx[better]] = oy[better]
    # Fill pin-holes from neighbours, then shrink 2x.
    empty = ~np.isfinite(depth)
    for dy, dx in ((0, 1), (1, 0), (0, -1), (-1, 0)):
        nb = np.roll(np.roll(img, dy, 0), dx, 1)
        nbf = np.roll(np.roll(~empty, dy, 0), dx, 1)
        fill = empty & nbf
        img[fill] = nb[fill]; empty &= ~fill
    img = img.reshape(H, ss, W, ss, 3).mean((1, 3))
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
    global MESH_POINT_BUDGET
    ap = argparse.ArgumentParser(description="Turn a raw cave scan into a game-ready cave.")
    ap.add_argument("input", type=Path, help="scan file: .las .laz .e57 .ply, a mesh (.glb .obj .stl), or text (.txt .xyz .pts)")
    ap.add_argument("--id", required=True, help="short folder name, e.g. mescla")
    ap.add_argument("--name", required=True, help="name shown in the game menu")
    ap.add_argument("--credit", required=True, help="who made the scan (shown in game)")
    ap.add_argument("--license", required=True, help='e.g. "CC BY 4.0"')
    ap.add_argument("--source-url", default="", help="where the scan came from")
    ap.add_argument("--up", choices=["z", "y"], default="z", help="which axis is up in the scan (usually z)")
    ap.add_argument("--voxel", type=float, default=None, help="thinning size in metres (default: automatic)")
    ap.add_argument("--caves-root", type=Path, default=DEFAULT_CAVES_ROOT)
    ap.add_argument("--point-budget", type=int, default=None,
                    help="max points to surface (default %d). Lower = smaller file, fewer triangles to draw" % MESH_POINT_BUDGET)
    ap.add_argument("--reuse-master", action="store_true",
                    help="skip cleaning and start from the saved master cloud (for re-runs)")
    a = ap.parse_args()
    if a.point_budget:
        MESH_POINT_BUDGET = a.point_budget

    cave_dir = a.caves_root / a.id
    raw = prepare_input(copy_raw(a.input, cave_dir))
    build_cave(raw, cave_dir, a)


def build_cave(raw: Path, cave_dir: Path, a):
    """Everything after the input is ready: clean, surface, model, picture, start spot, cave.json.
    a has id, name, credit, license, source_url, up, voxel and reuse_master."""
    t0 = time.time()
    (cave_dir / "game").mkdir(parents=True, exist_ok=True)
    xyz, rgb, info = pdal_clean(raw, cave_dir / "master" / "cave.copc.laz", a.voxel, a.reuse_master)
    chunks, spacing, stats = build_chunks(xyz, rgb)
    del xyz, rgb
    if not chunks:
        raise SystemExit("no surface could be built from these points")
    progress("model", 0, 0)

    final = cave_dir / "game" / "cave.glb"
    ranges = write_glb_chunks(final, chunks, a.up)
    log(f"game model: {final} ({final.stat().st_size/1e6:.1f} MB, {len(chunks)} chunks, "
        f"{stats['lod0']:,} full-detail triangles)")

    # A light whole-cave mesh (quarter detail) for the thumbnail and choosing the start spot.
    vs, cs, ts, base = [], [], [], 0
    for ch in chunks:
        V, N, C, T = ch["lods"][1]
        vs.append(to_game_axes(V, a.up)); cs.append(C); ts.append(T + base); base += len(V)
    gv, gc, tris = np.vstack(vs), np.vstack(cs), np.vstack(ts)
    make_thumbnail(cave_dir / "thumb.png", gv, gc, tris)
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
        "triangle_count": int(stats["lod0"]),            # full detail, whole cave
        "triangle_count_all_lods": int(stats["all"]),
        "chunk_count": len(chunks),
        "lod_ranges": ranges,                            # per chunk: [full-detail until, quarter until] metres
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
                     "colour": info["colour_source"], "up_axis": a.up,
                     "seconds": round(time.time() - t0)},
    }
    (cave_dir / "cave.json").write_text(json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8")
    log(f"done in {time.time()-t0:.0f} s -> {cave_dir}")


if __name__ == "__main__":
    main()
