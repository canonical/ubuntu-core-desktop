# Testing Ubuntu Core Desktop with waysem

waysem is a semantic desktop test framework: confined GTK4 applications
publish their widget tree as text and accept semantic actions (invoke,
set_value, focus, key) without screenshots or coordinates. This image build
option is test-only. It turns on snapd's `experimental.waysem-instrumentation`
switch and seeds the waysem snap so unmodified confined apps are
instrumented from first boot.

Do not use `--waysem` for production or release images.

## 0. Host prerequisites

Follow `docs/building.md` for the base tools. For bridged QEMU (`run-qemu.sh
--net bridge`) also check:

```bash
# Required by -netdev bridge (docs/build-tools.md):
sudo chmod u+s /usr/lib/qemu/qemu-bridge-helper
grep -qx 'allow qemubr0' /etc/qemu/bridge.conf 2>/dev/null ||
  echo 'allow qemubr0' | sudo tee -a /etc/qemu/bridge.conf
# The LXD bridge is socket-activated; wake it before booting:
lxc list >/dev/null
ip link show qemubr0
```

For snapcraft builds, pkgproxy is recommended (`pkgproxy.pkgproxyctl
setup snapcraft | sh` and `pkgproxy.pkgproxyctl setup lxd-remote | sh`).

## 1. Prepare the waysem inputs

You need a waysem checkout and the instrumented snapd snap from the
`waysem-instrumentation` branch of `ubuntu-core-desktop-snapd`.

```bash
git clone https://github.com/chris-bainbridge/waysem ../waysem

# The snapd fork branch must exist in the local-sources checkout and be
# based on current desktop/26. Clone the component if local-sources does
# not have it yet, then fetch the waysem branch from the snapd fork
# (replace <fork-url> with the waysem snapd fork remote):
if [[ ! -d local-sources/ubuntu-core-desktop-snapd ]]; then
  git clone --branch desktop/26 \
    https://github.com/canonical/ubuntu-core-desktop-snapd \
    local-sources/ubuntu-core-desktop-snapd
fi
git -C local-sources/ubuntu-core-desktop-snapd branch --list waysem-instrumentation
# git -C local-sources/ubuntu-core-desktop-snapd fetch <fork-url> \
#   waysem-instrumentation:waysem-instrumentation
# If the helper reports the branch is not based on desktop/26:
# git -C local-sources/ubuntu-core-desktop-snapd switch waysem-instrumentation
# git -C local-sources/ubuntu-core-desktop-snapd rebase desktop/26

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
(for example newer polkit policy annotations); the helper rejects a branch
that is not based on `desktop/26`.

For the GTK4 desktop-snaps comparison suite (which lives on the waysem
branch `t64-gtk4-snaps-compare` until merged), add a separate worktree:

```bash
git -C ../waysem fetch origin t64-gtk4-snaps-compare
git -C ../waysem worktree add ../waysem-gtk4 t64-gtk4-snaps-compare
```

Use `../waysem` (main) for the image's waysem snap and for the stock real-app
and Settings QA tests. The GTK4 comparison suite is exported from
`../waysem-gtk4` later.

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

Record build provenance for evidence:

```bash
cat snaps/.build-state/waysem-inputs.txt
sha256sum snaps/waysem.snap snaps/waysem-snapd.snap build-waysem/pc.img
git rev-parse HEAD
```

## 3. Boot a disposable VM and prepare the session

Choose a free MAC; never copy the example blindly on a shared host:

```bash
ps -eo args= | awk '$1 ~ /(^|\/)qemu-system/ {
  for (i = 1; i <= NF; i++) if ($i ~ /^mac=/) {
    sub(/^mac=/, "", $i); sub(/,.*/, "", $i); print $i
  }
}'
MAC=52:54:00:5a:03:01   # replace with a MAC not listed above
rm -f build-waysem/pc.img.overlay.qcow2   # start from a fresh overlay

./run-qemu.sh --image build-waysem/pc.img \
  --overlay build-waysem/pc.img.overlay.qcow2 \
  --net bridge --bridge qemubr0 --mac "$MAC"
