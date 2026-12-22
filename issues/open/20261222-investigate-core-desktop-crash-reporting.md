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
