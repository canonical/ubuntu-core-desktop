# a11y handover live read is skipped after a GDM restart

## Impact / Priority

Priority: Medium. The trigger is narrow (a GDM restart or any second
initial-setup session before provisioning finishes), but for a blind
user it can lose the screen-reader choice made during the wizard.

What a real user would observe: the wizard's screen-reader chord writes
the live session dconf key, and provd never re-reads that key. On a
normal single-boot first run the handover live read captures the live
value and overrides provd's recorded ini. After a GDM restart the wizard
runs as `gnome-initial-setup-2` instead of `gnome-initial-setup`; the
live read looks up only the unsuffixed account, finds no home, logs
"wizard home is gone (a stale ini from a previous boot)" and exits. The
handover still applies provd's ini value, so if the reader was toggled
on by the chord the created user's session (and the greeter that renders
immediately after provisioning) can come up without the reader enabled,
with no speech for that user. If the ini and live value agree, nothing
visible is lost.

Observed live on a freshly built preseeded GNOME image: the first
initial-setup session ran as uid 60578 with home
`/run/gdm3/home/gnome-initial-setup`; after `systemctl restart gdm` the
next session ran as uid 60579 with home
`/run/gdm3/home/gnome-initial-setup-2`. At CreateUser the journal
logged:

    ucd-a11y-greeter-mirror: handover: the wizard home is gone (a stale ini from a previous boot); nothing to capture

The screen reader was off in that run, so the lost chord-enabled reader
case has not been reproduced end-to-end; the missing live read itself is
confirmed from the journal.

## Context

core-base-desktop's `ucd-a11y-greeter-mirror` (in
`variants/desktop/static/usr/lib/ucd/`) has a `handover` mode run by
`ucd-a11y-handover-live.path` + `.service` when provd writes
`/etc/dconf/channel/handover/ucd-handover.ini` at CreateUser. It is
supposed to read the wizard session's live dconf key as the wizard user
and record `ucd-handover-live-reader` (the decision) and
`ucd-handover-greeter-state` (for the greeter), so a live `true`
overrides provd's cached ini value.

The mode hardcodes the first session's account name:

    wh=$(getent passwd gnome-initial-setup 2>/dev/null | cut -d: -f6)
    if [ -z "$wh" ] || [ ! -d "$wh" ]; then
        log "handover: the wizard home is gone (a stale ini from a previous boot); nothing to capture"
        exit 0
    fi
    v=$(read_as gnome-initial-setup)

GDM allocates a fresh dynamic user and home for every initial-setup
session (`gnome-initial-setup`, then `gnome-initial-setup-2`, ...; see
also `20260916-provd-stale-desktop-provision-dir-blocks-gdm-restart.md`
and the `70-wizard-only.conf` drop-in). After a GDM restart the
unsuffixed account and home are gone, so the lookup fails and the live
read is skipped. The `greeter` mode in the same script already avoids
this by identifying the session dynamically through `loginctl` instead
of assuming an account name.

The normal stale-ini case (the path unit firing again after the wizard
home is removed at teardown) is expected and harmless; the bug is that
a live restarted wizard session with a suffixed account is mistaken for
that stale case.

## Fix direction

Resolve the live wizard account dynamically in `handover` mode instead
of hardcoding `gnome-initial-setup`: find the live initial-setup session
through `loginctl` (for example a session whose user is in the
`gnome-initial-setup` group or whose name matches
`gnome-initial-setup*`) and use its home and username for the existence
check and `read_as`. Keep the existing stale-ini guard when no live
wizard session exists.

## Verification

1. Fresh image, restart GDM before completing the wizard, then toggle
   the screen reader on by chord and finish account creation.
2. Journal shows a live read as the suffixed wizard account (e.g.
   `gnome-initial-setup-2`) with `screen-reader-enabled=true`, the
   channel's `ucd-handover-live-reader` is `true`, and the created
   user's dconf has the reader enabled.
3. The greeter that renders after provisioning carries the same state.
4. A normal single-boot first run and later boots still log the
   stale-ini guard after teardown and leave the recorded decision
   untouched.

## References

- `20261120-first-boot-session-startup-errors.md` (handover path storm)
- `20261123-accountsservice-snap-gdm3-apparmor-grants.md` (handover
  delivery from provd)
- `20260916-provd-stale-desktop-provision-dir-blocks-gdm-restart.md`
- `20261110-thin-line-a11y-snapped-provider-spike.md` (T59 handover
  design and live-read verification)

## Resolution (2026-12-19)

Fixed in core-base-desktop commit 2499c4e (desktop/26): handover mode
now resolves the live wizard account from loginctl (a session whose
user matches gnome-initial-setup* or whose primary group is
gnome-initial-setup, with an existing home) instead of hardcoding
gnome-initial-setup, and keeps the stale-ini guard when no live wizard
session exists.

Verified live on a freshly built preseeded GNOME image with the
rebuilt base snap, wizard completed via VNC:

- GDM-restart case: after `systemctl restart gdm` the wizard ran as
  gnome-initial-setup-2 (uid 60579); toggling the screen reader on by
  the Super+Alt+S chord set the live key true and started orca; at
  CreateUser the journal logged "handover: live read (as
  gnome-initial-setup-2) screen-reader-enabled=true", the channel's
  ucd-handover-live-reader and ucd-handover-greeter-state were true
  (while provd's ini recorded false), and the created user's dconf had
  screen-reader-enabled=true with orca and speech-dispatcher running.
- Normal single-boot first run: the wizard ran as gnome-initial-setup;
  the chord set the live key true and the handover logged "live read
  (as gnome-initial-setup) screen-reader-enabled=true", with the
  channel files and created user's dconf true.
- After wizard teardown in both runs, re-running the handover mode
  logged "the wizard home is gone (a stale ini from a previous boot);
  nothing to capture" and left the recorded decision and greeter state
  true. No units failed.
