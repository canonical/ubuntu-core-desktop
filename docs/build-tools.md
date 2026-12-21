# ubuntu-core-desktop: GNOME/KDE image build and run scripts

Three tiers of build, slowest/most-complete to fastest/narrowest:

1. Full rebuild of every component snap plus the VM image (GNOME or
   KDE): build every dependency repo (tier 2) — these can run
   concurrently — and finish by building the image (tier 3). For a
   from-scratch build, force a full `snapcraft clean` (wipes part
   state and recreates the LXD build container/VM; ccache is
   untouched) in every dependency repo first, instead of relying on
   snapcraft's incremental part cache.
2. Rebuilding a single changed snap: each component repo (e.g.
   `pc-amd64-gadget-desktop`, `core-base-desktop`,
   `ubuntu-core-desktop-snapd`, `ubuntu-desktop-session-snap`,
   `ubuntu-desktop-provision`, `gnome-desktop-content`,
   `plasma-core-desktop`, `plasma-desktop-session`, `kf6-core26`,
   etc.) has its own build — `snapcraft pack` in that repo, or
   `./build-snap.sh <component>` from this repo (see docs/building.md).
   A local pkgproxy (apt/snap caching proxy) speeds up package
   fetches — but NOT via a generic `http_proxy`, which breaks Go
   module fetches; see the pkgproxy section below. Use the single
   repo's build directly when only that component changed, rather
   than the full tier-1 rebuild.
3. Rebuilding/booting just the VM image (once the snaps it needs are
   already built): `./build.sh --desktop gnome` (or `--desktop kde`),
   then boot the image under QEMU (below). Every input snap (session
   snap, content snaps, first-boot wizard snap) comes from the
   `snaps/` cache: `build.sh` runs `build-snaps.sh` first, which
   builds any component cloned under `local-sources/` and copies the
   result into the cache, and downloads everything else from the
   component's `desktop-26-latest` GitHub release (see
   docs/building.md and local-sources/README.md). Explicit
   `--snap`/`--base-snap`/... flags remain available for one-off
   overrides.

`build.sh --help` documents the current flags in full; notable ones:

- Core flags: `--desktop gnome|kde`, `--model-account-key`,
  `--base-snap`, `--gadget-snap`, `--snapd-snap`. Which of these are
  hard-required has shifted over time (the snap inputs now default
  to the `snaps/` cache and there is an `--arch amd64|arm64` flag) —
  `build.sh --help` is authoritative; see docs/building.md.
- Password flags are split in two, both optional (no build-time user
  is required at all — a minimal invocation passes only
  `--model-account-key` plus the input snaps, no personal values):
  - `--root-password <pw>`: root's login password baked into the
    image (SHA-512 crypt). Image-only, needs no
    `--user`. Omit it and root keeps the base's locked
    shadow entry (`root:*`) — no root password login at all on that
    build; rely on the first-boot wizard instead (see
    gdm-graphical-session.md).
  - `--password <pw>` + `--user <name>` (required together — each
    errors if given without the other): `<name>`'s login password.
    `--user` provisioning is factory-seeded straight into extrausers
    at build time, and `build/pc.img.nouser` is ALWAYS dropped
    alongside `pc.img` regardless of `--user` — run setups never
    branch on its presence to decide between a seeded user and the
    first-boot wizard. See core-base-desktop.md for
    the base-snap-side variant pinning this depends on (the base
    must be built with `SNAP_BUILD_VARIANT=desktop` or the stock
    Debian `custom.conf`/autologin wiring is missing).
    `--ssh-authorized-keys` works independently of `--user` for
    root's authorized_keys.
- `--ssh-host-key` is optional: when omitted, no HostKey
  directive is added/copied and the base's `sshd-keygen.service`
  (`ConditionFirstBoot=yes`) generates a fresh host key every
  build — each no-host-key build gets a new SSH identity. When
  used, generate once with
  `ssh-keygen -t ed25519 -N '' -f dev/ssh_host_ed25519_key`; keep
  it outside the `build/` tree so it survives `rm -rf build`.
  `PermitRootLogin yes` is appended to sshd_config either way.
