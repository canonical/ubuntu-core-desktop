# Benchmark SquashFS vs EROFS for AI model snaps

## Impact / Priority

Priority when opened: Medium. The first dictation after an idle period
waits for the speech model to load; the earlier Myna VM work observed
about 4 s for the 812 MB Parakeet int8 model. On a small-RAM machine,
loop-mounted images can also keep two copies of the same model in page
cache, adding reclaim, swap or OOM pressure. The measurements below
separate the image-format and mount-path effects: Track A was stopped
by its Phase 0 gate, and Track B found a clear win for EROFS loop with
loop DIO under memory pressure. This issue records the plan, Phase 0
triage and full Track B results.

## Summary and recommendation

**Track A was stopped by its Phase 0 kill gate.** SquashFS `-noD` with
loop DIO (`A3`) did not save time over the locally repacked shipped
compression (`V0L`); it was about 0.5 s slower on both CPU payloads,
with no memory or PSI pressure at 4 GiB. The full Track A sweep was
not run.

**Track B: EROFS loop with loop DIO (`B4`) is the only arm that meets
the structural checks.** On a 12 GiB guest under a 3 GiB reclaimable
working set and swap, `B4` engaged true `O_DIRECT`, kept cache
amplification at 0.007x, avoided reclaim and allocation stalls, and
loaded the 4.68 GB model in 2.30 s median, 25-28% faster than shipped
SquashFS lzo (`B0`) and uncompressed SquashFS (`B2`), and 74% faster
than SquashFS `-noD` with loop DIO (`B3`). `B5` (file-backed EROFS with
`-o directio`) failed the `O_DIRECT` gate with `EINVAL` and was slower
(4.27 s); it does not justify file-backed mounting for this workload.
The performance case is for EROFS loop support with loop DIO, not for
file-backed EROFS.

## Background

The earlier EROFS investigation in
`20261128-investigate-erofs-zstd-for-snaps.md` found that almost all
desktop boot gains came from replacing xz/lzo with SquashFS zstd, not
from EROFS itself. That work also found an erofs-utils corruption bug
when `-Efragments` and `-Eztailpacking` are combined and recorded a
file-backed direct-I/O use-after-free in the kernel (CVE-2026-23224).
This experiment asks a different question: whether large AI model
weights packaged as snap components benefit from a different format or
mount path.

Myna's inference snaps ship model weights as separate snap components.
`myna-whisper`'s CPU engine offers only `tiny`, `base` and `small`; the
`large-v3` and `large-v3-turbo` models are offered only by the
`nvidia-gpu` engine. The `myna-whisper` `small` component contains FP16
weights, but its CPU manifest sets `MODEL_COMPUTE_TYPE=float32`, so the
runtime upcasts them while loading. `myna-parakeet`'s CPU component is
an int8 ONNX model of about 812 MB installed.

The current inference snaps are SquashFS images with `lzo`
compression. Stock snapd mounts them through loop devices with
direct-I/O off. Loop reads can therefore populate both the backing
file's page cache and the filesystem's page cache. SquashFS has no
file-backed mount and does not implement `direct_IO`, so an
`O_DIRECT` reader such as `llama.cpp` cannot bypass SquashFS page
cache even with uncompressed data blocks. EROFS supports direct I/O on
uncompressed inodes and supports file-backed mounts with `-o directio`
for the backing file. EROFS's file-backed `directio` avoids the
backing-file cache; it does not remove EROFS's own page cache unless the
reader also uses `O_DIRECT`.

Related Myna context:

- `20261211-verify-myna-dictation-in-vm.md`
- `20261212-myna-first-run-briefing.md`
- `20261211-myna-session-integration-anomalies.md`

## Method

All measurements run one VM at a time, with QEMU block storage using
`cache=none` and `aio=io_uring` (fall back to `aio=native` only if
`io_uring` is unavailable). Guest reads must bypass the host page cache
and reach the physical host NVMe/SSD. No RAM disk or `tmpfs` may hold
the VM base image or any per-run overlay. This deliberately differs
from the earlier boot harness, which used a RAM overlay and
`cache=unsafe`; that shortcut is invalid for I/O and cache measurements.
Every image is fsynced before a run.

