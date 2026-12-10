package blockdev

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

const (
	// MediumMarker is the file whose presence identifies a filesystem as
	// the installation medium.
	MediumMarker = "images/pc.img.zst"

	// DefaultMediumTimeout is how long FindMedium polls for the medium
	// when the caller passes a zero timeout. Slow USB sticks need a few
	// seconds to appear in sysfs after the storage modules are loaded.
	DefaultMediumTimeout = 15 * time.Second

	// pollInterval is how often the candidate list is rebuilt and mount
	// attempts are repeated.
	pollInterval = 300 * time.Millisecond

	// ISO9660 uses 2048-byte logical blocks. The primary volume
	// descriptor is at logical block 16, i.e. byte 32768, regardless of
	// the device's logical sector size (512, 4096 or optical 2048).
	iso9660LBASize   = 2048
	iso9660PVDLBA    = 16
	iso9660PVDOffset = iso9660PVDLBA * iso9660LBASize
)

// mountInfoPath is a variable so tests can substitute a fake mount table.
var mountInfoPath = "/proc/self/mountinfo"

// Medium is a mounted installation medium: a filesystem that contains
// images/pc.img.zst.
//
// MajorMinor identifies the device of the mounted filesystem (for a
// partition, the partition itself), so the caller can pass it to
// MarkBootMedium to exclude the whole boot disk from the install targets.
// It is taken from /proc/self/mountinfo (or st_dev), never from st_rdev.
type Medium struct {
	Path       string // device node that was mounted, e.g. /dev/sdb1
	MajorMinor string // "maj:min" of the mounted filesystem's device
	Mountpoint string
	FSType     string

	created bool // mountpoint directory was created by FindMedium
}

// Unmount releases a mount that FindMedium created. A medium that was
// already mounted before FindMedium ran is left alone: it belongs to
// whoever mounted it, and the installer only reads from it.
//
// Unmounting a filesystem that is no longer mounted (EINVAL) is treated as
// success. A busy mount is lazily detached.
func (m *Medium) Unmount() error {
	if m == nil || m.Mountpoint == "" || !m.created {
		return nil
	}
	if err := unix.Unmount(m.Mountpoint, 0); err != nil {
		switch err {
		case unix.EINVAL: // already unmounted
			err = nil
		case unix.EBUSY:
			if derr := unix.Unmount(m.Mountpoint, unix.MNT_DETACH); derr == nil {
				err = nil
			}
		}
		if err != nil {
			return fmt.Errorf("blockdev: unmounting %s: %w", m.Mountpoint, err)
		}
	}
	_ = os.Remove(m.Mountpoint)
	return nil
}

// FindMedium looks for the installation medium below the real /sys and
// /dev, mounting candidates read-only under mountRoot.
func FindMedium(mountRoot string, timeout time.Duration) (*Medium, error) {
	return FindMediumIn("/sys", "/dev", mountRoot, timeout)
}

// FindMediumIn is FindMedium with explicit sysfs/devtmpfs roots so it can
// be tested against a fake tree.
//
// Every 300ms it rebuilds the candidate list from <sysRoot>/block. The
// candidates are whole disks attached through USB or optical drives; an
// installer SSD or enclosure is included by transport even when it
// reports removable=0.
//
// For each candidate:
//
//  1. if it is already mounted somewhere and that mount contains
//     images/pc.img.zst, use that mount as-is;
//  2. otherwise read the ISO9660 primary volume descriptor at byte
//  32768. Only a device with a valid PVD is mounted, read-only as
//     iso9660, and checked for images/pc.img.zst. A candidate without
//     the marker is unmounted and the next one tried.
//
// It returns an error listing every candidate and why it was rejected once
// timeout expires.
func FindMediumIn(sysRoot, devRoot, mountRoot string, timeout time.Duration) (*Medium, error) {
	if timeout <= 0 {
		timeout = DefaultMediumTimeout
	}
	if mountRoot == "" {
		return nil, errors.New("blockdev: FindMediumIn: empty mount root")
	}
	if err := os.MkdirAll(mountRoot, 0o755); err != nil {
		return nil, fmt.Errorf("blockdev: creating mount root %s: %w", mountRoot, err)
	}

	deadline := time.Now().Add(timeout)
	tried := make(map[string]string) // device path -> last reason

	for {
		if m := findMountedMedium(sysRoot, devRoot); m != nil {
			return m, nil
		}
		for _, c := range mediumCandidates(sysRoot, devRoot) {
			if _, err := iso9660VolumeID(c.path); err != nil {
				tried[c.path] = fmt.Sprintf("not an ISO9660 medium: %v", err)
				continue
			}
			mp := filepath.Join(mountRoot, "medium-"+c.name)
			if err := os.MkdirAll(mp, 0o755); err != nil {
				tried[c.path] = fmt.Sprintf("cannot create mountpoint: %v", err)
				continue
			}
			if err := tryMount(c, mp); err != nil {
				tried[c.path] = err.Error()
				_ = os.Remove(mp)
				continue
			}
			if !hasMediumMarker(mp) {
				_ = unix.Unmount(mp, unix.MNT_DETACH)
				_ = os.Remove(mp)
				tried[c.path] = fmt.Sprintf("mounted as iso9660 but %s is missing", MediumMarker)
				continue
			}
			m := &Medium{Path: c.path, Mountpoint: mp, FSType: "iso9660", created: true}
			m.MajorMinor = mediumDevice(mp)
			return m, nil
		}

		remaining := time.Until(deadline)
		if remaining <= 0 {
			break
		}
		if remaining > pollInterval {
			remaining = pollInterval
		}
		time.Sleep(remaining)
	}

	return nil, fmt.Errorf("blockdev: no installation medium containing %s found within %s: %s",
		MediumMarker, timeout, summarizeAttempts(tried))
}

