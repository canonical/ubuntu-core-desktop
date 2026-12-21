---
upstream: https://github.com/canonical/network-manager-snap/pull/88
waiting_since: 2026-12-07
upstream_merged: 2026-12-09
---

# VPN connections cannot be created from Settings

## Impact / Priority

High. With the Settings Network panel fixed (see
`20261206-settings-network-panel-cannot-reach-networkmanager.md`) the
panel lists the wired devices and shows a VPN section, but out of the
box a user cannot create any VPN connection from it: the Add VPN dialog
offers only "WireGuard" and "Import from file...", there is no OpenVPN
provider, and importing a profile from the home directory fails with
"Permission denied". Only profiles that already exist can be switched on
from the shell's menu.

Corporate VPN bundles are the common case and must work. A typical one
(an employer's download, unzipped) looks like this:

    company-<user>.crt     tw-<user>.conf
    company-<user>.key     tw-<user>@2.conf
    company-<user>@2.crt   uk-<user>.conf
    company-<user>@2.key   uk-<user>@2.conf
    company_ca.crt         us-<user>.conf
    company_ta.key         us-<user>@2.conf

Each `.conf` is an OpenVPN profile that refers to the certificate files
*by relative name* (`ca company_ca.crt`, `cert ...crt`, `key ...key`,
`tls-auth company_ta.key`). Nothing is embedded. This layout is the
target of the remaining work; the embedded-certificate `.ovpn` case
already works (see "Status").

## Status (2026-12-07)

Working and verified on a built image, through the GUI:

- OpenVPN appears in Add VPN.
- A bundle with **separate certificate files** (the layout above)
  imports from `$HOME`, the files are copied into the shared
  `vpn-creds` directory, the connection comes up, carries traffic, and
  still connects after the unzipped folder is deleted.
- The manual OpenVPN form does the same: its certificate fields are
  copied on save.
- `.conf` (WireGuard) and `.ovpn` with **embedded** certificates still
  import and connect.

Not working yet:

- Files on removable media (USB sticks). Deferred: minority use case.
- Profiles created with `nmcli` by the user do not get the copying
  (`NM_CERT_PATH` is set only by the Settings launcher), and other VPN
  plugins would each need the same importer change.

## Verification (2026-12-21)

On a rebuilt image with the local network-manager snap (PR #88
patches):

- Auth dialog: the password prompt appears for a password-with-
  certificates profile and for an encrypted private key, and both
  connections come up with traffic. The username is not a secret: it
  must be set on the Identity page (`vpn.data` username). An imported
  profile with `auth-user-pass` leaves it empty, so the dialog asks
  only for a password and activation fails until User name is filled
  in; the dialog cannot supply it.
- Pushed routes, DNS and full tunnel: a pushed route
  (`10.123.45.0/24`), pushed DNS with search domain (`corp.test`) and
  `redirect-gateway def1` all apply. The tunnel is the default route,
  pushed routes are reachable, `corp.test` resolves through the tunnel
  DNS, and full-tunnel traffic reaches external destinations through
  the server.
- OpenVPN autoconnect: NetworkManager does not implement
  `connection.autoconnect` for VPN profiles
  (`nm-setting-connection.c`). Adding the profile UUID to the base
  connection's `connection.secondaries` auto-connects it at boot and
  persists in `/etc/netplan/90-NM-<base-uuid>.yaml`; verified after a
  reboot. Settings 50 has no UI for this.
- Local-build parity: the gadget now connects the local
  network-manager snap's `nmcli` plug to its service slot (matching
  the store declaration), so `snap run network-manager.nmcli` works on
  locally built images.

## Upstream status (2026-12-10): merged, not released

PR #88 was merged into `snap-26` on 2026-12-09 (merge commit
`a8f9bdae`), so patches 0004 (supplementary groups), 0005
(cert-directory permissions) and 0006 (repair of a 0600 directory left
behind by an earlier boot) are upstream now.

No channel serves a build that contains them: `26/stable`,
`26/candidate` and `26/beta` all serve 1.54.3-2 (revision 1074,
2026-08-19) and `26/edge` serves 1.54.3-2-dev (revision 1071,
2026-06-01), all built before the merge.

