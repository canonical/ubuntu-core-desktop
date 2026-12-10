package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/blockdev"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/flash"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/ui"
)

const (
	// mediumMountRoot is where FindMedium mounts the medium.
	mediumMountRoot = "/run/medium"
	// mediumTimeout is how long FindMedium polls for a slow USB stick.
	mediumTimeout = 15 * time.Second
	// tickInterval is the spinner/progress refresh interval.
	tickInterval = 200 * time.Millisecond
)

type interactiveOptions struct {
	// reboot calls reboot(2) even when the process is not PID 1.
	reboot bool
}

type mediumResult struct {
	medium *blockdev.Medium
	err    error
}

type hashResult struct {
	done     int64
	total    int64
	sum      string
	err      error
	finished bool
}

type writeResult struct {
	progress *flash.Progress
	wipeLog  string
}

type writeJob struct {
	events chan writeResult
	result chan error
}

// runInteractive is the default installer: medium search, disk list,
// typed confirmation, verification wait, wipe and write, reboot prompt.
func runInteractive(opts interactiveOptions) int {
	in := int(os.Stdin.Fd())
	if !isTerminal(in) {
		fmt.Fprintln(os.Stderr, "flasher: standard input is not a terminal; the interactive installer needs a console (use --list or --write IMAGE BMAP DEV for non-interactive use)")
		return 1
	}
	old, err := makeRaw(in)
	if err != nil {
		fmt.Fprintf(os.Stderr, "flasher: cannot put the terminal into raw mode: %v\n", err)
		return 1
	}
	t := &terminal{fd: in, old: old, out: bufio.NewWriter(os.Stdout)}
	defer t.restore()
	t.hideCursor()

	m := ui.New()
	render := func() { t.render(m) }
	render()

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, unix.SIGINT, unix.SIGTERM, unix.SIGHUP)
	defer signal.Stop(sigCh)

	keyCh := make(chan ui.KeyEvent)
	keyErr := make(chan error, 1)
	go readKeys(in, keyCh, keyErr)

	ticker := time.NewTicker(tickInterval)
	defer ticker.Stop()

	mediumCh := make(chan mediumResult, 1)
	go func() {
		med, err := blockdev.FindMedium(mediumMountRoot, mediumTimeout)
		mediumCh <- mediumResult{medium: med, err: err}
	}()

	var med *blockdev.Medium
	var hashCh chan hashResult
	var job *writeJob
	var writeEvents chan writeResult
	var writeResultCh chan error

	// abort restores the terminal, stops the writer, unmounts and reports
	// whether anything destructive had started.
	abort := func(reason string) int {
		cancel()
		if job != nil {
			select {
			case <-job.result:
			case <-time.After(10 * time.Second):
			}
			job = nil
		}
		t.restore()
		if med != nil {
			if err := med.Unmount(); err != nil {
				fmt.Fprintf(os.Stderr, "flasher: %v\n", err)
			}
		}
		fmt.Fprintf(os.Stderr, "\nflasher: %s\n", reason)
		if m.DestructiveStarted() {
			fmt.Fprintln(os.Stderr, "flasher: the target is incomplete: do not boot from it.")
		} else {
			fmt.Fprintln(os.Stderr, "flasher: nothing was written.")
		}
		return 1
	}

	for {
		select {
		case k := <-keyCh:
			switch m.HandleKey(k) {
			case ui.ActionAbort:
				return abort("installation cancelled")
			case ui.ActionRescan:
				if err := rescanDisks(m, med, "/sys", "/dev"); err != nil {
					m.SetNotice("Rescan failed: " + err.Error())
				}
			case ui.ActionStartWrite:
				job = startWrite(ctx, m)
				writeEvents = job.events
				writeResultCh = job.result
			case ui.ActionReboot:
				return rebootAfterInstall(med, t, opts.reboot, m.Screen() == ui.ScreenDone)
			case ui.ActionShell:
				return rescueShell(med, t)
			}
			render()

		case r := <-mediumCh:
			mediumCh = nil
			if r.err != nil {
				m.MediumFailed(r.err)
				render()
				continue
			}
			med = r.medium
			ch, err := loadMedium(ctx, m, med, "/sys", "/dev")
			if err != nil {
				m.ImageFailed(err)
				render()
				continue
			}
			hashCh = ch
			render()

		case h := <-hashCh:
			if h.finished {
				if m.HashFinished(h.sum, h.err) == ui.ActionStartWrite {
					job = startWrite(ctx, m)
					writeEvents = job.events
					writeResultCh = job.result
				}
			} else {
				m.HashProgress(h.done, h.total)
			}
			render()

		case w := <-writeEvents:
			if w.wipeLog != "" {
				m.AppendWipeLog(w.wipeLog)
			}
			if w.progress != nil {
				m.UpdateWrite(*w.progress)
			}
			render()

		case err := <-writeResultCh:
			job = nil
			writeEvents = nil
			writeResultCh = nil
			m.WriteFinished(err)
			render()

		case <-ticker.C:
			m.Tick()
			render()

		case s := <-sigCh:
			return abort("received signal " + s.String())

		case err := <-keyErr:
			return abort("terminal read failed: " + err.Error())
		}
	}
}

