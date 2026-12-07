# accountsservice: drop the vendored chpasswd binaries

## Impact / Priority

PRIORITY: Low as maintenance debt, but the requested `usermod -p`
implementation must not ship as-is (see Security below).

No real user sees a difference if this is done correctly: the
first-boot wizard's "create account" + "set password" path keeps
working. The value is removing two checked-in 77 KB ELF files, a
per-arch md5 gate, and a dependency on the local 1017 patched-shadow
build from the accountsservice snap, plus making amd64 and arm64 use
the same code path. A regression here is High impact, though: it breaks
the wizard's password step, so the account exists but no password logs
in, exactly the failure documented in
`20260916-adduser-chpasswd-extrausers-fixes-verified-chpasswd-e-bug.md`.

The requested `usermod -p` form also reintroduces a known local
credential-exposure weakness (CVE-2012-6655), so its real-world impact
is not "none": any local user could read the encrypted password from
the process list while SetPassword runs and attack it offline. That is
why this issue records the approach but does not recommend shipping it
without an explicit decision.

## Context

The accountsservice snap stages the resolute accountsservice deb
(23.13.9-8ubuntu5.2) and must serve the daemon's compiled-in helpers
inside its mount namespace. The daemon calls `/usr/sbin/chpasswd -e`
with exactly one `user:crypt` record on stdin. The snap therefore
ships:

- `chpasswd/chpasswd-guard.c`, compiled to `usr/sbin/chpasswd`, bound
  over the daemon's helper path. It validates the single-record shape
  (any modular-crypt scheme), rejecting injection, and then execs the
  real binary with the original argv.
- `chpasswd/chpasswd.real` (amd64, md5
  `91b60d39a7ff16ce2fa2a34da7440ff6`).
- `chpasswd/chpasswd.real-arm64` (arm64, md5
  `c459c70501c6e2e403491f2f48d7dfb3`).
- Per-arch md5 selection and a smoke run in the `chpasswd-guard` part.

Why the binaries exist: the archive `chpasswd` has no extrausers
support, and the local 1017 patch only switches to
`/var/lib/extrausers` when locking `/etc/passwd` fails. Inside the
strict snap that happens to be true because `/etc` is the read-only
base, so the patched binary is what makes `chpasswd -e` work. The host
image's `/etc/passwd` is also read-only, but the KDE authhelper calls
plain `chpasswd` (no `-e`), which takes the PAM path; 1017 only
patches the non-PAM `open_files()` path, so it never applies there.
See `20260916-adduser-chpasswd-extrausers-fixes-verified-chpasswd-e-bug.md`.

Two more reasons to stop vendoring it:

- The base no longer bakes the patched binary. Current `core26-desktop`
  snaps ship the stock archive `chpasswd` (md5
  `809220b7afb8ed59b7ff0497b5e3095f`, no `extrausers` strings). The
  README and snapcraft comments saying "the base bakes the 1017 build"
  are stale.
- The snapcraft provenance comment claims the amd64 file is
  "byte-identical" to the ucd-ppa `passwd_4.17.4-2ubuntu3+ucd1` deb
  output. It is not: the current deb's binary is md5
  `8a29ba2f40f4ddfc4fe7ade4ffb67888` (build-id `5b4ffcf8...`) while
  the vendored file is `91b60d39...` (build-id `cffa84cb...`). Same
  size, 113 differing bytes, same extrausers strings, i.e. a rebuild
  from the same source in a different environment. The claim should
  not be repeated.

## Proposed change (requested): guard -> usermod -p

Have the guard translate its validated record into the stock archive
`usermod` instead of exec'ing a vendored `chpasswd`:

1. Keep the `-e` and single-record validation unchanged.
2. Split the record at the first `:` into user and hash.
3. Exec `/usr/sbin/usermod -p <hash> <user>` (no shell, no pipe).

Then delete `chpasswd/chpasswd.real`, `chpasswd/chpasswd.real-arm64`,
the per-arch selection/md5 guards and smoke test, and the 1017
dependency, and update the README/snapcraft text.

Why this works: the archive `usermod` carries the 1010 extrausers
patch. Inside the snap, `/etc/passwd` is read-only, so `open_files()`
switches to the extrausers db on the lock failure. If a caller reaches
usermod where `/etc/passwd` is lockable, `usr_update()` retries against
extrausers when the user is not found there. `usermod -p` also updates
`sp_lstchg`, matching `chpasswd -e`. The fork's `accountsservice`
interface already grants
`/{,usr/}sbin/user{del,mod} ixr` and `/var/lib/extrausers/** rwkl`, so
no policy change is needed. This is the same mechanism the KDE
plasma-setup shim already uses (`20261013-kde-use-plasma-setup.md`).

## Security blocker: usermod -p exposes the hash

