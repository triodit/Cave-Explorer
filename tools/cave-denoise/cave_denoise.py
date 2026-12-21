"""cave-denoise: automatic noise removal for SLAM cave scans (LAS/LAZ).

It only removes points. Every point that is kept is written back exactly as it was: same
coordinates, same attributes, same order. Nothing is thinned, moved or smoothed. The file is
read in pieces, so the cloud can be much bigger than the computer's memory.

Filters
  reach    drop points further than --reach metres from the walked path
  surface  find the parts of the path that were outdoors and drop what belongs to them,
           except --mouth metres around each entrance
  islands  drop clumps that do not connect to the cave in a grid of --cube metre cubes
  specks   (off unless asked for) drop small clumps floating in the air, up to --specks metres big

reach and surface need the walked path (trajectory). Without one, only islands and specks run.
The cloud must be in metres with Z pointing up.

SPDX-License-Identifier: MIT
Copyright (c) 2026 Cave Explorer contributors
"""
import argparse
import copy
import os
import sys
import time
from pathlib import Path

import laspy
import numpy as np
from scipy import ndimage
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components
from scipy.spatial import cKDTree

VERSION = "1.0"
REASONS = {1: "reach", 2: "surface", 3: "islands", 4: "specks"}


class Problem(Exception):
    """Something the user can fix; shown without a traceback."""


# ---------------------------------------------------------------- helpers

def path_samples(T, step=1.0):
    """The walked path as one point per metre walked, plus the distance walked at each."""
    s = np.cumsum(np.r_[0, np.linalg.norm(np.diff(T, axis=0), axis=1)])
    idx = np.searchsorted(s, np.arange(0, s[-1], step))
    return T[idx], s[idx]


def upward_looks(n=256):
    k = np.arange(n) + 0.5
    phi = np.arccos(1 - 2 * k / n)
    th = np.pi * (1 + 5 ** 0.5) * k
    d = np.c_[np.cos(th) * np.sin(phi), np.sin(th) * np.sin(phi), np.cos(phi)]
    return d[d[:, 2] > 0.5]


class Grid:
    """Counts points per cube. Only cubes that hold points take memory."""

    def __init__(self, lo, hi, cube, cap=None):
        self.lo, self.cube, self.cap = lo, cube, cap
        self.shape = np.ceil((hi - lo) / cube).astype(np.int64) + 2
        self.parts, self.waiting = [], 0
        self.keys = np.zeros(0, np.int64)
        self.n = np.zeros(0, np.int64)

    def flat(self, P):
        ijk = ((P - self.lo) / self.cube).astype(np.int64)
        np.clip(ijk, 0, self.shape - 1, out=ijk)
        return np.ravel_multi_index(ijk.T, self.shape)

    def add(self, P):
        if len(P):
            u, n = np.unique(self.flat(P), return_counts=True)
            self.parts.append((u, n))
            self.waiting += len(u)
            if self.waiting > 20_000_000:
                self.merge()

    def merge(self):
        if not self.parts:
            return
        k = np.concatenate([self.keys] + [p[0] for p in self.parts])
        n = np.concatenate([self.n] + [p[1] for p in self.parts])
        self.parts, self.waiting = [], 0
        o = np.argsort(k, kind="stable")
        k, n = k[o], n[o]
        first = np.flatnonzero(np.r_[True, k[1:] != k[:-1]])
        self.keys, self.n = k[first], np.add.reduceat(n, first)
        if self.cap:
            np.minimum(self.n, self.cap, out=self.n)

    def solid(self, at_least):
        return self.keys[self.n >= at_least], self.n[self.n >= at_least]

    def clumps(self, keys):
        """Label cubes that touch (faces, edges or corners)."""
        sx, sy, sz = (int(v) for v in self.shape)
        rows, cols = [], []
        for dx, dy, dz in [(a, b, c) for a in (-1, 0, 1) for b in (-1, 0, 1) for c in (-1, 0, 1)
                           if (a, b, c) > (0, 0, 0)]:
            hit, at = lookup(keys, keys + (dx * sy + dy) * sz + dz)
            rows.append(np.flatnonzero(hit))
            cols.append(at[hit])
        r, c = np.concatenate(rows), np.concatenate(cols)
        return connected_components(
            coo_matrix((np.ones(len(r), np.int8), (r, c)), shape=(len(keys),) * 2), directed=False)