// loadMedium validates SHA256SUMS and the bmap, enumerates the disks,
// excludes the boot medium and starts hashing the image in the
// background. The hash goroutine preloads the image into page cache and
// verifies the medium while the user chooses a disk.
func loadMedium(ctx context.Context, m *ui.Model, med *blockdev.Medium, sysRoot, devRoot string) (chan hashResult, error) {
	dir := filepath.Join(med.Mountpoint, "images")
	imgPath := filepath.Join(dir, "pc.img.zst")
	bmapPath := filepath.Join(dir, "pc.img.bmap")
	sumsPath := filepath.Join(dir, "SHA256SUMS")

	sums, err := os.ReadFile(sumsPath)
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", sumsPath, err)
	}
	want, err := parseSHA256SUMS(sums, "pc.img.zst")
	if err != nil {
		return nil, fmt.Errorf("%s: %w", sumsPath, err)
	}

	bm, err := flash.ParseBmapFile(bmapPath)
	if err != nil {
		return nil, err
	}

	// The bmap line in SHA256SUMS is optional; when present, verify the
	// bmap file too (ParseBmapFile already checks its own embedded sum).
	if bmapWant, found, err := lookupSHA256SUMS(sums, "pc.img.bmap"); err != nil {
		return nil, fmt.Errorf("%s: %w", sumsPath, err)
	} else if found {
		got, err := flash.HashFile(ctx, bmapPath, nil)
		if err != nil {
			return nil, err
		}
		if !strings.EqualFold(got, bmapWant) {
			return nil, fmt.Errorf("%s: bmap checksum mismatch: listed %s, file is %s",
				sumsPath, bmapWant, got)
		}
	}

	info, err := os.Stat(imgPath)
	if err != nil {
		return nil, fmt.Errorf("reading %s: %w", imgPath, err)
	}

	// Fail closed: without the medium's major:minor the boot disk cannot
	// be excluded, and offering a target list that might contain the
	// medium would be unsafe. A loop-mounted medium is exactly this case.
	if med.MajorMinor == "" {
		return nil, errors.New("cannot identify the installer medium's disk; refusing to list targets")
	}
	disks, err := blockdev.ListDisks(sysRoot, devRoot)
	if err != nil {
		return nil, err
	}
	if err := blockdev.MarkBootMedium(sysRoot, disks, med.MajorMinor); err != nil {
		return nil, fmt.Errorf("cannot identify the installer medium's disk (%v); refusing to list targets", err)
	}
	marked := false
	for _, d := range disks {
		if d.IsBootMedium {
			marked = true
			break
		}
	}
	if !marked {
		return nil, errors.New("cannot identify the installer medium's disk; refusing to list targets")
	}

	m.SetImage(ui.Image{
		Path:           imgPath,
		BmapPath:       bmapPath,
		Bmap:           bm,
		ExpectedSHA256: want,
	})
	m.SetDisks(disks)
	m.StartHash(info.Size())
	m.MediumFound(med.Path)

	ch := make(chan hashResult, 8)
	go func() {
		sum, err := flash.HashFile(ctx, imgPath, func(n int64) {
			select {
			case ch <- hashResult{done: n, total: info.Size()}:
			default:
			}
		})
		// The final result must not be dropped even when the progress
		// buffer is full: block until the main loop takes it, or give up
		// if the install was cancelled.
		select {
		case ch <- hashResult{sum: sum, err: err, finished: true}:
		case <-ctx.Done():
		}
	}()
	return ch, nil
}

// rescanDisks re-enumerates the disks and re-applies the boot-medium
// exclusion unconditionally. The r key must never re-offer a disk that was
// excluded before, so an unknown medium or a lost exclusion is an error
// rather than a target list.
func rescanDisks(m *ui.Model, med *blockdev.Medium, sysRoot, devRoot string) error {
	if med == nil || med.MajorMinor == "" {
		return errors.New("cannot identify the installer medium's disk; refusing to list targets")
	}
	keep := m.BootDiskNames()
	if len(keep) == 0 {
		return errors.New("the installer medium's disk is unknown; refusing to list targets")
	}
	disks, err := blockdev.ListDisks(sysRoot, devRoot)
	if err != nil {
		return err
	}
	// Re-apply the recorded boot-medium disks first, then resolve the
	// current major:minor so a medium that moved is excluded as well.
	for i := range disks {
		for _, name := range keep {
			if disks[i].Name != name {
				continue
			}
			disks[i].IsBootMedium = true
			for j := range disks[i].Partitions {
				disks[i].Partitions[j].IsBootMedium = true
			}
		}
	}
	if err := blockdev.MarkBootMedium(sysRoot, disks, med.MajorMinor); err != nil {
		return fmt.Errorf("cannot identify the installer medium's disk (%v); refusing to list targets", err)
	}
	m.SetDisks(disks)
	return nil
}

