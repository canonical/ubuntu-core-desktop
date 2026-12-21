# Printing: make Settings > Printers and printing from apps work

## Impact / Priority

High. A user who plugs in a USB printer or has an IPP/AirPrint printer
on the network expects to open Settings > Printers, see it, add it, and
print from any application. On the current image none of that can work:
the image ships no CUPS daemon at all, so the Printers panel can only
ever show an empty list and every application's print dialog shows no
destinations. Printing is a baseline desktop feature, and a user with a
printer has no path forward in the GUI (and no useful error either).
Priority derived from that expected end-user behaviour; nobody has yet
run the end-to-end test below, so the exact failure mode per step is
unconfirmed.

## Current state (checked 2026-11-27)

The printing chain is unbuilt, not merely broken:

- No CUPS daemon anywhere in the image.
  `ci/ubuntu-core-desktop-26-amd64.model` ships `avahi` but no `cups`
  snap. The KDE gadget list
  (`kde_gadget_connections` in `build.sh`) already declares
  `plasma-desktop-session:cups-control -> cups:cups-control` and
  `:avahi-control -> avahi:avahi-control`, pointing at the OpenPrinting
  `cups` snap (id `m1eQacDdXCthEwWQrESei3Zao3d5gfJF`, 2.4.20-1, base
  core26, `raw-usb` + `avahi-control` + `cups-host` plugs on cupsd);
  with no such snap in the image those connections are ignored. The
  GNOME gadget list has no cups/avahi connection at all.
- `ubuntu-desktop-session-snap` declares snap-level `cups-control` and
  `avahi-control` plugs, but no app references them (each name occurs
  exactly once, as the definition). In particular
  `gnome-control-center`'s plug list has no `cups-control`, no
  `avahi-control`, no `polkit-agent` and no `network`, so it has no
  mediated path to a cupsd even if one were running.
- No `cups-pk-helper` and no polkit policy for it in
  `gnome-desktop-runtime` (`unsquashfs -l` finds neither a
  `cupspkhelper` policy file nor a helper). The panel's admin path is
  real and hardcoded, so this is a concrete blocker, not a theory:
  strings in `usr/bin/gnome-control-center` reference
  `org.opensuse.CupsPkHelper.Mechanism` and the polkit action
  `org.opensuse.cupspkhelper.mechanism.all-edit`, and the panel carries
  the message "Your system does not have the cups-pk-helper's policy
  \"org.opensuse.cupspkhelper.mechanism.all-edit\" installed. Please
  check your installation" - which is exactly what a user will see when
  they press Add Printer or Unlock once cupsd exists. libcups alone
  can only query queues; it cannot add or modify them.
- `gsd-print-notifications` is wired as a session app (D-Bus
  `org.gnome.SettingsDaemon.PrintNotifications`), and `gsd-printer`
  exists in the runtime with no app wrapper; both are inert without
  cupsd.

What does already exist (so this is mostly wiring, not new packaging):

- GNOME's Printers panel itself: `gnome-printers-panel.desktop` and
  `gnome-control-center-print-renderer` in `gnome-desktop-runtime`.
- GTK3's CUPS print backend (`libprintbackend-cups.so`) plus
  `libcups.so.2` in `gnome-desktop-runtime`. GTK4 (4.14+) links its
  CUPS backend statically instead of shipping a module - do not
  conclude "missing backend" from the absence of a
  `gtk-4.0/*/printbackends` directory; verify by printing.
- The base's `/var/cups` mkdir workaround in
  `core-base-desktop/hooks/020-extra-files.chroot`, which exists to stop
  the `cups` interface creating writable mimics.

## Approach: emulate the printer, then one physical pass

Do the implementation and as much verification as possible against a
software printer, and only take the result to real hardware once the
emulated matrix is green. The emulator is CUPS's own IPP Everywhere
printer application, `ippeveprinter`:

- It is already inside the cups snap as an app (`ippeveprinter`, with
  `network`, `network-bind`, `avahi-control`, `home` and `raw-usb`
  plugs), so it runs on the image under test with no extra packaging.
  The host has it too (`cups-ipp-utils`), which covers the
  cross-network case.
- It advertises itself over DNS-SD, serves IPP Everywhere, and writes
  every received job to a spool directory (`-k`), so discovery,
  driverless model generation, job submission and the document content
  itself are all observable and assertable in CI.
- Several instances on different ports emulate several printers
  (plain, duplex, authenticated, or one loaded from a specific PPD).

What it cannot emulate, and which therefore stays a hardware check:

- USB enumeration and hotplug. There is no usable USB-printer emulator
  here: `umockdev` fakes libusb only through LD_PRELOAD, which cannot
  reach a confined snap daemon; `ipp-usb` converts a real USB printer
  to IPP (the opposite direction); and USB/IP or QEMU `usb-host` both
  need a real device at the far end. A UDC-capable board presenting a
  printer-class gadget (`g_printer`/`raw-gadget`) is the only true
  emulation, and is not worth building unless the USB path turns out
  to hold the bugs.
- Legacy PPD-only printers: `-P <ppd>` advertises that model's
  attributes, but does not prove the image ships the right driver and
  ghostscript chain for it.
- Hardware faults: out of paper, jams, sleep/wake, colour accuracy.

So: implement and verify against the emulator, get all of Stage 1 below
green, and only then run Stage 2 once on a real printer - a network
AirPrint printer is enough to close it, with USB covered too if one is
available.

## Task

Make printing work end to end for a GNOME Core Desktop user: Settings >
Printers lists, adds, configures and removes printers, and applications
can print to them. Build it against the emulator described in
"Approach" and "Test rig": the only part that may wait for hardware is
the final physical pass.

Decisions to take first (record them in this file when decided):

1. Provider. Use the OpenPrinting `cups` snap (already referenced by
   the KDE gadget connections, already supports core26 and USB via
   `raw-usb`) or build our own provider snap. Prefer the existing one
   unless it fails the USB/network tests below.
