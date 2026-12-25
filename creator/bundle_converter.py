"""
bundle_converter.py - gathers a small Python with PDAL and Open3D for Cave Level Creator, so its users
install nothing. It only copies files from the conda environment the pipeline runs in (pipeline/README.md);
nothing is downloaded.

    python bundle_converter.py --env C:/.../envs/cave --godot C:/.../Godot_v4.8-stable_win64.exe --to FOLDER

Needs the pefile package (to see which DLLs need which). The folder keeps conda's layout, because
convert_cave.py finds its DLLs that way:
    python.exe  DLLs/  Lib/  Library/bin/  Library/share/{proj,gdal}   Python, PDAL, Open3D
    app/        our scripts        godot/godot.exe   the Godot editor, only for its texture compressor
    licences/   the licence texts of every package something was taken from, and packages.txt
"""
import argparse
import json
import shutil
import subprocess
import sys
from pathlib import Path

import pefile

import stand_in_dll

PIPELINE = Path(__file__).resolve().parent.parent / "pipeline"
NOTICES = Path(__file__).resolve().parent / "licences"
APP = ["convert_cave.py", "process_cave.py", "tile_cave.py", "tiles_to_gpu.gd"]

# Lib without what a converter never uses
STDLIB_SKIP = {"site-packages", "test", "tests", "idlelib", "tkinter", "turtledemo", "lib2to3", "ensurepip", "pydoc_data",
               "venv", "__pycache__", "turtle.py"}
PACKAGES = ["numpy", "scipy", "PIL", "pdal", "psutil", "laspy", "lazrs", "open3d"]
SKIP_DIRS = {"__pycache__", "tests", "test", "examples", "_ml3d", "labextension", "nbextension", "resources", "include"}
SKIP_TYPES = {".pyi", ".pdb", ".lib", ".a", ".h", ".hpp", ".c", ".pxd", ".pyx"}
SKIP_FILES = {"open3d_torch_ops.dll", "open3d_tf_ops.dll"}

# Loaded while running or through forwarded names, so no import table names them. MKL picks one by the kind of processor.
LATE = ["mkl_rt.3.dll", "mkl_core.3.dll", "mkl_intel_thread.3.dll", "mkl_def.3.dll", "mkl_mc3.3.dll", "mkl_avx2.3.dll", "mkl_avx512.3.dll",
        "mkl_avx10.3.dll", "libiomp5md.dll", "libomp.dll", "libpdal_plugin_reader_e57.dll"]
RUNTIME = ["vcruntime140.dll", "vcruntime140_1.dll", "vcruntime140_threads.dll", "msvcp140.dll", "msvcp140_1.dll", "msvcp140_2.dll",
           "msvcp140_atomic_wait.dll", "msvcp140_codecvt_ids.dll", "concrt140.dll", "vcomp140.dll"]

# Open3D's plotting needs a web server and more; the converter never plots.
NO_PLOTS = '''"""Left out of this copy of Open3D: it needs plotly and dash, and the converter never draws plots."""


def _missing(*args, **kwargs):
    raise RuntimeError("plotting is not part of this copy of Open3D")


get_plotly_fig = draw_plotly = draw_plotly_server = _missing
'''


