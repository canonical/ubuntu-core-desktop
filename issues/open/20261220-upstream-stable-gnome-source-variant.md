# Add --upstream stable variant building GNOME snaps from source

## Impact / Priority

Priority: Low for end users, Medium for development. The default image
build from Resolute binary packages is unchanged. This work adds a
separate developer image variant that builds the GNOME component snaps
from upstream source, so newer GNOME releases can be tested before they
reach the Ubuntu archive. A failure in the variant does not affect the
existing build.

## Context

`build.sh` assembles the GNOME image from component snaps in `snaps/`.
`build-snaps.sh` builds any component cloned in `local-sources/` and
downloads the rest from the `desktop-26-latest` releases. The GNOME
runtime snap stages most of GNOME from Resolute packages; gjs and
xdg-desktop-portal are rebuilt from Ubuntu source with project patches.
The session snap already builds `gnome-session` from a pinned tarball.

The upstream variant must not change the `desktop/26` branches. Each
changed repository gets a `desktop/upstream-stable` branch forked from
`desktop/26` (or `main` for the provider snaps). The default build keeps
using the `desktop/26` recipes and cached Resolute snaps.

## Requirements

- Add `build.sh --upstream stable` for `--desktop gnome`.
- Resolve the latest stable `gnome-build-meta` tag using the GNOME
  GitLab Tags API and semantic version ordering, not timestamps.
- Use gnome-build-meta as the compatibility manifest: read the exact
  module versions, source refs, patches, build flags and dependency
  order from the selected manifest instead of choosing module versions
  independently.
- Build all GNOME component snaps from upstream source on their
  `desktop/upstream-stable` branches: gnome-desktop-runtime,
  ubuntu-desktop-session-snap, ubuntu-desktop-a11y, pipewire-snap, and
  the accountsservice, provd, fprintd, boltd, geoclue and colord
  provider snaps.
- Keep the default build without `--upstream` unchanged. Use separate
  default snap and build directories for the upstream variant.
- Use the existing `ubuntu-core-desktop-26-amd64.json` model unchanged;
  local snap paths override model channels.
- Verify the default Resolute build still builds and boots at the end.

## Plan

- Add `tools/gnome-upstream-resolve.py` to resolve the manifest tag and
  emit a lockfile with module refs, flags, patches and build order.
- Wire `--upstream stable` through `build.sh`, `build-snaps.sh` and
  `build-snap.sh`, building from the `desktop/upstream-stable` branch
  tree without changing the checked-out branch.
- Convert each GNOME snap recipe on its `desktop/upstream-stable` branch
  to build its upstream modules from the lockfile.
- Add the issue file and docs on the `desktop/upstream-stable` branch of
  `ubuntu-core-desktop`.
- Verify: resolver tests, default build regression, upstream build and
  boot, and clean `desktop/26` branches.

## Progress

- Created `desktop/upstream-stable` branches in the changed repositories.
- Resolver implemented in `tools/gnome-upstream-resolve.py` with 14
  passing pytest cases. Stable currently resolves gnome-build-meta
  `51.2` and emits a 295-module lockfile.
- `--upstream stable` wired through `build.sh`, `build-snaps.sh` and
  `build-snap.sh`; upstream builds export the branch tree into a staging
  directory and use separate default snap/build directories.
- `ubuntu-desktop-session-snap` builds gnome-session 51.0 from the
  lockfile and updates runtime paths to mutter-51 and
  gnome-settings-daemon-51. Built successfully.
- `pipewire-snap` builds pipewire 1.6.11 and wireplumber 0.5.19 from the
  lockfile with the manifest patch and Ubuntu snapd prompting patch.
  Built successfully.
- Provider snaps built successfully from upstream source:
  accountsservice 26.27.3 with Ubuntu feature/extrausers patches, colord
  1.4.8, bolt 0.9.11, fprintd 1.94.5 + libfprint 1.94.100 (Canonical TOD
  library dropped with upstream), geoclue 2.8.2, and provd from the
  core26-provd commit plus gnome-keyring 51.1 and gcr3 3.41.2.
- `ubuntu-desktop-a11y` builds at-spi2-core 2.62.2, orca 51.2,
  speech-dispatcher 0.12.1, espeak-ng 1.52.0 and xkeyboard-config 2.49
  from upstream source. Built successfully.
- `gnome-desktop-runtime` builds the GNOME 51 shell stack from the
  lockfile: wayland 1.26.0, glib 2.90.2, gtk 4.24.2, gjs 1.90.2, mutter
  51.2, gnome-shell 51.2, gnome-session 51.0, gnome-control-center
  51.2.1, gdm 51.2, portals, gvfs, tinysparql and localsearch, plus
  gnome-shell-ubuntu-extensions 51 from Tenacious source. Built
  successfully. Non-GNOME support packages come from a filtered Resolute
  deb closure.
