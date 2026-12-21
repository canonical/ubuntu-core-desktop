# Enable GNOME Remote Desktop desktop sharing

## Impact / Priority

**Priority: Medium.**

GNOME Remote Desktop is not integrated into Ubuntu Core Desktop. On
both the standard Resolute-package image and the `--upstream stable`
image, a user cannot enable Desktop Sharing in GNOME Settings or
connect to the logged-in desktop over RDP. This blocks a standard
Ubuntu Desktop feature and remote support. Basic desktop use and login
are unaffected, so the priority is not higher.

The Settings panel is expected to stay hidden because the remote
desktop schemas are missing. Confirm what a user sees before changing
anything; do not assume the panel is present but failing.

## Context

This is Phase 1 only: the user-session RDP server used for Desktop
Sharing. Do not add VNC, system-level Remote Login, the GDM headless
greeter or handover support.

The two build variants need different changes:

- The standard image uses Resolute binary packages. Its
  `gnome-desktop-runtime` snap stages `gnome-control-center` and other
  components directly; it does not build GNOME from source.
- The `--upstream stable` image builds the GNOME 51 stack from the
  `gnome-build-meta` 51.2 lockfile. The lockfile pins
  `gnome-remote-desktop` 51.1. This variant is described in
  `20261220-upstream-stable-gnome-source-variant.md`.

The Resolute `gnome-remote-desktop` package is currently 50.2. Its
`debian/rules` builds with `-Dfdk_aac=false`. Version 51.1 has no
`fdk_aac` option; fdk-aac is a required dependency of the RDP build.

`gnome-control-center` already compiles its Remote Desktop panel in
both variants (Resolute 50.3 and upstream 51.2). No control center
build change is expected. The panel appears only when the remote
desktop schemas exist and Mutter exposes
`org.gnome.Mutter.RemoteDesktop`.

## Required work

### 1. Add the runtime payload in both variants

For the standard variant, add `gnome-remote-desktop` to the
`stage-packages` of the `desktop-content` part in
`gnome-desktop-runtime`. Keep the Resolute package version; do not
replace it with a source build.

For the upstream variant, add `gnome-remote-desktop` to the module list
and build case in `scripts/build-upstream-gnome.sh`. Fetch the source
through the existing lockfile helper. Build with:

    -Drdp=true -Dvnc=false -Dtests=false -Dman=false

Keep systemd support enabled because it installs the user unit. The
51.1 `meson_options.txt` has no per-feature switches for VA-API, NVENC,
smartcard, Kerberos, libei, opus or fdk-aac. Those are mandatory RDP
dependencies, not optional flags.

The 51.1 build needs ffncodec headers, fdk-aac, FreeRDP 3 client,
server and winpr libraries (3.28 or newer), fuse3, libei, libva, opus,
Polkit, Vulkan, tss2 and the `glslc` and `spirv-opt` tools. Resolute
has FreeRDP 3.33.1, which satisfies the version requirement, and has
the other runtime libraries and most development packages. Resolute
has no ffncodec headers package, so build `nv-codec-headers` from the
lockfile or otherwise provide those headers. Do not stage the Resolute
50.2 `gnome-remote-desktop` deb in the upstream variant; stage only the
runtime libraries it needs.

In both variants, confirm that both
`org.gnome.desktop.remote-desktop` schemas are present and included in
the compiled schema bundle. Compile schemas with the runtime's existing
post-install step.

### 2. Run the daemon and CLI in the session snap

`gnome-desktop-runtime` is a content snap. It does not run user
daemons and its network plugs do not cover a daemon app. The daemon and
`grdctl` must run as apps in `ubuntu-desktop-session-snap`.

Add an app for the user daemon that runs the content snap's
`/usr/libexec/gnome-remote-desktop-daemon` through `run.sh`. Add an app
for `grdctl` that runs `/usr/bin/grdctl` the same way. The daemon must
be able to:

- own `org.gnome.RemoteDesktop.User` on the session bus;
- listen on TCP port 3389 (`network-bind`, plus `network` if needed);
- reach Mutter's Remote Desktop and ScreenCast services and PipeWire
  through the existing session interfaces;
- reach its compiled-in data directory. The daemon uses
  `/usr/share/gnome-remote-desktop` for configuration and shaders.
  Bind that directory to the content snap in the session snap's
  `layout`, like other compiled-in GNOME paths.

Keep the unit name `gnome-remote-desktop.service`. The content snap
already exposes its user units through the session wrapper's
`user.control` symlink. Add a drop-in in `core-base-desktop` that
replaces `ExecStart` with
`/snap/bin/ubuntu-desktop-session.<daemon-app>` so the daemon runs
under the session snap's app profile. Do not edit the unit name.
Do not add a system-level unit.

`grdctl` also needs the user-session environment and permission to
toggle the user unit. Exposing the binary in the content snap alone is
not enough.

### 3. Fix Settings and CLI control of the user unit

