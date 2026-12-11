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

with test assertions. CI `build-snap-desktop26` builds and publishes
`snapd.snap` to `desktop-26-latest`; `build-snaps.sh sync` then
picks it up (or `build-snap.sh ubuntu-core-desktop-snapd` builds
from `local-sources/`).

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
- After the rebuilt snapd snap is installed and the profiles are
  regenerated, re-run the command in the real terminal and confirm
  `myna.install-shortcut`/the app launcher works; check the audit
  log has no `libseccomp` or `cgroup.controllers` denials.

## References

- `interfaces/builtin/desktop_launch.go` in
  `canonical/ubuntu-core-desktop-snapd`
- `interfaces/system_key.go` and `cmd/snap/cmd_run.go`
  (`maybeWaitForSecurityProfileRegeneration`)
- `20261211-verify-myna-dictation-in-vm.md`
- `20261211-myna-session-integration-anomalies.md`
