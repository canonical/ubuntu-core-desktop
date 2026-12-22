# Testing Ubuntu Core Desktop with waysem

waysem is a semantic desktop test framework: confined GTK4 applications
publish their widget tree as text and accept semantic actions (invoke,
set_value, focus, key) without screenshots or coordinates. This image build
option is test-only. It turns on snapd's `experimental.waysem-instrumentation`
switch and seeds the waysem snap so unmodified confined apps are
instrumented from first boot.

Do not use `--waysem` for production or release images.

## 1. Prepare the waysem inputs

You need a waysem checkout and the instrumented snapd snap from the
`waysem-instrumentation` branch of `ubuntu-core-desktop-snapd`.

```bash
git clone https://github.com/chris-bainbridge/waysem ../waysem
# The snapd fork branch is expected in local-sources/ubuntu-core-desktop-snapd:
git -C local-sources/ubuntu-core-desktop-snapd branch --list waysem-instrumentation
./tools/waysem-build-inputs.sh
```

`tools/waysem-build-inputs.sh` builds/caches two files under `snaps/`:

- `snaps/waysem.snap` - built from `../waysem` (or `--waysem-repo DIR`);
- `snaps/waysem-snapd.snap` - built from the snapd fork branch (or pass a
  prebuilt one with `--snapd-snap FILE`).

It records provenance in `snaps/.build-state/waysem-inputs.txt`. If the
snapd fork branch is not available, pass a prebuilt instrumented snapd snap
with `--snapd-snap FILE`; `build.sh --waysem` validates that it contains the
waysem switch. The helper also accepts `--waysem-snap FILE` to use a
prebuilt waysem snap. Keep the fork branch rebased on current `desktop/26`:
a stale snapd can fail first-boot seeding when the image carries newer snaps
(for example newer polkit policy annotations).

## 2. Build a waysem test image

Add `--waysem` to the normal build. `--waysem-app NAME` (repeatable) connects
that snap's declared `desktop`/`wayland`/`x11` plugs to the session snap at
seeding; pass the snap with `--snap`. Third-party snaps installed later still
need manual `snap connect` for those plugs.

Optional test apps used by the stock-app and Settings QA workflows:

```bash
snap download gnome-text-editor --revision=53 --target-directory=snaps
snap download gnome-calculator --revision=972 --target-directory=snaps
snap download gnome-clocks --revision=484 --target-directory=snaps

./build.sh --desktop gnome \
  --model-account-key ci/account-key.assert \
  --model ci/ubuntu-core-desktop-26-amd64-dangerous.model \
  --user test --password testpw --autologin \
  --ssh-authorized-keys ~/.ssh/id_ed25519.pub --root-password rootpw \
  --waysem \
  --snap snaps/gnome-text-editor_53.snap \
  --snap snaps/gnome-calculator_972.snap \
  --snap snaps/gnome-clocks_484.snap \
  --waysem-app gnome-text-editor \
  --waysem-app gnome-calculator \
  --waysem-app gnome-clocks \
  --build-dir build-waysem
```

The image is `build-waysem/pc.img`. `--waysem` verifies that the snapd snap
contains the waysem switch, the waysem snap has `bin/waysem-bus`, and every
`--waysem-app` snap declares at least one of the expected plugs. The gadget
gets `experimental.waysem-instrumentation: true` in its system defaults and
the app connections in `gadget.yaml`.

Use `--waysem-snap PATH` or `--waysem-snapd-snap PATH` to override the
cached snap paths. `--waysem-snapd-snap` cannot be combined with
`--snapd-snap`.

## 3. Boot a disposable VM and prepare the session

Boot a fresh overlay, never the base image. For example with the repository
QEMU helper:

```bash
./run-qemu.sh --overlay build-waysem/pc.img.overlay.qcow2 \
  --net bridge --bridge qemubr0 --mac 52:54:00:5a:03:01
```

Resolve the guest IP with `ip neigh show dev qemubr0` and log in as root
with the build-time key (`ssh root@<guest-ip>`). The waysem repository also
has VM helpers in `../waysem/core-desktop/lib.sh` (`core_boot`, `core_ssh`,
`core_stop_vm`) and full details in `../waysem/docs/core-desktop.md`.

Wait for the session and prepare it:

```bash
ssh root@<guest-ip> 'snap wait system seed.loaded'
# wait until loginctl shows test on seat0 and /run/user/1000/wayland-0 exists
```

