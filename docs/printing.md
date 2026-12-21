# Printing and CUPS in Ubuntu Core Desktop

Read when working on printing, CUPS, the Printers panel or print
backends.

## Provider and services

The OpenPrinting `cups` snap (`latest/stable`, store id
`m1eQacDdXCthEwWQrESei3Zao3d5gfJF`) provides cupsd in both the GNOME
and KDE models. The `avahi` snap is already in the models.

cupsd listens on `/run/cups/cups.sock`, plus TCP 631 and its
snap-common socket. `cups.cupsd` is active.

`cups.cups-browsed` is intentionally disabled in the custom-core base
by a systemd drop-in condition,
`ConditionPathExists=/etc/ucd-cups-browsed-enabled`, in both
`/etc/systemd/system` and the factory writable tree. cups-browsed
mirrors local queues into `implicitclass://` ghost printers in the
panel and triggers colord denials. Discovery for Settings comes from
CUPS DNS-SD over Avahi instead. Create the marker file to opt in.

## Transport

Session clients reach cupsd through the `cups-control` interface:
`gnome-control-center`, `gsd-print-notifications`, portal backends
and apps. There is no TCP client path.

Gadget connections in `build.sh`:

- `session:cups-control -> cups:cups-control`
- `gnome-desktop-runtime:cups-control -> cups:cups-control`
- `gnome-desktop-runtime:polkit -> system:polkit`
- `gnome-desktop-runtime:network -> system:network`
- `cups:avahi-control -> avahi:avahi-control`
- `cups:raw-usb`, `cups:network`, `cups:network-bind`
- `session:avahi-observe -> avahi:avahi-observe`
- `session:packagekit-session -> snap-store:packagekit-session`

The cups snap's own CLI apps cannot connect `cups-host` on Core: the
store snap declaration allows that plug only on a core slot. They use
the snap's `network` plug and reach cupsd through the default socket
or TCP 631.

## Discovery and the Printers panel

`cups:avahi-control` lets cupsd advertise and browse DNS-SD. The
session's `avahi-observe` plug on `gnome-control-center` and
`gsd-print-notifications` covers libcups Avahi probes.

The panel's Add Printer dialog lists DNS-SD devices and uses
system-config-printer's `GroupPhysicalDevices`. GNOME Control Center
50 has no manual URI field; its search entry only does host discovery.
The manual URI path is:

    snap run cups.lpadmin -p NAME -E -v ipp://HOST:PORT/ipp/print -m everywhere

The panel also lists libcups temporary discovered destinations
alongside real CUPS queues. This is normal client-side `cupsGetDests`
DNS-SD behaviour, not extra queues.

## Admin path: cups-pk-helper

`cups-pk-helper` is staged in `gnome-desktop-runtime` and runs there
as a system-bus daemon app:

- dbus slot for `org.opensuse.CupsPkHelper.Mechanism`
- custom snapd `cups-pk-helper` interface slot for the daemon's
  receive/send rules on path `/`
- `polkit` plug with action prefix
  `org.opensuse.cupspkhelper.mechanism`; policy at `meta/polkit` is
  delivered by snapd under a snap-prefixed filename
- `cups-control` and `network` plugs

Snapd fork changes: the `cups-control` connected-plug policy allows
D-Bus to `org.opensuse.CupsPkHelper.Mechanism` on path `/`,
Introspect, and a widened colord `ColorManager{,/**}` rule; a new
`cups-pk-helper` interface supplies the daemon side; the
`avahi-control` `EntryGroup.StateChanged` slot rule is fixed for
AppArmor 5.

Polkit unlock uses gnome-shell's polkit-agent. The helper runs as
confined root through snapd activation, not as the deb's
`User=cups-pk-helper`.

## Printers panel support

