#!/bin/bash
#
# Builds an Ubuntu Core Desktop (GNOME or KDE) disk image with
# ubuntu-image.
#
# This script deliberately takes every environment/host-specific value
# (test user, SSH keys, model signing-key assertion, and the snaps that
# make up the image) as a parameter rather than hardcoding them, so it
# can be published without leaking anyone's personal details. See
# usage() below for the full parameter list, or run with --help.
#
# GNOME and KDE share the same overall flow (unsquash/patch the gadget
# and base snaps, inject SSH keys, sign the model, run ubuntu-image);
# the handful of steps that genuinely differ between them (which
# gadget.yaml connections to add, which session-snap interfaces to
# auto-connect at boot, and which display manager/session command to
# configure) live in the desktop_* functions below, selected by --desktop.

set -e

# Probe for the local pkgproxy (see docs/build-tools.md). Used for the
# pre-build warning and to decide whether the preseed wrapper gets
# --pkgproxy.
pkgproxy_reachable() {
    timeout 2 bash -c '</dev/tcp/127.0.0.1/3142' 2>/dev/null
}

# The build's target architecture is selected with --arch (default: the
# build environment's own architecture; see the validation below). Every
# triplet-shaped path baked into the rootfs (the KDE dri/gbm loader
# symlinks, the sddm/plasma libexec and env blocks) derives from the
# TARGET_TRIPLET computed from it after argument parsing, so an amd64
# build and a native arm64 build share this code. The serial console
# port and the model JSON defaults are arch-aware for the same reason;
# the model JSONs live next to this script (per-arch "architecture"
# field), the pre-signed CI copies under ci/.

usage() {
    cat <<'EOF'
Usage: build.sh --desktop gnome|kde --model-account-key <path> [options]

Snap inputs are taken from the snaps/ cache by default: build.sh calls
build-snaps.sh, which builds any component you have cloned into
local-sources/ and downloads the rest from their desktop-26-latest
releases, then fills in any snap path you did not pass yourself. Pass
--no-build-snaps to require every snap path explicitly instead (the CI
image workflows pass all of them).

Builds <build-dir>/pc.img (an Ubuntu Core Desktop disk image) using
ubuntu-image. The default build directory is "build". If --user is
given, that login account is pre-provisioned at build time: it is
seeded directly into the image's extrausers DB (no cloud-init, no seed
ISO), so the account exists from the first boot. build/pc.img.nouser
is always dropped, so boot scripts know not to attach any seed ISO.

Required:
  --desktop gnome|kde         Which desktop session this image is for.
                              Selects the session snap's interface
                              auto-connections and the --autologin
                              session command; everything else is
                              identical between the two. (kde is amd64
                              only: the KDE snap set has no arm64
                              builds.)
  --arch amd64|arm64          Target architecture. Defaults to the
                              build environment's own architecture
                              (native builds; an arm64 image build
                              runs on an arm64 host/CI runner).
                              Selects the model JSON default, the
                              target multiarch triplet and the serial
                              console port (ttyS0 / ttyAMA0).
  --model-account-key <path>  Account-key assertion for the key that
                              signed the model (see --model). Needed so
                              ubuntu-image can validate the model's
                              signing chain. If you don't have one, you
                              can fetch the account-key assertion that
                              matches your model's "sign-key-sha3-384"
                              header with, e.g.:
                                snap known --remote account-key \
                                  public-key-sha3-384=<sign-key-sha3-384>

Optional:
  --snaps-dir <dir>           Where the prebuilt snaps are cached
                              (default: snaps). Any snap path not
                              passed on the command line is filled in
                              from here, after build-snaps.sh has
                              built or downloaded whatever is missing.
  --upstream <target>         Build the GNOME component snaps from their
                              desktop/upstream-stable branches using
                              tools/gnome-upstream-resolve.py (only
                              'stable' is supported, and only with
                              --desktop gnome). Unless overridden, uses
                              snaps/upstream-stable and
                              build-upstream-stable.
  --no-build-snaps            Do not populate the snap cache and do not
                              fill in defaults: every snap path must be
                              passed explicitly (the CI image workflows
                              do this).
  --no-pkgproxy               Skip the pkgproxy (localhost:3142)
                              reachability probe and its warning about
                              re-downloading the store snaps from the
                              model on every build.
  --base-snap <path>          Core base snap to customize (default:
                              <snaps-dir>/core26-desktop-variant.snap,
                              the desktop variant from
                              core-base-desktop's build-snap-variant
                              workflow).
  --gadget-snap <path>        Gadget snap to customize (default:
                              <snaps-dir>/pc-desktop.snap).
  --snapd-snap <path>         snapd snap, included in the image
                              unmodified (default:
                              <snaps-dir>/snapd.snap).
  --network-manager-snap <path>
                              Use this network-manager snap instead of the
                              store one (a locally built snap, for testing a
                              change before it is released). The gadget then
                              connects it by snap name. Defaults to
                              <snaps-dir>/network-manager.snap when that
                              exists.
  --snap <path>               Extra snap to include in the image
                              unmodified. Repeatable, e.g.:
                                --snap ubuntu-desktop-session.snap \
                                --snap ubuntu-desktop-init.snap
  --model <path>              Model assertion JSON to sign and build
                              from (default:
                              ubuntu-core-desktop-26-amd64-dangerous.json
                              for --desktop gnome --arch amd64,
                              ubuntu-core-desktop-26-arm64-amd64-dangerous.json
                              for --desktop gnome --arch arm64,
                              ubuntu-core-desktop-kde-26-amd64-dangerous.json
                              for --desktop kde)
  --user <name>                Configure a NOPASSWD-sudo login account
                              of this name inside the image (sudoers.d
                              entry), distinct from whatever account is
                              running this script. <name> must be a
                              POSIX login name (lowercase letter or
                              underscore first, then lowercase letters,
                              digits, underscores or hyphens; 1-32
                              characters) not colliding with any
                              account, uid/gid 1000 or subuid/subgid
                              range already in the image. The account is
                              pre-provisioned at build time: seeded
                              (with --password and
                              --ssh-authorized-keys, if given) directly
                              into the image's /var/lib/extrausers DB,
                              so it exists from the first boot and
                              GDM's initial-setup wizard is disabled.
                              Requires --password. Without this flag
                              no login account is configured and the
                              first-boot wizard creates one instead
                              (this is the default).
  --ssh-authorized-keys <path> File of SSH public keys (one per line)
                              to install into root's authorized_keys in
                              the image, and (if --user is also given)
                              into --user's (staged under /etc/ssh,
                              installed into the home by a first-boot
                              oneshot, since /home is not factory-
                              seedable). Without this flag, neither has
                              authorized_keys (password login only).
  --root-password <password>  Root's login password, baked into the
                              image (as a SHA-512 crypt hash, piped
                              through openssl passwd and validated).
                              Without this flag,
                              root's password stays locked (as the
                              base snap ships it), so no password
                              ends up hardcoded or defaulted. Does
                              not require --user.
  --password <password>       --user's login password, seeded into the
                              image's extrausers shadow as a validated
                              SHA-512 crypt hash (piped through
                              openssl passwd) -- see
                              --user above. Must be given together
                              with --user.
  --ssh-host-key <path>       Private ed25519 key (with matching
                              <path>.pub) baked into the image as its
                              persistent SSH host key, so rebuilt/
                              reflashed VMs keep the same SSH identity
                              instead of a new one every build. Keep
                              this outside the build tree (e.g. under a
                              gitignored dev/ dir) so it survives a
                              `rm -rf build`. Generate one once with:
                                ssh-keygen -t ed25519 -N '' \
                                  -f dev/ssh_host_ed25519_key
                              Without this flag no host key is baked
                              in; the image generates fresh host keys
                              on first boot (sshd-keygen.service), so
                              each build gets a new SSH identity.
  --autologin                 Bake in display-manager autologin for
                              --user (which becomes required). Without
                              this, the login prompt is used.
  --waysem                    Build a waysem-instrumented TEST image (see
                              docs/waysem-testing.md): adds
                              experimental.waysem-instrumentation=true to
                              the gadget's system defaults so the switch in
                              the waysem snapd fork is on from first boot,
                              and includes the waysem snap. Requires the
                              instrumented snapd snap and the waysem snap
                              (defaults: snaps/waysem-snapd.snap and
                              snaps/waysem.snap; build them with
                              tools/waysem-build-inputs.sh). Test-only and
                              off by default.
  --waysem-snap <path>        The waysem snap to include (default:
                              snaps/waysem.snap, else the newest
                              waysem_*.snap under ../waysem/snap/build).
                              Requires --waysem.
  --waysem-snapd-snap <path>  The instrumented snapd snap (default:
                              snaps/waysem-snapd.snap, else --snapd-snap if
                              it carries the waysem switch). Requires
                              --waysem and cannot be combined with
                              --snapd-snap.
  --waysem-app <name>         Snap name (repeatable) whose declared
                              desktop/wayland/x11 plugs are connected to
                              the session snap at seeding. Requires --waysem;
                              pass the snap with --snap. See
                              docs/waysem-testing.md.
  --kde-session-snap <path>   KDE session snap supplying SDDM and its
                              greeter runtime (default:
                              <snaps-dir>/plasma-desktop-session.snap).
  --kde-plasma-snap <path>    KDE plasma content snap supplying the
                              screen-locker PAM service files (default:
                              <snaps-dir>/plasma-core-desktop.snap).
  --build-dir <name|path>     Output directory: a simple name under
                              the project root (default: build), or an
                              absolute path (the arm64 CI builds in a
                              /mnt workspace); recreated on each build.
  --image-size <size>         Total pc.img size passed to ubuntu-image
                              (default: 20G). The image only writes the
                              ubuntu-seed partition --
                              snapd creates ubuntu-boot, ubuntu-save and
                              ubuntu-data on first boot, claiming the
                              rest of the disk -- so this is almost
                              entirely trailing free space. A smaller
                              value trims the image's apparent size
                              (e.g. 7G for a dev image, or a few MB over
                              the gadget's ubuntu-seed declaration for a
                              minimal one); the allocated and compressed
                              artifact size is unchanged either way.
                              Must leave room for the gadget's declared
                              ubuntu-boot (750M), ubuntu-save (32M) and
                              ubuntu-data (1G) after ubuntu-seed on the
                              target disk, unless the target is resized
                              first (installer/bmaptool flows handle
                              that themselves).
  --debug                     Verbose kernel/snapd console logging
                              instead of the quiet default.
  --bake-coredumps            Allow core dumps in the image: install a
                              coredump.conf.d drop-in (Storage=external)
                              and DefaultLimitCORE=infinity so a crashing
                              service or session shell leaves a core in
                              /var/lib/systemd/coredump. Diagnostic only;
                              off by default.
  --allow-store-asserted-snaps
                              Keep the store assertions when a local
                              --snap input is matched to a store revision
                              by digest. Default: rewrite the seed so those
                              snaps stay unasserted, because the store
                              declaration's policy (not this repo) would
                              otherwise decide whether the image boots.
                              See
                              20261201-store-assertions-deny-polkit-wedge-seeding.md.
  --bmap                      Also write pc.img.bmap (bmaptool block map)
                              next to pc.img. bmaptool/bmap installers
                              then transfer only the allocated extents
                              instead of the full apparent size (e.g.
                              ~2.3G of a 4.9G minimal image). Needs
                              bmaptool on the build host.
  --preseed                   Preseed the image (ubuntu-image snap
                              --preseed): run snapd's expensive first-boot
                              work (AppArmor profile compilation, mount
                              units, state database, kernel drivers tree)
                              at build time instead of on the user's first
                              boot. Needs root for the ubuntu-image call
                              (loop mounts, sysfs/securityfs/devtmpfs and
                              chroot) and the pinned builder from
                              tools/preseed-builder (stock ubuntu-image
                              asserts local snaps that match the store by
                              digest, which breaks preseed). Off by
                              default. See
                              20261208-investigate-preseeding-first-boot.md.
  --preseed-sign-key <name>   Key used to sign the preseed assertion
                              (default: the model signing key, i.e.
                              $SNAP_SIGN_KEY or "test"). The key must
                              belong to the model brand: snapd requires
                              its account in the model's preseed-authority
                              (default: the brand account).
  --apparmor-features-dir <dir>
                              Optional AppArmor kernel features directory
                              captured from the target kernel. With
                              --preseed this is captured automatically
                              from the model's kernel snap when omitted
                              (and the kernel revision is pinned to the
                              captured snap). Ignored without --preseed.
  --revision <snap>:<rev>     Pin an asserted snap to a store revision
                              (repeatable). CI uses this for pc-kernel so
                              the target AppArmor features and the seeded
                              kernel are the same revision.
  --seed-size <size>          Override the gadget's ubuntu-seed declaration
                              for this build (e.g. 4000M). ubuntu-seed is
                              the only build-time partition, so its
                              declaration sets the minimum
                              image size; snapd validates the installed
                              partition against it, so it must hold the
                              seed content plus room for a new recovery
                              system (a remodel/essential refresh writes
                              one). Use this to measure that floor; the
                              shipped value belongs in the gadget repo.
  --minimal                   After ubuntu-image, truncate pc.img to its
                              minimal size: only the leading partition
                              written at build time is kept (ubuntu-seed,
                              the GPT backup header is
                              relocated). On first boot snapd creates
                              ubuntu-boot, ubuntu-save and ubuntu-data
                              from the gadget layout, claiming the rest
                              of the disk -- so the minimal image can be
                              dd'd/bmaptool-copied to the start of any
                              sufficiently large drive, or converted to
                              a qcow2 with a larger virtual size for VMs
                              (qemu-img convert + resize). NOTE: a
                              minimal pc.img is NOT directly bootable as
                              a fixed-size dev VM disk: it must be
                              resized first (e.g. qemu-img resize
                              pc.img +15G) so there is room for the
                              first-boot partitions. The default
                              (untruncated) image remains the
                              ready-to-run dev artifact.
  -h, --help                  Show this help and exit.
EOF
}

# Hash a password to the SHA-512 crypt form ($6$salt$hash) with the
# password piped on stdin (-- keeps it out of openssl's argument
# parser: passed as an argument, a value like "-help" was parsed as an
# option, giving exit 0 with an EMPTY hash that would have been baked
# into the image). The output is validated here so a caller can abort
# the build instead of seeding an empty or malformed shadow hash.
hash_password() {
    local hash regex='^\$6\$[A-Za-z0-9./]+\$[A-Za-z0-9./]+$'
    if ! hash="$(printf '%s' "${1}" | openssl passwd -6 -stdin)"; then
        return 1
    fi
    if [[ -z ${hash} || ! ${hash} =~ ${regex} ]]; then
        return 1
    fi
    printf '%s\n' "${hash}"
}

validate_apparmor_features_dir() {
    local dir=$1 aa_dir
    if [[ ! -d ${dir} ]]; then
        echo "ERROR: AppArmor features directory ${dir}: not a directory" >&2
        return 1
    fi
    dir=$(readlink -f "${dir}")
    for aa_dir in caps domain file policy; do
        if [[ ! -d ${dir}/${aa_dir} ]]; then
            echo "ERROR: ${dir} is missing ${aa_dir}/" >&2
            echo "Generate it with tools/kernel-apparmor-features.sh." >&2
            return 1
        fi
    done
    if [[ ! -s ${dir}/domain/version ]]; then
        echo "ERROR: ${dir}/domain/version is empty" >&2
        echo "The features directory was not captured correctly." >&2
        return 1
    fi
    if [[ ! -s ${dir}/caps/mask ]]; then
        echo "ERROR: ${dir}/caps/mask is empty" >&2
        echo "The features directory was not captured correctly." >&2
        return 1
    fi
    printf '%s\n' "${dir}"
}

model_kernel_snap() {
    python3 - "$1" <<'PYEOF'
import json
import sys

path = sys.argv[1]
text = open(path, encoding="utf-8").read()
try:
    model = json.loads(text)
except json.JSONDecodeError:
    # Signed model assertion (YAML-like header/body format).
    snaps = []
    cur = None
    in_snaps = False
    for raw in text.splitlines():
        line = raw.strip()
        if line == "snaps:":
            in_snaps = True
            continue
        if not in_snaps:
            continue
        if line == "-" or line.startswith("- "):
            if cur is not None:
                snaps.append(cur)
            cur = {}
            rest = line[1:].strip()
            if rest and ":" in rest:
                key, value = rest.split(":", 1)
                cur[key.strip()] = value.strip().strip('"').strip("'")
            continue
        if cur is not None and ":" in line:
            key, value = line.split(":", 1)
            cur[key.strip()] = value.strip().strip('"').strip("'")
    if cur is not None:
        snaps.append(cur)
    model = {"snaps": snaps}

for snap in model.get("snaps", []):
    if snap.get("type") == "kernel":
        name = snap.get("name", "")
        if not name:
            break
        channel = snap.get("default-channel") or "latest/stable"
        print(name, channel)
        sys.exit(0)
sys.exit("no kernel snap found in model")
PYEOF
}