Consequence: an image built from the model without a local
`--network-manager-snap` still bakes revision 1074, so on a published
image the GUI path is still broken for private VPN connections with
certificate files. Everything verified above used a locally built
snap.

Waiting on: a `network-manager` release containing the merge (publish
it to `26/stable`). The other follow-ups below are local work and are
not blocked on this.

## How the pieces fit (background, all verified)

### 1. Provider discovery (fixed)

Settings discovers VPN providers from NetworkManager plugin metadata on
disk (libnm `nm_vpn_plugin_info_list_load()`; NM has no D-Bus plugin
list) and dlopen()s the plugin named there. Ubuntu's libnm has two
compiled-in directories:

- metadata: `/usr/lib/NetworkManager/VPN/*.name`;
- plugin libraries: `/usr/lib/<triplet>/NetworkManager/*.so`.

The thin plugin `libnm-vpn-plugin-openvpn.so` loads its editor dialog
from the plugin directory: `libnm-gtk4-vpn-plugin-openvpn-editor.so` in
GTK4 processes (Settings 50 is GTK4), `libnm-vpn-plugin-openvpn-editor.so`
in GTK3 ones. The network-manager snap ships only the *service* side
(metadata, thin plugin, `nm-openvpn-service`, `openvpn`); the editors and
`nm-openvpn-auth-dialog` come from `network-manager-openvpn-gnome`. So
exporting the NM snap's VPN directory would not have been enough.

Fix: `gnome-desktop-runtime` ships the client side (metadata, thin
plugin, GTK4 editor, auth dialog, plus `libnma0` for the GTK3 auth
dialog), extracted from the two debs without their dependencies; the
session snap binds both compiled-in directories and the auth dialog
(layout binds are snap-wide, so the shell's password prompt can find
the dialog too).

### 2. Reading the file the user picked (worked around with `home`)

Settings does use the file chooser **portal** (GTK 4.22
`gdk_display_should_use_portal()` uses it whenever
`org.freedesktop.portal.Desktop` is activatable with FileChooser >= 3;
confirmed with `dbus-monitor`: `member=OpenFile`). An earlier version of
this issue said otherwise; that was based on GTK3 code and was wrong.

The portal returns the raw path anyway, for this reason (traced with
`G_MESSAGES_DEBUG=all` on the portal):

    Running: snap routine portal-info <pid>
    Adding XdpAppInfo: io.snapcraft app '.' for :1.121
    Handling OpenFile
    convert uri file:///home/<user>/profile.conf -> file:///home/<user>/profile.conf

- The frontend registers the chosen file with `Documents.AddFull` and
  the `as-needed-by-app` flag. The document portal then skips the grant
  if `app_has_file_access()` says the app can already read the file,
  and returns the original path.
- For snaps that check is `snap routine file-access <snap> <path>`,
  which looks at the **snap's** `home`/`removable-media` connections,
  not the app's. The session snap has `home` connected (nautilus,
  terminal, portal backends), so the answer is `read-write` and no grant
  is made. With `home` disconnected the answer is `hidden`.
- Ubuntu's xdg-desktop-portal (1.21.1+ds-1ubuntu3.1, the version the
  runtime stages) already keys snap permissions per app
  (`snap.<instance>_<app>`), but its patch
  `document-portal-Do-not-check-the-file-access-for-full-per.patch`
  (under `debian/patches/ubuntu/snaps/`; origin flatpak/xdg-desktop-
  portal PR 1764) strips the app part before
  calling `snap routine file-access`, with the comment "Snap does not
  support permission check for sub-applications": snapd's command takes
  only `<snap> <path>`.
- Second, unrelated bug: the app id is `'.'`. The session snap ships no
  desktop files, so `snap routine portal-info` reports an empty desktop
  file and `filepath.Base("")` is `"."`. Every session-snap app shares
  that bogus portal identity.

