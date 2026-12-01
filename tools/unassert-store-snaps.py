#!/usr/bin/env python3
"""Keep local --snap inputs unasserted in a finished Ubuntu Core image.

WHY THIS EXISTS
---------------
ubuntu-image resolves every local snap passed with --snap against the
Store by matching its sha3-384 digest (snapd image.deriveInfoForLocalSnaps
-> seedwriter.DeriveSideInfo -> snapasserts.FetchSnapAssertions). If a
byte-identical revision has ever been uploaded, the seed silently gains
that revision's snap-declaration and snapd applies DECLARATION POLICY to
the snap at first boot. A plug the declaration does not grant then fails
the seed change and the image hangs before multi-user: it never boots.

Marking the Store name private does NOT prevent this: the Store serves
signed assertions by digest to anonymous clients regardless of snap
privacy (verified 2026-12-01). Repacking the snaps to change their
digests works but has to be redone on every Store upload.

This tool repairs the finished seed instead. The seed's snap list
(UC20+ layout, grade: dangerous) is systems/<label>/options.yaml:

    - name: accountsservice
      id: QVXcC4AoE4NPAJTdIN70xzL1GuhGC57r
      channel: latest/stable      <- matched a Store revision

    - name: fprintd
      unasserted: fprintd_1.94.5-4.snap   <- local snap, policy skipped

For each named snap the "id + channel" lines are rewritten to
"unasserted: <seed file>", so snapd takes its unasserted branch
(seed/seed20.go lookupSnap: local file, revision x1, no declaration
policy). That is exactly the seed shape a build had before the upload,
and it is independent of Store state.

DO NOT also delete the snap's assertions from
systems/<label>/assertions/extra-snaps: the seed then fails to load in
the initramfs (snap-initramfs-mounts.service exits 1 and the image drops
to emergency mode), verified 2026-12-01. The leftover declarations are
harmless — the options.yaml entry is what decides assertedness.

The seed partition is read and written through mtools (vfat), so no root
and no loop mount is needed and the same code path works on a CI runner.
The rewrite is verified by reading options.yaml back out of the image.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile


def run(cmd, **kw):
    return subprocess.run(cmd, check=True, text=True, capture_output=True, **kw).stdout


def seed_partition(image):
    """Return the byte offset of the ubuntu-seed partition."""
    for line in run(["sgdisk", "-p", image]).splitlines():
        parts = line.split()
        if len(parts) >= 7 and parts[-1] == "ubuntu-seed":
            return int(parts[1]) * 512
    raise SystemExit(f"no ubuntu-seed partition found in {image}")


class SeedVfat:
    """Thin mtools wrapper; paths are the FAT paths inside the seed."""

    def __init__(self, image, offset):
        self.drive = f"{image}@@{offset}"

    def listdir(self, path):
        out = run(["mdir", "-i", self.drive, "-b", path])
        return [p.strip() for p in out.splitlines() if p.strip()]

    def get(self, path, dest):
        run(["mcopy", "-n", "-o", "-i", self.drive, path, dest])

    def put(self, src, path):
        run(["mcopy", "-n", "-o", "-i", self.drive, src, path])


def find_system_dir(seed):
    labels = [os.path.basename(p.rstrip("/"))
              for p in seed.listdir("::/systems")]
    if len(labels) != 1:
        raise SystemExit(f"expected exactly one seed system dir, found {labels}")
    return f"::/systems/{labels[0]}"


def rewrite_options_yaml(text, targets):
    """targets: {snap name: seed file name}. Returns (new text, changed)."""
    out = []
    changed = []
    current = None
    in_snaps = False
    for line in text.splitlines(keepends=True):
        stripped = line.strip()
        if stripped == "snaps:":
            in_snaps = True
            out.append(line)
            continue
        if in_snaps and stripped.startswith("- "):
            current = None
            key, sep, value = stripped[2:].partition(":")
            if key == "name" and sep:
                current = value.strip()
            out.append(line)
            continue
        if in_snaps and current in targets:
            key, sep, _value = stripped.partition(":")
            if sep and key == "id":
                out.append(f"  unasserted: {targets[current]}\n")
                changed.append(current)
                continue
            if sep and key == "channel":
                continue
        out.append(line)
    return "".join(out), sorted(set(changed))


def main():
    ap = argparse.ArgumentParser(
        description="Rewrite asserted local --snap inputs back to unasserted "
                    "in a built Ubuntu Core image seed.")
    ap.add_argument("image", help="disk image (e.g. build/pc.img)")
    ap.add_argument("snaps", nargs="+", metavar="NAME=FILE",
                    help="snap name and the file name it was seeded as, "
                         "e.g. accountsservice=accountsservice_1.snap")
    ap.add_argument("--dry-run", action="store_true",
                    help="report what would change, do not write")
    args = ap.parse_args()

    targets = {}
    for spec in args.snaps:
        name, sep, fname = spec.partition("=")
        if not sep or not name or not fname:
            raise SystemExit(f"bad NAME=FILE argument: {spec!r}")
        targets[name] = fname

    seed = SeedVfat(args.image, seed_partition(args.image))
    system = find_system_dir(seed)

    # The seed does not necessarily keep the local file's name: ubuntu-image
    # seeds a snap as "<name>_<version>.snap" (unasserted) or
    # "<name>_<revision>.snap" (asserted). Resolve each target against what
    # is actually in systems/<label>/snaps/.
    seeded = {os.path.basename(p.rstrip("/"))
              for p in seed.listdir(f"{system}/snaps")}
    resolved = {}
    for name, wanted in targets.items():
        if wanted in seeded:
            resolved[name] = wanted
            continue
        cands = sorted(f for f in seeded
                       if f == f"{name}.snap" or f.startswith(f"{name}_"))
        if len(cands) != 1:
            raise SystemExit(f"{name}: cannot resolve its seed file (wanted "
                             f"{wanted!r}, candidates {cands})")
        resolved[name] = cands[0]
    targets = resolved

    work = tempfile.mkdtemp(prefix="unassert-snaps.")
    try:
        opts_path = f"{system}/options.yaml"
        local_opts = os.path.join(work, "options.yaml")
        seed.get(opts_path, local_opts)
        with open(local_opts) as f:
            after, changed = rewrite_options_yaml(f.read(), dict(targets))
        if not changed:
            print("nothing to do: none of the named snaps is asserted in "
                  "the seed (options.yaml already marks them unasserted)")
            return 0

        if args.dry_run:
            print("would unassert:", ", ".join(changed))
            return 0

        with open(local_opts, "w") as f:
            f.write(after)
        seed.put(local_opts, opts_path)

        # Verify from the image, not from memory.
        check = os.path.join(work, "options.check.yaml")
        seed.get(opts_path, check)
        with open(check) as f:
            text = f.read()
        problems = []
        for name in changed:
            entry = text.split(f"- name: {name}\n")[1].split("- name: ")[0]
            if "unasserted:" not in entry or "id:" in entry:
                problems.append(name)
        if problems:
            print("ERROR: still asserted after rewrite: " + ", ".join(problems),
                  file=sys.stderr)
            return 1

        print("unasserted in seed:", ", ".join(changed))
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
