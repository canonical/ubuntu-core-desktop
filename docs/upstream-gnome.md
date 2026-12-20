# Upstream GNOME source variant

`build.sh --upstream stable` builds the GNOME component snaps from
upstream source instead of the Resolute packages. The default build with
no `--upstream` flag is unchanged.

## Usage

```bash
./build.sh --desktop gnome \
  --model-account-key ci/account-key.assert \
  --model ci/ubuntu-core-desktop-26-amd64-dangerous.model \
  --upstream stable
```

The variant uses `snaps/upstream-stable/` and `build-upstream-stable/`
by default. An explicit `--snaps-dir` or `--build-dir` still wins. The
model JSON is unchanged; local snap paths override model channels.

Only `stable` is implemented now. It resolves the latest stable
`GNOME/gnome-build-meta` tag by semantic version ordering and writes a
lockfile with the module versions, refs, patches, Meson flags and build
order. The resolver is `tools/gnome-upstream-resolve.py`; its cache and
outputs live under the upstream snap directory's `.build-state/`.

## Branches

Each changed repo has a `desktop/upstream-stable` branch forked from
`desktop/26` (or `main` for the provider snaps). The base branches stay
unchanged and still build the Resolute binary-package snaps.

- `ubuntu-core-desktop`: `--upstream` orchestration, resolver, docs and
  issue.
- `gnome-desktop-runtime`: GNOME 51 shell stack from the manifest, plus
  a filtered Resolute deb closure for non-GNOME support packages.
- `ubuntu-desktop-session-snap`: manifest-matched gnome-session and
  GNOME 51 runtime paths.
- `ubuntu-desktop-a11y`: at-spi2-core, orca, speech-dispatcher,
  espeak-ng and xkeyboard-config.
- `pipewire-snap`: pipewire and wireplumber.
- Provider snaps: accountsservice, colord, boltd, fprintd, geoclue and
  provd.

`build-snap.sh` exports the committed `desktop/upstream-stable` tree
into a staging directory; it does not switch the source checkout. Commit
recipe changes on that branch before building.

## Limitations

The variant builds upstream GNOME 51 with the patches needed for the
Ubuntu session, GSettings overrides, Yaru/GDM theme resources, gjs
low-memory handling, the portal startup fix, the xdg-desktop-portal
snap permissions-ID series, mutter snapd application-ID lookup, and the
gsd terminal shortcut and calculator snap desktop-name patches. The
session snap maps libproxy's module directory so libpxbackend loads.

The runtime also builds the Step 2 support modules from the lockfile:
gnome-keyring, gcr4, libsecret, evolution-data-server,
gnome-online-accounts, msgraph, libgweather, gweather-locations,
gnome-bluetooth, gnome-autoar, libsoup and libnotify, plus Step 3's
nautilus 51.2 and gnome-terminal 3.60.0 with no Ubuntu patches. Nautilus
serves the FileChooser portal backend through the confined session snap.
Step 4 builds glycin 2.2.6 and gdk-pixbuf 2.44.8 with the builtin glycin
loader; the session snap maps the glycin thumbnailer for Files. Glycin's
bwrap sandbox is denied by snap confinement, so image loaders run
unsandboxed after its fallback warning.

Other Ubuntu-only patch series are not carried: gnome-shell authd/Yaru
patches, control-center telemetry/insights panels, gsd locale and
input-source patches, and the full gdm patch series. fprintd uses
upstream libfprint without Canonical's TOD library. `alsa-ucm-conf`
remains staged from Resolute. See the component
`desktop/upstream-stable` branch READMEs for details.
