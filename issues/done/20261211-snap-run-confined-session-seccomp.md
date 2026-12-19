# snap run fails from confined session apps (system-key profile gap)

## Impact / Priority

High for desktop usability. Running `snap run` (or a
`/snap/bin/<app>` launcher) from a confined session app — GNOME
Terminal, Nautilus, or the shell's desktop-file launcher — fails
after about 60 seconds with:

```
system_key.go: cannot determine seccomp compiler version in
  generateSystemKey: /snap/snapd/x1/usr/lib/snapd/snap-seccomp:
  error while loading shared libraries: libseccomp.so.2:
  failed to map segment from shared object
error: timeout waiting for snap system profiles to get updated
```

The target snap never starts. This affects the app grid and the
desktop launcher too: they also run `snap run` under the
`desktop-launch` profile, which has the same gap. The user hit this
when running `snap run myna.install-shortcut` in the GNOME
Terminal.

## Root cause

- `snap run` computes the system key under the caller's AppArmor
  profile before it transitions to the target snap
  (`interfaces/system_key.go`, `seccompCompilerVersionInfo` runs
  `snap-seccomp version-info`).
- The `desktop-launch` interface allowed executing `snap-seccomp`
  (`/snap/snapd/*/usr/lib/snapd/snap-seccomp ixr`) and mmapping the
  snapd snap's **multiarch** libraries
  (`/snap/snapd/*{,/usr}/lib/@{multiarch}/lib*.so* mr`).
- The snapd snap's `snap-seccomp` resolves `libseccomp.so.2` from
  its own **non-multiarch** library directory
  (`/snap/snapd/<rev>/usr/lib/libseccomp.so.2.6.0`, via
  `LD_LIBRARY_PATH`). That path was not allowed, so the dynamic
  loader failed with "failed to map segment from shared object"
  even though the exec itself was permitted.
- `SystemKeyMismatch` then returned an error,
  `maybeWaitForSecurityProfileRegeneration` treated it as a
  mismatch, waited 60 seconds for snapd, and returned the timeout.
- The same `snap run` also lacked read access to
  `/sys/fs/cgroup/cgroup.controllers` and
  `/sys/kernel/security/apparmor/features/**`, which the system key
  covers; the seccomp failure masked those denials.

## This is not a gdev.38 regression

The earlier suspicion that snapd `2.76.3+gdev.38` regressed was
wrong:

- `snap-seccomp` has never supported `--version`; its CLI is
  `version-info` (and `library-version`). Running
  `snap-seccomp --version` manually returns "unsupported argument"
  on both gdev.37 and gdev.38, so that probe was a red herring.
- The `desktop_launch.go` rules are identical in gdev.37
  (`f28d67970c`) and gdev.38 (`2bd57036db`).
- The verified Myna image (gdev.37) never ran `snap run` inside a
  confined session app; the tests used SSH (unconfined) and direct
  `/snap/bin/myna.toggle` calls from unconfined shells. The first
  user attempt from the GNOME Terminal exposed the latent gap.

## Fix

Fork commit `17900649ab` (`interfaces/desktop-launch: allow
snap-seccomp to load libseccomp`) adds to
`desktopLaunchConnectedPlugAppArmor`:

```
/snap/snapd/*{,/usr}/lib/lib*.so* mr,
/sys/fs/cgroup/cgroup.controllers r,
/sys/kernel/security/apparmor/features/** r,
```

with test assertions. CI `build-snap-desktop26` built and published the fixed snapd
snap as `2.76.3+g1790064.1790064` (sha256
`a42eb9639600939268bdec8edb37eb50f7190a4a9f3d2d8addc7f2a92b508697`);
`build-snaps.sh sync` picks it up (or `build-snap.sh
ubuntu-core-desktop-snapd` builds from `local-sources/`).

## Verification

- Reproduced before the fix:

  ```
  aa-exec -p snap.ubuntu-desktop-session.gnome-terminal-server -- \
      snap run myna.install-shortcut --help
  ```

  prints the exact `libseccomp.so.2: failed to map segment` error
  and the timeout.
- Live profile patch with the three rules plus
  `apparmor_parser -r`: the same command completes immediately and
  the app prints its normal message.
- Installed the rebuilt snapd snap as revision x2 in the test VM;
  snapd regenerated `snap.ubuntu-desktop-session.gnome-terminal-server`
  with the new rules at 22:02:53. Re-running the `aa-exec` command
  succeeds with no seccomp error and no timeout.
- After a cold boot with snapd x2, the terminal profile still
  contains the rules, `snap run` under it succeeds, and the journal
  has no `libseccomp` or `cgroup.controllers` denials.
- `snap run myna.install-shortcut` now reaches the app, but the app
  cannot read `/home/chrb/.config/dconf/user` (the session dconf
  lives in the session snap's private config) and suggests binding
  the shortcut manually. That is a separate Myna/session integration
  issue, not the snapd profile gap.

## References

- `interfaces/builtin/desktop_launch.go` in
  `canonical/ubuntu-core-desktop-snapd`
- `interfaces/system_key.go` and `cmd/snap/cmd_run.go`
  (`maybeWaitForSecurityProfileRegeneration`)
- `20261211-verify-myna-dictation-in-vm.md`
- `20261211-myna-session-integration-anomalies.md`

## Resolution (2026-12-19)

Fixed in the snapd fork commit `17900649ab` ("interfaces/desktop-launch:
allow snap-seccomp to load libseccomp"), which adds the non-multiarch
snapd lib directory and the cgroup/apparmor-feature reads to the
desktop-launch profile. The fix is in `canonical/ubuntu-core-desktop-snapd`
`desktop/26` and in the image's `snaps/snapd.snap` (`2.76.3+gdev.63`).
Verified as recorded above: `snap run` under the confined terminal
profile succeeds, and a cold boot shows no libseccomp or
cgroup.controllers denials.
