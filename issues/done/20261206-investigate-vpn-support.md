# Investigate VPN support: Settings UI, NM plugins, third-party snaps

## Impact / Priority

Medium, with one blocker verified. VPN use is common for corporate
access and for privacy, and "does my VPN work?" is a make-or-break
question for desktop adoption: an image that cannot join a company VPN
is unusable for many people.

Tested on a built image on 2026-12-06 (see Findings). The backend works:
OpenVPN (the plugin the network-manager snap ships) and WireGuard both
connect, carry traffic, and survive a reboot. At the time of the
investigation the desktop UI did not: Settings -> Network was completely
dead on the image as built, and after that was fixed the VPN page still
offered only WireGuard, with no working import, so a user could not
create any VPN profile. Both GUI gaps were fixed and verified afterwards:
`20261206-settings-network-panel-cannot-reach-networkmanager.md` and
`20261206-vpn-connections-cannot-be-created-from-settings.md` (in
waiting for the network-manager snap release). The remaining blocker
tests are recorded in the Resolution below.

Third-party VPN snaps work too, with one store-policy caveat: a snap
whose declaration grants `network-control` (Tailscale) auto-connects,
while one without that grant (`simple-openvpn-client`) needs an admin
`snap connect` first (Findings 6).

## Context

The network stack on Ubuntu Core Desktop is not the classic one:

- NetworkManager runs as the `network-manager` snap (model default
  channel 26/stable), not from the base. Its connections are stored as
  netplan YAML (`/etc/NetworkManager` is a layout bind to
  `$SNAP_DATA/conf`).
- The session snap (`ubuntu-desktop-session`) plugs
  `network-manager:service`, connected by the gadget (build.sh
  `gnome_gadget_connections`). The `gnome-control-center` binary lives
  in `gnome-desktop-runtime`, but the app entry -- and therefore its
  plug list -- is in the session snap.
- There is no apt, so a VPN client is either a snap or part of the
  image; third-party clients are confined snaps or unavailable.

What the network-manager snap does and does not ship (verified in
canonical/network-manager-snap, snap-26 branch):

- It ships the OpenVPN plugin: `network-manager-openvpn` is unpacked
  into the snap, `openvpn` is a stage-package, and `nm-openvpn-service`,
  `nm-openvpn-service-openvpn-helper` and `/usr/sbin/openvpn` are
  layout symlinks.
- It ships no other VPN plugin (no openconnect, strongswan, l2tp, pptp,
  sstp, vpnc, ssh).
- WireGuard is native to NetworkManager and needs no plugin.
- NM is built with `-Dpolkit=false` ("not applicable on Ubuntu Core").

Two suspected gaps motivated this issue:

1. `gnome-control-center` discovers VPN providers by reading the NM
   plugin directory on disk (libnm `nm_vpn_plugin_info_list_load()`; NM
   exposes no D-Bus plugin list). Inside the session snap that
   directory is the snap's own root, which has no
   `/usr/lib/NetworkManager/VPN`.
2. Third-party VPN clients (Tailscale, NordVPN, Proton VPN, IVPN,
   Surfshark, ZeroTier, openfortivpn ... all publish strict snaps) need
   `network-control` for `/dev/net/tun`, routes and network
   namespaces. `network-control` is `deny-auto-connection: true` in
   snapd's base declaration on every system, and it is the interface
   that grants `/dev/net/tun`. So it connects automatically only if the
   store's snap-declaration grants it for that snap (as it does for
   Tailscale); otherwise an admin must run `snap connect`, or the gadget
   must connect it at seed time.

KDE for contrast: plasma-nm reads the same on-disk plugin metadata, but
the KDE image's NM comes from the deb-repacked plasma-core-desktop snap
which ships its own `/usr/lib/NetworkManager`, so the two desktops may
behave differently and both are worth one test.

## Questions

1. Does Settings -> Network -> VPN list any provider, can a connection
   be created and brought up there, is the credential prompt shown, and
   does the shell's network menu then offer connect/disconnect?
