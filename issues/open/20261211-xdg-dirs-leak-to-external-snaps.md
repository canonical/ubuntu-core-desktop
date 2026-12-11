# External snaps launched from the shell inherit the session XDG dirs

## Impact / Priority

Medium. External snaps started from the GNOME Shell overview or
the desktop inherit the session snap's private XDG cache, config,
data and state directories instead of their own. Their GLib
caches and configuration writes then target a path under
`~/snap/ubuntu-desktop-session/` that their AppArmor profile
cannot read or write, so settings may not persist and caches may
be rebuilt on every start. The IBus/Myna text path is unaffected:
it uses `IBUS_ADDRESS_FILE` and the socket, which `desktop-legacy`
grants, not the XDG dirs. This is a pre-existing issue, not a
regression from the IBus work; the exact user-visible impact has
not been measured end-to-end with a specific external snap yet.

## Context

- The session snap's `snap/snapcraft.yaml` sets a snap-wide
  environment: `HOME=$SNAP_REAL_HOME`,
  `XDG_CACHE_HOME=$SNAP_USER_COMMON/.cache`,
  `XDG_CONFIG_HOME=$SNAP_USER_COMMON/.config`,
  `XDG_DATA_HOME=$SNAP_USER_COMMON/.local/share` and
  `XDG_STATE_HOME=$SNAP_USER_COMMON/.local/state`. The private
  dirs are deliberate: the confined session snap cannot write the
  real home's hidden directories, and `SNAP_USER_COMMON` survives
  snap revisions.
- gnome-shell is the main launcher for other snaps' apps. A child
  inherits the shell's environment, including those four XDG
  variables.
- `snap run` for the external snap preserves the inherited
  environment. The snapd fork only overrides the XDG variables
  for snaps "migrated to exposed home"
  (`snap/snapenv/snapenv.go`, `userEnv`); for a normal strict
  snap it sets `HOME` and `SNAP_USER_*` but leaves the inherited
  XDG dirs alone.
- The external snap cannot read
  `~/snap/ubuntu-desktop-session/...`: the `home` interface
  excludes `~/snap/**` and dot-directories, and the session snap's
  private dirs are not granted to other snaps.
- Other session-snap apps that spawn external children directly
  (Nautilus, gnome-control-center) have the same problem.

## Attempted workaround and why it was reverted

The IBus review tried clearing the four XDG variables in
`run-gnome-shell.sh`. That fixed the child inheritance but broke
the shell itself: the session snap sets `HOME=$SNAP_REAL_HOME`,
and gnome-shell has no `home` plug, so the shell's own
cache/config/data/state fallbacks hit denied real-home hidden
paths (AppArmor denials for `.cache/fontconfig`,
`.local/share/gnome-shell`, gvfs metadata, and similar). The
session still started, but the shell's caches and user extensions
were not writable. That change was reverted; the shell keeps the
session snap's private XDG dirs. See
`20261211-verify-myna-dictation-in-vm.md` for the VM evidence.

## Recommended fix

Fix the environment at the `snap run` layer, not in the session
snap:

- In the snapd fork's `snap/snapenv/snapenv.go` `userEnv`, for
  every strict or devmode snap, set the four XDG variables to the
  target snap's own directories, overriding any inherited value:
  `XDG_CACHE_HOME=$SNAP_USER_DATA/.cache`,
  `XDG_CONFIG_HOME=$SNAP_USER_DATA/.config`,
  `XDG_DATA_HOME=$SNAP_USER_DATA/.local/share`,
  `XDG_STATE_HOME=$SNAP_USER_DATA/.local/state` (or the
  `SNAP_USER_COMMON` equivalents where cross-revision sharing is
  wanted). Keep the existing `MigratedToExposedHome` branch for
  snaps that use the real home.
- The session snap's own snapcraft `environment:` still overrides
  these for its apps, so its `SNAP_USER_COMMON` dirs and the IBus
  cache keep working.
- Add a snapd test: run a snap from a parent environment that has
  another snap's private XDG dirs; assert the child's XDG vars are
  its own. A VM check: launch an external strict snap from the
  shell and compare `/proc/<pid>/environ` with its own
  `SNAP_USER_DATA`/`SNAP_USER_COMMON`.
- The fork change needs a snapd snap build and a new
  `desktop-26-latest` release; the image CI consumes that release.

## Workarounds if the snapd change is not ready

- Set the shell's four XDG variables explicitly to
  `$SNAP_USER_DATA/...` (writable) and accept that shell-launched
  children still inherit them; this restores the shell's caches
  but not the external apps.
- Add a `personal-files` read/write grant for the session snap's
  private dirs to the external snaps; not practical for arbitrary
  store snaps.
- Strip the four variables in a launch wrapper around external
  apps; the shell's `GAppInfo` launch path has no such hook today.

## References

- PR #44: https://github.com/canonical/ubuntu-desktop-session-snap/pull/44
- `20261211-verify-myna-dictation-in-vm.md`
- snapd fork: `canonical/ubuntu-core-desktop-snapd`,
  `snap/snapenv/snapenv.go`, `cmd/snap/cmd_run.go`
- `interfaces/builtin/home.go` (the `~/snap/**` exclusion)