```

`--image` is required because the build directory is not `build`. Add
`--vnc` if a graphical console is needed. Resolve the guest IP (retrying
until the neighbour entry appears) and wait for the session:

```bash
GUEST_IP=""
for i in $(seq 1 120); do
  GUEST_IP=$(ip neigh show dev qemubr0 |
    awk -v mac="$(tr 'A-F' 'a-f' <<<"$MAC")" \
      'tolower($0) ~ mac { print $1 }' | tail -n1)
  [[ -n $GUEST_IP ]] && break
  sleep 2
done
[[ -n $GUEST_IP ]] || { echo "guest IP not found for $MAC" >&2; exit 1; }
echo "$GUEST_IP"

SSH="ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR root@$GUEST_IP"
$SSH 'snap wait system seed.loaded'
until $SSH 'loginctl list-sessions --no-legend | grep -q " seat0 " &&
  test -e /run/user/1000/wayland-0 &&
  pgrep -u test -x gnome-shell >/dev/null'; do
  sleep 2
done
```

## 4. Build the pytest bundle, upload, and prepare the guest

The Core image has no system `python3` or pytest. The host needs a working
`python3 -m pytest` (install pytest first if needed, for example with
`python3 -m pip install --user pytest` or the distribution `python3-pytest`
package). Build a pure-Python pytest bundle on the host and upload it with a
clean export of the committed waysem tree, outside `/home/test`:

```bash
python3 -m pytest --version
PYLIB=/var/tmp/opencode/waysem/pylib
rm -rf "$PYLIB" && mkdir -p "$PYLIB"
base=$(python3 -c 'import os, pytest; print(os.path.dirname(os.path.dirname(pytest.__file__)))')
for m in pytest _pytest pluggy iniconfig packaging pygments; do
  cp -a "$base/$m" "$PYLIB/"
done
cp -a "$base"/pytest-*.dist-info "$PYLIB/" 2>/dev/null || true
cp -a "$base/py.py" "$PYLIB/" 2>/dev/null || true
find "$PYLIB" -name __pycache__ -type d -prune -exec rm -rf {} +

# Stock real-app and Settings QA suite (main):
git -C ../waysem archive --format=tar HEAD | $SSH \
  'rm -rf /var/tmp/waysem/repo && mkdir -p /var/tmp/waysem/repo &&
   tar -x -C /var/tmp/waysem/repo -f -'
tar -C "$PYLIB" -cf - . | $SSH \
  'rm -rf /var/tmp/waysem/pylib && mkdir -p /var/tmp/waysem/pylib &&
   tar -x -C /var/tmp/waysem/pylib -f -'
$SSH 'mkdir -p /var/tmp/waysem/evidence /home/test/waysem-tmp &&
  chown -R test:test /var/tmp/waysem /home/test/waysem-tmp'

$SSH '/var/tmp/waysem/repo/core-desktop/guest/waysem-session-prep test'
$SSH 'runuser -u test -- env XDG_RUNTIME_DIR=/run/user/1000 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
  systemctl --user stop snap.waysem.waysem-bus'
# Avoid snap run --shell cwd issues on a fresh VM:
$SSH 'install -d -m 0755 -o root -g root /var/lib/snapd/void'
```

For the GTK4 comparison suite, export the branch worktree and the 15 local
snaps separately. The snaps are the `desktop-snaps` repository build outputs
in its `snaps/` directory (built with `./snap-repo build` there); replace
`DESKTOP_SNAPS` with that directory:

```bash
GTK4=/var/tmp/gtk4-snaps-compare
git -C ../waysem-gtk4 archive --format=tar HEAD | $SSH \
  "rm -rf $GTK4/repo && mkdir -p $GTK4/repo && tar -x -C $GTK4/repo -f -"
tar -C "$PYLIB" -cf - . | $SSH \
  "rm -rf $GTK4/pylib && mkdir -p $GTK4/pylib && tar -x -C $GTK4/pylib -f -"
DESKTOP_SNAPS=/path/to/desktop-snaps/snaps
SNAP_FILES=$(cd ../waysem-gtk4 && python3 -c 'import json; p=json.load(open("tests/gtk4_snaps_compare/profiles.json")); print(" ".join(c["snap_file"] for a in p["apps"].values() for c in a["core"]["candidates"]))')
tar -C "$DESKTOP_SNAPS" -cf - $SNAP_FILES |
  $SSH "rm -rf $GTK4/snaps && mkdir -p $GTK4/snaps && tar -x -C $GTK4/snaps -f -"
