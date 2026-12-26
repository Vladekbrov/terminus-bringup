#!/usr/bin/env python3
"""Build a *native* H15 (HWX cpusubtype 6) zero carrier from the public seed.

Rationale
---------
`Revealer-team/Terminus` derives its H18 zero carrier from the *public*
`tools/model_building/h18_zero_seed.mil` by compiling it and then patching a
few PlanarMaps (`build_h18_zero_template.cpp`): the graph's `m01` map is
rewritten to type `0x00080002` / plane 105 and `m00` to type `0x00080001` /
plane 106 (the "sink" pair the OOB zero store lands on), the `t1`/`t0` maps are
redirected to planes 104/103, and the affected symbol-group relocations are
retargeted so the runtime layout resolvers (`KRWHWXResolveZeroMapLayout` etc.)
group them correctly.

This script performs the *analogous* patch on a carrier compiled for the H15
target (`-t h15g`, header cpusubtype 6), locating every map by its self symbol
name instead of by hard-coded offsets, so it works on the single-procedure
graph the on-device compiler emits.

It is deliberately conservative: it refuses to write anything unless every map
it touches is in the expected pre-patch state, and it verifies the resulting
zero-map topology with the same rules the runtime uses.

Usage:
    python build_h15_zero_template.py INPUT.hwx OUTPUT.hwx
"""

import struct
import sys

OPCODE = 0x24
TYPE = 0x34
SELF_SYMBOL = 0x1c
PREFIX_SYMBOL = 0x58
PLANE = 0x64
ASSIGN = 0x9c
ADD = 0xb8
GROUP_SYMBOL = 0xd8

RELOC_KIND = 0x0d


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def u64(b, o):
    return struct.unpack_from("<Q", b, o)[0]


def put32(b, o, v):
    struct.pack_into("<I", b, o, v & 0xFFFFFFFF)


class HWX:
    def __init__(self, data):
        self.d = bytearray(data)
        d = self.d
        assert u32(d, 0) == 0xbeefface and u32(d, 4) == 0x80, "not an HWX64"
        cmdcount = u32(d, 16)
        cmdbytes = u32(d, 20)
        cur = 0x20
        self.run_file = self.run_size = 0
        self.rel_off = self.rel_cnt = 0
        self.sym_off = self.sym_cnt = self.str_off = self.str_size = 0
        for _ in range(cmdcount):
            cmd = u32(d, cur)
            sz = u32(d, cur + 4)
            if cmd == 0x19:
                secs = u32(d, cur + 64)
                for s in range(secs):
                    sec = cur + 0x48 + s * 0x50
                    if d[sec:sec + 16] == b"__runtime\x00\x00\x00\x00\x00\x00\x00":
                        self.run_size = u64(d, sec + 40)
                        self.run_file = u32(d, sec + 48)
                        self.rel_off = u32(d, sec + 56)
                        self.rel_cnt = u32(d, sec + 60)
            elif cmd == 0x02:
                self.sym_off = u32(d, cur + 8)
                self.sym_cnt = u32(d, cur + 12)
                self.str_off = u32(d, cur + 16)
                self.str_size = u32(d, cur + 20)
            cur += sz
        self.sym_val = [0] * self.sym_cnt
        self.sym_name = []
        for i in range(self.sym_cnt):
            si = u32(d, self.sym_off + i * 16)
            self.sym_val[i] = u64(d, self.sym_off + i * 16 + 8)
            e = d.index(b"\x00", self.str_off + si)
            self.sym_name.append(bytes(d[self.str_off + si:e]).decode("latin1"))
        self.maps = []
        ro = 0
        while ro <= self.run_size - 0xdc:
            fo = self.run_file + ro
            size_words = u32(d, fo + 4)
            fam = u32(d, fo + TYPE) >> 16
            if (size_words >= 0xdc // 4 and size_words * 4 <= self.run_size - ro
                    and u32(d, fo + OPCODE) == 4 and fam in (6, 7, 8)):
                selfs = u32(d, fo + SELF_SYMBOL)
                if selfs < self.sym_cnt:
                    self.maps.append({"ro": ro, "fo": fo, "selfs": selfs,
                                      "name": self.sym_name[selfs]})
            ro += 4

    def map_by_substr(self, sub):
        hits = [m for m in self.maps if sub in m["name"]]
        if len(hits) != 1:
            raise SystemExit(
                f"expected exactly one map matching {sub!r}, got "
                f"{[h['name'] for h in hits]}")
        return hits[0]

    def field(self, m, off):
        return u32(self.d, m["fo"] + off)

    def set_field(self, m, off, val):
        put32(self.d, m["fo"] + off, val)

    def retarget(self, m, field_off, group):
        """Point a map's prefix/group symbol (and its relocation) at `group`."""
        loc = m["ro"] + field_off
        hits = 0
        for i in range(self.rel_cnt):
            e = self.rel_off + i * 8
            if u32(self.d, e) == loc:
                info = u32(self.d, e + 4)
                assert (info >> 24) == RELOC_KIND, "symbol relocation kind differs"
                put32(self.d, e + 4, (RELOC_KIND << 24) | group)
                hits += 1
        assert hits == 1, f"relocation at {loc:#x} not unique ({hits})"
        put32(self.d, self.run_file + loc, group)