The harness logs, for every arm and run: guest kernel version and
config, host filesystem and mount options, QEMU command line, `losetup
-l -O NAME,DIO,BACK-FILE`, mount fstype/source/options, and the mount
view inside the service's mount namespace. A host bind mount is not
accepted as proof that the confined service sees the arm; the service's
mount namespace must show the expected source, options, loop backing
file (or absence of a loop device) and content hash.

Every image is checked for full tree fidelity, not only file contents:
file types, modes, ownership, symlinks, hardlinks, xattrs and component
metadata are compared with the source tree. EROFS images are extracted
with `fsck.erofs` and verified against the source. `-Efragments` and
`-Eztailpacking` are not combined unless a patched erofs-utils contains
the fix for `erofs/erofs-utils#64`.

EROFS file-backed mounts require a kernel with
`CONFIG_EROFS_FS_BACKED_BY_FILE`. CVE-2026-23224 affects file-backed
`directio` mounts on 6.12 before 6.12.72, 6.13 through 6.18.10, and
6.19.0; it is fixed in 6.12.72, 6.18.11 and 6.19.1, and 7.0 is
unaffected. Record the exact guest kernel and whether the fix is
present. Test file-backed EROFS without `directio` as a control.

### Pre-registered plan

Before measured runs, commit `PLAN.md` with the exact arms, models, VM
profiles, sample size `N`, randomisation seed, mount and verification
assertions, host-contention rules and decision rules. The Track B plan
is `PLAN.md` commit `318e101411c7ce0d8927d6d586e7891a2971fcaa`. Phase 0
sizes `N` and the background working set. Each track has one primary
test: Welch's t-test with Holm correction across that track's primary
arm family. Runs are independent because each trial uses a fresh VM
boot; if boots are reused, the analysis uses cluster-level means.
Medians, IQRs and effect sizes are reported alongside the primary
test.

Host invalidation covers CPU, NVMe I/O and memory pressure, not only
CPU. A 1 Hz host monitor invalidates a run if another workload exceeds
the pre-registered CPU threshold, if host I/O pressure/utilisation
exceeds its threshold, or if host memory pressure threatens the VM.
Invalid runs are replaced up to the pre-registered cap; otherwise they
are recorded as missing.

### Track A Phase 0 gate

Run 3-5 repeats on the `myna-whisper small` and `myna-parakeet int8`
components, measuring absolute model-load time, service cgroup
`cpu.stat`, `Cached` growth and PSI. If moving from `V0L` (locally
repacked shipped compression) to `A3` (SquashFS `-noD` with loop DIO)
saves less than about 0.5 s on model load and shows negligible
memory/PSI pressure, record the numbers here and skip the full Track A
VM sweep so effort goes to Track B.

### Track B Phase 0 gate

Pin a `llama.cpp` commit and verify its `-lm`/`--load-mode` and
`-lzm`/`--lazy-mode` flags and fallback behaviour. Run a footprint
measurement with minimal context to size the model and reclaimable
background working set. Verify `O_DIRECT` end to end before measured
runs.

## Experimental Matrix

### Track A: Myna model components

Shipped CPU components only:

- `myna-whisper` `small` (FP16 component, `MODEL_COMPUTE_TYPE=float32`
  upcast on CPU).
- `myna-parakeet` int8 ONNX component.

`large-v3` and `large-v3-turbo` are not included on the CPU path; they
are GPU-tier models and forcing them on CPU would not test a shipped
configuration.

Arms:

| arm | format and mount |
|---|---|
| `V0` | asserted store component, shipped compression (product reference) |
| `V0L` | local repack with shipped compression (decision baseline) |
| `A1` | SquashFS zstd, 128 KiB blocks |
| `A2` | SquashFS `-noD`, standard loop |
| `A3` | SquashFS `-noD`, loop with `losetup --direct-io=on` |
| `A4` | EROFS uncompressed weights, loop with loop DIO |
| `A4_nodio` | EROFS uncompressed weights, loop without loop DIO (control) |
| `A5` | EROFS uncompressed weights, file-backed with `-o directio` |
| `A5_nodio` | EROFS uncompressed weights, file-backed without `directio` (control) |

`V0L` is the decision baseline because local repacks are unasserted and
can differ from `V0` in provenance. `A1` is the codec arm. `A2` and
`A3` isolate loop DIO from compression. `A4`/`A4_nodio` and
`A5`/`A5_nodio` isolate loop DIO and the file-backed `directio` option.
Current-product arms (`V0L`, `A1`, `A2`) are kept distinct from
capability probes (`A3`, `A4`, `A5` and their controls), which require
snapd/systemd changes.