Upload a clean waysem export and a pure-Python pytest bundle outside
`/home/test` (for example `/var/tmp/waysem/repo` and `/var/tmp/waysem/pylib`,
owned by `test:test`). Then run the session preparation and stop the image's
bus daemon so tests can start their own:

```bash
ssh root@<guest-ip> '/var/tmp/waysem/repo/core-desktop/guest/waysem-session-prep test'
ssh root@<guest-ip> 'runuser -u test -- env XDG_RUNTIME_DIR=/run/user/1000 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
  systemctl --user stop snap.waysem.waysem-bus'
```

Run tests as the session user `test` (uid 1000) with the Core environment.
The essential variables are:

```sh
HOME=/home/test XDG_RUNTIME_DIR=/run/user/1000 \
DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
WAYLAND_DISPLAY=wayland-0 GDK_BACKEND=wayland \
XDG_CURRENT_DESKTOP=ubuntu:GNOME XDG_SESSION_TYPE=wayland \
XDG_SESSION_DESKTOP=ubuntu DESKTOP_SESSION=ubuntu XDG_SEAT=seat0 XDG_VTNR=2 \
WAYSEM_TARGET=core-desktop WAYSEM_REAL_APP_TARGET=core \
WAYSEM_E2E_RUNTIME_DIR=/run/user/1000/snap.waysem \
WAYSEM_E2E_HOME=/home/test \
WAYSEM_LAUNCH_WRAPPER=/var/tmp/waysem/repo/core-desktop/guest/waysem-snap-launch \
PYTHONPATH=/var/tmp/waysem/pylib:/var/tmp/waysem/repo/python
```

The Core image has no system `python3` or pytest on `PATH`; use
`/snap/core24/current/usr/bin/python3` with the pure-Python pytest bundle.
Applications are launched through
`core-desktop/guest/waysem-snap-launch` (for example
`/snap/bin/ubuntu-desktop-session.gnome-control-center`).

## 4. Repeat the coverage tests

The test suites live in the waysem repository:

- **Stock real-app comparison:** `tests/real_apps/` runs the stock apps
  (`settings`, `files`, `terminal`, `browser`, `app_store`, `wallet`) on
  Core and classic. See `../waysem/docs/real-app-comparison.md`. On Core,
  run as `test` with the environment above and a results path under the
  guest evidence directory.
- **Installable GTK4 desktop-snaps comparison:** branch
  `t64-gtk4-snaps-compare` (or `main` once merged) has
  `tests/gtk4_snaps_compare/` for the 15 desktop-snaps apps. It includes
  `install_preflight.py` (Core snap install/connect/preflight, classic deb
  fallback), one workflow per app and `compare_gtk4.py`. See
  `../waysem/docs/gtk4-snaps-comparison.md`. Local snaps are passed from
  the desktop-snaps build outputs; no external network is used by the
  workflows.
- **Settings QA checklist:** `tests/settings_qa/CHECKLIST.md` in the waysem
  repository lists every Settings sidebar panel and control with steps,
  expected results, independent oracles and restore checks. Drive the UI
  through waysem, record each item as `PASS`, `PASS (gap noted)`, `FAIL`,
  `WAYSEM_GAP`, `BLOCKED` or `N/A`, and keep the clarity feedback. Use the
  disposable guest admin password `testpw` for authentication dialogs; read
  session GSettings through
  `snap run --shell ubuntu-desktop-session -c 'gsettings ...'` as `test`.

Collect before/after trees, action records, oracle output, screenshots (only
when the tree cannot verify a visual result), logs, and a results table under
a fresh directory such as `/var/tmp/opencode/waysem/<run>/` in the guest or
host. Stop the VM and remove the overlay/lease when finished; restore all
settings and delete fixtures.

## 5. Report a bug with a waysem reproduction

Follow `docs/issue-tracking-system.md` and search existing `issues/` first.
When filing an issue, include:

- the build provenance: `build.sh` options, `snaps/waysem.snap` and
  `snaps/waysem-snapd.snap` sha256 from
  `snaps/.build-state/waysem-inputs.txt`, and the image commit;
- the VM setup (fresh overlay, headless/bridged, test user `test`);
- the checklist item ID or workflow name (for example `APP-4` or
  `test_settings.py::test_settings_appearance_reversible`);
- exact steps through Settings/waysem, expected vs actual result, and
  independent oracle/journal evidence;
- whether the limitation is an app/Core bug or a `WAYSEM_GAP` (the tree did
  not publish a control/dialog/state), with a screenshot reason if one was
  needed.

Reference this document as the enablement recipe and `tests/settings_qa/`
(or the relevant waysem suite) as the repeatable test method.