2. If the GUI lists nothing, does `nmcli` create and activate the same
   connection (separating a GUI/plugin-discovery bug from an NM bug)?
3. Does WireGuard work, from Settings and from `nmcli`?
4. For plugins the NM snap does not ship, is the absence visible to the
   user (empty list) or silent?
5. Does a third-party strict VPN snap work after install: does its
   daemon start, does it get `network-control`, create a tunnel, and set
   routes and DNS without fighting NM?
6. Do full-tunnel mode, pushed DNS, reconnect after suspend/reboot and
   connection persistence work (netplan backend vs keyfile)?
7. Is a kill switch possible at all (needs `firewall-control`, also not
   auto-connected)?

## Test setup and method

Server: a normal (non-Core) VM on the same L2 bridge as the desktop
image (an overlay of a plain Ubuntu image is fine). Server packages are
installed with apt *inside* that guest; it is the only machine that uses
apt. Nothing is installed on the host and the host's network is not
involved. WireGuard and OpenVPN shared the VM on different ports.

Client: the built Core Desktop image, attached to the same bridge. The
shared QEMU VM lab provides the bridge and a free-MAC check.

Per VPN type -- WireGuard first (native NM, no plugin), then OpenVPN
(the plugin the NM snap ships) -- the question is: can the Core Desktop
machine connect from its own UI, receive a tunnel address, and reach
something that is only reachable through the tunnel?

This is a desktop feature test, not a CLI exercise. The required path is
the graphical one, driven as a user would drive it; `nmcli` is only used
to find out *where* the GUI failed.

### Desktop UI test (required, per VPN type)

1. Open Settings from the app grid (not from a terminal) and select
   Network. Record whether a VPN section exists at all and what it
   offers: a provider list, "import from file", or nothing.
2. Add a connection through the UI for the type under test: endpoint,
   credentials or key, and the password prompt as a user would enter it.
   Save.
3. Switch the connection on from the UI. Record the state shown and the
   exact text of any error dialog.
4. Open the shell's quick-settings network menu: the VPN entry must
   appear and show the connected state. Disconnect from there, then
   reconnect from there.
5. Close and reopen Settings, and reboot the client: the profile must
   still be listed and connectable from the UI.

Screenshots of steps 1-4 are required evidence; a journal entry is not a
substitute. A connection that only works when created and activated with
`nmcli` is a FAILED UI test, not a pass.

### Minimum evidence for a pass

1. the connection is created and activated through Settings (above);
2. the tunnel interface has an address;
3. a service bound to the server's tunnel address (not `0.0.0.0`) is
   reachable from the client;
4. the server sees the handshake (`wg show`, or the OpenVPN status log);
5. a capture on the server's outer interface shows only encapsulated
   traffic.

Evidence item 3 must bind to the tunnel address and the tunnel subnet
must not exist on the bridge, or the test can pass without a tunnel.
Item 4 is what distinguishes a real tunnel from a ping that happened to
work.

## Findings (2026-12-06)

### 1. Settings -> Network is dead (blocker; Q1 unanswerable)

Opening Settings -> Network shows "Network Unavailable / An error has
occurred and network cannot be used. Error details: NetworkManager not
running." The shell's "VPN Settings" row leads to the same panel. The
cause is not NM: the `gnome-control-center` app in the session snap has
no `network-manager` plug, so its AppArmor profile has no rule for the
NM D-Bus name and every call is denied (GetManagedObjects,
GetPermissions). Root cause, evidence and fix are in
`20261206-settings-network-panel-cannot-reach-networkmanager.md`.

Consequence: the VPN page cannot be reached, so the plugin-discovery
question (Context item 1) is still untested. Everything below was done
with `nmcli` (Q2) and with the shell menu.

### 2. OpenVPN works from the backend (Q2)

