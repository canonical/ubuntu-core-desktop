package main

import (
	"fmt"
	"os"

	"golang.org/x/sys/unix"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/blockdev"
)

// imageSectorSize is the logical sector size the image's GPT is laid out
// for. On a 4Kn disk the firmware looks for the GPT header at byte 4096,
// so a 512-byte-sector image written there does not boot, and the wipe's
// GPT walk (which reads LBA 1 at byte 512) would miss the old table.
const imageSectorSize = 512

// openTarget opens the install target for writing and checks that it is
// still the disk the user confirmed.
//
// Block devices are opened with O_EXCL: the kernel then refuses the open
// with EBUSY while the disk or any of its partitions is mounted or
// otherwise claimed. The installer medium is always mounted while the
// flasher runs, so this is a kernel-enforced backstop behind the sysfs
// boot-medium exclusion. On a regular file (the tests and --write onto an
// image file) O_EXCL without O_CREAT has no effect.
//
// want, when not nil, is the disk from the confirmation screen: its
// MajorMinor must match the opened node's st_rdev, so a kernel name that
// hotplug handed to another disk while the image was still being verified
// is refused rather than erased.
func openTarget(path string, want *blockdev.Disk) (*os.File, uint64, error) {
	f, err := os.OpenFile(path, os.O_RDWR|unix.O_EXCL, 0)
	if err != nil {
		if pe, ok := err.(*os.PathError); ok && pe.Err == unix.EBUSY {
			return nil, 0, fmt.Errorf("open target %s: the disk or one of its partitions is in use (mounted?); refusing to write", path)
		}
		return nil, 0, fmt.Errorf("open target %s: %w", path, err)
	}
	ok := false
	defer func() {
		if !ok {
			f.Close()
		}
	}()

	var st unix.Stat_t
	if err := unix.Fstat(int(f.Fd()), &st); err != nil {
		return nil, 0, fmt.Errorf("stat target %s: %w", path, err)
	}
	isBlock := st.Mode&unix.S_IFMT == unix.S_IFBLK
	if isBlock {
		if want != nil {
			got := blockdev.MajorMinorFromRdev(uint64(st.Rdev))
			if want.MajorMinor == "" || got != want.MajorMinor {
				return nil, 0, fmt.Errorf("target %s is device %s, but the confirmed disk %s was %q; the disk changed, nothing was written",
					path, got, want.Name, want.MajorMinor)
			}
		}
		ssz, err := unix.IoctlGetInt(int(f.Fd()), unix.BLKSSZGET)
		if err != nil {
			return nil, 0, fmt.Errorf("logical sector size of %s: %w", path, err)
		}
		if ssz != imageSectorSize {
			return nil, 0, fmt.Errorf("%s has %d-byte logical sectors; the image needs %d-byte sectors, nothing was written",
				path, ssz, imageSectorSize)
		}
	}

	size, err := deviceSize(f)
	if err != nil {
		return nil, 0, fmt.Errorf("size of %s: %w", path, err)
	}
	if isBlock && want != nil && want.SizeBytes != 0 && size != want.SizeBytes {
		return nil, 0, fmt.Errorf("target %s is now %d bytes, the confirmed disk was %d bytes; the disk changed, nothing was written",
			path, size, want.SizeBytes)
	}
	ok = true
	return f, size, nil
}