Scenarios, after `sync && echo 3 > /proc/sys/vm/drop_caches`:

1. **Cold-cache idle reload:** daemon already running, model unloaded.
   Whisper CPU declares `sleep-idle-seconds: 300`. Parakeet's CPU
   manifest does not declare it, so verify the behaviour and either set
   the option explicitly or record that this scenario is unavailable;
   do not assume idle unload.
2. **Cold service start:** service stopped, drop caches, start service,
   send a request.

Trigger inference with a fixed short clip in batch mode
(`dev/transcribe.py --batch` or an equivalent guest-side client) so
audio duration does not dominate. Primary latency is a server-side
model-ready timestamp; `progress.phase` is secondary until its
semantics are verified. The transcript is compared with the reference
for correctness.

VM profiles: 2 vCPU / 4 GiB and 4 vCPU / 8 GiB. Optional storage
sensitivity check on the largest CPU payload with QEMU read bandwidth
throttled.

### Track B: Large GGUF direct I/O under tight unified memory

Test the one AI workload where EROFS has a structural kernel advantage
over uncompressed SquashFS: loading a multi-GB GGUF model with
`llama.cpp -lm dio` under a tight RAM ceiling. SquashFS has no
`direct_IO`; `O_DIRECT` should fail and `llama.cpp` should fall back to
buffered reads. EROFS should allow true `O_DIRECT` on uncompressed
inodes.

Payload: one single-file quantized GGUF sized after the Phase 0
footprint run. Phase 0 found that the 4.68 GB Qwen2.5-7B-Instruct
Q4_K_M model already uses about 79% of an 8 GiB guest, so the full
sweep uses 4 vCPU / 12 GiB with a 3 GiB reclaimable background working
set, putting `OS + background + model_anon + KV/compute buffers` at
about 75% of RAM. Use minimal context `-c 512`. No FUSE split shim.

Memory-pressure conditions:

- **Clean ceiling:** OS and `llama.cpp` only.
- **Tight ceiling:** a reclaimable, non-`mlock`ed background memory
  holder sized from Phase 0. Touch the background buffer before and
  immediately after model load to measure whether buffered SquashFS
  reads evict or swap the active working set while `O_DIRECT` EROFS
  leaves it resident.

Primary swap configuration: swap on, using a fixed 4 GiB swapfile on
the same `cache=none` disk, so every arm completes and exposes
`pswpin`/`pswpout`, major faults and latency cliffs. `swapoff` is only a
short secondary OOM-boundary probe if needed, not the primary metric.

Arms:

| arm | format and mount |
|---|---|
| `B_ext4` | raw GGUF on guest ext4 (O_DIRECT control) |
| `B0` | SquashFS shipped compression, standard loop |
| `B2` | SquashFS `-noD`, standard loop |
| `B3` | SquashFS `-noD`, loop with loop DIO |
| `B4` | EROFS uncompressed weights, loop with loop DIO |
| `B4_nodio` | EROFS uncompressed weights, loop without loop DIO (control) |
| `B5` | EROFS uncompressed weights, file-backed with `-o directio` |

`B5_nodio` was dropped from the full sweep after Phase 0; its Phase 0
result is recorded above. The full sweep ran the primary `-lm dio
-lzm off` matrix; the `-lm none` and clean-ceiling checks were not run.
Load modes, each after `sync && echo 3 > /proc/sys/vm/drop_caches`:

- `-lm none -lzm off`: buffered read into anonymous memory, no mmap,
  no lazy mmap of large tensors.
- `-lm dio -lzm off`: direct I/O read into anonymous memory.

`B_ext4` proves the guest kernel/virtio stack supports `O_DIRECT`; it
is a control, not a deployable snap arm.

#### Mandatory O_DIRECT verification gate

Before trusting `-lm dio` timings:

1. Run an aligned-buffer `O_DIRECT` read probe (for example
   `open(O_DIRECT)` plus `preadv` into a page-aligned `mmap`) and
   `statx(STATX_DIOALIGN)` if available on every arm; record exact
   pass/fail and errno. Cross-check with
   `dd if=<mounted-gguf> of=/dev/null bs=1M count=4 iflag=direct`, but
   do not treat a `dd` EINVAL alone as proof: Phase 0 found coreutils
   `dd` passing an unaligned buffer even on ext4, while an aligned
   probe succeeded.
