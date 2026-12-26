#!/usr/bin/env python3
"""Build a *native* H15 (cpusubtype 6) generic-read carrier from the wide
(27-input) HWX compile produced by the device/store-generation compiler.

Fixes over the first attempt (tools/model_building/build_h15_read_template.py
in the lab tree):
  * relocation table offset comes from the __runtime section header, not from
    run_file + run_size (it is at 0x1cb0 in the compiled artifact);
  * the prefix==group enforcement uses the map's *current* group symbol,
    not the stale parsed value;
  * group symbols z08..z00 are renamed b08..b00 in the string table, matching
    the naming in the shipped H16 read carrier so commonInputIndex is 17 ->
    vector capacity 32 records (required for destination planes 251/252).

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
        self.rel_off = 0
        self.rel_cnt = 0
        self.sym_off = self.sym_cnt = self.str_off = self.str_size = 0
        self._headers()

    def _headers(self):
        d = self.d
        n = u32(d, 16)
        cur = 0x20
        for _ in range(n):
            cmd = u32(d, cur)
            sz = u32(d, cur + 4)
            if cmd == 0x19:
                secs = u32(d, cur + 64)
                for s in range(secs):
                    sec = cur + 0x48 + s * 0x50
                    if d[sec:sec + 16] == b"__runtime\x00\x00\x00\x00\x00\x00\x00":
                        self.rel_off = u32(d, sec + 56)
                        self.rel_cnt = u32(d, sec + 60)
            elif cmd == 0x02:
                self.sym_off = u32(d, cur + 8)
                self.sym_cnt = u32(d, cur + 12)
                self.str_off = u32(d, cur + 16)
                self.str_size = u32(d, cur + 20)
            cur += sz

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


def rename_group_symbol(doc, symbol, old, new):
    assert len(old) == len(new)
    si = u32(doc.d, doc.sym_off + symbol * 16)
    s = doc.str_off + si
    cur = bytes(doc.d[s:s + len(old) + 1])
    assert cur == old.encode("ascii") + b"\0", (cur, old)
    doc.d[s:s + len(new)] = new.encode("ascii")


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 64
    src, dst = sys.argv[1], sys.argv[2]
    sink_low = int(sys.argv[3], 0) if len(sys.argv) > 3 else 237
    sink_high = int(sys.argv[4], 0) if len(sys.argv) > 4 else 238

    doc = Doc(open(src, "rb").read())
    sub = u32(doc.d, 8)
    print(f"input: {src} size={len(doc.d):#x} sub={sub} maps={len(doc.img.maps)} "
          f"reloc@{doc.rel_off:#x}+{doc.rel_cnt}")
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

    # --- enforce prefix == group using each map's *current* group field ---
    fixed = 0
    for m in doc.img.maps:
        fam = m.mtype >> 16
        if fam not in (6, 8):
            continue
        cur_group = u32(doc.d, m.fo + GROUP)
        cur_prefix = u32(doc.d, m.fo + PREFIX)
        if cur_prefix != cur_group:
            loc, rel = doc.localization(m, PREFIX)
            if rel is not None:
                put32(doc.d, rel + 4, (RELOC_KIND << 24) | cur_group)
            put32(doc.d, loc, cur_group)
            fixed += 1
    print(f"  enforced prefix==group on {fixed} map(s)")

    # --- mirror the H16 carrier naming: z08..z00 -> b08..b00 --------------
    # The resolver computes commonInputIndex by lexicographically sorting the
    # family-6/8 group names against the common name "m00".  With all 16
    # z-names only a00..a07 (8) sort below m00 -> capacity 16 records, which
    # cannot address plane 252.  H16's shipped carrier names z08..z00 as
    # b08..b00 (9 more names below m00 -> index 17, capacity 32).
    renamed = 0
    for m in doc.img.maps:
        if (m.mtype >> 16) != 6:
            continue
        name = doc.img.sym_name[u32(doc.d, m.fo + GROUP)]
        if len(name) == 3 and name[0] == "z" and name[1:].isdigit():
            n = int(name[1:])
            if n <= 8:
                old = name
                new = "b%02d" % n
                rename_group_symbol(doc, u32(doc.d, m.fo + GROUP), old, new)
                renamed += 1
    print(f"  renamed {renamed} z-group symbol(s) to b08..b00")

    out = bytes(doc.d)
    img2 = parse(out)
    layout, err = resolve_generic_read(
        img2, [sink_low, sink_high, 251, 252])
    if not layout:
        print(f"  REFUSING to write: generic-read resolve failed: {err}")
        return 1
    print(f"  generic-read OK: common={layout['commonName']!r} "
          f"inputIdx={layout['commonInputIndex']} "
          f"capacity={layout['vectorCapacityRecords']} "
          f"runLen={layout['sourceRunLength']} "
          f"promoted={img2.sym_name[img2.maps[layout['promotedLow']].group]},"
          f"{img2.sym_name[img2.maps[layout['promotedHigh']].group]}")

    # Extra checks mirroring GenericReadCarrierMatchesProfile (krw.m).
    for idx in (layout["promotedLow"], layout["promotedHigh"]):
        pm = img2.maps[idx]
        assert pm.mtype == 0x00060001 and pm.prefix == pm.group
        assert pm.assign != 0 and pm.add == pm.assign, (
            hex(pm.assign), hex(pm.add))
    assert layout["promotedLow"] == layout["sourceRun"][1] - 1
    assert layout["commonInputIndex"] < layout["vectorCapacityRecords"]
    for idx in (layout["commonLow"], layout["commonHigh"]):
        cm = img2.maps[idx]
        assert cm.assign == 0 and cm.add == 0 and cm.prefix == cm.group
    print("  GenericReadCarrierMatchesProfile checks OK")

    open(dst, "wb").write(out)
    print(f"wrote {dst} ({len(out):#x} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