$SSH "mkdir -p $GTK4/evidence && chown -R test:test $GTK4"
```

If the `profiles.json` layout differs, copy the 15 `.snap` files listed by
`tests/gtk4_snaps_compare/profiles.json` into `$GTK4/snaps` manually.

## 5. Run the coverage tests

Define the Core session environment once on the host:

```bash
GUEST_ENV="HOME=/home/test XDG_RUNTIME_DIR=/run/user/1000 \
DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
WAYLAND_DISPLAY=wayland-0 GDK_BACKEND=wayland \
XDG_CURRENT_DESKTOP=ubuntu:GNOME XDG_SESSION_TYPE=wayland \
XDG_SESSION_DESKTOP=ubuntu DESKTOP_SESSION=ubuntu XDG_SEAT=seat0 XDG_VTNR=2 \
WAYSEM_TARGET=core-desktop WAYSEM_REAL_APP_TARGET=core \
WAYSEM_E2E_RUNTIME_DIR=/run/user/1000/snap.waysem \
WAYSEM_E2E_HOME=/home/test \
WAYSEM_LAUNCH_WRAPPER=/var/tmp/waysem/repo/core-desktop/guest/waysem-snap-launch \
WAYSEM_APP_START_TIMEOUT=60 \
PYTHONPATH=/var/tmp/waysem/pylib:/var/tmp/waysem/repo/python"
```

### Stock real-app comparison

Run all stock workflows, or one test file/node. Results are appended as
canonical JSONL; remove old results first for a clean run:

```bash
$SSH "rm -f /var/tmp/waysem/evidence/core.jsonl"
$SSH "runuser -u test -- env -u WAYSEM_E2E_BUS_ROLES $GUEST_ENV \
  WAYSEM_REAL_APP_RESULTS=/var/tmp/waysem/evidence/core.jsonl \
  WAYSEM_REAL_APP_EVIDENCE=/var/tmp/waysem/evidence/core \
  bash -lc 'cd /var/tmp/waysem/repo &&
    /snap/core24/current/usr/bin/python3 -m pytest tests/real_apps \
      --ignore=tests/real_apps/test_support.py -q -rs -p no:cacheprovider \
      --basetemp=/home/test/waysem-tmp/real-apps'"

# Automated Settings workflows (read-only/ reversible):
$SSH "runuser -u test -- env -u WAYSEM_E2E_BUS_ROLES $GUEST_ENV \
  WAYSEM_REAL_APP_RESULTS=/var/tmp/waysem/evidence/core.jsonl \
  WAYSEM_REAL_APP_EVIDENCE=/var/tmp/waysem/evidence/core \
  bash -lc 'cd /var/tmp/waysem/repo &&
    /snap/core24/current/usr/bin/python3 -m pytest \
      tests/real_apps/test_settings.py -q -rs -p no:cacheprovider \
      --basetemp=/home/test/waysem-tmp/settings'"
```

### Portal chooser tests (default path)

Portals are the default test path: `waysem-snap-launch` and the pytest
plugin do not set `GDK_DEBUG=no-portals`. A confined app's file/folder
chooser is the real xdg-desktop-portal/Nautilus window, published as a
second waysem publisher (`nautilus`, `app_snap=ubuntu-desktop-session`)
in the merged tree. Run the repeatable portal suite (Settings Add
Picture/Add Location, Text Editor open/save/cancel, and document-portal
FUSE file/directory grants):

```bash
$SSH "runuser -u test -- env -u WAYSEM_E2E_BUS_ROLES $GUEST_ENV \
  WAYSEM_E2E_HOME=/home/test \
  bash -lc 'cd /var/tmp/waysem/repo &&
    /snap/core24/current/usr/bin/python3 -m pytest tests/portal \
      -q -rs -p no:cacheprovider --basetemp=/home/test/waysem-tmp/portal'"