2. Transport to clients. The `cups` snap offers both the classic
   `cups-control` interface and a `cups` content slot
   (`cups-socket-directory: $SNAP_COMMON/run`), and it falls back to
   `$SNAP_COMMON/run/cups.sock` and port 10631 if `/run/cups/cups.sock`
   or TCP 631 are already taken. Pick one and make every client path
   below use it consistently; do not leave clients guessing between
   the socket, TCP 631 and TCP 10631.
3. Admin path. Add `cups-pk-helper` (plus its polkit policy) to the
   session content, and give `gnome-control-center` the `polkit-agent`
   and appropriate `cups-control`/`cups` plug, or justify a different
   mechanism in this file.
4. Discovery. Keep the `avahi` snap (already in the model) and decide
   whether `cups-browsed` (part of the cups snap) is the discovery
   path, so the panel's device list is populated without the user
   typing a URI.

## Work items

1. Add the cups snap to the GNOME model (and keep it in the KDE model,
   where the connections are already declared but the snap is absent),
   with the `avahi`/`cups`/`cups-control` connections in
   `gnome_gadget_connections`/`kde_gadget_connections` rather than a
   runtime retry loop (gadget connections only apply at seed/remodel
   time - see
   `20260915-app-center-installed-snaps-need-desktop-interface-connections.md`
   for why that matters for runtime-installed apps). Include
   `cups:avahi-control -> avahi:avahi-control`: without it cupsd (and
   the emulator) cannot advertise over DNS-SD, so discovery and
   `lpinfo -v` show nothing and only manual URIs work.
2. Extend `gnome-control-center`'s plugs in the session snap
   (`cups-control`, `polkit-agent`, and `network` if clients are to use
   TCP), and add `cups-pk-helper` + its polkit policy to
   `gnome-desktop-runtime`.
3. Wrap `gsd-printer` as a session app if the notification daemon needs
   it (it is the CUPS-queue event source that fans out to
   `gsd-print-notifications`).
4. Make the panel's admin requests actually reach the helper: verify
   the polkit action is prompted and granted for a normal user in the
   `sudo`/`admin` group on this image (see the `polkit-client`
   investigation for how confined clients prompt:
   `20261029-polkit-client-interface-for-kcm-prompts.md`).
5. Decide the app story for non-session snaps (Store-installed apps
   that print): `cups`/`cups-control` are deny-auto-connection, so a
   store app gets no printer access unless the user connects it. Decide
   whether that is acceptable and document the `snap connect <app>:cups`
   incantation, or whether the session should expose a socket every app
   inherits.
6. Document the result in `docs/` (a "printing" section in
   `gdm-graphical-session.md` or a new short doc): which snap provides
   cupsd, which socket/port clients use, which interface is connected
   where, and how to debug a stuck queue.
7. Land the emulator rig as a script (e.g. `tools/print-test.sh`):
   start `ippeveprinter`, print a known document through the image,
   assert the spool file, tear down. Keep it runnable by hand on a test
   VM too, since it is how most of this issue gets implemented.

## Test rig: ippeveprinter

On the image under test, inside the cups snap (no hardware, no
networking):

    sudo snap run cups.ippeveprinter -p 8631 -k -2 \
        -d /var/snap/cups/common/spooltest \
        -m "UCD Test Duplex" -l "Lab" -M "OpenPrinting" \
        "UCD Test Duplex"

(`-2` = reports duplex support; `-k` keeps the received files; `-d`
selects the spool directory.)

From the host, to exercise the network path (bridged/macvtap networking
in the VM - multicast does not cross QEMU user-mode NAT):

    ippeveprinter -p 8631 -k -2 -d /var/tmp/printspool \
        "UCD Test Duplex"

How to use it:

- Discovery: `ippfind` and `avahi-browse -rt _ipp._tcp` on the host, and
  `sudo snap run cups.ippfind` on the image, must list the service.
  This is what the Printers panel's device list is fed from. Inside the
  image the emulator needs the same `avahi-control` connection that
  cupsd uses (`snap connections cups`); without it it still serves IPP
  but is not discovered.
- Job proof: after printing, the spool directory holds the received
  document (PDF by default). Assert on it - file exists, expected page
  count, and a text or render match (`pdftotext`, or `pdftoppm -png` to
  look at it).
- More printers: further instances on 8632/8633 for a single-sided one,
  an `-A` authenticated one, and one loaded from a specific PPD with
  `-P /path/to/model.ppd`.
- CI: run the same command, print through the image, assert the spool
  file. This is the regression gate for printing; do not substitute the
  `file:` backend for it, which skips IPP and the driverless model path
  entirely.

## Verification

Two stages. Stage 1 is everything that can be done with the simulated
printer and must be fully green before Stage 2 starts; Stage 2 is the
single physical pass that repeats the same flows against real hardware.
Run both on a freshly built image (not a live-patched one) and record
the commands and output in this file. Stage 1 sections are tagged
`[emulated]`, Stage 2 `[hardware]`.

### A. Prerequisites: the daemon is up and the session can reach it

Applies to both stages.

1. `snap list cups avahi` and `snap connections | grep -i cups` -
   cupsd's system daemon is active, and every intended plug
   (`ubuntu-desktop-session:cups-control` or `:cups`,
   `plasma-desktop-session:cups-control`) shows a connected slot.
2. `snap services cups` shows `cups.cupsd` (and `cups.cups-browsed` if
   discovery relies on it) enabled and active; `snap logs -n 100
   cups.cupsd` has no bind/permission error.
3. From the host, `cups.lpstat -h /run/cups/cups.sock -t` (or
   `cups.lpstat -t`) reports the scheduler is running and lists zero or
   more queues.
4. Open Settings > Printers. Expected: the panel opens without an error
   banner and the list is empty (not stuck on a spinner).
5. From inside a session app's confinement, the socket is reachable:
   the panel is not a shell, so use the panel itself plus
   `journalctl -b --user | grep -i print` to confirm it did not log
   "Failed to connect to server" / EACCES when it queried cupsd.
6. The admin helper is present: open Settings > Printers, press Add
   Printer (or Unlock). Expected: no message about
   "cups-pk-helper's policy ... installed". That exact message means
   the helper/policy from "Current state" is still missing, and no
   printer can be added or modified from the GUI regardless of cupsd.