generate_apparmor_features() {
    local kernel_info kernel_name kernel_channel kernel_snap kernel_rev
    local pinned_rev="" target_dir="${BUILD_DIR}/apparmor-features"
    local work_dir="${BUILD_DIR}/target-kernel" snap_revision

    kernel_info="$(model_kernel_snap "${model_json}")" || {
        echo "ERROR: cannot find the kernel snap in model ${model_json}" >&2
        return 1
    }
    read -r kernel_name kernel_channel <<< "${kernel_info}"
    if [[ -z ${kernel_name} ]]; then
        echo "ERROR: empty kernel snap name in model ${model_json}" >&2
        return 1
    fi
    case "${kernel_channel}" in
        */*) ;;
        *) kernel_channel="latest/${kernel_channel}" ;;
    esac

    for snap_revision in "${snap_revisions[@]:-}"; do
        [[ -n ${snap_revision} ]] || continue
        if [[ ${snap_revision%%:*} == "${kernel_name}" ]]; then
            pinned_rev="${snap_revision#*:}"
        fi
    done

    rm -rf "${work_dir}" "${target_dir}"
    mkdir -p "${work_dir}"
    if [[ -n ${pinned_rev} ]]; then
        echo "==> downloading ${kernel_name} revision ${pinned_rev} for target AppArmor features"
        env -u LD_PRELOAD -u FAKEROOTKEY snap download "${kernel_name}" \
            --revision="${pinned_rev}" --target-directory="${work_dir}"
    else
        echo "==> downloading ${kernel_name} (${kernel_channel}) for target AppArmor features"
        env -u LD_PRELOAD -u FAKEROOTKEY snap download "${kernel_name}" \
            --channel="${kernel_channel}" --target-directory="${work_dir}"
    fi
    kernel_snap="$(find "${work_dir}" -maxdepth 1 -name '*.snap' -print -quit)"
    if [[ -z ${kernel_snap} ]]; then
        echo "ERROR: ${kernel_name} download produced no .snap in ${work_dir}" >&2
        return 1
    fi
    kernel_rev="$(basename "${kernel_snap}" .snap)"
    kernel_rev="${kernel_rev##*_}"
    if [[ ! ${kernel_rev} =~ ^[0-9]+$ ]]; then
        echo "ERROR: cannot parse ${kernel_name} revision from ${kernel_snap}" >&2
        return 1
    fi
    if [[ -n ${pinned_rev} && ${kernel_rev} != "${pinned_rev}" ]]; then
        echo "ERROR: downloaded ${kernel_name} revision ${kernel_rev}, expected ${pinned_rev}" >&2
        return 1
    fi

    echo "==> capturing target AppArmor features from ${kernel_name} revision ${kernel_rev}"
    env -u LD_PRELOAD -u FAKEROOTKEY "${script_dir}/tools/kernel-apparmor-features.sh" \
        --kernel-snap "${kernel_snap}" \
        --arch "${arch}" \
        --output "${target_dir}"
    rm -rf "${work_dir}"
    apparmor_features_dir="$(validate_apparmor_features_dir "${target_dir}")" || return 1
    if [[ -z ${pinned_rev} ]]; then
        snap_revisions+=("${kernel_name}:${kernel_rev}")
        echo "==> pinned ${kernel_name} to revision ${kernel_rev} for this build"
    fi
    return 0
}

# --- Desktop-specific pieces -----------------------------------------
#
# Everything else in this script is identical between GNOME and KDE.
# The gadget connection functions are selected by --desktop and each is
# called once with the extracted gadget snap's gadget.yaml.

# Patch squashfs-root/meta/gadget.yaml so the session snap's plugs get
# their connections during image seeding. Both desktops use snap-name
# endpoints for locally built snaps without a SnapID, while retaining
# store-ID references for asserted system providers.
gnome_gadget_connections() {
    local gadget_yaml="$1"
    local nm_by_name="${2:-0}"
    local sid=LVkazk0JLrL0ivuHRlv3wp3bK1nAgwtN
    local term_snaps="" s name
    for s in "${extra_snaps[@]:-}"; do
        [[ -n ${s} ]] || continue
        name="$(basename "${s}" .snap)"
        name="${name%%_*}"
        case "${name}" in
            gnome-console|terminator|ptyxis) term_snaps+=" ${name}" ;;
        esac
    done
    if ! grep -q '^connections:' "${gadget_yaml}"; then
        printf '\nconnections:\n' >> "${gadget_yaml}"
    fi
    python3 - "${gadget_yaml}" "${sid}" "${nm_by_name}" "${term_snaps}" <<'PYEOF'
import sys

path, sid, nm_by_name, term_snaps_arg = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
term_snaps = term_snaps_arg.split()
session = "ubuntu-desktop-session"
# A locally built network-manager snap is unasserted, so the store ID
# cannot resolve: connect it by snap name instead.
nm = "network-manager" if nm_by_name == "1" else "RmBXKl6HO6YOC2DE4G2q1JzWImC04EUy"
with open(path, "r", encoding="utf-8") as f:
    lines = f.readlines()

simple_plugs = [
    "account-control", "bluetooth-control", "desktop-launch",
    "desktop-legacy", "fuse-device",
    "hardware-observe", "home", "hostname-control", "locale-control",
    "login-session-control", "login-session-observe", "mount-observe",
    "network-control", "network-observe", "polkit-agent",
    "process-control", "shutdown", "system-observe", "systemd-user-control",
    "time-control", "timeserver-control", "timezone-control",
    "systemd-user-environment",
]

connections = [(f"{session}:{plug}", f"system:{plug}") for plug in simple_plugs]
connections.append((f"{session}:shell-config-files", "system:system-files"))
connections.append((f"{session}:user-dirs-defaults", "system:system-files"))
connections.append((f"{session}:gnome-content-launch", "system:system-files"))
connections.append((f"{session}:gdm-session-control", "system:gdm-session-control"))
connections.extend([
    (f"{session}:network-manager", f"{nm}:service"),
    # VPN credential directory (gnome-control-center -> NetworkManager):
    # the session snap exports $SNAP_COMMON/vpn-creds through its
    # vpn-creds content slot and the network-manager snap's existing
    # vpn-creds plug consumes it. libnm writes the certificates
    # extracted from an imported .ovpn to NM_CERT_PATH, which the
    # Settings launcher points into that directory, and NetworkManager
    # reads them from the provider's path (the content interface adds
    # the read rule for it).
    (f"{nm}:vpn-creds", f"{session}:vpn-creds"),
    (f"{session}:bluez", "JmzJi9kQvHUWddZ32PDJpBRXUpGRxvNS:service"),
    # UDisks2/UPower moved out of the core base into their own provider
    # snaps (Stage 3B); the session monitor is a client of the provider's
    # standard interface slot instead of the implicit system slot.
    (f"{session}:udisks2", "udisks2:udisks2"),
    ("udisks2:polkit", "system:polkit"),
    ("udisks2:udisks2-client", "udisks2:udisks2"),
    ("udisks2:hardware-observe", "system:hardware-observe"),
    ("udisks2:mount-observe", "system:mount-observe"),
    ("udisks2:block-devices", "system:block-devices"),
    # UPower provider snap: the session's upower-observe plug (gsd-power)
    # connects to the provider's upower-observe slot; upowerd itself
    # needs hardware observation and BlueZ for battery reporting.
    (f"{session}:upower-observe", "upower:upower"),
    ("upower:hardware-observe", "system:hardware-observe"),
    ("upower:bluez", "JmzJi9kQvHUWddZ32PDJpBRXUpGRxvNS:service"),
    ("upower:upower-client", "upower:upower"),
    # AccountsService provider snap: the session's accountsservice plug
    # (gnome-shell, gsd apps) connects to the provider's slot; the
    # daemon's polkit plug delivers its action XML on connection.
    (f"{session}:accountsservice", "accountsservice:accountsservice"),
    ("accountsservice:polkit", "system:polkit"),
    # fprintd provider snap: the session's fprintd plug (gnome-shell
    # fingerprint probe/verification in the greeter and lock screen,
    # gnome-control-center enrollment UI) connects to the provider's
    # slot; the daemon's polkit plug authorizes its privileged
    # operations (the action XML itself is baked into the variant).
    (f"{session}:fprintd", "fprintd:fprintd"),
    ("fprintd:polkit", "system:polkit"),
    # the snap's own CLI clients (fprintd-list/enroll/verify/delete);
    # deny-auto-connection on the slot blocks the same-snap auto-connect,
    # so this rides the gadget like every other connection
    ("fprintd:fprintd-client", "fprintd:fprintd"),
    # bolt provider snap: the session's bolt plug (gnome-shell's
    # thunderbolt status agent/notifications, gnome-control-center's
    # Thunderbolt panel) connects to the provider's slot; the daemon's
    # polkit plug delivers its action XML on connection (also baked in
    # the variant; polkitd tolerates the duplicate).
    (f"{session}:bolt", "bolt:bolt"),
    ("bolt:polkit", "system:polkit"),
    # the snap's own CLI client (boltctl); same deny-auto-connection
    # reasoning as fprintd's
    ("bolt:bolt-client", "bolt:bolt"),
    # geoclue provider snap: the session's geoclue plug (gnome-shell's
    # location indicator and its agent, gsd-datetime's timezone
    # lookup) connects to the provider's slot; the daemon needs plain
    # network access for the location data sources, plus avahi-observe
    # for the D-Bus service browsing libavahi-client does for the
    # network-NMEA source (the avahi snap's connected-slot rules admit
    # only peers holding that plug).
    (f"{session}:geoclue", "geoclue:geoclue"),
    ("geoclue:network", "system:network"),
    ("geoclue:avahi-observe", "dVK2PZeOLKA7vf1WPCap9F8luxTk9Oll:avahi-observe"),
    # colord provider snap: the session's colord plug (gnome-shell,
    # gsd-color, colord-session, gnome-control-center) connects to the
    # provider's slot; the daemon needs hardware observation, raw USB
    # for colorimeters, and polkit for its action XML. The session's
    # colord-icc-profiles content plug mounts the provider's exported
    # ICC profiles directory (bound at /var/lib/colord/icc by the
    # session layout), and the snap's own colormgr CLI connects through
    # colord-client.
    (f"{session}:colord", "colord:colord"),
    (f"{session}:colord-icc-profiles", "colord:colord-icc-profiles"),
    ("colord:colord-client", "colord:colord"),
    ("colord:hardware-observe", "system:hardware-observe"),
    ("colord:raw-usb", "system:raw-usb"),
    ("colord:polkit", "system:polkit"),
    ("colord:home", "system:home"),
    # OpenPrinting CUPS provider snap: cupsd is the print scheduler and
    # cups-browsed/ippeveprinter advertise printers over DNS-SD.
    #   session:cups-control -> cups:cups-control
    #     the session clients (gnome-control-center, gsd-print-
    #     notifications, GTK/Qt print backends) reach the cupsd socket.
    #   gnome-desktop-runtime:cups-control -> cups:cups-control
    #     the cups-pk-helper mechanism daemon in the runtime administers
    #     queues through the snap-level cups-control plug.
    #   gnome-desktop-runtime:polkit -> system:polkit
    #     delivers the helper's polkit action XML and authorizes its
    #     CheckAuthorization calls.
    #   cups:avahi-control -> avahi:avahi-control
    #     DNS-SD printer discovery (without it cupsd cannot publish or
    #     browse services, so the panel shows no network printers).
    #   cups:raw-usb / cups:network / cups:network-bind
    #     cupsd's own access to USB printers, IPP/network printers, and
    #     its listening socket.
    # The cups snap's own CLI apps (lp, lpstat, lpadmin, lpinfo) plug
    # cups-host, but its store snap-declaration allows that plug only
    # on a core slot, so it cannot be connected to the cups snap's own
    # app slot on Core; they use the snap's network plug instead.
    (f"{session}:cups-control",
     "m1eQacDdXCthEwWQrESei3Zao3d5gfJF:cups-control"),
    ("cups:avahi-control", "dVK2PZeOLKA7vf1WPCap9F8luxTk9Oll:avahi-control"),
    ("gnome-desktop-runtime:cups-control",
     "m1eQacDdXCthEwWQrESei3Zao3d5gfJF:cups-control"),
    ("gnome-desktop-runtime:polkit", "system:polkit"),
    # cups-pk-helper (libcups) needs the runtime's snap-level network
    # plug for IPP service hostname resolution and inet sockets.
    ("gnome-desktop-runtime:network", "system:network"),
    ("cups:raw-usb", "system:raw-usb"),
    ("cups:network", "system:network"),
    ("cups:network-bind", "system:network-bind"),
    # The session's avahi-observe plug: gnome-control-center and
    # gsd-print-notifications (via libcups) probe org.freedesktop.Avahi
    # for DNS-SD printer discovery; the avahi snap provides the
    # avahi-observe slot.
    (f"{session}:avahi-observe",
     "dVK2PZeOLKA7vf1WPCap9F8luxTk9Oll:avahi-observe"),
    # snap-store provides org.freedesktop.PackageKit on the session bus
    # (store id gjf3IPXoRiipCu9K0kVu52f0H56fIksg, slot
    # packagekit-session; its snap-declaration allows connection for
    # that name). The Printers panel uses it for
    # org.freedesktop.PackageKit.Modify.InstallPrinterDrivers.
    (f"{session}:packagekit-session",
     "gjf3IPXoRiipCu9K0kVu52f0H56fIksg:packagekit-session"),
    # Accessibility provider snap: the image's ONE org.a11y.Bus
    # activation source (assert_single_a11y_bus_provider). dbus slots
    # are deny-auto-connection in the base declaration, so every edge
    # below is required -- the same-snap reader->bus consent too (the
    # fprintd:fprintd-client entry above is the same shape).
    #   session:dbus-a11y-bus-client -> a11y:dbus-a11y
    #     consent edge for the confined shell's GetAddress (T16 gate-1:
    #     a dbus slot's receive policy is scoped to connected plugs).
    #   a11y:wayland-client -> session:wayland
    #     the reader needs the session's relocated wayland socket (T16:
    #     Gdk keymap init dies without it).
    #   a11y:audio-playback -> pipewire:audio-playback
    #     speech-dispatcher's synthesis output.
    #   a11y:desktop-legacy -> system:desktop-legacy
    #     the stock at-spi client recipe (T19 policy) for the reader.
    (f"{session}:dbus-a11y-bus-client", "ubuntu-desktop-a11y:dbus-a11y"),
    ("ubuntu-desktop-a11y:a11y-bus-client", "ubuntu-desktop-a11y:dbus-a11y"),
    # T30 item 1: the reader role - the a11y snap's own orca app plugs
    # the provider interface through the locally named "reader" plug;
    # same-snap connection (the base declaration is deny-auto-connection,
    # so this must be wired like the cross-snap edges, not left implicit)
    ("ubuntu-desktop-a11y:reader", "ubuntu-desktop-a11y:accessibility-provider"),
    ("ubuntu-desktop-a11y:wayland-client", f"{session}:wayland"),
    # T26 gap (a): the wizard's Xwayland serves an ABSTRACT X11 socket
    # (gdm display :1024); GDK connects to the abstract transport first
    # and the orca profile denied it (T25 gate-4 AVC, verbatim in the
    # snapcraft plug comment) -> the display came up None and orca
    # crashed at keymap init. The x11 interface carries the abstract-
    # addr grant; the slot is the session snap's.
    ("ubuntu-desktop-a11y:x11", f"{session}:x11"),
    ("ubuntu-desktop-a11y:audio-playback", "pipewire:audio-playback"),
    ("ubuntu-desktop-a11y:desktop-legacy", "system:desktop-legacy"),
    # First-boot wizard backend (provd, Phase B confinement): the
    # accountsservice client plug goes to the provider snap, gdm and the
    # control plugs to the implicit core slots, dbus-dconf makes the
    # wizard a connected dconf peer of the session snap's dconf-service
    # (the Phase A unconfined-sender commit denial), and provd-run grants
    # the gRPC socket directory under /run via the implicit core
    # system-files slot.
    ("provd:accountsservice", "accountsservice:accountsservice"),
    ("provd:gdm", "system:gdm"),
    ("provd:hostname-control", "system:hostname-control"),
    ("provd:locale-control", "system:locale-control"),
    ("provd:timezone-control", "system:timezone-control"),
    # Phase 2 (non-US FDE unlock): after SetX11Keyboard, provd asks snapd
    # to store the selected XKB layout in the early boot kernel command
    # line and waits for the resealed update-gadget-cmdline change, so the
    # initrd unlock prompt does not fall back to the US layout. The
    # endpoint is only reachable over /run/snapd-snap.socket by a snap
    # that plugs this interface; the implicit core snap provides the slot.
    ("provd:snap-early-boot-xkb-control",
     "system:snap-early-boot-xkb-control"),
    ("provd:dbus-dconf", f"{session}:dbus-dconf"),
    # The session's own dconf client edge. The plug is deliberately
    # named "gsettings": GLib runs `snapctl is-connected gsettings` to
    # decide between the dconf and the per-snap keyfile GSettings
    # backend, and without a connected plug with that literal name the
    # confined gnome-shell never sees org.gnome.desktop.input-sources
    # (the wizard's layout selection is written to dconf by provd and
    # silently ignored -> built-in "us" keymap). The interface is the
    # session's ca.desrt.dconf dbus slot, so this also supplies the
    # AppArmor send/receive grant for the shell. Same-snap connections
    # need the explicit two-sided form (see the fprintd/bolt client
    # entries above).
    (f"{session}:gsettings", f"{session}:dbus-dconf"),
    ("provd:provd-run", "system:system-files"),
    # T26 gap (c): the wizard->user accessibility handover - provd
    # records the wizard session's a11y prefs + the created username
    # under /etc/dconf at CreateUser; the base's static
    # ucd-a11y-handover user unit applies them at the target user's
    # first login. The write grant is provd's a11y-handover system-files
    # plug (literal /etc/dconf) against the implicit core slot.
    ("provd:a11y-handover", "system:system-files"),
    # provd self-binds its gRPC unix socket: the seccomp listen(2)
    # grant comes from the standard network-bind server-socket interface
    # (implicit core slot).
    ("provd:network-bind", "system:network-bind"),
    (f"{session}:dbus-portal-desktop",
     f"{session}:dbus-freedesktop-portal-desktop"),
    (f"{session}:dbus-portal-documents",
     f"{session}:dbus-freedesktop-portal-documents"),
    (f"{session}:dbus-portal-tracker",
     f"{session}:dbus-freedesktop-portal-tracker"),
    (f"{session}:dbus-portal-impl-gnome",
     f"{session}:dbus-freedesktop-impl-portal-gnome"),
    (f"{session}:dbus-gnome-shell-screenshot-client",
     f"{session}:dbus-gnome-shell-screenshot"),
    (f"{session}:dbus-gnome-shell-screencast-client",
     f"{session}:dbus-gnome-shell-screencast"),
    (f"{session}:dbus-gnome-mutter-screencast-client",
     f"{session}:dbus-gnome-mutter-screencast"),
    # Nautilus 51 serves the GNOME FileChooser portal backend; the
    # confined portal frontend needs the explicit same-snap client edge
    # to org.gnome.Nautilus (the dbus interface denies auto-connection).
    (f"{session}:dbus-gnome-nautilus-client",
     f"{session}:dbus-gnome-nautilus"),
    (f"{session}:dbus-portal-impl-gtk",
     f"{session}:dbus-freedesktop-impl-portal-gtk"),
    (f"{session}:dbus-portal-permission-store",
     f"{session}:dbus-freedesktop-impl-portal-permission-store"),
    (f"{session}:dbus-portal-secret",
     f"{session}:dbus-freedesktop-impl-portal-secret"),
    (f"{session}:gnome-desktop-runtime",
     "gnome-desktop-runtime:gnome-desktop-runtime"),
    (f"{session}:pipewire", "pipewire:pipewire"),
    (f"{session}:audio-playback", "pipewire:audio-playback"),
    # PipeWire/WirePlumber's own standard plugs: bluez for Bluetooth
    # audio (A2DP/HSP), the observe plugs for hardware/system info
    # (DMI quirks, /proc/1 checks), media-control for MPRIS, and
    # upower-observe for WirePlumber's battery reporting. Unconnected,
    # WirePlumber logs AccessDenied for bluez5 GetManagedObjects and
    # UPower. (WirePlumber's snapd permission-prompting socket connect
    # is a separate snapd-interface question and is not fixed here.)
    ("pipewire:bluez", "JmzJi9kQvHUWddZ32PDJpBRXUpGRxvNS:service"),
    ("pipewire:hardware-observe", "system:hardware-observe"),
    ("pipewire:system-observe", "system:system-observe"),
    ("pipewire:media-control", "system:media-control"),
    ("pipewire:upower-observe", "upower:upower"),
    ("pipewire:dbus-portal-desktop",
     f"{session}:dbus-freedesktop-portal-desktop"),
    ("pipewire:dbus-portal-permission-store",
     f"{session}:dbus-freedesktop-impl-portal-permission-store"),
    ("gnome-desktop-runtime:hardware-observe", "system:hardware-observe"),
    ("gnome-desktop-runtime:systemd-user-control",
     "system:systemd-user-control"),
    (f"{sid}:systemd-user-control", "system:systemd-user-control"),
    (f"{session}:session-environment-broker-client",
     f"{session}:session-environment-broker-api"),
    ("snap-store:desktop", f"{session}:desktop"),
    ("snap-store:wayland", f"{session}:wayland"),
    # No snap-store:x11: App Center is a Wayland client, and with x11
    # connected a stray X probe (Mesa's Vulkan device-select layer on
    # the Zink fallback) starts Xwayland, whose IBus --xim restart
    # kills the session's IBus daemon. See gdm-graphical-session.md.
    ("firefox:desktop", f"{session}:desktop"),
    ("firefox:wayland", f"{session}:wayland"),
    ("firefox:x11", f"{session}:x11"),
    (f"{session}:wayland-client", f"{session}:wayland"),
    (f"{session}:dot-hidden", "snapd:personal-files"),
    (f"{session}:pictures-directory", "snapd:personal-files"),
    (f"{session}:dot-local-share-keyrings", "snapd:personal-files"),
    (f"{session}:dot-local-share-nautilus", "snapd:personal-files"),
    (f"{session}:dot-local-share-gvfs-metadata", "snapd:personal-files"),
    (f"{session}:dot-local-share-trash", "snapd:personal-files"),
    (f"{session}:dot-local-share-applications", "snapd:personal-files"),
    (f"{session}:dot-local-share-xdg-desktop-portal",
     "snapd:personal-files"),
    (f"{session}:shell-session-locale-files", "snapd:personal-files"),
    (f"{session}:shell-startup-files", "snapd:personal-files"),
    # IBus session integration: the confined daemon's flat address file and
    # private socket live under the real home (ibus-address/ibus-cache plugs
    # on gnome-shell); GTK's IBus module comes from the gnome-46 provider.
    (f"{session}:ibus-address", "snapd:personal-files"),
    (f"{session}:ibus-cache", "snapd:personal-files"),
    (f"{session}:gnome-46-2404", "gnome-46-2404:gnome-46-2404"),
    # Offline Distrobox/rootless Podman CLI environment. distrobox is a
    # local, unasserted --snap input (no store ID), so both endpoints use
    # snap names. opengl/wayland/x11/audio-playback are not declared by
    # the current distrobox snap yet; snapd safely ignores gadget
    # connections whose plug/slot is missing, so these resolve once the
    # snap declares them for future terminal/app use. audio-record stays
    # intentionally disconnected.
    ("distrobox:rootless-container", "system:rootless-container"),
    ("distrobox:home", "system:home"),
    ("distrobox:network", "system:network"),
    ("distrobox:network-bind", "system:network-bind"),
    ("distrobox:opengl", "system:opengl"),
    ("distrobox:wayland", f"{session}:wayland"),
    ("distrobox:x11", f"{session}:x11"),
    ("distrobox:audio-playback", "pipewire:audio-playback"),
    # Offline toolbox OCI image content snap (read-only $SNAP/seed).
    ("distrobox:ubuntu-toolbox-seed",
     "ubuntu-toolbox-seed:ubuntu-toolbox-seed"),
])
for terminal_snap in term_snaps:
    connections.extend([
        (f"{terminal_snap}:toolbox", "distrobox:toolbox"),
        (f"{terminal_snap}:desktop", f"{session}:desktop"),
        (f"{terminal_snap}:desktop-legacy", "system:desktop-legacy"),
        (f"{terminal_snap}:opengl", "system:opengl"),
        (f"{terminal_snap}:wayland", f"{session}:wayland"),
        (f"{terminal_snap}:x11", f"{session}:x11"),
        (f"{terminal_snap}:home", "system:home"),
        (f"{terminal_snap}:network", "system:network"),
        (f"{terminal_snap}:process-control", "system:process-control"),
        (f"{terminal_snap}:system-observe", "system:system-observe"),
        # gnome-console reads/writes ~/.bashrc, ~/.bash_aliases and
        # ~/.bash_history through its personal-files plug. The other
        # terminal snaps do not declare this plug, so snapd ignores the
        # entry for them.
        (f"{terminal_snap}:dot-files", "snapd:personal-files"),
        # The terminal snaps are local/unasserted, so their content
        # plugs cannot rely on store-declaration auto-connection.
        (f"{terminal_snap}:gnome-core26", "gnome-core26:gnome-core26"),
        (f"{terminal_snap}:gpu-2604", "mesa-2604:gpu-2604"),
        (f"{terminal_snap}:gtk-3-themes", "gtk-common-themes:gtk-3-themes"),
        (f"{terminal_snap}:icon-themes", "gtk-common-themes:icon-themes"),
        (f"{terminal_snap}:sound-themes", "gtk-common-themes:sound-themes"),
    ])
connections.extend([
    # Thin terminal MVP: the session snap's gnome-terminal-server app runs
    # distrobox's toolbox-shell client for the default terminal profile.
    # Both snaps are local/unasserted, so use snap-name endpoints; the
    # session plug is referenced only by gnome-terminal-server.
    (f"{session}:toolbox", "distrobox:toolbox"),
    # admin-console escape hatch: the terminal server runs the host
    # admin-console script, which needs /usr/bin/ssh and ssh config/key
    # reads. The session's ssh-keys plug is scoped to gnome-terminal-server.
    (f"{session}:ssh-keys", "system:ssh-keys"),
])

if nm_by_name == "1":
    # A locally built network-manager snap is unasserted, so none of its
    # own plugs auto-connect (the store declaration is what grants them
    # for the published snap): NetworkManager would come up unable to
    # configure devices or to write its netplan configuration. Wire the
    # ones that have an implicit system slot here.
    for plug in ("firewall-control", "hardware-observe",
                 "login-session-observe", "network-control",
                 "network-observe", "network-setup-control",
                 "network-setup-observe", "ppp"):
        connections.append((f"network-manager:{plug}", f"system:{plug}"))
    # The store declaration lets the snap's own nmcli plug connect to its
    # service slot; an unasserted build needs the gadget to do it.
    connections.append((f"{nm}:nmcli", f"{nm}:service"))

header = next(i for i, line in enumerate(lines) if line.strip() == "connections:")
end = next((i for i in range(header + 1, len(lines))
            if lines[i].strip() and not lines[i][0].isspace()
            and not lines[i].lstrip().startswith("#")), len(lines))
block = lines[header + 1:end]

def has_connection(plug, slot):
    for i, line in enumerate(block):
        if line.strip() != f"- plug: {plug}":
            continue
        for following in block[i + 1:]:
            if following.strip() and not following.startswith("    "):
                break
            if following.strip() == f"slot: {slot}":
                return True
    return False

new_lines = []
for plug, slot in connections:
    if not has_connection(plug, slot):
        new_lines.extend([f"  - plug: {plug}\n", f"    slot: {slot}\n"])

lines[header + 1:header + 1] = new_lines
with open(path, "w", encoding="utf-8") as f:
    f.writelines(lines)
PYEOF
}

# Plugs declared by a squashfs snap, one per line: both the top-level
# mapping and the per-app lists (most store GTK4 apps declare wayland/x11
# only under apps.<app>.plugs).
snap_plugs() {
    unsquashfs -cat "$1" meta/snap.yaml 2>/dev/null |
        awk '/^[ ]*plugs:[ ]*$/ {pind = index($0, "plugs") - 1; f = 1; next}
             f {
                 if ($0 ~ /^[ ]*$/) next
                 ind = index($0, substr($0, match($0, /[^ ]/), 1)) - 1
                 if ($0 ~ /^[ ]*- /) {
                     n = $0; sub(/^[ ]*- /, "", n); sub(/:.*/, "", n); print n
                 } else if (ind == pind + 2 && $0 ~ /^[ ]*[A-Za-z0-9_.-]+:/) {
                     n = $1; sub(/:.*/, "", n); print n
                 }
                 if (ind <= pind && $0 !~ /^[ ]*- /) f = 0
             }' | sort -u
}

