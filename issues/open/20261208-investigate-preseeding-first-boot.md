# Preseed the image to cut first-boot time

## Impact / Priority

Medium. Every image built by this repo seeds snapd from scratch on its
first boot: AppArmor profiles are compiled, mount units and the snapd
state database are created, and GDM is ordered behind
`snapd.seeded.service`. The user watches a blank/splash screen for that
whole time.

Measured/known costs today (see
`20261125-apparmor-profile-setup-slow-single-threaded.md`):

- ~90 s to seed on a fast laptop;
- ~2-3 min in the CI gate VM with 4 vCPUs;
- 20+ min on a contended CI runner (the pathological case).

No functionality is lost, but this is the dominant first-boot UX cost
and the reason the CI boot gate needs a 30-minute budget.

## What preseeding does (verified against the code we ship)

`ubuntu-image snap --preseed` runs the expensive half of snapd's
first boot at image build time:

- It creates a chroot from the base snap (`image/preseed/preseed_linux.go`,
  `prepareCore20Mountpoints`), loop-mounts the base and snapd snaps,
  mounts tmpfs/proc/sysfs/devtmpfs/securityfs, bind-mounts the writable
  tree and the prepared seed, and runs the seed's own snapd inside it
  (`chroot <dir> /usr/lib/snapd/snapd`, `SNAPD_PRESEED=1`).
- That run installs the seed snaps, generates the snapd state database,
  writes systemd units and **compiles the AppArmor profiles with
  `SkipKernelLoad`** (the same compile that dominates first-boot
  seeding), and builds the kernel drivers tree.
- It then tars the writable tree into
  `system-seed/systems/<label>/preseed.tgz` (`createPreseedArtifact`)
  and signs a `preseed` assertion describing it
  (`systems/<label>/preseed`).

No snap blobs are duplicated: the tarball holds generated state and
caches (tens of MB), the snaps stay on the seed partition.

At boot, snap-bootstrap sees `preseed.tgz` and unpacks it into
ubuntu-data instead of running the seed change; the kernel drivers tree
is skipped too (`needsKernelSetup ... && !preseed` in
`cmd/snap-bootstrap/cmd_initramfs_mounts.go`). Note that UC26+ already
installs and runs in the SAME boot, so preseed does not remove a reboot
here - the "extra reboot removed in newer snapd" point does not apply to
this project.

Correctness notes:

- The preseed assertion is verified at first boot against the model:
  its brand/model/series/system-label must match and its authority-id
  must be in `model.PreseedAuthority()` (defaults to the model brand-id).
  Our `ci/account-key.assert` account-id IS the model brand-id, so the
  project's existing `test` key can sign it - but the signing key must be
  available to the build that runs preseed.
- Preseeding works with `grade: dangerous` and unasserted snaps:
  `asserts/preseed.go` permits omitting the snap id (revision defaults
  to x1) and the preseed tests use a dangerous model. Unasserted snaps
  are NOT a blocker by themselves.

## The real blocker: local --snap inputs and preseed ordering

A local `--snap` input is resolved against the Store by sha3-384 digest
(`image.deriveInfoForLocalSnaps`), so a byte-identical upload makes the
seed carry store assertions - see
`20261201-store-assertions-deny-polkit-wedge-seeding.md`. Without
preseed that is repaired AFTER ubuntu-image returns, by rewriting
`options.yaml` in the built image with `tools/unassert-store-snaps.py`.

Preseeding runs inside the same ubuntu-image invocation, i.e. before
that repair, so with the stock builder it installs such a snap as
asserted and applies the store declaration's policy at BUILD time. The
observed failure (2026-12-08) is:

    cannot preseed: installation denied by "dbus-a11y" slot rule of
    interface "dbus"

