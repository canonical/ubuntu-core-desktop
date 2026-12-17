# Offline `localhost/ubuntu-toolbox:26.04` image and store

This directory builds the preseeded, read-only Distrobox v2 base image and
its relocatable containers/storage directory for use through
`additionalimagestores`.

Files:

- `Containerfile` — minimal CLI-only Ubuntu 26.04 image (single squashed OCI image).
- `packages.lock` — exact package versions added to the pinned Ubuntu base.
- `build.sh` — reproducible build, image store export, permission and metadata
  normalization, deterministic tar+zstd archive.
- `validate.sh` — host rootless Podman validation of a built store (does not
  test strict snap confinement).

## Build

Requirements on the build host: rootless `podman` with `fuse-overlayfs` and
`/dev/fuse` (the store is built with `force_mask = "shared"`), `jq`, GNU `tar`
with xattrs/PAX support, `zstd`, `sha256sum`, and the host CA bundle at
`/etc/ssl/certs/ca-certificates.crt`. Do not run under fakeroot; the script
refuses to start there.

```sh
tools/toolbox-image/build.sh \
  --cache-dir ~/.cache/ubuntu-toolbox-image \
  --output-dir build/toolbox-image
```

Outputs in the output directory:

- `storage/` — relocatable containers/storage image store containing only
  `localhost/ubuntu-toolbox:26.04` (one layer, no containers/networks/db).
- `ubuntu-toolbox-26.04-amd64-store.tar.zst` — deterministic tar+zstd of the
  store, owner `0:0`, fixed mtimes, sorted entries, xattrs included.
- `ubuntu-toolbox-26.04-amd64-store.tar.zst.sha256`
- `package-manifest.txt` — exact installed `package=version` list (94 packages).
- `manifest.txt` — image/layer IDs, input pins, byte sizes and tar SHA-256.

The cache holds a dedicated rootless Podman build store (graphroot/runroot +
`force_mask=shared` config), so the pinned base image and build layers are
reused. `--no-cache` reruns the image build from the pinned snapshot.

### Pinned inputs

- Base image: `docker.io/library/ubuntu:26.04@sha256:065aa8626841f16057b78b027b464cd59c4fac36c204c72dcbf48d66f5fa8a96`
  (official Ubuntu 26.04 image; its exact base package set is fixed by this digest).
