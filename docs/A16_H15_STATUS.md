# A16 / H15 bring-up status — definitive findings

Device: **iPhone15,4**, iOS 27.0 beta 3 `24A5380h` (`24A5380h`), kernel
`xnu-13432.0.50.502.2~2/RELEASE_ARM64_T8120`, native ANE **H15**
(`Firmware/ane/h15_ane_fw_themis_d7x.im4p`). Kernelcache sha256
`6b26d7d1b20a89135ffae54a...` (`kernelcache.release.iphone15b`).

## What is already wired up

* **Profile row `iphone15,4-24A5380h` exists** in `sources/krw/target_profile.m`
  (line ~544) with kernel addresses derived by `tools/target_profile.py`,
  `hwxCPUSubtype = 6`, plane geometry (`readSinkLowPlane 235/236`,
  `writeLowPlane 91/92`), scratch window and `host_statistics64` cache
  (`bulkReadControlBase = hostVMInfo64ControlBase + 0xf0`), and it references
  the **H16** templates (`read_template`, `write_max_template`,
  `write_exact6_template`, `zero_template`) with a 7→6 retarget.
* `krw.m` has H15 acceptance branches (`h15Completed`, subtype-6 zero/max
  post-load acceptance).
* On-device `ANECCompile` works (dlopen `ANECompiler.framework`), producing
  valid **native subtype-6** `.hwx` for `h15g/h15/...` from the public seed.

## The blocker: no native H15 carrier, and the H16 retarget panics

Retargeting the shipped H16 carriers' header `cpusubtype` 7→6 is a **byte-level
lie**: it changes only the header, while the `__runtime` program text stays
serialised for arch 17 (H16). The arch-8 (H15) parser then reads a different
task-descriptor layout and the load panics the kernel. This is deterministic
and must not be repeated blindly.

### Why a simple byte transform cannot fix it

Compiling the **same** MIL seed (`tools/model_building/h18_zero_seed.mil`) for
`h15g` (arch 8) and `h16g` (arch 17) gives files that differ not only in a few
metadata bytes but across the whole compiled program text region
(`~0x8000..0x86d0`). Example (device, compiler `zin_ane_compiler v10.23.3`,
identical seed):

```
@0x0008  subtype  06 vs 07          (header)
@0x0170           68 vs dc
@0x4f0c..0x50fc   a few descriptor bytes
@0x8012..0x86d1   large instruction/descriptor re-encoding
```

So the `__runtime` is **recompiled per arch**; it is not a reversible field
transform. Producing an arch-8 carrier requires an arch-8-aware compilation
*from source MIL*.

## Which carrier source graphs are actually public

`Revealer-team/Terminus` (commit `b5756377`) ships only prebuilt `.hwx`
carriers for H12/H16/H18 and one model-building helper
(`build_h18_zero_template.cpp`) whose input is a compiled seed. Embedded
compile-path strings inside the shipped carriers reveal the private sources:

| carrier | size | embedded source |
|---|---|---|
| `zero_template.hwx` / `read_template.hwx` (H16) | 0x10000 | `…/disposable-ane-audit/native-27-input-source/model.mil` |
| `write_max_template.hwx` / `write_exact6_template.hwx` (H16) | 0x14000 | `…/ipad-a17pro-research/artifacts/ane-h16-two-procedure/model.mil` |
| `zero_h18_template.hwx` (H18) | 0x14000 | (two-procedure H18 build; from the **public** `h18_zero_seed.mil`) |

* The **H18 zero** carrier is built by patching the *public* `h18_zero_seed.mil`
  compiled form (`build_h18_zero_template.cpp`): it sets `m01`→type
  `0x00080002`/plane 105, `m00`→`0x00080001`/plane 106, `t1`→plane 104,
  `t0`→plane 103, and retargets their symbol-group relocations. The seed itself
  is public.
* The **H16 read/write/zero** carriers come from `native-27-input-source/model.mil`
  and `ane-h16-two-procedure/model.mil` — **not in any public repo** (code search
  for `native-27-input-source`, `ane-h16-two-procedure`, `disposable-ane-audit`
  returns nothing). `KRWCloneMLIRBase64` is only a tiny compiler-service envelope
  (a 2-input `add`), not the exploit graph.
* Upstream's device table has **no A16 / iPhone15,x row**. Support is explicitly
  tied to an exact device+build; profiles and models are never assumed portable.

## On-device compiler constraint

The in-process `ANECompiler.framework` on `24A5380h` reports
`supports_bonded_networks=false` and emits only **single-procedure** graphs.
The shipped H18 zero carrier is a **two-procedure** (bonded+nonbonded) form,
so an exact repro of the H18 recipe on-device is not possible either — only the
single-procedure projection (12 maps) is reachable. `h18g` is not a valid
on-device target (`rc=22`, "Invalid target name"); valid `g` targets are
`h15g/h16g/h14g`.

## What full A16 support requires

1. An **arch-8 (H15) exploit carrier set** — read / write-max / exact-write /
   zero — compiled for `h15g`. The two non-zero carriers' source MILs are
   private; the zero carrier *could* in principle be re-derived from the public
   `h18_zero_seed.mil`, but only as a single-procedure graph whose structural
   equivalence to the two-procedure H18 carrier is unproven.
2. **Validation** of the profile's per-device ANE geometry (the parser's
   table-index → saved-register mapping that pins planes 235/236, 91/92,
   105/106). That mapping must be RE'd out of `AppleH11ANEInterface` in the
   exact kernelcache (IDA/Zword), exactly as the authors did per device row.

Loading a mis-pinned carrier is an OOB parser write by design and panics the
kernel, so each candidate carrier must be validated on hardware.

## Conclusion

The profile and the on-device toolchain are ready. The remaining work is a
**carrier-synthesis + per-device ANE-geometry RE project** of the same size the
Terminus authors did for every supported row, and it fundamentally needs the
private arch-8 carrier MIL (or an equivalent from-scratch H15 graph). A blind
byte-retarget of the H16 carriers cannot work and demonstrably panics.