# Patch the extracted gadget.yaml for a waysem test image (--waysem):
# turn on experimental.waysem-instrumentation in the gadget's system
# defaults (committed during seeding, before app profiles are generated)
# and connect each --waysem-app snap's declared desktop/wayland/x11 plugs
# to the session snap. Both are test-only and only present when --waysem
# is passed.
waysem_instrument_gadget() {
    local gadget_yaml="$1"
    local session="$2"
    shift 2
    local pairs=("$@")
    python3 - "${gadget_yaml}" "${session}" ${pairs[@]+"${pairs[@]}"} <<'PYEOF'
import sys

path, session = sys.argv[1], sys.argv[2]
pairs = sys.argv[3:]  # "<app>:<plug>"
with open(path, "r", encoding="utf-8") as f:
    lines = f.readlines()

# 1. experimental.waysem-instrumentation: true in defaults: system:
option = "experimental.waysem-instrumentation"
for i, line in enumerate(lines):
    if line.strip().startswith(option + ":"):
        lines[i] = f"    {option}: true\n"
        break
else:
    strings = [line.strip() for line in lines]
    try:
        defaults = strings.index("defaults:")
        system = strings.index("system:", defaults + 1)
    except ValueError:
        sys.exit(f"{path}: no 'defaults:'/'  system:' section to add {option} to")
    lines.insert(system + 1, f"    {option}: true\n")

# 2. connections: <app>:<plug> -> <session>:<plug>
connections = []
for pair in pairs:
    app, plug = pair.split(":", 1)
    connections.append((pair, f"{session}:{plug}"))

strings = [line.strip() for line in lines]
if "connections:" not in strings:
    if lines and lines[-1].strip():
        lines.append("\n")
    lines.append("\nconnections:\n")
    strings = [line.strip() for line in lines]
header = strings.index("connections:")
end = next((i for i in range(header + 1, len(lines))
            if lines[i].strip() and not lines[i][0].isspace()), len(lines))
block = lines[header + 1:end]


def has_connection(plug, slot):
    for i, line in enumerate(block):
        if line.strip() != f"- plug: {plug}":
            continue
        for following in block[i + 1:]:
            if following.strip() and not following.startswith("    "):
                break
            if following.strip() == f"slot: {slot}":
                return True
    return False


new_lines = []
for plug, slot in connections:
    if not has_connection(plug, slot):
        new_lines.extend([f"  - plug: {plug}\n", f"    slot: {slot}\n"])
lines[header + 1:header + 1] = new_lines

with open(path, "w", encoding="utf-8") as f:
    f.writelines(lines)
PYEOF
}

