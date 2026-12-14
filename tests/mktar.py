#!/usr/bin/env python3
"""Craft ustar archives for tests, including hostile ones.

usage: mktar.py OUT SPEC...
  file:NAME:SRC     regular file NAME with the contents of the file SRC
  text:NAME:TEXT    regular file NAME holding TEXT
  big:NAME:SIZE     regular file NAME of SIZE bytes
  dir:NAME          directory
  sym:NAME:TARGET   symlink
  hard:NAME:TARGET  hard link
  chr:NAME          character device
  pad:BYTES         zero-pad the finished archive to exactly BYTES (like a 16 MiB volume)
"""
import sys, tarfile, io

out, specs = sys.argv[1], sys.argv[2:]
pad = 0
with tarfile.open(out, "w", format=tarfile.USTAR_FORMAT) as t:
    for s in specs:
        kind, _, rest = s.partition(":")
        if kind == "pad":
            pad = int(rest)
            continue
        name, _, arg = rest.partition(":")
        ti = tarfile.TarInfo(name)
        ti.mtime = 1700000000
        if kind in ("file", "text", "big"):
            data = (open(arg, "rb").read() if kind == "file" else
                    arg.encode() if kind == "text" else b"x" * int(arg))
            ti.size, ti.mode = len(data), 0o600
            t.addfile(ti, io.BytesIO(data))
        elif kind == "dir":
            ti.type, ti.mode = tarfile.DIRTYPE, 0o700
            t.addfile(ti)
        elif kind == "sym":
            ti.type, ti.linkname, ti.mode = tarfile.SYMTYPE, arg, 0o777
            t.addfile(ti)
        elif kind == "hard":
            ti.type, ti.linkname, ti.mode = tarfile.LNKTYPE, arg, 0o600
            t.addfile(ti)
        elif kind == "chr":
            ti.type, ti.devmajor, ti.devminor, ti.mode = tarfile.CHRTYPE, 1, 3, 0o600
            t.addfile(ti)
        else:
            sys.exit("bad spec " + s)
if pad:
    with open(out, "ab") as f:
        size = f.tell()
        if size > pad:
            sys.exit("archive larger than pad")
        f.write(b"\0" * (pad - size))
