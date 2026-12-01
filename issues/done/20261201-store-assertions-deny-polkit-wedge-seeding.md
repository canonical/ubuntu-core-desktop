# Store assertions for local --snap inputs deny polkit and wedge seed

## Impact / Priority

Priority: High. A plain dev image build (`./go-build gnome`, i.e. the
normal local-input path) no longer boots: first-boot seeding fails at
`accountsservice` and the system sits forever in
`snapd.seeded.service/start running (... / no limit)`. No getty, no
GDM, no sshd — the only symptom visible to the user is an image that
never comes up (a reboot gives the same result, hence "boot-loops").
Any release image that resolves the same store revisions is affected
identically.

This is not caused by a code change in this repo: it became true
retroactively when the accountsservice/geoclue/gnome-desktop-runtime
names were registered in the Store (2026-11-27) and the matching
CI-built blobs were uploaded as revision 1 (2026-12-01T07:44Z).

## Symptom and evidence (reproduced 2026-12-01)

Serial console shows only systemd job progress, forever:

    [  ***  ] Job snapd.seeded.service/start running (8min 31s / no limit)

sshd is bound but nothing accepts (TCP handshake succeeds, no banner);
every other port is refused. Guest kernel and network are fine (ping
answers), so the hang is in userspace, not the kernel.

Guest journal (boot 1):

    [   55.884834] snapd[2484]: taskrunner.go:304: Change 1 task
      (Mount snap "accountsservice" (1)) failed: installation not
      allowed by "polkit" plug rule of interface "polkit"

`/var/lib/snapd/state.json` agrees:

    change 1 seed | Initialize system state | status: in progress
      task 9 mount-snap Mount snap "accountsservice" (1)
        2026-12-01T15:55:47Z ERROR installation not allowed by
        "polkit" plug rule of interface "polkit"
    change 3 seed | Initialize system state | status: in progress
      task 10 link-snap Make snap "pc-desktop" (x1) available ...
        2026-12-01T15:56:07Z INFO Task set to wait until a system
        restart allows to continue

So there are two stalls: the seed change fails on accountsservice, and
a later seed change is parked waiting for a system restart that never
happens because `snapd.seeded` has not fired and systemd's boot waits
on it.

## Root cause

The image build passes these snaps as local `--snap` inputs, but the
seed's `systems/<date>/assertions/extra-snaps` now carries STORE
assertions for them: an `account` (the publisher), plus
`snap-declaration` + `snap-revision` for `accountsservice`, `geoclue`
and `gnome-desktop-runtime`. ubuntu-image matches the local blobs to
store revisions by digest; the digests are byte-identical:

    local accountsservice_1.snap  sha3-384 2v_wvh4oByH6Mwkq...
      == store rev 1 snap-sha3-384 (2026-12-01T07:44:39Z)
    local geoclue_1.snap          == store rev 1 (07:46:03Z)
    local gnome-desktop-runtime_1.snap == store rev 1 (07:47:15Z)

Once a seed snap is asserted, snapd applies declaration policy to it.
The accountsservice snap declares a `polkit` plug
(`action-prefix: org.freedesktop.accounts`), and snapd's base
declaration for that interface is:

    plugs:
      polkit:
        allow-installation: false
        deny-auto-connection: true

so only the snap-declaration can grant installation. The store
declaration for `accountsservice` has no `plugs:` stanza at all
(it is the bare name-registration declaration), so the plug falls
through to the base declaration and installation is denied. Snaps
already in the seed whose declarations DO list the plug install
fine — e.g. `udisks2`'s declaration lists `polkit:` and mounts
without error.

Unasserted snaps skip these checks entirely (that is why the same
local blobs booted before the names were registered), so registering
and uploading the name is what turned a working build into a
non-booting one.

Not every registered name is affected: `fprintd` is registered but
its local blob's digest does not match any store revision, so it
stays unasserted and is unaffected today. `geoclue` and
`gnome-desktop-runtime` install (their interfaces are
allow-installation by default: `network`, `dbus` app slots,
`systemd-user-control`), but their store declarations are equally
bare, so connection/auto-connection grants and (for accountsservice)
the polkit policy will be missing at runtime once the image boots.

## Fixes

1. Store side (the correct fix for the install failure, but NOT
   sufficient): grant the plugs in the declarations, in this order:
   - `accountsservice`: `plugs: polkit:` (allow-installation) —
     unblocks boot;
   - `gnome-desktop-runtime`: `systemd-user-control` connection
     grant (the gadget auto-connect expects it);
   - `geoclue`: connection grant for its named dbus slot
     (`org.freedesktop.GeoClue2`).
   Declaration interface grants are store-admin actions, requested
   via the forum (category store-requests/privileged-interfaces) —
   see `20261103-publish-core-desktop-snaps-to-the-store.md`, whose
   "expect store declaration grants to be needed per converted snap"
   prediction this confirms. Note that the publisher here is a
   personal account, not a verified Canonical one (same trust gap
   tracked there).