- SSH readiness is gated on seeding: the base orders `ssh.socket`,
  `ssh.service` and `sshd@.service` after `snapd.seeded`, so port 22
  refuses connections until first-boot seeding completes. "ssh
  connects" is a reliable "the system is ready" signal (this also
  prevents the session-agent race that used to park seeding - see
  `20261127-seed-change-errors-then-parks-waiting-for-reboot.md`);
  wait loops for SSH must allow the full seeding time.
- Other optional flags: repeatable `--snap <path>` for extra
  unmodified snaps, `--model <path>` (defaults to the gnome/kde
  dangerous model JSON in the repo root), `--autologin` (requires
  `--user`), `--kde-session-snap` (required for `--desktop kde`),
  `--build-dir` (default `build`, recreated every run), `--debug`
  (verbose kernel/snapd console logging).
- Consequence for VM testing: a no-`--root-password` build has NO
  way to log in as root via the serial console (see "VM access
  notes" below) — it relies entirely on the first-boot wizard
  (`ubuntu-desktop-init`/`plasma-setup`) to create a user.
- Default kernel cmdline extra (written to `cmdline.extra` in the
  unsquashed gadget) is `systemd.journald.forward_to_console=1
  systemd.journald.max_level_console=err console=ttyS0,115200n8`;
  `--debug` switches it to `snapd.debug=1 systemd.log_target=console
  systemd.journald.forward_to_console=1 console=ttyS0,115200n8`.
- Final image lands at `build/pc.img`; `build/` is gitignored and
  recreated on every build.

## Running the image under QEMU

Boot the image with `./run-qemu.sh` (see building.md's "Test the
Image in QEMU"). It handles the seed attachment (`pc.img.nouser` vs
`seed.iso`), a per-tree flock lock so a second concurrent launch
errors out instead of racing, display selection (SDL window, VNC via
`--vnc`, or headless EGL), the serial unix socket, and the LXD
bridge wait. Pin each VM's MAC (`--mac`) so its DHCP address can be
found via the ARP table (below). `--overlay PATH` boots through a
persistent qcow2 overlay backed by the image (created if missing), so
the image is only read and guest writes accumulate in `PATH`.
`--secure-boot` (OVMF Microsoft keys) and `--tpm` (swtpm 2.0, state
under the build dir) switch to the q35 machine and test the encrypted
FDE path; keep the disk, OVMF variables and swtpm state together across
runs. `--no-io-uring` wraps QEMU in `enosys` to avoid the QEMU 10.2.x
TPM measurement hang (see boot-diagnostics.md).

VM bridge setups differ — don't assume two of them share one bridge
(confirmed 2026-10-27). LXD's bridge is SOCKET-ACTIVATED, not a boot
device — after a host reboot it does not exist until something
talks to LXD (e.g. any `lxc` command, or a snapcraft build); a VM
configured on it fails with "failed to get mtu of bridge <bridge>:
No such device" until then. Run any `lxc` command first (e.g.
`lxc version`/`lxc list`), or `systemctl enable snap.lxd.daemon` to
get it at boot — unrelated to being docked/undocked. A Wi-Fi uplink
can't be enslaved to a bridge, so VM bridges on such hosts are
always NAT-based (a plain bridge + hand-rolled dnsmasq was tried
and reverted as overhead vs. just using LXD's bridge).

`-netdev bridge` requires the setuid-root helper
`/usr/lib/qemu/qemu-bridge-helper` (CAP_NET_ADMIN to TUNSETIFF/
enslave the tap). Ubuntu's `qemu-system-common` package ships that
binary MODE 755 (not setuid) — the setuid bit is not shipped and
must be added manually, and `unattended-upgrades` replacing the
package silently resets the mode, re-breaking VM networking with
"failed to create tun device: Operation not permitted" / "bridge
helper failed". Fix:
`sudo chmod u+s /usr/lib/qemu/qemu-bridge-helper` — re-apply after
any `qemu-system-common` upgrade (check the binary's ctime vs.
`/var/log/apt/history.log` to confirm an upgrade reset it).
`/etc/qemu/bridge.conf` also needs an `allow <bridge>` line per
bridge; a missing allow line fails differently (not EPERM) from the
missing-setuid case.

Long builds/runs (snapcraft packs, `ubuntu-image`, long-running VM
sessions) DIE when backgrounded with a plain `nohup ... &` at the
agent tool-call boundary — confirmed twice. Use
`setsid nohup <cmd> > log 2>&1 < /dev/null & disown` for anything
that must outlive one tool call. A snapcraft run killed mid-setup
leaves its LXD instance half-configured; if no part state is worth
keeping, `lxc delete <instance> --project snapcraft` and rerun
(retrying in place fails with "Failed to add disk to instance ...
device already exists").

## Other current gotchas

- Gadget naming matters: if a local gadget gets renamed away from
  what the model/recipe expects (e.g. `pc-desktop` -> `pc`),
  `ubuntu-image` silently ignores the local one and fetches the
  store's gadget instead, which can drag in an unexpected base.
  Keep local gadget snap names matching the model.
- The store API is occasionally flaky (api.snapcraft.io answering with
  connection resets). `pkgproxy` fronts it via `SNAPPY_FORCE_API_URL`
  (exported globally in `/etc/environment` by `pkgproxyctl setup`) and
  caches both snaps and assertions, but it does not retry: an upstream
  reset becomes `502 cannot fetch from upstream` and ubuntu-image aborts
  during `prepare_image`. build.sh keeps the proxy (the cache is what
  makes repeated builds cheap) and retries ubuntu-image a few times on
  those transient errors, teeing the full output to
  `build/ubuntu-image.log`. Preseeded builds run ubuntu-image through
  `tools/ucd-preseed`, which resets the environment; build.sh passes
  `--pkgproxy` there when localhost:3142 is reachable so the wrapper
  adds `SNAPPY_FORCE_API_URL` back.
- A local `--snap` input can silently become a STORE-asserted snap:
  ubuntu-image looks the file up in the store by its sha3-384 digest
  (`snapd image.deriveInfoForLocalSnaps`), and if a byte-identical
  revision has been uploaded, the seed carries that revision's
  snap-declaration and snapd applies its declaration policy at first
  boot. That can fail seeding and leave the image unable to boot;
  making the store name private does NOT prevent it (assertions are
  served to anonymous clients by digest). `build.sh` now detects this
  via `build/seed.manifest` and rewrites the affected `options.yaml`
  entries back to `unasserted:` after ubuntu-image
  (`tools/unassert-store-snaps.py`); see
  `20261201-store-assertions-deny-polkit-wedge-seeding.md`.
- Snapcraft: with `base: core24` set in `snap/snapcraft.yaml`,
  Snapcraft 9 rejects also having `build-base: core24` present —
  omit `build-base` in that case.
- If a build fails with a filesystem permissions error, check
  directory ownership before assuming a code bug — build dirs can
  end up owned by a different user.
- If builds run as a dedicated build user, give that user
  `umask 0002` so files it creates stay group-writable:

  ```bash
  if [[ "$(id -un)" == "your_username" ]]; then
      umask 0002
  fi
  ```

- Before assuming a base snap (core22/core24/etc.) can be dropped
  from a model, check
  `grep '^base:' /snap/<name>/current/meta/snap.yaml` for every
  currently-installed snap, not just the one you're focused on —
  multiple unrelated snaps can share the same base dependency.
- Before bumping a snap's channel to match a target Core release,
  check the store first with `snap info <name>` (lists all
  published channels) — not every snap in a model has a channel
  for every release track yet; don't guess/bump a channel name
  without confirming it's real.

## Finding a test VM's IP when it isn't already documented

Test VMs are launched with QEMU bridge networking (see above), not
a fixed static IP or SSH port-forward. Rather than trying to set
up a port-forward, find the DHCP-leased IP directly by matching
the VM's MAC (from the `-device virtio-net-pci,mac=...` argument
on the QEMU command line) against the host's ARP/neighbour table:

```bash
ip neigh show dev <bridge> 2>/dev/null | grep <mac>
```

or `arp -an`. See kde-internals.md for a separate, still-current
core24 KDE reference build (different repo,
`ubuntu-core-desktop-kde`).

### VM access notes

- Serial console (the main boot-diagnostics tool): `run-qemu.sh`
  exposes the VM's serial port on a unix socket
  (`/tmp/ucd-vm-serial.sock` by default; `--serial-socket` to change).
  Connect with:
    nc -U /tmp/ucd-vm-serial.sock
  or
    socat -,raw,echo=0,escape=0x1d UNIX-CONNECT:/tmp/ucd-vm-serial.sock
  (CTRL-] to exit). Log in as `root` with the `--root-password`
  password on images built with that flag — this works even when
  sshd never comes up, which is what makes it the tool for
  diagnosing boot failures (see boot-diagnostics.md). A
  no-`--root-password` build has no root password at all (the base's
  locked shadow entry `root:*`); it relies entirely on the first-boot
  wizard. Whether an image has a baked SSH host key depends only on
  `--ssh-host-key`, not on nouser: builds without it (e.g. the
  published CI images) get a fresh host key per build — clear stale
  `known_hosts` entries before sshing to a rebuilt image.
