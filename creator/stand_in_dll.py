"""
stand_in_dll.py - writes a very small spatialite.dll for the converter.

PDAL needs GDAL, and GDAL's DLL does not load without spatialite.dll. The one in conda-forge is built with
librttopo, which is under the GPL, and that does not go together with other parts of the converter (Intel MKL).
GDAL only calls it when it opens SQLite or GeoPackage databases, which the converter never does. So the
converter gets this stand-in: the five functions GDAL looks for, which do nothing.

    python stand_in_dll.py FILE.dll
"""
import struct
import sys
from pathlib import Path

NAMES = ["spatialite_alloc_connection", "spatialite_cleanup_ex", "spatialite_init_ex", "spatialite_shutdown", "spatialite_version"]
TEXT, RDATA = 0x1000, 0x2000                     # where the two sections go in memory
ALIGN = 0x200                                    # ... and how they are rounded in the file


def padded(b: bytes) -> bytes:
    return b + b"\0" * (-len(b) % ALIGN)


def make(dll_name="spatialite.dll") -> bytes:
    # read-only data: the export table, then the names, then the text spatialite_version points to
    n = len(NAMES)
    tables = 40 + 4 * n + 4 * n + 2 * n
    strings, at = b"", {}
    for s in [dll_name, *NAMES, "none"]:
        at[s] = RDATA + tables + len(strings)
        strings += s.encode() + b"\0"

    # code: "return 0" for all, and for spatialite_version "return the address of that text"
    code, where = b"", {}
    for s in NAMES:
        where[s] = TEXT + len(code)
        if s == "spatialite_version":
            code += b"\x48\x8d\x05" + struct.pack("<i", at["none"] - (where[s] + 7)) + b"\xc3"     # lea rax, [text]; ret
        else:
            code += b"\x31\xc0\xc3"                                                                # xor eax, eax; ret
        code += b"\xcc" * (-len(code) % 16)

    exports = struct.pack("<IIHHIIIIIII", 0, 0, 0, 0, at[dll_name], 1, n, n, RDATA + 40, RDATA + 40 + 4 * n, RDATA + 40 + 8 * n)
    exports += b"".join(struct.pack("<I", where[s]) for s in NAMES)
    exports += b"".join(struct.pack("<I", at[s]) for s in NAMES)          # NAMES is in alphabetical order, as Windows wants
    exports += b"".join(struct.pack("<H", i) for i in range(n))
    rdata = exports + strings

    text_raw, rdata_raw = padded(code), padded(rdata)
    dos = b"MZ" + b"\0" * 58 + struct.pack("<I", 64)
    coff = struct.pack("<HHIIIHH", 0x8664, 2, 0, 0, 0, 240, 0x2022)       # x64, 2 sections, a DLL
    opt = struct.pack("<HBBIIIIIQIIHHHHHHIIIIHHQQQQII",
                      0x20B, 1, 0, len(text_raw), len(rdata_raw), 0, 0, TEXT, 0x180000000, 0x1000, ALIGN,
                      6, 0, 0, 0, 6, 0, 0, 0x3000, ALIGN, 0, 2, 0x0160,
                      0x100000, 0x1000, 0x100000, 0x1000, 0, 16)
    opt += struct.pack("<II", RDATA, len(rdata)) + b"\0" * 8 * 15

    def section(name, size, addr, raw, offset, flags):
        return struct.pack("<8sIIIIIIHHI", name, size, addr, len(raw), offset, 0, 0, 0, 0, flags)
    head = dos + b"PE\0\0" + coff + opt
    head += section(b".text", len(code), TEXT, text_raw, ALIGN, 0x60000020)
    head += section(b".rdata", len(rdata), RDATA, rdata_raw, ALIGN + len(text_raw), 0x40000040)
    return padded(head) + text_raw + rdata_raw


if __name__ == "__main__":
    Path(sys.argv[1]).write_bytes(make())