`snap run network-manager.nmcli connection import type openvpn file
<file>` and `connection up` both succeed. The tunnel comes up with an
address from the server's pool; ping to the server's tunnel address
answers; a service bound to that tunnel address only (not `0.0.0.0`)
returns its content. The server log shows the peer connection, the
assigned address, and the data channel cipher (AES-256-GCM), so this is
a real tunnel, not a lucky ping.

Practical note: the `nmcli` app has no `home` plug, so the `.ovpn` has
to be readable from the NM snap's own data dir (e.g.
`/var/snap/network-manager/current/`), not from the user's home.

### 3. WireGuard works natively (Q3, backend half)

`connection import type wireguard file <file>` and `connection up`
succeed; the kernel module loads, the interface is named after the
connection, an address is assigned, and ping plus a tunnel-only service
both work. `wg show` on the server shows the handshake and traffic.

### 4. The shell menu works for existing profiles

The quick-settings VPN tile appears, shows the connected profile, and
opens a submenu listing the profiles with toggles. Clicking the tile
connects/disconnects; clicking a profile's toggle activated the OpenVPN
profile and the tunnel came up. So the shell can switch existing VPN
profiles on and off; it cannot create one, and its "VPN Settings" row
opens the dead panel.

### 5. Persistence and reconnect (Q6, partial)

Both imported profiles are stored as netplan YAML
(`/etc/netplan/90-NM-<uuid>.yaml`, `nm-devices`/`tunnels` sections) and
survive a reboot; NM's working copies live under
`/run/NetworkManager/system-connections`. After reboot the WireGuard
profile auto-connected; the OpenVPN profile did not, although
`autoconnect` is yes and NM logged no activation attempt for it. Repeat
before treating this as a bug.

### 6. Third-party strict snaps (Q5, answered)

Two different outcomes, and the difference is the store's per-snap
snap-declaration, not the image.

**Tailscale (Canonical): auto-connects.** Its snap-declaration grants
`allow-auto-connection` for `network-control` and `firewall-control`, so
both connect at install time on this image -- the install change shows
"Connect tailscale:network-control to snapd:network-control" and
`snap connections tailscale` lists both with the system slot. The daemon
runs. Creating a tunnel only needs a login/auth key, which was not
available, so the tunnel itself was not tested.

**simple-openvpn-client (independent publisher): manual connect
needed.** Its snap-declaration has no plug rules at all, so nothing
auto-connects. Without the interfaces the OpenVPN handshake completes
(TLS and cipher negotiation) and then dies with `ERROR: Cannot open
TUN/TAP dev /dev/net/tun: Permission denied (errno=13)`, with an
AppArmor denial on `/dev/net/tun` for
`snap.simple-openvpn-client.vpn-daemon`. A non-root `snap connect`
fails with `error: access denied (try with sudo)`; there is no polkit
prompt (no `pkexec` in the image). After an admin connects
`network-control` and `firewall-control`, the tunnel works end to end:
an address from the server's pool, ping to the server's tunnel address,
a tunnel-only service reachable, and the server log shows the peer and
AES-256-GCM. NM lists the interface as "connected (externally)"; no
routing or DNS fight. It survives a reboot: the interfaces stay
connected, the daemon starts at boot and re-establishes the tunnel.

So the manual `snap connect` is not an artefact of the unsigned/dev
image: the same image auto-connects Tailscale's privileged interfaces
from the store's declaration. It is per-snap store policy -- a
publisher requests auto-connection for a specific snap, or a brand
store or gadget grants it. Signing the image and publishing the snap
through the store does not change this by itself; the declaration does.

Separately, `simple-openvpn-client` also needs its profile placed at
`/var/snap/simple-openvpn-client/common/client.ovpn`, which needs root
too -- a property of that snap's design, not of confinement policy.

### 7. Settings VPN page, after the panel fix (Q1, answered)

