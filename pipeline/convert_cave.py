"""
convert_cave.py - the converter behind Cave Level Creator: one scan file in, one game-ready cave folder out.

Cave Level Creator starts this in the background and shows its progress. It runs the normal
pipeline steps (process_cave.py, tile_cave.py, tiles_to_gpu.gd) and differs from running them by hand in this:

  * nothing is written next to the scan, and the scan is not copied into the cave folder;
  * what happens is written to <project>/build/status.json (and build.log), for the program to show;
  * steps that finished are kept, so a cancelled or failed build carries on where it can;
  * it stops by itself when the PC is about to run out of memory, or when the program that started it is gone;
  * only what the game needs stays in <project>/game (tiles.json + tiles.bin, as in a .cave file).

    python convert_cave.py SCAN --project FOLDER --id ID --name NAME --credit WHO --license TEXT --godot GODOT.EXE

status.json: {"state": "working" | "done" | "failed", "stage", "done", "total", "error", "hint", "peak_gb", ...}
"""
import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
_env = Path(sys.executable).resolve().parent
_bin = _env / "Library" / "bin"
os.environ["PATH"] = os.pathsep.join([str(_bin), str(_env), os.environ.get("PATH", "")])
if _bin.is_dir():
    os.add_dll_directory(str(_bin))
    for _var, _dir in (("PROJ_DATA", "proj"), ("PROJ_LIB", "proj"), ("GDAL_DATA", "gdal")):
        if (_env / "Library" / "share" / _dir).is_dir():
            os.environ[_var] = str(_env / "Library" / "share" / _dir)
sys.path.insert(0, str(HERE))

import argparse      # noqa: E402
import json          # noqa: E402
import re            # noqa: E402
import shutil        # noqa: E402
import subprocess    # noqa: E402
import threading     # noqa: E402
import time          # noqa: E402
import traceback     # noqa: E402

MIN_POINTS = 2000
LOW_MEMORY = 1.2e9           # stop when the PC has less than this left, before Windows grinds to a halt


class Problem(Exception):
    """Something the user can understand and act on."""

    def __init__(self, error, hint=""):
        super().__init__(error)
        self.error, self.hint = error, hint


class Status:
    def __init__(self, folder: Path):
        self.path = folder / "status.json"
        self.d = {"state": "working", "stage": "start", "done": 0, "total": 0, "error": "", "hint": "",
                  "started": time.time(), "peak_gb": 0.0, "pid": os.getpid()}
        self.lock = threading.Lock()
        self.last = ""

    def set(self, **kw):
        with self.lock:
            self.d.update(kw)
            text = json.dumps(self.d)
            if text == self.last:
                return
            self.last = text
            tmp = self.path.with_suffix(".tmp")
            tmp.write_text(text, encoding="utf-8")
            for _ in range(50):            # the program may just be reading it
                try:
                    os.replace(tmp, self.path)
                    return
                except PermissionError:
                    time.sleep(0.02)


def kill_tree():
    """End this process and everything it started."""
    import psutil
    me = psutil.Process()
    for p in me.children(recursive=True):
        try:
            p.kill()
        except psutil.Error:
            pass
    os._exit(3)


def watch(status: Status, parent: int, low_memory: float):
    """Background thread: memory in use, and is the program that started us still there?"""
    import psutil
    me = psutil.Process()
    try:
        boss = psutil.Process(parent) if parent else None
    except psutil.Error:
        boss = None
        kill_tree()
    low = 0
    while True:
        used = 0
        for p in [me] + me.children(recursive=True):
            try:
                used += p.memory_info().rss
            except psutil.Error:
                pass
        if used / 1e9 > status.d["peak_gb"] + 0.05:
            status.set(peak_gb=round(used / 1e9, 2))
        low = low + 1 if psutil.virtual_memory().available < low_memory else 0
        if low >= 3:
            status.set(state="failed", error="This PC is running out of memory, so the build was stopped.",
                       hint="Close other programs and continue the build. If it stops again, the scan is too big for "
                            "this PC: thin it out first (for example in CloudCompare), or use a PC with more memory.")
            print("stopped: low memory", flush=True)
            kill_tree()
        if boss is not None and not boss.is_running():
            print("stopped: the program was closed", flush=True)
            kill_tree()
        time.sleep(0.7)


def check_scan(scan: Path):
    if not scan.is_file():
        raise Problem("The scan file is not there any more.", f"It was here: {scan}")
    if scan.stat().st_size == 0:
        raise Problem("The scan file is empty.", "Copy or download it again.")
    if scan.suffix.lower() in (".las", ".laz"):
        with open(scan, "rb") as f:
            head = f.read(4)
        if head != b"LASF":
            raise Problem("This is not a LAS or LAZ file, although its name says so.",
                          "It may be damaged or not completely downloaded. Export or download it again.")


