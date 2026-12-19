# Check the GNOME keyring PAM handoff works on Ubuntu Core Desktop

## Impact / Priority

PRIORITY: Low — NOT a regression. Keyring behavior was never tested on
the fat base either, so there is no baseline this could have regressed
from. The structural half is already done: the thin core26-desktop
variant bakes a /usr/bin/gnome-keyring-daemon wrapper (commit 2907994)
at the exact path pam_gnome_keyring.so embeds, exec'ing the daemon
from gnome-desktop-runtime with the content snap's lib path; the
dependency closure is verified (ldd, 0 missing) and the wrapper runs
(--version via the content snap works). The UNTESTED half is the
functional PAM handoff: at password login, does the login keyring
actually unlock without a second prompt?

What a real user would observe if it's broken: any app that stores
secrets via the Secret Service API (org.freedesktop.secrets) pops an
extra "Unlock keyring" password dialog the first time it needs the
keyring after login. That is an annoyance and a small security-UX
regression vs classic Ubuntu (where PAM unlock is standard), but not a
functional break — secrets still work, just with an extra prompt.
Bounded, cosmetic-ish, and invisible to users who never use
keyring-backed apps.

## Background

The final independent review of the base-swap project (finding 6)
flagged that pam_gnome_keyring.so embeds /usr/bin/gnome-keyring-daemon,
which the fat base shipped on its rootfs but the thin variant initially
lacked — so the handoff could not work. The wrapper (2907994) restored
fat structural parity. The review's own instruction was "classify
against the fat baseline" — and the classification is: never tested on
fat either. Hence deferral rather than a gate.

## How to test when picked up (no seahorse needed — it isn't installed)

1. Password-login image (not autologin — the handoff runs in the PAM
   session phase of a password login): build or boot one (the
   build-gnome image at the time of writing used --user testuser
   --password testpass, no autologin).
2. `snap install chromium` — Chromium uses gnome-keyring via the
   Secret Service API for saved passwords (Firefox does NOT: its
   built-in store is its own encrypted file, it won't exercise the
   keyring).
3. Save a password in Chromium (any site form), then confirm the
   Secret Service has it: the keyring daemon should hold it.
4. Log out, log back in with the password, revisit the site:
   - PASS: autofill works, NO "Unlock keyring" dialog (PAM handoff
     unlocked it at login)
   - FAIL: an "Unlock keyring" prompt appears before autofill
5. If FAIL, diagnose: did pam_gnome_keyring exec the wrapper (journal
   around the login: the PAM module logs its daemon interaction)?
   Did the wrapper's daemon connect to the session's keyring socket?
   Note the wrapper runs the daemon UNCONFINED like the fat base did
   (the gdm profile's existing Ux rule mediates it).

## Also worth checking in the same pass (cheap once the setup exists)

- the login keyring is CREATED on first password login (classic GNOME
  does this; if no keyring exists there is nothing to unlock —
  arguably the handoff then trivially "works" but secrets apps would
  create it lazily later, without the login-password binding)
- screen lock/unlock does NOT re-trigger a keyring prompt (the
  reauthentication path keeps the keyring unlocked)

## Relationship to other work

- Not a base-swap gate item; tracked separately so the main base-swap
  work item's honest-scope statement stays accurate.
- If broken, the likely fix layers: the wrapper (variant) or the
  session snap's keyring startup interplay — check what actually
  happens before changing anything.

## Update (2026-12-19): live password-login test fails

Tested on a freshly built preseeded GNOME image with a pre-provisioned
password-login account (`--user` + `--password`, no `--autologin`),
logged in through GDM.

The PAM side starts correctly: gdm-session-worker logs

    gkr-pam: gnome-keyring-daemon started properly and unlocked keyring

and the unconfined daemon runs from the content snap wrapper with
`/run/user/1000/keyring/control`.

The D-Bus side does not connect to it. The D-Bus service and systemd
unit start the snap app
`/snap/bin/ubuntu-desktop-session.gnome-keyring-daemon --start
--foreground --components=secrets` through snap run, which gives it

    XDG_RUNTIME_DIR=/run/user/1000/snap.ubuntu-desktop-session
    XDG_DATA_HOME=/home/<user>/snap/ubuntu-desktop-session/common/.local/share

It looks for the control socket under the privatized runtime dir,
misses `/run/user/1000/keyring/control`, logs
`discover_other_daemon: 0` and starts a second daemon with a separate
empty keyring store. The PAM daemon is never initialized by `--start`,
creates no `~/.local/share/keyrings/login.keyring`, and exits on its
own within about two minutes, leaving only the snap daemon.

The snap daemon is also unreachable from clients: its AppArmor profile
has no receive rule for `org.freedesktop.Secret.Service` on
`/org/freedesktop/secrets` (the `dbus-freedesktop-secrets` slot has no
connected plug, so no slot peer rules are generated). An unconfined
Secret Service client got `org.freedesktop.DBus.Error.AccessDenied`
with a daemon-side `mask="receive"` denial in the journal. Chromium
cannot substitute for the client here either: its
`password-manager-service` plug has no slot on this image (`snap
connect chromium:password-manager-service` fails with `snap "snapd" has
no "password-manager-service" interface slots`), and its display plugs
are not auto-connected for a store-installed snap
(`20260915-app-center-installed-snaps-need-desktop-interface-connections.md`).

Control check: running the same daemon sequence manually as the user
with the real `XDG_RUNTIME_DIR=/run/user/1000` and
`XDG_DATA_HOME=/home/<user>/.local/share` works. A `--daemonize --login`
daemon fed the login password on stdin followed by `--start
--components=secrets` prints `discover_other_daemon: 1`, creates
`login.keyring` and `user.keystore`, owns `org.freedesktop.secrets`, and
a Secret Service client opens a session, creates an item with prompt
`/`, reads the secret back and deletes it with no unlock prompt. The
PAM handoff mechanism itself is sound; the snap-routed daemon does not
join it.

Still open: the user-visible test (save a password, log out and back
in, no unlock prompt) fails before the first save. The fix needs the
D-Bus-activated daemon to use the PAM daemon's runtime control socket
and keyring store (and be reachable on its D-Bus slot), or the PAM
handoff to be moved into the confined daemon's environment.
