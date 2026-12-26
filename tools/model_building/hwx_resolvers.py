#!/usr/bin/env python3
"""Faithful Python port of the HWX layout resolvers from
sources/krw/hwx_layout.m, so any candidate carrier can be validated locally
(no device, no CI round-trip).

Mirrors:
  - KRWHWXParseImage            (map/symbol/relocation walk)
  - KRWHWXParseIndexedGroupName
  - KRWHWXIndexedOrdinaryMap
  - KRWHWXResolveZeroMapLayout
  - KRWHWXResolveGenericReadLayout

Field offsets (planar-map descriptor, bytes):
  +0x1c self symbol   +0x24 opcode   +0x34 type   +0x58 prefix symbol
  +0x64 plane         +0x9c assignment +0xb8 additive +0xd8 group symbol
Relocation kind 0x0d.

Usage:
  python hwx_resolvers.py FILE.hwx [--planes 235 236 237 238]
"""
import struct
import sys

OPCODE = 0x24
TYPE = 0x34
SELF = 0x1c
PREFIX = 0x58
PLANE = 0x64
ASSIGN = 0x9c
ADD = 0xb8
GROUP = 0xd8
RELOC_KIND = 0x0D
MAGIC = 0xBEEFFACE
CPUTYPE = 0x80


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def u64(b, o):
    return struct.unpack_from("<Q", b, o)[0]


class Map:
    __slots__ = ("fo", "ro", "mtype", "plane", "assign", "add",
                 "prefix", "group", "selfsym", "prefix_val", "name")


class Image:
    pass


def parse(d):
    if len(d) < 0x20 or u32(d, 0) != MAGIC or u32(d, 4) != CPUTYPE:
        raise ValueError("not an HWX64 image")
    cmdcount = u32(d, 16)
    cur = 0x20
    run_file = run_size = run_addr = 0
    rel_off = rel_cnt = 0
    sym_off = sym_cnt = str_off = str_size = 0
    for _ in range(cmdcount):
        cmd = u32(d, cur)
        sz = u32(d, cur + 4)
        if cmd == 0x19:
            secs = u32(d, cur + 64)
            for s in range(secs):
                sec = cur + 0x48 + s * 0x50
                if d[sec:sec + 16] == b"__runtime\x00\x00\x00\x00\x00\x00\x00":
                    run_addr = u64(d, sec + 32)
                    run_size = u64(d, sec + 40)
                    run_file = u32(d, sec + 48)
                    rel_off = u32(d, sec + 56)
                    rel_cnt = u32(d, sec + 60)
        elif cmd == 0x02:
            sym_off = u32(d, cur + 8)
            sym_cnt = u32(d, cur + 12)
            str_off = u32(d, cur + 16)
            str_size = u32(d, cur + 20)
        cur += sz

    sym_val = [0] * sym_cnt
    sym_name = []
    for i in range(sym_cnt):
        si = u32(d, sym_off + i * 16)
        sym_val[i] = u64(d, sym_off + i * 16 + 8)
        e = d.index(b"\x00", str_off + si)
        sym_name.append(d[str_off + si:e].decode("latin1"))

    rel = {}
    for i in range(rel_cnt):
        a = u32(d, rel_off + i * 8)
        rel[a] = u32(d, rel_off + i * 8 + 4)

    def relmatch(addr, sym):
        info = rel.get(addr)
        return info is not None and (info >> 24) == RELOC_KIND and (info & 0xFFFFFF) == sym

    maps = []
    ro = 0
    while ro <= run_size - 0xDC:
        fo = run_file + ro
        size_words = u32(d, fo + 4)
        fam = u32(d, fo + TYPE) >> 16
        if not (size_words >= 0xDC // 4 and size_words * 4 <= run_size - ro
                and u32(d, fo + OPCODE) == 4 and fam in (6, 7, 8)):
            ro += 4
            continue
        selfs = u32(d, fo + SELF)
        pref = u32(d, fo + PREFIX)
        grp = u32(d, fo + GROUP)
        if (selfs >= sym_cnt or pref >= sym_cnt or grp >= sym_cnt
                or sym_val[selfs] != run_addr + ro
                or not relmatch(ro + SELF, selfs)
                or not relmatch(ro + PREFIX, pref)
                or not relmatch(ro + GROUP, grp)):
            ro += 4
            continue
        m = Map()
        m.fo, m.ro = fo, ro
        m.mtype = u32(d, fo + TYPE)
        m.plane = u32(d, fo + PLANE)
        m.assign = u32(d, fo + ASSIGN)
        m.add = u32(d, fo + ADD)
        m.prefix, m.group, m.selfsym = pref, grp, selfs
        m.prefix_val = sym_val[pref]
        m.name = sym_name[grp]
        maps.append(m)
        ro += 4

    img = Image()
    img.data = d
    img.sym_cnt, img.rel_cnt = sym_cnt, rel_cnt
    img.run_file, img.run_size, img.run_addr = run_file, run_size, run_addr
    img.sym_name, img.sym_val = sym_name, sym_val
    img.maps = maps
    return img


