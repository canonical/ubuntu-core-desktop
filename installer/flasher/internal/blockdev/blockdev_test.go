package blockdev

import (
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"golang.org/x/sys/unix"
)

// fakeSysfs is a synthetic sysfs + devtmpfs pair that mirrors the layout
// the installer sees:
//
//	<root>/block -> devices/virtual/block   (whole disks and partitions)
//	<root>/dev/block/<maj>:<min> -> ../../devices/virtual/block/<disk>[/<part>]
//	<dev>/<name>                             (device node placeholders)
type fakeSysfs struct {
	root string
	dev  string
}

func writeAttr(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(path), err)
	}
	if err := os.WriteFile(path, []byte(content+"\n"), 0o644); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

// addDisk creates <root>/devices/virtual/block/<name> with the given
// attributes. Empty attribute values are omitted, as real sysfs does.
func (f *fakeSysfs) addDisk(t *testing.T, name string, attrs map[string]string) string {
	t.Helper()
	dir := filepath.Join(f.root, "devices", "virtual", "block", name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", dir, err)
	}
	for attr, value := range attrs {
		if value == "" {
			continue
		}
		writeAttr(t, filepath.Join(dir, attr), value)
	}
	// devtmpfs placeholder so the device looks present.
	if err := os.WriteFile(filepath.Join(f.dev, name), nil, 0o644); err != nil {
		t.Fatalf("create dev node placeholder %s: %v", name, err)
	}
	return dir
}

// addPart creates a partition directory inside a disk and its devtmpfs
// placeholder. partitionAttr may be empty to force name-suffix parsing.
func (f *fakeSysfs) addPart(t *testing.T, disk, part string, attrs map[string]string) {
	t.Helper()
	dir := filepath.Join(f.root, "devices", "virtual", "block", disk, part)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", dir, err)
	}
	for attr, value := range attrs {
		if value == "" {
			continue
		}
		writeAttr(t, filepath.Join(dir, attr), value)
	}
	if err := os.WriteFile(filepath.Join(f.dev, part), nil, 0o644); err != nil {
		t.Fatalf("create dev node placeholder %s: %v", part, err)
	}
}

// linkDevBlock points <root>/dev/block/<maj>:<min> at a disk or partition.
func (f *fakeSysfs) linkDevBlock(t *testing.T, majorMinor, disk, part string) {
	t.Helper()
	target := filepath.Join("..", "..", "devices", "virtual", "block", disk)
	if part != "" {
		target = filepath.Join(target, part)
	}
	link := filepath.Join(f.root, "dev", "block", majorMinor)
	if err := os.MkdirAll(filepath.Dir(link), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(link), err)
	}
	if err := os.Symlink(target, link); err != nil {
		t.Fatalf("symlink %s: %v", link, err)
	}
}

func newFakeSysfs(t *testing.T) *fakeSysfs {
	t.Helper()
	root := t.TempDir()
	dev := t.TempDir()
	if err := os.MkdirAll(filepath.Join(root, "devices", "virtual", "block"), 0o755); err != nil {
		t.Fatalf("mkdir devices tree: %v", err)
	}
	// /sys/block is a symlink into the device tree, like the real thing.
	if err := os.Symlink(filepath.Join("devices", "virtual", "block"), filepath.Join(root, "block")); err != nil {
		t.Fatalf("symlink block: %v", err)
	}
	f := &fakeSysfs{root: root, dev: dev}

	// A fixed disk with two partitions and a boot-medium mapping.
	f.addDisk(t, "sda", map[string]string{
		"size":             "1953525168",
		"device/model":     "Samsung SSD 860 ",
		"device/serial":    "S1234",
		"removable":        "0",
		"queue/rotational": "1",
	})
	f.addPart(t, "sda", "sda1", map[string]string{"partition": "1", "size": "1048576"})
	f.addPart(t, "sda", "sda2", map[string]string{"partition": "2", "size": "2048"})
	// Non-partition subdirectories that must not be mistaken for partitions.
	writeAttr(t, filepath.Join(root, "devices", "virtual", "block", "sda", "queue", "rotational"), "1")

	// A removable USB stick; the serial attribute is missing and the
	// partition number must come from the name suffix.
	f.addDisk(t, "sdb", map[string]string{
		"size":             "60000000",
		"device/model":     "USB Stick",
		"removable":        "1",
		"queue/rotational": "0",
	})
	f.addPart(t, "sdb", "sdb1", map[string]string{"size": "59999999"})

	// NVMe naming: nvme0n1p2 has no "partition" attribute.
	f.addDisk(t, "nvme0n1", map[string]string{
		"size":             "1000215216",
		"device/model":     "Samsung NVMe",
		"device/serial":    "N987",
		"removable":        "0",
		"queue/rotational": "0",
	})
	f.addPart(t, "nvme0n1", "nvme0n1p1", map[string]string{"partition": "1", "size": "1048576"})
	f.addPart(t, "nvme0n1", "nvme0n1p2", map[string]string{"size": "999000000"})

	// Optical drive: a medium candidate, never an install target.
	f.addDisk(t, "sr0", map[string]string{
		"size":             "2000000",
		"device/model":     "QEMU DVD-ROM",
		"removable":        "1",
		"queue/rotational": "0",
	})

	// Devices that must always be skipped.
	for _, name := range []string{"loop0", "ram0", "zram0", "dm-0", "md0"} {
		f.addDisk(t, name, map[string]string{"size": "1024"})
	}

	f.linkDevBlock(t, "8:0", "sda", "")
	f.linkDevBlock(t, "8:1", "sda", "sda1")
	f.linkDevBlock(t, "8:16", "sdb", "")
	f.linkDevBlock(t, "8:17", "sdb", "sdb1")
	f.linkDevBlock(t, "259:0", "nvme0n1", "")
	f.linkDevBlock(t, "259:1", "nvme0n1", "nvme0n1p1")
	f.linkDevBlock(t, "11:0", "sr0", "")
	f.linkDevBlock(t, "7:0", "loop0", "")
	return f
}

