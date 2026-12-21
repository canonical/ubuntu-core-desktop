# Production image build and safe SSH defaults

## Impact / Priority

Priority: High as a production release gate; no user-facing impact on
the current developer-preview images, which are dangerous and
explicitly not for production. Without a production build path the
project cannot ship an asserted, refreshable Ubuntu Core Desktop
image. Without production SSH defaults, that future image would either
expose the host SSH service on the network with test-grade root and
password login, or break the local Ubuntu Core Shell, which currently
depends on password authentication through sshd. Real users are not
affected today because no production image exists. The current
settings are directly visible in `build.sh` and are not inherited from
upstream Ubuntu Core defaults. No production image has been built or
tested yet.

## Context

The current image pipeline and every model in the repository are for
development:

- All model JSONs, including the nominal release model, have
  `grade: dangerous` and are signed with the local test key (see
  `docs/models.md`).
- `build.sh` builds from local or unasserted snaps, patches the base
  and gadget snaps, supplies development-time gadget connections,
  injects test credentials, user accounts, autologin, SSH keys, and
  host keys, and signs the model with the test key.
- `build.sh` unconditionally appends `PermitRootLogin yes` and
  `PasswordAuthentication yes` to `sshd_config`. Those settings support
  developer VM automation and testing.
- The base snap enables `ssh.socket`, matching standard Ubuntu Core
  remote-management behaviour.
- The local host shell (`admin-console`) runs
  `ssh -aXq -o PubkeyAuthentication=no ... localhost` and therefore
  requires password authentication through the host sshd. The current
  terminal naming, hidden host-shell entry, MOTD, and shortcut work is
  tracked in `20260922-toolbox-podman-mutable-cli-environment.md`.
- If someone enables remote SSH, the host shell sees the host user's
  home and host dotfiles, while the normal Terminal environment has an
  isolated private home, isolated dotfiles, container-installed
  packages, and path-preserving visible-folder shares. Shared folders
  match; the rest does not.

Related roadmap items:

- `20261103-publish-core-desktop-snaps-to-the-store.md` — snaps must be
  published and asserted before a signed production model can resolve
  them.
- `20261029-migrate-gadget-connections-to-store-gadget.md` — the
  `build.sh` gadget connection list must move into the store-published
  gadget; asserted snaps cannot be patched by `build.sh`.
- `20261109-build-images-on-launchpad.md` — official image publishing
  through Canonical's cdimage machinery is a separate future decision.

## Decisions

1. **Production is an image/model property, not a runtime mode.**
   Production images use a model assertion with `grade: signed` or
   `grade: secured`, signed by the real brand key, and asserted store
   snaps. Development images continue using dangerous test models.
   There is no UI switch or snap configuration option that turns a
   development install into a production one.

2. **Production defaults come from the artifacts, not from the image
   builder patching them in.** The base snap and product snaps should
   ship production-safe SSH and product defaults. The development build
   path may deliberately inject relaxations into dangerous test images.

3. **Use a separate production image builder.** Do not add a `--prod`
   mode to the developer `build.sh`. A small, strict
   `build-production.sh` (name provisional) should accept only a
   pre-signed production model assertion, its account-key assertion,
   desktop flavour, architecture, and output directory. It should:
   - reject dangerous/test models and unexpected brands;
   - accept no local snap overrides and no base/gadget patching;
   - require snaps resolved from the store and their assertions;
   - bake no users, passwords, autologin, SSH authorized keys, host
     keys, or host credentials;
   - invoke `ubuntu-image` with the production model and emit the
     release artifact.

   It should fail closed until production inputs exist. It must not
   duplicate the development hacks in `build.sh`.

4. **Production SSH defaults are loopback-only.** Unless the product
   explicitly chooses otherwise:
   - `ssh.socket` listens only on `127.0.0.1` and `::1`;
   - `PermitRootLogin no`;
   - password authentication is disabled for non-loopback connections;
   - password authentication is allowed only for loopback
     (`Match Address 127.0.0.1,::1`) so the local Ubuntu Core Shell can
     ask for the user's password;
   - public-key authentication and remote SSH exposure are not required
     for the local host shell.

   Developer/test builds may expose SSH on all interfaces for VM
   automation, but that must be an explicit development-build
   relaxation.