def check_laz(scan: Path):
    """Unpack a .laz once with another reader. PDAL does not notice damage inside the file: it goes on with
    wrong points, or crashes. This reader stops where the data makes no sense."""
    import laspy
    t = time.time()
    n = 0
    try:
        f = laspy.open(scan)
    except Exception as e:                      # unusual, but PDAL may be able to read it
        print(f"not checked for damage: {e}", flush=True)
        return
    with f:
        want = f.header.point_count
        try:
            for part in f.chunk_iterator(1_000_000):
                n += len(part)
        except Exception as e:
            if "support" in str(e).lower():     # a kind of .laz this reader does not know
                print(f"not checked for damage: {e}", flush=True)
                return
            print(f"unpacking stopped after {n:,} of {want:,} points: {e}", flush=True)
            n = -1
    if n != want:
        raise Problem("The scan file is damaged: not all of its points can be read.",
                      "Copy or download it again, or export it again from the program it came from.")
    print(f"unpacked without damage: {n:,} points ({time.time() - t:.0f} s)", flush=True)


def marker(scan: Path, a) -> dict:
    """What the cleaned copy was made from. It is only used again for the same scan and settings."""
    s = scan.stat()
    return {"size": s.st_size, "mtime": int(s.st_mtime), "voxel": a.voxel}


def run_gpu(godot: Path, project: Path, status: Status):
    p = subprocess.Popen([str(godot), "--headless", "--script", str(HERE / "tiles_to_gpu.gd"), "--", str(project)],
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace",
                         creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0), cwd=str(HERE))
    for line in p.stdout:
        print(line.rstrip(), flush=True)
        m = re.match(r"\s*(\d+) / (\d+) levels", line)
        if m:
            status.set(stage="textures", done=int(m[1]), total=int(m[2]))
    if p.wait() != 0 or not (project / "game" / "tiles.gpu.json").exists():
        raise RuntimeError(f"tiles_to_gpu.gd ended with code {p.returncode}")