Current workaround: `home` on the `gnome-control-center` app. It grants
owner read/write on all non-hidden files in `$HOME` (not `~/snap`, not
dotfiles, writes to `~/bin` denied), plus the user's gvfs mounts. Other
session-snap apps already have it, so no new interface is added, but it
widens what the Settings process (which also holds `network-manager`,
`account-control`, `polkit-agent`, time controls) can touch.

Long-term direction ("option 2", architecturally right, not in this
plan): app-aware `snap routine file-access <snap> <app> <path>` in
snapd, the portal patch passing the app through, and the `desktop` plug
on Settings so it can read document-portal paths; then drop `home`.
Note the session snap provides its own `desktop` slot, so no snapd
change is needed for that part (an earlier note said otherwise). Still
to check: the portal's per-app document directory
(`by-app/snap.<instance>_<app>`) vs what snapd bind-mounts
(`by-app/snap.<instance>`). This does **not** help credential files
on its own: NM can never read document-portal paths.

### 3. Credential files NM can read (embedded case fixed)

NM activates a VPN as root inside its own snap, where neither `$HOME`
nor the session snap's data is visible. Settings marks every VPN profile
it creates private to the user (`connection.permissions = user:<name>`);
for private connections the plugin (which declares
`supports-safe-private-file-access`) reads files through
`nm-libnm-helper read-file-as-user`, which drops to the user and copies
the file into `/run/NetworkManager/cert` - but it still runs under the
network-manager snap's AppArmor profile.

Fix for embedded certificates (no path rewriting):

- the session snap provides a `vpn-creds` content slot from
  `$SNAP_COMMON/vpn-creds`; a configure hook makes it 1777;
