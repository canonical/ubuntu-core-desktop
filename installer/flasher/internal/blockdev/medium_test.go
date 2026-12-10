package blockdev

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

// withMountInfo points the mount table parser at a fake file for one test.
func withMountInfo(t *testing.T, content string) {
	t.Helper()
	path := filepath.Join(t.TempDir(), "mountinfo")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("write fake mountinfo: %v", err)
	}
	old := mountInfoPath
	mountInfoPath = path
	t.Cleanup(func() { mountInfoPath = old })
}

func TestMediumCandidates(t *testing.T) {
	f := newFakeSysfs(t)
	f.addUSBDisk(t, "usbssd", map[string]string{
		"size":      "2048",
		"removable": "0",
		"dev":       "8:240",
	})
	cands := mediumCandidates(f.root, f.dev)
	if len(cands) != 2 {
		t.Fatalf("mediumCandidates = %+v, want sr0 and usbssd", cands)
	}

	// Optical first, then USB.
	if !cands[0].optical || cands[0].name != "sr0" {
		t.Fatalf("first candidate = %+v, want sr0 (optical)", cands[0])
	}
	if cands[1].name != "usbssd" || cands[1].optical || !cands[1].usb {
		t.Errorf("second candidate = %+v, want USB usbssd", cands[1])
	}

	names := make(map[string]bool, len(cands))
	for _, c := range cands {
		names[c.name] = true
	}
	// Virtual fixed disks, partitions, loop and aggregate devices are not
	// medium candidates, even when the fake disk reports removable=1.
	for _, skipped := range []string{
		"sda", "sda1", "sdb", "sdb1", "nvme0n1", "nvme0n1p1",
		"loop0", "ram0", "zram0", "dm-0", "md0",
	} {
		if names[skipped] {
			t.Errorf("%s offered as a medium candidate", skipped)
		}
	}

	// A candidate without a device node must not be offered.
	if err := os.Remove(filepath.Join(f.dev, "usbssd")); err != nil {
		t.Fatalf("remove dev node: %v", err)
	}
	for _, c := range mediumCandidates(f.root, f.dev) {
		if c.name == "usbssd" {
			t.Error("usbssd still a candidate after its device node disappeared")
		}
	}
}

func TestFindMediumAlreadyMounted(t *testing.T) {
	f := newFakeSysfs(t)
	f.addUSBDisk(t, "usbssd", map[string]string{"size": "2048", "dev": "8:240"})
	mnt := filepath.Join(t.TempDir(), "medium")
	writeAttr(t, filepath.Join(mnt, "images", "pc.img.zst"), "not really an image")

	withMountInfo(t, ""+
		"25 30 0:23 / /run rw,nosuid,nodev - tmpfs tmpfs rw\n"+
		"36 35 8:240 / "+mnt+" rw - iso9660 "+filepath.Join(f.dev, "usbssd")+" rw\n")

	m, err := FindMediumIn(f.root, f.dev, t.TempDir(), 2*time.Second)
	if err != nil {
		t.Fatalf("FindMediumIn: %v", err)
	}
	if m.Path != filepath.Join(f.dev, "usbssd") {
		t.Errorf("Medium.Path = %q, want %q", m.Path, filepath.Join(f.dev, "usbssd"))
	}
	if m.MajorMinor != "8:240" {
		t.Errorf("Medium.MajorMinor = %q, want 8:240", m.MajorMinor)
	}
	if m.FSType != "iso9660" {
		t.Errorf("Medium.FSType = %q, want iso9660", m.FSType)
	}
	if m.Mountpoint != mnt {
		t.Errorf("Medium.Mountpoint = %q, want %q", m.Mountpoint, mnt)
	}
	if m.created {
		t.Error("Medium.created = true for a pre-existing mount")
	}

	// The pre-existing mount is left in place on failure to unmount it, but
	// Unmount must not treat "not a mountpoint" as an error.
	if err := m.Unmount(); err != nil {
		t.Errorf("Unmount of a pre-existing mount: %v", err)
	}
	if _, err := os.Stat(mnt); err != nil {
		t.Errorf("mountpoint directory removed for a pre-existing mount: %v", err)
	}
}

func TestFindMediumEscapedMountpoint(t *testing.T) {
	f := newFakeSysfs(t)
	f.addUSBDisk(t, "usbssd", map[string]string{"size": "2048", "dev": "8:240"})
	mnt := filepath.Join(t.TempDir(), "my medium")
	writeAttr(t, filepath.Join(mnt, "images", "pc.img.zst"), "x")

	escaped := strings.ReplaceAll(mnt, " ", `\040`)
	withMountInfo(t, "36 35 8:240 / "+escaped+" rw - iso9660 "+filepath.Join(f.dev, "usbssd")+" rw\n")

	m, err := FindMediumIn(f.root, f.dev, t.TempDir(), 2*time.Second)
	if err != nil {
		t.Fatalf("FindMediumIn: %v", err)
	}
	if m.Mountpoint != mnt {
		t.Errorf("Medium.Mountpoint = %q, want unescaped %q", m.Mountpoint, mnt)
	}
}

func TestFindMediumIgnoresMountWithoutMarker(t *testing.T) {
	f := newFakeSysfs(t)
	f.addUSBDisk(t, "usbssd", map[string]string{"size": "2048", "dev": "8:240"})
	mnt := t.TempDir() // empty: no images/pc.img.zst
	withMountInfo(t, "36 35 8:240 / "+mnt+" rw - iso9660 "+filepath.Join(f.dev, "usbssd")+" rw\n")

	// A matching mount without the marker must not be accepted; the search
	// then falls through to mount attempts, which fail without root. Keep
	// the timeout short and skip as root, where the real /dev nodes could
	// be mounted.
	if os.Geteuid() == 0 {
		t.Skip("skipping mount attempts as root")
	}
	if m, err := FindMediumIn(f.root, f.dev, t.TempDir(), 150*time.Millisecond); err == nil {
		t.Fatalf("FindMediumIn accepted %+v, which has no marker", m)
	}
}

