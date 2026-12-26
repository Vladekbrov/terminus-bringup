#!/usr/bin/env python3
"""Build a native H15 (HWX cpusubtype 6) zero carrier in the *H12 shape*.

Earlier attempt (build_h15_zero_template.py) cloned the H18 topology:
sink pair 105/106 plus a redirect pair t0/t1 on planes 103/104.  But the
H15 profile has zeroMapCount = 1, so the runtime never prepares a redirect
scratch and never writes the redirect pointers; the on-device run with that
carrier panicked inside the first zero64 (str x8, [x2, #0xb8] with x2 = 0).

The H12 carrier (zero_h12_template.hwx) has exactly one such pair and no
redirect pair: its other maps stay on plane 0.  So here:
  * m01 -> type 0x00080002, plane 105, assign/add 0, prefix+group => m00
  * m00 -> type 0x00080001, plane 106, assign/add 0, prefix+group => m00
  * t0, t1, z*, a* are left untouched (plane 0, ordinary maps).
The result is then checked with the same rules as
KRWHWXResolveZeroMapLayout(data, expected=1) and the zero64 scalar checks.

Usage:
    python build_h15_zero_h12shape.py INPUT.hwx OUTPUT.hwx
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from build_h15_read_template import Doc, put32, RELOC_KIND  # noqa: E402
from hwx_resolvers import parse, resolve_zero  # noqa: E402
from build_h15_zero_template import (  # noqa: E402
    OPCODE, TYPE, PLANE, ASSIGN, ADD, PREFIX_SYMBOL, GROUP_SYMBOL, u32,
)


def patch_sink_map(doc, m, want_type, plane, group):
    assert u32(doc.d, m.fo + OPCODE) == 4, "map opcode differs"
    pre_type = u32(doc.d, m.fo + TYPE)
    pre_plane = u32(doc.d, m.fo + PLANE)
    assert pre_plane == 0 and pre_type in (0x00060001, 0x00070002), (
        "unexpected pre-state type=%#x plane=%d" % (pre_type, pre_plane))
    doc.set_field(m, TYPE, want_type)
    doc.set_field(m, PLANE, plane)
    doc.set_field(m, ASSIGN, 0)
    doc.set_field(m, ADD, 0)
    for off in (PREFIX_SYMBOL, GROUP_SYMBOL):
        loc, rel = doc.localization(m, off)
        if rel is not None:
            put32(doc.d, rel + 4, (RELOC_KIND << 24) | group)
        put32(doc.d, loc, group)


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 64
    src, dst = sys.argv[1], sys.argv[2]
    doc = Doc(open(src, "rb").read())
    sub = u32(doc.d, 8)
    print("input: %s size=%#x cpusubtype=%d maps=%d"
          % (src, len(doc.d), sub, len(doc.img.maps)))
    assert sub == 6, "input must be a native H15 (cpusubtype 6) HWX"

    m01 = doc.map_by_substr("m01")
    m00 = doc.map_by_substr("m00")
    group = m00.group
    patch_sink_map(doc, m01, 0x00080002, 105, group)
    patch_sink_map(doc, m00, 0x00080001, 106, group)

    out = bytes(doc.d)
    img = parse(out)

    # Same rules as KRWHWXResolveZeroMapLayout(data, expected=1)
    z, err = resolve_zero(img, 1)
    assert z, "zero(1) resolve failed: %s" % err
    lows = [m for m in img.maps if m.add == 0 and m.mtype == 0x00080002 and m.plane == 105]
    highs = [m for m in img.maps if m.add == 0 and m.mtype == 0x00080001 and m.plane == 106]
    assert len(lows) == 1 and len(highs) == 1, (len(lows), len(highs))
    low, high = lows[0], highs[0]
    assert low.ro < high.ro and low.group == high.group, "pair not one ordered group"
    assert low.assign == 0 and high.assign == 0, "assignment not sealed"

    # zero64 scalar checks (krw.m:2399-2407)
    assert u32(out, low.fo + 0x34) == 0x00080002 and u32(out, high.fo + 0x34) == 0x00080001
    assert u32(out, low.fo + 0x64) == 105 and u32(out, high.fo + 0x64) == 106
    assert u32(out, low.fo + 0xb8) == 0 and u32(out, high.fo + 0xb8) == 0

    # No redirect pair in the H12 shape: every other family-7 map stays on plane 0
    for m in img.maps:
        if (m.mtype >> 16) == 7:
            assert m.plane == 0, ("family-7 map moved to plane %d" % m.plane)
    print("  zero(1) PASS low=%s high=%s group=%r ordered=%s"
          % (img.sym_name[low.selfsym], img.sym_name[high.selfsym],
             img.sym_name[low.group], low.ro < high.ro))
    print("  family-7 maps left on plane 0: %d"
          % sum(1 for m in img.maps if (m.mtype >> 16) == 7))

    with open(dst, "wb") as f:
        f.write(out)
    print("wrote %s (%#x bytes)" % (dst, len(out)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
