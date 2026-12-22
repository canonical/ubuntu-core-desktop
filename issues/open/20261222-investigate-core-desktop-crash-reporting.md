# Investigate and design crash reporting for Core Desktop

## Impact / Priority

Medium. Ubuntu Core Desktop currently has no working crash-reporting system.
In Settings > Privacy & Security > Telemetry, the crash-reporting and
system-report controls look interactive, but changing them only changes the
displayed label; Settings logs that the expected Whoopsie backend
(`com.ubuntu.WhoopsiePreferences`) is missing. A user cannot control error
reporting, and crashes on Core Desktop are not captured or reported to
developers. The gap is the crash-reporting system as a whole, not only the
Settings controls. Reproduced through the Settings UI on the 3368820 Core
Desktop image.

## Observed

On the 3368820 Core Desktop Settings QA run (`PRIV-4`):

- "Send error reports to Canonical" changed from `Never` to `Automatic` in
  the UI, but the dconf/GSettings state did not change.
- "Send a system report every month" and "Send a system report when
  upgrading" were invoked; the dconf/GSettings state did not change.
- Settings logged:

      Failed to toggle crash reporting: com.ubuntu.WhoopsiePreferences was
      not provided by any .service files

- "Show Report" works and displays an ubuntu-insights report.
- Whoopsie is a classic Ubuntu feature; Core Desktop does not currently
  ship an equivalent crash-reporting stack.

## What to investigate

Determine what crash reporting should mean on Ubuntu Core Desktop and how
it should be implemented. At minimum consider:

- what captures crashes (systemd-coredump, apport, snap-confined apps, the
  shell/session, kernel crashes) and what data is available or excluded;
- storage location, retention, size limits, offline behavior and cleanup;
- upload/transport to Canonical, authentication, retries and privacy
  scrubbing;
- user consent, default state and the Settings controls (whether to provide
  the `com.ubuntu.WhoopsiePreferences` D-Bus API, an Ubuntu Core-specific
  backend, or adjust the UI to match a different design);
- the relationship with ubuntu-insights system reports, which already
  produce the "Show Report" content;
- confinement, permissions, snap interfaces and services needed for each
  component;
- how to verify the end-to-end behavior with waysem and how to test
  privacy/disabled states without sending real reports.

Record decisions and a concrete implementation plan in this issue before
making changes.

## Reproduction

1. Build and boot a disposable Core Desktop test image with waysem
   following `docs/waysem-testing.md`.
2. Open Settings > Privacy & Security > Telemetry.
3. Change "Send error reports to Canonical" and toggle both system-report
   switches.
4. Compare before/after GSettings/dconf state and inspect the Settings log;
   check whether `com.ubuntu.WhoopsiePreferences` or any crash-reporting
   service exists.

Expected: a working crash-reporting system with honest, persistent user
controls. Actual: the controls only change their labels and the expected
backend service is missing.

Checklist item: `PRIV-4` in the waysem repository
`tests/settings_qa/CHECKLIST.md`.

## Portal-path recheck (2026-12-22)

Re-tested with portals enabled on a fresh image (with the Telemetry
panel restored by `20261222-settings-telemetry-panel-hidden.md`). The
error-report selector still changes only its label (`Never` to
`Automatic`), the two system-report switches still produce no dconf
change, and Settings still logs:

    Failed to toggle crash reporting: ... The name
    com.ubuntu.WhoopsiePreferences was not provided by any .service files

The portal path does not change the finding; the gap remains the
missing crash-reporting system and backend.

## Findings and plan (2026-12-22 investigation)

### What the image actually has

- Capture: the base ships systemd-coredump and the kernel
  `core_pattern` pipes to it, but snapd's generated
  `/etc/systemd/coredump.conf.d/ubuntu-core.conf` disables storage by
  default (`Storage=none`, `ProcessSizeMax=0`). The supported switch is
  `snap set system system.coredump.enable=true` (the doubled `system.`
  is required: `snap set system` already prefixes `core.`, and typing
  `coredump.enable` is rejected as an unsupported option). The
  companion key is `system.coredump.maxuse`. With both set, a crash of
  a confined process writes a core to `/var/lib/systemd/coredump` and a
  systemd-coredump journal entry, and `coredumpctl` lists it. Verified
  end-to-end on a fresh waysem image: a SIGSEGV in a process under the
  session snap's scope produced a core and a journal entry.