// candidate is one whole disk that can carry the installation medium.
type candidate struct {
	name    string
	path    string
	optical bool
	usb     bool
}

// mediumCandidates returns whole USB-attached or optical disks that have
// a device node, ordered optical first, then USB, then by name.
//
// Partitions are deliberately not candidates: the installer medium is a
// hybrid ISO written to the whole disk, and the ISO9660 primary volume
// descriptor is at byte 32768 of that whole disk. A USB SSD or enclosure
// is included by transport, not by its removable flag: many report
// removable=0.
func mediumCandidates(sysRoot, devRoot string) []candidate {
	disks, err := ListDisks(sysRoot, devRoot)
	if err != nil {
		return nil
	}
	out := make([]candidate, 0, len(disks))
	for _, d := range disks {
		if !d.USB && !d.Optical {
			continue
		}
		if _, err := os.Stat(d.Path); err != nil {
			continue
		}
		out = append(out, candidate{
			name:    d.Name,
			path:    d.Path,
			optical: d.Optical,
			usb:     d.USB,
		})
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].optical != out[j].optical {
			return out[i].optical
		}
		if out[i].usb != out[j].usb {
			return out[i].usb
		}
		return out[i].name < out[j].name
	})
	return out
}

// tryMount mounts the candidate read-only as ISO9660.
func tryMount(c candidate, mp string) error {
	return unix.Mount(c.path, mp, "iso9660", unix.MS_RDONLY, "")
}

// mediumDevice returns the "maj:min" of the filesystem mounted at
// mountpoint. The mount table is authoritative; st_dev is the fallback.
// st_rdev must never be used here: it is 0 for a mountpoint directory,
// which is what once made the boot medium report 0:0 and stay selectable
// as an install target.
func mediumDevice(mountpoint string) string {
	if _, mm, err := mountInfoFor(mountpoint); err == nil && mm != "" {
		return mm
	}
	if mm, err := FilesystemMajorMinor(mountpoint); err == nil {
		return mm
	}
	return ""
}

// findMountedMedium returns the medium if one of the candidates is already
// mounted somewhere that contains images/pc.img.zst.
func findMountedMedium(sysRoot, devRoot string) *Medium {
	entries, err := readMountInfo()
	if err != nil {
		return nil
	}
	cands := mediumCandidates(sysRoot, devRoot)
	if len(cands) == 0 {
		return nil
	}
	byPath := make(map[string]candidate, len(cands))
	byMajorMinor := make(map[string]candidate, len(cands))
	for _, c := range cands {
		byPath[c.path] = c
		if mm, err := MajorMinor(c.path); err == nil {
			byMajorMinor[mm] = c
		}
	}
	for _, e := range entries {
		if !hasMediumMarker(e.Mountpoint) {
			continue
		}
		c, ok := byPath[e.Source]
		if !ok {
			c, ok = byMajorMinor[e.MajorMinor]
		}
		if !ok {
			continue
		}
		return &Medium{
			Path:       c.path,
			MajorMinor: e.MajorMinor,
			Mountpoint: e.Mountpoint,
			FSType:     e.FSType,
		}
	}
	return nil
}