- Restored Core Desktop confinement patches: xdg-desktop-portal 1.22.1
  permissions-ID series (20 non-test patches from PR #1764) with the
  re-adapted defer-backend-activation patch, mutter snapd socket
  application-ID lookup with non-desktop fallback, gnome-settings-daemon
  terminal shortcut and calculator snap desktop-name patches, and the
  session snap libproxy module-directory layout so
  libpxbackend-1.0.so loads.
- Step 2 support modules built from the 51.2 lockfile: gnome-keyring
  51.1, gcr4 4.4.1, libsecret 0.21.8.2, evolution-data-server 3.62.2,
  gnome-online-accounts 3.58.1, msgraph 0.3.5, libgweather 4.6.0,
  gweather-locations 2026.2, gnome-bluetooth 47.2, gnome-autoar 0.5.2,
  libsoup 3.8.1 and libnotify 0.8.9. EDS soname bumps are covered, and
  no missing shared libraries remain. The session snap adds
  gweather-locations and EDS layout binds plus EDS/GOA D-Bus activation
  apps/slots.
- Step 3 apps built from the 51.2 lockfile with no Ubuntu patches:
  nautilus 51.2 (with pinned libgxdp subproject) and gnome-terminal
  3.60.0. The session snap wires the confined portal-to-Nautilus D-Bus
  edge and maps Nautilus data/extension paths; build.sh adds the
  same-snap dbus-gnome-nautilus connection. xdg-desktop-portal 1.22.1
  fixes validate permissions IDs in AddFull/AddNamedFull and support
  O_PATH fds for snap FileTransfer.
- Step 4 built glycin 2.2.6 (loaders, libglycin, libglycin-gtk4,
  thumbnailer) and gdk-pixbuf 2.44.8 with the builtin glycin loader
  (19 formats, no external loader modules). The session snap drops the
  gdk-pixbuf loader cache/query path and maps
  /usr/bin/glycin-thumbnailer so Files thumbnails generate. A small
  glycin patch pins jpegxl crates to Resolute's libjxl 0.11.1.
- Known limitations: Ubuntu-only patch series not carried (authd/Yaru
  shell patches, control-center telemetry/insights panels, gsd locale
  and input-source patches, full gdm patch series); fprintd loses
  Canonical's TOD library; alsa-ucm-conf stays staged from Resolute.
  Glycin's bwrap user-namespace sandbox is denied by snap AppArmor, so
  glycin falls back to unsandboxed decoding (rendering works).
- Verification:
  - Default build (no `--upstream`) completed in 37s from the cached
    Resolute snaps; the seed matches the cached snap hashes and boots to
    GDM/graphical.target.
  - `--upstream stable` resolved gnome-build-meta `51.2` and built the
    image in 1m44s from the upstream snap cache; the seed matches the
    upstream snap hashes.
  - First upstream boot reached GDM/graphical.target, but
    `org.gnome.Shell@initial-setup.service` failed to stay up. Root
    causes: the runtime snap was missing the GUdev-1.0 and Gly-2 GI
    typelibs, and the session-modes patch called
    `global.set_debug_flags()` without the matching C implementation.
    Fixed in `gnome-desktop-runtime` commit `7741bb9` by adding the
    typelibs to the Resolute support closure and porting the Ubuntu
    debug-flags patch. After rebuilding the runtime snap and image,
    `org.gnome.Shell@initial-setup.service` stays active, the
    initial-setup target is reached, and no shell JS errors or failed
    starts remain.
  - After restoring the confinement patches, the upstream image was
    rebuilt and booted. The initial-setup shell stays active, portals
    start, libpxbackend resolves inside the session snap namespace, the
    gsd terminal key schema is present, and no portal libpxbackend
    errors or mutter snapd app-ID warnings remain. A separate
    unconfined `ubuntu_init` process still logs a libpxbackend load
    failure from the runtime GIO module path; that is outside the
    session snap namespace and tracked as a follow-up.
  - Step 2 image built and booted: gnome-shell stays active, keyring owns
    org.freedesktop.secrets, EDS sources/calendar/addressbook/prompter
    and GOA/Identity D-Bus services activate, gweather Locations.bin and
    EDS module layouts resolve in the session namespace, and there are no
    missing-library errors for the Step 2 modules. Nautilus/gnome-terminal
    patch audit for Step 3 is recorded separately.
  - Step 3 image built and booted with Firefox and gnome-text-editor.
    Firefox Ctrl+O with firefox:home disconnected opened the Nautilus
    FileChooser and exported the file under /run/user/1000/doc; drag and
    drop from Files into gnome-text-editor succeeded through FileTransfer
    and displayed the file content. No invalid app name, NotAllowed,
    Nautilus ontology, missing-library or portal errors remained.
  - Step 4 image built and booted: shell icons/wallpapers/UI assets
    render; PNG, JPEG, SVG and WebP thumbnails generate and display in
    Files (thumbnails cached under the session snap common cache); no
    missing-loader, gdk-pixbuf or glycin load errors. Glycin bwrap
    userns creation is AppArmor-denied and falls back to unsandboxed
    decoding with a warning.
- All component repos are back on their base branches and clean; the
  `desktop/upstream-stable` commits remain intact.
- Upstream snap commits: gnome-desktop-runtime `accb9e6`,
  ubuntu-desktop-session-snap `68b1e50`, ubuntu-desktop-a11y `0a3569b`,
  pipewire-snap `c6768d8`, accountsservice-snap `c5aed3e`, colord-snap
  `2cca7bd`, boltd-snap `47552a0`, fprintd-snap `91fae4d`, geoclue-snap
  `38a5a40`, provd-snap `55d6224`.