- The enabled configuration has no per-core size cap: snapd writes
  `Storage=external` and `MaxUse` only, so systemd's default
  `ProcessSizeMax=32G` applies. An image needs its own
  `ProcessSizeMax`/`ExternalSizeMax` drop-in (e.g. 2G) in addition to
  the `MaxUse` cap.
- The journal entry for a core is not a safe report payload. It
  contains `COREDUMP_ENVIRON`, `COREDUMP_OPEN_FDS`,
  `COREDUMP_HOSTNAME`, `COREDUMP_CWD`, `COREDUMP_CMDLINE` and the full
  cgroup path. A report builder must copy an explicit allowlist of
  fields.
- Error reports: the Settings control still fails exactly as recorded.
  The `whoopsie-preferences` binary, its system D-Bus service file and
  its D-Bus policy do exist, but only inside the `gnome-desktop-runtime`
  content snap; the host system bus does not scan that mount, there is
  no `/usr/bin/whoopsie-preferences` on the host rootfs, and there is no
  `/usr/share/dbus-1/system-services/com.ubuntu.WhoopsiePreferences.service`
  there either. The name therefore has no owner and no activation file.
- System reports: the two switches are not dconf controls. libinsights
  stores per-user consent in
  `$XDG_CONFIG_HOME/ubuntu-insights/<source>-consent.toml`; in the
  confined Settings process that is
  `$SNAP_USER_COMMON/.config/ubuntu-insights/`. Toggling the monthly
  switch writes `linux-consent.toml` and toggling the upgrade switch
  writes `ubuntu_release_upgrader-consent.toml` (`consent_state = true`
  or `false`). Both were verified through the Settings UI. The original
  "dconf state did not change" observation is therefore expected and is
  not evidence that the controls are broken; the checklist oracle needs
  to read the consent files, not dconf.
- The consent has no consumer: no `ubuntu-insights` binary is installed
  anywhere in the image (only `libinsights.so.0` in the content snap,
  used in-process by Settings), and there is no collector timer,
  uploader or service. Stored consent therefore has no effect.
- Show Report works and is local-only: it calls `insights_compile()` in
  the Settings process and displays the JSON. It does not write a
  report or contact the network. The report currently has empty
  `software.os.distribution` and `software.os.version` because the base
  has no `lsb_release`; a collector run from the session snap with
  `ubuntu-insights collect --dry-run` also warns that `lsb_release` and
  `pro` are missing and reports `platform.desktop.sessionType` as
  `tty` unless the graphical session environment is supplied. The
  "temporarily stored in ~/.cache/ubuntu-insights" text in the dialog is
  not true for Show Report (compile does not write).
- The upgrade switch has no event behind it on Core: there is no
  release upgrader, so `ubuntu_release_upgrader` consent is stored but
  nothing consumes it. Either define a Core update event (base/snap
  refresh) or hide/relabel the switch.

### What crash reporting should mean

Crash reporting on Core Desktop should be the capture of abnormal
process exits (signals) of confined snaps, the base and system
services, followed by a privacy-scrubbed report and an opt-in upload.
It is a separate system from ubuntu-insights system reports: error
reports are event-driven and contain crash-specific data; system
reports are periodic metrics. The Settings page groups them, but they
need separate backends, consent and retention.

Recommended decisions:

1. Capture with systemd-coredump, not apport or whoopsie. Apport is a
   classic-Ubuntu, Python and dpkg/package-metadata system with no snap
   and no writable package database on Core; whoopsie only transports
   apport `.crash` files. systemd-coredump is already in the base, is
   stock upstream, and snapd already has the config switch. Do not port
   apport or whoopsie.
2. Do not upload cores by default. Upload a small JSON report with
   snap name/revision, app/unit, signal, executable (snap-relative),
   timestamp, base/kernel/architecture, and an optional stack trace.
   Exclude environment, command line, cwd, open file descriptors,
   hostname, machine-id, boot-id and user names. Cores stay local and
   are rotated by systemd's `MaxUse`; a server-side core request, if
   ever wanted, is a separate explicit opt-in.