5. **Remote SSH, if supported at all, is opt-in host administration.**
   It must not silently present the host home as the user's Terminal
   environment. If enabled, use keys, keep root login off, and label
   the session clearly as the host shell. Routing remote SSH into the
   container is not part of this plan.

6. **No generic runtime mode check in confined snaps.** The model
   assertion is authoritative, but `snapctl model` is restricted to
   gadget/kernel snaps, same-publisher snaps, or snaps with
   `snapd-control`. Do not grant `snapd-control` just to read the
   mode. Host-side code may read `snap model --verbose` or
   `snap model --assertion` when a runtime answer is genuinely needed;
   for sshd, safe defaults plus development overrides avoid runtime
   branching entirely. Do not use a mutable marker file.

7. **Production requires encrypted storage.** Production models use
   `storage-safety: encrypted` (with `grade: secured`, which also
   requires Secure Boot and TPM-backed FDE). User data must not be
   stored unencrypted, and a production image must never silently fall
   back to unencrypted storage. A device without Secure Boot and a
   usable TPM 2.0 must be refused before the installer writes the disk;
   snapd's first-boot refusal is only the backstop. A non-TPM
   passphrase unlock flow is not implemented and is not assumed here.

## Proposed staged work

1. **Base-safe defaults and dev override (can be done before production
   inputs exist).** Put the loopback-only SSH configuration and safe
   sshd authentication defaults in the production artifacts. Make the
   development image builder add its test-only all-interface/root/
   password overrides in the dev factory configuration. Verify both
   production-like and developer images.
2. **Production model and snap prerequisites.** Publish components to
   the store, publish the gadget with snap-ID connections, resolve the
   base snap/model story (the custom desktop base is not currently
   store-published), move off `grade: devel` where required, set
   `storage-safety: encrypted` and `grade: secured`, and obtain the
   properly signed production model through the brand-key process.
   Add the installer preflight that refuses non-TPM/non-Secure-Boot
   devices before writing the disk
   (`20261221-installer-preflight-encryption-check.md`).
3. **Production image builder.** Add and test the strict
   `build-production.sh` contract once signed inputs exist. Keep the
   developer `build.sh` path working throughout.
4. **Release gates and publishing.** Boot-gate the production image,
   check OTA refresh and asserted snap provenance, decide the release
   artifact (installer ISO, disk image, or both), and wire protected
   signing/publishing credentials.

## Verification requirements

- Production builder rejects dangerous models, test keys, unasserted or
  locally supplied snaps, and any attempt to patch snaps.
- No baked credentials, users, autologin, SSH authorized keys, or host
  keys in production artifacts.
- Network-facing SSH (all non-loopback addresses) refuses connections
  by default; remote root and password logins are refused.
- Local Ubuntu Core Shell still prompts for the host user's password,
  does not allow root login, and is not accessible without
  authenticating.
- Developer images still build, expose the test SSH settings needed by
  VM automation, and keep the existing developer workflow.
- Production model has `storage-safety: encrypted` and `grade: secured`;
  production install refuses to write the disk without Secure Boot and
  a usable TPM 2.0, and the installed system is encrypted.
- Production image boots, completes first-boot setup, starts the
  desktop, and refreshes an asserted snap; the MOTD and terminal labels
  describe Ubuntu Core Desktop and the host shell accurately.

## Open questions

- Does the product want remote SSH at all, and if so how does an admin
  enable it without falling back to a dev image?
- Is loopback SSH acceptable as the permanent host-shell transport, or
  should a local privileged broker replace it later to avoid depending
  on sshd?
- What is the production artifact and publishing route: installer ISO,
  disk image, cdimage/Launchpad, or another release channel?
- Does production use the custom desktop base or stock `core26`, and
  how are the remaining desktop-only base differences delivered?
- Who owns the production model signing request and protected CI
  publishing credentials?