# The GNOME gadget connections reference seven locally-provided provider
# snaps (accountsservice/provd/fprintd/bolt/geoclue/colord/ubuntu-desktop-a11y;
# udisks2/upower come from the model). If one of them is missing from
# --snap, its baked connection entries can never resolve at seed time
# and the provider-side grants silently vanish from the generated
# profiles -- e.g. a missing provd drops the per-connection dbus rules
# from the snap.ubuntu-desktop-session.dconf-service profile (peer=
# "snap.provd.provd" ca.desrt.dconf receive/send), denying every wizard
# dconf write (the T7a dconf Writer.Change regression); a missing
# ubuntu-desktop-a11y leaves every session without an accessibility bus
# (the org.a11y.Bus activation file is generated from that snap's dbus
# slot alone). Fail the build loudly instead of baking a silently
# broken image.
require_provider_snaps() {
    local provided="" s name
    for s in "${extra_snaps[@]:-}"; do
        # snap file names are "<name>[_<version>].snap" and snap names
        # cannot contain '_', so the stem up to the first '_' is the name
        name="$(basename "$s" .snap)"
        name="${name%%_*}"
        provided+=" ${name} "
    done
    local missing=()
    for name in accountsservice provd fprintd bolt geoclue colord \
                ubuntu-desktop-a11y; do
        [[ ${provided} == *" ${name} "* ]] || missing+=("$name")
    done
    if ((${#missing[@]})); then
        echo "ERROR: the GNOME image bakes gadget connections to these" >&2
        echo "provider snaps, but none was provided via --snap:" >&2
        printf '  %s\n' "${missing[@]}" >&2
        echo "Pass them like the CI does" >&2
        echo "(see .github/workflows/build-image.yaml 'Build image'):" >&2
        echo "  --snap .../accountsservice.snap --snap .../provd.snap \\" >&2
        echo "    --snap .../fprintd.snap --snap .../bolt.snap \\" >&2
        echo "    --snap .../geoclue.snap --snap .../colord.snap \\" >&2
        echo "    --snap .../ubuntu-desktop-a11y.snap" >&2
        echo "(the local go-build wrapper resolves all of these from the" >&2
        echo "source repos' build outputs; CI downloads them from each" >&2
        echo "repo's desktop-26-latest release)" >&2
        echo "Without them the provd:dbus-dconf and session<->provider dbus" >&2
        echo "connections never resolve, and e.g. every wizard dconf write" >&2
        echo "is denied (the per-connection dbus rules disappear from the" >&2
        echo "dconf-service AppArmor profile); without ubuntu-desktop-a11y" >&2
        echo "no session can reach an accessibility bus at all." >&2
        exit 1
    fi
}

# The gadget connections reference the locally-provided distrobox snap and
# the ubuntu-toolbox-seed content snap. Missing distrobox means no rootless
# Podman/Distrobox runtime at all; missing seed on amd64 means no offline
# base image. Fail loudly on amd64. The seed snap is amd64-only today, so
# arm64 builds without it and gets an explicit note.
require_toolbox_snaps() {
    local provided="" s name
    for s in "${extra_snaps[@]:-}"; do
        name="$(basename "$s" .snap)"
        name="${name%%_*}"
        provided+=" ${name} "
    done
    if [[ ${provided} != *" distrobox "* ]]; then
        cat >&2 <<'EOF'
ERROR: the image bakes gadget connections to the locally-provided
distrobox snap, but none was provided via --snap.
Pass it like the CI does (see .github/workflows/build-image.yaml):
  --snap .../distrobox.snap
Without it the image has no rootless Podman/Distrobox runtime and its
gadget connections never resolve.
EOF
        exit 1
    fi
    if [[ ${provided} != *" ubuntu-toolbox-seed "* ]]; then
        if [[ ${arch} == arm64 ]]; then
            cat >&2 <<'EOF'
NOTE: ubuntu-toolbox-seed is amd64-only today (no arm64 payload/build
      yet); building the arm64 image without the offline toolbox seed.
      The distrobox content plug stays unconnected until an arm64 seed
      snap is available and passed with --snap.
EOF
        else
            cat >&2 <<'EOF'
ERROR: the image bakes a gadget connection to the local unasserted
ubuntu-toolbox-seed content snap, but none was provided via --snap.
Pass it like the CI does (see .github/workflows/build-image.yaml):
  --snap .../ubuntu-toolbox-seed.snap
Without it the distrobox snap has no offline OCI image payload.
EOF
            exit 1
        fi
    fi
}

# T17 item 10 / T18 D9: the image must ship exactly ONE org.a11y.Bus
# activation source -- the a11y snap's dbus slot, from which snapd
# generates /var/lib/snapd/dbus-1/services/org.a11y.Bus.service. T13
# measured that a base-rootfs servicedir wins the precedence fight
# against the snapd-generated file, and T18 D9 split the second
# collision shape into the systemd BusName refusal -- so a second
# source means a silently broken (or unbootable-session) image. The fat
# base ships both shapes (usr/share/dbus-1/services/org.a11y.Bus.service
# and usr/lib/systemd/user/at-spi-dbus-bus.service); the thin base
# ships neither. The a11y snap's own payload service file is inert (snap
# payloads never join the host servicedir), so only a base-rootfs file
# or another provided snap's declared session dbus slot counts.
assert_single_a11y_bus_provider() {
    local rootfs="$1" s name
    local hits=()
    local d hit
    for d in usr/share/dbus-1/services usr/lib/systemd/user; do
        # Match the activation shapes themselves, not comments: a
        # [D-BUS Service] stanza's Name= (the adapter orca.service
        # *mentions* org.a11y.Bus in prose and is an actuator, not a
        # provider) and a Type=dbus unit's BusName=.
        hit="$(grep -rlE '^Name=org\.a11y\.Bus\b' "${rootfs}/${d}" 2>/dev/null || true)"
        if [[ -n ${hit} ]]; then hits+=("${hit}"); fi
        hit="$(grep -rlE '^BusName=org\.a11y\.Bus\b' "${rootfs}/${d}" 2>/dev/null || true)"
        if [[ -n ${hit} ]]; then hits+=("${hit}"); fi
    done
    for s in "${extra_snaps[@]:-}"; do
        name="$(basename "$s" .snap)"
        name="${name%%_*}"
        [[ ${name} == ubuntu-desktop-a11y ]] && continue
        if unsquashfs -cat "$s" meta/snap.yaml 2>/dev/null \
           | awk '/^slots:/{f=1;next} /^[^ #]/{f=0} f&&/name: *org\.a11y\.Bus/{found=1} END{exit !found}'; then
            hits+=("snap ${name} declares a session dbus slot for org.a11y.Bus")
        fi
    done
    if ((${#hits[@]})); then
        echo "ERROR: org.a11y.Bus activation sources besides the" >&2
        echo "ubuntu-desktop-a11y snap found -- the image would ship two" >&2
        echo "competing accessibility providers:" >&2
        printf '  %s\n' "${hits[@]}" >&2
        exit 1
    fi
}

kde_gadget_connections() {
    local gadget_yaml="$1"
    local nm_by_name="${2:-0}"
    if ! grep -q '^connections:' "${gadget_yaml}"; then
        printf '\nconnections:\n' >> "${gadget_yaml}"
    fi
    python3 - "${gadget_yaml}" "${nm_by_name}" <<'PYEOF'
import sys
path, nm_by_name = sys.argv[1], sys.argv[2]
session = "plasma-desktop-session"
nm = "network-manager" if nm_by_name == "1" else "RmBXKl6HO6YOC2DE4G2q1JzWImC04EUy"
with open(path, "r", encoding="utf-8") as f:
    lines = f.readlines()

simple_plugs = [
    "desktop-launch", "hardware-observe", "home", "hostname-control",
    "kde-kauth", "pam-unix-chkpwd",
    "locale-control", "login-session-observe", "login-session-control",
    "mount-observe", "network-control", "network-observe",
    "bluetooth-control", "upower-observe", "systemd-user-control",
    "systemd-user-environment", "timezone-control",
    "polkit-agent", "opengl", "pulseaudio", "pipewire", "network-bind",
    "ssh-keys", "dot-hidden", "shell-session-locale-files",
]

connections = [(f"{session}:{plug}", f"system:{plug}") for plug in simple_plugs]
connections.extend([
    (f"{session}:avahi-control", "dVK2PZeOLKA7vf1WPCap9F8luxTk9Oll:avahi-control"),
    (f"{session}:network-manager", f"{nm}:service"),
    (f"{session}:bluez", "JmzJi9kQvHUWddZ32PDJpBRXUpGRxvNS:service"),
    (f"{session}:shell-config-files", "system:system-files"),
    (f"{session}:cups-control", "m1eQacDdXCthEwWQrESei3Zao3d5gfJF:cups-control"),
    # OpenPrinting CUPS provider snap: cups:avahi-control -> avahi's
    # avahi-control slot for DNS-SD printer discovery, plus cupsd's own
    # raw-usb (USB printers), network (IPP/network printers) and
    # network-bind (listening socket) connections. The snap's own CLI
    # apps cannot connect their cups-host plug to the snap's app slot
    # (store snap-declaration allows a core slot only) and use the
    # network plug instead.
    ("cups:avahi-control", "dVK2PZeOLKA7vf1WPCap9F8luxTk9Oll:avahi-control"),
    ("cups:raw-usb", "system:raw-usb"),
    ("cups:network", "system:network"),
    ("cups:network-bind", "system:network-bind"),
    (f"{session}:x11", f"{session}:x11-server"),
    (f"{session}:wayland-client", f"{session}:wayland"),
    (f"{session}:plasma-core26", "plasma-core26-desktop:plasma-core26"),
    (f"{session}:kf6-core26", "kf6-core26:kf6-core26"),
    # Offline Distrobox/rootless Podman CLI environment: local unasserted
    # snap, name endpoints; undeclared plugs (and the absent pipewire
    # snap) are ignored by snapd until declared/seeded. The KDE session's
    # X11 slot is x11-server (the session's own x11 plug connects to it
    # above). audio-record stays intentionally disconnected.
    ("distrobox:rootless-container", "system:rootless-container"),
    ("distrobox:home", "system:home"),
    ("distrobox:network", "system:network"),
    ("distrobox:network-bind", "system:network-bind"),
    ("distrobox:opengl", "system:opengl"),
    ("distrobox:wayland", f"{session}:wayland"),
    ("distrobox:x11", f"{session}:x11-server"),
    ("distrobox:audio-playback", "pipewire:audio-playback"),
    # Offline toolbox OCI image content snap (read-only $SNAP/seed).
    ("distrobox:ubuntu-toolbox-seed",
     "ubuntu-toolbox-seed:ubuntu-toolbox-seed"),
])

if nm_by_name == "1":
    # See gnome_gadget_connections: an unasserted network-manager snap
    # gets none of its own plugs auto-connected.
    for plug in ("firewall-control", "hardware-observe",
                 "login-session-observe", "network-control",
                 "network-observe", "network-setup-control",
                 "network-setup-observe", "ppp"):
        connections.append((f"network-manager:{plug}", f"system:{plug}"))
    connections.append((f"{nm}:nmcli", f"{nm}:service"))

header = next(i for i, line in enumerate(lines) if line.strip() == "connections:")
end = next((i for i in range(header + 1, len(lines))
            if lines[i].strip() and not lines[i][0].isspace()
            and not lines[i].lstrip().startswith("#")), len(lines))
block = lines[header + 1:end]

def has_connection(plug, slot):
    for i, line in enumerate(block):
        if line.strip() != f"- plug: {plug}":
            continue
        for following in block[i + 1:]:
            if following.strip() and not following.startswith("    "):
                break
            if following.strip() == f"slot: {slot}":
                return True
    return False

new_lines = []
for plug, slot in connections:
    if not has_connection(plug, slot):
        new_lines.extend([f"  - plug: {plug}\n", f"    slot: {slot}\n"])

lines[header + 1:header + 1] = new_lines
with open(path, "w", encoding="utf-8") as f:
    f.writelines(lines)
PYEOF
}

kde_sddm_integration() {
  local rootfs="$1"
  local kde_session_snap="$2"
  local kde_plasma_snap="$3"
  local runtime_root="${BUILD_DIR}/kde-session-snap-root"
  local plasma_root="${BUILD_DIR}/kde-plasma-snap-root"
  local factory_etc="${rootfs}/usr/share/factory/writable/system-data/etc"
  local triplet="$TARGET_TRIPLET"

  # The thin core26-desktop base does not carry the mesa GL userspace
  # tree: the fat base pulled it in via gdm3's dependency closure, but
  # the variant is chisel-cut. The kf6-core26 content snap ships the
  # complete tree (dri/gbm/vdpau drivers, glvnd vendor config, libinput
  # quirks), and mesa/gbm/glvnd/libinput load from the compiled-in /usr
  # paths, which inside a confined session resolve to the base's /usr.
  # Bake rootfs symlinks (the documented layout-replacement pattern,
  # same as the kauth symlink below): /snap content mounts are visible
  # from every namespace, so this serves confined and unconfined GL
  # users alike. Without it SDDM's kwin gets "Failed to create gbm
  # device" (MESA-LOADER cannot find dri_gbm.so) and the plasma-setup
  # wizard aborts with "Failed to initialize graphics backend for
  # OpenGL" / "EGL not available". The variant ships
  # /usr/share/glvnd/egl_vendor.d pointing at gnome-desktop-runtime
  # (GNOME-specific, not seeded on KDE images), so that one must be
  # replaced rather than added.
  # The thin core26-desktop base does not carry the mesa GL userspace
  # tree: the fat base pulled it in via gdm3's dependency closure, but
  # the variant is chisel-cut. The kf6-core26 content snap ships the
  # complete tree, and mesa/gbm/glvnd load from the compiled-in /usr
  # paths, which inside a confined session resolve to the base's /usr.
  # Bake rootfs symlinks (the documented layout-replacement pattern,
  # same as the kauth symlink below): /snap content mounts are visible
  # from every namespace, so this serves confined and unconfined GL
  # users alike. Without it SDDM's kwin gets "Failed to create gbm
  # device" (MESA-LOADER cannot find dri_gbm.so) and the plasma-setup
  # wizard aborts with "Failed to initialize graphics backend for
  # OpenGL" / "EGL not available".
  #
  # Scope: ONLY paths with no session-snap layout counterpart — the
  # session snap still carries symlink layouts for /usr/share/libinput
  # and /usr/lib/<triplet>/vdpau (both absent from the fat base too),
  # and a rootfs symlink at a layout path aborts EVERY confined app of
  # the snap with "existing symbolic link in the way"
  # (snap-update-ns; a $SNAP-relative layout target can never be
  # byte-identical to a /snap-mount rootfs symlink). The variant ships
  # dri/gbm/egl_vendor.d as symlinks pointing at gnome-desktop-runtime
  # (the GNOME pass's GPU fix; not seeded on KDE images), so those
  # must be replaced rather than added.
  for gl_path in \
    "usr/lib/${triplet}/dri" \
    "usr/lib/${triplet}/gbm"
  do
    if [[ -e ${rootfs}/${gl_path} && ! -L ${rootfs}/${gl_path} ]]; then
      # a real directory in the base wins (e.g. a future chisel cut
      # shipping mesa itself)
      echo "W: ${gl_path} already exists in the base, not symlinking to kf6-core26" >&2
    else
      ln -sfn "/snap/kf6-core26/current/${gl_path}" "${rootfs}/${gl_path}"
    fi
  done
  ln -sfn /snap/kf6-core26/current/usr/share/glvnd/egl_vendor.d \
    "${rootfs}/usr/share/glvnd/egl_vendor.d"

  unsquashfs -d "${runtime_root}" "${kde_session_snap}" >/dev/null
  for path in \
    sddm/usr/bin/sddm \
    sddm/usr/bin/sddm-greeter-qt6 \
    "sddm/usr/lib/${triplet}/sddm/sddm-helper" \
    "sddm/usr/lib/${triplet}/sddm/sddm-helper-start-wayland" \
    sddm/usr/lib/sysusers.d/sddm.conf \
    sddm/usr/lib/tmpfiles.d/sddm.conf \
    sddm/etc/pam.d/sddm \
    sddm/etc/pam.d/sddm-autologin \
    sddm/etc/pam.d/sddm-greeter \
    sddm/etc/sddm/wayland-session
  do
    if [[ ! -e "${runtime_root}/${path}" ]]; then
      echo "KDE session snap is missing required SDDM runtime file: ${path}" >&2
      exit 1
    fi
  done

  # SDDM is a host system service, but its runtime is owned and shipped
  # by the KDE session snap. Keep PAM/account/service integration in the
  # selected image rather than adding desktop-specific packages to the
  # shared core-base-desktop snap.
  install -D -m 0644 "${runtime_root}/sddm/usr/lib/sysusers.d/sddm.conf" \
    "${rootfs}/usr/lib/sysusers.d/sddm.conf"
  install -D -m 0644 "${runtime_root}/sddm/usr/lib/tmpfiles.d/sddm.conf" \
    "${rootfs}/usr/lib/tmpfiles.d/sddm.conf"
  for pam_service in sddm sddm-autologin sddm-greeter; do
    install -D -m 0644 "${runtime_root}/sddm/etc/pam.d/${pam_service}" \
      "${rootfs}/etc/pam.d/${pam_service}"
    install -D -m 0644 "${runtime_root}/sddm/etc/pam.d/${pam_service}" \
      "${factory_etc}/pam.d/${pam_service}"
  done

  # The screen locker's greeter (and any kcheckpass-style helper) in the
  # plasma content snap authenticates against the PAM "kde" service
  # (plus kde-fingerprint/kde-smartcard for the biometric paths). PAM
  # resolves services from the host /etc/pam.d, which the content snap
  # cannot provide at runtime, so install them into the image the same
  # way as the sddm services above. Without this, pam_start falls
  # through to the deny-by-default "other" service, the greeter's PAM
  # worker never initialises ("Worker not ready yet, cannot
  # authenticate"), the greeter exits, and kwin fail-safes by unlocking
  # on any input -- i.e. a lock screen that does not actually lock.
  unsquashfs -d "${plasma_root}" "${kde_plasma_snap}" >/dev/null
  for path in usr/lib/pam.d/kde usr/lib/pam.d/kde-fingerprint usr/lib/pam.d/kde-smartcard; do
    if [[ ! -e "${plasma_root}/${path}" ]]; then
      echo "Plasma content snap is missing required PAM service file: ${path}" >&2
      exit 1
    fi
  done
  for pam_service in kde kde-fingerprint kde-smartcard; do
    install -D -m 0644 "${plasma_root}/usr/lib/pam.d/${pam_service}" \
      "${rootfs}/etc/pam.d/${pam_service}"
    install -D -m 0644 "${plasma_root}/usr/lib/pam.d/${pam_service}" \
      "${factory_etc}/pam.d/${pam_service}"
  done

  systemd-sysusers --root="${rootfs}" \
    "${rootfs}/usr/lib/sysusers.d/sddm.conf"
  for account_file in passwd shadow group gshadow; do
    cp -a "${rootfs}/etc/${account_file}" "${factory_etc}/${account_file}"
  done

  local sddm_home=/var/snap/plasma-desktop-session/common/sddm
  local sddm_home_path="${rootfs}/var/lib/sddm"
  if [[ -e ${sddm_home_path} && ! -L ${sddm_home_path} ]]; then
    echo "Unexpected existing SDDM home at ${sddm_home_path}" >&2
    return 1
  fi
  ln -sfn "${sddm_home}" "${sddm_home_path}"
  sed -i "s|/var/lib/sddm|${sddm_home}|g" \
    "${rootfs}/usr/lib/tmpfiles.d/sddm.conf"

  mkdir -p "${rootfs}/usr/lib/${triplet}/sddm"
  ln -sfn \
    "/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/sddm/sddm-helper-start-wayland" \
    "${rootfs}/usr/lib/${triplet}/sddm/sddm-helper-start-wayland"
  cat >"${rootfs}/usr/lib/${triplet}/sddm/sddm-helper" <<EOF
#!/bin/sh
export LD_LIBRARY_PATH=/snap/kf6-core26/current/usr/lib/${triplet}:/snap/plasma-core26-desktop/current/usr/lib/${triplet}:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}:/usr/lib/${triplet}:/usr/lib
export QT_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/plugins
export QT_QPA_PLATFORM_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins/platforms
export QML2_IMPORT_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/qt6/qml:/snap/kf6-core26/current/usr/lib/${triplet}/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qml
export QT_QPA_PLATFORM=wayland
export QT_QUICK_CONTROLS_STYLE=org.kde.desktop
exec /snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/sddm/sddm-helper "\$@"
EOF
  chmod 0755 "${rootfs}/usr/lib/${triplet}/sddm/sddm-helper"
  # SDDM builds the display-server/greeter environment from a fixed
  # allowlist that forwards LD_LIBRARY_PATH/QT_PLUGIN_PATH/XDG_* etc.
  # but silently drops the daemon's own XKB_CONFIG_ROOT/XLOCALEDIR (this
  # SDDM build has no GreeterEnvironment support). The thin core26-
  # desktop base carries no /usr/share/X11/xkb at all, so the unconfined
  # kwin_wayland here falls back to libxkbcommon's compiled-in default
  # path, finds nothing, and cannot compile a keymap: "failed to create
  # default keymap" on every key event and no key reaches any greeter
  # field. Both generated wrappers therefore export both variables,
  # pointing at the full xkb-data tree and X11 locale dir the kf6-core26
  # content snap ships. The compositor then compiles the keymap and
  # ships it to clients over the wl_keyboard keymap event (client-side
  # compilation needs no data files); the greeter wrapper additionally
  # fixes the greeter's own from-names keymap fallback, which retries
  # per keystroke and spams the journal. Harmless on fat bases (same
  # data, fixed path).
  mkdir -p "${rootfs}/usr/libexec/sddm"
  cat >"${rootfs}/usr/libexec/sddm/sddm-kwin-wayland" <<EOF
#!/bin/sh
export LD_LIBRARY_PATH=/snap/kf6-core26/current/usr/lib/${triplet}:/snap/plasma-core26-desktop/current/usr/lib/${triplet}:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}:/usr/lib/${triplet}:/usr/lib
export QT_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/plugins
export QT_QPA_PLATFORM_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins/platforms
export QML2_IMPORT_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/qml:/snap/kf6-core26/current/usr/lib/${triplet}/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qml
export XCURSOR_THEME=breeze_cursors
export XCURSOR_PATH=/snap/plasma-core26-desktop/current/usr/share/icons:/snap/kf6-core26/current/usr/share/icons
export LIBINPUT_QUIRKS_DIR=/snap/plasma-core26-desktop/current/usr/share/libinput
export PIPEWIRE_CONFIG_DIR=/snap/plasma-core26-desktop/current/usr/share/pipewire
export XKB_CONFIG_ROOT=/snap/kf6-core26/current/usr/share/X11/xkb
export XLOCALEDIR=/snap/kf6-core26/current/usr/share/X11/locale
exec /snap/plasma-core26-desktop/current/usr/bin/kwin_wayland --drm --no-lockscreen --no-global-shortcuts --locale1
EOF
  chmod 0755 "${rootfs}/usr/libexec/sddm/sddm-kwin-wayland"
  # The greeter gets the same treatment: a tiny wrapper instead of the
  # plain symlink. It inherits the daemon-forwarded runtime env, so only
  # the XKB paths need setting here before exec'ing the snap binary.
  cat >"${rootfs}/usr/bin/sddm-greeter-qt6" <<EOF
#!/bin/sh
export XKB_CONFIG_ROOT=/snap/kf6-core26/current/usr/share/X11/xkb
export XLOCALEDIR=/snap/kf6-core26/current/usr/share/X11/locale
exec /snap/plasma-desktop-session/current/sddm/usr/bin/sddm-greeter-qt6 "\$@"
EOF
  chmod 0755 "${rootfs}/usr/bin/sddm-greeter-qt6"
  if [[ -e "${rootfs}/usr/share/sddm" && ! -L "${rootfs}/usr/share/sddm" ]]; then
    rm -rf "${rootfs}/usr/share/sddm"
  fi
  mkdir -p "${rootfs}/usr/share"
  ln -sfn /snap/plasma-core26-desktop/current/usr/share/sddm \
    "${rootfs}/usr/share/sddm"
  mkdir -p "${rootfs}/usr/share/wallpapers"
  if [[ -e "${rootfs}/usr/share/wallpapers/Next" \
    && ! -L "${rootfs}/usr/share/wallpapers/Next" ]]; then
    echo "Unexpected existing Breeze wallpaper path: ${rootfs}/usr/share/wallpapers/Next" >&2
    return 1
  fi
  # The Breeze theme references Next, which is not shipped in our content snaps.
  ln -sfn /snap/plasma-core26-desktop/current/usr/share/wallpapers/Altai \
    "${rootfs}/usr/share/wallpapers/Next"

  local sddm_conf
  for sddm_conf in \
    "${rootfs}/etc/writable/sddm.conf" \
    "${factory_etc}/writable/sddm.conf"
  do
    mkdir -p "$(dirname "${sddm_conf}")"
    crudini --set "${sddm_conf}" General DisplayServer wayland
    crudini --set "${sddm_conf}" Wayland CompositorCommand \
      /usr/libexec/sddm/sddm-kwin-wayland
    crudini --set "${sddm_conf}" Wayland SessionDir /usr/share/wayland-sessions
    crudini --set "${sddm_conf}" Wayland SessionCommand \
      /snap/plasma-desktop-session/current/sddm/etc/sddm/wayland-session
    crudini --set "${sddm_conf}" Theme ThemeDir /usr/share/sddm/themes
    crudini --set "${sddm_conf}" Theme Current breeze
    if [[ ${autologin} == 1 ]]; then
      crudini --set "${sddm_conf}" Autologin User "${user}"
      crudini --set "${sddm_conf}" Autologin Session plasma-desktop-session.desktop
    else
      crudini --del "${sddm_conf}" Autologin User
      crudini --del "${sddm_conf}" Autologin Session
    fi
  done
  ln -sfn writable/sddm.conf "${rootfs}/etc/sddm.conf"
  ln -sfn writable/sddm.conf "${factory_etc}/sddm.conf"

  local cursor_config
  for cursor_config in \
    "${rootfs}/etc/xdg/kcminputrc" \
    "${factory_etc}/xdg/kcminputrc"
  do
    mkdir -p "$(dirname "${cursor_config}")"
    crudini --set "${cursor_config}" Mouse cursorTheme breeze_cursors
  done

  cat >"${rootfs}/usr/lib/systemd/system/sddm.service" <<EOF
[Unit]
Description=Simple Desktop Display Manager
After=systemd-user-sessions.service systemd-logind.service snapd.seeded.service cloud-config.service plymouth-quit-wait.service plymouth-quit.service
Conflicts=getty@tty1.service gdm.service

[Service]
ExecStartPre=/usr/bin/install -d -o sddm -g sddm -m 0750 /var/snap/plasma-desktop-session/common/sddm
ExecStartPre=/usr/bin/test -x /snap/plasma-desktop-session/current/sddm/usr/bin/sddm
ExecStart=/snap/plasma-desktop-session/current/sddm/usr/bin/sddm
Restart=always
RestartSec=1s
EnvironmentFile=-/etc/default/locale
Environment=LD_LIBRARY_PATH=/snap/kf6-core26/current/usr/lib/${triplet}:/snap/plasma-core26-desktop/current/usr/lib/${triplet}:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}:/usr/lib/${triplet}:/usr/lib
Environment=QT_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/plugins
Environment=QT_QPA_PLATFORM_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins/platforms
Environment=QML2_IMPORT_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/qt6/qml:/snap/kf6-core26/current/usr/lib/${triplet}/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qml
Environment=XDG_CONFIG_DIRS=/snap/kf6-core26/current/etc/xdg:/snap/plasma-core26-desktop/current/etc/xdg:/etc/xdg
Environment=XDG_DATA_DIRS=/snap/kf6-core26/current/usr/share:/snap/plasma-core26-desktop/current/usr/share:/usr/share
Environment=XCURSOR_THEME=breeze_cursors
Environment=XCURSOR_PATH=/snap/plasma-core26-desktop/current/usr/share/icons:/snap/kf6-core26/current/usr/share/icons
Environment=QT_QPA_PLATFORM=wayland
Environment=KWIN_WAYLAND_NO_PERMISSION_CHECKS=1
Environment=QT_QUICK_CONTROLS_STYLE=org.kde.desktop
Environment=XKB_CONFIG_ROOT=/snap/kf6-core26/current/usr/share/X11/xkb
Environment=XLOCALEDIR=/snap/kf6-core26/current/usr/share/X11/locale

[Install]
Alias=display-manager.service
WantedBy=graphical.target
EOF

  # KAuth's BackendsManager loads its backend/helper plugins from a
  # hardcoded absolute install path baked in at compile time (derived
  # from KDE_INSTALL_FULL_QTPLUGINDIR), not via Qt's generic
  # QT_PLUGIN_PATH-driven QFactoryLoader directory scan -- so setting
  # QT_PLUGIN_PATH in the environments above is not enough for it.
  # Symlink that absolute path straight at the kf6-core26 content snap:
  # it is mounted at a fixed /snap/... path visible from every mount
  # namespace, confined or not, so one link serves both the confined
  # plasma-desktop-session apps and the unconfined root KAuth helper
  # process that D-Bus-system-activates in the plain host namespace
  # (e.g. plasma-setup's plasma-setup-auth-helper), where a snap
  # "layout:" symlink would be invisible. plasma-desktop-session must
  # never ship a layout: entry for this same path: snap-update-ns
  # aborts every confined Plasma app on "existing symbolic link in
  # the way" unless the layout target and this symlink are
  # byte-identical, which they cannot be (a layout target is
  # $SNAP-relative, this one points at the /snap content mount).
  mkdir -p "${rootfs}/usr/lib/${triplet}/qt6/plugins/kf6"
  ln -sfn "/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins/kf6/kauth" \
    "${rootfs}/usr/lib/${triplet}/qt6/plugins/kf6/kauth"

  # The base image is GNOME-capable. Mask GDM and select SDDM only in
  # this KDE image; installing another session later does not switch the
  # system display manager.
  rm -f "${rootfs}/usr/lib/systemd/system/display-manager.service"
  ln -s sddm.service "${rootfs}/usr/lib/systemd/system/display-manager.service"
  for etc_root in "${rootfs}/etc" "${factory_etc}"; do
    mkdir -p "${etc_root}/systemd/system"
    rm -rf "${etc_root}/systemd/system/gdm.service.d"
    find "${etc_root}/systemd/system" -type l \
      \( -name gdm.service -o -name display-manager.service \) -delete
    ln -sfn /dev/null "${etc_root}/systemd/system/gdm.service"
    ln -sfn /usr/lib/systemd/system/sddm.service \
      "${etc_root}/systemd/system/display-manager.service"
    mkdir -p "${etc_root}/systemd/system/graphical.target.wants"
    ln -sfn /usr/lib/systemd/system/sddm.service \
      "${etc_root}/systemd/system/graphical.target.wants/sddm.service"
    mkdir -p "${etc_root}/systemd/user/user-session-migration.service.d"
    cat >"${etc_root}/systemd/user/user-session-migration.service.d/kde-override.conf" <<'EOF'
[Unit]
ConditionGroup=
ConditionGroup=!gdm
ConditionGroup=!sddm

[Service]
ExecStart=
ExecStart=/usr/bin/user-session-migration
EOF
  done
}

# Wires up KDE's upstream first-boot account-creation wizard
# (plasma-setup, formerly known as "KDE KISS") for --desktop kde builds
# with no --user. Mirrors kde_sddm_integration's pattern of copying
# runtime files out of the plasma-desktop-session snap's isolated
# plasma-setup/ subdir into the image, since plasma-setup (like SDDM)
# runs unconfined in the base rootfs rather than inside snap
# confinement -- see notes/todo/20261013-kde-use-plasma-setup.txt for
# the upstream architecture this mirrors.
kde_plasma_setup_integration() {
  local rootfs="$1"
  local kde_session_snap="$2"
  local runtime_root="${BUILD_DIR}/kde-plasma-setup-snap-root"
  local factory_etc="${rootfs}/usr/share/factory/writable/system-data/etc"
  local factory_usr="${rootfs}/usr/share/factory/writable/system-data/usr"
  local triplet="$TARGET_TRIPLET"

  unsquashfs -d "${runtime_root}" "${kde_session_snap}" >/dev/null
  for path in \
    "sddm/usr/lib/${triplet}/libexec/plasma-setup" \
    "sddm/usr/lib/${triplet}/libexec/plasma-setup-bootutil" \
    "sddm/usr/lib/${triplet}/libexec/kf6/kauth/plasma-setup-auth-helper" \
    sddm/usr/lib/systemd/system/plasma-setup.service \
    sddm/usr/lib/sysusers.d/plasma-setup-sysuser.conf \
    sddm/usr/lib/tmpfiles.d/plasma-setup-tmpfiles.conf \
    sddm/etc/xdg/plasmasetuprc \
    sddm/usr/share/dbus-1/system-services/org.kde.plasmasetup.service \
    sddm/usr/share/dbus-1/system.d/org.kde.plasmasetup.conf \
    sddm/usr/share/polkit-1/actions/org.kde.plasmasetup.policy \
    sddm/usr/share/polkit-1/rules.d/plasma-setup-polkit.rules \
    sddm/usr/share/plasma-setup/plasma-setup.desktop \
    sddm/usr/share/plasma-setup/kglobalaccelrc
  do
    if [[ ! -e "${runtime_root}/${path}" ]]; then
      echo "KDE session snap is missing required plasma-setup runtime file: ${path}" >&2
      exit 1
    fi
  done

  # sysusers.d/tmpfiles.d/systemd unit + static data files, installed
  # verbatim (unlike the libexec binaries below, these need no Qt/KF6
  # environment of their own).
  install -D -m 0644 \
    "${runtime_root}/sddm/usr/lib/sysusers.d/plasma-setup-sysuser.conf" \
    "${rootfs}/usr/lib/sysusers.d/plasma-setup-sysuser.conf"
  install -D -m 0644 \
    "${runtime_root}/sddm/usr/lib/tmpfiles.d/plasma-setup-tmpfiles.conf" \
    "${rootfs}/usr/lib/tmpfiles.d/plasma-setup-tmpfiles.conf"

  # The upstream fragment above writes the wizard session's config to the
  # plain $HOME/.config (/run/plasma-setup/.config). The wizard session's
  # snap-confined processes (kwin_wayland, plasmashell, ...) do NOT read
  # that path: snapd runs every snap app with a snap-private
  # XDG_CONFIG_HOME=$SNAP_REAL_HOME/snap/<snap>/common/.config, so kwin
  # never sees the kscreenlockerrc the fragment writes, and its default
  # 5-minute idle timer locks the wizard session -- whose special
  # plasma-setup account has no password at all, bricking the first-boot
  # wizard until a reboot (seen live on the first end-to-end no-user boot:
  # locked 300s after session start). Mirror the wizard session files
  # into the snap-private config dir too, with a second fragment named
  # to sort before the upstream one (so its output also gets the
  # upstream fragment's final recursive Z ownership pass). /run is
  # tmpfs, wiped every boot, so create-if-missing (f/C) is enough.
  # Content mirrors plasma-setup-tmpfiles.conf exactly.
  cat >"${rootfs}/usr/lib/tmpfiles.d/plasma-setup-snap.conf" <<'EOF'
# Mirror of the plasma-setup session config for snap-confined processes:
# snapd points their XDG_CONFIG_HOME at the snap-private
# /run/plasma-setup/snap/plasma-desktop-session/common/.config instead of
# the $HOME/.config written by plasma-setup-tmpfiles.conf.
# Disable screen locking (the plasma-setup user has no password, so a
# locked wizard cannot be unlocked), KWallet, plasma-welcome, and default
# panels, during initial setup.
f /run/plasma-setup/snap/plasma-desktop-session/common/.config/kscreenlockerrc - plasma-setup plasma-setup - [Daemon]\nAutolock=false\nLockOnResume=false\nTimeout=0
f /run/plasma-setup/snap/plasma-desktop-session/common/.config/kwalletrc - plasma-setup plasma-setup - [Wallet]\nEnabled=false
f /run/plasma-setup/snap/plasma-desktop-session/common/.config/plasma-welcomerc - plasma-setup plasma-setup - [General]\nLastSeenVersion=6.4.2\nShowUpdatePage=false
C /run/plasma-setup/snap/plasma-desktop-session/common/.config/kglobalaccelrc - plasma-setup plasma-setup - /usr/share/plasma-setup/kglobalaccelrc
f /run/plasma-setup/snap/plasma-desktop-session/common/.config/plasma-org.kde.plasma.desktop-appletsrc - plasma-setup plasma-setup - [Containments][1]\nformfactor=2\nlocation=3\nplugin=org.kde.panel\n\n[Containments][1][General]\nthickness=0
EOF
  install -D -m 0644 \
    "${runtime_root}/sddm/usr/share/dbus-1/system-services/org.kde.plasmasetup.service" \
    "${rootfs}/usr/share/dbus-1/system-services/org.kde.plasmasetup.service"
  install -D -m 0644 \
    "${runtime_root}/sddm/usr/share/dbus-1/system.d/org.kde.plasmasetup.conf" \
    "${rootfs}/usr/share/dbus-1/system.d/org.kde.plasmasetup.conf"
  # /usr/share/polkit-1 is a writable-path too (bind-mounted from the
  # writable data partition, same as /etc), seeded at first boot from
  # usr/share/factory/writable/system-data/usr -- so these two files
  # also need installing into factory_usr, or they're invisible on a
  # freshly-initialized disk even though they're present in the snap.
  for policy_file in \
    "${rootfs}/usr/share/polkit-1/actions/org.kde.plasmasetup.policy" \
    "${factory_usr}/share/polkit-1/actions/org.kde.plasmasetup.policy"
  do
    install -D -m 0644 \
      "${runtime_root}/sddm/usr/share/polkit-1/actions/org.kde.plasmasetup.policy" \
      "${policy_file}"
  done
  for rules_file in \
    "${rootfs}/usr/share/polkit-1/rules.d/plasma-setup-polkit.rules" \
    "${factory_usr}/share/polkit-1/rules.d/plasma-setup-polkit.rules"
  do
    install -D -m 0644 \
      "${runtime_root}/sddm/usr/share/polkit-1/rules.d/plasma-setup-polkit.rules" \
      "${rules_file}"
  done
  install -D -m 0644 \
    "${runtime_root}/sddm/usr/share/plasma-setup/plasma-setup.desktop" \
    "${rootfs}/usr/share/plasma-setup/plasma-setup.desktop"
  install -D -m 0644 \
    "${runtime_root}/sddm/usr/share/plasma-setup/kglobalaccelrc" \
    "${rootfs}/usr/share/plasma-setup/kglobalaccelrc"

  # /etc is a writable-path, seeded at first boot from
  # usr/share/factory/writable/system-data/etc -- same pattern as the
  # gdm3 custom.conf/sddm.conf handling elsewhere in this script.
  #
  # Upstream's UserGroups default is "wheel", which does not exist on
  # Ubuntu. The auth helper pre-validates every configured group with
  # getgrnam() and aborts on the first miss -- AFTER useradd has already
  # created the account but BEFORE the chpasswd step that sets its
  # password -- leaving a locked-password account that rejects the
  # correct password at every subsequent SDDM login (seen live:
  # "Failed to create user: Unknown group: wheel", shadow entry
  # "<user>:!"). Rewrite it to "sudo", Ubuntu's admin group, matching
  # the cloud-init --user path (build-cloud-init.sh groups: [sudo]).
  # The extrausers-aware usermod lands the resulting `usermod -aG sudo`
  # write in the pre-seeded /var/lib/extrausers/group copy (verify:
  # getent group sudo shows the user appended there, /etc/group
  # untouched), so the group step succeeds on the read-only-/etc image.
  for plasmasetuprc in \
    "${rootfs}/etc/xdg/plasmasetuprc" \
    "${factory_etc}/xdg/plasmasetuprc"
  do
    install -D -m 0644 \
      "${runtime_root}/sddm/etc/xdg/plasmasetuprc" "${plasmasetuprc}"
    sed -i "s/^UserGroups=.*/UserGroups=sudo/" "${plasmasetuprc}"
  done

  # The wizard's completion flag file, /etc/plasma-setup-done, gates
  # plasma-setup.service (ConditionPathExists=!...) -- without it the
  # wizard (and its SDDM autologin drop-in rewrite) re-runs on every
  # boot. Its auth helper writes the file with a direct
  # QFile::open(WriteOnly|Truncate), which follows symlinks, so the
  # same /etc/writable symlink pattern as /etc/sddm.conf above works
  # here too: the target need not pre-exist (a dangling symlink is
  # "not exists" for the condition, and QFile::open creates it), and
  # /etc/writable is the writable bind on the data partition. The
  # helper's parentDir check is /etc itself, which exists.
  ln -sfn writable/plasma-setup-done "${rootfs}/etc/plasma-setup-done"
  ln -sfn writable/plasma-setup-done "${factory_etc}/plasma-setup-done"

  # The libexec binaries need the same content-snap Qt/KF6/QML
  # environment as the sddm-helper wrapper above, plus plasma-setup's
  # own Qt plugin (the "plasmasetup" KPackage structure plugin) and QML
  # modules (account/keyboard/wifi/etc.), which are first-party to this
  # package and not provided by any content snap -- so they're added on
  # top of, not instead of, the kf6-core26/plasma-core26-desktop paths.
  local env_prefix="\
export LD_LIBRARY_PATH=/snap/kf6-core26/current/usr/lib/${triplet}:/snap/plasma-core26-desktop/current/usr/lib/${triplet}:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}:/usr/lib/${triplet}:/usr/lib
export QT_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/plugins:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/qt6/plugins
export QT_QPA_PLATFORM_PLUGIN_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/plugins/platforms
export QML2_IMPORT_PATH=/snap/kf6-core26/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qt6/qml:/snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/qt6/qml:/snap/kf6-core26/current/usr/lib/${triplet}/qml:/snap/plasma-core26-desktop/current/usr/lib/${triplet}/qml
export XDG_CONFIG_DIRS=/snap/kf6-core26/current/etc/xdg:/snap/plasma-core26-desktop/current/etc/xdg:/etc/xdg
export XDG_DATA_DIRS=/snap/kf6-core26/current/usr/share:/snap/plasma-core26-desktop/current/usr/share:/snap/plasma-desktop-session/current/sddm/usr/share:/usr/share
export QT_QPA_PLATFORM=wayland
export QT_QUICK_CONTROLS_STYLE=org.kde.desktop"

  mkdir -p "${rootfs}/usr/lib/${triplet}/libexec/kf6/kauth"
  # plasma-setup (the GUI wizard) is a genuine Wayland client: it must
  # render inside the already-running kwin_wayland compositor session,
  # whose socket lives under a per-snap private directory
  # (/run/user/<uid>/snap.plasma-desktop-session/wayland-0) that is only
  # visible to processes sharing that snap's mount namespace. Run
  # unconfined (like the wrapper below used to), it fails with "Failed
  # to create wl_display (No such file or directory)" no matter how long
  # it waits -- the path genuinely isn't visible outside the namespace,
  # this isn't a startup-ordering race. So, unlike
  # plasma-setup-bootutil/plasma-setup-auth-helper below (which never
  # touch Wayland and stay unconfined), the GUI wizard is wired up as a
  # proper confined app of the plasma-desktop-session snap itself (see
  # its "plasma-setup" app stanza, which reuses that snap's own
  # run-after.sh org.kde.KWin wait/WAYLAND_DISPLAY fallback) and this
  # wrapper just hands off to it.
  cat >"${rootfs}/usr/lib/${triplet}/libexec/plasma-setup" <<EOF
#!/bin/sh
exec /snap/bin/plasma-desktop-session.plasma-setup "\$@"
EOF
  cat >"${rootfs}/usr/lib/${triplet}/libexec/plasma-setup-bootutil" <<EOF
#!/bin/sh
${env_prefix}
exec /snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/libexec/plasma-setup-bootutil "\$@"
EOF
  cat >"${rootfs}/usr/lib/${triplet}/libexec/kf6/kauth/plasma-setup-auth-helper" <<EOF
#!/bin/sh
${env_prefix}
exec /snap/plasma-desktop-session/current/sddm/usr/lib/${triplet}/libexec/kf6/kauth/plasma-setup-auth-helper "\$@"
EOF
  chmod 0755 \
    "${rootfs}/usr/lib/${triplet}/libexec/plasma-setup" \
    "${rootfs}/usr/lib/${triplet}/libexec/plasma-setup-bootutil" \
    "${rootfs}/usr/lib/${triplet}/libexec/kf6/kauth/plasma-setup-auth-helper"

  # authhelper.cpp's createuser() shells out to a plain `useradd -m -U
  # [-c fullName] <username>` with no --extrausers, so it would create
  # the account in /etc/passwd instead of /var/lib/extrausers. There is
  # no legitimate case for a *human* account outside extrausers on this
  # image's design (see notes/library/diagnostics-methodology.txt), so
  # shadow a useradd wrapper ahead of the real binary on PATH for this
  # unconfined root-level helper's lookups. usermod needs no such
  # wrapper: the archive's shadow build (ucd-ppa patch 1010, absorbed
  # into the archive's own series, see core-base-desktop/patches/
  # README.txt) already retries against extrausers whenever the target
  # user isn't found in /etc/passwd.
  if [[ ! -e "${rootfs}/usr/sbin/useradd.real" ]]; then
    mv "${rootfs}/usr/sbin/useradd" "${rootfs}/usr/sbin/useradd.real"
    cat >"${rootfs}/usr/sbin/useradd" <<'EOF'
#!/bin/sh
exec /usr/sbin/useradd.real --extrausers "$@"
EOF
    chmod 0755 "${rootfs}/usr/sbin/useradd"
  fi

  # authhelper.cpp's createuser() also pipes "username:password\n" into
  # plain `chpasswd` to set the new account's password. Unlike the
  # daemon's `chpasswd -e` call, this one has no -e flag, so chpasswd
  # takes its PAM path. Our chpasswd extrausers patch (ucd-ppa 1017, see
  # core-base-desktop/patches/ucd-ppa/shadow/1017_extrausers_chpasswd.patch)
  # only touches open_files(), which is used only when PAM is disabled
  # (-e/-m/-c/-P), so it cannot make this call write
  # /var/lib/extrausers. The PAM path did not update the extrausers
  # shadow entry (pam_extrausers logs an unrecognized-ENCRYPT_METHOD
  # error for YESCRYPT, see docs/kde-internals.md), leaving it exactly
  # as useradd left it (locked, no usable password) -- this was the
  # actual root cause of the "account exists but any password is 'Login
  # incorrect'" bug. (An earlier comment claimed /etc/passwd was
  # "lockable" here; it is read-only on the image, like the rest of /etc
  # except the explicit writable binds.)
  # Work around it by re-implementing chpasswd's job on top of usermod
  # (which IS correctly extrausers-aware): read "user:password" lines
  # from stdin, hash each password ourselves, and apply it with
  # `usermod -p`.
  if [[ ! -e "${rootfs}/usr/sbin/chpasswd.real" ]]; then
    mv "${rootfs}/usr/sbin/chpasswd" "${rootfs}/usr/sbin/chpasswd.real"
    cat >"${rootfs}/usr/sbin/chpasswd" <<'EOF'
#!/bin/sh
set -e
while IFS=: read -r user pass; do
  [ -z "${user}" ] && continue
  hash=$(printf '%s' "${pass}" | openssl passwd -6 -stdin)
  case "${hash}" in
    '$6$'*) ;;
    *) echo "chpasswd: refusing to apply invalid hash for user ${user}" >&2; exit 1 ;;
  esac
  usermod -p "${hash}" "${user}"
done
EOF
    chmod 0755 "${rootfs}/usr/sbin/chpasswd"
  fi

  systemd-sysusers --root="${rootfs}" \
    "${rootfs}/usr/lib/sysusers.d/plasma-setup-sysuser.conf"
  for account_file in passwd shadow group gshadow; do
    cp -a "${rootfs}/etc/${account_file}" "${factory_etc}/${account_file}"
  done

  install -D -m 0644 \
    "${runtime_root}/sddm/usr/lib/systemd/system/plasma-setup.service" \
    "${rootfs}/usr/lib/systemd/system/plasma-setup.service"
  mkdir -p "${rootfs}/usr/lib/systemd/system/multi-user.target.wants"
  ln -sfn ../plasma-setup.service \
    "${rootfs}/usr/lib/systemd/system/multi-user.target.wants/plasma-setup.service"

  # bootutil.cpp hardcodes "Session=plasma" (no .desktop suffix, and
  # the bare upstream Plasma session name) when writing SDDM's
  # autologin drop-in for the plasma-setup user -- it has no knowledge
  # of this image's custom plasma-desktop-session.desktop session. Add
  # a "plasma" alias pointing at the real session so that autologin
  # resolves to it either way.
  for sessions_dir in \
    "${rootfs}/usr/share/wayland-sessions" \
    "${factory_usr}/share/wayland-sessions"
  do
    mkdir -p "${sessions_dir}"
    ln -sfn plasma-desktop-session.desktop "${sessions_dir}/plasma.desktop"
  done

  # bootutil.cpp writes SDDM's autologin drop-in to /etc/sddm.conf.d/
  # (a directory, created on demand with QDir::mkpath) once account
  # creation finishes. /etc is read-only on Ubuntu Core except for the
  # specific paths mirrored from writable/ at first boot (see
  # hooks/011-etc-writable.chroot in core-base-desktop and the
  # sddm.conf handling above) -- sddm.conf.d isn't one of them by
  # default, so that mkpath() call silently fails (plasma-setup-bootutil
  # logs "Failed to create directory" but still exits 0) and SDDM never
  # gets the autologin config, leaving the normal login screen instead
  # of the wizard. Pre-create the directory in both the writable tree
  # and its first-boot factory mirror, and symlink /etc/sddm.conf.d to
  # it, the same pattern as /etc/sddm.conf itself.
  for sddm_conf_d in \
    "${rootfs}/etc/writable/sddm.conf.d" \
    "${factory_etc}/writable/sddm.conf.d"
  do
    mkdir -p "${sddm_conf_d}"
  done
  ln -sfn writable/sddm.conf.d "${rootfs}/etc/sddm.conf.d"
  ln -sfn writable/sddm.conf.d "${factory_etc}/sddm.conf.d"

  # plasma-setup's own sysusers.d entry gives the plasma-setup user a
  # home dir of /run/plasma-setup directly (see
  # plasma-setup-sysuser.conf), unlike regular human accounts under
  # /home. snap-confine's own AppArmor profile only allows opening a
  # user's $HOME if it falls under a directory snapd knows about via
  # its "homedirs" system option (@{HOMEDIRS} apparmor tunable,
  # default just /home); otherwise every snap command run by that user
  # (plasma-kwin-wayland, plasmashell, etc., all shipped as snap apps
  # here) is denied with "AppArmor DENIED ... name=/run/plasma-setup/"
  # and the session never starts. Register /run itself as a homedirs
  # root, the same way GNOME's gdm-homedirs.service does for gdm3's
  # own non-standard /run/gdm3/home -- see that unit above for the
  # snapd-validates-in-initramfs caveat this also works around.
  plasma_setup_homedirs_unit="${rootfs}/usr/lib/systemd/system/plasma-setup-homedirs.service"
  mkdir -p "$(dirname "${plasma_setup_homedirs_unit}")"
  cat > "${plasma_setup_homedirs_unit}" <<'EOF'
[Unit]
Description=Configure plasma-setup's home directory in Snapd
Requires=snapd.seeded.service
After=snapd.seeded.service
Before=sddm.service

[Service]
Type=oneshot
ExecStartPre=/usr/bin/mkdir -p /run/plasma-setup
ExecStart=/usr/bin/snap set system homedirs=/run
RemainAfterExit=yes
EOF
  plasma_setup_homedirs_dropin_dir="${rootfs}/usr/lib/systemd/system/sddm.service.d"
  mkdir -p "${plasma_setup_homedirs_dropin_dir}"
  cat > "${plasma_setup_homedirs_dropin_dir}/plasma-setup-homedirs.conf" <<'EOF'
[Unit]
Requires=plasma-setup-homedirs.service
After=plasma-setup-homedirs.service
EOF
}

# ----------------------------------------------------------------------

if [[ $# -eq 0 ]]; then
    usage
    exit 0
fi

orig_args=("$@")

cmdline_extra=''
debug=0
bake_coredumps=0
autologin=0
user=""
password=""
root_password=""
ssh_authorized_keys=""
ssh_host_key=""
model_account_key=""
model_json=""
base_snap=""
gadget_snap=""
snapd_snap=""
snapd_snap_explicit=0
network_manager_snap=""
extra_snaps=()
waysem=0
waysem_snap=""
waysem_snapd_snap=""
waysem_apps=()
waysem_pairs=()
desktop=""
arch=""
kde_session_snap=""
kde_plasma_snap=""
build_dir="build"
image_size="20G"
seed_size=""
minimal=0
bmap=0
preseed=0
preseed_sign_key=""
apparmor_features_dir=""
snap_revisions=()
snaps_dir="snaps"
snaps_dir_explicit=0
build_snaps=1
no_pkgproxy=0
allow_store_asserted_snaps=0
upstream=""
build_dir_explicit=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        --debug) debug=1; shift ;;
        --bake-coredumps) bake_coredumps=1; shift ;;
        --autologin) autologin=1; shift ;;
        --desktop) desktop="$2"; shift 2 ;;
        --arch) arch="$2"; shift 2 ;;
        --user) user="$2"; shift 2 ;;
        --password) password="$2"; shift 2 ;;
        --root-password) root_password="$2"; shift 2 ;;
        --ssh-authorized-keys) ssh_authorized_keys="$2"; shift 2 ;;
        --ssh-host-key) ssh_host_key="$2"; shift 2 ;;
        --model-account-key) model_account_key="$2"; shift 2 ;;
        --model) model_json="$2"; shift 2 ;;
        --base-snap) base_snap="$2"; shift 2 ;;
        --gadget-snap) gadget_snap="$2"; shift 2 ;;
        --snapd-snap) snapd_snap="$2"; snapd_snap_explicit=1; shift 2 ;;
        --waysem) waysem=1; shift ;;
        --waysem-snap) waysem_snap="$2"; shift 2 ;;
        --waysem-snapd-snap) waysem_snapd_snap="$2"; shift 2 ;;
        --waysem-app) waysem_apps+=("$2"); shift 2 ;;
        --network-manager-snap) network_manager_snap="$2"; shift 2 ;;
        --kde-session-snap) kde_session_snap="$2"; shift 2 ;;
        --kde-plasma-snap) kde_plasma_snap="$2"; shift 2 ;;
        --build-dir) build_dir="$2"; build_dir_explicit=1; shift 2 ;;
        --image-size) image_size="$2"; shift 2 ;;
        --seed-size) seed_size="$2"; shift 2 ;;
        --snaps-dir) snaps_dir="$2"; snaps_dir_explicit=1; shift 2 ;;
        --upstream) upstream="$2"; shift 2 ;;
        --no-build-snaps) build_snaps=0; shift ;;
        --no-pkgproxy) no_pkgproxy=1; shift ;;
        --minimal) minimal=1; shift ;;
        --bmap) bmap=1; shift ;;
        --preseed) preseed=1; shift ;;
        --preseed-sign-key) preseed_sign_key="$2"; shift 2 ;;
        --apparmor-features-dir) apparmor_features_dir="$2"; shift 2 ;;
        --revision) snap_revisions+=("$2"); shift 2 ;;
        --allow-store-asserted-snaps) allow_store_asserted_snaps=1; shift ;;
        --snap) extra_snaps+=("$2"); shift 2 ;;
        *)
            echo "Unknown flag: ${1}" >&2
            usage >&2
            exit 1
            ;;
    esac