def parse_indexed(name):
    if not name or len(name) < 3:
        return None
    if not (name[0].isalpha()):
        return None
    digits = 0
    value = 0
    for c in name[1:]:
        if not c.isdigit() or digits >= 9:
            return None
        value = value * 10 + int(c)
        if value > 0xFFFFFFFF:
            return None
        digits += 1
    if digits < 2:
        return None
    return name[0], digits, value


def indexed_ordinary(img, idx):
    if idx >= len(img.maps):
        return None
    m = img.maps[idx]
    if m.mtype != 0x00060001 or m.prefix != m.group:
        return None
    if m.assign == 0 or m.assign != m.add:
        return None
    return parse_indexed(img.sym_name[m.group])


def resolve_zero(img, expected_pairs):
    if expected_pairs == 0 or expected_pairs > 2:
        return None, "invalid expectedPairCount"
    lows = [m for m in img.maps if m.add == 0 and m.mtype == 0x00080002 and m.plane == 105]
    highs = [m for m in img.maps if m.add == 0 and m.mtype == 0x00080001 and m.plane == 106]
    if len(lows) != expected_pairs or len(highs) != expected_pairs:
        return None, f"zero-map topology mismatch (low={len(lows)} high={len(highs)} expected={expected_pairs})"
    lows.sort(key=lambda m: m.ro)
    highs.sort(key=lambda m: m.ro)
    group = lows[0].group
    for i in range(expected_pairs):
        if highs[i].group != group:
            return None, "zero pair group mismatch"
        if lows[i].assign != 0 or highs[i].assign != 0:
            return None, "zero pair assignment not sealed"
    return {"low": lows, "high": highs, "group": img.sym_name[group]}, None