2. Capture the `llama.cpp` stderr load-mode line and any fallback
   warning for every run.
3. Verify the model file descriptor actually has `O_DIRECT` via
   `strace` or `/proc/<pid>/fdinfo`, and verify `/proc/<pid>/maps` has
   no GGUF mapping under `-lm none -lzm off`.
4. Confirm `Cached` stayed flat on `B_ext4`, `B4` and `B5` under
   `-lm dio`.

Phase 0 used `B5_nodio` to separate file-backed mount behaviour from
`directio`; both failed userspace `O_DIRECT` with `EINVAL`, so
`B5_nodio` was not repeated in the full sweep. `B4_nodio` remains as
the loop-DIO control.

## Metrics and telemetry

Sample every 100 ms during the load window. Do not use `MemFree` as a
primary metric. Capture baseline, peak and settled snapshots.

Track A:

- `model_load_ms`: request to server-side model-ready timestamp.
- `e2e_ms`: request to final transcript.
- `/proc/meminfo`: `MemAvailable`, `Cached`, `Active(file)`,
  `Inactive(file)`, `AnonPages`, `SUnreclaim`.
- Service cgroup v2: `memory.peak`, `memory.current`, `memory.stat`.
- Cache amplification: `(peak Cached - baseline Cached) /
  model_file_bytes`.
- PSI: `/proc/pressure/memory` and `/proc/pressure/io` deltas.
- CPU: `/proc/stat` and service cgroup `cpu.stat`.
- Disk I/O: `/sys/block/<guest-dev>/stat` sectors read, service cgroup
  `io.stat`, and `/proc/<pid>/io` where useful.
- Artifact size and mkfs wall/CPU time.

Track B adds:

- `load_time_ms` from `llama.cpp` load completion, separated from
  prompt evaluation.
- Cache amplification ratio.
- Min `MemAvailable`, peak `AnonPages`, swap I/O, reclaim counters,
  PSI memory/I/O deltas and OOM kill count.
- Background re-touch latency after model load.

## Decision rules

### Track A

Two separate questions:

1. Does stopping weight compression (`A2`/`A3` vs `V0L`) produce a
   user-visible win (at least 20% faster `model_load_ms` or at least
   0.5 s saved, and/or avoiding at least 1x model-size `MemAvailable`
   loss, within the artifact-size budget)?
2. Does EROFS (`A5`) beat the best SquashFS control (`A2`/`A3`) by
   enough to justify snapd/Store EROFS support on inference workloads
   alone?

The Phase 0 kill gate may stop the full sweep before either rule is
applied.

### Track B

The pre-registered primary comparison is `B4` against `B0`, `B2` and
`B3` with `-lm dio`; the primary endpoint is process start to the
model-ready marker. Report five explicit pass/fail checks rather than
one combined rule:

1. `O_DIRECT` genuinely engaged, with no silent fallback, on `B4` and
   `B5`; confirmed unsupported on `B2`/`B3`.
2. Cache amplification ratio `<= 0.15x` on `B4`/`B5` versus `B2`/`B3`.
3. Swap/reclaim avoidance (`pswpout`, PSI, background re-touch latency)
   under the tight RAM ceiling.
4. `load_time_ms` improvement of at least 20% versus the best SquashFS
   control (`B2`/`B3`), with Holm-corrected `p < 0.001`.
5. `B5` versus `B4`: judge whether file-backed EROFS beats loop+DIO
   EROFS on performance. If they match, performance justifies EROFS
   loop support only; file-backed mounting remains a separate
   non-performance trade-off (no loop devices, `dm-verity`).

## Deliverables

| Track | Deliverables |
|---|---|
| A: Myna model components | Repack and fidelity scripts, VM/guest harness, 100 ms telemetry, raw CSVs, analysis, report section |
| B: GGUF direct I/O | Pinned `llama.cpp` build, GGUF/image arms, `O_DIRECT` gate, memory-pressure and swap harness, telemetry, raw CSVs, analysis, report section |
| Shared | Pre-registered `PLAN.md`, QEMU launch config, 100 ms collector, analysis script, final issue report |