func TestFindMediumNoMedium(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("skipping mount attempts as root")
	}
	f := newFakeSysfs(t)
	_, err := FindMediumIn(f.root, f.dev, t.TempDir(), 150*time.Millisecond)
	if err == nil {
		t.Fatal("FindMediumIn found a medium in an empty tree")
	}
	msg := err.Error()
	if !strings.Contains(msg, "no installation medium") {
		t.Errorf("error = %q, want it to say no medium was found", msg)
	}
	if !strings.Contains(msg, filepath.Join(f.dev, "sr0")) {
		t.Errorf("error = %q, want it to list the candidates tried", msg)
	}
	if !strings.Contains(msg, MediumMarker) {
		t.Errorf("error = %q, want it to name %s", msg, MediumMarker)
	}
}

func TestMediumDevice(t *testing.T) {
	dir := t.TempDir()

	// The mount table is authoritative and reports the real device.
	withMountInfo(t, "36 35 11:0 / "+dir+" ro - iso9660 /dev/sr0 ro\n")
	if got := mediumDevice(dir); got != "11:0" {
		t.Errorf("mediumDevice with a mount table entry = %q, want 11:0", got)
	}

	// Without a mount table entry, fall back to st_dev, never st_rdev.
	withMountInfo(t, "25 30 0:23 / /run rw - tmpfs tmpfs rw\n")
	var st unix.Stat_t
	if err := unix.Stat(dir, &st); err != nil {
		t.Fatalf("stat %s: %v", dir, err)
	}
	want := MajorMinorFromRdev(uint64(st.Dev))
	got := mediumDevice(dir)
	if got != want {
		t.Errorf("mediumDevice fallback = %q, want st_dev %q", got, want)
	}
	if got == "0:0" {
		t.Error("mediumDevice fallback = 0:0, want a real filesystem device")
	}
}

func TestParseMountInfo(t *testing.T) {
	withMountInfo(t, ""+
		"25 30 0:23 / /run/user/1000 rw,nosuid,nodev shared:1 - tmpfs tmpfs rw\n"+
		"36 35 8:17 / /media/my\\040stick rw - vfat /dev/sdb1 rw\n"+
		"broken line\n")

	entries, err := readMountInfo()
	if err != nil {
		t.Fatalf("readMountInfo: %v", err)
	}
	if len(entries) != 2 {
		t.Fatalf("entries = %+v, want 2", entries)
	}
	if entries[0].MajorMinor != "0:23" || entries[0].Mountpoint != "/run/user/1000" || entries[0].FSType != "tmpfs" {
		t.Errorf("entry 0 = %+v", entries[0])
	}
	if entries[1].Mountpoint != "/media/my stick" {
		t.Errorf("entry 1 mountpoint = %q, want the octal escape decoded", entries[1].Mountpoint)
	}
	if entries[1].MajorMinor != "8:17" || entries[1].FSType != "vfat" || entries[1].Source != "/dev/sdb1" {
		t.Errorf("entry 1 = %+v", entries[1])
	}
}

func TestUnescapeOctal(t *testing.T) {
	cases := map[string]string{
		"/plain":          "/plain",
		`/with\040space`:  "/with space",
		`/tab\011and\134`: "/tab\tand\\",
		`/incomplete\04`:  `/incomplete\04`,
		`/not\999octal`:   `/not\999octal`,
	}
	for in, want := range cases {
		if got := unescapeOctal(in); got != want {
			t.Errorf("unescapeOctal(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestISO9660VolumeID(t *testing.T) {
	path := filepath.Join(t.TempDir(), "disc")
	buf := make([]byte, iso9660PVDOffset+iso9660LBASize)
	buf[iso9660PVDOffset] = 0x01
	copy(buf[iso9660PVDOffset+1:], "CD001")
	copy(buf[iso9660PVDOffset+40:], "UCD-INSTALL")
	if err := os.WriteFile(path, buf, 0o644); err != nil {
		t.Fatalf("write fake PVD: %v", err)
	}
	id, err := iso9660VolumeID(path)
	if err != nil {
		t.Fatalf("iso9660VolumeID: %v", err)
	}
	if id != "UCD-INSTALL" {
		t.Errorf("volume id = %q, want UCD-INSTALL", id)
	}

	// A PVD at 16 * 512 bytes must not be accepted: the ISO9660 logical
	// block is 2048 bytes, not the device's logical sector size.
	wrong := make([]byte, 8192+iso9660LBASize)
	wrong[8192] = 0x01
	copy(wrong[8193:], "CD001")
	copy(wrong[8192+40:], "UCD-INSTALL")
	wrongPath := filepath.Join(t.TempDir(), "wrong-offset")
	if err := os.WriteFile(wrongPath, wrong, 0o644); err != nil {
		t.Fatalf("write wrong-offset PVD: %v", err)
	}
	if _, err := iso9660VolumeID(wrongPath); err == nil {
		t.Error("iso9660VolumeID accepted a PVD at byte 8192")
	}

	if _, err := iso9660VolumeID(filepath.Join(t.TempDir(), "short")); err == nil {
		t.Error("iso9660VolumeID on a short file returned no error")
	}
}