- VNC display for GUI diagnosis: `run-qemu.sh --vnc` serves the
  display on localhost (display `:1` by default, `--vnc-display N` to
  change), typically with no password. Use it to watch a boot or the
  first-boot wizard graphically instead of relying only on the serial
  console; GDM typically appears within a couple of minutes of boot
  start. Two things worth knowing:
  - QEMU monitor screendumps (for automated screenshot grabbing):
    `screendump out.png -f png` — always the PNG form; the PPM form is
    corrupt for widths not divisible by 4 (a long-standing upstream
    pixman stride bug, still unpatched in current distro packages).
  - For any GUI testing over VNC, the guest needs a pointing device
    passed through (`-device qemu-xhci -device usb-tablet` in a
    hand-written command line); without one, VNC clicks never reach a
    Wayland session. See diagnostics-methodology.md for the full
    VNC/audio testing recipes.
- A fresh build writes ONLY the ubuntu-seed partition
  (`--image-size` is padding, ignored below its computed
  minimum); first boot's initramfs creates ubuntu-boot/save/data
  and continues the SAME boot (UC26+ `canInstallAndRunAtOnce` —
  there is no separate install-mode-then-reboot cycle to wait
  through, and the boot-1 `/proc/cmdline` install label is stale,
  not evidence of being stuck — read the modeenv, not the
  cmdline). See boot-diagnostics.md for full partition-layout/
  size numbers, the `--minimal` post-build truncate flag, and
  device-serial-registration gate traps.