The final report uses the same structure as the earlier EROFS issue:
Impact / Priority, Summary and recommendation, Background, Method,
Results, Other findings, Limitations and Reproducing. A Resolution
section is added only when the issue is closed.

## Results

### Phase 0 triage (2026-12-20)

Track A ran on a 2 vCPU / 4 GiB guest, kernel 7.0.0-43-generic,
with `cache=none` and `aio=io_uring` on NVMe-backed storage. The
whisper and parakeet components were locally repacked with the shipped
lzo compression (`V0L`) and as SquashFS `-noD` mounted through a
loop device with direct-I/O on (`A3`). Model load was measured from the
request to the server's `phase=ready` event after `drop_caches`; the
first whisper repeat included a cold runtime start and was excluded
from the steady-state median.

| model | arm | load_ms repeats | median | cache amp | PSI memory | min MemAvailable |
|---|---|---|---|---|---|---|
| whisper small | V0L | 4587 (warm-up), 1286, 785, 602, 511, 495 | 602 ms | 2.0x | 0.00 s | 1122-1295 MB |
| whisper small | A3 | 1405, 1093, 1090, 1089 | 1091 ms | 1.0x | 0.00 s | 1126-1242 MB |
| parakeet int8 | V0L | 2641, 2347, 2325 | 2347 ms | 1.8x | 0.00-0.03 s | 1168-1196 MB |
| parakeet int8 | A3 | 3003, 2901, 2783 | 2901 ms | 1.0x | 0.00 s | 1096-1187 MB |

`A3` did not save time: it was about 0.5 s slower on both models.
The double-caching effect was visible (2x to 1x `Cached` growth), but
on 4 GiB there was no memory or PSI pressure. Parakeet's load is
dominated by userspace CPU (about 1.6-1.9 s user time); whisper's user
time is about 0.35 s. The Track A kill gate therefore fires: the full
Track A VM sweep is skipped. These numbers are a triage result, not a
pre-registered decision.

Track B pinned `llama.cpp` commit `6a72ead8115d` (build `b13559`). The
`-lm`/`--load-mode` and `-lzm`/`--lazy-mode` flags were verified, and
`-lm none -lzm off` did not map the GGUF (empty `/proc/<pid>/maps`
model match). The model was Qwen2.5-7B-Instruct Q4_K_M (4,683,074,240
bytes) on an 8 GiB / 4 vCPU guest, kernel 7.0.0-43-generic, with
`cache=none` and `aio=io_uring`. All arms used `-lm dio -lzm off`,
minimal context `-c 512`, and one token.

| arm | O_DIRECT open/read | llama direct I/O | cache amp | load_ms | PSI memory |
|---|---|---|---|---|---|
| B_ext4 raw ext4 | pass | yes | 0.01x | 2757 | 0.00 s |
| B0 SquashFS lzo loop | EINVAL | fallback | 0.94x | 3548 | 0.08 s |
| B2 SquashFS -noD loop | EINVAL | fallback | 0.93x | 5992 | 1.13 s |
| B3 SquashFS -noD loop DIO | EINVAL | fallback | 0.71x | 9599 | 0.02 s |
| B4 EROFS loop DIO | pass | yes | 0.01x | 3718 | 0.00 s |
| B4_nodio EROFS loop | pass | yes | 0.73x | 2359 | 0.02 s |
| B5 EROFS file-backed directio | EINVAL | fallback | 0.73x | 3585 | 0.00 s |
| B5_nodio EROFS file-backed | EINVAL | fallback | 0.97x | 2265 | 0.01 s |

The key Phase 0 findings are:

- **Only EROFS loop with loop DIO (`B4`) engaged true `O_DIRECT`.**
  `B5` and `B5_nodio` failed `O_DIRECT` with `EINVAL` on kernel
  7.0.0-43-generic; the file-backed `directio` mount option does not
  make files inside the EROFS mount support `O_DIRECT`. `B5` therefore
  cannot pass Track B check 1 on this kernel. The full sweep should
  keep `B5` as a measured fallback arm and treat EROFS loop support as
  the candidate for O_DIRECT workloads.
- **SquashFS `O_DIRECT` is unsupported** on `B0`, `B2` and `B3`, as
  expected; `llama.cpp` fell back to buffered I/O. `B3` was much slower
  than `B0` (9.6 s vs 3.5 s) with loop DIO on.
