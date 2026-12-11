# arm64 first boot: the wizard shell crashes in GC and GDM gives up

## Impact / Priority

High on arm64: a first boot can end with **no wizard and no greeter**.
The initial-setup `gnome-shell` segfaults before registering with GDM;
GDM retries, then logs `GdmLocalDisplayFactory: maximum number of
display failures reached. Giving up.` and stops creating displays. The
machine stays up (serial console, SSH, snapd work) but the screen has
no session, so a user cannot provision the device.

Observed on the arm64 boot gate on 2026-12-10/11 (3-6 crashes per
boot, every run) and reproduced on a locally built arm64 image under
TCG (two crashes, then the third attempt succeeded, so it is
timing-dependent). amd64 does not crash in the same tests.

## Evidence

Serial console and GDM journal:

    Process <pid> (gnome-shell) of user 60578 terminated abnormally
      without generating a coredump
    Gdm: GdmDisplay: Session never registered, failing
    Gdm: GdmLocalDisplayFactory: maximum number of display failures
      reached. Giving up.

Cores (enabled with `build.sh --bake-coredumps`; see
`20261208-investigate-preseeding-first-boot.md` for why the image
needs `DefaultLimitCORE=infinity`):

- Two cores, same faulting PC, `SIGSEGV`, `si_addr=0x0`,
  `SEGV_MAPERR`.
- PC: `libmozjs-140.so.140.8.0` (from the session snap)
  `+0x62d6ec`, inside `js::gc::GCRuntime::collect`.
- The faulting instruction is a deliberate null write
  (`mov x0,#0; mov x1,#0x1238; str x1,[x0]`) — the `MOZ_CRASH` /
  `MOZ_REALLY_CRASH` pattern, carrying line/reason 4664.
- The return address (LR) is `libmozjs+0x62cf30`, immediately after a
  call to `js::CurrentThreadCanAccessRuntime(JSRuntime const*)`,
  branched to the crash stub when it returns false. So the release
  assertion that fires is:

      MOZ_RELEASE_ASSERT(CurrentThreadCanAccessRuntime(rt));

  i.e. a garbage collection was entered from a thread that is not the
  runtime's owner thread (or whose TLS context is not the runtime's).

Related upstream: LP #2172586 (gnome-shell 50.1 SIGSEGV in `JS_GC`,
libmozjs-140 140.8.0-4, Ubuntu 26.04) shows other GC-time crashes with
the same library and version; this looks like the same family
(GC triggered outside the main thread, e.g. by a memory-pressure
handler) rather than an image-specific fault.

## Method (how the evidence was obtained)

- Cores require `RLIMIT_CORE=infinity` for the session shell, which
  inherits it from PID 1, so the limits.d entries do not help: bake
  `DefaultLimitCORE=infinity` (system manager) and
  `Storage=external` (coredump.conf.d) into the image.
- Map the core's `NT_PRSTATUS` PC/LR through `NT_FILE` to a
  module+offset, then resolve with the matching `-dbgsym` (same
  build-id, from ddebs).
- `addr2line` has no line for the out-of-line crash stub, but the
  caller's LR lands inside `collect` where line info exists, and the
  preceding `bl` targets `CurrentThreadCanAccessRuntime`.

## Open questions

- Is the GC invocation from a non-main thread a gnome-shell/gjs bug
  (e.g. a memory-pressure or GC-trigger callback on a worker) or a
  consequence of the same libmozjs defect as LP #2172586?
- Does it reproduce on real arm64 hardware, or only under emulation?
  The gate runs TCG (no KVM on hosted arm64 runners); the local
  reproduction is also TCG. No arm64 hardware was available.
- GDM's failure budget: after N failed displays it gives up
  permanently. Even if the shell would succeed on the next attempt
  (as it did locally), GDM may already have stopped trying.

## Next steps

1. Report the assertion with the cores to LP #2172586 / upstream
   (GNOME gjs/gnome-shell) - the precise assertion and offsets are in
   this file.
2. Try a workaround to confirm the trigger: disable parallel GC or the
   memory-pressure-triggered GC in the image/session and see whether
   the crash disappears.
3. Do not paper over it in the gate: the gate correctly fails when
   there is no wizard.