done

# --upstream selects the source-built GNOME variant. It is only valid for
# the GNOME desktop, and defaults to separate snap/build directories so
# the variant never overwrites the default build cache or output.
if [[ -n ${upstream} ]]; then
    case "${desktop}" in
        gnome) ;;
        "")
            echo "--upstream is only valid with --desktop gnome." >&2
            exit 1
            ;;
        *)
            echo "--upstream is only valid with --desktop gnome (not '${desktop}')." >&2
            exit 1
            ;;
    esac
    case "${upstream}" in
        stable) ;;
        *)
            echo "Invalid --upstream '${upstream}' (only 'stable' is supported)." >&2
            exit 1
            ;;
    esac
    if [[ ${snaps_dir_explicit} == 0 ]]; then
        snaps_dir="snaps/upstream-stable"
    fi
    if [[ ${build_dir_explicit} == 0 ]]; then
        build_dir="build-upstream-stable"
    fi
fi

# --build-dir is either a simple directory name under the project root
# (the local wrappers' convention) or an absolute path: the arm64 CI
# builds the 20G pc.img in a /mnt workspace because the runner's ~14G
# root disk cannot hold it. Neither form may traverse with "..".
case "${build_dir}" in
    *..*)
        bad_build_dir=1
        ;;
    /*)
        # '@' is valid in absolute paths (e.g. AD-joined homes like
        # /home/user@org/...), so allow it alongside the safe set.
        [[ ${build_dir} =~ ^/[A-Za-z0-9._/@-]+$ ]] || bad_build_dir=1
        ;;
    *)
        [[ ${build_dir} =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || bad_build_dir=1
        ;;
esac
if [[ -n ${bad_build_dir:-} ]]; then
    echo "--build-dir must be a simple directory name under the project root, or an absolute path." >&2
    exit 1
fi

# Validate --arch and derive everything arch-shaped from it. The default
# is a native build. dpkg-architecture honours a preset
# DEB_HOST_MULTIARCH over -a, so it must be stripped for the target side
# (the same gotcha the core-base-variant build-variant.sh guard hit).
: "${arch:=$(dpkg --print-architecture)}"
case "${arch}" in
    amd64|arm64) ;;
    *)
        echo "Invalid --arch '${arch}' (must be 'amd64' or 'arm64')." >&2
        exit 1
        ;;
esac
# --image-size is handed to ubuntu-image verbatim; accept only its size
# forms (bytes, or K/M/G/T with an optional iB) so a typo fails here
# instead of deep inside the build.
if ! [[ ${image_size} =~ ^[0-9]+([KMGTP]|KiB|MiB|GiB|TiB|PiB)?$ ]]; then
    echo "Invalid --image-size '${image_size}' (expected e.g. 20G, 8G, 512M)." >&2
    exit 1
fi
if [[ -n ${seed_size} ]] && ! [[ ${seed_size} =~ ^[0-9]+([KMGTP]|KiB|MiB|GiB|TiB|PiB)?$ ]]; then
    echo "Invalid --seed-size '${seed_size}' (expected e.g. 5000M, 4G)." >&2
    exit 1
fi
TARGET_TRIPLET="$(env -u DEB_HOST_MULTIARCH dpkg-architecture -a "${arch}" -qDEB_HOST_MULTIARCH)"
if [[ ${arch} == arm64 ]]; then
    # arm64 has no ttyS0 (neither the QEMU virt machine nor typical arm
    # boards); the serial console -- the primary boot-diagnosis channel
    # -- lives on ttyAMA0 there.
    serial_console=ttyAMA0
else
    serial_console=ttyS0
fi
cmdline_extra="quiet splash systemd.journald.forward_to_console=1 systemd.journald.max_level_console=err console=${serial_console},115200n8"

# Preseeding compiles AppArmor profiles for the image's kernel. The
# build host's /sys/kernel/security/apparmor/features is not the target
# kernel's ABI (the 2026-12 pc-kernel 7.0 had network_v9_skb and the
# "network" marker; a 7.4-rc2 build host had neither), so a preseeded
# build needs a features directory captured from the target kernel.
# --apparmor-features-dir can supply one explicitly; otherwise
# generate_apparmor_features captures it automatically from the model's
# kernel snap once BUILD_DIR is ready.
if [[ -n ${apparmor_features_dir} ]]; then
    apparmor_features_dir="$(validate_apparmor_features_dir "${apparmor_features_dir}")" || exit 1
fi

for snap_revision in "${snap_revisions[@]:-}"; do
    [[ -n ${snap_revision} ]] || continue
    if [[ ! ${snap_revision} =~ ^[a-z0-9-]+:[0-9]+$ ]]; then
        echo "ERROR: --revision '${snap_revision}' must be" \
            "<snap>:<revision>" >&2
        exit 1
    fi
done

# --preseed needs root for the ubuntu-image call (loop mounts of the base
# and snapd snaps, sysfs/securityfs/devtmpfs, chroot -- none of which a
# user namespace can do), so fail fast, before the long pre-image build
# steps, when this account has no privileged path. See the message for
# the scoped wrapper grant.
#
# It also needs a preseed-capable ubuntu-image: the stock one matches
# every local --snap file against the store by digest, which seeds the
# snap ASSERTED and makes preseed install it under the store's
# declaration policy (that is what wedges or fails the build, see
# 20261201-store-assertions-deny-polkit-wedge-seeding.md). The pinned
# build under tools/preseed-builder/ passes --keep-local-snaps-unasserted.
ucd_preseed_image=/usr/local/libexec/ubuntu-core-desktop/ubuntu-image
ui_run=()
if (( preseed == 1 )); then
    if [[ ! -x ${ucd_preseed_image} ]]; then
        cat >&2 <<EOF

*** --preseed needs the preseed-capable ubuntu-image ***
(${ucd_preseed_image} is not installed)

Stock ubuntu-image resolves every local --snap file against the store by
digest. A local snap whose bytes were ever uploaded is seeded ASSERTED,
so preseed installs it under the store declaration's policy and fails
(store state, not this repo, would decide whether the image builds).

Install the pinned build (root-owned, one command):

    tools/preseed-builder/build.sh --install

It clones the pinned ubuntu-image + snapd sources into dev/preseed-builder/
(gitignored), applies tools/preseed-builder/patches, builds, and installs
${ucd_preseed_image}.

Drop --preseed to build an image that seeds on first boot instead.

EOF
        exit 1
    fi
    if ! "${ucd_preseed_image}" snap --help 2>&1 \
        | grep -q -- '--keep-local-snaps-unasserted'; then
        cat >&2 <<EOF

*** the installed ubuntu-image is not preseed-capable ***

${ucd_preseed_image} does not accept --keep-local-snaps-unasserted.
Rebuild it from the pinned sources:

    tools/preseed-builder/build.sh --install --force

EOF
        exit 1
    fi
    ucd_preseed="$(cd "$(dirname "$0")" && pwd)/tools/ucd-preseed"
    # build.sh runs under fakeroot here, where EUID reports 0 even for
    # an unprivileged caller. The wrapper itself is executed with
    # LD_PRELOAD/FAKEROOTKEY stripped, so it sees the real uid; use the
    # real uid here too, or a CI build would call the wrapper directly
    # and fail with "must run as root".
    real_uid=$(awk '/^Uid:/ { print $2 }' /proc/self/status)
    if (( real_uid == 0 )); then
        ui_run=("${ucd_preseed}")
        preseed_wrapper="${ucd_preseed}"
    elif sudo -n -l /usr/local/sbin/ucd-preseed > /dev/null 2>&1; then
        ui_run=(sudo -n /usr/local/sbin/ucd-preseed)
        preseed_wrapper=/usr/local/sbin/ucd-preseed
    elif sudo -n -l "${ucd_preseed}" > /dev/null 2>&1; then
        ui_run=(sudo -n "${ucd_preseed}")
        preseed_wrapper="${ucd_preseed}"
    elif sudo -n true 2> /dev/null; then
        # unconstrained sudo on this machine: still funnel through the
        # wrapper so the signing HOME and the output ownership are handled
        ui_run=(sudo -n "${ucd_preseed}")
        preseed_wrapper="${ucd_preseed}"
    else
        cat >&2 <<EOF

*** --preseed needs root, and this account has no privileged path ***

Preseeding loop-mounts the base and snapd snaps, mounts sysfs,
securityfs and devtmpfs, then chroots into the seed and runs THAT
SEED'S snapd binary as root. None of that works without root (a user
namespace cannot mount those filesystems), and it is the only reason
the build needs it.

To allow exactly this one command (and nothing else), on a machine you
would give root to anyway:

    sudo install -o root -g root -m 0755 tools/ucd-preseed \\
        /usr/local/sbin/ucd-preseed
    echo "\$USER ALL=(root) NOPASSWD: /usr/local/sbin/ucd-preseed" \\
        | sudo tee /etc/sudoers.d/ucd-preseed
    sudo chmod 0440 /etc/sudoers.d/ucd-preseed
    sudo visudo -c

Then re-run the same build. Read this first: the preseed chroot runs
the snapd binary from the seed, so anyone who can write the build's
inputs can run arbitrary code as root through this grant. That is
acceptable on a disposable dev machine or VM; do not grant it on a
shared host. (Never grant NOPASSWD on ubuntu-image itself or on
build.sh - both take arbitrary arguments.)

Preferred alternative that needs no root here: build in a disposable
VM or container that already has root, then boot the image there.

Drop --preseed to build an image that seeds on first boot instead.

EOF
        exit 1
    fi
    # The wrapper resets the environment for the privileged run, so it
    # must be told explicitly to keep the local pkgproxy URL that the
    # non-preseeded ubuntu-image invocation inherits.
    if [[ ${no_pkgproxy} == 0 ]] && pkgproxy_reachable; then
        if ! grep -q -- '--pkgproxy' "${preseed_wrapper}" 2>/dev/null; then
            cat >&2 <<EOF

*** the installed ucd-preseed does not support --pkgproxy ***

${preseed_wrapper} is older than build.sh. Reinstall the root-only
wrapper:

    sudo install -o root -g root -m 0755 tools/ucd-preseed \\
        /usr/local/sbin/ucd-preseed

Or pass --no-pkgproxy to build without the pkgproxy cache.

EOF
            exit 1
        fi
        ui_run+=(--pkgproxy)
    fi
fi

case "${desktop}" in
    gnome)
        if [[ -z ${model_json} ]]; then
            if [[ ${arch} == arm64 ]]; then
                model_json=ubuntu-core-desktop-26-arm64-amd64-dangerous.json
            else
                model_json=ubuntu-core-desktop-26-amd64-dangerous.json
            fi
        fi
        session_wrapper_args=(ubuntu-desktop-session ubuntu:GNOME)
        ;;
    kde)
        if [[ ${arch} == arm64 ]]; then
            echo "--desktop kde is not available for --arch arm64: the KDE snap set (kf6-core26, plasma-core-desktop, plasma-desktop-session) has no arm64 builds." >&2
            exit 1
        fi
        : "${model_json:=ubuntu-core-desktop-kde-26-amd64-dangerous.json}"
        session_wrapper_args=(plasma-desktop-session KDE)
        ;;
    "")
        echo "Missing required --desktop gnome|kde." >&2
        exit 1
        ;;
    *)
        echo "Invalid --desktop '${desktop}' (must be 'gnome' or 'kde')." >&2
        exit 1
        ;;
esac

# --- Snap inputs ------------------------------------------------------
#
# The snaps that make up the image come from the snaps/ cache unless the
# caller passes them explicitly. build-snaps.sh builds every component
# that has a clone in local-sources/ (skipping the ones whose tree has
# not changed since the last build) and downloads the rest from their
# desktop-26-latest releases. CI passes every snap path itself, so the
# defaulting below is a no-op there.
script_dir="$(cd "$(dirname "$0")" && pwd)"
[[ ${snaps_dir} = /* ]] || snaps_dir="${script_dir}/${snaps_dir}"

# Add a snap to extra_snaps unless the caller already passed one for the
# same snap (--snap may point at a hand-built copy elsewhere). Compare
# snap NAMES, not file names: a hand-built copy is normally
# version-stamped ("<name>_<version>.snap"), so a literal file-name
# comparison misses it and ubuntu-image then rejects the image for a
# repeated local snap. Snap names cannot contain '_', so the stem up to
# the first '_' is the name (same normalisation as
# require_provider_snaps below).
extra_snap_provided() {
    local want=$1 f name
    want="${want%.snap}"
    want="${want%%_*}"
    for f in "${extra_snaps[@]:-}"; do
        [[ -n ${f} ]] || continue
        name="$(basename "${f}" .snap)"
        name="${name%%_*}"
        [[ ${name} == "${want}" ]] && return 0
    done
    return 1
}

add_default_snap() {
    local want=$1
    want="${want%.snap}"
    want="${want%%_*}"
    if extra_snap_provided "${want}"; then
        return 0
    fi
    extra_snaps+=("${snaps_dir}/${want}.snap")
}

# Desktop-snaps recipes are built outside this repository. Include a built
# terminal snap from the cache when one is present there (versioned file
# names are accepted; go-build passes its own desktop-snaps paths instead).
add_optional_snap() {
    local want=$1 f newest=""
    want="${want%.snap}"
    want="${want%%_*}"
    if extra_snap_provided "${want}"; then
        return 0
    fi
    for f in "${snaps_dir}/${want}.snap" "${snaps_dir}/${want}"_*.snap; do
        [[ -f ${f} ]] || continue
        if [[ -z ${newest} || ${f} -nt ${newest} ]]; then
            newest="${f}"
        fi
    done
    [[ -n ${newest} ]] || return 0
    extra_snaps+=("${newest}")
}

if [[ ${build_snaps} == 1 ]]; then
    # The fakeroot re-exec must not run this: the outer invocation has
    # already populated the cache, and snapcraft must not run as root.
    if [[ -z ${FAKEROOTKEY:-} ]]; then
        build_snaps_args=(--desktop "${desktop}" --snaps-dir "${snaps_dir}")
        if [[ -n ${upstream} ]]; then
            upstream_lock_dir="${snaps_dir}/.build-state/gnome-upstream"
            "${script_dir}/tools/gnome-upstream-resolve.py" \
                --target "${upstream}" \
                --output-dir "${upstream_lock_dir}"
            build_snaps_args+=(
                --upstream "${upstream}"
                --upstream-lock-dir "${upstream_lock_dir}"
            )
        fi
        "${script_dir}/build-snaps.sh" "${build_snaps_args[@]}"
    fi

    [[ -n ${base_snap} ]]   || base_snap="${snaps_dir}/core26-desktop-variant.snap"
    [[ -n ${gadget_snap} ]] || gadget_snap="${snaps_dir}/pc-desktop.snap"
    [[ -n ${snapd_snap} ]]  || snapd_snap="${snaps_dir}/snapd.snap"

    case "${desktop}" in
        gnome)
            for want in accountsservice provd fprintd bolt geoclue colord \
                        ubuntu-desktop-a11y ubuntu-desktop-session \
                        gnome-desktop-runtime pipewire distrobox \
                        ubuntu-desktop-init; do
                add_default_snap "${want}.snap"
            done
            if [[ ${arch} == amd64 ]]; then
                add_default_snap ubuntu-toolbox-seed.snap
            fi
            # Optional desktop-snaps terminal recipes; connected by
            # gnome_gadget_connections when present.
            add_optional_snap gnome-console.snap
            add_optional_snap terminator.snap
            add_optional_snap ptyxis.snap
            ;;
        kde)
            add_default_snap plasma-core-desktop.snap
            add_default_snap kf6-core26.snap
            add_default_snap distrobox.snap
            if [[ ${arch} == amd64 ]]; then
                add_default_snap ubuntu-toolbox-seed.snap
            fi
            add_default_snap ubuntu-desktop-init.snap
            [[ -n ${kde_session_snap} ]] ||
                kde_session_snap="${snaps_dir}/plasma-desktop-session.snap"
            [[ -n ${kde_plasma_snap} ]] ||
                kde_plasma_snap="${snaps_dir}/plasma-core-desktop.snap"
            ;;
    esac
fi

# network-manager is a store snap in the model, not a component this repo
# downloads, but a locally built one can stand in for it: pass it with
# --network-manager-snap, or leave <snaps-dir>/network-manager.snap from a
# local build. It is then unasserted, so the gadget has to connect it by
# snap name rather than by store ID (see *_gadget_connections).
if [[ -z ${network_manager_snap} && -f ${snaps_dir}/network-manager.snap ]]; then
    network_manager_snap="${snaps_dir}/network-manager.snap"
fi
nm_by_name=0
if [[ -n ${network_manager_snap} ]]; then
    if [[ ! -f ${network_manager_snap} ]]; then
        echo "File not found: ${network_manager_snap}" >&2
        exit 1
    fi
    nm_by_name=1
fi
for f in "${extra_snaps[@]:-}"; do
    name="$(basename "${f}" .snap)"
    name="${name%%_*}"
    [[ ${name} == network-manager ]] && nm_by_name=1
done
if [[ ${nm_by_name} == 1 && -z ${network_manager_snap} ]]; then
    # --snap already carries it; nothing to add, only the gadget differs.
    :
elif [[ -n ${network_manager_snap} ]]; then
    extra_snaps+=("${network_manager_snap}")
fi

if [[ ${waysem} != 1 ]]; then
    if [[ -n ${waysem_snap} || -n ${waysem_snapd_snap} || ${#waysem_apps[@]} -gt 0 ]]; then
        echo "--waysem-snap, --waysem-snapd-snap and --waysem-app require --waysem." >&2
        exit 1
    fi
fi
if [[ ${waysem} == 1 ]]; then
    if [[ -n ${waysem_snapd_snap} && ${snapd_snap_explicit} == 1 ]]; then
        echo "--waysem-snapd-snap cannot be combined with --snapd-snap." >&2
        exit 1
    fi
    if [[ -z ${waysem_snap} ]] && extra_snap_provided waysem; then
        for f in "${extra_snaps[@]:-}"; do
            [[ -n ${f} ]] || continue
            name="$(basename "${f}" .snap)"
            name="${name%%_*}"
            if [[ ${name} == waysem ]]; then
                waysem_snap="${f}"
                break
            fi
        done
    fi
    if [[ -z ${waysem_snap} ]]; then
        if [[ -f ${snaps_dir}/waysem.snap ]]; then
            waysem_snap="${snaps_dir}/waysem.snap"
        else
            newest=""
            for f in "${script_dir}/../waysem/snap/build"/waysem_*_amd64.snap; do
                [[ -f ${f} ]] || continue
                if [[ -z ${newest} || ${f} -nt ${newest} ]]; then
                    newest="${f}"
                fi
            done
            [[ -n ${newest} ]] && waysem_snap="${newest}"
        fi
    fi
    if [[ -z ${waysem_snap} || ! -f ${waysem_snap} ]]; then
        cat >&2 <<'EOF'
ERROR: --waysem needs the waysem snap, but none was found.
Build the waysem snap (../waysem/snap/build.sh) and/or run:
  ./tools/waysem-build-inputs.sh
or pass --waysem-snap <path>.
EOF
        exit 1
    fi
    if ! unsquashfs -cat "${waysem_snap}" meta/snap.yaml 2>/dev/null |
        grep -qx 'name: waysem'; then
        echo "ERROR: --waysem-snap ${waysem_snap} is not the waysem snap." >&2
        exit 1
    fi
    if ! unsquashfs -l "${waysem_snap}" 2>/dev/null |
        grep -q 'bin/waysem-bus$'; then
        echo "ERROR: --waysem-snap ${waysem_snap} has no bin/waysem-bus." >&2
        exit 1
    fi
    if ! extra_snap_provided waysem; then
        extra_snaps+=("${waysem_snap}")
    fi
    if [[ -z ${waysem_snapd_snap} ]]; then
        if [[ ${snapd_snap_explicit} == 1 && -n ${snapd_snap} ]]; then
            waysem_snapd_snap="${snapd_snap}"
        elif [[ -f ${snaps_dir}/waysem-snapd.snap ]]; then
            waysem_snapd_snap="${snaps_dir}/waysem-snapd.snap"
        else
            cat >&2 <<'EOF'
ERROR: --waysem needs the instrumented snapd snap, but none was found.
Build the waysem-instrumentation snapd branch and cache it with:
  ./tools/waysem-build-inputs.sh
or pass --waysem-snapd-snap <path> (or --snapd-snap <path>).
EOF
            exit 1
        fi
    fi
    if [[ ! -f ${waysem_snapd_snap} ]]; then
        echo "File not found: ${waysem_snapd_snap}" >&2
        exit 1
    fi
    if ! unsquashfs -cat "${waysem_snapd_snap}" usr/lib/snapd/snap-exec 2>/dev/null |
        grep -q 'WAYSEM'; then
        echo "ERROR: ${waysem_snapd_snap} does not carry the waysem instrumentation switch;" >&2
        echo "build snapd from the waysem-instrumentation branch (tools/waysem-build-inputs.sh)." >&2
        exit 1
    fi
    snapd_snap="${waysem_snapd_snap}"
    for app in ${waysem_apps[@]+"${waysem_apps[@]}"}; do
        app_snap=""
        for f in "${extra_snaps[@]:-}"; do
            [[ -n ${f} ]] || continue
            stem="$(basename "${f}" .snap)"
            if [[ ${stem%%_*} == "${app}" ]]; then
                app_snap="${f}"
                break
            fi
        done
        if [[ -z ${app_snap} ]]; then
            echo "--waysem-app ${app}: pass its snap with --snap." >&2
            exit 1
        fi
        app_plugs="$(snap_plugs "${app_snap}")"
        found=0
        for plug in desktop wayland x11; do
            if grep -qx "${plug}" <<<"${app_plugs}"; then
                waysem_pairs+=("${app}:${plug}")
                found=1
            fi
        done
        if ((found == 0)); then
            echo "--waysem-app ${app}: no desktop/wayland/x11 plug in ${app_snap}." >&2
            exit 1
        fi
    done
fi

if [[ ${autologin} == 1 && -z ${user} ]]; then
    echo "--autologin requires --user <name> to be set." >&2
    exit 1
fi
if [[ -n ${password} && -z ${user} ]]; then
    echo "--password requires --user <name> to be set." >&2
    exit 1
fi
if [[ -n ${user} && -z ${password} ]]; then
    echo "--user requires --password <password> to be set." >&2
    exit 1
fi
# The username is interpolated below into sudoers.d filenames, the
# extrausers passwd/shadow/group records, unit files and generated
# shell snippets, so restrict it to a POSIX login name before anything
# is written: a lowercase letter or underscore first, then lowercase
# letters, digits, underscores or hyphens, at most 32 characters. This
# one rule blocks shell metacharacters in the generated scripts,
# passwd/shadow record corruption via ':' or newlines, and path
# traversal in the sudoers.d/<user> filenames (no '.', '/' or ':').
if [[ -n ${user} && ! ${user} =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
    echo "Invalid --user '${user}': must be a POSIX login name (a lowercase letter or underscore first, then lowercase letters, digits, underscores or hyphens; 1-32 characters)." >&2
    exit 1
fi
if [[ ${desktop} == kde && -z ${kde_session_snap} ]]; then
    echo "--desktop kde requires --kde-session-snap <path>." >&2
    exit 1
fi
if [[ ${desktop} != kde && -n ${kde_session_snap} ]]; then
    echo "--kde-session-snap is only valid with --desktop kde." >&2
    exit 1
fi
if [[ ${desktop} == kde && -z ${kde_plasma_snap} ]]; then
    echo "--desktop kde requires --kde-plasma-snap <path>." >&2
    exit 1
fi
if [[ ${desktop} != kde && -n ${kde_plasma_snap} ]]; then
    echo "--kde-plasma-snap is only valid with --desktop kde." >&2
    exit 1
fi
if [[ -z ${model_account_key} ]]; then
    echo "Missing required --model-account-key <path>." >&2
    echo "See 'build.sh --help' for how to obtain one." >&2
    exit 1
fi
if [[ -z ${base_snap} ]]; then
    echo "Missing required --base-snap <path>." >&2
    exit 1
fi
if [[ -z ${gadget_snap} ]]; then
    echo "Missing required --gadget-snap <path>." >&2
    exit 1
fi
if [[ -z ${snapd_snap} ]]; then
    echo "Missing required --snapd-snap <path>." >&2
    exit 1
fi
if [[ -n ${ssh_host_key} && ! -e "${ssh_host_key}.pub" ]]; then
    echo "File not found: ${ssh_host_key}.pub (--ssh-host-key expects a" >&2
    echo "private key path with a matching '.pub' file alongside it)" >&2
    exit 1
fi
for f in "${model_account_key}" "${base_snap}" "${gadget_snap}" "${snapd_snap}" "${ssh_host_key}" "${model_json}" "${kde_session_snap}" "${kde_plasma_snap}" "${extra_snaps[@]:-}"; do
    if [[ -n "${f}" && ! -e "${f}" ]]; then
        echo "File not found: ${f}" >&2
        exit 1
    fi
done

# ubuntu-image resolves the store snaps in the model (pc-kernel, the
# core26/core24/bare bases, mesa-2404, network-manager, ...) from the
# Snap Store on EVERY image build - the snaps/ cache only covers the
# component snaps. A locally running pkgproxy (https://github.com/
# zygoon/pkgproxy) caches those; when it is not reachable, say so
# prominently BEFORE the multi-gigabyte downloads, with a pause on a
# terminal so the warning cannot scroll away unnoticed. Strictly
# informational: --no-pkgproxy silences it (CI), and a build without
# the proxy still completes. The same probe decides whether the preseed
# wrapper forwards SNAPPY_FORCE_API_URL (see below).
if [[ ${no_pkgproxy} == 0 && -z ${FAKEROOTKEY:-} ]]; then
    if ! pkgproxy_reachable; then
        cat >&2 <<'EOF'

*** pkgproxy not reachable on localhost:3142 ***

This build will download ~1GB+ of snaps from the Snap Store
(pc-kernel, core26/core24/bare, mesa-2404, network-manager, ...),
and will do so again on EVERY image build.

Fix: start pkgproxy on the host (snap install pkgproxy), or from a
Workshop container connect its tunnel first (see docs/workshop.md,
"Optional: reuse the host pkgproxy"). Or pass --no-pkgproxy to
acknowledge the downloads and silence this warning.

EOF
        if [[ -t 0 ]]; then
            echo "Continuing in 10s - Ctrl-C to abort and fix." >&2
            sleep 10
        fi
    fi
fi

if [[ -z ${FAKEROOTKEY:-} ]]; then
    exec fakeroot -- "$0" "${orig_args[@]}"
fi

if [[ ${debug} == 1 ]]; then
    cmdline_extra="snapd.debug=1 systemd.log_target=console systemd.journald.forward_to_console=1 console=${serial_console},115200n8"
fi

BUILD_DIR="${build_dir}"
case "${BUILD_DIR}" in
    /*)
        # An external absolute build dir (e.g. the arm64 CI's /mnt
        # workspace): its parent is not writable by the build user, so
        # removing the directory itself would fail with EACCES -- empty
        # the directory and keep it instead.
        mkdir -p "${BUILD_DIR}"
        find "${BUILD_DIR}" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
        ;;
    *)
        rm -rf "${BUILD_DIR}"
        mkdir -p "${BUILD_DIR}"
        ;;
esac

rm -rf "${BUILD_DIR}/squashfs-root" "${BUILD_DIR}/gadget.snap"
if (( preseed == 1 )) && [[ -z ${apparmor_features_dir} ]]; then
    generate_apparmor_features || exit 1
fi
unsquashfs -no-progress -d "${BUILD_DIR}/squashfs-root" "${gadget_snap}"
printf '%s\n' "${cmdline_extra}" \
  | tee "${BUILD_DIR}/squashfs-root/cmdline.extra" > /dev/null
# Model base is core26-desktop (built from core-base-desktop), so the
# gadget must declare the same base or ubuntu-image rejects it.
sed -i \
  -e 's/^base: core26$/base: core26-desktop/' \
  -e 's/^base: core24-desktop$/base: core26-desktop/' \
  "${BUILD_DIR}/squashfs-root/meta/snap.yaml"
sed -i 's/listen-address: 127.0.0.1/listen-address: 0.0.0.0/' "${BUILD_DIR}/squashfs-root/meta/gadget.yaml"

# --seed-size overrides the gadget's ubuntu-seed declaration. That
# declaration is the authority snapd validates the installed partition
# against, and ubuntu-seed is the only build-time partition, so it also
# sets the minimum image size. Patch the text (not via
# a YAML round-trip) so the rationale comments in the gadget survive.
if [[ -n ${seed_size} ]]; then
    python3 - "${BUILD_DIR}/squashfs-root/meta/gadget.yaml" "${seed_size}" <<'PYEOF'
import re
import sys

path, size = sys.argv[1], sys.argv[2]
lines = open(path).read().splitlines(keepends=True)
try:
    start = next(i for i, line in enumerate(lines)
                 if line.strip() == "- name: ubuntu-seed")
except StopIteration:
    sys.exit("build.sh: --seed-size: no ubuntu-seed structure in %s" % path)
for i in range(start + 1, len(lines)):
    match = re.match(r"^(\s*)size:\s*\S+", lines[i])
    if match:
        lines[i] = "%ssize: %s\n" % (match.group(1), size)
        break
else:
    sys.exit("build.sh: --seed-size: no size: line after ubuntu-seed in %s"
             % path)
open(path, "w").writelines(lines)
PYEOF
    echo "Overriding the gadget's ubuntu-seed declaration: ${seed_size}"
fi

if [[ ${desktop} == gnome ]]; then
    require_provider_snaps
fi
require_toolbox_snaps
"${desktop}_gadget_connections" "${BUILD_DIR}/squashfs-root/meta/gadget.yaml" "${nm_by_name}"
if [[ ${waysem} == 1 ]]; then
    waysem_instrument_gadget "${BUILD_DIR}/squashfs-root/meta/gadget.yaml" \
        "${session_wrapper_args[0]}" ${waysem_pairs[@]+"${waysem_pairs[@]}"}
fi
mksquashfs "${BUILD_DIR}/squashfs-root" "${BUILD_DIR}/gadget.snap" -no-progress -noappend -comp zstd -Xcompression-level 1

rm -rf "${BUILD_DIR}/squashfs-root" "${BUILD_DIR}/custom-core.snap"
unsquashfs -no-progress -d "${BUILD_DIR}/squashfs-root" "${base_snap}"
if [[ ${desktop} == gnome ]]; then
    assert_single_a11y_bus_provider "${BUILD_DIR}/squashfs-root"
fi
# The systemd user manager reads /etc/environment.d/*.conf when it
# starts, before any user service. The pipewire snap binds its sockets
# in the host runtime directory (/run/user/<uid>), and the session
# helper publishes the same value only once the desktop session is up -
# too late for user services that start at default.target (e.g.
# snap.myna.myna on a cold boot). Set it here so every user service
# inherits it from the manager. ${XDG_RUNTIME_DIR} is expanded by
# systemd's environment generator, not by this shell (hence the quoted
# heredoc).
# /etc is seeded at first boot from the factory writable tree
# (usr/share/factory/writable/system-data/etc), so write the file to
# both the base rootfs and the factory seed.
for environment_d_dir in \
  "${BUILD_DIR}/squashfs-root/etc/environment.d" \
  "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/environment.d"
do
  mkdir -p "${environment_d_dir}"
  cat > "${environment_d_dir}/90-pipewire.conf" << 'EOF'
PIPEWIRE_RUNTIME_DIR=${XDG_RUNTIME_DIR}
EOF
done
# Polkit 127 uses this socket-activated helper instead of requiring the
# polkit-agent-helper-1 binary to be setuid root. /etc is seeded from the
# factory writable tree, so enable the socket there for the first boot.
polkit_socket_wants="${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/systemd/system/sockets.target.wants"
mkdir -p "${polkit_socket_wants}"
ln -sfn /usr/lib/systemd/system/polkit-agent-helper.socket \
  "${polkit_socket_wants}/polkit-agent-helper.socket"
# cups-browsed is disabled on the GNOME image: the Settings > Printers
# device list comes from CUPS DNS-SD/Avahi discovery (lpinfo -v dnssd),
# while the cups snap's run-cups-browsed config sets
# BrowseRemoteProtocols "dnssd cups" and CreateIPPPrinterQueues All,
# which mirrors local queues into implicitclass ghost printers and
# triggers a cupsd->colord AddProfile AppArmor denial. The drop-in
# skips the snap unit unless the opt-in marker file exists. /etc is
# seeded at first boot from the factory writable tree, so write it to
# both copies.
if [[ ${desktop} == gnome ]]; then
  for cups_browsed_systemd_dir in \
    "${BUILD_DIR}/squashfs-root/etc/systemd/system" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/systemd/system"
  do
    cups_browsed_dropin_dir="${cups_browsed_systemd_dir}/snap.cups.cups-browsed.service.d"
    mkdir -p "${cups_browsed_dropin_dir}"
    cat > "${cups_browsed_dropin_dir}/override.conf" <<'EOF'
[Unit]
# cups-browsed is intentionally not started on this image: the
# Settings > Printers device list comes from CUPS DNS-SD/Avahi
# discovery, while the cups snap's cups-browsed config mirrors
# local queues into implicitclass ghost printers. Create this
# marker file to opt back in.
ConditionPathExists=/etc/ucd-cups-browsed-enabled
EOF
  done
fi
# /etc/ssh and /root are writable-paths, seeded at first boot from
# usr/share/factory/writable/system-data/{etc/ssh,root} (see the
# gdm3/sudoers handling below) -- so the squashfs's own /etc/ssh and
# /root/.ssh are shadowed at runtime and never take effect unless we
# also write into the factory copies used to seed them.
for etc_ssh_dir in \
  "${BUILD_DIR}/squashfs-root/etc/ssh" \
  "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/ssh"
do
  if [[ -n ${ssh_host_key} ]]; then
    cp "${ssh_host_key}" "${etc_ssh_dir}/ssh_host_ed25519_key"
    cp "${ssh_host_key}.pub" "${etc_ssh_dir}/ssh_host_ed25519_key.pub"
    # sshd refuses to load a private host key that is group/world readable
    # ("Permissions ... too open"), so the copy must be locked down
    # regardless of the source file's permissions on disk.
    chmod 600 "${etc_ssh_dir}/ssh_host_ed25519_key"
    chmod 644 "${etc_ssh_dir}/ssh_host_ed25519_key.pub"
    tee -a "${etc_ssh_dir}/sshd_config" > /dev/null << 'EOF'
HostKey /etc/ssh/ssh_host_ed25519_key
PermitRootLogin yes
EOF
  else
    # No baked host key: sshd-keygen.service generates the default key
    # set on first boot, so no HostKey directive is added.
    tee -a "${etc_ssh_dir}/sshd_config" > /dev/null << 'EOF'
PermitRootLogin yes
EOF
  fi
done

for root_home_dir in \
  "${BUILD_DIR}/squashfs-root/root" \
  "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/root"
do
  mkdir -p "${root_home_dir}/.ssh"
  chmod 700 "${root_home_dir}/.ssh"
  if [[ -n ${ssh_authorized_keys} ]]; then
    cp "${ssh_authorized_keys}" "${root_home_dir}/.ssh/authorized_keys"
    chmod 600 "${root_home_dir}/.ssh/authorized_keys"
  fi
done

# Only set root's password when --root-password is given; without it, root
# keeps the locked password the base snap ships with, so no password
# is ever hardcoded or defaulted here.
if [[ -n ${root_password} ]]; then
  # hash_password pipes the password to openssl and validates the
  # result: an openssl failure or empty/malformed output aborts the
  # build instead of baking a broken root password entry.
  if ! pw="$(hash_password "${root_password}")"; then
    echo "Failed to hash --root-password: openssl produced no valid SHA-512 crypt hash." >&2
    exit 1
  fi
  usermod --prefix "$(realpath -m "${BUILD_DIR}/squashfs-root")" --password "${pw}" root
fi

# fix the serial console (port is arch-dependent: ttyS0 / ttyAMA0)
./fix-console "${BUILD_DIR}/squashfs-root" "${serial_console}"

if [[ ${desktop} == gnome ]]; then
  # Snapd validates homedirs in initramfs, before the regular root is
  # available. Configure it after seeding, once the path can be created.
  gdm_homedirs_unit="${BUILD_DIR}/squashfs-root/usr/lib/systemd/system/gdm-homedirs.service"
  mkdir -p "$(dirname "${gdm_homedirs_unit}")"
  cat > "${gdm_homedirs_unit}" <<'EOF'
[Unit]
Description=Configure GDM home directories in Snapd
Requires=snapd.seeded.service
After=snapd.seeded.service
Before=gdm.service

[Service]
Type=oneshot
ExecStartPre=/usr/bin/mkdir -p /run/gdm3/home
ExecStart=/usr/bin/snap set system homedirs=/run/gdm3/home
RemainAfterExit=yes
EOF
  gdm_dropin_dir="${BUILD_DIR}/squashfs-root/usr/lib/systemd/system/gdm.service.d"
  mkdir -p "${gdm_dropin_dir}"
  cat > "${gdm_dropin_dir}/gdm-homedirs.conf" <<'EOF'
[Unit]
Requires=gdm-homedirs.service
After=gdm-homedirs.service
EOF
  for gdm_conf in \
    "${BUILD_DIR}/squashfs-root/etc/writable/gdm3/custom.conf" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/writable/gdm3/custom.conf"
  do
    # The fat base and the thin desktop variant both ship this file;
    # the stock core26 (cloud-init variant) base does not. crudini
    # cannot create files (it dies with ENOENT, fatal under set -e --
    # notes/todo/20261112-fix-autologin-regression.txt), so seed the
    # stock Debian content when the base omits it: the keys below then
    # land in the same file GDM reads on every base shape, and the
    # factory copy seeds /etc/writable/gdm3/custom.conf (the
    # /etc/gdm3/custom.conf symlink target) at first boot.
    if [[ ! -e ${gdm_conf} ]]; then
      mkdir -p "$(dirname "${gdm_conf}")"
      cat > "${gdm_conf}" <<'EOF'
# GDM configuration storage
#
# See /usr/share/gdm/gdm.schemas for a list of available options.

[daemon]

# Enabling automatic login
#  AutomaticLoginEnable = true
#  AutomaticLogin = user1

# Enabling timed login
#  TimedLoginEnable = true
#  TimedLogin = user1
#  TimedLoginDelay = 10

[security]

[debug]
# Uncomment the line below to turn on debugging
# More verbose logs
# Additionally lets the X server dump core if it crashes
#Enable=true
EOF
    fi
    # With a build-time user the account is pre-provisioned in the
    # extrausers DB (below), so GDM's initial setup has nothing to do --
    # disable it to keep GDM on the plain greeter. Without --user, first
    # boot must run GDM's initial-setup session, which launches the
    # ubuntu-desktop-init first-boot wizard (via the variant's
    # gnome-initial-setup.service, which starts the provd snap's daemon
    # and execs the UI), so InitialSetupEnable is left at
    # its gdm.schemas default (true).
    if [[ -n ${user} ]]; then
      crudini --set "${gdm_conf}" daemon InitialSetupEnable false
    fi
    if [[ ${autologin} == 1 ]]; then
      crudini --set "${gdm_conf}" daemon AutomaticLoginEnable true
      crudini --set "${gdm_conf}" daemon AutomaticLogin "${user}"
    fi
  done
  rm -f \
    "${BUILD_DIR}/squashfs-root/usr/share/wayland-sessions/plasma-desktop-session.desktop" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/usr/share/wayland-sessions/plasma-desktop-session.desktop"
else
  kde_sddm_integration "${BUILD_DIR}/squashfs-root" "${kde_session_snap}" "${kde_plasma_snap}"
  # Same gating as GNOME's InitialSetupEnable above: with a build-time
  # user, the account is pre-provisioned in the extrausers DB (below)
  # before SDDM starts, so there's nothing for the first-boot wizard to
  # do. Without --user, wire up plasma-setup so first boot can create
  # the account instead.
  if [[ -z ${user} ]]; then
    kde_plasma_setup_integration "${BUILD_DIR}/squashfs-root" "${kde_session_snap}"
  fi
  rm -f \
    "${BUILD_DIR}/squashfs-root/usr/share/wayland-sessions/ubuntu-desktop-session.desktop" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/usr/share/wayland-sessions/ubuntu-desktop-session.desktop"
  # The thin core26-desktop variant bakes the GNOME session entry under
  # the name ubuntu.desktop (a symlink into gnome-desktop-runtime,
  # which the KDE model does not seed): like the fat base's
  # ubuntu-desktop-session.desktop above, it would offer a session that
  # cannot start. Remove it from both trees (the GNOME branch keeps it).
  rm -f \
    "${BUILD_DIR}/squashfs-root/usr/share/wayland-sessions/ubuntu.desktop" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/usr/share/wayland-sessions/ubuntu.desktop"
fi
# /etc/sudoers.d is a writable-path, seeded at first boot from
# usr/share/factory/writable/system-data/etc/sudoers.d, so the
# squashfs's own /etc/sudoers.d is shadowed at runtime. Write to both,
# like the gdm3 custom.conf above, and use the 0440 mode sudoers
# requires.
# Username-dependent tree edits start below (sudoers.d entry, then the
# extrausers seeding). Before any of them is written, reject --user
# values that collide with what the image already contains: names of
# baked system identities (gdm/geoclue/pipewire/rtkit, sddm via
# its sysusers.d entry, stock accounts) and uid/gid 1000 or the
# 100000-165535 subuid/subgid range the first account is expected to
# claim. The syntax check above ran before the tree existed; these need
# the built tree, so they run here, after the last sysusers bake.
if [[ -n ${user} ]]; then
  for account_db in \
    "${BUILD_DIR}/squashfs-root/etc/passwd" \
    "${BUILD_DIR}/squashfs-root/etc/group" \
    "${BUILD_DIR}/squashfs-root/var/lib/extrausers/passwd" \
    "${BUILD_DIR}/squashfs-root/var/lib/extrausers/group" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/passwd" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/group" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/var/lib/extrausers/passwd" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/var/lib/extrausers/group"
  do
    [[ -f ${account_db} ]] || continue
    # ${user} passed the allowlist, so it cannot contain grep
    # metacharacters; this is a plain name match.
    if grep -q "^${user}:" "${account_db}"; then
      echo "Refusing to seed --user '${user}': name already present in ${account_db}." >&2
      exit 1
    fi
  done
  if awk -F: '$3 == 1000 { found=1; exit } END { exit !found }' \
      "${BUILD_DIR}/squashfs-root/etc/passwd" \
      "${BUILD_DIR}/squashfs-root/etc/group" \
      "${BUILD_DIR}/squashfs-root/var/lib/extrausers/passwd" \
      "${BUILD_DIR}/squashfs-root/var/lib/extrausers/group"
  then
    echo "Refusing to seed --user '${user}': uid/gid 1000 is already taken in the built tree." >&2
    exit 1
  fi
  # The new account claims subuid/subgid 100000-165535 (start + 65536
  # entries, the standard first-user allocation); abort if any existing
  # numeric entry in the built tree's subid files overlaps that range.
  for subid_file in \
    "${BUILD_DIR}/squashfs-root/etc/subuid" \
    "${BUILD_DIR}/squashfs-root/etc/subgid" \
    "${BUILD_DIR}/squashfs-root/var/lib/extrausers/subuid" \
    "${BUILD_DIR}/squashfs-root/var/lib/extrausers/subgid"
  do
    [[ -f ${subid_file} ]] || continue
    if awk -F: -v ns=100000 -v ne=165535 \
        '$2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ { if ($2 <= ne && $2 + $3 - 1 >= ns) { found=1; exit } } END { exit !found }' \
        "${subid_file}"
    then
      echo "Refusing to seed --user '${user}': subuid/subgid range 100000-165535 overlaps an existing entry in ${subid_file}." >&2
      exit 1
    fi
  done
fi

if [[ -n ${user} ]]; then
  for sudoers_dir in \
    "${BUILD_DIR}/squashfs-root/etc/sudoers.d" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/sudoers.d"
  do
    tee "${sudoers_dir}/${user}" >/dev/null <<EOF
${user} ALL=(ALL) NOPASSWD: ALL
EOF
    chmod 0440 "${sudoers_dir}/${user}"
  done
fi

# --user provisioning without cloud-init: the thin core26-desktop base
# ships no cloud-init, so a build-cloud-init.sh seed.iso would be
# silently ignored on it (no consumer). Instead the account is seeded
# directly into the extrausers DB at build time -- the same DB that
# cloud-init's `useradd --extrausers` used to populate at first boot and
# that the first-boot wizard's adduser writes: first account gets
# uid/gid 1000, a group of the same name, membership in the pre-seeded
# sudo group, /bin/bash shell and a /home/<user> home, and the standard
# subuid/subgid range. The password uses the same openssl passwd -6
# SHA-512-crypt form as --root-password above, with the same last-change
# day count a fresh useradd records. /var/lib/extrausers is a writable
# path like /etc, so write both the squashfs copy and the factory seed
# (the dual-write the sudoers.d block above uses).
if [[ -n ${user} ]]; then
  user_uid=1000
  user_gid=1000
  # Same stdin-piped, validated hashing as --root-password above: an
  # openssl failure or empty/malformed output aborts the build instead
  # of seeding an empty (nullok-unlockable) shadow hash.
  if ! user_pw_hash="$(hash_password "${password}")"; then
    echo "Failed to hash --password: openssl produced no valid SHA-512 crypt hash." >&2
    exit 1
  fi
  user_lastchg=$(( $(date -u +%s) / 86400 ))
  for extrausers_dir in \
    "${BUILD_DIR}/squashfs-root/var/lib/extrausers" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/var/lib/extrausers"
  do
    printf '%s:x:%s:%s::/home/%s:/bin/bash\n' \
      "${user}" "${user_uid}" "${user_gid}" "${user}" \
      >> "${extrausers_dir}/passwd"
    printf '%s:%s:%s:0:99999:7:::\n' \
      "${user}" "${user_pw_hash}" "${user_lastchg}" \
      >> "${extrausers_dir}/shadow"
    printf '%s:x:%s:\n' "${user}" "${user_gid}" \
      >> "${extrausers_dir}/group"
    printf '%s:!::\n' "${user}" >> "${extrausers_dir}/gshadow"
    printf '%s:100000:65536\n' "${user}" >> "${extrausers_dir}/subuid"
    printf '%s:100000:65536\n' "${user}" >> "${extrausers_dir}/subgid"
    # The factory-seeded group file ships `sudo:x:27:` with an empty
    # member list; append --user to it (cloud-init's groups: [sudo]
    # equivalent).
    sed -i "s|^sudo:x:27:\$|sudo:x:27:${user}|" "${extrausers_dir}/group"
  done

  # The old cloud-init seed set the hostname from its meta-data
  # (local-hostname: core-desktop); bake the same default into
  # /etc/writable/hostname (which /etc/hostname symlinks to), in both
  # copies like the gdm3 custom.conf above.
  for hostname_file in \
    "${BUILD_DIR}/squashfs-root/etc/writable/hostname" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/writable/hostname"
  do
    printf 'core-desktop\n' > "${hostname_file}"
  done

  # cloud-init's ssh_pwauth: true equivalent: sshd's default is
  # password-auth enabled, but make it explicit next to the
  # PermitRootLogin line the ssh host key block above appends.
  for sshd_config in \
    "${BUILD_DIR}/squashfs-root/etc/ssh/sshd_config" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/ssh/sshd_config"
  do
    printf 'PasswordAuthentication yes\n' >> "${sshd_config}"
  done

  # --ssh-authorized-keys for --user: /home is user-data, NOT factory-
  # seedable (the factory producer rejects nonempty homes), so the keys
  # cannot be written into the home at build time. Stage them under
  # /etc/ssh (a writable path, seeded from the factory copy like
  # sshd_config above) and let the oneshot below install them into the
  # home on first boot.
  if [[ -n ${ssh_authorized_keys} ]]; then
    for authorized_keys_dir in \
      "${BUILD_DIR}/squashfs-root/etc/ssh/authorized_keys.d" \
      "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/ssh/authorized_keys.d"
    do
      mkdir -p "${authorized_keys_dir}"
      install -m 0600 "${ssh_authorized_keys}" \
        "${authorized_keys_dir}/${user}"
    done
  fi

  # /home is user-data rather than factory-seedable, so the home of the
  # pre-provisioned account is populated by this first-boot oneshot
  # instead of at build time: create /home/<user> from /etc/skel,
  # install the staged authorized keys (if any), and chown everything to
  # the uid/gid of the extrausers entry seeded above (resolved at
  # runtime via NSS rather than hardcoded). Idempotent via a marker in
  # /root/provision-user-home -- NOT in the home itself, which the user
  # could delete to re-trigger a root copy/chown/key-install over a home
  # they have since modified. /root is a writable area (bind-mounted
  # from the image's writable partition by ubuntu-image) and root-only
  # (mode 0700); an arbitrary /var/lib subpath would NOT be writable
  # here -- the rootfs is read-only and only gadget-declared writable
  # paths get bind mounts.
  # Written to /etc/systemd/system in both copies (the factory one is
  # what first boot actually seeds /etc from) and enabled for
  # multi-user.target, which is reached before sshd/gdm/sddm serve
  # logins.
  for systemd_dir in \
    "${BUILD_DIR}/squashfs-root/etc/systemd/system" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data/etc/systemd/system"
  do
    tee "${systemd_dir}/provision-user-home.service" >/dev/null <<EOF
[Unit]
Description=Populate home directory for the pre-provisioned ${user} account
# /home is user-data (not factory-seedable), so the home of the account
# seeded into the extrausers DB at build time is created on first boot.
ConditionPathExists=!/root/provision-user-home/${user}.done
After=local-fs.target
# Order before every login path that could race the provisioning:
# GDM and sshd, plus SDDM for the KDE images. SDDM's autologin is
# sddm.conf state consumed by sddm.service itself (there is no separate
# sddm-autologin.service unit in this image), so Before=sddm.service
# covers it.
Before=gdm.service sddm.service sshd.service

[Service]
Type=oneshot
RemainAfterExit=yes
# The marker directory is root-only (inside root's home), so the user
# cannot pre-create or remove markers.
ExecStart=/usr/bin/install -d -m 0700 /root/provision-user-home
# One script for all home-populating steps so the skip below really
# skips: an already-populated home (a pre-provisioned factory tree, or
# a rerun after the marker was lost) is left untouched with a journal
# notice instead of being copied/chowned over. The .ssh symlink check
# sits immediately before the key install: any PRE-EXISTING home is
# already covered by the skip rule, so this closes the in-run window
# between the skip check and the write (a symlink appearing under a
# fresh home during the skel copy) -- refusing to write keys through a
# user-controlled link as root. The NSS lookup result is checked before
# the chown so a missing/renamed account fails the unit instead of
# chowning to an empty uid:gid.
ExecStart=/bin/sh -c 'set -e; if [ -d /home/${user} ] && [ -n "\$\$(ls -A /home/${user} 2>/dev/null)" ]; then echo "provision-user-home: /home/${user} already exists and is not empty; leaving it untouched"; exit 0; fi; mkdir -p /home/${user}; if [ -d /etc/skel ]; then cp -a /etc/skel/. /home/${user}/; fi; if [ -f /etc/ssh/authorized_keys.d/${user} ]; then if [ -L /home/${user}/.ssh ]; then echo "provision-user-home: /home/${user}/.ssh is a symlink; refusing to write keys through it" >&2; exit 1; fi; mkdir -p /home/${user}/.ssh && cp /etc/ssh/authorized_keys.d/${user} /home/${user}/.ssh/authorized_keys && chmod 600 /home/${user}/.ssh/authorized_keys; fi; uid=\$\$(getent passwd ${user} | cut -d: -f3); gid=\$\$(getent group ${user} | cut -d: -f3); if [ -z "\$\${uid}" ] || [ -z "\$\${gid}" ]; then echo "provision-user-home: cannot resolve uid/gid of ${user} via NSS; refusing to chown" >&2; exit 1; fi; chown -R "\$\${uid}:\$\${gid}" /home/${user}'
# Mark done only after the run above succeeded (including the skip
# path), so a boot either provisions or records that nothing was needed.
ExecStart=/usr/bin/touch /root/provision-user-home/${user}.done
EOF
    mkdir -p "${systemd_dir}/multi-user.target.wants"
    ln -sfn ../provision-user-home.service \
      "${systemd_dir}/multi-user.target.wants/provision-user-home.service"
  done
fi

# --bake-coredumps: a session shell runs under the systemd user
# manager, which inherits RLIMIT_CORE from PID 1 (0), so the limits.d
# entries that cover PAM sessions never apply to it and the kernel
# writes no core. The image's own coredump.conf.d/ubuntu-core.conf
# sets Storage=none; a zz- drop-in sorts after it (and after the
# factory copy is seeded).
if [[ ${bake_coredumps} == 1 ]]; then
  for coredump_root in \
    "${BUILD_DIR}/squashfs-root" \
    "${BUILD_DIR}/squashfs-root/usr/share/factory/writable/system-data"
  do
    mkdir -p "${coredump_root}/etc/systemd/coredump.conf.d" \
      "${coredump_root}/etc/systemd/system.conf.d"
    printf '[Coredump]\nStorage=external\nProcessSizeMax=2G\n' \
      > "${coredump_root}/etc/systemd/coredump.conf.d/zz-coredumps.conf"
    printf '[Manager]\nDefaultLimitCORE=infinity\n' \
      > "${coredump_root}/etc/systemd/system.conf.d/zz-coredumps.conf"
  done
fi

# GNOME and KDE connections are declared in gadget.yaml and applied
# during image seeding by snapd.

# Bake a permanent, build-time equivalent of the
# tools/confined-autologin-test.sh runtime shim. GDM's Wayland session
# launcher (gdm-wayland-session, used for both autologin AND real
# password-prompt logins on X-GDM-SessionRegisters=true sessions like
# ours) unconditionally execs the literal `gnome-session` binary on
# PATH -- it does NOT run the .desktop file's own Exec= (which is
# core-desktop-session-wrapper.sh) and does NOT consult AccountsService's
# Session= key (see notes/library/gdm-graphical-session.txt). Without
# this shim, ANY login (not just --autologin) launches the plain
# unconfined upstream gnome-session, which then falls back to guessing
# a default session (observed to be "ubuntu" regardless of which
# desktop was actually built) instead of the confined session actually
# installed -- so this must be installed in every GNOME image, including
# images where the first user is created during first-boot setup. The
# greeter and GDM's initial-setup session (which launches the
# ubuntu-desktop-init first-boot wizard) run under separate system
# accounts, so exempt their roles rather than baking the build-time user
# into the shim. GDM may run initial setup as the static
# "gnome-initial-setup" account or as its own transient
# "gnome-initial-setup-<n>" account, hence both patterns.
#
# The $SNAP_NAME check is required to avoid an infinite-loop-shaped bug:
# the confined ubuntu-desktop-session snap's own run-session.sh ends by
# calling plain `gnome-session` again to actually launch the session -
# and since this shim intercepts *every* invocation of that path, that
# internal, already-confined call would otherwise re-enter the wrapper
# and re-invoke `snap run ubuntu-desktop-session` a second time, this
# time from inside its own confinement. That second, confined `snap run`
# cannot read /sys/kernel/security/apparmor/features or
# /var/lib/snapd/system-key (AppArmor denies it), so its client-computed
# system-key comes back empty and is reported to snapd as a mismatch,
# triggering a security-profile regeneration (including snap-confine's
# own profile) concurrently with the still-launching session, which
# kills it ("cannot join mount namespace of pid 1") - see
# notes/todo/20260917-autologin-confined-session-timeout.txt for the
# full root-cause chain. $SNAP_NAME is set for every confined process,
# so checking it lets the internal call through to the real binary
# instead of looping back through the wrapper.
if [[ ${desktop} == gnome ]]; then
  # The shim only applies to fat bases that still ship the real
  # /usr/bin/gnome-session binary. The thin core26-desktop variant
  # (core-base-variant) does not: there, GDM's session launch is
  # re-homed to /usr/libexec/gnome-content-launch --session-dispatch
  # (wired up by the base's own gdm.service.d/50-gnome-content.conf
  # drop-in), so there is nothing to wrap. Skip bases that already
  # carry the wrapped pair too: the variant ships the dispatch script
  # AND gnome-session.real as a gnome-content-launch alias (the fat
  # built-image state), and mv-ing the dispatch script onto the alias
  # would leave gnome-session.real exec-ing itself for gdm accounts.
  if [[ -e ${BUILD_DIR}/squashfs-root/usr/bin/gnome-session &&
        ! -e ${BUILD_DIR}/squashfs-root/usr/bin/gnome-session.real &&
        ! -L ${BUILD_DIR}/squashfs-root/usr/bin/gnome-session.real ]]; then
  mv "${BUILD_DIR}/squashfs-root/usr/bin/gnome-session" "${BUILD_DIR}/squashfs-root/usr/bin/gnome-session.real"
  tee "${BUILD_DIR}/squashfs-root/usr/bin/gnome-session" > /dev/null << EOF
#!/bin/sh
if [ -n "\$SNAP_NAME" ]; then
  exec /usr/bin/gnome-session.real "\$@"
else
  case "\$(id -un)" in
    gdm|gdm-greeter|gdm-greeter-[0-9]*|gnome-initial-setup|gnome-initial-setup-[0-9]*)
      exec /usr/bin/gnome-session.real "\$@"
      ;;
    *)
      exec /usr/bin/core-desktop-session-wrapper.sh ${session_wrapper_args[*]}
      ;;
  esac
fi
EOF
  chmod 0755 "${BUILD_DIR}/squashfs-root/usr/bin/gnome-session"
  fi
fi

mksquashfs "${BUILD_DIR}/squashfs-root" "${BUILD_DIR}/custom-core.snap" -no-progress -noappend -comp zstd -Xcompression-level 1
rm -rf "${BUILD_DIR}/squashfs-root"

if [[ ${model_json} == *.model ]]; then
  # Pre-signed model assertion: use it as-is.  This is the CI path - no
  # signing key needs to exist on the build machine.  Refresh a committed
  # .model locally when its JSON changes:
  #   snap sign -k test --update-timestamp <model>.json > <model>.model
  model_assert="${BUILD_DIR}/$(basename "${model_json}")"
  cp "${model_json}" "${model_assert}"
else
  # Sign the model assertion (see --model) with the local "test" brand key
  # so ubuntu-image can build a --dangerous image from it. Override the
  # signing key with the SNAP_SIGN_KEY environment variable if you have
  # your own registered key.
  model_assert="${BUILD_DIR}/$(basename "${model_json}" .json).model"
  snap sign -k "${SNAP_SIGN_KEY:-test}" --update-timestamp "${model_json}" \
    > "${model_assert}"
fi

snap_args=(
  --snap "${BUILD_DIR}/custom-core.snap"
  --snap "${BUILD_DIR}/gadget.snap"
  --snap "${snapd_snap}"
)
if [[ ${desktop} == kde ]]; then
  snap_args+=(--snap "${kde_session_snap}")
fi
for extra_snap in "${extra_snaps[@]:-}"; do
  [[ -n ${extra_snap} ]] && snap_args+=(--snap "${extra_snap}")
done

# --preseed. snapd has no separate "preseed" state to stop at (it runs
# inside ubuntu-image's prepare_image state), so the whole ubuntu-image
# call that carries --preseed needs root: it loop-mounts the base and
# snapd snaps, mounts tmpfs/proc/sysfs/devtmpfs/securityfs and chroots
# into the prepared seed. A user namespace does not help (proc, sysfs,
# securityfs and loop mounts are all denied there), hence the root-only
# tools/ucd-preseed wrapper instead of an unprivileged build.
#
# The preseed assertion is signed per build, with the model's own key by
# default; snapd accepts it only if the signer's account is in the
# model's preseed-authority list (default: the brand account).
ui_preseed_args=()
if (( preseed == 1 )); then
    ui_preseed_args+=(
        --preseed
        --keep-local-snaps-unasserted
        --preseed-sign-key "${preseed_sign_key:-${SNAP_PRESEED_SIGN_KEY:-${SNAP_SIGN_KEY:-test}}}"
    )
fi
ui_revision_args=()
for snap_revision in "${snap_revisions[@]:-}"; do
    [[ -n ${snap_revision} ]] \
        && ui_revision_args+=(--revision "${snap_revision}")
done
ui_features_args=()
if [[ -n ${apparmor_features_dir} ]]; then
    ui_features_args+=(--apparmor-features-dir "${apparmor_features_dir}")
fi

# Run ubuntu-image OUTSIDE the fakeroot session: build.sh re-execs itself
# under fakeroot (above) so the unsquashfs -> edit -> mksquashfs hacks can
# bake root-owned content into the gadget/custom-core snaps as an
# unprivileged user. But ubuntu-image is a statically linked Go binary:
# LD_PRELOAD (and so faked, its (dev,ino)-keyed cache) can see nothing it
# does, while its du/mke2fs children ARE interposed. If the Go binary
# recycles inodes faked has cached (dirs created/deleted earlier in the
# session), faked serves stale file types to du -> ENOTDIR -> "Error
# getting rootfs size". Dropping LD_PRELOAD/FAKEROOTKEY for the whole
# ubuntu-image subtree means no process in it is interposed: stats are
# kernel-truth, there is no cache to go stale. Ownership consequence,
# verified on a booted image: this gadget's ubuntu-seed and EFI
# partitions are vfat (no ownership stored -- seed files mount root-
# owned either way), so the only real delta is the ext4 ubuntu-boot
# partition, whose grub/kernel files are now owned by the invoking uid
# instead of faked-root; they stay world-readable and boot fine. Do NOT
# revert this to a plain
# fakeroot-session call when a "fixed" fakeroot lands: the upstream
# fix (fda94bb / Debian #884662) only invalidates stale cache entries
# whose file TYPE flips (dir<->file) -- the detectable, noisy case. An
# inode recycled by a non-LD_PRELOAD process into the SAME type is
# served stale (wrong uid/gid/mode) with no way for faked to detect it
# at stat time. Never sharing a faked session with the static Go
# binary is the only correct shape; it is a permanent design decision,
# not a workaround.
# The store is occasionally flaky (api.snapcraft.io answering with
# connection resets, and pkgproxy - which fronts it via
# SNAPPY_FORCE_API_URL and caches snaps/assertions - turns an upstream
# reset into a fatal "502 cannot fetch from upstream"). That is a
# transient network error during prepare_image, not a build problem, so
# retry a few times before giving up. Keep the proxy: it is what makes
# repeated builds cheap.
ui_log="${BUILD_DIR}/ubuntu-image.log"
if (( ${#ui_revision_args[@]} > 0 )); then
  echo "==> pinned snap revisions: ${snap_revisions[*]}"
fi
if [[ -n ${apparmor_features_dir} ]]; then
  echo "==> target AppArmor features: ${apparmor_features_dir}"
fi
ui_cmd=(
  snap -v
  --assertion "${model_account_key}"
  --validation=ignore
  --output-dir "${BUILD_DIR}"
  --image-size "${image_size}"
  "${snap_args[@]}"
  "${ui_revision_args[@]}"
  "${ui_features_args[@]}"
  "${ui_preseed_args[@]}"
  "${model_assert}"
)
if (( preseed == 1 )); then
  # tools/ucd-preseed [--pkgproxy] <output-dir> <ubuntu-image args...>
  ui_cmd=("${ui_run[@]}" "${BUILD_DIR}" "${ui_cmd[@]}")
else
  ui_cmd=(ubuntu-image "${ui_cmd[@]}")
fi
attempt=1
max_attempts=3
while true; do
  set +e
  env -u FAKEROOTKEY -u LD_PRELOAD \
    "${ui_cmd[@]}" 2>&1 | tee "${ui_log}"
  ui_status=${PIPESTATUS[0]}
  set -e
  if (( ui_status == 0 )); then
    break
  fi
  if (( attempt >= max_attempts )) || ! grep -qiE \
      'cannot fetch|connection reset|502|503|service unavailable|timed out|temporary failure' \
      "${ui_log}"; then
    echo "ERROR: ubuntu-image failed (full log: ${ui_log})" >&2
    exit 1
  fi
  attempt=$(( attempt + 1 ))
  echo "ubuntu-image hit a transient store error; retrying (${attempt}/${max_attempts})..." >&2
  sleep $(( attempt * 10 ))
done

# A local --snap input must stay UNASSERTED. ubuntu-image derives store
# side info for every local snap by matching its sha3-384 digest against
# store revisions (snapd image.deriveInfoForLocalSnaps ->
# seedwriter.DeriveSideInfo; only a NotFound lookup is tolerated), so the
# moment somebody uploads a byte-identical artifact to the store the seed
# silently carries that revision's snap-declaration and snapd starts
# applying DECLARATION POLICY at first boot. A plug the store declaration
# does not grant -- accountsservice's polkit plug is denial-by-default --
# fails the seed change, and snapd.seeded never fires, so the image hangs
# before multi-user and never boots. Nothing in this repo changed when
# that happened: the switch is a store upload.
#
# seed.manifest records the seeded revision per snap: an asserted snap
# shows the store revision, an unasserted (local) one shows x<N>. That is
# the tell. Marking the store name private does NOT help: signed
# assertions are served by digest to anonymous clients regardless of snap
# privacy (verified 2026-12-01). So repair the seed: rewrite the affected
# snaps' options.yaml entries back to "unasserted, <file>", which is
# exactly the shape a build had before the upload, and snapd skips
# declaration policy for them. The declaration/revision assertions are
# deliberately LEFT in assertions/extra-snaps: deleting them makes the
# seed fail to load in the initramfs (emergency boot, verified).
# --allow-store-asserted-snaps keeps them asserted instead (boot at your
# own risk).
local_snap_names=()
local_snap_files=()
for f in "${BUILD_DIR}/custom-core.snap" "${BUILD_DIR}/gadget.snap" \
         "${snapd_snap}" "${extra_snaps[@]:-}"; do
    [[ -n ${f} ]] || continue
    f="${f##*=}"                 # tolerate ubuntu-image's name=path form
    base="${f##*/}"
    name="${base%.snap}"
    name="${name%%_*}"           # hand-built copies carry _<version>
    local_snap_names+=("${name}")
    local_snap_files+=("${base}")
