#!/usr/bin/env python3
"""Build a *native* H15 (cpusubtype 6) generic-read carrier by patching a
native, wide (27-input) HWX compile.

The native read carrier must satisfy `KRWHWXResolveGenericReadLayout` (see
sources/krw/hwx_layout.m) and then `GenericReadCarrierMatchesProfile`
(sources/krw/krw.m).  Concretely, on top of whatever the ANE compiler emits for
the wide MIL, we only need to turn the `m01`/`m00` ordinary maps into the
"common pair":

    m01 -> type 0x00080002, additive 0, plane = SINK_LOW
    m00 -> type 0x00080001, additive 0, plane = SINK_LOW + 1
    both share one group symbol, prefix == group symbol

Everything else (the descending indexed `z` run that the resolver promotes) is
produced by the compiler from the wide MIL and must be left untouched — except
that every family-6/8 map needs prefix == group, which the compiler may already
satisfy but which we enforce here.

Usage:
    python build_h15_read_template.py INPUT.hwx OUTPUT.hwx [SINK_LOW [SINK_HIGH]]
"""
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from hwx_resolvers import parse, resolve_generic_read  # noqa: E402

OPCODE = 0x24
TYPE = 0x34
SELF = 0x1C
PREFIX = 0x58
PLANE = 0x64
ASSIGN = 0x9C
ADD = 0xB8
GROUP = 0xD8
RELOC_KIND = 0x0D


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def put32(b, o, v):
    struct.pack_into("<I", b, o, v & 0xFFFFFFFF)


class Doc:
    def __init__(self, data):
        self.d = bytearray(data)
        img = parse(bytes(self.d))
        self.img = img
        self.run_file = img.run_file
        self.rel_off = self._rel_off()
        self.rel_cnt = img.rel_cnt

    def _rel_off(self):
        img = self.img
        # relocations immediately follow the __runtime section
        return img.run_file + img.run_size

    def map_by_substr(self, sub):
        hits = [m for m in self.img.maps if sub in self.img.sym_name[m.selfsym]]
        if len(hits) != 1:
            raise SystemExit(
                f"expected exactly one map matching {sub!r}, got "
                f"{[self.img.sym_name[h.selfsym] for h in hits]}")
        return hits[0]

    def localization(self, m, field_off):
        """Return (field_file_offset, relocation_file_offset)."""
        loc = m.ro + field_off
        hits = []
        for i in range(self.rel_cnt):
            e = self.rel_off + i * 8
            if u32(self.d, e) == loc:
                hits.append(e)
        if len(hits) != 1:
            return m.fo + field_off, None
        return self.run_file + loc, hits[0]

    def set_field(self, m, off, val):
        put32(self.d, m.fo + off, val)

    @property
    def nsyms(self):
        return self.img.sym_cnt


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 64
    src, dst = sys.argv[1], sys.argv[2]
    sink_low = int(sys.argv[3], 0) if len(sys.argv) > 3 else 237
    sink_high = int(sys.argv[4], 0) if len(sys.argv) > 4 else 238

    doc = Doc(open(src, "rb").read())
    sub = u32(doc.d, 8)
    print(f"input: {src} size={len(doc.d):#x} sub={sub} maps={len(doc.img.maps)}")
    assert sub == 6, "input must be a native H15 (cpusubtype 6) HWX"

    m01 = doc.map_by_substr("m01")
    m00 = doc.map_by_substr("m00")
    print(f"  m01 self={doc.img.sym_name[m01.selfsym]!r} group={m00.name!r}")
    print(f"  m00 self={doc.img.sym_name[m00.selfsym]!r} group={m00.name!r}")

    common_group = m00.group

    # --- m01 -> low common map ---------------------------------------------
    doc.set_field(m01, TYPE, 0x00080002)
    doc.set_field(m01, PLANE, sink_low)
    doc.set_field(m01, ASSIGN, 0)
    doc.set_field(m01, ADD, 0)
    for off in (PREFIX, GROUP):
        loc, rel = doc.localization(m01, off)
        if rel is not None:
            put32(doc.d, rel + 4, (RELOC_KIND << 24) | common_group)
        put32(doc.d, loc, common_group)

    # --- m00 -> high common map --------------------------------------------
    doc.set_field(m00, TYPE, 0x00080001)
    doc.set_field(m00, PLANE, sink_low + 1)
    doc.set_field(m00, ASSIGN, 0)
    doc.set_field(m00, ADD, 0)
    for off in (PREFIX, GROUP):
        loc, rel = doc.localization(m00, off)
        if rel is not None:
            put32(doc.d, rel + 4, (RELOC_KIND << 24) | common_group)
        put32(doc.d, loc, common_group)

    # --- enforce prefix == group for every family-6/8 map ------------------
    fixed = 0
    for m in doc.img.maps:
        fam = m.mtype >> 16
        if fam not in (6, 8):
            continue
        cur = u32(doc.d, m.fo + PREFIX)
        if cur != m.group:
            loc, rel = doc.localization(m, PREFIX)
            if rel is not None:
                put32(doc.d, rel + 4, (RELOC_KIND << 24) | m.group)
            put32(doc.d, loc, m.group)
            fixed += 1
    print(f"  enforced prefix==group on {fixed} map(s)")

    # --- verify with the faithful resolver ---------------------------------
    out = bytes(doc.d)
    img2 = parse(out)
    layout, err = resolve_generic_read(img2, [sink_low, sink_high, 251, 252])
    if not layout:
        print(f"  REFUSING to write: generic-read resolve failed: {err}")
        return 1
    print(f"  generic-read OK: common={layout['commonName']!r} "
          f"inputIdx={layout['commonInputIndex']} runLen={layout['sourceRunLength']} "
          f"promoted={img2.sym_name[img2.maps[layout['promotedLow']].group]},"
          f"{img2.sym_name[img2.maps[layout['promotedHigh']].group]}")

    open(dst, "wb").write(out)
    print(f"wrote {dst} ({len(out):#x} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
