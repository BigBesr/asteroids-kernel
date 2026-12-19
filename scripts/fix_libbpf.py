#!/usr/bin/env python3
"""Fix libbpf host-tool build on modern GCC runners.

tools/lib/bpf/libbpf.c (6.1-era) assigns strchr()'s const result to a char*,
which GCC 14+ rejects under the tools build's -Werror
(-Wincompatible-pointer-types-discards-qualifiers). Cast explicitly.
Must be run from the kernel source root. No-op if the line is absent.
"""

from pathlib import Path

p = Path("tools/lib/bpf/libbpf.c")
t = p.read_text(encoding="utf-8")

old = "next_path = strchr(s, ':');"
new = "next_path = (char *)strchr(s, ':');"
if old in t:
    t = t.replace(old, new, 1)
    p.write_text(t, encoding="utf-8")
    print("fix_libbpf: const cast applied")
else:
    print("fix_libbpf: pattern not found (already fixed or tree differs), skipping")