2. LIMIT OF THE DECLARATION ROUTE: the install blocks above are for
   stock interfaces (`polkit`, `dbus`, `systemd-user-control`), which
   the store knows and can grant. The CONNECTION grants these snaps
   also need are a different matter: the fork's own interfaces deny
   by default on Core —

       accountsservice / geoclue (interfaces/builtin/*.go, desktop/26):
         allow-installation: slot-snap-type: [app]
         deny-connection: on-classic: false
         deny-auto-connection: true

   — so an asserted `accountsservice`/`geoclue` needs
   `allow-connection` on a custom interface name the store's snapd
   does not have. If the store cannot express grants for unknown
   interface names (believed to be the case; confirm with the store
   admins), those snaps cannot be store-asserted at all until the
   interfaces are upstreamed. That is the architectural blocker
   behind this bug, not the polkit plug.
3. NOT a workaround: making the affected store names private. Tried
   2026-12-01 and rebuilt: the store still serves the `snap-revision`
   assertion to anonymous clients by digest regardless of snap privacy,
   and the rebuilt image still resolved all three snaps as store
   revision 1 (`seed.manifest`: `accountsservice 1`, `geoclue 1`,
   `gnome-desktop-runtime 1`). Signed assertions are public documents;
   privacy governs discovery/install, not the assertion endpoint
   (`GET /v2/assertions/snap-revision/<sha3-384>` returned HTTP 200 for
   both private snaps).
   Deleting is also not available: snap names are permanent, publishers
   cannot delete revisions, and closing channels does not help — the
   digest lookup ignores channels (revision 1 is unreleased and is still
   resolved). Only a store admin deleting the revision would remove the
   assertion, and the next upload would re-arm it.
4. Implemented workaround (build.sh + tools/unassert-store-snaps.py):
   after ubuntu-image, detect local `--snap` inputs that `seed.manifest`
   records with a store revision, then rewrite those snaps' entries in
   `systems/<label>/options.yaml` from `id:` + `channel:` to
   `unasserted: <seed file>`. snapd's seed reader then takes the
   unasserted branch (seed/seed20.go lookupSnap: local file, revision
   x1) and skips declaration policy, so the image boots independently of
   store state. Verified booting to GDM on 2026-12-01.
   IMPORTANT: do not also delete those snaps' `snap-declaration` /
   `snap-revision` blocks from `assertions/extra-snaps`. Tried and
   bisected the same day: the seed then fails to load in the initramfs
   (`snap-initramfs-mounts.service` exits 1, emergency mode) even when
   options.yaml is consistent. The leftover declarations are harmless —
   the options.yaml entry alone decides assertedness.
   The seed partition is edited through mtools (vfat): no root, no loop
   mount, same path on CI (both image workflows already install mtools).
   `--allow-store-asserted-snaps` keeps the store assertions instead.
   Verified end-to-end 2026-12-01 on a plain `go-build gnome` image:
   build reports "unasserted in seed: accountsservice, geoclue,
   gnome-desktop-runtime", and the booted system shows
   `snap list` at revisions x1/x1/x1, seed change Done, `snapd.seeded`
   active, system state "running", zero "installation not allowed"
   lines, and snap.accountsservice.accounts-daemon active.
5. Upstream: ubuntu-image/snapd should offer a way to keep local
   `--snap` inputs unasserted. Today `image.deriveInfoForLocalSnaps`
   -> `seedwriter.DeriveSideInfo` matches by sha3-384 digest
   unconditionally and only tolerates a NotFound lookup, so a local
   build's behaviour depends on unrelated store state.



## Diagnostic method used

No root and no login needed: the image file's partitions can be read
directly. `fdisk -l pc.img` gives the ubuntu-data partition offset;
`dd if=pc.img of=data.img bs=1M iflag=skip_bytes,count_bytes
skip=<offset> count=<size> conv=sparse` extracts it; `debugfs -R
"rdump /system-data/var/log/journal <dir>" data.img` and
`debugfs -R "dump /system-data/var/lib/snapd/state.json <file>"
data.img` then yield the guest journal (`journalctl -D <dir>`) and
snapd state while the VM is hung. The seed partition (vfat, label
`ubuntu-seed`) is readable the same way with `mdir`/`mcopy`, and the
extra-snap assertions are in `systems/<date>/assertions/extra-snaps`.

## References

- `20261103-publish-core-desktop-snaps-to-the-store.md` (conversion
  tracker; declaration-grant gate)
- `20261029-migrate-gadget-connections-to-store-gadget.md`
  (connection-policy discovery for asserted snaps)
- `20261123-accountsservice-snap-gdm3-apparmor-grants.md` (the other
  accountsservice gate, unrelated: autologin write, not install)

## Resolution

Fixed on the build side; no store action needed. build.sh detects local
`--snap` inputs that ubuntu-image resolved to store revisions (via
build/seed.manifest) and rewrites their `systems/<label>/options.yaml`
entries to `unasserted:` with
`tools/unassert-store-snaps.py` (mtools, no root, no loop mount; both
image workflows already install mtools). The declarations in
`assertions/extra-snaps` are deliberately left alone. A plain
`go-build gnome` now builds and boots: revisions x1/x1/x1, seed change
Done, `snapd.seeded` active, zero "installation not allowed" lines, and
accounts-daemon running; also confirmed by the issue owner on a VM
built and run through the normal path.

Also in the same change: ubuntu-image is retried up to three times when
its output shows a transient store failure, because pkgproxy (fronted
via `SNAPPY_FORCE_API_URL`) turns an api.snapcraft.io connection reset
into a fatal 502 during prepare_image. The proxy is kept: it is what
caches the snaps and assertions.

Not fixed, and still the gate for actually publishing these snaps: an
asserted accountsservice/geoclue needs connection grants on the fork's
own interface names, which the store cannot issue. Tracked in
`20261103-publish-core-desktop-snaps-to-the-store.md`.