- **Cache avoidance works on `B4`** (0.01x vs 0.71-0.94x), but on an
  unpressured 8 GiB guest `B4` was not faster than `B0` and was slower
  than raw ext4 and `B4_nodio`. The tight-memory sweep is still needed
  to test swap/reclaim avoidance.
- **Memory sizing:** on `B_ext4`, `-lm dio` peaked at 5.16 GB
  `AnonPages` and 4.69 GB RSS, leaving only 1.69 GB `MemAvailable` on
  an 8 GiB guest (about 79% of RAM in use with no background holder).
  An 8 GiB guest is too tight for this 7B model plus a reclaimable
  background working set. Before the full sweep, use a 12 GiB guest
  with about 3 GiB of reclaimable background (about 70-75% of RAM) or
  choose a smaller GGUF for 8 GiB.
- **Tooling:** `llama.cpp`'s `common_perf_print: load time` is not the
  model load time (it reported about 91 ms while the process spent
  about 2.4 s loading weights). Use process start to the model-ready
  marker (for example `llama threadpool init`), not that field.
- **`dd iflag=direct` false-failed** on ext4 in the guest because the
  coreutils buffer was not aligned; an aligned `preadv` probe
  succeeded. The mandatory gate must use an aligned-buffer probe (and
  `dd` only as a cross-check), not treat `dd` EINVAL alone as proof
  that the filesystem rejects `O_DIRECT`.

### Full Track B sweep (2026-12-20)

The pre-registered plan is `PLAN.md` commit
`318e101411c7ce0d8927d6d586e7891a2971fcaa`. The guest was 4 vCPU /
12 GiB, kernel 7.0.0-43-generic, with `cache=none` and `aio=io_uring`,
a 4 GiB swapfile on the same data disk, and a 3 GiB reclaimable
(non-`mlock`ed) background working set. Nine boots ran all seven arms
once each in randomised order (seed 20261220). Valid runs after the
host CPU/I/O/memory invalidation rule: `B_ext4` 9, `B0` 9, `B2` 8,
`B3` 10, `B4` 9, `B4_nodio` 9, `B5` 9. `B2` has one missing run after
the contention window; `B3` has one extra valid replacement run.

Primary load time is process start to the live `llama threadpool init`
marker. `B4` versus the primary SquashFS family:

| arm | n | load ms median (IQR) | B4 faster by | Welch p | Holm p | Cohen d |
|---|---:|---|---:|---:|---:|---:|
| `B4` | 9 | 2302 (2265-2392) | - | - | - | - |
| `B0` | 9 | 3206 (2947-3453) | 28.2% | 3.07e-04 | 3.07e-04 | 2.73 |
| `B2` | 8 | 3086 (2968-3149) | 25.4% | 1.47e-07 | <1e-06 | 5.76 |
| `B3` | 10 | 8765 (8674-8877) | 73.7% | 1.26e-16 | <1e-15 | 31.6 |

Controls: `B_ext4` 2372 ms (IQR 2325-2419), `B4_nodio` 2362 ms
(2327-2389), `B5` 4271 ms (4016-4291). `B4` is within noise of raw
ext4 and `B4_nodio`; `B5` is 85.5% slower than `B4` (Welch p=3.6e-06).

Median per-arm metrics (cache amplification uses the 4,683,074,240-byte
GGUF; block stats are over the load window):

| arm | image bytes | cache amp | retouch before/after ms | pswpout | pgsteal pages | allocstall | PSI mem ms | read IOPS | avg read bytes | sectors read |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| `B_ext4` | 4,683,074,240 | 0.007x | 14.9 / 14.9 | 0 | 0 | 0 | 0 | 3745 | 529,587 | 9,188,120 |
| `B0` | 4,669,251,584 | 0.539x | 15.6 / 130.1 | 3 | 3,809,786 | 89 | 46.6 | 487 | 3,296,362 | 10,103,592 |
| `B2` | 4,682,420,224 | 0.536x | 15.0 / 129.9 | 1 | 3,826,948 | 48.5 | 46.1 | 509 | 3,317,953 | 10,202,508 |
| `B3` | 4,682,420,224 | 0.530x | 14.8 / 14.7 | 0 | 1,117,862 | 0 | 5.7 | 4149 | 131,939 | 9,372,092 |
| `B4` | 4,683,079,680 | 0.007x | 14.8 / 15.2 | 0 | 0 | 0 | 0 | 3979 | 514,026 | 9,193,232 |
| `B4_nodio` | 4,683,079,680 | 0.548x | 14.9 / 129.8 | 0 | 1,106,406 | 11 | 10.4 | 596 | 3,431,528 | 9,403,192 |
| `B5` | 4,683,079,680 | 0.539x | 14.9 / 15.0 | 0 | 1,066,440 | 0 | 0.34 | 8438 | 130,536 | 9,184,736 |

