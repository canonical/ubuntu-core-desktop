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

## Diagnostic

The gate's fallback (`ci/serial-diag.py`) now captures `ip -br addr`,
`ip -4 addr`, the netplan config, the NM unit status, `nmcli device
status` and the NetworkManager/networkd journal, which is how this was
identified. A 45-minute checkpoint fails the run early when the guest
has no IPv4 address, instead of waiting out the 4-hour boot budget.
