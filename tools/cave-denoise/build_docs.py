"""Used by build.ps1: turns README.md into the PDF's HTML page and collects third-party licences."""
import sys
from importlib import metadata
from pathlib import Path

import markdown

here, out = Path(__file__).parent, Path(sys.argv[1])
css = """@page{size:A4;margin:18mm 17mm} body{font:10.5pt/1.45 'Segoe UI',sans-serif;color:#1c2126}
h1{font-size:22pt;margin:0 0 8pt} h2{font-size:14.5pt;margin:20pt 0 6pt;border-bottom:1px solid #ccd;padding-bottom:3pt}
h2,h3{break-after:avoid} table{border-collapse:collapse;width:100%;margin:8pt 0} tr,pre{break-inside:avoid}
td,th{border:1px solid #ccd;padding:4pt 7pt;text-align:left;vertical-align:top} th{background:#eef1f5}
code{font:9.5pt Consolas,monospace;background:#f1f3f6;padding:0 2pt} td:first-child code{white-space:nowrap}
pre{background:#f1f3f6;padding:7pt 9pt} li{margin:2.5pt 0} a{color:#1b5fa8}"""
body = markdown.markdown((here / "README.md").read_text(encoding="utf-8"),
                         extensions=["tables", "fenced_code", "sane_lists"])
(out / "guide.html").write_text("<!doctype html><html lang=en><meta charset=utf-8><title>cave-denoise guide</title>"
                                f"<style>{css}</style>{body}</html>", encoding="utf-8")

LINE = "=" * 78
parts = ["cave-denoise.exe contains the following software. Their licences follow.\n"]
for name in ("numpy", "scipy", "laspy", "lazrs", "pyinstaller"):
    d = metadata.distribution(name)
    lic = d.metadata.get("License-Expression") or (d.metadata.get("License") or "see below").splitlines()[0]
    parts.append(f"\n{LINE}\n{name} {d.version}\nLicence: {lic}\n{LINE}\n")
    found = [f for f in d.files or [] if any(w in f.name.upper() for w in ("LICENSE", "LICENCE", "COPYING"))
             and f.suffix.lower() not in (".py", ".pyc")]
    for f in found:
        parts.append(f"--- {f}\n" + f.locate().read_text(encoding="utf-8", errors="replace"))
    if not found:
        print("NOTE: no licence file inside the package:", name)
base = Path(sys.base_prefix)
py = next((p for p in (base / "LICENSE.txt", base / "LICENSE_PYTHON.txt", base / "Lib" / "LICENSE.txt")
           if p.exists()), None)
parts.append(f"\n{LINE}\nPython {sys.version.split()[0]} (PSF licence)\n{LINE}\n"
             + (py.read_text(encoding="utf-8", errors="replace") if py else "https://docs.python.org/3/license.html\n"))
(out / "THIRD-PARTY.txt").write_text("\n".join(parts), encoding="utf-8")