`pswpin` was zero and major faults during the post-load re-touch were
essentially zero in every arm. The pressure on `B0`/`B2` was therefore
mostly page-cache reclaim and allocation stalls, not swap-in: `B0` and
`B2` still show ~3.8M pages stolen, 48-89 allocation stalls, ~46 ms of
memory PSI, and a ~130 ms post-load re-touch against ~15 ms before.
`B4` has none of these, and its post-load re-touch is unchanged.

The five pre-registered checks:

1. **`O_DIRECT` genuinely engaged:** `B4` passed the aligned probe and
   showed `O_DIRECT` in `/proc/<pid>/fdinfo` in 9/9 runs. `B5` failed in
   0/9; `B2`/`B3` also failed as expected. **B4 pass; B5 fail.**
2. **Cache amplification <= 0.15x:** `B4` 0.007x, `B5` 0.539x, `B2`/
   `B3` about 0.53x. **B4 pass; B5 fail.**
3. **Swap/reclaim avoidance:** `B4` has zero `pswpout`, zero
   `pgsteal`, zero `allocstall`, zero memory PSI and no re-touch
   slowdown. `B0`/`B2` fail this check; `B3` and `B5` avoid the
   re-touch slowdown but fail other checks. **B4 pass.**
4. **Load time >= 20% faster than the best SquashFS control:**
   `B4` is 25.4% faster than `B2` and 73.7% faster than `B3`, with
   Holm-corrected p < 0.001. **Pass.**
5. **`B5` versus `B4`:** `B5` is 85.5% slower and fails `O_DIRECT`.
   **No performance case for file-backed EROFS; only EROFS loop
   support is justified by this workload.**

#### Why `B0`/`B2` differ and why `DIO=1` is slower

The full sweep did not reproduce the Phase 0 single-run `B2` slowdown:
`B2` (3086 ms) is slightly faster than `B0` (3206 ms). Their images
differ by only 13,168,640 bytes (0.28%), and their block statistics are
similar: `B0` averages 3.30 MB per read at 487 IOPS and 10.10M sectors;
`B2` averages 3.32 MB at 509 IOPS and 10.20M sectors. The Phase 0
5.99 s `B2` value was a single unpressured run and is superseded.

With loop DIO on, `B3` drops to 131,939-byte average reads and 4149
IOPS, and its load time rises to 8.77 s. The backing layer has lost
readahead/merging, so the same 4.68 GB image becomes many small
requests. `B5` shows the same small-request pattern (130,536 bytes,
8438 IOPS, 4.27 s) because `-o directio` applies to the backing-file
read. `B4` keeps 514,026-byte average reads at 3979 IOPS and stays at
2.30 s, matching raw ext4. `B4_nodio` gets 3.43 MB reads and 2.36 s
but pays for it with backing-file cache, 0.548x amplification and the
130 ms re-touch.

#### `B5` `EINVAL` root cause

Upstream EROFS `fs/erofs/data.c` `erofs_file_read_iter()` takes the
direct-I/O path only when `inode->i_sb->s_bdev` is non-NULL:

    if ((iocb->ki_flags & IOCB_DIRECT) && inode->i_sb->s_bdev) {
        ...
        return iomap_dio_rw(...);
    }
    return filemap_read(iocb, to, 0);

A file-backed EROFS mount has no block device (`s_bdev == NULL`), so
userspace `O_DIRECT` is not supported and the open/read probe returns
`EINVAL`. `-o directio` only makes EROFS's own backing-file read use
direct I/O into EROFS's page cache (`fs/erofs/fileio.c`). That explains
why `B5` reduced Phase 0 cache amplification from 0.97x (no `directio`)
to 0.54x, not to the 0.007x seen on `B4`. `B5` stays in the matrix as
a failing control.

