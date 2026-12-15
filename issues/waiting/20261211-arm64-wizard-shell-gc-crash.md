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
timing-dependent). The mechanism is not arch-specific (LP #2172586 is
an amd64 report); arm64 under TCG hits it more often because the
startup window during which the GLib worker can emit the warning is
longer.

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

## Root cause (confirmed 2026-12-11)

The crash is gjs calling SpiderMonkey GC from GLib's worker thread.

- `comm="gmain"` on the faulting thread: GLib's worker
  (`g_thread_new("gmain", glib_worker_main, ...)`) has a null
  `TlsContext`, so mozjs's `CurrentThreadCanAccessRuntime()` is false.
- Call path: `glib_worker_main` -> memory-monitor source ->
  `g_memory_monitor_base_send_event_to_user()` ->
  `g_main_context_invoke_full(NULL, ...)` -> `send_event_cb` ->
  `g_signal_emit_by_name("low-memory-warning")` -> gjs's handler
  (`gjs/context.cpp`, still present in 1.90.2/master) ->
  `JS::NonIncrementalGC()` -> `GCRuntime::collect()` ->
  `checkCanCallAPI()`.
- `g_main_context_invoke_full()` is documented to run the callback
  directly when the calling thread owns the context, and with a
  `NULL` context it can run inline in the calling thread when the
  default context is unowned - exactly the startup case while the
  shell is running JS. The callback therefore runs on `gmain`, not
  the JS owner thread.
- First boot is the window: `GMemoryMonitor` (poll backend) fires a
  warning while gnome-shell is still starting, before the main loop
  owns the default context. GDM then retries up to its hardcoded
  `MAX_DISPLAY_FAILURES` (5) and gives up permanently.

Confirmed on amd64 (KVM, 2026-12-11) with a host-gdb backtrace of the
faulting thread, same assertion and same `gmain` caller chain:

    #0 MOZ_CrashSequence(line 4664)
    #1 GCRuntime::checkCanCallAPI GC.cpp:4664
    #2 GCRuntime::collect GC.cpp:4753
    #4 JS::NonIncrementalGC
    #5 g_closure_invoke
    #8 g_signal_emit_by_name "low-memory-warning"
    #9 send_event_cb gmemorymonitorbase.c:138
    #10 g_main_context_invoke_full (inline branch)
    #11 g_memory_monitor_base_send_event_to_user:168
    #12 g_memory_monitor_mem_ratio_cb -> g_timeout_dispatch
    #18 glib_worker_main gmain.c:6790

The precise startup window: the main thread was inside a nested
`GMainLoop` in
`g_dbus_connection_send_message_with_reply_sync` ->
`org.gnome.SessionManager.Setenv` in `meta_context_start`
(`main.c:767`), so the default context was unowned and the invoke ran
inline on `gmain`. It is not first-boot-only: a later GDM restart
reproduced it too.

Reproducer (amd64, ~12 s): boot 8 GiB to the initial-setup session,
run a memory hog until `MemFree/MemTotal < 0.4`, set
`user.slice CPUQuota=10%`, `systemctl restart gdm`; the new
`gnome-shell --mode=initial-setup` crashes about 12 s after exec
(remove the quota afterwards). Micro-repro without a VM:
`GIO_USE_MEMORY_MONITOR=poll gjs -c 'var i=0;for(;;)i++'` under the
same memory pressure, 3/3 in 10-11 s.

LP #2172586 is a **different signature**: a corrupted
`cx->stackRoots_[Shape]` during a main-thread idle GC at the same
library/version. It is a sibling, not this defect; this assertion
needs its own report/link.

## Fix

- Upstream gjs MR !1155 (opened 2026-12-14, updated 2026-12-15): in the
  `low-memory-warning` handler, attach an idle `GSource` to the
  thread-default main context captured at construction, and run
  `JS::PrepareForFullGC` + `JS::NonIncrementalGC` there. Pending warnings
  coalesce into one source (keeping the highest level), guarded by a mutex
  because the signal may arrive on any thread; `dispose()` destroys the
  source before JS teardown, so it holds no context reference. Do **not**
  use `g_main_context_invoke_full(NULL, ...)`, which runs inline when the
  default context is unowned, or `g_idle_add_once()`, which always
  attaches to the global default context and misses private
  thread-default contexts.
- The downstream interim patch (attached source on the captured
  context, coalesced, strong reference) ships in `gnome-desktop-runtime`
  as a pinned from-source part (gjs 1.88.0-1), verified on amd64 first
  and then built for arm64 by the repo's PR CI into a test snap; the
  arm64 gate consumes it through a default-off snap override. The
  upstream MR is the smaller replacement once it lands.
- GLib follow-up (not filed): `GMemoryMonitorBase` promises
  global-default-context delivery but uses an invocation API that can
  run the emission inline; fixing that would cover all consumers. The
  real fix belongs in the archive once the gjs MR (or the GLib change)
  lands; the snap part is the shippable interim.
- Not acceptable: weakening the mozjs assertion (concurrent GC would
  corrupt the heap), or raising GDM's failure limit (buys retries but
  each attempt still crashes).

## Verification