## Preseeding: --preseed (first-boot time)

- `--preseed` runs snapd's expensive first-boot work (AppArmor
  profile compilation, state database, mount units, kernel drivers
  tree) at image build time and stores it as
  `systems/<label>/preseed.tgz` on ubuntu-seed (12.6 MB for the GNOME
  image; the snap blobs are not duplicated). Measured on a fast KVM
  host with the same inputs: first boot to GDM ~102 s -> ~35 s,
  `snapd.seeded` 88 s -> 23 s; the build costs ~26 s more. A
  2026-12-09 run with target-kernel AppArmor features measured 28.7 s
  to GDM and 16.5 s to `snapd.seeded`.
- It needs root for the ubuntu-image call: preseed is NOT a
  ubuntu-image state (it runs inside `prepare_image`) and it loop-
  mounts the base/snapd snaps, mounts sysfs/securityfs/devtmpfs and
  chroots. A user namespace cannot do those mounts, so there is no
  rootless path. Without a privileged path `build.sh --preseed` fails
  immediately and prints the scoped passwordless-sudo install for
  `tools/ucd-preseed` (the root-only wrapper). That grant is
  root-equivalent: preseed executes the seed's snapd as root, so only
  use it on a disposable machine, or build in a VM/container that
  already has root. The wrapper resets the environment for the root
  run; build.sh passes `--pkgproxy` when localhost:3142 is reachable
  (and `--no-pkgproxy` was not given), which adds only
  `SNAPPY_FORCE_API_URL=http://127.0.0.1:3142` so the store downloads
  still hit pkgproxy.
- `--preseed` also requires a preseed-capable ubuntu-image, installed
  root-owned at `/usr/local/libexec/ubuntu-core-desktop/ubuntu-image`
  by `tools/preseed-builder/build.sh --install`. Stock ubuntu-image
  matches every local `--snap` file against the Store by digest, so a
  local snap whose bytes were ever uploaded is seeded ASSERTED and
  preseed installs it under the store's declaration policy (that is
  what wedged boots before). The pinned builder keeps local `--snap`
  inputs unasserted (`--keep-local-snaps-unasserted`), so no repack and
  no post-build seed repair are needed. Only `--preseed` needs the
  builder; normal builds keep using stock ubuntu-image and the
  post-build repair.