- the gadget connects it to the network-manager snap's existing
  `vpn-creds` plug; the content interface also gives NM a read rule for
  the provider's own path (`/var/snap/ubuntu-desktop-session/common/
  vpn-creds/**`);
- the Settings launcher (`run-gnome-control-center.sh`) creates a 0700
  per-user subdirectory and exports `NM_CERT_PATH` to it.

`NM_CERT_PATH` is read by `nm_vpn_plugin_utils_get_cert_path()` in
NetworkManager's `src/contrib/nm-vpn-plugin-utils.c`, which VPN plugins
compile into their editor plugin (it is not libnm proper). Only the
*importing* process reads it, never the daemon. It decides where the
importer writes certificates *extracted from embedded blobs*
(`<cert path>/nm-openvpn/<name>-<kind>.pem`); files a `.conf` refers to
by name are not copied, their resolved paths are just recorded. That
gap is what approach B closes.

### 4. Private connections inside the NM snap (fixed)

Three bugs blocked every private VPN profile with certificate files,
independently of where the files live:

1. `nm_utils_set_effective_user()` calls `initgroups()`, i.e.
   `setgroups()` with a group list. The stock seccomp template allows
   no `setgroups()` at all for a snap without `system-usernames`, so
   the helper failed with "failed to reset supplementary group list to
   1000: Operation not permitted" (`syscall=116`). Fixed by clearing
   the supplementary groups instead, and skipping the call when the
   list is already empty — which it is for the root service — so no
   `setgroups()` reaches seccomp and no snapd change is needed.
2. `nm_utils_copy_cert_as_user()` creates `/run/NetworkManager/cert`
   with mode 0600 (no execute bit); a confined root without
   `CAP_DAC_OVERRIDE` then fails `mkstemp()` ("Failure creating the
   temporary file"). Upstream fixed this in `0d0b03e7d3f3`; the snap
   backports it and adds a patch that repairs a directory left at 0600
   earlier in the same boot (`/run` is a tmpfs, so a refresh would
   otherwise need a reboot).
3. (image tooling) A locally built, unasserted network-manager snap gets
   none of its own privileged plugs auto-connected (the store
   declaration grants them), so it could not manage devices or write
   netplan ("netplan generate failed").

## Commits (pushed to `desktop/26`)

- `ubuntu-desktop-session-snap` (desktop/26):
  - `c3c017b` layout: expose the OpenVPN plugin to the session
  - `a9f2720` gnome-control-center: let the VPN pages read the chosen
    file (the `home` plug; its comment and message now explain the
    portal's snap-level file-access shortcut)
  - `857278d` vpn-creds: share a credential directory with
    NetworkManager (slot, configure hook, launcher with `NM_CERT_PATH`)
  - plus the earlier `2ad177a` / `7167a39` from the panel issue
- `gnome-desktop-runtime` (desktop/26): `8e5ef0c` Ship the client side
  of the OpenVPN plugin, `70e0a71` Ship a patched, from-source OpenVPN
  client (replaces the deb extraction; carries
  `patches/network-manager-openvpn-copy-referenced-files.patch`)
- `network-manager-snap`: `f74c998` on branch
  `private-connections-confined`, opened as
  https://github.com/canonical/network-manager-snap/pull/88 — patches
  0004 (skip/clear supplementary groups), 0005 (backport of upstream
  `0d0b03e7d3f3`, cert dir 0700) and 0006 (repair an existing 0600
  directory). The earlier single commit `9ea3e1b` was replaced after
  review; see the progress log.
- `ubuntu-core-desktop-snapd`: no change needed. The seccomp commit
  `24bb1eefdf` (allow `setgroups 0` for every snap) was dropped: the
  reviewed 0004 never calls `setgroups()`.
- this repo: `afe8a4f` build: allow a locally built network-manager
  snap (`--network-manager-snap`, name-based gadget endpoints),
  `0710e4a` connect network-manager's own plugs for a local snap,
  `4147edd` docs, and the `vpn-creds` gadget connection.

All four component clones live under `local-sources/` (gitignored).

## Plan: approach B (copy referenced files at import)

Decision (2026-12-07): make the OpenVPN importer copy every file a
profile refers to into `NM_CERT_PATH`, the same way it already writes
embedded certificates, and record the copies' paths. Then NM only ever
reads `vpn-creds`, wherever the source files were, and the profile no
longer depends on the unzipped folder. A from-source build of
network-manager-openvpn in the runtime snap is acceptable. USB sticks
are deferred.

Rejected alternatives and why:

- `home` on Settings alone: import succeeds, connect fails (NM snap
  cannot read `/home`).
- Portal grants (option 2/3) alone: per-file document directories break
  relative names, and NM cannot read document-portal paths.
- `home` on the network-manager snap ("approach A"): works via the
  user-mode helper (owner rules), matches classic Ubuntu, but widens a
  root network daemon (owner read *and write*), still breaks when the
  folder or medium goes away, and each new location (USB) widens it
  again.
- Patching and rebuilding gnome-control-center: rejected earlier; the
  importer is the right layer.

### Step 0: clean slate and test assets

- Confirm the four `local-sources/` clones are clean and at the commits
  listed above; nothing else running against them.
- Reuse the image built with `--network-manager-snap` and the local
  snapd, or rebuild it (step 6 does).
- Recreate the test server (waysem VM lab, `VM_LAB_ROOT=$SCRATCH/vm`,
  `vm/new.sh vpnserver`, then install openvpn + wireguard-tools in the
  guest). Generate a CA, a server cert (`extendedKeyUsage = serverAuth`,
  `keyUsage = digitalSignature,keyEncipherment`) and a client cert
  (`clientAuth`); a CA without key usage extensions or a client cert
  without EKU makes `remote-cert-tls server` fail ("Certificate does not
  have key usage extension"). Server config: `tls-auth` enabled so the
  bundle exercises all four file types. Debian's unit runs openvpn
  without access to `/root`, so keep server material in
  `/etc/openvpn/server/`.
- Build a **bundle shaped like the corporate one**: one directory with
  `client.crt`, `client.key`, `ca.crt`, `ta.key` and at least two
  `.conf` files referencing them by relative name (`ca ca.crt`,
  `cert client.crt`, `key client.key`, `tls-auth ta.key 1`,
  `remote-cert-tls server`), one of them with an `@2` in the file name.

Gate 0: clones clean; server VM shows OpenVPN listening with tls-auth;
a host-side `openvpn --config <bundle>/x.conf` from inside the bundle
directory connects to the server (proves the bundle itself is valid
before blaming the desktop).

### Step 1: correct the existing `home` comment and commit

- In `ubuntu-desktop-session-snap`, reword the comment above the `home`
  plug on `gnome-control-center`: the portal is used, but it returns the
  raw path because `snap routine file-access` is snap-level and the
  session snap has `home`; the plug is kept until the app-aware
  file-access work (option 2) lands.
- Either amend `80a13d4` (local, unpushed) or add a follow-up commit.

Gate 1: `git status --short` empty; `git show` contains only the comment
change; no functional change in `snap/snapcraft.yaml` (diff limited to
comment lines).

### Step 2: confirm current importer behaviour on referenced files

Before writing code, read network-manager-openvpn's importer
(`properties/import-export.c`, `do_import()` and
`setting_vpn_add_data_item_path()`; the directive handlers near
`NMV_OVPN_TAG_CA`/`CERT`/`KEY`/`TLS_AUTH`/`TLS_CRYPT`/`TLS_CRYPT_V2`/
`SECRET`/`PKCS12`/`EXTRA_CERTS`/`CRL_VERIFY`, and the `default_path`
resolution of relative names) at the version Ubuntu ships
(`network-manager-openvpn` 1.12.5-1, `apt-get source` or the Debian
salsa tag). Record:

- every directive that takes a file path, and which `vpn.data` key it
  sets;
- whether the importer opens the referenced files or only records
  paths;
- how inline blobs are written (`inline_blob_write_out()`, umask, mode
  0600, `inline_blob_mkdir_parents()` creating 0755 directories) - the
  copy for referenced files should match that;
- what upstream main does today (it may already have related changes).

Gate 2: a short list in this issue of directives -> keys, and the exact
functions to change; confirmed that referenced files are not copied
today (reproduce on the image: import the bundle, `nmcli connection
show` shows `/home/...` paths, activation fails with an AppArmor denial
on `/home/...` from the network-manager snap).

### Step 3: patch the importer (and send upstream)

Behaviour, opt-in so classic setups are unchanged:

- Only when `NM_CERT_PATH` is set (the explicit opt-in; Settings sets
  it in this image), for each file-valued directive whose path resolves
  to an existing regular file, copy it to
  `<cert path>/nm-openvpn/<profile-basename>-<kind><ext>` and record
  the copy's path instead of the original.
- Use the same naming and permissions as inline blobs (0600 files, the
  existing mkdir helper; the per-user parent is 0700 from the launcher).
- If a copy fails, fall back to recording the original path and log a
  warning; do not fail the import.
- Cover `pkcs12`, `secret` (static key), `tls-crypt`, `tls-crypt-v2`,
  `extra-certs`, `crl-verify` in addition to ca/cert/key/tls-auth.
- Add a unit test in the plugin's existing test suite
  (`properties/tests/`) with a fixture `.conf` plus referenced files,
  run with `NM_CERT_PATH` pointing at a temp directory.
- Prepare the upstream submission (GNOME GitLab
  `GNOME/NetworkManager-openvpn`) with the same patch; the commit
  message explains the confined-daemon case. Do not submit without the
  user's go-ahead.

Gate 3: the plugin builds; its test suite passes, including the new
test; the new test fails without the patch; `git format-patch` output
contains the change (grep it).

### Step 4: build network-manager-openvpn from source in the runtime

In `gnome-desktop-runtime`, replace the deb-extraction part
`nm-openvpn-client` with a from-source part:

- source: the Ubuntu source package matching the staged version
  (pattern: the existing `xdg-desktop-portal-patched` part, which
  downloads the `.dsc`/orig/debian tarballs and applies a patch from
  `patches/`; remember to strip the epoch from changelog versions if
  any);
- build only what we ship: the thin plugin, the GTK4 editor and the
  auth dialog (GTK3); keep the `.name` file; leave out
  `nm-openvpn-service`, its helper, D-Bus policy, sysusers/tmpfiles;
- build dependencies from Ubuntu's `debian/control` for the package
  (libnm-dev, libnma-dev, libnma-gtk4-dev, libgtk-3-dev, libgtk-4-dev,
  libsecret-1-dev, ...); install paths must match the compiled-in
  directories (`/usr/lib/NetworkManager/VPN`,
  `/usr/lib/<triplet>/NetworkManager`, `/usr/libexec`);
- keep `libnma0` staged.

Gate 4: `./build-snap.sh gnome-desktop-runtime` succeeds; `unsquashfs -l`
lists `.name`, `libnm-vpn-plugin-openvpn.so`,
`libnm-gtk4-vpn-plugin-openvpn-editor.so`, `nm-openvpn-auth-dialog`,
and no `nm-openvpn-service`; the built `libnm-vpn-plugin-openvpn.so`
contains the patch (e.g. `strings` shows a string unique to it, or a
symbol/log message added by the patch); commit with `git status` empty
and `git show --stat` listing only the intended files.

### Step 5: decide the manual-form case

The editor dialog's certificate fields (GTK4 editor, same project)
store the chosen path verbatim. Options: copy on save in the editor's
`update_connection` when `NM_CERT_PATH` is set (same helper as step 3),
or leave it and document it. Recommendation: same patch series, same
helper.

Gate 5: decision recorded here; if implemented, covered by a test or by
the GUI check in step 7.

### Step 6: rebuild the image

`./build.sh --desktop gnome --model-account-key ci/account-key.assert
--model ci/ubuntu-core-desktop-26-amd64-dangerous.model --root-password
<pw> --network-manager-snap <locally built network-manager snap>`,
with `local-sources/` containing the session snap, runtime, snapd fork
and network-manager-snap clones (copy the NM snap into
`snaps/network-manager.snap` or pass the flag).

Gate 6: image builds; seed manifest shows local revisions (`x1`) for
snapd, network-manager, ubuntu-desktop-session, gnome-desktop-runtime;
the gadget contains `network-manager:vpn-creds ->
ubuntu-desktop-session:vpn-creds` and the network-manager privileged
plugs.

### Step 7: end-to-end GUI test with the corporate-shaped bundle

Boot the image in a RAM-backed copy (`cp --sparse=always` into
`$SCRATCH`), `run-qemu.sh --vnc --bridge qemubr0` with a free MAC, USB
tablet, complete the wizard over VNC (vncdotool; disable idle lock with
`gsettings set org.gnome.desktop.session idle-delay 0` from a terminal
in the session). Copy the bundle into `~/Downloads/vpn/` (serial console
as root; the guest has `nc` but no curl/wget, transfer by having the
guest listen with `nc -l` and the host send).

1. Settings -> Network -> VPN -> + -> Import from file..., pick
   `x.conf` from the bundle directory, Add.
2. Check the stored paths: all of ca/cert/key/ta point into
   `vpn-creds/<uid>/nm-openvpn/`, files 0600 owned by the user.
3. Switch the profile on in Settings.
4. Delete the bundle directory; switch off and on again.
5. Import the `@2` profile as well.

Gate 7: tunnel up with an address from the server pool; a service bound
only to the server's tunnel address answers; server log shows the peer
and the data cipher; after deleting the bundle the profile still
connects; no AppArmor denials for gnome-control-center or the
network-manager snap; screenshots of the Add VPN dialog and the
connected state saved as evidence. Regression check: the
embedded-certificate `.ovpn` and the WireGuard `.conf` still import and
connect.

### Step 8: record, document, commit

- Update this issue: results per gate, remaining limitations (USB,
  manual form if not done, other VPN plugins each need the same change,
  `nmcli` imports by the user do not get the copying), upstream status.
- Add the reusable facts to docs (where `NM_CERT_PATH` is read and by
  whom; the portal's `as-needed-by-app` shortcut being snap-level; the
  `portal-info` `'.'` app id) in `docs/gdm-graphical-session.md` or
  `docs/provider-snaps.md`, briefly.
- Commit each repo with the 50/72 convention; after each commit check
  `git status --short` and `git show --stat HEAD`.

Gate 8: issue and docs proofread (80 columns, bare-filename references,
no local names/IPs/MACs); all commits verified.

### Step 9: tear down

Stop and destroy the VMs (`vm/stop.sh`, `vm/destroy.sh`, kill the
run-qemu instance), delete snapcraft LXD instances (`lxc list --project
snapcraft`), remove the RAM image, release scratch.

Gate 9: no qemu process with our MACs; no snapcraft build instances of
ours; `agent-scratch status` shows nothing left.

Post-review note (added after the gates): an independent review of the
network-manager-snap patch found that 0004 as first written only worked
on the snapd fork, because the stock template allows no `setgroups()`
at all. The series was rewritten (getgroups first, skip the call when
empty), 0005 became a properly attributed backport of upstream
`0d0b03e7d3f3`, and the 0600-directory repair moved to its own 0006.
Re-verified on a rebuilt image with the snapd seccomp commit dropped:
the bundle still imports and connects, no `setgroups()` is attempted,
and a `/run/NetworkManager/cert` pre-created as root 0600 is repaired
to 0700 and the connection still comes up.

## Progress log (2026-12-07)

- Gate 0 passed. Server VM `vpnserver` in the waysem lab runs OpenVPN
  with `tls-auth` plus WireGuard; bundle `bundle/` (client.crt,
  client.key, ca.crt, ta.key, `tw-test.conf`, `tw-test@2.conf`, all
  referenced by relative name) connects from the host with
  `openvpn --config ... --dev null`: TLS handshake, `VERIFY OK`,
  `Initialization Sequence Completed`, AES-256-GCM data channel in the
  server log.
- Gate 1 passed. The `home` comment and the `80a13d4` commit message
  were corrected (now `a9f2720`); the tree is unchanged apart from the
  comment.
- Gate 2 passed. On the image, importing the bundle records
  `/home/<user>/Downloads/vpn/{ca.crt,client.crt,client.key,ta.key}` in
  the profile and activation is denied:
  `apparmor="DENIED" ... profile="snap.network-manager.networkmanager"
  name="/home/<user>/Downloads/vpn/ta.key" ... comm="nm-libnm-helper"`.
- Gate 3 passed. The patch adds `nmovpn_copy_referenced_file()` to
  `properties/import-export.c`, used by the importer for ca, cert, key,
  pkcs12, secret, tls-auth, tls-crypt, tls-crypt-v2, extra-certs and
  crl-verify, and by `update_connection()` in the editor for the same
  fields. Opt-in on `NM_CERT_PATH`; a file already inside the
  certificate directory is skipped. Unit test
  `test_relative_files_import` covers both states; `make check` passes
  and the test fails with the helper stubbed out. The patch applies to
  a pristine 1.12.5 tarball.
- Gate 4: the `nm-openvpn-client` part now builds from the distribution
  source with `autoreconf`, `--with-gtk4`, and the patch from
  `patches/network-manager-openvpn-copy-referenced-files.patch`. The
  source is fetched with `apt-get source` from the archive the build
  environment uses, so there is no version pin to break on an SRU (apt
  gets a private copy of the sources with deb-src added, because the
  build environment is shared with the other parts and has only binary
  indexes). First attempt failed at the final `test -f` of the GTK4
  editor: the GTK4 editor is opt-in (`--with-gtk4`).
- Gate 5 decision: the manual form is covered, by copying on save in
  the editor (same helper), rather than deferring it. The editor's copy
  is content-addressed (`<stem>-<sha256[0:8]><ext>`): Settings calls
  `update_connection` while the user types, so naming copies after the
  connection id produced one set of files per keystroke. With the
  digest, every save of the same file reuses the same name.
- Note on the dialog: the plugin's own fields are on the **Identity**
  tab (Details is Settings' page with "Make available to other users").
  The Identity page is taller than the Add VPN dialog and scrolls with
  the wheel; nothing is missing.
- Gate 6 passed. `build/pc.img` carries `snapd`, `network-manager`,
  `ubuntu-desktop-session` and `gnome-desktop-runtime` at local `x1`
  revisions, and the gadget contains
  `network-manager:vpn-creds -> ubuntu-desktop-session:vpn-creds`.
- Gate 7 passed, on the final image (Settings 50.3, VNC):
  - importing `tw-test.conf` from `~/Downloads/vpn` stored
    `vpn-creds/1000/nm-openvpn/tw-test-{ca.crt,cert.crt,key.key,
    tls-auth.key}`, 0600 owned by the user, and nothing else; the
    profile points at those paths;
  - switching it on brought up `tun0` with an address from the
    server's pool, and the service bound only to the server's tunnel
    address answered;
  - after `rm -rf ~/Downloads/vpn`, switching off and on again
    reconnected and the service still answered;
  - `tw-test@2.conf` imported the same way (`tw-test@2-*` copies);
  - the manual form (Add VPN -> OpenVPN -> Identity) saved a profile
    whose CA/cert/key became `ca-<sha8>.crt`, `client-<sha8>.crt`,
    `client-<sha8>.key` - one file per source, no per-keystroke litter;
  - regression: the embedded-certificate `.ovpn` and the WireGuard
    `.conf` still import and connect (WireGuard answered
    `wireguard-tunnel-ok`);
  - no AppArmor denial mentions `vpn-creds` anywhere in the boot.
  - Two earlier failures in this run were test assets, not the image:
    the old WireGuard `.conf` and the old `.ovpn` carried keys and a
    server config from before the server VM was recreated (WireGuard
    keys are regenerated on a fresh VM; the server now requires
    `tls-auth`). Both were regenerated and then worked.
- Trap found on the image: the editor `.so` is dlopened by Settings and
  cannot resolve symbols defined in the thin plugin (its version script
  hides everything except the plugin factory). The first build put the
  helper in `import-export.c`, which only the thin plugin links, and
  Settings died with `undefined symbol: nm_vpn_plugin_utils_get_cert_path`.
  Fix: `nmovpn_copy_referenced_file()` and `nmovpn_mkdir_parents()` live
  in `shared/utils.c`, and `nm-vpn-plugin-utils.c` moved from the core
  library to the utils library, so both the thin plugin and the editors
  link one copy. Verify with `ldd -r` on each built `.so` (zero
  "undefined symbol" lines).

## Follow-ups (not in this plan)

- Option 2: app-aware `snap routine file-access` + portal patch +
  `desktop` plug on Settings, then drop `home`.
- Fix the `'.'` portal app id for session-snap apps.
- USB sticks / removable media for imports.
- Push all local commits; release the network-manager snap (the merge
  of #88) to `26/stable`. The NM patches are upstream now; the snapd
  seccomp change was dropped (0004 never calls `setgroups()`).
- Send `0001-import-copy-referenced-files-next-to-the-profile.patch`
  to GNOME/NetworkManager-openvpn. It is prepared (commit `d8984ac` on
  tag 1.12.5 in a scratch clone) but deliberately not submitted: it
  changes importer/editor behaviour and needs the go-ahead. Once
  upstream takes it, the runtime part can go back to extracting debs.
- VPN autoconnect has no Settings UI: users would need to add the VPN
  UUID to the base connection's `connection.secondaries` (see
  Verification).
- Other VPN plugins (openconnect, strongswan, ...) are not shipped; each
  would need its own client-side packaging and importer change.

## Notes

- Related: `20261206-investigate-vpn-support.md` (the investigation
  that found this),
  `20261206-settings-network-panel-cannot-reach-networkmanager.md` (the
  panel fix), `20261127-printing-support-cups-settings-printers.md`
  (same app, same missing-plug pattern).
- Test tooling that worked: `G_MESSAGES_DEBUG=all snap run
  ubuntu-desktop-session.xdg-desktop-portal` (after stopping the user
  unit) for portal tracing; `dbus-monitor --session
  "interface=org.freedesktop.portal.Request"` for the chooser's
  returned URIs; `snap routine portal-info <pid>` and `snap routine
  file-access <snap> <path>` to reproduce the portal's decisions.
