# Fix KDE Plasma session AppArmor denials (polkit-agent, powerdevil)

Date: 2026-09-18

## Impact / Priority

Medium. The desktop renders and is usable, but two session services fail
to start, so some desktop features are silently missing.

What a real user would observe (grounded in a real boot, not just
logs):

- plasma-polkit-agent fails to start, so there is no authentication
  agent: any action that needs a polkit prompt (e.g. mounting a disk,
  changing system settings that require elevation) will not show a
  password prompt and will silently fail or hang. A user would see
  "nothing happens" when trying an admin action.
- plasma-powerdevil fails in a restart loop, so power management is
  broken: no automatic suspend/blanking, no battery/AC handling, no
  brightness keys. A user on a laptop would see the screen never dim or
  sleep, and brightness controls not working.

These were observed on the live core24 KDE test VM via journalctl; the
exact end-user impact of each has NOT been reproduced by actually
exercising the feature (e.g. triggering a polkit prompt or changing
brightness), so the "what a user sees" above is inferred from the
service failures, not a real end-to-end test. Investigation to pin down
the real impact: trigger a polkit-gated action and a brightness change
on the live VM and confirm they fail.

## Context / root cause

Two distinct AppArmor confinement gaps (same class as the GNOME
confined-session gaps already being worked):

1. plasma-polkit-agent:
   - AppArmor denies reading /proc/<pid>/cgroup
     (apparmor="DENIED" operation="open" name="/proc/45072/cgroup"),
     which makes polkit fail with "Cannot create unix session: No
     session for pid" -> "Cannot register authentication agent".
   - Separately, a missing Qt xcb platform plugin dependency:
     "Could not load the Qt platform plugin \"xcb\"" / "From 6.5.0,
     xcb-cursor0 or libxcb-cursor0 is needed to load the Qt xcb
     platform plugin". The content snap is missing libxcb-cursor0.

2. plasma-powerdevil:
   - AppArmor denies dbus_bind on the session bus for name
     org.kde.org_kde_powerdevil
     (apparmor="DENIED" operation="dbus_bind" bus="session"
     name="org.kde.org_kde_powerdevil"), so it can't register its D-Bus
     name and exits, restarting in a loop.

These are KDE-specific instances of the AppArmor D-Bus mediation gaps
documented in the project's diagnostics documentation ("Two independent
D-Bus denial mechanisms") and in the confined-session AppArmor work
already done. The fix likely lives in the plasma-desktop-session snap's
AppArmor policy (or the snapd interface templates), analogous to the
GNOME confined-session AppArmor fixes.

Note: this is KDE-specific and NOT a duplicate of the existing GNOME
AppArmor items (nautilus/gvfs, bwrap, app-center) — those are different
snaps/interfaces. But the fix approach (complain-mode gap collection,
then add rules) is the same methodology.

## Resolution (partially; established in later work, note appended on
## import)

The polkit-agent and powerdevil failures here are the same ones
recorded as remaining known issues in kde-internals.md (powerdevil
restart-loop on an AppArmor dbus_bind denial; polkit-agent failing on
the unrelated /proc/<pid>/cgroup read denial) — they are NOT yet
fixed on the current line. Follow-ups:
`20261029-polkit-client-interface-for-kcm-prompts.md` (the polkit
prompt gap) and `20261015-fix-kde-boot-errors.md` (the boot-time
AppArmor/activation errors). The confinement-model section in
kde-internals.md describes the per-app-profile design these fixes
follow. Treat this file's fix-approach analysis (complain-mode gap
collection, then add rules) as the reusable methodology; do not treat
these two services as working.

## 2026-12-09 observation (preseeded KDE image)

A locally built preseeded KDE image starts a working Plasma session
(`plasmashell` on `seat0`), but two more D-Bus denials show up:

- `snap.plasma-desktop-session.plasma-plasmashell` is denied
  `org.freedesktop.DBus.ObjectManager.GetManagedObjects` on
  `org.freedesktop.UDisks2` (system bus), so plasmashell logs "Failed to
  fetch all devices"; the session continues.
- `snap.plasma-desktop-session.plasma-powerdevil` is denied the
  receive side of the `org.freedesktop.PolicyKit1.Authority` `Changed`
  signal (system bus) — the same powerdevil confinement area as above.

Both are pre-existing per-app profile/interface gaps, not caused by
preseeding: the preseeded session profile has the same per-app policy
as a first-boot-compiled one. They are not gated on by the KDE image
gate; the gate only requires `plasmashell` and `seat0`.