- The builder clones pinned ubuntu-image + snapd sources into
  `dev/preseed-builder/` (gitignored, survives `rm -rf build`), applies
  `tools/preseed-builder/patches/`, and builds with the Go caches from
  the environment (nothing machine-local is baked in). Update
  `tools/preseed-builder/pinned` when moving to a newer ubuntu-image;
  the headers of both files describe the refresh procedure.
- The snapd patch `0003-snapd-image-preseed-mount-writable-fstab.patch`
  bind-mounts the base `/etc/fstab` writable paths inside the preseed
  chroot. Without it snapd sees the read-only base paths while
  preseeding: interfaces that probe them (polkit checks that
  `/usr/share/polkit-1/actions` is writable) reject their plugs, the
  gadget connections are ignored, and first-boot account creation fails
  with a polkit AppArmor denial (see
  `20261208-investigate-preseeding-first-boot.md`).
- With `--preseed`, `build.sh` captures the target kernel's AppArmor
  ABI automatically when `--apparmor-features-dir` is omitted: it
  resolves the kernel snap and channel from the model, downloads that
  snap (or the revision given with `--revision <kernel>:<rev>`), runs
  `tools/kernel-apparmor-features.sh --arch <arch>`, validates the
  output, and pins the downloaded revision into the image. Pass
  `--apparmor-features-dir` only to reuse an explicit capture. Profiles
  must not be compiled against the BUILD host's kernel features, which
  are not the image's ABI (2026-12: pc-kernel 7.0 exposed 67 feature
  files including `network_v9_skb`; a 7.4-rc2 host exposed 50 and
  lacked the `network` marker).
- `tools/kernel-apparmor-features.sh` supports amd64 and arm64 (default:
  the host architecture; `--arch` selects a foreign target for testing).
  It extracts the UKI's `.linux` section with `objcopy` (falling back to
  a PE-section parser when binutils lacks the target), decompresses the
  arm64 zstd `zimg` payload when present, boots the target kernel under
  QEMU (`-machine q35` or `-machine virt`; KVM when available, TCG
  otherwise) with a tiny static-busybox initramfs, copies
  `/sys/kernel/security/apparmor/features` to tmpfs first (securityfs
  files report size 0, so tarring them directly stores empty files),
  and sends the tree back over the serial console.