- Ubuntu archive snapshot: `20261106T000000Z` on `https://snapshot.ubuntu.com/ubuntu/`
  (chosen to match the base image's package versions; no base packages are upgraded).
- `packages.lock` pins the 7 added packages and the closure versions:
  `ca-certificates=20260816ubuntu0.26.04.2`,
  `libapparmor1=5.0.2-0ubuntu1~26.04.1`,
  `locales=2.43-2ubuntu2.4`,
  `openssl=3.5.5-1ubuntu3.7`,
  `sudo-common=1.2ubuntu`,
  `sudo=1.9.17p2-1ubuntu3.2`,
  `tzdata=2026e-0ubuntu0.26.04.1`.
- Build timestamp `SOURCE_DATE_EPOCH=1793923200` (2026-11-06T00:00:00Z) fixes
  image metadata, layer file mtimes, and tar mtimes.

Refresh procedure: pick a new snapshot/base digest, update `Containerfile` and
`build.sh`, regenerate `packages.lock`, rebuild cleanly, and check
`package-manifest.txt` and `manifest.txt` diffs. The build is reproducible as
far as practical: a clean rebuild in a fresh cache directory produces the same
image ID, layer ID, store tree, and byte-identical tarball SHA-256.

### Current artifact

For the reference build:

- image `localhost/ubuntu-toolbox:26.04`
- image ID `28ed0ec27e9d4e45707bc7186bcf81a8ba191e5c91b43b8465ef9a55b10b8cec`
- layer ID `82ed7f8c49c774c0962f6e5424ab5802549259830d511907fc19fed1ab02c1b8`
- store size 127,616,987 bytes (140M on disk); layer diff 140,481,536 bytes
- tarball 35,929,906 bytes, SHA-256
  `facd52122fe0b6920bc750ef934cbde9d38de776f9cf92d2e685be3a286145bd`
- image layer compressed size 50,982,173 bytes (`layers.json`); the zstd store
  tarball is smaller. This is below the issue's ~80 MB estimate because the
  package set is deliberately minimal and docs/translations are omitted.

## Contents and package set

The image is the official Ubuntu 26.04 base plus 7 pinned packages, 94
packages total (exact list in the generated `package-manifest.txt`; base
packages are fixed by the base digest):

Why these are added:

- `locales`: pre-generates `en_US.UTF-8` (`locale-gen en_US.UTF-8`,
  `/etc/default/locale` and `/etc/locale.conf`, `ENV LANG=en_US.UTF-8`),
  `locale -a` reports `en_US.utf8`.
- `sudo` + `sudo-common` (+ `libapparmor1` dependency): `distrobox-init`
  configures `/etc/sudoers.d/sudoers`; `sudo` is setuid root (`/usr/bin/sudo.ws`
  mode 4755) in the image layer.
- `ca-certificates` + `openssl` (+ base `libssl3t64`/`gpgv`/`ubuntu-keyring`):
  normal HTTPS apt/curl usage; Ubuntu archive sources are restored to
  `archive.ubuntu.com`/`security.ubuntu.com` for runtime `apt-get update`.
- `tzdata`: `/usr/share/zoneinfo` for host timezone binding/copying.

The base image supplies what `distrobox-init` (v2 tag `2.0.0-rc.5`) uses after
its package-setup phase: `/bin/sh` (dash), bash, coreutils (including
`/bin/true`), apt/dpkg, util-linux/mount (`mount`, `umount`, `findmnt`, `su`,
`script`), passwd (`useradd`, `usermod`, `groupadd`, `chpasswd`, `passwd`),
procps, sed/grep/diffutils/findutils, hostname, tar/gzip, libc-bin (`getent`,
`locale`), plus `debianutils`, `ncurses-base`, `mawk`, etc.

Deliberate choices and tradeoffs:

- `/.containersetupdone` is baked into the image. Upstream `distrobox-init`
  unconditionally runs `apt-get update` and installs its default package list
  in `setup_apt` during first container start unless this marker exists.
  Baking the marker is what makes the first container creation offline and
  thin. As a result, `distrobox-init`'s optional/default setup packages
  (`curl`, `wget`, `openssh-client`, `rsync`, `man-db`, `manpages`,
  `bash-completion`, `language-pack-en`, GUI/mesa/Vulkan libraries, etc.) are
  not preinstalled; users install what they need with `apt-get update &&
  apt-get install`. The script's remaining operations are covered by the
  package set above.
- `/etc/dpkg/dpkg.cfg.d/excludes` from the base image is removed at the end of
  the image build so later package installs get docs, man pages, and
  translations normally. The packages installed in the image itself are built
  with the base's exclude config, keeping the image small.
- `/var/lib/apt/lists` and apt archives are cleared; run `apt-get update`
  before installing new packages in a container. The base's
  `docker-apt-speedup` (`force-unsafe-io`) config and default `ubuntu` uid
  1000 user are kept.
- Only CLI functionality is in scope; there is no systemd/init or desktop
  stack. `distrobox-init --init` is not usable without installing an init
  package.

## Image store format and consumer configuration

The store is built and exported with containers/storage `overlay` plus
`mount_program = "/usr/bin/fuse-overlayfs"` and `force_mask = "shared"`.
Every file and directory inside the image layer therefore has:

- on-disk mode `0755` (world-readable/traversable), and
- a `user.containers.override_stat` xattr recording the original
  `uid:gid:mode:type` (e.g. `0:0:4755:file` for sudo/passwd,
  `0:42:0640:file` for `/etc/shadow`, `0:0:0440:file` for `/etc/sudoers`).

A rootless consumer must use:

```ini
[storage]
driver = "overlay"
# graphroot/runroot point at the user's writable storage

[storage.options]
additionalimagestores = ["/var/lib/containers/storage"]

[storage.options.overlay]
skip_mount_home = "true"
mount_program = "/usr/bin/fuse-overlayfs"
force_mask = "shared"
```

Why not native rootless overlayfs with a root-owned read-only store:

- In a snap, the store in the squashfs is root-owned. A rootless Podman user
  namespace maps container root to the desktop user, not host root. Native
  overlayfs sees root-owned lower files as unmapped (`nobody`), cannot copy up
  or create files in `/etc` (`creating /etc/mtab symlink: permission denied`),
  cannot read mode-0600/0640 files like `/etc/shadow`, and loses setuid-root
  ownership on `sudo`/`passwd`.
- `force_mask = "shared"` stores the original ownership/mode in xattrs;
  containers/storage passes `xattr_permissions=2` to `fuse-overlayfs` when
  `force_mask` is set, so `fuse-overlayfs` presents the original uid/gid/mode
  (including setuid) to the container. Writable upper layers also get
  `override_stat` xattrs, so non-root users keep ownership of their own new
  files (`/tmp`, home, etc.).
- `squash_to_root` was tested instead of `override_stat`: it makes *all* files
  root-owned inside the container, including user-created upper-layer files;
  a non-root user cannot write their 0755 image home and created files appear
  root-owned. It is not used.
- `force_mask` requires `mount_program`; native overlayfs rejects/ignores it
  for writable layers. So the distrobox snap must stage `fuse-overlayfs` and
  grant `/dev/fuse` access (C1's native-overlay configuration must be updated;
  see strict-snap gaps below).

Store normalization performed by `build.sh`:

- Image is exported with `podman save --format=oci-archive` and loaded into a
  fresh store, so only the toolbox image and its single squashed layer are
  included (`overlay/`, `overlay-images/`, `overlay-layers/`; `db.sql`,
  network/container/volume metadata are removed).
- `images.json` and `layers.json` `created` timestamps are normalized to
  `1970-01-01T00:00:00Z`.
- The random containers/storage overlay link ID is derived deterministically
  from the layer ID (`82ED7...`), updating both `overlay/<id>/link` and
  `overlay/l/<link>`.
- Lock files (`images.lock`, `layers.lock`) are zero-length (valid initial
  state, removing random last-writer data) and readable.
- Permissions are normalized to world-readable `a+rX` inside the rootless
  user namespace (so subuid-owned entries could be handled if present; the
  force-mask store also keeps layer files at 0755 on disk). Xattrs are
  preserved.
- `tar --format=posix --sort=name --owner=0 --group=0 --numeric-owner
  --mtime=@<epoch> --xattrs --pax-option=...delete=atime,delete=ctime` writes
  the tarball; atime/ctime deletion is required for byte-identical rebuilds.
  Owner numeric 0 in the tar means extraction as root (snapcraft build)
  produces a root-owned read-only store; extraction as a normal user produces
  user-owned files. The `user.containers.override_stat` xattrs must be kept
  by whatever packs/copies the store (tar `--xattrs`, squashfs xattrs).

## Validation

Host validation (rootless Podman as the normal desktop user, rootless storage
and `additionalimagestores`), reproducible via:

```sh
tools/toolbox-image/validate.sh --store build/toolbox-image/storage
```

It verifies:

- `podman images` shows `localhost/ubuntu-toolbox:26.04` as read-only (`R/O true`).
- Offline (`--network=none`) container start works: Ubuntu 26.04, `/bin/true`,
  `LANG=en_US.UTF-8`, `locale -a` includes `en_US.utf8`, `locale charmap` is
  UTF-8, apt/dpkg report installed packages, `apt-get install -y sudo` succeeds
  offline ("already the newest version"), `sudo`/`passwd` are `4755:0:0`,
  `/etc/shadow` is `640:0:42`, `/etc/sudoers` is `440:0:0`,
  `/.containersetupdone` is present.
- Non-root writes (via `su` after adding NOPASSWD in the upper layer, and
  direct `--user 1000:1000`) create `664:1000:1000` files in `/tmp` and
  `/home/ubuntu`; setuid `sudo -n id` returns uid 0; `--userns
  keep-id:size=65536` works.
- A created container's upper layer is under the user's own graphroot and
  contains the written file.
- `podman rmi` refuses to remove the read-only image, and the additional
  store's metadata and file checksums are unchanged after all tests.
- Host validation also included an offline `distrobox-init` (upstream
  `2.0.0-rc.5`) entrypoint run with `--network=none`: it reached
  `container_setup_done` with no `apt-get update/install` invocation, created
  the user/sudoers setup and set `rootless=1`. The script's own logs are in the
  build artifact directory (`host-validate.log`, `distrobox-init-host.log`).

Root-owned read-only store validation was done separately in a disposable
unprivileged LXD container (Ubuntu 26.04, rootless Podman 5.7.0), so the store
files were actually owned by uid 0 while Podman ran as uid 1000:

- Extract the tarball as root with `tar --xattrs --xattrs-include='*'
  --numeric-owner -xpf -` (no `chown`, which would clear setuid bits).
- Results: `podman images` shows the image read-only; offline run sees
  `sudo.ws` 4755 root:root, `/etc/shadow` 640 root:shadow, `/etc/sudoers` 440
  root:root, `/bin/true`, en_US.UTF-8 locales, apt; non-root writes are owned
  by uid 1000; upper layers land in `/home/ubuntu/.local/share/containers/storage`;
  `touch` on the store fails EACCES; `rmi` is refused; store metadata and
  checksums are unchanged. Clean failure behavior: unreadable root-owned
  `images.lock` (`0600`) or `images.json` fails with
  `Error: configure storage: open ...: permission denied` (rc 125); a missing
  additional store path fails with `overlay: can't stat imageStore dir ...`.
  Logs: `lxc-root-owned-validate.log`.

This is **not** strict-snap validation. Remaining V3/VM checks (with the
rootless-container/distrobox snap):

1. Stage `fuse-overlayfs` in the snap and grant `/dev/fuse` (AppArmor/seccomp)
   for rootless use; update `storage.conf` generation to
   `mount_program = "/usr/bin/fuse-overlayfs"` + `force_mask = "shared"` and
   confirm the C1 `rootless-container` policy allows fuse-overlayfs upper
   layers and the image store lowerdir under `/snap/<snap>/<rev>`.
2. Verify snapcraft/squashfs preserves `user.containers.override_stat` xattrs
   and file modes (setuid bits) inside the snap. The tarball contains them;
   `mksquashfs` must not strip xattrs (check inside the mounted snap and run
   the container tests there).
3. Verify first container creation offline with the full Distrobox v2
   `distrobox create`/`enter` flow and `toolboxd`/`toolbox-shell` under strict
   confinement; verify rootless Podman's umask/lock handling with the store
   under squashfs read-only mount.
4. Verify `arm64`: the build script currently builds/validates amd64 only; the
   same recipe/snapshot has arm64 packages, but an arm64 build and VM test are
   still needed (cross-build requires binfmt/qemu or an arm64 builder).
5. Verify snap refresh/upgrade layer retention (below) on a live VM image and
   measure seed-space impact.

## Versioning, updates, and GC

Existing user containers store a writable overlay layer under
`~/.local/share/containers/storage` (or the snap user common graphroot) whose
lower layer is pinned by the image layer ID (currently `82ed7f...`). If a snap
update replaces the read-only store and drops that layer, those containers can
no longer start. Do not rely on snapd keeping the previous snap revision
mounted.

Recommended lifecycle:

1. Treat each built store as immutable and versioned by its `manifest.txt`
   `image_id`/`layer_id` (full 64-hex IDs). Never mutate or replace a store in
   place while containers may reference its layer; keep the tag
   `localhost/ubuntu-toolbox:26.04` as the current image name.
2. On snap revision change, before switching `storage.conf` to the new store,
   detect existing containers whose lower layer references an image layer ID
   not present in the new store (scan user graphroot layer metadata or
   `podman inspect`). If any exist, copy the old read-only store (metadata +
   layer diff, xattr-preserving, e.g. `tar --xattrs`) from the previous store
   into a writable history directory under the snap's user common data,
   keyed by old layer ID, e.g.
   `$SNAP_USER_COMMON/containers/image-store-history/<layer_id>/`.
3. List the current read-only store first and retained history stores after
   it in `[storage.options] additionalimagestores = [current, history...]`.
   Podman then finds old layers/images for old containers while new containers
   use the current tag. (Alternatively ship versioned stores side by side in
   the snap; the store is ~128 MB unpacked / ~36 MB compressed, which must fit
   the seed budget. History copies only cost user data space.)
4. Keep an old history store until no container or image in the user's
   writable storage references its layer/image ID (check layer parents and
   container image IDs via `podman inspect`/storage JSON). Then delete that
   history directory. Prefer explicit user-visible retention/cleanup in
   `toolboxd`/the wrapper rather than silently deleting layers; `distrobox
   upgrade` updates packages inside existing containers without recreating
   them, so a container can remain on an old base layer indefinitely.
5. Rebuild the image only for deliberate base/package-set updates (record the
   new manifest in CI/release); ordinary Ubuntu package updates inside
   containers use the users' writable apt layers.