def lookup(keys, q):
    """For each q: is it in the sorted list keys, and where."""
    if not len(keys):
        return np.zeros(q.shape, bool), np.zeros(q.shape, np.int64)
    at = np.searchsorted(keys, q)
    np.minimum(at, len(keys) - 1, out=at)
    return keys[at] == q, at


def pieces(path, size, label):
    """Read the cloud piece by piece, showing progress."""
    with laspy.open(path) as r:
        total, done, t0 = max(r.header.point_count, 1), 0, time.time()
        for pts in r.chunk_iterator(size):
            if not len(pts):
                continue
            yield pts, np.c_[pts.x, pts.y, pts.z]
            done += len(pts)
            line = f"  {label}: {100 * done / total:3.0f}%  ({time.time() - t0:.0f} s)"
            if sys.stdout.isatty():
                print("\r" + line, end="", flush=True)
        if done != r.header.point_count:
            raise Problem(f"{path.name} looks cut off: it should hold {r.header.point_count:,} points "
                          f"but only {done:,} could be read. Copy it again.")
        print(("\r" if sys.stdout.isatty() else "") + line)


def out_header(src):
    """The original header, with everything that describes the data left as it was."""
    h = copy.deepcopy(src)
    drop = {("laszip encoded", 22204), ("copc", 1), ("copc", 1000)}   # storage details, rewritten on save
    for name in ("vlrs", "evlrs"):
        lst = getattr(h, name, None)
        if lst:
            for v in [v for v in lst if (v.user_id, v.record_id) in drop]:
                lst.remove(v)
    return h


# ---------------------------------------------------------------- the work

def find_outside(S, grid, a):
    """Which samples of the path are outdoors, judged by how many upward looks hit rock."""
    keys, _ = grid.solid(3)
    D = upward_looks()
    steps = np.arange(1.0, 40.0, a.cube / 2)
    up = np.zeros(len(S))
    for i, p in enumerate(S):
        g = ((p + D[:, None, :] * steps[None, :, None] - grid.lo) / grid.cube).astype(np.int64)
        ok = np.all((g >= 0) & (g < grid.shape), axis=2)
        np.clip(g, 0, grid.shape - 1, out=g)
        f = np.ravel_multi_index((g[..., 0], g[..., 1], g[..., 2]), grid.shape)
        up[i] = (lookup(keys, f)[0] & ok).any(1).mean()
    outside = np.convolve(up, np.ones(5) / 5, mode="same")[:len(S)] < a.sky
    # join outdoor stretches less than 10 m apart, ignore ones under 3 m, and count the ends of
    # the path as outdoors when an outdoor stretch comes within 10 m of them
    outside = ndimage.binary_closing(np.r_[False, outside, False], np.ones(11))[1:-1]
    runs, nr = ndimage.label(outside)
    for r in range(1, nr + 1):
        ii = np.flatnonzero(runs == r)
        if len(ii) < 3:
            outside[ii] = False
    on = np.flatnonzero(outside)
    if len(on):
        if on[0] <= 10:
            outside[:on[0]] = True
        if on[-1] >= len(S) - 11:
            outside[on[-1]:] = True
    edge = np.flatnonzero(np.diff(outside.astype(int)) != 0)
    mouths = np.unique(np.r_[edge, edge + 1]).astype(np.int64)
    return outside, mouths[~outside[mouths]]


