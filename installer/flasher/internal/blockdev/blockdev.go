// Package blockdev discovers block devices and the installation medium
// without udev, using only sysfs, device nodes and the kernel's mount(2).
//
// The installer runs from an initramfs with devtmpfs mounted on /dev and
// sysfs on /sys. There is no /dev/disk/by-label, no udev and no
// /proc/partitions guarantee, so everything here is derived from
// <sysRoot>/block and the device nodes below <devRoot>.
//
// All entry points take explicit sysRoot/devRoot arguments so they can be
// tested against a fake sysfs tree; FindMedium is the only convenience
// wrapper that hardcodes /sys and /dev.
package blockdev

import (
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

// Disk is a whole block device as described by sysfs.
//
// Optical is set for sr* devices. They are returned by ListDisks because
// the installation medium may be an optical drive, but SelectableDisks
// never offers them as install targets.
type Disk struct {
	Name       string
	Path       string
	SizeBytes  uint64
	Model      string
	Serial     string
	Removable  bool
	Rotational bool
	// USB is set when the canonical sysfs path contains /usb. USB SSDs
	// and USB-SATA/NVMe enclosures deliberately report removable=0, so
	// the medium filter uses the transport, not the removable flag.
	USB          bool
	Partitions   []Partition
	IsBootMedium bool
	Optical      bool
	// MajorMinor is the sysfs "dev" attribute ("maj:min"). The writer
	// compares it with the opened node's st_rdev, so a name that was
	// reused by hotplug between confirmation and write is refused.
	MajorMinor string
	// LogicalBlockSize is queue/logical_block_size in bytes, 0 when
	// unknown. The image's GPT is laid out for 512-byte sectors.
	LogicalBlockSize uint64
}

// Partition is one partition of a Disk. IsBootMedium mirrors the parent
// Disk so callers that only handle partitions can filter them too.
type Partition struct {
	Name         string
	Path         string
	SizeBytes    uint64
	Number       int
	IsBootMedium bool
}

// targetSkipPrefixes are block devices that can never be install targets
// and are not media: loop devices (no udev means none are set up anyway),
// RAM disks and device-mapper/md aggregates.
var targetSkipPrefixes = []string{"loop", "ram", "zram", "dm-", "md"}

func hasAnyPrefix(name string, prefixes []string) bool {
	for _, p := range prefixes {
		if strings.HasPrefix(name, p) {
			return true
		}
	}
	return false
}

// ListDisks enumerates whole disks below <sysRoot>/block.
//
// Loop, RAM, zram, device-mapper and md devices are skipped. Optical
// drives (sr*) are included with Optical set. Missing sysfs attributes are
// tolerated and leave the corresponding field zero.
func ListDisks(sysRoot, devRoot string) ([]Disk, error) {
	return listDisks(sysRoot, devRoot)
}

func listDisks(sysRoot, devRoot string) ([]Disk, error) {
	blockDir := filepath.Join(sysRoot, "block")
	entries, err := os.ReadDir(blockDir)
	if err != nil {
		return nil, fmt.Errorf("blockdev: reading %s: %w", blockDir, err)
	}
	skip := targetSkipPrefixes

	disks := make([]Disk, 0, len(entries))
	for _, e := range entries {
		name := e.Name()
		if hasAnyPrefix(name, skip) {
			continue
		}
		dir := filepath.Join(blockDir, name)
		// /sys/block entries are symlinks, so e.IsDir() is not enough.
		fi, err := os.Stat(dir)
		if err != nil || !fi.IsDir() {
			continue
		}
		d := Disk{
			Name:             name,
			Path:             filepath.Join(devRoot, name),
			Optical:          strings.HasPrefix(name, "sr"),
			SizeBytes:        readSectors(filepath.Join(dir, "size")),
			Model:            readString(filepath.Join(dir, "device", "model")),
			Serial:           readString(filepath.Join(dir, "device", "serial")),
			Removable:        readBool(filepath.Join(dir, "removable")),
			Rotational:       readBool(filepath.Join(dir, "queue", "rotational")),
			USB:              isUSBTransport(dir),
			Partitions:       readPartitions(sysRoot, devRoot, name),
			MajorMinor:       readString(filepath.Join(dir, "dev")),
			LogicalBlockSize: readUint(filepath.Join(dir, "queue", "logical_block_size")),
		}
		disks = append(disks, d)
	}
	sort.Slice(disks, func(i, j int) bool { return disks[i].Name < disks[j].Name })
	return disks, nil
}

// readPartitions enumerates the partitions of one disk. A subdirectory is a
// partition when it has a "partition" attribute, or when its name is the
// disk name plus an optional "p" and a number (nvme0n1p1, sda1).
func readPartitions(sysRoot, devRoot, disk string) []Partition {
	dir := filepath.Join(sysRoot, "block", disk)
	entries, err := os.ReadDir(dir)
	if err != nil {
		return nil
	}
	parts := make([]Partition, 0, len(entries))
	for _, e := range entries {
		name := e.Name()
		if name == disk {
			continue
		}
		pdir := filepath.Join(dir, name)
		fi, err := os.Stat(pdir)
		if err != nil || !fi.IsDir() {
			continue
		}
		num, ok := partitionNumber(pdir, disk, name)
		if !ok {
			continue
		}
		parts = append(parts, Partition{
			Name:      name,
			Path:      filepath.Join(devRoot, name),
			SizeBytes: readSectors(filepath.Join(pdir, "size")),
			Number:    num,
		})
	}
	sort.Slice(parts, func(i, j int) bool {
		if parts[i].Number != parts[j].Number {
			return parts[i].Number < parts[j].Number
		}
		return parts[i].Name < parts[j].Name
	})
	return parts
}

// partitionNumber reads <part>/partition and falls back to the name suffix.
func partitionNumber(dir, disk, name string) (int, bool) {
	if v, err := strconv.Atoi(readString(filepath.Join(dir, "partition"))); err == nil && v > 0 {
		return v, true
	}
	suffix := strings.TrimPrefix(name, disk)
	if suffix == name {
		return 0, false
	}
	suffix = strings.TrimPrefix(suffix, "p")
	if suffix == "" {
		return 0, false
	}
	v, err := strconv.Atoi(suffix)
	if err != nil || v <= 0 {
		return 0, false
	}
	return v, true
}

// SelectableDisks returns whole disks that may be used as install targets:
// not the boot medium and not an optical drive.
func SelectableDisks(disks []Disk) []Disk {
	out := make([]Disk, 0, len(disks))
	for _, d := range disks {
		if d.IsBootMedium || d.Optical || strings.HasPrefix(d.Name, "sr") {
			continue
		}
		out = append(out, d)
	}
	return out
}

// MarkBootMedium marks the whole disk that owns majorMinor (the medium's
// partition or whole device) and all of its partitions as boot media.
//
// majorMinor is "maj:min" as found in Medium.MajorMinor or from
// MajorMinor(devPath). <sysRoot>/dev/block/<maj>:<min> is resolved with
// filepath.EvalSymlinks; the resolved path contains
// ".../block/<disk>/<part>", so walking up to a name known from disks
// yields the parent whole disk.
func MarkBootMedium(sysRoot string, disks []Disk, majorMinor string) error {
	name, err := parentDiskName(sysRoot, disks, majorMinor)
	if err != nil {
		return err
	}
	for i := range disks {
		if disks[i].Name != name {
			continue
		}
		disks[i].IsBootMedium = true
		for j := range disks[i].Partitions {
			disks[i].Partitions[j].IsBootMedium = true
		}
		return nil
	}
	return fmt.Errorf("blockdev: boot medium %s resolved to disk %q which is not in the disk list", majorMinor, name)
}

// parentDiskName resolves <sysRoot>/dev/block/<maj>:<min> to the name of a
// whole disk present in disks.
func parentDiskName(sysRoot string, disks []Disk, majorMinor string) (string, error) {
	if majorMinor == "" {
		return "", errors.New("blockdev: empty major:minor for boot medium")
	}
	link := filepath.Join(sysRoot, "dev", "block", majorMinor)
	resolved, err := filepath.EvalSymlinks(link)
	if err != nil {
		// A fake or unusually trimmed sysfs may leave the link readable
		// but unresolvable; use its raw target as a fallback.
		target, rerr := os.Readlink(link)
		if rerr != nil {
			return "", fmt.Errorf("blockdev: resolving %s: %w", link, err)
		}
		resolved = filepath.Clean(filepath.Join(filepath.Dir(link), target))
	}

	known := make(map[string]bool, len(disks))
	for _, d := range disks {
		known[d.Name] = true
	}
	comps := strings.Split(resolved, string(os.PathSeparator))
	for i := len(comps) - 1; i >= 0; i-- {
		if known[comps[i]] {
			return comps[i], nil
		}
	}
	// Fallback for a sysfs path whose device name is not in the list (for
	// example a disk that appeared after enumeration): the component after
	// "block" is the whole disk.
	for i, c := range comps {
		if c == "block" && i+1 < len(comps) {
			return comps[i+1], nil
		}
	}
	return "", fmt.Errorf("blockdev: %s does not resolve to a whole disk (%s)", majorMinor, resolved)
}

// MajorMinor returns the "maj:min" of a device node, suitable for
// MarkBootMedium and for comparing against /proc/self/mountinfo. It uses
// st_rdev, so it is only meaningful for device nodes.
func MajorMinor(devPath string) (string, error) {
	var st unix.Stat_t
	if err := unix.Stat(devPath, &st); err != nil {
		return "", fmt.Errorf("blockdev: stat %s: %w", devPath, err)
	}
	return MajorMinorFromRdev(uint64(st.Rdev)), nil
}

// FilesystemMajorMinor returns the "maj:min" of the filesystem containing
// path, using st_dev. Use this for mountpoints and directories: their
// st_rdev is 0, which would produce the bogus device 0:0.
func FilesystemMajorMinor(path string) (string, error) {
	var st unix.Stat_t
	if err := unix.Stat(path, &st); err != nil {
		return "", fmt.Errorf("blockdev: stat %s: %w", path, err)
	}
	return MajorMinorFromRdev(uint64(st.Dev)), nil
}

// MajorMinorFromRdev formats a raw st_rdev as "maj:min".
func MajorMinorFromRdev(rdev uint64) string {
	return fmt.Sprintf("%d:%d", unix.Major(rdev), unix.Minor(rdev))
}

// readSectors reads a sysfs "size" attribute (512-byte units) as bytes.
func readSectors(path string) uint64 {
	b, err := os.ReadFile(path)
	if err != nil {
		return 0
	}
	v, err := strconv.ParseUint(strings.TrimSpace(string(b)), 10, 64)
	if err != nil {
		return 0
	}
	if v > math.MaxUint64/512 {
		return math.MaxUint64
	}
	return v * 512
}

// isUSBTransport reports whether the canonical sysfs path of dir goes
// through a USB host controller. sysfs block entries are symlinks; the
// resolved path of a USB stick, SSD or USB-SATA/NVMe enclosure contains
// /usb even when the device reports removable=0.
func isUSBTransport(dir string) bool {
	resolved, err := filepath.EvalSymlinks(dir)
	if err != nil {
		return false
	}
	return strings.Contains(resolved, "/usb")
}

// readUint reads a decimal sysfs attribute; missing or malformed is 0.
func readUint(path string) uint64 {
	v, err := strconv.ParseUint(readString(path), 10, 64)
	if err != nil {
		return 0
	}
	return v
}

// readString reads a sysfs attribute, trimming surrounding whitespace.
// Missing attributes yield "".
func readString(path string) string {
	b, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

// readBool interprets sysfs' "0"/"1" attributes.
func readBool(path string) bool {
	return readString(path) == "1"
}