def resolve_generic_read(img, required_planes):
    n_common = 2
    n_promoted = 2
    n_planes = n_common + n_promoted
    if len(required_planes) != n_planes:
        return None, "need 4 required planes"
    if len(set(required_planes)) != n_planes:
        return None, "generic read planes are not distinct"

    # --- common pair ---
    common_match = 0
    common_low = common_high = None
    for i, low in enumerate(img.maps):
        if low.mtype != 0x00080002 or low.add != 0 or low.prefix != low.group:
            continue
        group_count = 0
        high_idx = None
        for j, cand in enumerate(img.maps):
            if cand.group != low.group:
                continue
            group_count += 1
            if (cand.mtype == 0x00080001 and cand.add == 0
                    and cand.prefix == cand.group):
                if high_idx is not None:
                    high_idx = None
                    break
                high_idx = j
        if (group_count != n_common or high_idx is None or high_idx != i + 1
                or low.plane == 0xFFFFFFFF
                or img.maps[high_idx].plane != low.plane + 1):
            continue
        common_match += 1
        common_low, common_high = i, high_idx
    if common_match != 1:
        return None, f"generic read common pair is not unique (matches={common_match})"
    common_name = img.sym_name[img.maps[common_low].group]
    if not common_name:
        return None, "generic read common group has no name"

    # --- promotion run ---
    run_match = 0
    sel_start = sel_end = None
    index = 0
    while index < common_low:
        parsed = indexed_ordinary(img, index)
        if not parsed:
            index += 1
            continue
        prefix, digits, number = parsed
        run_start = run_end = index
        prev = number
        while run_end + 1 < common_low:
            nxt = indexed_ordinary(img, run_end + 1)
            if not nxt or nxt[0] != prefix or nxt[1] != digits or prev == 0 or nxt[2] + 1 != prev:
                break
            run_end += 1
            prev = nxt[2]
        run_len = run_end - run_start + 1
        first_name = img.sym_name[img.maps[run_start].group]
        last_name = img.sym_name[img.maps[run_end].group]
        if run_len >= n_promoted and first_name > common_name and last_name > common_name:
            run_match += 1
            sel_start, sel_end = run_start, run_end
        index = run_end + 1
    if run_match != 1 or sel_start is None or sel_end - sel_start + 1 < n_promoted:
        return None, f"generic read promotion run is not unique (matches={run_match})"

    # --- family 6/8 prefix + unique names ---
    unique_groups, unique_names = [], []
    for m in img.maps:
        family = m.mtype >> 16
        if family not in (6, 8):
            continue
        if m.prefix != m.group:
            return None, "generic read input prefix topology is unsupported"
        name = img.sym_name[m.group]
        if not name:
            return None, "generic read input group has no name"
        seen = False
        for g, nm in zip(unique_groups, unique_names):
            if g == m.group:
                seen = True
                break
            if nm == name:
                return None, "generic read group names are ambiguous"
        if not seen:
            unique_groups.append(m.group)
            unique_names.append(name)

    common_low_map = img.maps[common_low]
    common_input_index = 0
    common_group_seen = False
    for g, nm in zip(unique_groups, unique_names):
        if g == common_low_map.group:
            common_group_seen = True
        elif nm < common_name:
            common_input_index += 1
    promoted_low = sel_end - 1
    promoted_high = sel_end
    if (not common_group_seen
            or img.sym_name[img.maps[promoted_low].group] <= common_name
            or img.sym_name[img.maps[promoted_high].group] <= common_name):
        return None, "generic read promotion would shift common order"

    capacity = 1
    while capacity < common_input_index + 1:
        capacity *= 2
    vector_bytes = capacity * 0x80
    for p in required_planes:
        dest = common_input_index * 0x80 + 0x50 + p * 4
        if dest + 4 > vector_bytes:
            return None, "generic read destination exceeds vector capacity"

    return {
        "commonLow": common_low, "commonHigh": common_high,
        "commonName": common_name, "commonInputIndex": common_input_index,
        "vectorCapacityRecords": capacity,
        "sourceRun": (sel_start, sel_end),
        "sourceRunLength": sel_end - sel_start + 1,
        "promotedLow": promoted_low, "promotedHigh": promoted_high,
    }, None


def report(path, planes):
    d = open(path, "rb").read()
    img = parse(d)
    sub = u32(d, 8)
    print(f"== {path}")
    print(f"   size={len(d):#x} cpusubtype={sub} maps={len(img.maps)} "
          f"syms={img.sym_cnt} rels={img.rel_cnt} run@{img.run_file:#x}+{img.run_size:#x}")
    z, err = resolve_zero(img, 1)
    print(f"   zero(1)      : {'PASS' if z else 'fail'} {('low=%s high=%s grp=%s' % (z['low'][0].name, z['high'][0].name, z['group'])) if z else err}")
    r, err = resolve_generic_read(img, planes)
    if r:
        print(f"   generic-read : PASS common={r['commonName']!r} inputIdx={r['commonInputIndex']} "
              f"runLen={r['sourceRunLength']} promoted={img.sym_name[img.maps[r['promotedLow']].group]},"
              f"{img.sym_name[img.maps[r['promotedHigh']].group]}")
    else:
        print(f"   generic-read : fail {err}")


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    planes = [235, 236, 237, 238]
    if "--planes" in sys.argv:
        i = sys.argv.index("--planes")
        planes = [int(x) for x in sys.argv[i + 1:i + 5]]
    for p in args:
        report(p, planes)