def clean(a, say):
    t0 = time.time()
    with laspy.open(a.scan) as r:
        header = r.header
        total = header.point_count
        lo, hi = np.array(header.mins), np.array(header.maxs)
    if not total:
        raise Problem("The scan file holds no points.")
    say(f"Scan: {a.scan.name}, {total:,} points")

    S = tree = None
    if a.trajectory:
        t = laspy.read(a.trajectory)
        T = np.c_[t.x, t.y, t.z]
        if len(T) < 2:
            raise Problem("The trajectory file holds no path.")
        gap = np.linalg.norm(np.diff(T, axis=0), axis=1).max()
        S, dist = path_samples(T)
        if not len(S):
            raise Problem("The trajectory file holds no path.")
        tree = cKDTree(S)
        say(f"Walked path: {a.trajectory.name}, {dist[-1]:.0f} m")
        if gap > 5:
            say(f"  NOTE: the path jumps {gap:.0f} m between two points. Its points must be in walking order.")
        if a.reach:
            lo, hi = S.min(0) - a.reach, S.max(0) + a.reach
        else:
            lo, hi = np.minimum(lo, S.min(0)), np.maximum(hi, S.max(0))
    else:
        say("No walked path given: the reach and surface filters are skipped.")
    lo, hi = lo - 1, hi + 1
    use_reach, use_surface = bool(tree and a.reach), bool(tree and a.mouth is not None)

    outside, mouths, mouth_tree = np.zeros(0, bool), np.zeros(0, int), None
    if tree:
        grid = Grid(lo, hi, a.cube)
        near = 0
        for _, P in pieces(a.scan, a.piece, "1 of 3, reading"):
            if use_reach:
                P = P[tree.query(P, workers=-1)[0] <= a.reach]
            near += len(P)
            grid.add(P)
        grid.merge()
        if near < 0.5 * total and not a.force:
            raise Problem(f"Only {100 * near / total:.0f}% of the points are within {a.reach:g} m of the walked path.\n"
                          "The path probably belongs to another scan, or was exported in other coordinates.\n"
                          "If it is right, use a larger --reach, or add --force.")
        if use_surface:
            outside, mouths = find_outside(S, grid, a)
            if len(mouths):
                mouth_tree = cKDTree(S[mouths])
            say(f"  Outdoors: {outside.sum()} m of {len(S)} m walked. "
                + ("Entrances at " + ", ".join(f"{dist[m]:.0f} m" for m in mouths) + " along the path."
                   if len(mouths) else "No entrances found."))
            if outside.mean() > 0.25:
                say("  WARNING: more than a quarter of the path looks outdoors. Very high chambers can be\n"
                    "  mistaken for open sky. Check the removed points; raise --reach or use --no-surface.")
        del grid

    def why_ab(P):
        """0 = keep so far, 1 = reach, 2 = surface."""
        why = np.zeros(len(P), np.uint8)
        if not tree:
            return why
        d, j = tree.query(P, workers=-1)
        if outside.any():
            out = outside[j]
            if mouth_tree is not None and out.any():
                o = np.flatnonzero(out)
                out[o[mouth_tree.query(P[o], workers=-1)[0] <= a.mouth]] = False
            why[out] = 2
        if use_reach:
            why[d > a.reach] = 1
        return why

    # which cubes hold the cave, and which hold only floating clumps
    big = Grid(lo, hi, a.cube, cap=65535) if a.islands else None
    fine = Grid(lo, hi, a.speck_gap) if a.specks else None
    good = bad = None
    if big or fine:
        for _, P in pieces(a.scan, a.piece, "2 of 3, finding floating clumps"):
            P = P[why_ab(P) == 0]
            for g in (big, fine):
                if g:
                    g.add(P)
        for g in (big, fine):
            if g:
                g.merge()
                if not len(g.keys):
                    raise Problem("The reach and surface filters would remove every point. Nothing was written.")
        if big:
            keys, n = big.solid(2)
            if not len(keys):
                raise Problem("The cloud is too sparse for the island filter. Use --no-islands or a larger --cube.")
            nc, lab = big.clumps(keys)
            size = np.bincount(lab, weights=n)
            keep = size >= a.min_island * size.sum()
            keep[np.argmax(size)] = True
            good = keys[keep[lab]]
            say(f"  Islands: {nc:,} separate clumps, {keep.sum()} kept")
        if fine:
            keys = fine.keys
            nc, lab = fine.clumps(keys)
            ijk = np.c_[np.unravel_index(keys, fine.shape)]
            o = np.argsort(lab, kind="stable")
            first = np.flatnonzero(np.r_[True, np.diff(lab[o]) != 0])
            extent = (np.maximum.reduceat(ijk[o], first) - np.minimum.reduceat(ijk[o], first) + 1).max(1) * a.speck_gap
            small = extent <= a.specks + 1e-9
            small[np.argmax(np.bincount(lab))] = False
            bad = keys[small[lab]]
            say(f"  Specks: {small.sum():,} small floating clumps found")

    # write
    a.out.parent.mkdir(parents=True, exist_ok=True)
    targets = [a.out] + ([a.removed] if a.removed else [])
    temp = [p.with_name(p.stem + ".unfinished" + p.suffix) for p in targets]
    count = np.zeros(5, np.int64)
    writers = []
    try:
        for p in temp:
            writers.append(laspy.open(p, mode="w", header=out_header(header),
                                      do_compress=p.suffix.lower() == ".laz"))
        for pts, P in pieces(a.scan, a.piece, "3 of 3, writing"):
            why = why_ab(P)
            if good is not None:
                f = big.flat(P)
                why[(why == 0) & ~lookup(good, f)[0]] = 3
            if bad is not None:
                f = fine.flat(P)
                why[(why == 0) & lookup(bad, f)[0]] = 4
            count += np.bincount(why, minlength=5)
            k = why == 0
            if k.any():
                writers[0].write_points(pts[k])
            if a.removed and not k.all():
                gone = pts[~k]
                gone.user_data = why[~k]
                writers[1].write_points(gone)
        for w in writers:
            w.close()
        writers = []
        with laspy.open(temp[0]) as r:
            if r.header.point_count != count[0]:
                raise Problem("The written file does not hold the expected number of points.")
        for p, q in zip(temp, targets):
            os.replace(p, q)
    except BaseException:
        for w in writers:
            try:
                w.close()
            except Exception:
                pass
        for p in temp:
            p.unlink(missing_ok=True)
        raise

    gone = total - count[0]
    say("")
    say(f"Points before:  {total:>15,}")
    for i, name in REASONS.items():
        used = {1: use_reach, 2: use_surface, 3: a.islands, 4: bool(a.specks)}[i]
        say(f"  {name + ':':<13} {-count[i]:>15,}" if used else f"  {name + ':':<13} {'not used':>15}")
    say(f"Points kept:    {count[0]:>15,}")
    say(f"Removed:        {100 * gone / total:>14.2f}%")
    say(f"Time:           {time.time() - t0:>12.0f} s")
    say("")
    say(f"Cleaned cloud:  {a.out}")
    if a.removed:
        say(f"Removed points: {a.removed}")
        say("  (User Data says why: 1 reach, 2 surface, 3 islands, 4 specks)")