Splitting the build at a state-machine boundary does not work:
`preseed` is not a ubuntu-image state at all
(`--until=preseed` fails with "state preseed is not a valid state
name"); it runs inside the `prepare_image` state, which calls
`image.Prepare` with `Preseed: true` (see ubuntu-image
`internal/statemachine/snap_states.go`). There is therefore no point
between seed creation and preseed where the rewrite could run.

Fix implemented (2026-12-08): `tools/preseed-builder/`. The problem is
entirely in ubuntu-image's embedded copy of snapd's `image` package
(ubuntu-image is a classic snap with snapd linked as a Go library; the
host snapd, the `snap` CLI and the in-image core-desktop snapd fork are
not involved). The builder clones a pinned ubuntu-image + snapd,
applies a small patch adding `image.Options.KeepLocalSnapsUnasserted`
(and a `--keep-local-snaps-unasserted` flag), and builds. build.sh
passes that flag for `--preseed`, so local `--snap` inputs reach the
seed as `unasserted` from the start - no repack, no post-build repair,
no store dependency. Only `--preseed` needs this builder; normal builds
keep using stock ubuntu-image.

The long-term fix is upstream: snapd's `image` package should offer
this option (and ubuntu-image expose it) so the pinned builder can be
dropped. That gap is the same one recorded in the 2026-12-01 issue.

## Root: what needs it, and how a developer can run preseed locally

Preseed needs root for things that cannot be emulated in a user
namespace: loop mounts of the base/snapd snaps, fresh sysfs/securityfs/
devtmpfs mounts, and chroot. Verified empirically on this host: in
`unshare -r`, tmpfs mounts but proc, sysfs, securityfs and loop mounts
are all denied (AppArmor userns restrictions and the loop-device
namespace), so a rootless preseed is not available without patching
snapd's mount set.

Decision: `--preseed` is opt-in and enabled for CI/release builds;
normal local builds stay unprivileged. For local testing, build.sh runs
the ubuntu-image call through ONE privileged command, a root-owned
wrapper for `ubuntu-image snap ... --preseed` (`tools/ucd-preseed`),
and prints installation instructions for a scoped, passwordless sudo
grant on that wrapper only (never on ubuntu-image itself or on
build.sh). The wrapper is narrow (fixed behaviour, one output-dir
argument, the caller's HOME for the signing key, chowns the result
back) but the grant is still root-equivalent: preseed executes the
snapd binary from the seed as root, so anyone able to write the build
inputs can obtain root. The message says so and points at a disposable
VM/container as the safer option.

## Implementation (2026-12-08)

- `tools/preseed-builder/`:
  - `pinned` fixes the ubuntu-image tag and the snapd commit it pins;
  - `patches/` carries the two changes (snapd `image` package option,
    ubuntu-image flag);
  - `build.sh` shallow-clones both into `dev/preseed-builder/`
    (gitignored, survives `rm -rf build`), applies the patches, builds
    with the environment's Go caches, writes a stamp, and with
    `--install` copies the binary root-owned to
    `/usr/local/libexec/ubuntu-core-desktop/ubuntu-image`.
  - Nothing machine-local is baked into the scripts: caches come from
    the environment, the tree lives under the gitignored `dev/`.
- `tools/kernel-apparmor-features.sh`: captures the target kernel's
  AppArmor ABI instead of the build host's. It extracts the `.linux`
  section from the kernel snap's UKI (`objcopy --dump-section`, with a
  PE-section parser fallback when binutils lacks the target), boots
  that kernel under QEMU with a tiny static-busybox initramfs, copies
  `/sys/kernel/security/apparmor/features` to tmpfs (securityfs files
  report size 0, so tarring them directly stores empty files), and
  sends the tree back over the serial console. Supports amd64 and
  arm64 (`--arch`, default host): arm64 `.linux` is a zstd `zimg`
  payload, decompressed before boot; the arm64 QEMU machine is
  `virt` with `console=ttyAMA0`.
- `build.sh --preseed`:
  - opt-in flag; requires the installed builder and fails fast (before
    the long pre-image steps) with instructions when it is missing or
    lacks the flag;
  - captures the target kernel's AppArmor features automatically when
    `--apparmor-features-dir` is omitted: resolves the model's kernel
    snap/channel, downloads that snap (or the pinned `--revision`),
    runs `tools/kernel-apparmor-features.sh --arch <arch>`, and pins
    the downloaded kernel revision so the features and seeded kernel
    match. `--apparmor-features-dir` remains an explicit override;
    there is no host-ABI fallback;
  - passes `--preseed --keep-local-snaps-unasserted
    --preseed-sign-key <key> --apparmor-features-dir <dir>`;
  - requires either real UID 0 or a working privileged path: a passwordless
    sudo grant on `/usr/local/sbin/ucd-preseed` (installed or repo
    copy), or unconstrained passwordless sudo. When none exists it
    FAILS with the scoped-sudo instructions rather than silently
    producing an unpreprocessed image;
  - the ubuntu-image call (and only that call) goes through
    `tools/ucd-preseed <build-dir> snap ...`;
  - the old guard remains: if a local snap still resolved to a store
    revision, a preseeded build refuses unless
    `--allow-store-asserted-snaps` is given (belt and braces for a
    stale or wrong builder).
- `tools/ucd-preseed`: the root-only wrapper. Executes the fixed
  installed binary (PATH fallback for a stock builder), clean
  environment, the invoking user's HOME for the preseed signing key,
  and chowns the build directory back. It never accepts a binary path
  argument (that would make the scoped grant root for any program).
