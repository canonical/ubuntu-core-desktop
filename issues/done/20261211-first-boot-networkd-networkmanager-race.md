# First boot can end with no network: networkd and NetworkManager race

## Impact / Priority

Medium-high. On a first boot the guest can end up with **no IPv4
address at all** (`enp0s4` up, only a link-local IPv6, no default
route) while everything else is healthy: sshd listens on `:22`, snapd
and GDM run. Anything that depends on the network (SSH, store
operations, the boot gate) then hangs instead of failing fast.

Observed intermittently on the arm64 boot gate: two runs had no
network for the whole 45-minute checkpoint, another run got a lease
within minutes. It is not arch-specific by nature (the same base and
netplan config are used on amd64) but is easier to hit on the slower
arm64 boot.

## Evidence (gate diagnostic, serial console login)

    systemd-networkd: enp0s4: Configuring with
      /run/systemd/network/10-netplan-all-en.network
    systemd-networkd: enp0s4: Link UP
    NetworkManager:   device (enp0s4): carrier: link connected
    NetworkManager:   manager: (enp0s4): new Ethernet device
    NetworkManager:   manager: startup complete
    systemd-networkd: enp0s4: Unmanaging interface.
    systemd-networkd: enp0s4: DHCP lease lost

After that, NetworkManager logs no activation or DHCP attempt for
`enp0s4`, and `ip -br addr` shows only `fe80::...` on the interface.

Root cause: the netplan config in the base
(`/etc/netplan/00-snapd-config.yaml`) matches `en*`/`eth*` with
`dhcp4: true` and no `renderer:`. Netplan therefore generates a
networkd unit (`10-netplan-all-en.network`), and networkd leases the
address early in boot. NetworkManager starts minutes later (it is a
snap), takes the device, and networkd drops the lease - but NM has no
connection profile for the interface (netplan generated a networkd
file, not an NM profile), so nothing renews it.

## Why it is intermittent

It depends on the order: if NM comes up before networkd configures the
interface, NM leases and keeps the address; if networkd wins the race,
the lease is lost when NM takes over.

## Fix direction

- Give the netplan definitions an explicit
  `renderer: NetworkManager` (desktop image, NM is the network
  manager), so networkd never configures these interfaces; or
- disable/mask systemd-networkd in the base, or
- have NM adopt and renew the existing lease when it takes over.

The netplan file ships in the base snap (core-base-desktop), so the
fix belongs there, not in this repo's image scripts.

## Fix (implemented)

Canonical fix is in core-base-desktop, branch
`fix/network-manager-default-renderer`, commit 0d1198f: the desktop
variant ships
`variants/desktop/static/etc/netplan/00-default-nm-renderer.yaml` with

    network:
      renderer: NetworkManager

`hooks-build/100-factory-files.build` already copies `/etc/netplan`
into `/usr/share/factory/writable/system-data/etc/netplan`, so the
renderer file is present in both the squashfs `/etc` and the factory
tree seeded on first boot.

Why this layer: the network-manager snap's `_switch_defaultrenderer`
(`snap-common/bin/snap-config.sh:152`) writes exactly this file, but
calls `netplan Apply` only when it creates the file. On first boot the
install-time configure hook returns before Apply, and the retry when
the daemon starts skips it because the file already exists. Shipping
the file in the base means netplan's boot-time generator sees
NetworkManager as the renderer before NM starts: no networkd unit is
generated, networkd never leases the interface, and NM's own netplan
profile exists when the daemon starts. Networkd is not disabled (see
docs/diagnostics-methodology.md, "Do not disable networkd as a fix").

Image-repo note: branch `fix/arm64-network-race` also carries commit
c35cbdd, which patches the netplan files in `build.sh` while
unpacking the base snap. That was a test harness only and is NOT the
fix; do not merge that commit.

Verification (2026-12-11, amd64/KVM): the patched desktop-variant base
was built locally with `tools/build-variant.sh desktop`, then a fresh
image was assembled with `build.sh --base-snap <patched base>` (no
build.sh netplan patch) and booted twice from clean qcow2 overlays.
Both first boots:

- guest `netplan get` reports global `renderer: NetworkManager` and
  the shipped `00-snapd-config.yaml` still has bare `dhcp4: true`
  (no per-device renderer); `/etc/netplan` mtimes are the image build
  time, not boot time;
- `/run/NetworkManager/system-connections/netplan-all-en.nmconnection`
  exists (netplan-generated) and NM activates `netplan-all-en`;
- `networkctl status enp0s2` is `routable (unmanaged)`,
  `/run/systemd/network/` is empty, and the networkd journal has only
  `Link UP` / `Gained carrier` / `Gained IPv6LL` - no `Configuring
  with 10-netplan...`, no `Unmanaging interface`, no `DHCP lease
  lost`;
- NM has `ipv4.method: auto`, gets 10.0.2.15/24 and
  `default via 10.0.2.2 dev enp0s2`;
- SSH on the forwarded port works (IPv4 up ~110 s after boot start,
  when NM starts).

No IPv4 before NM starts is expected with this design and is fine;
the bug was that NM never got a profile after taking the device.

Upstream follow-up: the network-manager snap should make its first
boot reliable on its own (ship the renderer file, or apply netplan
config unconditionally and adopt existing leases), so other bases get
the fix too. Until then the desktop variant ships the file.

## Merged fix and gate evidence (2026-12-11)

- `core-base-desktop` PR #97 merged as `1d64f75` (rebase of `0d1198f`);
  the desktop variant now ships
  `variants/desktop/static/etc/netplan/00-default-nm-renderer.yaml`.
- Strict arm64 gate run `48719547038` (test base override):
  `ip` shows `10.0.2.15/24`, `default via 10.0.2.2 proto dhcp`;
  `nmcli device status` shows `enp0s4 connected netplan-all-en` and
  `nmcli connection show` has the netplan profile on `enp0s4`; no
  networkd management and no no-IPv4 checkpoint; SSH up at t=838s.
- That run fails on a separate first-session/provd bug
  (`20261211-first-session-registration-provd-path.md`), not on the
  network.
- Final production-asset gate run `48768049797` (no overrides):
  `10.0.2.15/24`, default via `10.0.2.2`, `enp0s4 connected
  netplan-all-en`, no networkd management, no no-IPv4 checkpoint; the
  run passes all assertions including the real wizard.

## Diagnostic

The gate's fallback (`ci/serial-diag.py`) now captures `ip -br addr`,
`ip -4 addr`, the netplan config, the NM unit status, `nmcli device
status` and the NetworkManager/networkd journal, which is how this was
identified. A 45-minute checkpoint fails the run early when the guest
has no IPv4 address, instead of waiting out the 4-hour boot budget.

## Status

FIXED 2026-12-11. The production base ships the NetworkManager
renderer file; the strict arm64 gate shows NM owns `enp0s4` with IPv4
and no networkd management. The network-manager snap should still
ship/apply the renderer itself so other bases get the fix.