3. Add a small `ubuntu-crash-reporter` provider snap with a
   system-scope daemon. It watches the journal for systemd-coredump
   entries, reads the matching core only to produce a stack trace,
   writes a report to a local queue, and uploads only when consent
   allows. It implements `com.ubuntu.WhoopsiePreferences` as a
   compatibility shim so the stock Settings panel works unchanged; the
   name is an API name, not a dependency on whoopsie.
4. Keep crash-reporting consent system-wide and default to Never.
   Store it in `/var/lib/ubuntu-crash-reporter/consent`. Never stops
   report generation and upload; Automatic uploads without asking;
   Manual queues and asks. The exact Manual UX is an open question
   below.
5. Run ubuntu-insights for system reports, with the same per-user
   consent files Settings already writes. The least-divergence option
   is to put the `ubuntu-insights` binary and its two user timers in
   the session snap (or the content snap) so its XDG config/cache paths
   are the same as Settings; a separate snap would need a shared
   consent path or a patched Settings. The monthly collect/upload
   timers match upstream. Do not use insights for crashes.
6. Bound the storage: cores with `MaxUse` (e.g. 4G, room for two
   maximum-size cores) and `ProcessSizeMax`/`ExternalSizeMax` (e.g. 2G,
   plus `KeepFree=1G`); reports with a queue cap (e.g. 100 reports /
   50M) and a retention (e.g. 30 days for uploaded reports). Delete
   queued reports when consent becomes Never. Offline uploads queue
   with exponential backoff; 4xx (except 429) drops the report,
   5xx/network retries.
7. Confinement: the reporter needs journal read (`log-observe`), a new
   coredump read interface (or `system-files` for a first local build),
   `network` for upload, `polkit` for consent changes, and a system
   D-Bus slot for `com.ubuntu.WhoopsiePreferences`. Settings needs a
   `dbus` plug for that name, connected by the gadget. No unconfined
   root service is needed.

### Components and confinement

- Capture: systemd-coredump in the `core26-desktop` base, a base
  service running as root. Configuration: `Storage=external`, `MaxUse`,
  `ProcessSizeMax`/`ExternalSizeMax`.
- Cores: `/var/lib/systemd/coredump` on system-data, root-owned,
  rotated by systemd.
- Reporter: a new `ubuntu-crash-reporter` snap, strict confinement, a
  system daemon with `log-observe`, a new `coredump-observe` interface
  (or `system-files` initially), `network`, `polkit`, and a `dbus` slot
  for `com.ubuntu.WhoopsiePreferences`.
- Consent and queue: `/var/lib/ubuntu-crash-reporter`, root-owned,
  created by the daemon.
- Settings: `gnome-control-center` in `ubuntu-desktop-session`, strict
  session app; add a `dbus` plug for `com.ubuntu.WhoopsiePreferences`
  and a gadget connection to the reporter's slot. No
  gnome-control-center code change is needed.
- System reports: the `ubuntu-insights` binary plus its two user timers
  in the session snap (or the content snap), strict, a user service
  with `network` and `hardware-observe`, and XDG paths under
  `$SNAP_USER_COMMON`.
- Upload test: a local HTTP sink with no credentials and no Canonical
  endpoint.

### Implementation plan

Phase 0 (this issue): investigation and design. Done; no source
changes.

Phase 1 - capture and honest error-report controls, no upload:

1. Add gadget defaults in `build.sh`'s gnome gadget:
   `system.coredump.enable: true` and `system.coredump.maxuse: 4G`.
   Add a base drop-in for `ProcessSizeMax=2G`,
   `ExternalSizeMax=2G` and `KeepFree=1G` (e.g. in `core-base-desktop`
   under `static/etc/systemd/coredump.conf.d/`).
2. Create `local-sources/ubuntu-crash-reporter` with a strict `core26`
   snap: a system daemon, a D-Bus slot
   `com.ubuntu.WhoopsiePreferences`, a consent store, a journal
   watcher, a local report queue, and a no-upload build mode.
   Implement `SetReportCrashes`, `SetAutomaticallyReportCrashes`,
   `SetReportMetrics` (no-op), `ReportCrashes`,
   `AutomaticallyReportCrashes`, `ReportMetrics` (false) and
   `GetIdentifier` (random local id). Add a polkit action
   `com.ubuntu.whoopsiepreferences.change`.