- `.github/workflows/build-image.yaml` (GNOME amd64 and arm64) and
  `.github/workflows/build-image-kde.yaml` (KDE amd64): parse the
  model's kernel snap and `default-channel`, download that snap on
  every run, generate the features, and pass
  `--revision <name>:<rev>` plus `--apparmor-features-dir` to both the
  boot-gate and published builds. The features are not cached or
  committed; a moved channel cannot leave stale features. The same
  workflows install the pinned preseed builder (Go + Actions cache,
  with a separate arm64 key because the binary is
  architecture-specific), import the `PRESEED_SIGNING_KEY` secret into
  the runner's `~/.snap/gnupg`, check loop devices, and add
  `--preseed --preseed-sign-key test` when the key is present. Fork PRs
  do not receive secrets, so their gate builds stay non-preseeded;
  release builds fail early if the secret is missing.

## Target-kernel AppArmor features (2026-12-09)

The 2026-12-08 preseeded image compiled profiles against the BUILD
host's AppArmor ABI. That is not a harmless mismatch: the target
pc-kernel 7.0.0-44 exposes 67 feature files including `network_v9_skb`,
`ipc` and `userns_create`, while this 7.4-rc2 host exposes 50 and
lacks the `network` marker - exactly the preseed log's
"some kernel features are missing: network".

`tools/kernel-apparmor-features.sh` now captures the target ABI
directly from the kernel snap. On this host it boots pc-kernel 3935
(`26/stable`, amd64) in ~2.0 s with KVM and writes a 67-file directory
with domain ABI 1.2 and policy versions v5-v9. The workflow generates
it from the model's kernel revision on every image run; `build.sh`
fails a `--preseed` build without it.

A full preseed build with that directory and `--revision
pc-kernel:3935` succeeded. The preseed log now says "all features are
available" instead of "some kernel features are missing: network"; the
image booted to GDM in 28.7 s with no new denial classes compared with
the host-ABI run. The seed still shows `x1` for every local snap, a
12.2 MB `preseed.tgz`, and `pc-kernel 3935`.

On 2026-12-09 the tool was extended to arm64 and verified against
arm64 pc-kernel 3964 (`26/stable`): the UKI `.linux` is a zstd `zimg`
payload (decompressed before boot), and the tool reports the same 67
feature files, domain ABI 1.2 and policy versions v5-v9. The arm64
image job now generates the directory natively on the
`ubuntu-26.04-arm` runner (CI run `48403494421`).

## Verification: time saved on a first boot (measured 2026-12-08)

These numbers measured only as far as GDM; the preseeded session did
not actually start at the time. See "Re-measured after the preseeded
session fix (2026-12-09)" below for the session-inclusive numbers.

Final measurement, after the builder landed: both images built from
identical inputs, **unmodified** local snaps (no repack, no
`--allow-store-asserted-snaps`), same QEMU/KVM VM (8 GiB, 4 vCPU), each
booted from a fresh copy, autologin user baked in. Guest-monotonic
milestones plus wall clock from QEMU start:

| milestone            | baseline (no preseed) | preseeded |
|----------------------|----------------------:|----------:|
| `snapd.seeded`       |              88.0 s  |   23.0 s  |
| `gdm.service` active |              96.0 s  |   28.0 s  |
| `graphical.target`   |              96.0 s  |   28.0 s  |
| wall: qemu -> ssh    |              93.6 s  |   28.6 s  |
| wall: qemu -> gdm    |             102.2 s  |   35.0 s  |

First boot to GDM: ~102 s -> ~35 s wall clock (2.9x faster), and the
seed itself 88 s -> 23 s. Earlier runs (including one where the two
store-matched snaps were repacked by hand, before the builder existed)
gave the same picture within a few seconds: baseline ~110-119 s to GDM,
preseeded ~35-45 s.

Re-run on 2026-12-09 with target-kernel AppArmor features and the
kernel pinned to pc-kernel 3935: 28.7 s wall to GDM, `snapd.seeded` at
16.5 s, and no "kernel features are missing" warning (the preseed log
reports "all features are available"). The preseeded profile set was
loaded with no new denial classes versus the host-ABI run.

The preseeded seed is exactly the shape the repair tool used to
manufacture, produced up front:

    - name: geoclue
      unasserted: geoclue_2.7.2-2ubuntu3.snap
    - name: ubuntu-desktop-a11y
      unasserted: ubuntu-desktop-a11y_20261130+gitd7c6bb8.snap

`seed.manifest` shows `x1` for every local snap, no post-build repair
ran, and the seed carries `systems/<label>/preseed.tgz` (12.6 MB) plus
the signed `preseed` assertion. At boot the journal shows
`apply preseed data` at ~5.8 s and the precompiled AppArmor profiles
being *loaded* at ~11.9 s; no seed change runs.