func diskByName(t *testing.T, disks []Disk, name string) Disk {
	t.Helper()
	for _, d := range disks {
		if d.Name == name {
			return d
		}
	}
	t.Fatalf("disk %q not found in %v", name, diskNames(disks))
	return Disk{}
}

func diskNames(disks []Disk) []string {
	names := make([]string, 0, len(disks))
	for _, d := range disks {
		names = append(names, d.Name)
	}
	return names
}

func TestListDisks(t *testing.T) {
	f := newFakeSysfs(t)

	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}

	want := []string{"nvme0n1", "sda", "sdb", "sr0"}
	if got := diskNames(disks); !reflect.DeepEqual(got, want) {
		t.Fatalf("disk names = %v, want %v (loop/ram/zram/dm/md must be skipped)", got, want)
	}

	sda := diskByName(t, disks, "sda")
	if sda.Path != filepath.Join(f.dev, "sda") {
		t.Errorf("sda.Path = %q, want %q", sda.Path, filepath.Join(f.dev, "sda"))
	}
	if sda.SizeBytes != 1953525168*512 {
		t.Errorf("sda.SizeBytes = %d, want %d", sda.SizeBytes, uint64(1953525168)*512)
	}
	if sda.Model != "Samsung SSD 860" {
		t.Errorf("sda.Model = %q, want trimmed model", sda.Model)
	}
	if sda.Serial != "S1234" {
		t.Errorf("sda.Serial = %q, want S1234", sda.Serial)
	}
	if sda.Removable || !sda.Rotational {
		t.Errorf("sda Removable=%v Rotational=%v, want false/true", sda.Removable, sda.Rotational)
	}
	if sda.Optical || sda.IsBootMedium {
		t.Errorf("sda Optical=%v IsBootMedium=%v, want false/false", sda.Optical, sda.IsBootMedium)
	}
	if len(sda.Partitions) != 2 {
		t.Fatalf("sda partitions = %v, want 2", sda.Partitions)
	}
	if sda.Partitions[0].Name != "sda1" || sda.Partitions[0].Number != 1 {
		t.Errorf("first sda partition = %+v, want sda1 #1", sda.Partitions[0])
	}
	if sda.Partitions[1].Name != "sda2" || sda.Partitions[1].Number != 2 {
		t.Errorf("second sda partition = %+v, want sda2 #2", sda.Partitions[1])
	}
	if sda.Partitions[0].Path != filepath.Join(f.dev, "sda1") {
		t.Errorf("sda1.Path = %q", sda.Partitions[0].Path)
	}
	if sda.Partitions[0].SizeBytes != 1048576*512 {
		t.Errorf("sda1.SizeBytes = %d", sda.Partitions[0].SizeBytes)
	}

	sdb := diskByName(t, disks, "sdb")
	if !sdb.Removable || sdb.Rotational {
		t.Errorf("sdb Removable=%v Rotational=%v, want true/false", sdb.Removable, sdb.Rotational)
	}
	if sdb.Serial != "" {
		t.Errorf("sdb.Serial = %q, want empty for a missing attribute", sdb.Serial)
	}
	if len(sdb.Partitions) != 1 || sdb.Partitions[0].Number != 1 {
		t.Fatalf("sdb partitions = %+v, want one partition numbered 1 from the name suffix", sdb.Partitions)
	}
	if sdb.Partitions[0].SizeBytes != 59999999*512 {
		t.Errorf("sdb1.SizeBytes = %d", sdb.Partitions[0].SizeBytes)
	}

	nvme := diskByName(t, disks, "nvme0n1")
	if len(nvme.Partitions) != 2 {
		t.Fatalf("nvme0n1 partitions = %+v, want 2", nvme.Partitions)
	}
	for i, want := range []int{1, 2} {
		if nvme.Partitions[i].Number != want {
			t.Errorf("nvme partition %d number = %d, want %d", i, nvme.Partitions[i].Number, want)
		}
	}

	sr := diskByName(t, disks, "sr0")
	if !sr.Optical {
		t.Error("sr0.Optical = false, want true")
	}
	if len(sr.Partitions) != 0 {
		t.Errorf("sr0 partitions = %+v, want none", sr.Partitions)
	}
}