// startWrite launches the destructive phase in a goroutine so Ctrl-C
// stays responsive.
func startWrite(ctx context.Context, m *ui.Model) *writeJob {
	job := &writeJob{
		events: make(chan writeResult, 64),
		result: make(chan error, 1),
	}
	target := m.Target()
	img := m.Image()
	if target == nil {
		job.result <- errors.New("no target disk selected")
		return job
	}
	disk := *target
	go func() {
		job.result <- writeTarget(ctx, &disk, img.Path, img.Bmap, job.events)
	}()
	return job
}

// writeTarget wipes and writes the confirmed disk, reporting wipe log
// lines and progress through events. openTarget re-checks that the node
// is still that disk and that nothing on it is mounted.
func writeTarget(ctx context.Context, target *blockdev.Disk, imagePath string, bm *flash.Bmap, events chan<- writeResult) error {
	devPath := target.Path
	f, size, err := openTarget(devPath, target)
	if err != nil {
		return err
	}
	defer f.Close()

	if size < bm.ImageSize {
		return fmt.Errorf("%s is %s, the image needs %s",
			devPath, ui.FormatBytes(size), ui.FormatBytes(bm.ImageSize))
	}

	if err := flash.Wipe(f, size, func(line string) {
		select {
		case events <- writeResult{wipeLog: line}:
		default:
		}
	}); err != nil {
		return err
	}
	return flash.Write(ctx, imagePath, bm, f, func(p flash.Progress) {
		pp := p
		select {
		case events <- writeResult{progress: &pp}:
		default:
		}
	})
}

// rebootAfterInstall unmounts, syncs and reboots. Outside the installer
// (a host or a test) it prints the reboot command instead of rebooting
// unless --reboot was given. success says whether the write completed;
// a failed install must never be reported as a success.
func rebootAfterInstall(med *blockdev.Medium, t *terminal, force, success bool) int {
	t.restore()
	if med != nil {
		if err := med.Unmount(); err != nil {
			fmt.Fprintf(os.Stderr, "flasher: %v\n", err)
		}
	}
	unix.Sync()
	willReboot := force || rebootOnExit()
	fmt.Println(rebootMessage(success, willReboot))
	if willReboot {
		if err := unix.Reboot(unix.LINUX_REBOOT_CMD_RESTART); err != nil {
			fmt.Fprintf(os.Stderr, "flasher: reboot failed: %v\n", err)
			return 1
		}
	}
	return 0
}

// rebootMessage is the line printed on the way out. It only claims the
// installation completed when success is true; a failed install says the
// target is incomplete. willReboot distinguishes the real reboot from a
// host run that prints the command instead.
func rebootMessage(success, willReboot bool) string {
	if willReboot {
		if success {
			return "Installation complete. Rebooting."
		}
		return "Rebooting. The installation did not complete; the target is incomplete."
	}
	if success {
		return "Installation complete. Not running as PID 1; run \"reboot\" to restart the machine."
	}
	return "The installation did not complete; the target is incomplete. Not running as PID 1; run \"reboot\" to restart the machine."
}

// rebootOnExit reports whether the installer owns the machine. It is
// normally PID 1, but the initramfs /init shell runs /flasher as a child
// rather than with exec, so a direct child of PID 1 with the initramfs
// marker also counts. On a host neither is true and the caller prints the
// reboot command instead.
func rebootOnExit() bool {
	if os.Getpid() == 1 {
		return true
	}
	if os.Getppid() != 1 {
		return false
	}
	_, err := os.Stat("/etc/ucd-build")
	return err == nil
}

// rescueShell restores the terminal, unmounts the medium and replaces the
// process with an interactive shell.
func rescueShell(med *blockdev.Medium, t *terminal) int {
	t.restore()
	if med != nil {
		_ = med.Unmount()
	}
	fmt.Println("Starting a rescue shell. Type \"exit\" when finished.")
	if _, err := os.Stat("/bin/sh"); err != nil {
		fmt.Fprintf(os.Stderr, "flasher: no /bin/sh available: %v\n", err)
		return 1
	}
	if err := unix.Exec("/bin/sh", []string{"sh", "-i"}, os.Environ()); err != nil {
		fmt.Fprintf(os.Stderr, "flasher: exec /bin/sh: %v\n", err)
		return 1
	}
	return 0
}
