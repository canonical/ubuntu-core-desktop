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
// Every 300ms it rebuilds the candidate list from <sysRoot>/block (whole
// disks, their partitions, sr* and loop*), and for each candidate:
//
//  1. if it is already mounted somewhere and that mount contains
//     images/pc.img.zst, use that mount as-is;
//  2. otherwise mount it read-only at a subdirectory of mountRoot, trying
//     the filesystem types in order, and look for images/pc.img.zst. A
//     candidate without the marker is unmounted and the next one tried.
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
			mp := filepath.Join(mountRoot, "medium-"+c.name)
			if err := os.MkdirAll(mp, 0o755); err != nil {
				tried[c.path] = fmt.Sprintf("cannot create mountpoint: %v", err)
				continue
			}
			fstype, err := tryMount(c, mp)
			if err != nil {
				tried[c.path] = err.Error()
				_ = os.Remove(mp)
				continue
			}
			if !hasMediumMarker(mp) {
				_ = unix.Unmount(mp, unix.MNT_DETACH)
				_ = os.Remove(mp)
				tried[c.path] = fmt.Sprintf("mounted as %s but %s is missing", fstype, MediumMarker)
				continue
			}
			m := &Medium{Path: c.path, Mountpoint: mp, FSType: fstype, created: true}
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

// candidate is one mountable block device.
type candidate struct {
	name      string
	path      string
	optical   bool
	removable bool
	volumeID  string
}

// mediumCandidates returns every block device that has a device node,
// ordered optical first, then removable, then by name. Whole disks come
// before their partitions: an isohybrid USB stick carries the ISO9660
// filesystem on the whole device.
func mediumCandidates(sysRoot, devRoot string) []candidate {
	disks, err := listDisks(sysRoot, devRoot, true)
	if err != nil {
		return nil
	}
	out := make([]candidate, 0, len(disks))
	add := func(name, path string, optical, removable bool) {
		if _, err := os.Stat(path); err != nil {
			return
		}
		c := candidate{name: name, path: path, optical: optical, removable: removable}
		if optical {
			if id, err := iso9660VolumeID(path); err == nil {
				c.volumeID = id
			}
		}
		out = append(out, c)
	}
	for _, d := range disks {
		add(d.Name, d.Path, d.Optical, d.Removable)
		for _, p := range d.Partitions {
			add(p.Name, p.Path, d.Optical, d.Removable)
		}
	}
	sort.SliceStable(out, func(i, j int) bool {
		if out[i].optical != out[j].optical {
			return out[i].optical
		}
		if (out[i].volumeID != "") != (out[j].volumeID != "") {
			return out[i].volumeID != ""
		}
		if out[i].removable != out[j].removable {
			return out[i].removable
		}
		return out[i].name < out[j].name
	})
	return out
}

// mountTypes lists the filesystems to try for a candidate, most likely
// first. There is deliberately no kernel auto-detection (empty fstype):
// every candidate disk is probed, including internal disks the user
// never selected, and a read-only mount of a journalling filesystem
// (ext4, xfs, btrfs) still replays a dirty journal and writes to the
// device. Only types that are known not to write when mounted with
// mountOptions are tried.
func mountTypes(c candidate) []string {
	if c.optical {
		return []string{"iso9660", "vfat", "exfat", "ext4"}
	}
	return []string{"vfat", "exfat", "ext4", "iso9660"}
}

// mountOptions returns the mount data for fstype. ext4 is mounted with
// noload so a dirty journal on a disk that is not the medium (a crashed
// or hibernated Linux on a second disk) is not replayed: MS_RDONLY alone
// does not stop ext4 from writing the recovered journal back.
func mountOptions(fstype string) string {
	if fstype == "ext4" {
		return "noload"
	}
	return ""
}

// tryMount mounts c read-only at mp and returns the filesystem type that
// worked.
func tryMount(c candidate, mp string) (string, error) {
	var errs []string
	for _, fstype := range mountTypes(c) {
		if err := unix.Mount(c.path, mp, fstype, unix.MS_RDONLY, mountOptions(fstype)); err != nil {
			errs = append(errs, fmt.Sprintf("%s: %v", fstype, err))
			continue
		}
		return fstype, nil
	}
	reason := strings.Join(errs, ", ")
	if c.volumeID != "" {
		reason = fmt.Sprintf("ISO9660 volume %q: %s", c.volumeID, reason)
	}
	return "", errors.New(reason)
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

// iso9660VolumeID reads the volume identifier from the primary volume
// descriptor (sector 16, offset 40) without mounting. It is only a hint:
// mounting and looking for the marker stays authoritative.
func iso9660VolumeID(devPath string) (string, error) {
	f, err := os.Open(devPath)
	if err != nil {
		return "", err
	}
	defer f.Close()

	buf := make([]byte, 32)
	if _, err := f.ReadAt(buf, 32768+40); err != nil {
		return "", err
	}
	// The volume identifier is a 32-byte field padded with spaces; some
	// mastering tools pad with NUL bytes instead.
	id := strings.TrimSpace(strings.TrimRight(string(buf), "\x00"))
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
