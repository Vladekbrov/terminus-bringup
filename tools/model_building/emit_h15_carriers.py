"""Emit native H15 (cpusubtype 6) carrier artifacts from the on-device compile of
the public seed, and print the profile SHA256s + layout-resolver verdicts.

Zero carrier: seed graph with m01/m00 re-bound to the exploit sink topology
(type 0x00080002/plane 105, 0x00080001/plane 106, additive 0, shared group).
This is the one primitive the public seed graph can express natively.

Read candidate: the same zero graph with the shipped H16 read_template's 8-byte
plane/assign delta applied (m01 105->237, m00 106->238).  It is emitted only to
document why it is *not* a usable read carrier: KRWHWXResolveGenericReadLayout
also demands a run of indexed promoted maps and the common pair's group count,
which the seed graph does not contain.
"""
import hashlib
import struct
import subprocess
import sys

DEV = r'C:\Users\Vlade\lab\research\term_bringup\ane_h15_pull\ane-compile\seed-h15g.hwx'
REPO = r'C:\Users\Vlade\lab\research\terminus'
BUILDER = REPO + r'\tools\model_building\build_h15_zero_template.py'
ZERO_OUT = REPO + r'\resources\zero_h15_template.hwx'
READ_OUT = REPO + r'\resources\read_h15_template.hwx'

PLANE = 0x64
ASSIGN = 0x9c
SELF_SYMBOL = 0x1c


def sha256(b):
    return hashlib.sha256(b).hexdigest()


# 1. Build the native zero carrier with the existing, verified builder.
print('building native zero carrier...')
rc = subprocess.call([sys.executable, BUILDER, DEV, ZERO_OUT])
assert rc == 0, 'zero builder failed'
zero = bytearray(open(ZERO_OUT, 'rb').read())
print('  zero  sha256', sha256(zero), 'subtype', struct.unpack_from('<I', zero, 8)[0])

# 2. Derive the read *candidate* by locating m01/m00 in the native file and
#    applying the shipped read delta (plane + assign), mirroring the 8-byte
#    difference between resources/zero_template.hwx and resources/read_template.hwx.
read = bytearray(zero)


def find_map_by_selfname(buf, want):
    """Return the file offset of the map whose self-symbol name contains `want`."""
    import sys as _s
    _s.path.insert(0, r'C:\Users\Vlade\lab\research\term_bringup')
    from list_maps import parse
    p = parse(bytes(buf))
    for m in p['maps']:
        if want in m['selfname']:
            return m['fo']
    raise SystemExit(f'map {want!r} not found')


m01 = find_map_by_selfname(read, 'm01')
m00 = find_map_by_selfname(read, 'm00')
struct.pack_into('<I', read, m01 + PLANE, 237)
struct.pack_into('<I', read, m00 + PLANE, 238)
struct.pack_into('<I', read, m01 + ASSIGN, 0x38d341dc)
open(READ_OUT, 'wb').write(read)
print('  read  sha256', sha256(read), 'subtype', struct.unpack_from('<I', read, 8)[0])
print('  (read is a CANDIDATE only: generic-read resolver also needs the z-run)')

print()
print('profile entries:')
print(f'  .zeroTemplateSHA256 = "{sha256(zero)}"')
print(f'  .readTemplateSHA256 = "{sha256(read)}"  # candidate, unvalidated')