- Deterministic amd64 micro-repro:
  `GIO_USE_MEMORY_MONITOR=poll gjs -c 'for(;;)i++'` with
  `freeram/totalram < 0.4` SIGSEGVs on `gmain` within ~10-20 s on the
  stock library.
- Fix is accepted only with: 0 crashes over 10+ micro-repro runs, no
  gnome-shell SIGSEGV over ~20 fresh session attempts on an amd64
  image, and a clean arm64 gate run using the patched runtime snap.
- Upstream MR !1155 validation (2026-12-14): the new C test fails on
  stock master with SIGSEGV in the child and passes with the patch
  (both tests together under 0.1 s); the full gjs suite is 80/80. The
  10 s micro-repro is unchanged (stock 3/3 crash, patched 5/5 alive at
  15 s). The ~10 s floor is the poll backend's interval
  (`G_MEMORY_MONITOR_PSI_DEFAULT_SEC`), not allocation speed, so the
  test emits the warning from a non-owner thread instead.
- Upstream MR !1155 review update (2026-12-15): after ptomato said the
  weak-ref version was too complex and suggested `g_idle_add_once()`, the
  commit (7fc726ea) was simplified to one pending source owned and
  cancelled by `GjsContextPrivate`; the reply is note 2966694. Temporarily
  switching to `g_idle_add_once()` makes the private-context test fail
  (`low_memory_count` stays 0 because the idle is attached to the global
  default context), so the test distinguishes the two approaches.
  Local C API tests pass (92 + 156 subtests); the full local meson run is
  77/85 with only the 8 display-dependent GTK tests failing headless. CI
  pipeline 1165934 succeeds (including clang-tidy).

## Merged fix and gate verification (2026-12-11)

- Fix: gjs 1.88.0-1 patched to defer the low-memory GC to the captured
  thread-default main context (attached GSource; coalesced; source
  destroyed on dispose), carried as a pinned from-source part in
  `gnome-desktop-runtime`. PR #2 merged as `2fe0481` (rebase of
  `22d23c9`), so the rolling runtime snap now ships the patched
  `libgjs`.
- Micro-repro: stock 3/3 SIGSEGV on `gmain`; patched 0/10, with the
  deferred GC observed entering from `g_main_dispatch` on the owner
  thread.
- amd64 image: 20/20 GDM-restart initial-setup sessions alive, 5/5
  sessions with the deterministic trigger (memory pressure + CPU
  quota) alive after 60 s; the stock library aborts on the same
  trigger.
- arm64 gate runs `48702676625`, `48707569952`, `48713842986`,
  `48719547038` and the final production-asset run `48768049797`
  (strict `ubuntu_init` matching): every pass-diag has
  `coredumpctl list` empty and no
  SIGSEGV/`status=11`/`terminated abnormally` line. The original crash
  is gone; the final run also carries the first-session fixes.
- The strict gate still fails, but on a separate first-session /
  provd-path bug:
  `20261211-first-session-registration-provd-path.md`. That failure
  has no core and is not this crash.
- Upstream follow-up: gjs MR !1155 was opened on 2026-12-14 (AI-assisted,
  reviewed before posting). ptomato's first questions were answered in
  note 2965441; after review note 2966503 the MR was simplified to drop
  the weak ref and cancel one pending source in `dispose()`, and note
  2966694 answers the context/`g_idle_add_once()` question. The earlier
  reference branch is superseded. GLib's inline emission is noted there
  too. LP #2172586 is a different signature and needs its own
  report/link.

## Remaining questions

- Did a monitor event actually fire in the exact arm64 sessions? The
  old cores are gone; the micro-repro plus the patched-image result
  are the falsification test.
- Does it reproduce on real arm64 hardware, or only under emulation?
  No arm64 hardware was available; the fix targets the mechanism, not
  the emulation.

## Status

WAITING 2026-12-15 (downstream fix shipped; upstream MR updated and CI
passing). The patched gjs ships in the production
`gnome-desktop-runtime` snap and the strict arm64 gate passes with no
coredumps or SIGSEGV. Filed upstream gjs issue #767 and Launchpad bug
#2191714; gjs MR !1155 is open for review after the simplification to
cancel the pending source in `dispose()`. Note 2966694 answers the
review feedback and CI pipeline 1165934 passes. Waiting for the upstream
gjs fix or an Ubuntu SRU; move back to done/ when that lands.

## Public reports

- Launchpad (Ubuntu gjs): https://bugs.launchpad.net/bugs/2191714
- Upstream gjs issue: https://gitlab.gnome.org/GNOME/gjs/-/work_items/767
- Upstream MR (open, updated 2026-12-15):
  https://gitlab.gnome.org/GNOME/gjs/-/merge_requests/1155
- Earlier reply to maintainer's questions (note 2965441):
  https://gitlab.gnome.org/GNOME/gjs/-/work_items/767#note_2965441
- Review feedback on the first MR version (note 2966503):
  https://gitlab.gnome.org/GNOME/gjs/-/work_items/767#note_2966503
- Reply after the simplification (note 2966694):
  https://gitlab.gnome.org/GNOME/gjs/-/work_items/767#note_2966694
- Superseded reference branch (AI-generated, no human review):
  https://github.com/chris-bainbridge/gjs/tree/ai-assisted/low-memory-gc