func TestListDisksMissingBlockDir(t *testing.T) {
	if _, err := ListDisks(filepath.Join(t.TempDir(), "nope"), t.TempDir()); err == nil {
		t.Fatal("ListDisks with a missing block directory returned no error")
	}
}

func TestSelectableDisks(t *testing.T) {
	f := newFakeSysfs(t)
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}

	got := diskNames(SelectableDisks(disks))
	want := []string{"nvme0n1", "sda", "sdb"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("SelectableDisks = %v, want %v (sr0 is optical)", got, want)
	}
}

func TestMarkBootMediumPartition(t *testing.T) {
	f := newFakeSysfs(t)
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}

	// 8:1 is sda1: the parent whole disk and all its partitions must be
	// marked, including the siblings.
	if err := MarkBootMedium(f.root, disks, "8:1"); err != nil {
		t.Fatalf("MarkBootMedium(8:1): %v", err)
	}
	sda := diskByName(t, disks, "sda")
	if !sda.IsBootMedium {
		t.Error("sda.IsBootMedium = false, want true")
	}
	for _, p := range sda.Partitions {
		if !p.IsBootMedium {
			t.Errorf("partition %s IsBootMedium = false, want true", p.Name)
		}
	}
	if diskByName(t, disks, "sdb").IsBootMedium {
		t.Error("sdb marked as boot medium, want false")
	}

	got := diskNames(SelectableDisks(disks))
	want := []string{"nvme0n1", "sdb"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("SelectableDisks after marking = %v, want %v", got, want)
	}
}

func TestMarkBootMediumWholeDisk(t *testing.T) {
	f := newFakeSysfs(t)
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}
	if err := MarkBootMedium(f.root, disks, "259:0"); err != nil {
		t.Fatalf("MarkBootMedium(259:0): %v", err)
	}
	nvme := diskByName(t, disks, "nvme0n1")
	if !nvme.IsBootMedium {
		t.Error("nvme0n1.IsBootMedium = false, want true")
	}
	for _, p := range nvme.Partitions {
		if !p.IsBootMedium {
			t.Errorf("partition %s IsBootMedium = false, want true", p.Name)
		}
	}
	if got := diskNames(SelectableDisks(disks)); !reflect.DeepEqual(got, []string{"sda", "sdb"}) {
		t.Fatalf("SelectableDisks = %v, want [sda sdb]", got)
	}
}

func TestMarkBootMediumOptical(t *testing.T) {
	f := newFakeSysfs(t)
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}
	if err := MarkBootMedium(f.root, disks, "11:0"); err != nil {
		t.Fatalf("MarkBootMedium(11:0): %v", err)
	}
	if !diskByName(t, disks, "sr0").IsBootMedium {
		t.Error("sr0.IsBootMedium = false, want true")
	}
}

func TestMarkBootMediumErrors(t *testing.T) {
	f := newFakeSysfs(t)
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}
	if err := MarkBootMedium(f.root, disks, "99:99"); err == nil {
		t.Error("MarkBootMedium(99:99) returned no error for an unknown device")
	}
	if err := MarkBootMedium(f.root, disks, ""); err == nil {
		t.Error("MarkBootMedium(\"\") returned no error")
	}
	for _, d := range disks {
		if d.IsBootMedium {
			t.Errorf("disk %s marked after failed resolutions", d.Name)
		}
	}
}

func TestMajorMinorFromRdev(t *testing.T) {
	// mkdev(8, 17)
	rdev := uint64(8)<<8 | 17
	if got := MajorMinorFromRdev(rdev); got != "8:17" {
		t.Fatalf("MajorMinorFromRdev = %q, want 8:17", got)
	}
}