accountsservice upstream replaced `usermod -p` with `chpasswd -e` in
23.11.69 (commit `4fde420a`, Simon McVittie) precisely because `-p`
places the encrypted password in argv, where any local user can read
it from `/proc/<pid>/cmdline`; that change was the fix for
CVE-2012-6655 / Debian #757912. The guard was added to this exact
SetPassword path to stop record injection
(`20261108-investigate-accountsservice-security-issue.md`); replacing
its exec target with `usermod -p` would reintroduce the argv exposure
that upstream removed. The hash is a credential equivalent, and
yescrypt/SHA-512 hashes are offline-crackable.

Mitigations checked and rejected:

- `PR_SET_DUMPABLE` in the guard: reset by `execve`, so it does not
  protect the child's argv.
- Passing the hash over a file descriptor: `usermod` has no such
  interface.

So the requested form needs an explicit risk acceptance, or a
different mechanism.

## Recommended alternative (safe, no argv exposure)

Use the archive `--extrausers` option for `chpasswd`/`chgpasswd`/
`newusers` (LP #2191001), then:

- the guard appends `--extrausers` to the validated `chpasswd -e`
  invocation and execs the stock archive `chpasswd` (stdin, no argv
  exposure);
- delete the vendored binaries and the 1017 dependency;
- the KDE host shim can shrink to
  `exec /usr/sbin/chpasswd.real --extrausers "$@"`, which also removes
  its `usermod -p` argv exposure and restores yescrypt hashing.

Until that lands, the safe local option is to build `chpasswd.real`
from source in the part (the arm64 leg already cross-builds it) so no
ELF is checked into git. That removes the binary files without
changing runtime behavior and without reintroducing CVE-2012-6655.

## Verification

Either path must be verified end-to-end, not by a synthetic caller:

- The guard still rejects multi-record, malformed, CR-containing and
  wrong-mode input with exit 2.
- Fresh image with no user: run the wizard, create an account and set
  its password, then log in at the greeter. Confirm
  `/var/lib/extrausers/shadow` is updated and `/etc/shadow` is
  untouched.
- The SetPassword injection payload still fails and leaves the target
  hash unchanged.
- Repeat on amd64 and arm64.
- If `usermod -p` is chosen despite the blocker: additionally record
  the non-root `/proc/<pid>/cmdline` read and the accepted risk.

## Decision and progress (2026-12-07)

Chosen: the safe source-build route. `usermod -p` was rejected for the
CVE-2012-6655 reason above; the hash stays on stdin.

accountsservice-snap changes (commit d28ce38, rebased from bbb8528;
build-verified):

- `chpasswd/chpasswd.real` and `chpasswd/chpasswd.real-arm64` are
  deleted, along with the per-arch md5 selection and smoke test.
- `chpasswd/1017_extrausers_chpasswd.patch` is now tracked as text.
- The `chpasswd-guard` part enables `deb-src`, runs `apt-get source
  shadow`, applies the patch, builds the `passwd` deb with
  `dpkg-buildpackage` for the build architecture, and installs
  `usr/sbin/chpasswd.real` from it. The guard itself is unchanged.
- README and snapcraft comments no longer claim the base bakes the
  patched binary or that the vendored file is the ucd-ppa deb output.

Verification done:

- `./build-github.sh` packed the snap successfully (amd64).
- The built `chpasswd.real` is byte-identical to the previously
  vendored amd64 binary (md5 `91b60d39a7ff16ce2fa2a34da7440ff6`), has
  the `/var/lib/extrausers/{passwd,shadow}` strings, and runs
  (`--help`).
- Guard rejection tests all exit 2: missing `-e`, multiple records,
  unterminated record, malformed record.
- A valid record is forwarded unchanged: a fake `chpasswd.real` saw
  argv `-e` and received `user:$6$...` on stdin.

Still to do:

- End-to-end wizard test on a fresh image (create account + password,
  log in at the greeter, verify `/etc/shadow` untouched and
  `/var/lib/extrausers/shadow` updated; injection payload still
  rejected). This was not run in the source-build session.
- arm64 native build in CI.
- Archive `--extrausers` support (LP #2191001) remains the follow-up
  that would let the guard exec a stock `chpasswd` and drop 1017
  entirely, and would let the KDE plasma-setup shim drop `usermod -p`
  (and its argv exposure) in favour of `chpasswd --extrausers`.

## Related issues

- `20261108-investigate-accountsservice-security-issue.md` (guard,
  upstream commit, CVE-2012-6655)
- `20260916-adduser-chpasswd-extrausers-fixes-verified-chpasswd-e-bug.md`
  (1017 fallback and the `-e` gap)
- `20261013-kde-use-plasma-setup.md` (KDE `usermod -p` shim)
- `20261105-replace-model-base-core26-desktop-with-stock-core26.md`
  (base no longer carries the patch)
- LP #2191001 (archive extrausers support for the password tools)