done
asserted_names=()
asserted_display=()
if [[ -f ${BUILD_DIR}/seed.manifest ]]; then
    while read -r seeded_name seeded_rev; do
        [[ ${seeded_rev} == x* ]] && continue
        for i in "${!local_snap_names[@]}"; do
            if [[ ${seeded_name} == "${local_snap_names[i]}" ]]; then
                asserted_names+=("${seeded_name}")
                asserted_display+=("${seeded_name} (store revision ${seeded_rev})")
            fi
        done
    done < "${BUILD_DIR}/seed.manifest"
fi
if (( ${#asserted_names[@]} > 0 )); then
    if (( preseed == 1 )); then
        if [[ ${allow_store_asserted_snaps} == 1 ]]; then
            echo "NOTE: preseeded image keeps store assertions for local snaps:"
            printf '  %s\n' "${asserted_display[@]}"
            echo "NOTE: preseed ran with those declarations' install policy."
        else
            cat >&2 <<EOF
ERROR: a --preseed build cannot repair the seed afterwards.

These local --snap inputs were matched to store revisions by digest:
$(printf '  %s\n' "${asserted_display[@]}")

Without preseed, build.sh rewrites systems/<label>/options.yaml back to
"unasserted" AFTER ubuntu-image returns. With --preseed that is too
late: the preseed state and assertion were generated from the asserted
seed, and rewriting the seed afterwards leaves the two inconsistent.

Options:
  - build with --allow-store-asserted-snaps if the store declarations
    grant everything these snaps need (their install policy applies);
  - build without --preseed for now;
  - fix it upstream: ubuntu-image should keep local --snap inputs
    unasserted (see 20261201-store-assertions-deny-polkit-wedge-seeding.md).
EOF
            exit 1
        fi
    elif [[ ${allow_store_asserted_snaps} == 1 ]]; then
        echo "WARNING: keeping store assertions for local snaps:" >&2
        printf '  %s\n' "${asserted_display[@]}" >&2
        echo "WARNING: snapd applies those declarations' policy at first boot." >&2
    else
        echo "NOTE: local --snap inputs were matched to store revisions:"
        printf '  %s\n' "${asserted_display[@]}"
        echo "NOTE: rewriting the seed to keep them unasserted (store state"
        echo "      changes must not decide whether this image boots)."
        repair_args=()
        for i in "${!local_snap_names[@]}"; do
            for name in "${asserted_names[@]}"; do
                if [[ ${local_snap_names[i]} == "${name}" ]]; then
                    repair_args+=("${name}=${local_snap_files[i]}")
                fi
            done
        done
        if ! python3 "$(dirname "$0")/tools/unassert-store-snaps.py" \
                "${BUILD_DIR}/pc.img" "${repair_args[@]}"; then
            {
                echo "ERROR: could not keep local snaps unasserted in the seed."
                echo "The image would hang in snapd.seeded at first boot (see"
                echo "20261201-store-assertions-deny-polkit-wedge-seeding.md)."
                echo "Inspect the seed, or --allow-store-asserted-snaps to"
                echo "build anyway."
            } >&2
            exit 1
        fi
    fi
fi

# No seed ISO either way: with --user the account is pre-provisioned in
# the image itself (the extrausers seeding above -- there is no
# cloud-init in the thin core26-desktop base to consume a seed, and the
# wizard path never had one), without it the first-boot wizard creates
# the account. Always drop the nouser marker so boot scripts know not
# to attach a seed ISO.
touch "${BUILD_DIR}/pc.img.nouser"

img="${BUILD_DIR}/pc.img"

if [[ ${minimal} == 1 ]]; then
    # Post-build truncate (GPT, 512B logical sectors -- both gadget
    # variants): keep the leading partition ubuntu-image actually
    # wrote (ubuntu-seed for this gadget) plus 1MiB of tail
    # for the relocated GPT backup header, then move that header. The
    # trailing space the full-size image carries (--image-size padding)
    # is never written content-wise, so this loses no data: allocated
    # size is unchanged; only the apparent size shrinks. snapd creates
    # ubuntu-boot/save/data on first boot from the gadget layout.
    last_end="$(sgdisk -p "${img}" | awk '/^ +[0-9]+/ {end=$3} END {print end}')"
    new_size=$(( (last_end + 1 + 2048) * 512 ))
    cur_size="$(stat -c %s "${img}")"
    if (( new_size >= cur_size )); then
        echo "pc.img already minimal (${cur_size} bytes); not truncating"
    else
        truncate -s "${new_size}" "${img}"
        if ! sgdisk -e "${img}" > /dev/null; then
            echo "ERROR: sgdisk -e failed after truncation; pc.img has no GPT backup header." >&2
            exit 1
        fi
        echo "Minimal pc.img: truncated $(numfmt --to=iec "${cur_size}") -> $(numfmt --to=iec "${new_size}")"
        echo "(ubuntu-seed only; ubuntu-boot/save/data are created on first boot from the gadget layout)"
    fi
fi

# Report the seed sizing. ubuntu-seed is the only build-time partition,
# so its declaration sets the minimum image size, and
# it can never grow on the target (device initialisation extends only
# ubuntu-data). snapd validates the installed partition against the
# declaration and writes new recovery systems into it on remodel/refresh,
# so it must hold the current seed plus room for another one. The
# image's allocated size is the best available proxy for one seed's
# content (the seed payload is nearly all of it); warn when there is not
# even room for a full duplicate.
if seed_sectors="$(sgdisk -p "${img}" | awk '$NF == "ubuntu-seed" { print $3 - $2 + 1 }')" \
   && [[ -n ${seed_sectors} ]]; then
    seed_bytes=$(( seed_sectors * 512 ))
    content_bytes="$(du -B1 "${img}" | cut -f1)"
    duplicate_bytes=$(( content_bytes * 2 ))
    headroom_bytes=$(( seed_bytes - duplicate_bytes ))
    echo "ubuntu-seed: $(numfmt --to=iec "${seed_bytes}") declared; image allocated $(numfmt --to=iec "${content_bytes}") (most of it the seed payload)"
    if (( headroom_bytes < 0 )); then
        echo "NOTE: less than two seeds of headroom (a full duplicate needs"
        echo "      at least $(numfmt --to=iec "${duplicate_bytes}") total and overshoots by"
        echo "      $(numfmt --to=iec "$(( -headroom_bytes ))")); a remodel duplicating the"
        echo "      whole seed will not fit (one sharing snap blobs needs"
        echo "      less). The shipped value lives in the gadget; measure a"
        echo "      candidate with --seed-size before changing it there."
    else
        echo "      full-duplicate remodel: $(numfmt --to=iec "${duplicate_bytes}"); headroom $(numfmt --to=iec "${headroom_bytes}")"
        if (( headroom_bytes < 128 * 1024 * 1024 )); then
            echo "NOTE: less than 128 MiB headroom beyond a full duplicate"
            echo "      seed; consider increasing ubuntu-seed in the gadget"
            echo "      metadata (measure with --seed-size first)."
        fi
    fi
fi

if (( bmap == 1 )); then
    if ! command -v bmaptool > /dev/null; then
        echo "ERROR: --bmap needs bmaptool (package bmap-tools)." >&2
        exit 1
    fi
    bmaptool create -o "${BUILD_DIR}/pc.img.bmap" "${img}"
    mapped_blocks="$(grep -oE '<MappedBlocksCount>[ ]*[0-9]+' "${BUILD_DIR}/pc.img.bmap" | grep -oE '[0-9]+')"
    block_size="$(grep -oE '<BlockSize>[ ]*[0-9]+' "${BUILD_DIR}/pc.img.bmap" | grep -oE '[0-9]+')"
    mapped_bytes=$(( mapped_blocks * block_size ))
    apparent_bytes="$(stat -c %s "${img}")"
    echo "pc.img.bmap: ${mapped_blocks} mapped blocks, $(numfmt --to=iec "${mapped_bytes}") of $(numfmt --to=iec "${apparent_bytes}") to write ($(( 100 * mapped_bytes / apparent_bytes ))%)"
    echo "(ranges absent from the map are holes and are left unspecified on the target)"
fi

echo "Built ${BUILD_DIR}/pc.img"