3. Add the `dbus` plug for `com.ubuntu.WhoopsiePreferences` to the
   `gnome-control-center` app in `ubuntu-desktop-session` and a gadget
   connection to the reporter's slot. Do not change gnome-control-center.
4. Add the reporter to `build.sh`'s gnome snap list and to the model
   once it is store-published (local builds use `--snap`).
5. Verify with waysem: change the combo, read the D-Bus properties and
   the consent file; crash a disposable confined process; verify a
   local report appears and no network is attempted; set Never and
   verify the queue is cleared.

Phase 2 - system reports:

1. Stage the `ubuntu-insights` binary and the two upstream user units
   into the session snap (or content snap). Add `network` and
   `hardware-observe`. Start the timers for the real user only; do not
   run for `gdm-greeter` or `gnome-initial-setup`. Adapt
   `ProtectHome`/`BindPaths` so the snap's `SNAP_USER_COMMON`
   `.config`/`.cache` are visible, or drop the hardening directives
   that hide them.
2. Stage `lsb_release` (or patch ubuntu-insights to read
   `/etc/os-release`) so the report carries the Core version. Provide
   the graphical session environment (`XDG_CURRENT_DESKTOP`,
   `XDG_SESSION_TYPE`, `WAYLAND_DISPLAY`) to the collect service so
   `platform.desktop` is not `tty`.
3. Decide the upgrade switch: define a Core update event or hide it.
4. Verify with waysem: toggle both switches, read the consent files;
   run collect into the cache; run upload against the local sink; check
   no upload without consent.

Phase 3 - upload and manual approval:

1. Add the uploader (HTTPS POST JSON, retries, queue) with a
   configurable endpoint; default empty (no upload) in test builds.
2. Implement Manual approval (notification or a Settings pending
   reports page) and record the shell dialog as a `WAYSEM_GAP` if it
   is not published.
3. Agree the production endpoint, schema and server-side ownership with
   Canonical (open question).
4. Privacy review of the exact payload; add a "show what will be sent"
   path.

Phase 4 - follow-ups:

- kernel oops/panic capture (pstore/kdump) is out of scope;
- previous crash reports UI;
- multi-user consent semantics;
- snapd interface upstreaming.

### Verification with waysem (no real reports)

- Build a fresh waysem image with `build.sh --waysem` and boot a
  disposable overlay (free MAC, never boot the base image).
- Prepare the session with `waysem-session-prep`, launch Settings with
  `waysem-snap-launch`, and navigate Privacy & Security > Telemetry by
  invoking the published rows. The combo is a `list_item`; invoke it,
  send `Down`, then `Return` to select Automatic; the row label
  changes. The two switch rows are `list_item`s with no published
  checked state (known waysem gap), so verify them from the consent
  files, not from the tree.
- Oracles: `busctl --system` properties for the reporter, the consent
  file, `coredumpctl list`/`info`, the report JSON, and the local
  sink's request log. The Settings launch log must not contain "Failed
  to toggle crash reporting".
- Never send to a real endpoint: point the uploader at a local HTTP
  sink, use no token, and verify the guest makes no request to
  Canonical. In Never/Manual, verify no request at all.
- Record polkit/shell notification dialogs and any unpublished combo
  popover as `WAYSEM_GAP`, not PASS.

### Open questions for owner input

1. Upload endpoint: reuse the existing error tracker (daisy) with an
   apport-compatible report, or define a new Core crash endpoint and
   schema? Who owns the server side and the retention?
2. Consent authorization: allow the active local user without a polkit
   prompt (Core device-owner model) or require `auth_admin_keep` like
   classic whoopsie? The latter makes the Settings path a shell dialog
   and a waysem gap.
3. Manual mode: desktop notification with Send/Don't send, a Settings
   pending-reports page, or hide Manual until one exists?
4. Should local cores still be captured/stored when consent is Never
   (local debugging vs privacy), and for how long?
5. Is adding ubuntu-insights to the session snap acceptable, or should
   it be a separate snap with a shared consent path? What should the
   "when upgrading" switch mean on Core?
6. Is a new snapd coredump interface acceptable for the first release,
   or should the reporter use a `system-files` plug until it is
   upstream?
7. Default consent: Never (recommended) or Manual?