Caveats for this measurement:

- AppArmor profiles in the 2026-12-08 measurement were compiled
  against the BUILD host's kernel features (the preseed log says
  "apparmor is enabled but some kernel features are missing: network"
  on a 7.4-rc2 host while the image ships pc-kernel 7.0.0). The
  target-kernel capture tool landed on 2026-12-09; `build.sh --preseed`
  now refuses to build without it. The 2026-12-09 re-run used the
  generated directory and no longer warns (see above).
- The preseeded build ran with the model's `test` key signing the
  preseed assertion; CI needs that key (or a `preseed-authority` in the
  model).

## Re-measured after the preseeded-session fix (2026-12-09)

The 2026-12-08 numbers above measured only as far as GDM. The preseeded
session did not actually start then, so the real gain (and the real
cost of the snapd fix) needed a re-measurement. Both images were built
from identical inputs with the patched snapd (`2bd57036db`), in the
same privileged LXD container, and booted with the same QEMU/KVM
settings (4 GiB, 4 vCPU, `cache=unsafe`). Guest-monotonic milestones
come from `systemctl show -p ActiveEnterTimestampMonotonic`,
`/proc/<pid>/stat` and `loginctl show-session`.

Build time (wall, `build.sh` only; store-snap fetch included):

| build                  | runs                | median |
|------------------------|---------------------|-------:|
| baseline (no preseed)  | 46 s, 48 s          |  47 s  |
| preseeded              | 84, 85, 87, 96 s    |  86 s  |

So preseeding now costs ~39 s per build, up from ~26 s before the fix:
the extra time is the preseed-time `setup-profiles` for the hook-free
gadget connections (the fix that makes the session work).

First boot (guest-monotonic, seconds since kernel start):

| milestone            | baseline (no preseed) | preseeded | saving |
|----------------------|----------------------:|----------:|-------:|
| `snapd.seeded`       |                92.6 s |   18.7 s  | 73.9 s |
| `gdm.service` active |               100.8 s |   26.6 s  | 74.2 s |
| seat0 session        |               101.1 s |   26.8 s  | 74.3 s |
| `gnome-shell` start  |               103.5 s |   29.0 s  | 74.5 s |

Wall clock from QEMU start: ~109 s -> ~35 s to `gnome-shell`.

Warm boot (second boot, both images already seeded): `gnome-shell`
starts at ~8.0 s (baseline) and ~7.9 s (preseeded); preseeding makes no
difference there, as expected.

Net first-boot effect: ~39 s more build time buys ~74 s off the first
boot to a working session, and the published image no longer shows a
broken GDM-only boot.

## KDE and arm64 preseeding (2026-12-09)

Both are now wired:

- **arm64 (GNOME)**: the `image-arm64` job installs the preseed builder
  (separate arm64 Actions cache key), imports the key, checks loop
  devices, generates features from the arm64 kernel snap, and passes
  `--revision`, `--apparmor-features-dir` and `--preseed` to its build.
  `tools/kernel-apparmor-features.sh` now supports amd64 and arm64: it
  extracts the UKI `.linux` section (`objcopy`, or a PE-section parser
  fallback), decompresses the arm64 zstd `zimg` payload, boots it with
  `qemu-system-aarch64 -machine virt` (TCG; hosted arm64 runners have
  no KVM) and reads securityfs. Verified locally on amd64 against arm64
  pc-kernel 3964: 67 feature files, domain ABI 1.2.
  The one-shot `boot-gate-arm64.yml` tier B now builds its key-variant
  image with preseed and the features, so it validates the preseeded
  wizard session; tier A's seed milestone also accepts the colored
  `Finished ...snapd.seeded.service` line a preseeded boot prints.
- **KDE**: `build-image-kde.yaml` now installs the preseed builder,
  imports the key, checks loop devices, generates features from the
  KDE model's kernel, and passes `--preseed` plus the features dir to
  both the gate and published builds. The existing `plasmashell`/seat0
  boot gate is the validation.

Local KDE check: a preseeded `--desktop kde --user gate --autologin`
image built with the patched snapd has all the
`plasma-desktop-session` system connections (`systemd-user-control`,
`systemd-user-environment`, `desktop-launch`, `login-session-*`, ...)
marked `by-gadget`; the plasma session profile has 14
`org.freedesktop.systemd1` rules; first boot reaches a `gate` session
on `seat0` running `plasmashell` under
`startplasma-wayland`/`kwin_wayland`. The remaining plasmashell/
powerdevil D-Bus denials (UDisks2 `GetManagedObjects`, PolicyKit
`Changed`) are pre-existing KDE interface gaps, not preseed-related.