def convert(a, project: Path, build: Path, status: Status):
    check_scan(a.scan)
    status.set(stage="read")
    import process_cave as pc
    import tile_cave as tc

    game = project / "game"
    done_mark = build / "cleaned.json"          # says which scan master/cave.copc.laz was made from
    model_mark = build / "model.json"           # ... and that game/cave.glb is complete
    want = marker(a.scan, a)
    settings = {**want, "up": a.up, "budget": a.point_budget}

    def read_mark(f):
        try:
            return json.loads(f.read_text())
        except (OSError, ValueError):
            return None

    def on_progress(stage, done, total):
        if stage == "surface" and total == 0:   # cleaning is finished and saved
            done_mark.write_text(json.dumps(want))
        status.set(stage=stage, done=done, total=total)
    pc.progress = tc.progress = on_progress

    if read_mark(model_mark) == settings and (game / "cave.glb").exists() and (project / "cave.json").exists():
        print("the 3D surface is already built, carrying on with the detail levels", flush=True)
    else:
        model_mark.unlink(missing_ok=True)
        shutil.rmtree(build / "jobs", ignore_errors=True)
        a.reuse_master = read_mark(done_mark) == want and (project / "master" / "cave.copc.laz").exists()
        if not a.reuse_master:
            done_mark.unlink(missing_ok=True)
            if a.scan.suffix.lower() == ".laz":
                check_laz(a.scan)
        # formats that need converting first are converted inside the project, never beside the user's file
        raw = a.scan
        if raw.suffix.lower() not in pc.POINT_FORMATS:
            raw = build / ("scan" + raw.suffix.lower())
            if a.scan.suffix.lower() in (".obj", ".gltf"):
                raise Problem(f"{a.scan.suffix} models keep their colours in other files, which cannot be read here.",
                              "Export the scan as .las, .laz, .e57, .ply or .glb.")
            shutil.copyfile(a.scan, raw)
        try:
            raw = pc.prepare_input(raw)
        except Problem:
            raise
        except Exception as e:
            traceback.print_exc()
            raise Problem("The scan could not be read.", "The file may be damaged, or in an unusual form of this format. "
                          "Export it again, best as .las or .laz.") from e
        real_clean = pc.pdal_clean

        def clean(src, master, voxel, reuse):
            try:
                if reuse:                       # its "newer than the scan" test: we compared size and time already
                    os.utime(master)
                r = real_clean(src, master, voxel, reuse)
            except MemoryError:
                raise
            except RuntimeError as e:
                traceback.print_exc()
                if "bad_alloc" in str(e) or "memory" in str(e).lower():
                    raise MemoryError from e
                raise Problem("The scan could not be read to the end.",
                              "The file is probably damaged or not completely downloaded. Copy, download or export it again.") from e
            n = len(r[0])
            if n < MIN_POINTS:
                raise Problem(f"There are only {n:,} usable points in this scan. That is too few to make a cave from.",
                              "Check that you picked the right file, and that its size is in metres.")
            return r
        pc.pdal_clean = clean
        if a.point_budget:
            pc.MESH_POINT_BUDGET = a.point_budget
        # PDAL cannot write to a path with letters like é in it, so work with paths relative to the project
        pc.build_cave(raw, Path("."), a)
        model_mark.write_text(json.dumps(settings))
        for f in build.glob("scan*"):
            f.unlink()

    # detail levels: one job per tile, finished ones are kept
    status.set(stage="tiles", done=0, total=0)
    import psutil
    free_gb = psutil.virtual_memory().available / 1e9
    workers = max(1, min((os.cpu_count() or 4) // 2, int(free_gb // 3)))
    # tile_cave.py finds a cave as <root>/<id>; the project folder may have another name than the id
    tc.build(project.name, project.parent, build / "jobs", workers, True, True, 82)

    status.set(stage="textures", done=0, total=0)
    run_gpu(a.godot, project, status)

    # keep what a .cave file holds, drop the in-between files
    status.set(stage="finish", done=0, total=0)
    meta = json.loads((project / "cave.json").read_text(encoding="utf-8"))
    for k in ("model", "lod_ranges"):
        meta.pop(k, None)
    meta["format"] = "tiles-v1"
    os.replace(game / "tiles.gpu.bin", game / "tiles.bin")
    os.replace(game / "tiles.gpu.json", game / "tiles.json")
    meta["download_bytes"] = (game / "tiles.bin").stat().st_size
    meta["version"] = 1
    tmp = project / "cave.json.tmp"
    tmp.write_text(json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, project / "cave.json")
    (game / "cave.glb").unlink(missing_ok=True)
    model_mark.unlink(missing_ok=True)
    shutil.rmtree(build / "jobs", ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description="Turn a cave scan into a cave folder for Cave Level Creator.")
    ap.add_argument("scan", type=Path)
    ap.add_argument("--project", type=Path, required=True)
    ap.add_argument("--id", required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--credit", default="")
    ap.add_argument("--license", default="")
    ap.add_argument("--source-url", default="")
    ap.add_argument("--up", choices=["z", "y"], default="z")
    ap.add_argument("--voxel", type=float, default=None)
    ap.add_argument("--point-budget", type=int, default=None)
    ap.add_argument("--godot", type=Path, required=True, help="Godot editor program (it has the texture compressor)")
    ap.add_argument("--parent", type=int, default=0, help="stop when this process is gone")
    ap.add_argument("--low-memory", type=float, default=LOW_MEMORY, help="bytes; for testing")
    a = ap.parse_args()

    project = a.project.resolve()
    a.scan, a.godot = a.scan.resolve(), a.godot.resolve()
    build = project / "build"
    build.mkdir(parents=True, exist_ok=True)
    os.chdir(project)
    logf = open(build / "build.log", "a", encoding="utf-8", buffering=1)
    os.dup2(logf.fileno(), 1)                   # also what PDAL, Open3D and the workers print
    os.dup2(logf.fileno(), 2)
    sys.stdout = sys.stderr = logf
    print(f"\n==== {time.strftime('%Y-%m-%d %H:%M:%S')} {a.scan.name}", flush=True)
    status = Status(build)
    status.set()
    import psutil
    try:
        psutil.Process().nice(psutil.BELOW_NORMAL_PRIORITY_CLASS)      # the PC stays usable meanwhile
    except (AttributeError, psutil.Error):
        pass
    threading.Thread(target=watch, args=(status, a.parent, a.low_memory), daemon=True).start()
    try:
        convert(a, project, build, status)
    except Problem as e:
        print(f"problem: {e.error} {e.hint}", flush=True)
        status.set(state="failed", error=e.error, hint=e.hint)
        sys.exit(1)
    except MemoryError:
        traceback.print_exc()
        status.set(state="failed", error="This PC does not have enough memory for this scan.",
                   hint="Close other programs and try again, thin the scan out first, or use a PC with more memory.")
        sys.exit(1)
    except (Exception, SystemExit) as e:
        traceback.print_exc()
        full = isinstance(e, OSError) and e.errno == 28
        status.set(state="failed",
                   error="The disk is full." if full else "The build stopped because of an unexpected problem.",
                   hint="Free some space, then continue the build." if full else f"{type(e).__name__}: {str(e)[:300]}")
        sys.exit(1)
    print(f"done in {time.time() - status.d['started']:.0f} s, most memory used {status.d['peak_gb']} GB", flush=True)
    status.set(state="done", stage="done", seconds=round(time.time() - status.d["started"]))


if __name__ == "__main__":
    main()