```

`GDK_DEBUG=no-portals` is test-only legacy opt-in for suites that assert on
an in-process chooser (`test_t25_file_dialog`, the T4.1 script, the T6.4f16
demo cycle); do not use it for Settings QA or new tests. GNOME Shell modal
dialogs are published as Shell `dialog` nodes when allowlisted
(DisplayChangeDialog, polkit AuthenticationDialog and portal AccessDialog);
password entries are withheld, so entering the polkit password remains a
`WAYSEM_GAP`, and other Shell chrome dialogs remain outside the publisher
model.

The Settings QA checklist is an agent-driven manual checklist, not a pytest
file: read and execute `/var/tmp/waysem/repo/tests/settings_qa/CHECKLIST.md`
(see its `README.md` for driving Settings through waysem and recording
statuses). Use the disposable guest password `testpw` for authentication
dialogs and read session GSettings with:

```bash
$SSH 'runuser -u test -- env XDG_RUNTIME_DIR=/run/user/1000 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
  snap run --shell ubuntu-desktop-session -c "gsettings get org.gnome.desktop.interface color-scheme"'
```

The Special Character Entry subpages (Settings > Keyboard) gate their
option list behind an enable switch. The switch row is the first row on
the subpage: "Layout Default" for Alternate Characters Key (on by
default; turn it off to choose a key) and "Compose Key" for Compose Key
(off by default; turn it on). Until the switch row is invoked, every
option is published `enabled=false` and invoking it is refused — that is
GNOME 50's intended state, not a product failure. Toggle the switch
first, select the option, verify `org.gnome.desktop.input-sources
xkb-options` and the parent row label, then toggle the switch back to
restore.

The Telemetry page's system-report switches are not dconf controls:
libinsights writes per-user consent files under
`$SNAP_USER_COMMON/.config/ubuntu-insights/`
(`linux-consent.toml`, `ubuntu_release_upgrader-consent.toml`). Read
those as the oracle. The error-report combo still needs the absent
`com.ubuntu.WhoopsiePreferences` backend, so a label change without that
service is a failure, not a dconf check.

### Snap permission rows

In Settings > Apps, the Notifications and Run in Background rows write
to the xdg-permission-store, not dconf. Read them on the session bus:

```sh
dbus-send --session --print-reply \
  --dest=org.freedesktop.impl.portal.PermissionStore \
  /org/freedesktop/impl/portal/PermissionStore \
  org.freedesktop.impl.portal.PermissionStore.Lookup \
  string:notifications string:notification
```

Use the `background` table for Run in Background. The Autostart row
creates or removes a .desktop file or symlink in the app's user
autostart directory. Plugs with no candidate slot on the system (for
example `gsettings` on Ubuntu Core) are hidden from the permission list
rather than shown as an empty combo. Snap interface rows (for example
`network`) ask snapd to change the connection, which requires polkit
authorization; the authentication dialog is GNOME Shell chrome and is
not published by waysem, so record it as `WAYSEM_GAP`. The Settings
window must stay responsive while that dialog is open; verify with a
second semantic action such as Back rather than waiting for the action
deadline.

### GTK4 desktop-snaps comparison (Core side)

Install/connect/preflight the 15 local snaps as root, then run the workflows
as `test` (see `$GTK4/repo/docs/gtk4-snaps-comparison.md` for per-app details
and the classic side):

```bash
$SSH "PYTHONPATH=$GTK4/pylib:$GTK4/repo/python \
  /snap/core24/current/usr/bin/python3 \
  $GTK4/repo/tests/gtk4_snaps_compare/install_preflight.py \
  core-install --snaps-dir $GTK4/snaps \
  --inventory-out $GTK4/evidence/core-install.json"
$SSH "PYTHONPATH=$GTK4/pylib:$GTK4/repo/python \
  /snap/core24/current/usr/bin/python3 \
  $GTK4/repo/tests/gtk4_snaps_compare/install_preflight.py \
  core-preflight --inventory-out $GTK4/evidence/core-preflight.json"