The panel requires the system-config-printer session service for
`GetBestDrivers` and `GroupPhysicalDevices`. The runtime stages
`system-config-printer-common` (python modules, `scp-dbus-service`)
and `libcupsfilters2-common` (`data/testprint`). The session app
`system-config-printer` runs `scp-dbus-service` through the runtime
python with `PYTHONPATH` and
`CUPSHELPERS_XMLDIR=$SNAP/gnome/etc/cupshelpers`. It has a session
dbus slot for `org.fedoraproject.Config.Printing` and a `cups-control`
plug. The base vendors
`/usr/share/dbus-1/services/org.fedoraproject.Config.Printing.service`.

Runtime patches in `override-prime`:

- `scp-dbus-service.py` `ppdnamelist` `list()` fix
- `cupspk.py` and `asyncpk1.py`: `get_object(..., introspect=False)`
  and the 4-arg `DevicesGet` shortcut, to avoid unique-name
  Introspect denials

`gnome-control-center` gets `CUPS_DATADIR=$SNAP/gnome/usr/share/cups`
for the Test Page (`cupsPrintFile2`) and a layout bind for
`gnome-control-center-print-renderer`.
`org.freedesktop.PackageKit.Modify.InstallPrinterDrivers` is
available through the session `packagekit-session` dbus plug to
snap-store.

## Applications and portals

GTK3 uses `libprintbackend-cups.so`; GTK4 has a static CUPS backend.
LibreOffice and Qt apps use `cups-control`.

`xdg-desktop-portal-gnome` and `-gtk` implement
`org.freedesktop.impl.portal.Print` and need `cups-control` plus
`avahi-observe`. Without them the print dialog only shows Print to
File.

Store apps: evince uses the `cups` content plug (auto-connected at
install); LibreOffice uses `cups-control` (auto-connected at
install). Manual fallbacks:

    snap connect <app>:cups cups:cups
    snap connect <app>:cups-control cups:cups-control

The old `<app>:cups cups:cups-host` form is invalid. Store apps may
still need desktop/wayland/x11 connections for a window (see the
app-center connection issue).

## Emulator rig and CI

`tools/print-test.sh` runs in the guest as root or with `--ssh`. It
uses `cups.ippeveprinter` in-guest, creates a driverless queue, prints
a known 2-page PDF, asserts spool file, page count and text, checks
for scoped AppArmor denials, runs a raw `socket://` sanity check to an
`nc` listener, and tears down. The raw check is a socket queue because
the cups snap ships no `file` backend and CUPS defaults to
`FileDevice No`. CI runs the script in the GNOME and KDE boot gates.

For Settings panel discovered-add tests, run the emulator on the host
over a bridge. An in-guest emulator triggers the cups-filters
driverless `localhost` rewrite and the ippeveprinter Host check bug.
Use single-word emulator arguments (the cups snap's
`scripts/run-util` unquoted exec splits spaces) and
`-f application/pdf` (otherwise the spool file is URF).

Known benign denials and noise: cupsd usb `net_admin`, cups CLI Avahi
Ping, gcc `/run/samba` mkdir, system-config-printer AT-SPI/fontconfig,
portal-gnome colord `FindDeviceById`/`Properties.GetAll`, and
`gsd-print-notifications` spawning missing `/usr/libexec/gsd-printer`.

## Debugging a stuck queue

- `snap services cups`
- `snap connections | grep -Ei 'cups|avahi'`
- `snap logs -n 100 cups.cupsd`
- `snap run cups.lpstat -t`
- `snap run cups.lpinfo -v`
- `snap run cups.lpoptions -p <printer> -l`
- cupsd logs: `/var/snap/cups/current/var/log/error_log` (and
  `access_log`)
- `journalctl -b`, filtered for `apparmor="DENIED"` lines mentioning
  `cups`, `CupsPkHelper`, `PackageKit` or `print`
- polkit action: `org.opensuse.cupspkhelper.mechanism.all-edit`
- queue state: `/var/snap/cups/common/etc/cups`

The hardware USB path is untested: there is no usable USB-printer
emulator.