func TestFilesystemMajorMinor(t *testing.T) {
	for _, path := range []string{"/", t.TempDir()} {
		var st unix.Stat_t
		if err := unix.Stat(path, &st); err != nil {
			t.Fatalf("stat %s: %v", path, err)
		}
		want := MajorMinorFromRdev(uint64(st.Dev))
		got, err := FilesystemMajorMinor(path)
		if err != nil {
			t.Fatalf("FilesystemMajorMinor(%s): %v", path, err)
		}
		if got != want {
			t.Errorf("FilesystemMajorMinor(%s) = %q, want st_dev %q", path, got, want)
		}
		// The bug that shipped: a mountpoint directory has st_rdev 0, so
		// using st_rdev reported 0:0 and the boot medium was never
		// excluded from the install targets.
		if got == "0:0" {
			t.Errorf("FilesystemMajorMinor(%s) = 0:0, want a real filesystem device", path)
		}
	}
}

func TestMajorMinorDeviceNode(t *testing.T) {
	var st unix.Stat_t
	if err := unix.Stat("/dev/null", &st); err != nil {
		t.Skipf("/dev/null not available: %v", err)
	}
	got, err := MajorMinor("/dev/null")
	if err != nil {
		t.Fatalf("MajorMinor(/dev/null): %v", err)
	}
	if want := MajorMinorFromRdev(uint64(st.Rdev)); got != want {
		t.Errorf("MajorMinor(/dev/null) = %q, want st_rdev %q", got, want)
	}
	if got != "1:3" {
		t.Errorf("MajorMinor(/dev/null) = %q, want 1:3", got)
	}
	// A directory must not be a substitute: this is the bug above.
	if got, err := MajorMinor(t.TempDir()); err != nil || got != "0:0" {
		t.Errorf("MajorMinor(dir) = %q, %v; want 0:0 from st_rdev", got, err)
	}
}

func TestListDisksIdentityAttributes(t *testing.T) {
	f := newFakeSysfs(t)
	f.addDisk(t, "vdz", map[string]string{
		"size":                     "2048",
		"dev":                      "8:240",
		"queue/logical_block_size": "4096",
	})
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}
	for i := range disks {
		if disks[i].Name != "vdz" {
			continue
		}
		if disks[i].MajorMinor != "8:240" {
			t.Errorf("MajorMinor = %q, want 8:240", disks[i].MajorMinor)
		}
		if disks[i].LogicalBlockSize != 4096 {
			t.Errorf("LogicalBlockSize = %d, want 4096", disks[i].LogicalBlockSize)
		}
		return
	}
	t.Fatal("vdz not enumerated")
}

// addUSBDisk creates a disk whose canonical sysfs path goes through a USB
// host controller, like a USB stick, SSD or USB-SATA/NVMe enclosure.
func (f *fakeSysfs) addUSBDisk(t *testing.T, name string, attrs map[string]string) string {
	t.Helper()
	dir := filepath.Join(f.root, "devices", "pci0000:00", "usb1", "1-1",
		"1-1:1.0", "block", name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", dir, err)
	}
	for attr, value := range attrs {
		if value == "" {
			continue
		}
		writeAttr(t, filepath.Join(dir, attr), value)
	}
	// /sys/block/<name> is a symlink through the USB topology.
	if err := os.Symlink(dir, filepath.Join(f.root, "block", name)); err != nil {
		t.Fatalf("symlink %s: %v", name, err)
	}
	if err := os.WriteFile(filepath.Join(f.dev, name), nil, 0o644); err != nil {
		t.Fatalf("create dev node placeholder %s: %v", name, err)
	}
	return dir
}

func TestListDisksUSBTransport(t *testing.T) {
	f := newFakeSysfs(t)
	f.addUSBDisk(t, "usbssd", map[string]string{
		"size":                     "2048",
		"removable":                "0",
		"dev":                      "8:240",
		"queue/logical_block_size": "512",
	})
	disks, err := ListDisks(f.root, f.dev)
	if err != nil {
		t.Fatalf("ListDisks: %v", err)
	}
	for _, d := range disks {
		if d.Name != "usbssd" {
			continue
		}
		if !d.USB {
			t.Error("usbssd USB = false, want true from the /usb sysfs path")
		}
		if d.Removable {
			t.Error("usbssd Removable = true, want false (removable=0)")
		}
		if d.MajorMinor != "8:240" {
			t.Errorf("usbssd MajorMinor = %q, want 8:240", d.MajorMinor)
		}
		return
	}
	t.Fatal("usbssd not enumerated")
}