// hasMediumMarker reports whether dir contains the medium marker file.
func hasMediumMarker(dir string) bool {
	fi, err := os.Stat(filepath.Join(dir, filepath.FromSlash(MediumMarker)))
	return err == nil && fi.Mode().IsRegular()
}

// mountEntry is one line of /proc/self/mountinfo.
type mountEntry struct {
	MajorMinor string
	Mountpoint string
	FSType     string
	Source     string
}

// readMountInfo parses the mount table. The mount point and source fields
// are octal-escaped by the kernel (spaces as \040, and so on).
func readMountInfo() ([]mountEntry, error) {
	f, err := os.Open(mountInfoPath)
	if err != nil {
		return nil, err
	}
	defer f.Close()

	var out []mountEntry
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for sc.Scan() {
		fields := strings.Fields(sc.Text())
		if len(fields) < 7 {
			continue
		}
		sep := -1
		for i := 6; i < len(fields); i++ {
			if fields[i] == "-" {
				sep = i
				break
			}
		}
		if sep < 0 || sep+1 >= len(fields) {
			continue
		}
		e := mountEntry{
			MajorMinor: fields[2],
			Mountpoint: unescapeOctal(fields[4]),
			FSType:     fields[sep+1],
		}
		if sep+2 < len(fields) {
			e.Source = unescapeOctal(fields[sep+2])
		}
		out = append(out, e)
	}
	if err := sc.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

// mountInfoFor returns the filesystem type and "maj:min" of the mount at
// mountpoint.
func mountInfoFor(mountpoint string) (fstype, majorMinor string, err error) {
	entries, err := readMountInfo()
	if err != nil {
		return "", "", err
	}
	clean := filepath.Clean(mountpoint)
	for _, e := range entries {
		if filepath.Clean(e.Mountpoint) == clean {
			return e.FSType, e.MajorMinor, nil
		}
	}
	return "", "", fmt.Errorf("blockdev: %s not found in %s", mountpoint, mountInfoPath)
}

// iso9660VolumeID reads and validates the primary volume descriptor
// without mounting the device. The PVD is at ISO9660 logical block 16,
// i.e. byte 32768; this is independent of the device's logical sector
// size and must not be computed as 16 * BLKSSZGET.
func iso9660VolumeID(devPath string) (string, error) {
	f, err := os.Open(devPath)
	if err != nil {
		return "", err
	}
	defer f.Close()

	buf := make([]byte, iso9660LBASize)
	if _, err := f.ReadAt(buf, iso9660PVDOffset); err != nil {
		return "", err
	}
	// Type 1 is the primary volume descriptor; bytes 1..5 are CD001.
	if buf[0] != 0x01 || string(buf[1:6]) != "CD001" {
		return "", errors.New("blockdev: no ISO9660 primary volume descriptor")
	}
	// The volume identifier is a 32-byte field padded with spaces; some
	// mastering tools pad with NUL bytes instead.
	id := strings.TrimSpace(strings.TrimRight(string(buf[40:72]), "\x00"))
	if id == "" {
		return "", errors.New("blockdev: empty ISO9660 volume id")
	}
	return id, nil
}

func summarizeAttempts(tried map[string]string) string {
	if len(tried) == 0 {
		return "no candidate block devices with a device node were found"
	}
	paths := make([]string, 0, len(tried))
	for p := range tried {
		paths = append(paths, p)
	}
	sort.Strings(paths)
	parts := make([]string, 0, len(paths))
	for _, p := range paths {
		parts = append(parts, fmt.Sprintf("%s (%s)", p, tried[p]))
	}
	return strings.Join(parts, "; ")
}

func unescapeOctal(s string) string {
	if !strings.Contains(s, `\`) {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+3 < len(s) && isOctal(s[i+1]) && isOctal(s[i+2]) && isOctal(s[i+3]) {
			v := int(s[i+1]-'0')*64 + int(s[i+2]-'0')*8 + int(s[i+3]-'0')
			b.WriteByte(byte(v))
			i += 3
			continue
		}
		b.WriteByte(s[i])
	}
	return b.String()
}

func isOctal(c byte) bool { return c >= '0' && c <= '7' }