$SSH "runuser -u test -- env -u WAYSEM_E2E_BUS_ROLES \
  HOME=/home/test XDG_RUNTIME_DIR=/run/user/1000 \
  DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus \
  WAYLAND_DISPLAY=wayland-0 GDK_BACKEND=wayland \
  XDG_CURRENT_DESKTOP=ubuntu:GNOME XDG_SESSION_TYPE=wayland \
  XDG_SESSION_DESKTOP=ubuntu DESKTOP_SESSION=ubuntu \
  XDG_SEAT=seat0 XDG_VTNR=2 \
  WAYSEM_TARGET=core-desktop WAYSEM_E2E_RUNTIME_DIR=/run/user/1000/snap.waysem \
  WAYSEM_E2E_HOME=/home/test \
  WAYSEM_LAUNCH_WRAPPER=$GTK4/repo/core-desktop/guest/waysem-snap-launch \
  WAYSEM_GTK4_SNAPS_TARGET=core \
  WAYSEM_GTK4_SNAPS_RESULTS=$GTK4/evidence/core.jsonl \
  WAYSEM_GTK4_SNAPS_EVIDENCE=$GTK4/evidence/core \
  WAYSEM_APP_START_TIMEOUT=60 \
  PYTHONPATH=$GTK4/pylib:$GTK4/repo/python \
  bash -lc 'cd /var/tmp/gtk4-snaps-compare/repo &&
    /snap/core24/current/usr/bin/python3 -m pytest tests/gtk4_snaps_compare \
      --ignore=tests/gtk4_snaps_compare/test_support.py \
      -q -rs -p no:cacheprovider --basetemp=/home/test/waysem-gtk4-snaps-tmp'"
```

The classic side and host comparison use
`../waysem-gtk4/docs/gtk4-snaps-comparison.md` and `compare_gtk4.py`; the
Core run above writes `core.jsonl` and the preflight inventory JSONs needed
for that comparison.

## 6. Collect evidence and tear down

Restore any settings changed during Settings QA and delete disposable
fixtures before shutting down. Then collect evidence and tear down:

```bash
EVID=/var/tmp/opencode/waysem/waysem-run-$(date -u +%Y%m%d-%H%M%S)
mkdir -p "$EVID"
scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  root@"$GUEST_IP":/var/tmp/waysem/evidence/. "$EVID"/
scp -r -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
  root@"$GUEST_IP":/var/tmp/gtk4-snaps-compare/evidence/. "$EVID"/gtk4/ 2>/dev/null || true
$SSH 'journalctl -b --no-pager' > "$EVID/journal.log"
{
  cat snaps/.build-state/waysem-inputs.txt
  sha256sum snaps/waysem.snap snaps/waysem-snapd.snap build-waysem/pc.img
  git rev-parse HEAD
} > "$EVID/provenance.txt"
(cd "$EVID" && find . -type f ! -name SHA256SUMS -print0 |
  LC_ALL=C sort -z | xargs -0 sha256sum > SHA256SUMS)

$SSH 'rm -rf /home/test/waysem-tmp /home/test/waysem-gtk4-snaps-tmp' || true
$SSH 'poweroff' || true
while pgrep -f '[q]emu-system.*build-waysem/pc.img.overlay.qcow2' >/dev/null; do
  sleep 2
done
rm -f build-waysem/pc.img.overlay.qcow2
```

Alternatively, the waysem repository's `core-desktop/lib.sh` provides
`core_boot`/`core_stop_vm` helpers that handle the disposable overlay and
MAC reservation (see `../waysem/docs/core-desktop.md`).

## 7. Report a bug with a waysem reproduction

Follow `docs/issue-tracking-system.md` and search existing `issues/` first.
When filing an issue, include:

- the build provenance: `build.sh` options, `snaps/waysem.snap` and
  `snaps/waysem-snapd.snap` sha256 from
  `snaps/.build-state/waysem-inputs.txt`, and the image commit;
- the VM setup (fresh overlay, bridged/headless, test user `test`);
- the checklist item ID or workflow name (for example `APP-4` or
  `tests/real_apps/test_settings.py::test_settings_appearance_reversible`);
- exact steps through Settings/waysem, expected vs actual result, and
  independent oracle/journal evidence;
- whether the limitation is an app/Core bug or a `WAYSEM_GAP` (the tree did
  not publish a control/dialog/state), with a screenshot reason if one was
  needed.

Reference this document as the enablement recipe and `tests/settings_qa/`
(or the relevant waysem suite) as the repeatable test method.
