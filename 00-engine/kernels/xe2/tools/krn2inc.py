#!/usr/bin/env python3
"""krn2inc.py NAME in.krn out.inc - wrap an IGA-assembled Xe2 binary as NASM db lines.

Build-time helper; the engine only ever sees the generated .inc."""
import sys

name, src, dst = sys.argv[1:4]
data = open(src, "rb").read()
assert len(data) % 16 == 0, "Xe2 instructions are 16 B (or 8 B compacted, padded)"
with open(dst, "w") as f:
    f.write(f"; {dst.split('/')[-1]} - GENERATED from {name}.iga by tools/krn2inc.py; do not edit.\n")
    f.write(f"; {len(data)} bytes of Xe2 EU machine code (IGA -p=xe2 -Xauto-deps).\n")
    f.write(f"align 64, db 0\n{name}:\n")
    for i in range(0, len(data), 16):
        f.write("    db " + ", ".join(f"0x{b:02x}" for b in data[i:i + 16]) + "\n")
    f.write(f"{name}_end:\n")