The arm64 preseeded image built and published in CI (run
`48403494421`); the KDE gate passed (`48410185310`, "autologin session
running plasmashell") and the preseeded KDE image was published. The
one-shot arm64 tier B gate (`48410222253`) builds and boots a
preseeded key-variant image to validate the wizard session; it is
dispatch-only because a TCG boot is slow. It FAILED on 2026-12-10; the
next section has the evidence. Treat arm64 preseeding as built but not
gate-verified.

## arm64 tier B gate failure (2026-12-10)

Run `48410222253`, job `148683461849`: the image built in 3.5 min with
`--preseed --preseed-sign-key test` (the workflow's tier B
invocation), then the boot step ran its full 240-minute budget and
failed with `FINDING: sshd never came up within 14400s of boot`. It
never reached the seeded-system or wizard assertions, so this run says
nothing about the wizard gate itself. The serial console shows:

- `snapd.seeded.service` ran ~23 min (still running at 9 min 50 s,
  finished ~1390 s), then GDM started.
- `ssh.service` started at ~1390 s and
  `snapd.sshd-keygen.service` succeeded, so sshd was up inside the
  guest; the failure is the guest's network path or its state, not
  sshd.
- The initial-setup shell crashed six times: `Process <pid>
  (gnome-shell) of user 60578 terminated abnormally without generating
  a coredump`, `Failed to start org.gnome.Shell@initial-setup.service`,
  then a burst of `Failed to start dbus.service - D-Bus User Message
  Bus`, repeating every ~90 s with a new transient uid (60578 to
  60583). After the sixth attempt the messages stop, i.e. the session
  came up (the same sequence, with two crashes, was reproduced locally;
  see "arm64 reproduction attempt" below).

The 23-minute `snapd.seeded` is NOT evidence that the preseed was
skipped. The build log shows the preseed running to completion
("starting to preseed UC20+ system", then snapd stops and ubuntu-image
continues), and the published arm64 image from the same workflow
(`gnome-arm64-latest`, run `48477023744`) does contain
`systems/20261210/preseed.tgz` (15.7 MB) and the signed `preseed`
assertion; verified by reading the seed partition out of the image.
Timing cannot settle it either: a preseeded arm64 boot under TCG still
spends ~2.5 min in `snapd.seeded` on a fast host, so the tier B value
(13 min) is within TCG-runner variation.

## arm64 reproduction attempt (2026-12-10)

Local TCG boots of the same image shapes:

- **Published preseeded arm64 image** (same run and manifest): SSH
  answers at ~4 min with `Permission denied (publickey,password)`, as
  expected without baked keys. The network path works, and the image
  applies its preseed (`snapd.seeded` ~2.5 min, no seed change).
- **Locally built key-variant arm64 image** (same model, same snap
  assets, `--ssh-authorized-keys`, `--root-password`, no preseed):
  cold seed 27 min, SSH at ~28 min, and the wizard's
  `gnome-shell --mode=initial-setup` SEGVs twice
  (`code=dumped, status=11/SEGV`, ~114 MB peak, ~14 s each) before the
  third attempt succeeds; the wizard then shows the Welcome page and
  SSH stays reachable throughout the crash loop. So the tier B
  "crash loop" is a slow-start race that self-heals, not a permanent
  failure.
- The same SSH symptom as tier B (connect and banner timeouts while
  QEMU stays alive) was reproduced locally only when the host's swap
  was exhausted by other VMs, which starves the guest: the gate's
  symptom is consistent with a resource-starved guest, and the tier B
  boot (23 min to seed, 6 shell crashes) took ~4x longer than the same
  shape here.

Conclusion: the image, preseed and network path are fine on both
architectures; the tier B failure was not reproducible and the
remaining variable is the arm64 runner (memory/CPU, or a networking
quirk of that job). The gate could not distinguish these because it
captured no guest state.

Diagnostics added (commit `bfac80d`): the key-variant build now bakes
a per-run random root password, the serial console is a socket chardev
that QEMU still logs to `serial.log`, and on an SSH or seeded-system
failure the gate logs in on ttyAMA0 with `ci/serial-diag.py` to dump
addresses, routes, listening sockets, failed units, the ssh unit
status and the journal, uploaded as `serial-diag.txt`. The next tier B
run will therefore say whether the guest had a lease, whether sshd was
accepting, and whether it was starved.

Not reproduced on amd64 either (2026-12-10): a locally built amd64
image with the same model and snap generation (cold-seeded, gate's
`virtio-gpu-pci` device) and the published amd64 image from the same
run and manifest both boot to a working wizard: gnome-shell
`--mode=initial-setup` plus `ubuntu_init` on `seat0`, zero crashes.

Related but different crashes:
`20261120-flutter-wizard-chord-off-segv.md` (ubuntu_init segfaults on
screen-reader chord off) and
`20261120-first-boot-session-startup-errors.md` (the wizard session's
teardown burst); neither covers a gnome-shell SEGV at session start.

## Gate status (2026-12-11): plumbing fixed, two real bugs found

The gate now gets past its own plumbing and reaches the assertions:
build, boot, SSH, seeded run mode, the snap set, the variant base,
`modeenv mode=run`, single boot and a store install/remove all pass.
It fails on the wizard for a real reason, and sometimes earlier on the
network:

- the arm64 initial-setup shell crashes inside SpiderMonkey GC
  (`MOZ_RELEASE_ASSERT(CurrentThreadCanAccessRuntime)`), GDM retries
  and then gives up: `20261211-arm64-wizard-shell-gc-crash.md`;
- a first-boot race between systemd-networkd and NetworkManager can
  leave the guest with no IPv4 address:
  `20261211-first-boot-networkd-networkmanager-race.md`.

Gate changes live on branch `arm64-gate-diag` (not merged): serial
console diagnostics on failure (`ci/serial-diag.py`, root password,
socket chardev), a 45-minute no-IPv4 checkpoint, the pager fix, the
seat0 session selection, the `journalctl --list-boots` header fix, the
`cowsay` -> `jq` store probe, and `build.sh --bake-coredumps` for
crash evidence.

## Asserted-snap blocker (still open for the published path)

The builder keeps *local* `--snap` inputs unasserted, which is what the
dangerous pipeline needs. Images built from the signed/published model
have no local `--snap` inputs: their snaps are asserted by design, and
there the fork's base declaration still blocks `ubuntu-desktop-a11y`.

Crucially, the a11y snap **is** in the store in the way that matters,
even though it is not published: `GET /v2/snaps/info/ubuntu-desktop-a11y`
404s, but the digest assertion and the declaration exist and are served
to anonymous clients:

    snap-revision 1, snap-id b2ougH5ZFBz1GeJfzOqvTDUVo4icdPn6
    snap-size 79929344 (identical to our local build)
    publisher LPZapuqAZz1LDcI5btXlI7FUz6v2S6TY8, uploaded 2026-12-01

and the denial comes from a rule **we** added, not upstream
(`297a9ead55`, 2026-11-19, `interfaces/builtin/dbus.go`):

    deny-installation:
      slot-attributes:
        name: org\.a11y(\..*)?

So this is a latent bug independent of preseed: as soon as the a11y snap
is consumed asserted (publish/refresh), first boot wedges. The base
declaration cannot express "deny except our snap" (a matching deny is
checked first and there is no id negation, `interfaces/policy/policy.go`),
so the options are:

1. a snap-declaration slot rule from the store (a declaration rule
   replaces the base rule for that snap) - forum store-requests;
2. drop the deny and rely on `deny-connection` plus the build-time
   `assert_single_a11y_bus_provider` check;
3. keep the deny and never assert the snap (not viable for publishing).

Precedent for the likely store answer: the plasma-desktop-session thread
where reviewers told the KDE packagers to update the base declaration in
their snapd fork instead of asking the store.

## Reproducing / build-host notes

- Build and install the preseed-capable ubuntu-image once:
  `tools/preseed-builder/build.sh --install` (root-owned, one command;
  clones pinned sources into `dev/preseed-builder/`, no machine-local
  paths baked in).
- Generate the target-kernel AppArmor features (once per kernel
  revision):

      snap download pc-kernel --channel=26/stable
      tools/kernel-apparmor-features.sh \
          --kernel-snap pc-kernel_<rev>.snap \
          --output "$TMPDIR/apparmor-features"

- Preseed the image with `build.sh --preseed
  --apparmor-features-dir "$TMPDIR/apparmor-features"
  --revision pc-kernel:<rev>` (add `--preseed-sign-key` if the signer
  is not `$SNAP_SIGN_KEY`/`test`). The output seed shows `x1` for every
  local snap and an `unasserted:` entry in options.yaml; no post-build
  repair runs.
- In a root-capable disposable environment (tested: a privileged LXD
  container) the build runs the whole ubuntu-image call as root:
  the base/snapd snaps are loop-mounted, so the container needs loop
  device nodes and device-cgroup permission for them (`mknod /dev/loopN
  b 7 N` plus an LXC device allow) - without that, preseed fails with
  "failed to setup loop device".
- Preseed building cost on this host: before the session fix the same
  inputs took 44.8 s without and 71.0 s with `--preseed` (~26 s extra);
  after the fix the re-measured medians are 47 s and 86 s (~39 s extra),
  see "Re-measured after the preseeded-session fix" below. On a CI
  runner the AppArmor compile is the known slow part (20+ min in the
  pathological case), so that cost moves from the boot gate into the
  image build.

## Preseeded session failure: deferred gadget connections (2026-12-09)

The first preseeded CI gate run (`48325671412`) reached GDM but never
started `gnome-shell`. The confined session aborted after
`snap.ubuntu-desktop-session.ubuntu-desktop-session` was denied
`GetUnit`, `ResetFailed` and `StartUnit` on the systemd user bus. The
same failure reproduced on a locally built preseeded image.

Two independent snapd bugs caused it:

1. `overlord/ifacestate` deferred **all** gadget connections to first
   boot when any connection had an interface hook, and generated the
   preseeded profiles before those connections. The session profile
   had no `org.freedesktop.systemd1` rules at all.
2. During preseeding the interface manager starts with an empty state,
   so it never selected the `snapd` system-snap mapper. Gadget
   connections using the `system:` slot nickname were resolved to
   `core`, which has no implicit slots on UC26, and were silently
   dropped. `snap connections` showed the session's
   `systemd-user-control`, `systemd-user-environment`,
   `gdm-session-control`, `desktop-launch` and `login-session-*`
   plugs unconnected even though they were in `gadget.yaml`.

Both are fixed in the snapd fork (`canonical/ubuntu-core-desktop-snapd`,
commit `2bd57036db`, `desktop/26`):

- hook-free connections, and a `setup-profiles` task for them, run
  during preseeding before `mark-preseeded`; only hook-bearing
  connections and the final `setup-profiles` are deferred to first
  boot;
- the system mapper is selected when a snapd snap is set up after the
  manager has started.

Verified on a locally built preseeded image with the patched snapd:

- the preseeded session profile has 17 `org.freedesktop.systemd1`
  rules (was 0);
- the preseeded `conns` state has all six session system connections
  marked `by-gadget`;
- first boot reaches SSH in ~20 s and a `gate` session on `seat0`
  running `gnome-shell` in ~25 s, with no `gnome-session` `ANOM_ABEND`
  or systemd D-Bus denials;
- a warm reboot also comes back with `gnome-shell` on `seat0`.

The gate was correct to assert the session, not just GDM: the earlier
"GDM active" measurement missed this entirely.

## Preseed chroot drops polkit plugs (2026-12-19)

A preseeded image's first-boot wizard hangs on the identity page after
"Next" (spinner forever). `ubuntu_init` logs an unhandled gRPC INTERNAL
error from provd `CreateUser`:

    failed to create user: Not authorized: ... AppArmor policy prevents
    this sender from sending this message ... label="snap.accountsservice.accounts-daemon (enforce)"
    interface="org.freedesktop.PolicyKit1.Authority" member="CheckAuthorization"

The accountsservice profile has only the polkit `Changed` receive rule,
no `CheckAuthorization` send rule. The preseeded `state.json` records:

    snap "accountsservice" has bad plugs or slots: polkit (cannot use
    "action-prefix" attribute: "/usr/share/polkit-1/actions" is not writable)

The same warning appears for `udisks2`, `fprintd` and `bolt`; the gadget
connections for all four `*:polkit` plugs are ignored as missing plugs,
no provider polkit action XML is written, and no polkit client grants
are compiled.

Cause: during preseed, `image/preseed/preseed_linux.go` sets up the
chroot from the base snap and runs `handle-writable-paths` or
`systemd-tmpfiles`, but never applies the base `/etc/fstab` writable
bind mounts. `/usr/share/polkit-1/actions` therefore remains the
read-only base directory when snapd evaluates the polkit plug, so
`BeforePreparePlug` rejects it. A normal boot mounts those paths before
snapd starts.

Fix: `0003-snapd-image-preseed-mount-writable-fstab.patch` in
`tools/preseed-builder/patches/` parses the preseed chroot's `/etc/fstab`
after the writable tree is populated and bind-mounts every
`/writable/system-data/...` bind entry that is not already mounted and
whose source and target exist. This applies all base writable paths
generically, including the polkit directories and policy/rule writes.

Verified locally: patch applies to the pinned snapd tree, the
`image/preseed` Go tests pass, and `tools/preseed-builder/build.sh`
rebuilds `ubuntu-image`. Full preseeded image rebuild and first-boot
wizard verification are still pending. CI smoke tests do not exercise
wizard account creation: the amd64 gate pre-creates an autologin user
and the arm64 tier B gate only checks that `ubuntu_init` is running
(that gap is intentionally left for later).

Related but separate:
`20261123-accountsservice-snap-gdm3-apparmor-grants.md` (the autologin
custom.conf write grant).

## Open questions

- Preseed signing key for CI: the workflow expects the `test` brand key
  in `PRESEED_SIGNING_KEY`. Fork PRs cannot receive it, so their gate
  builds stay non-preseeded. A dedicated `preseed-authority` key would
  reduce the blast radius; it needs its account-key assertion in the
  seed and a re-signed model.
- AppArmor profile-set diff: target features are now captured and
  enforced, but still verify by diffing a preseeded profile set against
  a first-boot-compiled one (see the caveat above).
- KDE and arm64: implemented 2026-12-09. The one-shot arm64 gate is
  still the only arm64 session validation, because per-push TCG boots
  are too slow; consider a scheduled arm64 gate instead. Its first run
  failed (sshd never reachable in 240 min, plus an initial-setup
  gnome-shell SEGV race that self-heals); guest-state diagnostics are
  now built into the gate (`bfac80d`), so a rerun will be conclusive.
  See "arm64 tier B gate failure" and "arm64 reproduction attempt"
  above.
- CI/Workshop: whether the workflow's runner and a Workshop container
  can loop-mount (they run as root, so likely; a privileged container
  may still need loop nodes + device-cgroup permission, see above).
- Build-time cost: quantified locally at ~39 s per build after the
  session fix (47 s -> 86 s medians); on a CI runner the AppArmor
  compile is the known 20+ min pathological case. Preseeding does not
  make that cost go away, it moves it from every boot into every image
  build.

## Status (2026-12-09) and follow-ups

Preseeding is the CI/release default for all three published images
(GNOME amd64, GNOME arm64, KDE amd64). What remains:

- **CI**: wired in `.github/workflows/build-image.yaml` (GNOME amd64
  and arm64) and `.github/workflows/build-image-kde.yaml` (KDE amd64):
  builder install (separate arm64 cache key), `PRESEED_SIGNING_KEY`
  import, conditional `--preseed`, loop-device preflight and
  target-kernel features. The secret is set; fork PRs intentionally
  stay non-preseeded. The 30-minute SSH budget stays for those
  cold-seeding PR builds; the preseeded path is much faster.
- **snapd fork**: both preseeded-session fixes (hook-free connections
  during preseeding and the system mapper selection) are in
  `canonical/ubuntu-core-desktop-snapd` `desktop/26`, commit
  `2bd57036db`. The fork published the amd64/arm64 `snapd.snap` assets
  and all three images use it.
- **preseed signing key**: set as `PRESEED_SIGNING_KEY` (base64 of the
  `test` brand key); a dedicated `preseed-authority` key would reduce
  the blast radius later.
- **`--apparmor-features-dir`**: implemented for GNOME amd64/arm64 and
  KDE amd64; the tool supports both architectures. The profile-set diff
  remains a follow-up.
- **arm64 session gate**: the one-shot `boot-gate-arm64.yml` tier B
  builds a preseeded key-variant image and validates the wizard
  session, but its first run (2026-12-10) failed: sshd never became
  reachable within the 240-minute budget. The wizard's gnome-shell
  SEGVs twice and then starts (reproduced locally on arm64; it
  self-heals), and the same SSH symptom reproduces when the host
  starves the guest, so the image looks fine and the runner is the
  remaining suspect. The gate now captures guest state over the serial
  console on failure (`bfac80d`); arm64 preseeding is not
  gate-verified until a rerun passes. Consider scheduling the gate;
  per-push TCG boots are too slow.
- **asserted/published path**: the fork's `org.a11y` deny still blocks
  an asserted accessibility provider. Decide between the store
  declaration request and dropping the deny (the search for a
  fork-local "deny except us" is closed: not expressible).
- **upstream**: snapd `image.Options` + ubuntu-image flag for the same
  behaviour, so `tools/preseed-builder` can be retired; the two
  preseeding fixes are also upstream candidates.
- On this host a preseeded image boots to a `gnome-shell` session on
  `seat0` in ~29 s instead of ~103 s; the build cost is ~39 s per
  build (re-measured after the session fix). Preseeding does not remove
  the CI runner's AppArmor compile cost, it moves it from every boot
  into every image build.

## References

- `20261125-apparmor-profile-setup-slow-single-threaded.md` (seeding cost,
  preseed named as option 1)
- `20261201-store-assertions-deny-polkit-wedge-seeding.md` (local snap
  assertedness and the existing repair tool)
- `20261127-seed-change-errors-then-parks-waiting-for-reboot.md` (why the
  gate budgets 30 minutes and what it waits for)
- `20261004-installer.md` (install/run in one boot; first boot after the
  installer)
- `20261123-simplify-image-build-workflow.md` (boot gate history)