With the `network-manager` plug added to `gnome-control-center` and the
image rebuilt, Settings -> Network works: it lists the wired
connections with addresses and shows a VPN section. Pressing "+" there
opens "Add VPN", which offers only **WireGuard** and **Import from
file...** -- no OpenVPN provider. That confirms the plugin-metadata
hypothesis: the network-manager snap has
`usr/lib/NetworkManager/VPN/nm-openvpn-service.name`, the session snap
has no `/usr/lib/NetworkManager` at all, and libnm only discovers
providers from that directory.

Import does not rescue it. A valid `.ovpn` is rejected with "The name of
the WireGuard config must be a valid interface name followed by
'.conf'" (the importer falls back to WireGuard), and a WireGuard
`.conf` in the user's home fails with "Failed to open file ...:
Permission denied" -- the app has no `home` plug and opens the chosen
path directly instead of the document-portal URI.

So no VPN profile can be created from the GUI, for two independent
reasons. Both are tracked in
`20261206-vpn-connections-cannot-be-created-from-settings.md`.

### 8. Still not tested

- Creating and activating a VPN from Settings (blocked by item 7).
- Other plugins the NM snap does not ship (openconnect, strongswan,
  l2tp, pptp, sstp, vpnc, ssh).
- Full tunnel with pushed DNS, kill switch, suspend/resume.

## Next steps

1. Fix the two GUI blockers in
   `20261206-vpn-connections-cannot-be-created-from-settings.md`
   (plugin metadata visibility, and reading the imported file), then run
   the Desktop UI test above end to end.
2. Decide on the unshipped plugins: add them to the NM snap, or document
   which VPN types are supported.
3. Third-party snaps: a snap whose declaration grants the privileged
   interfaces (Tailscale) works out of the box; one without the grant
   needs `snap connect` as admin. For snaps that should work
   out of the box, the publisher must request auto-connection from the
   store (or a brand store/gadget must grant it); signing the image
   does not change this.
4. Repeat the reboot test for OpenVPN autoconnect.
5. Then full tunnel, pushed DNS, kill switch.

## Notes

- Related: `20261206-settings-network-panel-cannot-reach-networkmanager.md`
  (the Settings blocker found here).
- Related: `20261127-printing-support-cups-settings-printers.md` (same
  missing-plug pattern on the same app, for CUPS; fix both in one pass).
- Related: `20261029-polkit-client-interface-for-kcm-prompts.md` (NM
  here runs without polkit; activation needed no prompt in this test).
- Related: `20260915-followup-confined-session-apparmor-gaps.md` for the
  general confined-session denial method.
- `20261116-network-install.md` is unrelated (install-time downloads).

## Resolution (2026-12-21)

Investigation complete. The Settings Network panel and the Add VPN /
credential-copy path were fixed and verified as recorded in
`20261206-settings-network-panel-cannot-reach-networkmanager.md` and
`20261206-vpn-connections-cannot-be-created-from-settings.md`; the
latter is in waiting only for the network-manager snap release that
carries PR #88.

The three untested blockers were exercised on a rebuilt image with the
local network-manager snap (2026-12-21):

- Password prompt: the auth dialog appears for a password-with-
  certificates profile and for an encrypted private key, and both
  connections come up. The username must be set on the Identity page
  (`vpn.data` username); the dialog prompts only secrets.
- Pushed routes, DNS and full tunnel: a pushed route, pushed DNS with
  search domain (`corp.test`) and `redirect-gateway def1` all apply;
  full-tunnel traffic reaches external destinations through the server.
- OpenVPN autoconnect: NM does not implement `connection.autoconnect`
  for VPN profiles. Adding the profile UUID to the base connection's
  `connection.secondaries` auto-connects it at boot (verified after
  reboot); Settings 50 has no UI for that.

Also fixed in this repo: the gadget now connects the local
network-manager snap's `nmcli` plug to its service slot, matching the
store declaration, so `snap run network-manager.nmcli` works on locally
built images.

Remaining work is tracked in the waiting issue's follow-ups (network-
manager snap release, other plugins, USB import, upstream
NetworkManager-openvpn patch, portal app-aware file access).