`gnome-control-center` enables and starts Desktop Sharing through the
session systemd user manager. It calls `GetUnitFileState`, `StartUnit`,
`StopUnit`, `EnableUnitFiles` and `DisableUnitFiles` on
`org.freedesktop.systemd1.Manager`. The current `systemd-user-control`
interface does not grant these calls to the
`gnome-control-center` app label; its specific grants cover the
session manager and `gsd-a11y-settings`, not control center.

Without a fix, the Settings toggle will fail under confinement. Extend
the interface for the control center and the new `grdctl` app tag, or
add a narrow session helper that performs the unit operations. The
grant must cover state lookup, start, stop, enable and disable, not
just start. Record which approach was chosen. `grdctl` in user mode
also starts and stops the unit, so it needs the same access.

Check the existing libsecret and keyring path used by the session.
Desktop Sharing stores its RDP credentials in the default keyring; the
daemon reads them through the session Secret Service.

### 4. Exclude Phase 2 artifacts

Phase 2 cannot be disabled with a Meson option. `systemd=false` would
also remove the user unit. Filter these files from the runtime payload
in both variants:

- system unit `gnome-remote-desktop.service` and
  `gnome-remote-desktop-configuration.service`;
- `gnome-remote-desktop-configuration-daemon` and
  `gnome-remote-desktop-enable-service`;
- system D-Bus service and policy under
  `usr/share/dbus-1/system-services` and `usr/share/dbus-1/system.d`;
- sysusers and tmpfiles entries;
- system Polkit actions and rules;
- user units `gnome-remote-desktop-handover.service` and
  `gnome-remote-desktop-headless.service`.

Keep only the desktop-sharing user unit, the user daemon, `grdctl`,
the schemas, the shared data directory and the runtime libraries.
Check for stage and prime file conflicts with the existing parts.

## Verification

Build both image variants and verify each one end to end. Rebuilding
the runtime, session snap, core base and, if changed, the snapd snap
may be required.

1. From a separate machine or the QEMU host, connect with an RDP client
   to the VM's forwarded port 3389. Verify the desktop image, pointer
   and keyboard input, TLS certificate prompt and RDP credentials.
2. Enable Desktop Sharing in Settings and confirm the service starts
   and survives logout and login. Check for AppArmor or D-Bus denials.
3. Test `grdctl status`, credentials, TLS settings and enable/disable.
   Confirm `grdctl --system` is not available because the system
   daemon is excluded.
4. Confirm the Settings Remote Login page is absent, no system
   `gnome-remote-desktop` service is active, and no system user,
   Polkit rule, system D-Bus file or Phase 2 user unit is installed.
5. Run `ldd` on the daemon and `grdctl` with the session snap's library
   environment, not the host's. Check the compiled schema bundle and
   the unit's rewritten `ExecStart`.
6. Confirm the upstream image reports version 51.1 and the standard
   image uses the Resolute 50.2 package.

## Phase 2 notes

System-level Remote Login will need a host system user for the daemon,
writable persistent certificate and configuration storage under
`/var/lib`, system D-Bus activation and Polkit policy, the
configuration daemon, GDM handover and the headless and handover user
units. Those files cannot simply live in a read-only content snap.
Record the blockers found while doing Phase 1; the likely home is
`core-base-desktop` or a dedicated provider snap, not the desktop
content snap.

## Resolution

Phase 1 is implemented and verified on both image variants.

- `gnome-desktop-runtime` standard builds Resolute 50.2 from source
  with the `grdctl` missing-system-user fix, keeping the binary package
  only for its dependency closure and version. The upstream branch
  builds 51.1 from the lockfile. Both keep only the Phase 1 payload.
- `ubuntu-desktop-session-snap` has confined `gnome-remote-desktop`
  and `grdctl` apps, binds `/usr/share/gnome-remote-desktop` and the
  enable-service helper, and runs the keyring daemon against the PAM
  login keyring. The daemon, `grdctl` and Settings unset `SNAP_NAME` so
  libsecret uses the session Secret Service rather than its per-snap
  file backend.
- `core-base-desktop` routes `gnome-remote-desktop.service` to the
  session snap app and keeps the unit name unchanged.
- `ubuntu-core-desktop-snapd` grants the Settings and `grdctl` app
  labels systemd user unit control, lets the keyring daemon reach the
  PAM control socket, and lets session apps talk to the PAM-owned
  Secret Service.
- Both control center builds check the session user unit and hide the
  Remote Login tab. The `gnome-remote-desktop-enable-service` helper is
  kept because `grdctl` uses it in user mode. FUSE clipboard mount
  failure is now non-fatal: file transfer is disabled, but RDP stays up.

Verified on both images with a password login: Settings shows Desktop
Sharing only, its toggle starts and stops the unit, `grdctl` stores
credentials and TLS settings, and a real FreeRDP client connected to
port 3389. Desktop video, pointer movement, mouse clicks and keyboard
input all reached the guest. No Phase 2 units, system user, Polkit
rules or system D-Bus files are present. `ldd`, schema and unit checks
pass. The standard image uses 50.2; the upstream image uses 51.1.
Clipboard file transfer remains unavailable under confinement because
`/dev/fuse` is denied; the RDP session itself is unaffected.
