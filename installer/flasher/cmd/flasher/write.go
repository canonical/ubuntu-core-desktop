package main

import (
	"context"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/blockdev"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/flash"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/ui"
)

// runList prints every whole disk from sysRoot/devRoot, including the
// ones the interactive installer would exclude. It never mounts anything,
// so it works as an unprivileged user.
func runList(sysRoot, devRoot string, out io.Writer) error {
	disks, err := blockdev.ListDisks(sysRoot, devRoot)
	if err != nil {
		return err
	}
	selectable := blockdev.SelectableDisks(disks)
	fmt.Fprintf(out, "Disks from %s/block:\n", sysRoot)
	if len(disks) == 0 {
		fmt.Fprintln(out, "  (none found)")
		return nil
	}
	for _, d := range disks {
		status := "selectable"
		switch {
		case d.IsBootMedium:
			status = "excluded: installer medium"
		case d.Optical || strings.HasPrefix(d.Name, "sr"):
			status = "excluded: optical drive"
		}
		size := ui.FormatBytes(d.SizeBytes)
		if d.SizeBytes == 0 {
			size = "unknown"
		}
		model := strings.TrimSpace(d.Model)
		if model == "" {
			model = "-"
		}
		serial := strings.TrimSpace(d.Serial)
		if serial == "" {
			serial = "-"
		}
		fmt.Fprintf(out, "  %-16s %10s  %-24s %-20s %s\n",
			d.Path, size, truncateText(model, 24), serial, status)
	}
	fmt.Fprintf(out, "\n%d disk(s), %d selectable. The installer medium is only identified in interactive mode.\n",
		len(disks), len(selectable))
	return nil
}

// writeConfig is one non-interactive write.
type writeConfig struct {
	imagePath   string
	bmapPath    string
	devPath     string
	expectedSHA string
	out         io.Writer
}

// unverifiedImage is the refusal for a --write without a checksum source.
const unverifiedImage = "refusing to write an unverified image; pass --sha256 or provide SHA256SUMS next to the image"

// resolveExpectedSHA returns the checksum to verify before writing:
// --sha256 when given, otherwise the entry for the image in a SHA256SUMS
// file in the image's directory. There is no "write without a checksum"
// path: a missing or malformed source is a refusal.
func resolveExpectedSHA(imagePath, explicit string) (string, error) {
	if explicit != "" {
		return explicit, nil
	}
	sumsPath := filepath.Join(filepath.Dir(imagePath), "SHA256SUMS")
	data, err := os.ReadFile(sumsPath)
	if err != nil {
		return "", fmt.Errorf("%s (%s: %v)", unverifiedImage, sumsPath, err)
	}
	sum, err := parseSHA256SUMS(data, filepath.Base(imagePath))
	if err != nil {
		return "", fmt.Errorf("%s (%s: %v)", unverifiedImage, sumsPath, err)
	}
	return sum, nil
}

// runWrite is the non-interactive path used by the test harness: parse
// the bmap, verify the compressed image, wipe the target and write the
// mapped ranges. It works on a block device or a regular file and needs
// no terminal.
func runWrite(ctx context.Context, cfg writeConfig) error {
	bm, err := flash.ParseBmapFile(cfg.bmapPath)
	if err != nil {
		return err
	}

	want, err := resolveExpectedSHA(cfg.imagePath, cfg.expectedSHA)
	if err != nil {
		return err
	}
	fmt.Fprintf(cfg.out, "Verifying %s ...\n", cfg.imagePath)
	sum, err := flash.HashFile(ctx, cfg.imagePath, nil)
	if err != nil {
		return err
	}
	if !strings.EqualFold(sum, want) {
		return fmt.Errorf("image checksum mismatch: expected %s, got %s; nothing was written",
			strings.ToLower(want), sum)
	}
	fmt.Fprintf(cfg.out, "Image checksum OK: %s\n", sum)

	f, size, err := openTarget(cfg.devPath, nil)
	if err != nil {
		return err
	}
	defer f.Close()

	if size < bm.ImageSize {
		return fmt.Errorf("%s is %s, the image needs %s; nothing was written",
			cfg.devPath, ui.FormatBytes(size), ui.FormatBytes(bm.ImageSize))
	}

	fmt.Fprintf(cfg.out, "Wiping %s ...\n", cfg.devPath)
	if err := flash.Wipe(f, size, func(line string) {
		fmt.Fprintf(cfg.out, "  %s\n", line)
	}); err != nil {
		return err
	}

	ranges := "ranges"
	if len(bm.Ranges) == 1 {
		ranges = "range"
	}
	fmt.Fprintf(cfg.out, "Writing %s (%d %s) to %s ...\n",
		ui.FormatBytes(bm.MappedBytes()), len(bm.Ranges), ranges, cfg.devPath)
	var last time.Time
	err = flash.Write(ctx, cfg.imagePath, bm, f, func(p flash.Progress) {
		if !last.IsZero() && p.BytesWritten != p.TotalBytes && time.Since(last) < 2*time.Second {
			return
		}
		last = time.Now()
		fmt.Fprintln(cfg.out, ui.ProgressLine(p))
	})
	if err != nil {
		return fmt.Errorf("write failed, the target is incomplete: %w", err)
	}
	fmt.Fprintf(cfg.out, "Installation complete: %s written to %s.\n",
		ui.FormatBytes(bm.MappedBytes()), cfg.devPath)
	return nil
}

// deviceSize returns the size of a block device (BLKGETSIZE64) or a
// regular file (st_size).
func deviceSize(f *os.File) (uint64, error) {
	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return 0, err
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFBLK:
		return unix.IoctlGetUint64(int(f.Fd()), unix.BLKGETSIZE64)
	case unix.S_IFREG:
		return uint64(st.Size), nil
	default:
		return 0, fmt.Errorf("not a block device or regular file")
	}
}

func truncateText(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	if n <= 1 {
		return string(r[:n])
	}
	return string(r[:n-1]) + "~"
}