### B. Add a printer over IPP [emulated]

1. Start the emulator per "Test rig" above - on the image itself, or on
   a bridged host. For the discovery checks it must be reachable from
   the image over the network.
2. Settings > Printers > Add Printer. Expected: the emulated printer
   appears in the discovered device list by itself (this is the
   avahi/cups-browsed path). If it does not, record that as a failed
   discovery check but continue.
3. Add it by URI as the fallback path:
   `ipp://<emulator-host>:8631/ipp/print`. Expected: the panel finds a
   driver automatically (driverless/IPP Everywhere) and adds the queue
   without asking for a PPD file - this is the same code path a real
   AirPrint printer uses.
4. Confirm the queue exists and is accepting work:
   `cups.lpstat -t` lists `<printer>` and shows "accepting requests",
   `cups.lpinfo -v` lists the `ipp://` device.
5. Print the panel's own test page (printer menu > Print Test Page).
   Expected: a job file appears in the emulator's spool directory and
   the queue shows a completed job.
6. Repeat with the second emulated instance (single-sided) and confirm
   the two queues are listed separately and the panel shows each
   printer's own options (duplex present only on the first).

### C. Physical pass: real printer [hardware]

Run this once, after every Stage 1 section is green. A network
AirPrint printer closes this step on its own; do the USB part too if a
USB printer is available, since USB enumeration cannot be emulated
(see "Approach").

Network (AirPrint) printer:

1. Put the printer on the same network as the VM (bridged/macvtap, not
   user-mode NAT - multicast discovery does not cross user-mode
   networking; see `docs/build-tools.md` QEMU networking notes).
2. Settings > Printers > Add Printer. Expected: the real printer is
   discovered by name, and adding it needs no PPD, exactly as with the
   emulator in step B.
3. Print the panel's test page: paper comes out. Then print from one
   application (D) and confirm the same.

USB printer:

4. Boot the image, log in, then plug the printer in (hotplug is the
   case that matters; also test a printer already attached at boot).
5. `lsusb` shows the printer; `dmesg | tail` shows it enumerating.
6. `cups.lpinfo -v` lists a `usb://<vendor>/<model>` device; Settings >
   Printers shows it in the discovered list.
7. Add it, then print the test page. Expected: output on paper, job
   completes.
8. Unplug and replug while the panel is open: the panel must not crash
   or hang, and the queue must go to "unplugged/stopped" rather than
   silently vanishing.

Anything that fails here but passed in Stage 1 is a hardware-only
defect: record it and keep this section open until it is fixed and
re-run.

### D. Print from applications [emulated]

1. GTK3 app: open a document, Ctrl+P. Expected: the print dialog lists
   the emulated printer, the options from its attributes (duplex on the
   `-2` instance) are populated, and the job lands in the spool
   directory as a valid PDF.