- CI (GNOME amd64/arm64 and KDE amd64) still resolves the model's
  kernel snap and channel once per job, downloads that snap, generates
  the features, and passes `--revision` plus `--apparmor-features-dir`
  to both the boot-gate and published builds so both use the same
  kernel revision. The features directory is not committed or cached:
  the kernel revision and the text extraction tool are the source of
  truth. The workflows also install the pinned
  preseed builder (Go + cache keyed by `tools/preseed-builder/pinned`
  and the patches; arm64 has its own cache key because the binary is
  architecture-specific), import the `PRESEED_SIGNING_KEY` secret into
  the runner's `~/.snap/gnupg`, and add `--preseed --preseed-sign-key
  test` when the key is present. Fork PRs do not receive secrets, so
  their gate builds stay non-preseeded; release builds fail early if
  the secret is missing. The 30-minute gate budget stays for
  non-preseeded PR builds (they still seed cold); the preseeded path is
  much faster.
- The preseed assertion is signed per build with the model key
  (`--preseed-sign-key`, default `$SNAP_SIGN_KEY`/`test`); it must
  belong to the model brand. CI builds a pre-signed model and imports
  the brand key from the `PRESEED_SIGNING_KEY` secret (base64 of
  `gpg --export-secret-keys test`).
- Preseeding an image whose snaps are legitimately ASSERTED (the
  signed/published model, not `--snap` inputs) still hits the fork's
  base-declaration deny for `org.a11y.*` dbus slots: the
  `ubuntu-desktop-a11y` store revision cannot be installed while that
  rule stands. That is independent of the builder and tracked in
  `20261208-investigate-preseeding-first-boot.md`.

## Image size: --image-size / --minimal / --bmap / --seed-size

- `--image-size <size>` (default 20G) is only a suggestion to
  `ubuntu-image`: below the computed minimum (declared structures
  sized to fit the actual seed content) it is silently ignored
  with a warning. A fresh build is seed-only (see above); the
  apparent 20G is unwritten padding, not real content — don't
  read image size as a proxy for disk usage.
- `--minimal` post-build truncates the image to the last real GPT
  partition's end + 1MiB and relocates the backup GPT header
  (`sgdisk -e`) — loses nothing (the trimmed padding was holes),
  but a minimal image is seed-only and NOT directly bootable as a
  fixed-size VM disk (no room for boot/save/data); resize or
  convert to qcow2 first. Never boot/test a "minimal" or "golden"
  image copy before copying it elsewhere — first boot writes the
  rest of the partition table and the seed vfat into the file, so
  a booted image is no longer byte-identical to the build output.
- `--bmap` writes `pc.img.bmap` (a bmaptool block map) next to the
  image after the optional truncate. A bmap-aware writer transfers
  only the mapped extents — ~2.3G of the 4.9G minimal image — and
  verifies each range's sha256; ranges absent from the map are
  holes and are left unspecified on the target. Needs `bmaptool`
  on the build host.
- `--seed-size <size>` overrides the gadget's ubuntu-seed
  declaration for one build. ubuntu-seed is the only build-time
  partition, so its declaration is the minimum
  image size AND the size snapd validates the installed partition
  against: a partition smaller than the declaration does not boot,
  and the partition can never grow later (device initialisation
  extends only ubuntu-data). The shipped value lives in the gadget
  repo; use this flag to measure a candidate, and read the build's
  seed report (declared size vs one seed's snap payload) before
  proposing it. The seed needs room for a second recovery system
  (a remodel or essential-snap refresh writes one). Measured with the
  current distrobox and ubuntu-toolbox-seed snaps: GNOME one seed
  ~2.35 GiB, full duplicate ~4.69 GiB, leaving ~197 MiB under the 5000M
  declaration; KDE one seed ~2.77 GiB, full duplicate ~5.54 GiB, so its
  full-duplicate worst case needs at least ~5677 MiB (6000M recommended)
  and overshoots 5000M by ~677 MiB. The build report prints the
  full-duplicate headroom and warns below 128 MiB; raise `ubuntu-seed` in
  the gadget metadata (the shipped value lives there, not in this repo)
  after measuring with `--seed-size`.

## Offline toolbox seed content snap

- The Distrobox offline base image (`localhost/ubuntu-toolbox:26.04`) is
  shipped as the separate content snap `ubuntu-toolbox-seed` (source repo
  `local-sources/ubuntu-toolbox-seed`, branch `main`). It has no apps and
  exports its `$SNAP/seed` uncompressed OCI layout through a
  `ubuntu-toolbox-seed` content slot; the `distrobox` snap plugs it at
  `$SNAP/seed` and imports it into the user's containers/storage. Nothing
  is written into the base rootfs (`custom-core.snap`); there is no
  base-image store seeding.
- The gadget connects `distrobox:ubuntu-toolbox-seed` to
  `ubuntu-toolbox-seed:ubuntu-toolbox-seed` by snap name (both are local
  unasserted snaps). The seed snap is built with its own `./build.sh`
  (rootless podman build + snapcraft pack), wired into
  `build-snap.sh`'s `build_ubuntu_toolbox_seed` recipe and the component
  table; CI fetches `ubuntu-toolbox-seed.snap` from its
  `desktop-26-latest` release alongside the other components.
- The seed snap is amd64-only today (no arm64 payload/build yet). arm64
  builds omit it (build-snaps.sh and build.sh print an explicit NOTE);
  distrobox builds without the content plug until an arm64 artifact exists.

## fakeroot sessions: never share one with a static (Go) binary

`build.sh` re-execs itself under `fakeroot` for the
unsquashfs/edit/mksquashfs hacks that bake root-owned content into
the gadget/custom-core snaps as an unprivileged user. `fakeroot`'s
LD_PRELOAD design cannot interpose a statically-linked binary
(e.g. `ubuntu-image`, a Go binary): if one runs inside the same
fakeroot session as other tools, it can create/delete/recycle
inodes invisibly to `faked`'s stat cache, so faked silently serves
STALE type/mode/owner info to every interposed tool afterwards
(`du`, etc. seeing wrong file types — ENOTDIR-type errors on
provably-regular files is the signature). This is inherent to the
design, not a bug that gets fixed upstream soon (fakeroot in
Ubuntu as of 2026-11 still lacks the upstream partial fix, and
even that fix only catches type-flip inode reuse, not same-type
reuse with wrong uid/gid/mode). The durable fix: never run a
static binary inside a shared fakeroot session — lift it out
entirely (`env -u FAKEROOTKEY -u LD_PRELOAD ubuntu-image ...`),
keeping fakeroot only for its actual unsquashfs/mksquashfs job.

Diagnostic notes: Go's
`exec.Command(...).Output()`/`CombinedOutput()` discards child
stderr on success and on many failure paths too for some callers —
ubuntu-image's own error surfaced only "Error getting rootfs
size: exit status 1" with no detail; capture the real error with
a wrapper script earlier on PATH. `unshare -U -r`
(userns-as-root) is not a portable substitute for fakeroot on
GitHub runners
(`kernel.apparmor_restrict_unprivileged_userns=1` there blocks
it, and snap-confine fails creating a DBus transient scope inside
a userns anyway) even though it works on a typical dev host.

## Snapcraft version-string caching

Snapcraft caches the computed version string in part state. If a
snap's version comes from a part's override-build (e.g. git
rev-parse HEAD) or otherwise depends on repo state that snapcraft
does not fingerprint, a plain `snapcraft pack` after a commit
repacks with the OLD `<date>+git<rev>` name. `build-snap.sh`
sidesteps this by running a full `snapcraft clean` after every
build (success or failure), so its next build always re-stamps;
when packing a component repo by hand instead, `snapcraft clean
<part-that-sets-the-version>` before packing fixes it (only that
part — heavy parts keep their cache). Same class: a
metadata/layout-only change repacks WITHOUT refreshing the version
string.

## pkgproxy + snapcraft/LXD builds: no generic http_proxy

Do NOT point `http_proxy` at pkgproxy (port 3142) for snapcraft
builds. Go then sends its GOPROXY request through the proxy as an
ABSOLUTE-form URI (GET http://<proxy>:3142/go/...), pkgproxy
dispatches absolute-form requests to its apt passthrough handler
(journal: handler=apt outcome=passthrough status=403), which
refuses to fetch a URI from the proxy itself — and a 403 does NOT
trigger Go's ",direct" fallback (only 404/410 do), so every module
fetch fails. Direct/origin-form /go/ requests hit the gomod
handler and work.

The right setup is `pkgproxyctl setup snapcraft` (see
docs/building.md for the public setup commands): apt, snapd and Go
are covered per-ecosystem with NO generic HTTP proxy (verified
end-to-end:
`go install github.com/canonical/chisel/cmd/chisel@latest` inside
a project instance, and full source builds of
ubuntu-desktop-session and core-base-desktop, including the
chisel-libs part that used to 403). Older workarounds (`lxc config
set <instance> environment.GOPROXY direct`, or
`build-environment: GOPROXY: direct` in the Go parts) still work
but bypass the cache.

The instance's proxy settings come from the snapcraft LXD project
profile, which `pkgproxyctl setup snapcraft` fills in: `http_proxy` and
a `no_proxy` that already exempts the proxy's own address. That profile
value is what the instance needs. However, craft-providers overwrites
the instance's `/etc/environment` with the *launching* shell's proxy
environment, and `/etc/environment` is applied by PAM, so it wins over
the profile: a launcher that exports its own `no_proxy` (agent sessions
do) replaces the profile's exemption, Go sends its GOPROXY request
through pkgproxy to pkgproxy itself, and the build fails with "cannot
connect to this machine on behalf of a client".

`./build-snap.sh` therefore runs snapcraft with `no_proxy` and
`NO_PROXY` unset, so the profile's value applies. It is a no-op when
the launcher exports nothing, needs no knowledge of the proxy address,
and requires nothing to be exported by hand.

The refusal itself is by design, not a pkgproxy bug: pkgproxy refuses a
request addressed to itself instead of proxying it. zygoon/pkgproxy#200
(closed 2026-12-03, in rev 171) only improved the message for the
hostname form -- `http://pkgproxy:3142/...` now answers "cannot serve a
request for a pkgproxy that was sent through a proxy: add pkgproxy to
no_proxy" -- while the IP form still takes the older dial-guard path
("cannot connect to this machine on behalf of a client"). Neither form
starts working, so the exemption is still required; the forwarding of a
host-topology `no_proxy` into a managed instance is an upstream
craft-tooling defect (craft-providers / craft-application, not
pkgproxy), and the `no_proxy` unsetting above can go once it is fixed.