def patch_map(hwx, m, want_type, plane, group):
    assert hwx.field(m, OPCODE) == 4, "map opcode differs"
    pre_type = hwx.field(m, TYPE)
    pre_plane = hwx.field(m, PLANE)
    assert pre_plane == 0 and pre_type in (0x00060001, 0x00070002), \
        f"{m['name']}: unexpected pre-state type={pre_type:#x} plane={pre_plane}"
    if want_type is not None:
        hwx.set_field(m, TYPE, want_type)
    hwx.set_field(m, PLANE, plane)
    hwx.set_field(m, ASSIGN, 0)
    hwx.set_field(m, ADD, 0)
    for off in (PREFIX_SYMBOL, GROUP_SYMBOL):
        hwx.retarget(m, off, group)


def verify_zero_topology(hwx):
    """Mirror KRWHWXResolveZeroMapLayout(data, expected=1) rules."""
    lows, highs = [], []
    for m in hwx.maps:
        if hwx.field(m, ADD) != 0:
            continue
        t = hwx.field(m, TYPE)
        p = hwx.field(m, PLANE)
        if t == 0x00080002 and p == 105:
            lows.append(m)
        elif t == 0x00080001 and p == 106:
            highs.append(m)
    assert len(lows) == 1 and len(highs) == 1, \
        f"zero topology mismatch low={len(lows)} high={len(highs)}"
    g = hwx.field(lows[0], GROUP_SYMBOL)
    assert g == hwx.field(highs[0], GROUP_SYMBOL), "sink pair groups differ"
    assert hwx.field(lows[0], ASSIGN) == 0 and hwx.field(highs[0], ASSIGN) == 0
    print(f"  zero pair OK: low={lows[0]['name']} high={highs[0]['name']} "
          f"group={hwx.sym_name[g]!r}")


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 64
    src, dst = sys.argv[1], sys.argv[2]
    data = open(src, "rb").read()
    hwx = HWX(data)
    sub = u32(hwx.d, 8)
    print(f"input: {src} size={len(data):#x} cpusubtype={sub} "
          f"run@{hwx.run_file:#x}+{hwx.run_size:#x} maps={len(hwx.maps)}")
    assert sub == 6, "input must be a native H15 (cpusubtype 6) HWX"

    m01 = hwx.map_by_substr("m01")
    m00 = hwx.map_by_substr("m00")
    t0 = hwx.map_by_substr("t0")
    t1 = hwx.map_by_substr("t1")

    m00_group = hwx.field(m00, GROUP_SYMBOL)
    t0_group = hwx.field(t0, GROUP_SYMBOL)
    assert m00_group != t0_group, "m00/t0 groups unexpectedly equal"

    # Sink pair -> the two planes the OOB zero store targets.
    patch_map(hwx, m01, 0x00080002, 105, m00_group)
    patch_map(hwx, m00, 0x00080001, 106, m00_group)
    # Redirect pair -> the classifier walk.
    patch_map(hwx, t1, 0x00070002, 104, t0_group)
    patch_map(hwx, t0, 0x00060001, 103, t0_group)

    verify_zero_topology(hwx)

    with open(dst, "wb") as f:
        f.write(hwx.d)
    print(f"wrote {dst} ({len(hwx.d):#x} bytes)")


if __name__ == "__main__":
    sys.exit(main())