def imports(p: Path):
    pe = pefile.PE(str(p), fast_load=True)
    pe.parse_data_directories(directories=[1, 13])
    out = [e.dll.decode().lower() for k in ("DIRECTORY_ENTRY_IMPORT", "DIRECTORY_ENTRY_DELAY_IMPORT") for e in getattr(pe, k, [])]
    pe.close()
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--env", type=Path, required=True)
    ap.add_argument("--godot", type=Path, required=True)
    ap.add_argument("--to", type=Path, required=True)
    a = ap.parse_args()
    env, to = a.env.resolve(), a.to.resolve()
    if to.exists():
        sys.exit(f"{to} exists already; give a new folder")
    taken = []                                                   # files copied, relative to the environment

    def copy(rel, dest=None):
        d = to / (dest or rel)
        d.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(env / rel, d)
        taken.append(Path(rel))

    for f in (env / "Lib").rglob("*"):
        rel = f.relative_to(env / "Lib")
        if f.is_file() and not (set(rel.parts) & STDLIB_SKIP) and f.suffix not in SKIP_TYPES:
            copy(Path("Lib") / rel)
    for f in (env / "DLLs").glob("*.pyd"):
        if not f.name.startswith(("_test", "_tkinter", "_ctypes_test", "xx")):
            copy(f.relative_to(env))
    for name in ["python.exe", "python3.dll", "python312.dll", "LICENSE_PYTHON.txt"]:
        copy(name)
    sp = env / "Lib/site-packages"
    for name in PACKAGES:
        for f in (sp / name).rglob("*"):
            rel = f.relative_to(sp)
            if f.is_file() and not (set(rel.parts) & SKIP_DIRS) and f.suffix not in SKIP_TYPES and f.name not in SKIP_FILES:
                copy(f.relative_to(env))
    for f in sp.glob("open3d-*.dist-info/**/*"):                 # not from conda: its licence is here
        if f.is_file() and "licen" in str(f.relative_to(sp)).lower():
            copy(f.relative_to(env))
    (to / "Lib/site-packages/open3d/visualization/draw_plotly.py").write_text(NO_PLOTS, encoding="utf-8")

    # every DLL those need, and the ones they need
    where = {}
    for d in [env, env / "Library/bin", env / "DLLs"]:         # beside python.exe first: always found from there
        for f in d.glob("*.dll"):
            where.setdefault(f.name.lower(), f)
    where.pop("spatialite.dll", None)                            # has GPL parts; see stand_in_dll.py
    have = {p.name.lower() for p in taken}
    todo = [env / p for p in taken if p.suffix in (".dll", ".pyd", ".exe")]
    todo += [where[n] for n in LATE + RUNTIME if n in where]
    seen = set()
    while todo:
        f = todo.pop()
        n = f.name.lower()
        if n in seen or n.startswith(("api-ms-", "ucrtbase")):   # part of Windows 10 and later
            continue
        seen.add(n)
        if n not in have:
            copy(f.relative_to(env))
        todo += [where[d] for d in imports(f) if d in where]
    for d in ["proj", "gdal"]:
        for f in (env / "Library/share" / d).rglob("*"):
            if f.is_file():
                copy(f.relative_to(env))

    (to / "Library/bin/spatialite.dll").write_bytes(stand_in_dll.make())

    for f in APP:
        (to / "app").mkdir(exist_ok=True)
        shutil.copy2(PIPELINE / f, to / "app" / f)
    (to / "godot").mkdir()
    shutil.copy2(a.godot, to / "godot/godot.exe")
    (to / "godot/._sc_").write_text("")                          # keeps Godot's settings in this folder, not in the user's

    # numpy and scipy note where they were installed; that is nobody's business
    for f in sp.glob("*/__config__.py"):
        f = to / f.relative_to(env)
        if f.exists():
            s = f.read_text(encoding="utf-8")
            for p in (str(env), env.as_posix(), str(env).replace("\\", "\\\\")):
                s = s.replace(p, "env")
            f.write_text(s, encoding="utf-8")

    # start faster, also from a folder that cannot be written to
    subprocess.run([str(to / "python.exe"), "-s", "-m", "compileall", "-q", "-j", "0", "--invalidation-mode", "unchecked-hash",
                    "-s", str(to), str(to / "Lib"), str(to / "app")], check=True)

    # licences of the packages the files came from
    owner = {}
    metas = {}
    for f in (env / "conda-meta").glob("*.json"):
        m = json.loads(f.read_text(encoding="utf-8"))
        metas[m["name"]] = m
        for p in m["files"]:
            owner[p.replace("\\", "/").lower()] = m["name"]
    used = sorted({owner[p.as_posix().lower()] for p in taken if p.as_posix().lower() in owner})
    lines = ["The converter was put together from these packages (conda-forge), and Open3D 0.20 (MIT) from PyPI,",
             "and Godot 4.8 (MIT, godotengine.org/license).", ""]
    missing = []
    for n in used:
        m = metas[n]
        lines.append(f"{n} {m['version']}: {m.get('license', '?')}   {m.get('url', '')}")
        src = Path(m["link"]["source"]) / "info" / "licenses"
        if src.is_dir():
            shutil.copytree(src, to / "licences" / n, dirs_exist_ok=True)
        else:
            missing.append(n)
    (to / "licences").mkdir(exist_ok=True)
    for f in NOTICES.iterdir():
        shutil.copy2(f, to / "licences" / f.name)
    for f in (to / "Lib/site-packages").glob("open3d-*.dist-info/licenses/LICENSE*"):
        shutil.copy2(f, to / "licences" / "open3d-licence.txt")
    (to / "licences/packages.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")

    size = sum(f.stat().st_size for f in to.rglob("*") if f.is_file())
    print(f"{to}: {len(taken)} files taken from {len(used)} packages, {size / 1e6:.0f} MB")
    print("GPL-type licences to look at:", ", ".join(f"{n} ({metas[n].get('license')})" for n in used if "GPL" in str(metas[n].get("license"))))
    print("no licence text found for:", ", ".join(missing) or "none")


if __name__ == "__main__":
    main()