LXD base-instance repair (2026-11-20, snapcraft 9): if the cached
base instance is gone, recreating it fails at "failed to inject
host's snap 'craft-sd'" — the instance's snapd is pointed at
pkgproxy by a SNAPPY_FORCE_API_URL drop-in whose /v2/snaps/refresh
POST returns 405, and the prerequisite `snapd` snap can only come
from the store. Repair: start the instance; remove that drop-in
and restart snapd; `snap install snapd` (direct network works);
push the host's `/var/lib/snapd/snaps/craft-sd_<rev>.snap` and
install it locally; set `setup: true` in
/etc/craft-instance.conf; stop the instance; `lxc config set
<instance> user.craft_providers.status FINISHED` (the validity
check requires status FINISHED AND state STOPPED, and reads the
setup flag from the clone's /etc/craft-instance.conf). Leave the
base instance in that state — snapcraft reuses it.

## CI housekeeping

- Both image workflows (build-image.yaml/build-image-kde.yaml)
  expire old dated image releases (delete
  gnome-YYYYMMDD/kde-YYYYMMDD releases + tags older than 14 days)
  — GitHub release assets never expire on their own, and daily
  ~2-4GiB images accumulate forever without this.
- Rolling release publishing is serialized and retried:
  - Both image workflows set workflow-level `concurrency` keyed by
    workflow + ref with `cancel-in-progress: false`. Newer pushes queue
    behind the running build (GitHub keeps only the newest pending run)
    and publish last. Do not enable cancel-in-progress: cancelling
    mid-publish can leave a release half-updated.
  - Publish through `ci/publish-release.sh`, never raw
    `gh release upload --clobber`. The helper retries transient GitHub
    errors (`ci/gh-retry.sh`: 5xx, 429, network), removes old metadata
    before replacing parts, uploads metadata last, prunes stale parts
    via `--prune`, and verifies remote size + SHA-256 digest. The
    installer publish also requires the release's `manifest.txt` to
    name the current commit.
  - `--clobber` deletes an old asset before uploading its replacement.
    On 2026-12-16 overlapping runs clobbered each other (404 uploading
    part02) and a 502 while deleting left kde-latest with no installer
    assets. Wrap other `gh` calls with `ci/gh-retry.sh`.
- Workflow logs are NOT downloadable while a job is still live
  (404); a cancelled run keeps its already-completed steps' logs.
  Structure multi-step debug workflows so each diagnostic is its
  own step, cancel once the step you need has finished, and
  harvest logs from the cancelled run.
- New/renamed workflow files only get `workflow_dispatch`
  registered from the default branch — debugging a workflow on a
  side branch needs an `on: push: branches:` trigger instead.
- The arm64 boot gate (`boot-gate-arm64.yml`) is KVM-opportunistic:
  `ci/arm64-qemu-accel.sh` probes `/dev/kvm` and runs a short KVM
  preflight. It uses `-accel kvm -cpu host` and a 60-minute boot
  budget when KVM initializes, otherwise the TCG path (`-accel
  tcg,thread=multi -cpu cortex-a76`, 240 minutes). The guest gets
  `min(nproc,16)` vCPUs. `tier=P` is a cheap runner-only probe (no
  image build); `qemu_accel=auto|kvm|tcg` forces the choice. The gate
  stays `workflow_dispatch`-only. GitHub's hosted arm64 fleet does not
  expose KVM yet (Cobalt 200 is expected to); when a larger or
  self-hosted runner is wired in, pick one with at least 16 GiB RAM
  (the guest is 8 GiB) and run tier P first.

## Canonical Workshop (.workshop/ definition)

- `workshop launch` needs a zfs-capable kernel: workshop hardcodes
  the zfs LXD storage driver (btrfs only on WSL), so on a custom
  kernel without the zfs module it fails at launch with "suitable
  storage backend not found: error loading \"zfs\" module".
  Installing zfs-dkms fixes it where kernel headers/Module.symvers
  are available; otherwise use a stock kernel. LXD must be 6.10+.
