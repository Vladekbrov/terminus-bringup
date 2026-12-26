#!/usr/bin/env python3
"""Rebuild the H15 read carrier from the *working* H15 zero carrier.

The wide-compile-derived read carrier (read_h15_template.hwx from
wide-h15g.hwx) is rejected by the H15 ANE with

    programLoadFromMachoFile: Number of procedure(4621) in the program
    exceeds max number(256) supported   (0xe00002d1, ANE ret=0x13)

while the H15 zero carrier from the same family loads fine.  The working
zero carrier differs from wide-h15g in ~6900 bytes (outside the map records).
So build the read carrier on top of the zero carrier instead:

  * m01 -> plane SINK_LOW  (already type 0x00080002, assign/add 0, grp m00)
  * m00 -> plane SINK_HIGH (already type 0x00080001, assign/add 0, grp m00)
  * rename the family-6 group symbols z08..z00 -> b08..b00 so that the
    common input index becomes 17 -> vector capacity 32 records (needed for
    destination planes 251/252);
  * enforce prefix == group for every family-6/8 map.

Usage:
    python build_h15_read_from_zero.py ZERO.hwx READ.hwx [SINK_LOW [SINK_HIGH]]
"""
import hashlib
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from build_h15_read_template import (  # noqa: E402
    Doc, put32, u32, RELOC_KIND, PREFIX, GROUP,
)
from hwx_resolvers import parse, resolve_generic_read, resolve_zero  # noqa: E402

PLANE = 0x64


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        return 64
    src, dst = sys.argv[1], sys.argv[2]
    sink_low = int(sys.argv[3], 0) if len(sys.argv) > 3 else 237
    sink_high = int(sys.argv[4], 0) if len(sys.argv) > 4 else 238

    data = open(src, "rb").read()
    print("input: %s size=%#x sha256=%s" % (
        src, len(data), hashlib.sha256(data).hexdigest()))
    doc = Doc(data)
    sub = u32(doc.d, 8)
    assert sub == 6, "input must be a native H15 (cpusubtype 6) HWX"

    m01 = doc.map_by_substr("m01")
    m00 = doc.map_by_substr("m00")
    print("  m01 plane=%d type=%#010x grp=%s" % (
        m01.plane, m01.mtype, doc.img.sym_name[m01.group]))
    print("  m00 plane=%d type=%#010x grp=%s" % (
        m00.plane, m00.mtype, doc.img.sym_name[m00.group]))
    assert m01.mtype == 0x00080002 and m00.mtype == 0x00080001, (
        "input zero carrier does not have the expected sink pair types")
    assert m01.add == 0 and m00.add == 0
    assert m01.group == m00.group

    doc.set_field(m01, PLANE, sink_low)
    doc.set_field(m00, PLANE, sink_high)

    # mirror the H16 / wide-based read carrier naming: z08..z00 -> b08..b00
    renamed = 0
    for m in doc.img.maps:
        if (m.mtype >> 16) != 6:
            continue
        name = doc.img.sym_name[u32(doc.d, m.fo + GROUP)]
        if len(name) == 3 and name[0] == "z" and name[1:].isdigit():
            n = int(name[1:])
            if n <= 8:
                old, new = name, "b%02d" % n
                sym = u32(doc.d, m.fo + GROUP)
                si = u32(doc.d, doc.sym_off + sym * 16)
                s = doc.str_off + si
                cur = bytes(doc.d[s:s + len(old) + 1])
                assert cur == old.encode() + b"\0", (cur, old)
                doc.d[s:s + len(new)] = new.encode()
                renamed += 1
    print("  renamed %d z-group symbol(s) to b08..b00" % renamed)

    # enforce prefix == group for family-6/8 maps (same as read builder)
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
    print("  enforced prefix==group on %d map(s)" % fixed)

    out = bytes(doc.d)
    img2 = parse(out)

    # Sanity: the generic-read resolver must accept the candidate
    layout, err = resolve_generic_read(img2, [sink_low, sink_high, 251, 252])
    if not layout:
        print("  REFUSING: generic-read resolve failed: %s" % err)
        return 1
    print("  generic-read OK: common=%r inputIdx=%d capacity=%d runLen=%d "
          "promoted=%s,%s" % (
              layout["commonName"], layout["commonInputIndex"],
              layout["vectorCapacityRecords"], layout["sourceRunLength"],
              img2.sym_name[img2.maps[layout["promotedLow"]].group],
              img2.sym_name[img2.maps[layout["promotedHigh"]].group]))

    for idx in (layout["promotedLow"], layout["promotedHigh"]):
        pm = img2.maps[idx]
        assert pm.mtype == 0x00060001 and pm.prefix == pm.group
        assert pm.assign != 0 and pm.add == pm.assign, (
            hex(pm.assign), hex(pm.add))
    for idx in (layout["commonLow"], layout["commonHigh"]):
        cm = img2.maps[idx]
        assert cm.assign == 0 and cm.add == 0 and cm.prefix == cm.group
    print("  GenericReadCarrierMatchesProfile checks OK")

    open(dst, "wb").write(out)
    print("wrote %s (%#x bytes) sha256=%s" % (
        dst, len(out), hashlib.sha256(out).hexdigest()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