# ---------------------------------------------------------------- command line

def is_path_file(p):
    return any(w in p.stem.lower() for w in ("traj", "path"))


def pick_files(files):
    """Work out which file is the scan and which is the walked path, in any order."""
    for f in files:
        if not f.is_file():
            raise Problem(f"File not found: {f}")
        if f.suffix.lower() not in (".laz", ".las"):
            raise Problem(f"{f.name} is not a .laz or .las file.")
    if len(files) > 2:
        raise Problem("Give one scan and, if you have it, one trajectory. Not more than two files.")
    if len(files) == 2:
        named = [is_path_file(f) for f in files]
        if named[0] != named[1]:
            path = files[named.index(True)]
        else:
            path = min(files, key=lambda f: f.stat().st_size)
        return [f for f in files if f is not path][0], path
    scan = files[0]
    if scan.stem.lower().startswith("trajectory"):
        raise Problem(f"{scan.name} looks like the trajectory. Give the scan as well.")
    for ext in (".laz", ".las"):
        beside = scan.with_name("TRAJECTORY_" + scan.stem + ext)
        if beside.is_file():
            return scan, beside
    return scan, None


def free_name(base, suffix, ends):
    """A name whose cleaned, removed and report files do not exist yet."""
    n = 1
    while True:
        stem = base.name + ("" if n == 1 else f"_{n}")
        if not any(base.with_name(stem + e).exists() for e in (suffix, *ends)):
            return base.with_name(stem + suffix)
        n += 1