2. GTK4 app: same check. (This is the one that proves the "no
   printbackends directory" question above is a non-issue.)
3. A non-GTK app that prints (LibreOffice or any Qt app present in the
   image): same check.
4. "Print to File" / "Save as PDF" still works with cupsd stopped -
   this is the negative control proving the dialog itself is fine when
   CUPS is not.
5. A Store-installed app (e.g. LibreOffice from the store if not
   preinstalled): record whether the printer appears, and whether
   `snap connect <app>:cups cups:cups-host` changes it. Whatever the
   answer, it must match the decision in work item 5.

### E. Queue and job management in Settings > Printers [emulated]

1. The printer's detail page shows state (idle/processing/stopped),
   location, model/driver, and its job list.
2. Print two jobs, then cancel one from the panel. Expected: the
   cancelled job disappears from `cups.lpstat -o` and the other
   completes.
3. Disable the printer (or stop cupsd's queue), print, re-enable:
   the job is held and then prints, and the panel reflects the state
   change.
4. Set the printer as default; confirm `cups.lpoptions` reports it and
   that a print from an app with "no printer chosen" goes there.
5. Remove the printer from the panel: it disappears from `cups.lpstat
   -t`, and Settings > Printers goes back to the empty state.
6. Add, then re-add the same printer: no duplicate queue is created.

### F. Persistence, reboot and multi-user [emulated]

1. Reboot with the queue configured (emulator restarted, same port and
   name): the printer is still there, still the default, and still
   prints. (Nothing in the chain may live in a tmpfs or a per-boot
   directory.)
2. Log in as a second local user: the queue is visible (queues are
   system-wide), and that user can print without re-adding it.
3. Log the second user out and back in while a job is queued: the job
   is unaffected.
4. Confirm the queue survives `snap refresh cups` (if the snap is
   refreshed between those steps), i.e. queue state lives in
   `$SNAP_COMMON`, not in the snap revision.

### G. Job-content assertion and CI gate [emulated]

This is the check CI runs; it must fail if printing regresses.

1. Print a known document to the emulated queue from an app and from
   `cups.lp`, then assert on the spool file: it exists, has the
   expected page count, and its text or rendered image matches what was
   sent (`pdftotext`, or `pdftoppm -png` and compare).
2. Assert the *absence* of the failure signatures instead of only a
   non-zero exit: no `apparmor="DENIED"` for the session/cups profiles
   in `journalctl -b`, no "Unable to connect to server" in the panel
   log, no job stuck in `cups.lpstat -o`.
3. Sanity-check the raw chain once, without IPP: a queue writing
   straight to a file (`cups.lpadmin -p ucd-test -E -v
   file:/var/snap/cups/common/ucd-test.out -m raw`, then `echo hello |
   cups.lp -d ucd-test`) must produce that file. This skips IPP and
   driverless, so it is a sanity check only - step 1 is the real gate.
4. Remove the test queues afterwards.

### H. Evidence to collect when any step fails

- `snap connections | grep -Ei 'cups|avahi'` and `snap interface
  cups-control`.
- `journalctl -b` filtered for `cups`, `apparmor="DENIED"` with
  `cups`, and the session snap's profile; `snap logs -n 200 cups.cupsd`
  and `... cups.cups-browsed`.
- The panel's own failure text (screenshot), plus
  `journalctl -b --user | grep -i print`, and whether polkit logged a
  prompt/dismissal for the cups-pk-helper action.
- `cups.lpstat -t`, `cups.lpinfo -v`, `cups.lpoptions -p <printer> -l`,
  and the cupsd.conf `Listen`/`Port` lines actually in use.

## Definition of done

- Stage 1 (A-G, `[emulated]`) is fully green on a freshly built image
  against the `ippeveprinter` rig, with the commands and spool-file
  assertions recorded in this file.
- Stage 2 (C's `[hardware]` half) has been run once on a physical
  printer - a network AirPrint printer is sufficient; USB is covered
  too where hardware allows - and prints successfully end to end.
- The decisions in "Task" are recorded here, the wiring is documented
  in `docs/`, and the emulator rig plus its assertion is reachable in
  one command (work item 7) so CI can keep printing working.
- Anything not run (legacy PPD/driverless-less printers, hardware
  faults, USB if no device was available) is marked explicitly as
  untested rather than assumed to work.

## References

- `20260915-app-center-installed-snaps-need-desktop-interface-connections.md`
  - runtime-installed apps get no gadget connections; same problem class
  as a Store app that needs `cups`.
- `20261029-polkit-client-interface-for-kcm-prompts.md` - confined
  clients prompting through polkit, which is also the Add Printer path.
- `20260927-gnome-keyring-secret-service-activation.md` - same pattern
  of "system service exists but nothing in the session can activate or
  reach it".
- `docs/core-base-desktop.md` (base build, `/var/cups` workaround) and
  `docs/gdm-graphical-session.md` (session snap architecture).

## Update (2026-12-06): the cups snap alone is not enough

Tested on a GNOME image with the `gnome-control-center` plugs added
(`20261206-settings-network-panel-cannot-reach-networkmanager.md`):

- `snap install cups` works (OpenPrinting, 2.4.20-1, core26) and
  `cups.cupsd` listens on port 631. The GNOME model does not include the
  snap, and the GNOME gadget has no `cups-control` connection (only the
  KDE gadget does), so a manual
  `snap connect ubuntu-desktop-session:cups-control cups:cups-control`
  is needed.
- With that, the Printers panel appears and shows "No Printers" with an
  "Add Printer..." button, and cupsd is reachable (cups-client rules are
  in the app's profile).
- The panel is locked: it shows "Error - some settings cannot be
  unlocked", and pressing "Add Printer..." does nothing.
- The runtime has no `cups-pk-helper` (`usr/libexec` has only
  `gnome-control-center-print-renderer`, `gsd-print-notifications`,
  `gsd-printer`) and no cups polkit action file, which is the cause
  predicted above.

So the snap is necessary but not sufficient: it still needs (a) to be in
the model with a `cups-control` gadget connection, and (b) the
cups-pk-helper + polkit policy half of this issue.

## Update (2026-12-21): implementation started

Survey of the current tree before changing anything:

- `gnome-control-center` in the session snap already has `cups-control`
  and `polkit-agent` plugs (commit `7167a39` in
  `ubuntu-desktop-session-snap`, present in `snaps/ubuntu-desktop-session.snap`).
  The remaining session-side work is `gsd-print-notifications`
  (no `cups-control` plug yet), a `gsd-printer` wrapper, and the
  apps whose print dialogs must reach cupsd.
- The `cups` snap is in neither the GNOME nor the KDE model. The GNOME
  gadget function has no cups or avahi-control connections; the KDE
  gadget has `plasma-desktop-session:cups-control` and
  `plasma-desktop-session:avahi-control`, but lacks
  `cups:avahi-control -> avahi:avahi-control`.
- `cups-pk-helper` is not in `gnome-desktop-runtime`. Staging the deb
  in the runtime content snap alone is not enough: the host system bus
  and polkitd cannot see activation or policy files below
  `/snap/gnome-desktop-runtime`. Plan: run
  `cups-pk-helper-mechanism` as a system-bus daemon app in
  `gnome-desktop-runtime` (system dbus slot, `polkit` plug with the
  policy under `meta/polkit/`, `cups-control` plug), connect it through
  the gadget, and extend snapd's `cups-control` connected-plug AppArmor
  so the confined panel may send D-Bus calls to
  `org.opensuse.CupsPkHelper.Mechanism`. The stock policy's
  `unix-user:cups-pk-helper` owner annotation and snapd's root daemon
  activation need a live check.

Decisions (first pass; Stage 1 confirms each):

1. Provider: use the OpenPrinting `cups` snap, `latest/stable`
   (store id `m1eQacDdXCthEwWQrESei3Zao3d5gfJF`).
2. Transport: use the `cups-control` interface for session clients
   (`/run/cups/cups.sock`), no TCP client path. Non-session store apps
   need a manual connection; the exact incantation is verified and
   documented in work item 5.
3. Admin path: `cups-pk-helper` system daemon in
   `gnome-desktop-runtime`, policy delivered through its `polkit` plug,
   plus the snapd `cups-control` interface D-Bus rule.
4. Discovery: keep the `avahi` snap and connect
   `cups:avahi-control -> avahi:avahi-control`; whether `cups-browsed`
   is required is checked in Stage 1.

Source changes (uncommitted, pending build and Stage 1):

- Models: added `cups` (`latest/stable`, id
  `m1eQacDdXCthEwWQrESei3Zao3d5gfJF`) to all four JSON models and
  re-signed the matching `ci/*.model` files. The GNOME dangerous CI
  model also picks up the already-present JSON drift (`gnome-core26`,
  `mesa-2604`, `upower` 26/stable).
- `build.sh`: GNOME gadget gains session/runtime `cups-control`,
  runtime `polkit`, `cups:avahi-control -> avahi:avahi-control`,
  `cups:raw-usb`/`network`/`network-bind`, and the same-snap
  `cups:cups-host -> cups:cups-control` edge for the snap's CLI tools.
  KDE gains `cups:avahi-control` and the same cups edges (its session
  cups-control/avahi-control entries already existed).
- snapd fork: `cups-control` connected-plug AppArmor now includes
  `abstractions/dbus-strict` and allows sending to
  `org.opensuse.CupsPkHelper.Mechanism` on path `/` (upstream
  cups-pk-helper exports its interface on the root object path, not
  `/org/opensuse/CupsPkHelper/Mechanism`). A new built-in
  `cups-pk-helper` interface supplies the daemon-side peer-less
  receive/send rules on path `/`.
- `gnome-desktop-runtime`: stages `cups-pk-helper`; adds system-bus
  daemon app `cups-pk-helper` (dbus slot `cups-pk-helper-dbus`,
  interface slot `cups-pk-helper`, plugs `polkit` with policy at
  `meta/polkit/polkit.org.opensuse.cupspkhelper.mechanism.policy` and
  `cups-control`); removes the deb's inert activation/system-policy
  and staged action XML copies.
- `ubuntu-desktop-session-snap`: `gsd-print-notifications` gains
  `cups-control`; adds the missing layout bind for
  `/usr/libexec/gnome-control-center-print-renderer` (the Printers
  panel spawns its test-page helper from that compiled-in path; without
  the bind Print Test Page fails with ENOENT). New test
  `tests/snapcraft-printing.sh` added to the snap's CI workflow.
- `gsd-printer` decision: not wrapped as a session app. The runtime has
  no unit or activation entry for it; `gsd-print-notifications` spawns
  `/usr/libexec/gsd-printer` at startup, and gsd-printer owns the
  system-bus names `com.redhat.NewPrinterNotification` and
  `com.redhat.PrinterDriversInstaller` (Fedora new-printer auto-config,
  not the CUPS queue notification source). A confined user process
  cannot own those system-bus names; CUPS queue notifications work
  through gsd-print-notifications' own libcups/cups-control path.
- Image inventory: there are no preinstalled GUI printing apps beyond
  Settings (no gnome-text-editor, evince or LibreOffice); nautilus and
  gnome-terminal have no print UI. Stage 1 section D will need a
  Store-installed app or another test app for the GTK/Qt print-dialog
  checks.
- Emulator rig: `tools/print-test.sh` written (in-guest and `--ssh`
  modes, known 2-page PDF, spool/page/text assertions, AppArmor denial
  check, raw `file:` sanity step, teardown). Untested on the image yet.

Build finding: the first image build failed in preseed on the proposed
`cups:cups-host -> cups:cups-control` same-snap connection ("connection
not allowed by plug rule of interface cups-control for cups snap").
The cups snap-declaration allows its `cups-host` plug only on a core
slot (`slot-snap-type: core`), so that edge was removed; the snap's own
CLI apps have the `network` plug and their actual path to cupsd (TCP
631 vs `/run/cups/cups.sock`) is checked in Stage 1.

## Stage 1 run 1 (2026-12-21) [emulated]

Fresh GNOME image built with the changes above (cups 2.4.21-2 rev
1321, avahi 0.8 rev 918), booted on a bridged VM. Results:

Passing:

- A.1-A.3: cups and avahi installed; all intended connections present
  (session/runtime `cups-control`, runtime `polkit`, cups
  `avahi-control`/`raw-usb`/`network`/`network-bind`); `cups.cupsd` and
  `cups.cups-browsed` enabled and active; no bind/permission errors;
  `snap run cups.lpstat -t`, `-h /run/cups/cups.sock -t` and
  `-h localhost:631 -t` all reach the scheduler.
- A.4-A.5: Printers panel opens empty with no connection error; admin
  helper D-Bus-activates on Add Printer, the snapd-delivered policy
  contains `org.opensuse.cupspkhelper.mechanism.all-edit`, polkit
  prompts and accepts the user password, and the "cups-pk-helper's
  policy ... installed" message is gone. The policy is installed under
  a snap-prefixed filename
  (`snap.gnome-desktop-runtime.interface.polkit.org.opensuse.cupspkhelper.mechanism.policy`),
  not the stock path.
- B.2 (discovery): `cups.ippfind` and the panel Add Printer device list
  show the emulated printer over Avahi.
- B.4/B.6: CLI `cups.lpadmin -m everywhere` creates a driverless queue
  with Duplex options; two emulated printers (duplex and single-sided)
  appear as separate queues with Duplex only on the first.
- CLI print: `cups.lp` creates a job, the emulator spools a valid
  2-page PDF, and the job completes.

Failures found (fixes in progress):

- B.1 documented emulator command: the cups snap's
  `scripts/run-util` ends in `exec $SNAP/$*` (unquoted), so arguments
  containing spaces are split: `-m "UCD Test Duplex"` becomes
  `Unknown option "Duplex"`. Use single-word values
  (`-m UCD-Test-Duplex ... UCD-Test-Duplex`) in the rig and docs.
- B.3 panel add printer: both URI and discovered-device adds end in
  "Failed to add new printer." Two causes:
  * GNOME Control Center's printers panel requires the session D-Bus
    service `org.fedoraproject.Config.Printing` (system-config-printer
    `GetBestDrivers`/`GroupPhysicalDevices`); without it it logs
    `ServiceUnknown` and "Installation of the new printer failed."
    Fix: stage `system-config-printer-common` in
    `gnome-desktop-runtime`, add a session snap app for
    `scp-dbus-service` with a session dbus slot for
    `org.fedoraproject.Config.Printing`, and vendor its activation file
    in core-base-desktop's static `/usr/share/dbus-1/services`.
  * The panel also calls
    `org.freedesktop.PackageKit.Modify.InstallPrinterDrivers` on the
    session bus (provided by snap-store's packagekit-session-installer)
    and AppArmor denies it. Fix: add that send rule to snapd's
    `cups-control` connected-plug policy.
- B.5 panel Test Page: the button was inert. GNOME Control Center
  looks for `data/testprint` under `CUPS_DATADIR` (or
  `/usr/share/cups`); when absent it falls back to the
  `PrintSelfTestPage` maintenance command, which an IPP Everywhere
  emulator does not advertise, so it does nothing. Fix: stage
  `libcupsfilters2-common` (provides `/usr/share/cups/data/testprint`)
  in the runtime and set `CUPS_DATADIR=$SNAP/gnome/usr/share/cups` on
  the session's gnome-control-center app.
- G rig:
  * `pdftotext`/`pdfinfo` are not on the image PATH; they exist inside
    the cups snap (`/snap/cups/current/usr/bin/`). Fix the rig to fall
    back to the cups snap's binaries.
  * Raw `file:` queue (G.3) is blocked by CUPS's default
    `#FileDevice No` in cups-files.conf; the rig now enables
    `FileDevice Yes` temporarily (restoring afterwards) for this
    sanity check.
  * The AppArmor denial gate matched 116 boot/runtime denials unrelated
    to printing; scope it to the test window and printing profiles,
    excluding the known benign Avahi Ping, NetworkManager Properties
    and cupsd usb `net_admin` probes.
- Extra AppArmor denials to clean up:
  * gcc and gsd-print-notifications probe `org.freedesktop.Avahi`
    (Peer.Ping) through libcups; add the `avahi-observe` plug to both
    apps and a session `avahi-observe -> avahi:avahi-observe` gadget
    connection.
  * cups-pk-helper receives the polkit `Authority.Changed` signal and
    is denied; add the receive rule to the `cups-pk-helper` interface
    slot policy.
- cups-browsed discovers the local emulator on `localhost` and fails
  to create a queue (`Bad Host: header 'localhost'`); panel discovery
  via cupsd/Avahi still works. This is an emulator-on-localhost
  artifact; cups-browsed is not required for the panel device list.

## Stage 1 run 2 (2026-12-21) [emulated]

Fresh image rebuilt with the fixes above (plus `avahi-observe` session
plug, runtime `system-config-printer-common` and `libcupsfilters2-common`,
session `system-config-printer` app, base activation file, snapd
PackageKit and helper Changed rules). Results:

Now passing:

- A: all connections/services; helper Changed and gcc/gsd Avahi Ping
  denials are gone.
- B.1-B.2: single-word emulator args work; `ippfind` and panel
  discovery show `UCD-Test-Duplex`.
- B.5 panel Test Page: works; creates a job as `chrb`, spool
  `1-test_page.pdf` (28890 bytes, 1 page, "Printer Test Page"), completes.
  `CUPS_DATADIR` and `$CUPS_DATADIR/data/testprint` exist in the snap
  namespace.
- B.6: two emulated printers, separate queues, Duplex only on the first.
- G: `tools/print-test.sh` passes both direct piped and `--ssh` modes up
  to the raw check: pdftotext/pdfinfo fallback, IPP spool/page/text
  assertions, scoped denial gate, cleanup.

Still failing:

- B.3 panel add printer: `org.fedoraproject.Config.Printing` now
  activates, but `scp-dbus-service.py:172` raises
  `TypeError: 'dict_keys' object is not subscriptable` because
  `cupshelpers` looks for `/etc/cupshelpers/preferreddrivers.xml` while
  the file is at `$SNAP/gnome/etc/cupshelpers/preferreddrivers.xml`
  (cupshelpers only checks `CUPSHELPERS_XMLDIR`). Fix: set
  `CUPSHELPERS_XMLDIR` in the session wrapper and add a defensive
  `list(...)` patch in the runtime.
  The PackageKit call is now allowed client-side but denied on the
  snap-store side; snap-store's snap-declaration allows a dbus plug for
  `org.freedesktop.PackageKit`, so add a session dbus plug
  `packagekit-session` on gnome-control-center connected to
  snap-store's `packagekit-session` slot, and drop the temporary
  cups-control PackageKit rule.
  system-config-printer's Introspect of cups-pk-helper on path `/` is
  denied; add the client Introspect rule to cups-control.
- G.3 raw sanity: the cups snap ships no `file` backend
  (`/snap/cups/current/lib/cups/backend/` has no `file`), so a
  `file:` queue completes immediately without output. The rig is
  changed to a raw `socket://` queue to a local `nc` listener, which
  still exercises the raw chain without IPP or driverless.
- Additional non-printing denials still logged: avahi-daemon
  `EntryGroup.StateChanged` to cupsd/ippeveprinter (fix the
  avahi-control connected-slot send rule: AppArmor 5 does not match
  `name=` on send/receive rules), cupsd -> colord AddProfile, cupsd usb
  `net_admin`, cups CLI Avahi Ping (store snap apps without avahi
  plug), and `gsd-print-notifications` spawning the missing
  `/usr/libexec/gsd-printer` (not needed for queue notifications).

## Stage 1 run 3 (2026-12-21) [emulated]

Fresh image with the v2 follow-up fixes (CUPSHELPERS_XMLDIR,
`list(ppdnamelist)` patch, PackageKit dbus plug connection, snapd
Introspect and avahi signal rules, raw socket rig). Results:

Passing/fixed:

- The `org.fedoraproject.Config.Printing` TypeError is gone,
  `preferreddrivers.xml` loads, and no PackageKit call or denial occurs.
- Helper Changed, gcc/gsd Avahi Ping and avahi EntryGroup StateChanged
  denials are gone.
- Raw socket sanity check passes: `socket://127.0.0.1:8633 -m raw`
  captured `hello\n` via an nc listener and matched.
- Panel Test Page still passes with a CLI-created queue.

Still failing:

- Panel add by URI: GNOME Control Center 50's Add Printer dialog has
  no arbitrary URI entry. Its search field only matches discovered
  devices or triggers remote host discovery (remote CUPS, SNMP,
  JetDirect, LPD, Samba); typing `ipp://127.0.0.1:8631/ipp/print`
  correctly produces no device row. The manual-URI path is
  `lpadmin -v ipp://... -m everywhere` (works); the panel path is the
  discovered device. Record this deviation from B.3's wording.
- Panel add discovered device fails in-guest: system-config-printer
  asks cups-pk-helper to add `ipps://UCD-Test-Duplex._ipps._tcp.local/`;
  cupsd's driverless PPD generator resolves the local service and polls
  `ipps://localhost:8631/ipp/print`; ippeveprinter 2.4.21 rejects
  `Host: localhost` because its Host check requires the configured
  hostname or a `.local` suffix when the client is local (the
  cups-filters driverless program deliberately rewrites local service
  URIs to `localhost`). This is a local-emulator artifact: the issue's
  host-side emulator over a bridge advertises a remote service, so
  driverless uses its network hostname and the add should proceed.
  Verify B.3 with the emulator running on the host/bridge.
- Ghost printer cards: the cups snap's `run-cups-browsed` sets
  `BrowseRemoteProtocols dnssd cups` and `CreateIPPPrinterQueues All`,
  so cups-browsed mirrors local CUPS queues into
  `implicitclass://<queue>_core_desktop/` queues and shows ghost cards
  in Settings; cupsd also logs a colord AddProfile denial for the
  mirrored queue. Decision: cups-browsed is not the discovery path; the
  device list comes from CUPS DNS-SD/Avahi (`lpinfo -v` shows the
  `dnssd` devices). Disable cups-browsed in the image via a systemd
  drop-in condition (`ConditionPathExists=/etc/ucd-cups-browsed-enabled`),
  opt-in marker only.
- system-config-printer still triggers a cups-pk-helper Introspect
  denial: dbus-python resolves the destination to a unique name, which
  the cups-control `peer=(name=...)` rule does not match. Patch
  system-config-printer's `cupspk.py` `_get_cups_pk()` to use
  `get_object(..., introspect=False)` in the runtime.
- `tools/print-test.sh` direct run passed all checks but its final
  teardown check failed because `cups.lpstat -t` exits 1 when no
  destinations exist; treat "No destinations added" with no test queues
  as success.
- Known non-printing/noise items left as-is: cupsd usb backend
  `net_admin` (USB hardware untested), cups CLI Avahi Ping (store snap
  apps without avahi plug), gsd-print-notifications spawning missing
  `/usr/libexec/gsd-printer` (new-printer auto-config helper not needed
  for queue notifications), gcc `/run/samba` mkdir and
  system-config-printer AT-SPI/fontconfig denials.

## Stage 1 run 4 (2026-12-21) [emulated]

Fresh image with cups-browsed disabled (systemd drop-in condition) and
the runtime `cupspk.py` introspection patch. Results:

Passing/fixed:

- cups.cupsd active; cups.cups-browsed inactive/skipped; no
  implicitclass queues or cups-browsed ghost queues.
- Discovery works without cups-browsed: with the emulator on the host
  over the bridged network, guest `ippfind` lists
  `ipp://px13-2.local:8631/ipp/print` and Settings > Printers shows
  `UCD-Test-Duplex`.
- Panel add discovered device works end to end: driverless model
  selected with no PPD prompt, queue appears in `lpstat -t` and the
  panel, host emulator accepts requests from the guest address.
- Panel Test Page works on the panel-added queue: host spool gets
  `1-test_page.pdf` (1 page, "Printer Test Page"), job completes.
- Second host emulator (single-sided) adds via panel; two queues
  separate, Duplex only on the first.
- `tools/print-test.sh` passes in both direct piped and `--ssh` modes,
  including raw socket capture/compare, denial gate, teardown and
  cleanup.
- CLI `lpadmin -v ipp://<host>:8631/ipp/print -m everywhere` works as
  the manual-URI path (the panel itself has no manual URI entry).

Remaining findings/fixes:

- system-config-printer still introspected cups-pk-helper from
  `asyncpk1.py` (two more get_object calls and an explicit Introspect
  for DevicesGet API detection); patch asyncpk1.py too (introspect=False
  and take the 4-arg DevicesGet path directly).
- cupsd -> colord `ColorManager.Device.AddProfile` denial still occurs
  when a printer is added even without cups-browsed; widen the
  cups-control permanent-slot rule to
  `/org/freedesktop/ColorManager{,/**}` interface
  `org.freedesktop.ColorManager*`.
- cups-pk-helper gets nameservice/inet denials during add (libcups
  resolves the IPP service hostname); give the helper app the `network`
  plug and connect `gnome-desktop-runtime:network -> system:network`.
- Panel also lists libcups DNS-SD temporary destinations
  (`UCD_Test_Duplex`, `OpenPrinting_UCD_Test_Duplex_driverless_core_desktop`)
  in the printer list in addition to real CUPS queues; these are normal
  client-side temporary destinations from `cupsGetDests`, not CUPS
  queues. Record as a panel discovery caveat.

## Stage 1 run 5 (2026-12-21) [emulated]: cleanup and sections D/E/F

Image with asyncpk1 patch, helper network plug and widened colord rule:

- v5 A/B/G: all pass. The helper Introspect, cupsd->colord
  AddProfile, and helper nameservice/inet denials are gone; panel add
  of the host emulator and Test Page work; `tools/print-test.sh` passes
  direct and `--ssh`.
- D (applications):
  * GTK3 evince: with `GTK_USE_PORTAL=0`, print dialog lists the
    driverless queue with Duplex and prints a 2-page PDF. Default
    Store launch (`GTK_USE_PORTAL=1`) initially failed because
    `xdg-desktop-portal-gnome` lacks `cups-control` and cannot open
    `/run/cups/cups.sock`; only Print to File appeared. Fix: add
    `cups-control` and `avahi-observe` to xdg-desktop-portal-gnome and
    xdg-desktop-portal-gtk (both implement org.freedesktop.impl.portal.Print).
  * GTK4: tested via gjs Gtk 4.22 inside the session snap; default
    portal path has the same portal-backend gap; with portals disabled
    the GTK4 print dialog lists the queue with Duplex and prints a
    2-page PDF.
  * Non-GTK LibreOffice Store snap: print dialog lists the queue with
    Duplex and prints a 2-page PDF.
  * D.4 negative control: with cupsd stopped, Print to File works from
    evince and the GTK4 export backend.
  * D.5 Store apps: evince uses the `cups` content plug and LibreOffice
    `cups-control`; both were auto-connected at install (contrary to
    the deny-auto-connection premise), and disconnect/reconnect toggles
    the printer's visibility in LibreOffice. The issue's incantation
    `<app>:cups cups:cups-host` is invalid; correct manual forms are
    `snap connect <app>:cups cups:cups` and
    `snap connect <app>:cups-control cups:cups-control`. Store apps
    also needed manual wayland/x11/desktop connects to open a window
    (existing app-center connection issue, not printing-specific).
- E (queue/job management):
  * E.2 cancel from panel job list, E.3 queue disable via
    `cups.cupsdisable` then panel Restart, E.4 set default, E.5 remove
    from panel, and remove-then-re-add all pass.
  * E.1 partial: status, model/driver and Active Jobs show, but the
    added queue's Location is empty (the Add flow does not copy the
    discovered device's TXT location; setting location on the queue
    shows it). GNOME 50.3 has no single detail page (card + Printer
    Details + Active Jobs dialogs).
  * E.6 literal re-add while the queue exists creates a suffixed
    duplicate (`UCD-Test-EF-2`) with the same device URI; this is
    upstream GNOME Control Center add behavior. Remove-then-re-add
    yields one queue.
- F (persistence/multi-user):
  * F.1 reboot: queue and default survive, still prints.
  * F.2 second local user (`useradd --extrausers`): queue visible and
    prints without re-adding.
  * F.3 second user SSH login/logout with a queued job: job unaffected
    (graphical login/logout not exercised).
  * F.4 `snap refresh cups`: stable and edge are both revision 1321, so
    no refresh is available; queue state lives in
    `/var/snap/cups/common/etc/cups` and survived `snap restart cups`
    and reboot. Actual refresh marked untested.
- Rig note: ippeveprinter without `-f application/pdf` spools URF, not
  PDF; `tools/print-test.sh` passes `-f application/pdf`.

## Stage 1 final status (2026-12-21) [emulated]

Fresh image with the portal backend plugs (cups-control +
avahi-observe on xdg-desktop-portal-gnome and -gtk):

- Default portal print path now works: evince launched with
  `GTK_USE_PORTAL=1` and the GTK4 portal test both show the print
  dialog with `UCD-Test-Duplex` and Duplex options and spool 2-page
  PDFs; no `/run/cups/cups.sock` or Avahi denials for the portal
  backends. Remaining portal noise: portal-gnome -> colord
  `FindDeviceById`/`Properties.GetAll` (non-blocking).
- `tools/print-test.sh` passes on the same image (direct and `--ssh`,
  `ALL PRINT CHECKS PASSED`).

Stage 1 A-G is green on the emulator with these recorded
deviations/limitations:

- B.3: GNOME Control Center 50 has no manual URI field; the panel path
  is discovered-device add (verified with the emulator on the host over
  the bridge). Manual URI fallback is
  `snap run cups.lpadmin -p NAME -E -v ipp://HOST:PORT/ipp/print -m everywhere`.
  An in-guest emulator cannot be used for panel discovered-add because
  cups-filters' driverless generator rewrites local service URIs to
  `localhost` and ippeveprinter 2.4.21 rejects that Host header.
- E.1: status/model/driver/job list work; the Add flow does not copy
  the discovered device's TXT location into the queue (Location is
  empty until set on the queue). GNOME 50.3 uses a card + Printer
  Details + Active Jobs dialogs rather than one detail page.
- E.3: the panel has no disable control; queue disable was done with
  `cups.cupsdisable`, and the panel reflected Stopped/Restart and the
  held job.
- E.6: re-adding the same device while its queue exists creates a
  suffixed duplicate (`<name>-2`) with the same device URI (upstream
  GNOME Control Center add behavior); remove-then-re-add leaves one
  queue.
- F.3: second-user login/logout was exercised over SSH, not a
  graphical session; the queued job was unaffected.
- F.4: stable and edge are both cups revision 1321, so `snap refresh`
  could not be exercised; queue state lives in
  `/var/snap/cups/common/etc/cups` and survived `snap restart cups`
  and reboot.
- Panel also lists libcups temporary DNS-SD destinations alongside
  real queues (normal `cupsGetDests` behavior).
- Known benign denials/noise: cupsd usb `net_admin`, cups CLI Avahi
  Ping, gcc `/run/samba` mkdir, system-config-printer AT-SPI/fontconfig,
  portal-gnome colord FindDeviceById/GetAll, and
  `gsd-print-notifications` spawning missing `/usr/libexec/gsd-printer`.

Final decisions:

1. Provider: OpenPrinting `cups` snap `latest/stable` (id
   `m1eQacDdXCthEwWQrESei3Zao3d5gfJF`) in GNOME and KDE models.
2. Transport: `cups-control` interface/socket for all session clients;
   no TCP client path. The cups snap's own CLI apps use its `network`
   plug because the store declaration only allows `cups-host` on a
   core slot.
3. Admin path: `cups-pk-helper` system-bus daemon app in
   `gnome-desktop-runtime` with a snapd `cups-pk-helper` interface slot
   and `polkit` plug; snapd `cups-control` client rules for the helper
   and colord; plus system-config-printer's session service for the
   panel's driver matching and packagekit-session dbus plug for driver
   installation.
4. Discovery: Avahi snap + `cups:avahi-control`; session
   `avahi-observe` for libcups probes; `cups-browsed` disabled via
   systemd drop-in (opt-in marker `/etc/ucd-cups-browsed-enabled`)
   because it mirrors local queues into implicitclass ghost printers.
5. Non-session apps: Store apps that declare `cups` or `cups-control`
   auto-connected in testing (evince `cups`, LibreOffice
   `cups-control`); manual fallbacks are
   `snap connect <app>:cups cups:cups` and
   `snap connect <app>:cups-control cups:cups-control`. No session
   socket exposure added.
6. Docs: `docs/printing.md` (indexed from `docs/README.md`).
7. Rig: `tools/print-test.sh`; CI runs it in the GNOME and KDE boot
   gates.

Unverified / remaining:

- Stage 2 `[hardware]` section C has not been run: no physical USB or
  network printer was available. USB enumeration/hotplug, legacy
  PPD-only drivers, and hardware faults remain untested.
- Graphical logout/login with a queued job (F.3) and an actual
  `snap refresh cups` (F.4) were not exercised as noted above.
- USB path additionally has a pre-existing `snap.cups.cupsd` usb
  backend `net_admin` denial in the journal; real hardware may or may
  not be affected.