## Other findings

- `llama.cpp`'s `common_perf_print: load time` is not the model load
  time; it reported about 91 ms while the process spent about 2.4 s
  loading weights. The primary endpoint must be process start to the
  model-ready marker (`llama threadpool init`).
- `dd iflag=direct` false-failed on ext4 in the guest because the
  coreutils buffer was not aligned. An aligned `preadv` probe succeeded;
  the gate uses the aligned probe and logs `dd` only as a cross-check.
- Host contention was significant: many otherwise complete runs were
  invalidated by host CPU, NVMe I/O PSI or host memory pressure causing
  QEMU swap growth. Valid counts after replacement are shown above.
- `B4` matched raw ext4 load time (2302 ms versus 2372 ms) and avoided
  all reclaim; `B4_nodio` matched it in time but paid with backing-file
  cache and the 130 ms re-touch.
- The `B5` `EINVAL` is an upstream EROFS limitation, not a mount-option
  mistake: `erofs_file_read_iter()` requires `s_bdev` for userspace
  `O_DIRECT`. File-backed `-o directio` only affects the backing read.

## Limitations

- **Track A has no full sweep.** Its Phase 0 triage used three to five
  repeats on a 4 GiB guest and stopped at the kill gate; the numbers are
  triage evidence, not a pre-registered comparison.
- **Unequal Track B sample sizes.** `B2` has n=8 and `B3` has n=10 after
  host-contention invalidation and replacement; the other arms have n=9.
  `B2` is missing one run.
- **One guest kernel and one model.** Results are for kernel
  `7.0.0-43-generic` and Qwen2.5-7B-Instruct Q4_K_M on QEMU with
  `cache=none`; other kernels, filesystems and models were not tested.
- **Swap pressure was mild.** `pswpout` stayed small (median 0-3 pages);
  most pressure was page-cache reclaim and allocation stalls. The
  post-load re-touch still separated the arms, but it did not reproduce
  heavy swap thrashing.
- **Synthetic background holder.** The 3 GiB working set is a
  reclaimable anonymous mapping, not a real desktop session; its
  re-touch time measures residency under pressure, not application
  latency.
- **Secondary conditions not run.** The `-lm none` and clean-ceiling
  checks were left out of the full sweep; Phase 0 and the primary
  `-lm dio` matrix carry the result.
- **VM, not physical hardware.** Absolute times and block statistics
  are from one host; relative ordering is the measured result.

## Reproducing

The pre-registered plan is `PLAN.md` commit
`318e101411c7ce0d8927d6d586e7891a2971fcaa`. Harness scripts, raw
per-run JSON results and host logs accompany the investigation.

The images were built from the same single-file GGUF tree with:

    mksquashfs . B0.img -noappend -comp lzo -b 131072 \
      -no-fragments -no-progress -no-xattrs -all-root
    mksquashfs . B2.img -noappend -comp lzo -b 131072 \
      -no-fragments -no-progress -no-xattrs -all-root -noD
    mkfs.erofs B4.img .

`B3` used the `B2` image with `losetup --direct-io=on`; `B4` used the
EROFS image with `losetup --direct-io=on`; `B5` used the EROFS image
with `mount -t erofs -o ro,nodev,directio`; `B4_nodio` used the EROFS
image with loop DIO off. Each run used `cache=none`, `aio=io_uring`,
a 4 GiB swapfile on the data disk, a 3 GiB reclaimable background
mapping, and `llama.cpp` commit `6a72ead8115d` with `-lm dio -lzm off
-c 512 -n 1 -p Hello --no-warmup -no-cnv`.

## Resolution (2026-12-21)

Closed after the Track B sweep. Track A stopped at its Phase 0 kill
gate; the full sweep was skipped. Track B found that EROFS loop with
loop DIO (`B4`) is the only arm that meets the structural checks:
true `O_DIRECT`, 0.007x cache amplification, no reclaim or allocation
stalls, and a 25-28% faster model load than shipped SquashFS lzo and
uncompressed SquashFS under memory pressure. File-backed EROFS (`B5`)
failed `O_DIRECT` with `EINVAL` and was slower, so it does not justify
file-backed mounting for this workload. No code change was made in
this repo; the measurements and recommendation are recorded above.