def main():
    for s in (sys.stdout, sys.stderr):
        s.reconfigure(errors="replace")
    ap = argparse.ArgumentParser(prog="cave-denoise", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="*", type=Path, metavar="FILE", help="the scan, and optionally its trajectory")
    ap.add_argument("-o", "--out", type=Path, help="name of the cleaned file (default: SCAN_clean.laz beside the scan)")
    ap.add_argument("--removed", action="store_true", help="also save the removed points, as ..._removed.laz")
    ap.add_argument("--reach", type=float, default=25.0, metavar="M", help="keep points within this distance of the path (default 25)")
    ap.add_argument("--no-reach", action="store_true", help="switch the reach filter off")
    ap.add_argument("--mouth", type=float, default=12.0, metavar="M", help="radius kept around each entrance (default 12)")
    ap.add_argument("--sky", type=float, default=0.35, metavar="SHARE", help="a spot is outdoors when fewer than this share of upward looks hit rock (default 0.35)")
    ap.add_argument("--no-surface", action="store_true", help="switch the surface filter off")
    ap.add_argument("--cube", type=float, default=0.5, metavar="M", help="cube size for the islands filter (default 0.5)")
    ap.add_argument("--min-island", type=float, default=0.5, metavar="PERCENT", help="keep a separate clump if it holds at least this percentage of the points (default 0.5)")
    ap.add_argument("--no-islands", action="store_true", help="switch the islands filter off")
    ap.add_argument("--specks", type=float, default=0.0, metavar="M", help="also remove floating clumps up to this size, for example 0.3 (default: off)")
    ap.add_argument("--speck-gap", type=float, default=0.1, metavar="M", help="cube size for the specks filter (default 0.1)")
    ap.add_argument("--piece", type=int, default=5_000_000, metavar="POINTS", help="points held in memory at a time (default 5000000)")
    ap.add_argument("--force", action="store_true", help="go on even if the path does not seem to fit the scan")
    ap.add_argument("--overwrite", action="store_true", help="replace the file named with --out if it exists")
    ap.add_argument("--version", action="version", version=f"cave-denoise {VERSION}")
    a = ap.parse_args()
    if not a.files:
        ap.print_help()
        return 2
    if min(a.reach, a.cube, a.speck_gap, a.piece) <= 0 or min(a.mouth, a.specks, a.min_island) < 0:
        ap.error("sizes must be larger than zero")

    a.scan, a.trajectory = pick_files([f.resolve() for f in a.files])
    if a.no_reach:
        a.reach = None
    if a.no_surface:
        a.mouth = None
    a.islands = not a.no_islands
    a.min_island /= 100
    ends = ("_removed.laz", "_report.txt")
    if a.out:
        a.out = a.out.resolve()
        if a.out.suffix.lower() not in (".laz", ".las"):
            raise Problem("The --out name must end in .laz or .las")
        if a.out in (a.scan, a.trajectory):
            raise Problem("The cleaned file must not replace an original.")
        clash = [p for p in (a.out, *(a.out.with_name(a.out.stem + e) for e in ends)) if p.exists()]
        if clash and not a.overwrite:
            raise Problem(f"{clash[0].name} already exists. Choose another name or add --overwrite.")
    else:
        a.out = free_name(a.scan.with_name(a.scan.stem + "_clean"), a.scan.suffix, ends)
    a.removed = a.out.with_name(a.out.stem + ends[0]) if a.removed else None

    lines = []

    def say(s):
        print(s, flush=True)
        lines.append(s)

    say(f"cave-denoise {VERSION}")
    say("Settings: " + ", ".join([
        f"reach {a.reach:g} m" if a.reach else "reach off",
        f"mouth {a.mouth:g} m, sky {a.sky:g}" if a.mouth is not None else "surface off",
        f"cube {a.cube:g} m, min-island {a.min_island * 100:g}%" if a.islands else "islands off",
        f"specks {a.specks:g} m, speck-gap {a.speck_gap:g} m" if a.specks else "specks off"]))
    clean(a, say)
    a.out.with_name(a.out.stem + ends[1]).write_text("\n".join(lines) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Problem as e:
        print(f"\nSTOPPED: {e}", file=sys.stderr)
        sys.exit(1)
    except KeyboardInterrupt:
        print("\nStopped. No cleaned file was written.", file=sys.stderr)
        sys.exit(1)
    except MemoryError:
        print("\nSTOPPED: not enough memory. Close other programs or add --piece 1000000", file=sys.stderr)
        sys.exit(1)
    except OSError as e:
        print(f"\nSTOPPED: {e}", file=sys.stderr)
        sys.exit(1)
