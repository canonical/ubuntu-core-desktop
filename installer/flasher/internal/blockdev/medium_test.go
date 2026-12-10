package blockdev

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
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
	cands := mediumCandidates(f.root, f.dev)
	if len(cands) == 0 {
		t.Fatal("mediumCandidates returned nothing")
	}

	// Optical first, then removable, then fixed disks, whole disk before
	// its partitions.
	if !cands[0].optical || cands[0].name != "sr0" {
		t.Fatalf("first candidate = %+v, want sr0 (optical)", cands[0])
	}

	names := make(map[string]int, len(cands))
	for i, c := range cands {
		names[c.name] = i
	}
	for _, skipped := range []string{"ram0", "zram0", "dm-0", "md0"} {
		if _, ok := names[skipped]; ok {
			t.Errorf("%s offered as a medium candidate", skipped)
		}
	}
	if _, ok := names["loop0"]; !ok {
		t.Error("loop0 not offered as a medium candidate (needed for loop-mounted ISOs)")
	}
	if names["sda"] > names["sda1"] {
		t.Error("sda1 tried before its whole disk sda")
	}
	if names["sdb1"] < names["sr0"] {
		t.Error("removable partition tried before the optical drive")
	}

	// A device without a device node must not be a candidate.
	if err := os.Remove(filepath.Join(f.dev, "sdb1")); err != nil {
		t.Fatalf("remove dev node: %v", err)
	}
	for _, c := range mediumCandidates(f.root, f.dev) {
		if c.name == "sdb1" {
			t.Error("sdb1 still a candidate after its device node disappeared")
		}
	}
}

func TestFindMediumAlreadyMounted(t *testing.T) {
	f := newFakeSysfs(t)
	mnt := filepath.Join(t.TempDir(), "medium")
	writeAttr(t, filepath.Join(mnt, "images", "pc.img.zst"), "not really an image")

	withMountInfo(t, ""+
		"25 30 0:23 / /run rw,nosuid,nodev - tmpfs tmpfs rw\n"+
		"36 35 8:17 / "+mnt+" rw - vfat "+filepath.Join(f.dev, "sdb1")+" rw\n")

	m, err := FindMediumIn(f.root, f.dev, t.TempDir(), 2*time.Second)
	if err != nil {
		t.Fatalf("FindMediumIn: %v", err)
	}
	if m.Path != filepath.Join(f.dev, "sdb1") {
		t.Errorf("Medium.Path = %q, want %q", m.Path, filepath.Join(f.dev, "sdb1"))
	}
	if m.MajorMinor != "8:17" {
		t.Errorf("Medium.MajorMinor = %q, want 8:17", m.MajorMinor)
	}
	if m.FSType != "vfat" {
		t.Errorf("Medium.FSType = %q, want vfat", m.FSType)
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
	mnt := filepath.Join(t.TempDir(), "my medium")
	writeAttr(t, filepath.Join(mnt, "images", "pc.img.zst"), "x")

	escaped := strings.ReplaceAll(mnt, " ", `\040`)
	withMountInfo(t, "36 35 8:17 / "+escaped+" rw - vfat "+filepath.Join(f.dev, "sdb1")+" rw\n")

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
	mnt := t.TempDir() // empty: no images/pc.img.zst
	withMountInfo(t, "36 35 8:17 / "+mnt+" rw - vfat "+filepath.Join(f.dev, "sdb1")+" rw\n")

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
	buf := make([]byte, 32768+72)
	copy(buf[32768+1:], "CD001")
	copy(buf[32768+40:], "UCD_INSTALL")
	if err := os.WriteFile(path, buf, 0o644); err != nil {
		t.Fatalf("write fake PVD: %v", err)
	}
	id, err := iso9660VolumeID(path)
	if err != nil {
		t.Fatalf("iso9660VolumeID: %v", err)
	}
	if id != "UCD_INSTALL" {
		t.Errorf("volume id = %q, want UCD_INSTALL", id)
	}
	if _, err := iso9660VolumeID(filepath.Join(t.TempDir(), "short")); err == nil {
		t.Error("iso9660VolumeID on a short file returned no error")
	}
}

func TestMountTypes(t *testing.T) {
	if got := mountTypes(candidate{optical: true})[0]; got != "iso9660" {
		t.Errorf("optical mountTypes[0] = %q, want iso9660", got)
	}
	if got := mountTypes(candidate{})[0]; got != "vfat" {
		t.Errorf("disk mountTypes[0] = %q, want vfat", got)
	}
	// No kernel auto-detection: it could pick a journalling filesystem
	// that replays its journal on a disk the user never selected.
	for _, c := range []candidate{{}, {optical: true}} {
		for _, ft := range mountTypes(c) {
			if ft == "" {
				t.Errorf("mountTypes(%+v) = %v, want no auto detection", c, mountTypes(c))
			}
		}
	}
	if got := mountOptions("ext4"); got != "noload" {
		t.Errorf("mountOptions(ext4) = %q, want noload", got)
	}
	for _, ft := range []string{"vfat", "exfat", "iso9660"} {
		if got := mountOptions(ft); got != "" {
			t.Errorf("mountOptions(%s) = %q, want none", ft, got)
		}
	}
}

// TestFindMediumFromISO mounts a real ISO through a loop device. It needs
// root and an image containing /images/pc.img.zst:
//
//	BLOCKDEV_TEST_ISO=... sudo -E go test -run TestFindMediumFromISO ./internal/blockdev
func TestFindMediumFromISO(t *testing.T) {
	iso := os.Getenv("BLOCKDEV_TEST_ISO")
	if iso == "" {
		t.Skip("set BLOCKDEV_TEST_ISO to an installer ISO to run")
	}
	if os.Geteuid() != 0 {
		t.Skip("mounting requires root")
	}
	losetup, err := exec.LookPath("losetup")
	if err != nil {
		t.Skip("losetup not available")
	}
	out, err := exec.Command(losetup, "--find", "--show", "--read-only", iso).Output()
	if err != nil {
		t.Fatalf("losetup %s: %v", iso, err)
	}
	loopDev := strings.TrimSpace(string(out))
	defer exec.Command(losetup, "-d", loopDev).Run()

	fi, err := os.Stat(iso)
	if err != nil {
		t.Fatalf("stat %s: %v", iso, err)
	}
	root := t.TempDir()
	dev := t.TempDir()
	writeAttr(t, filepath.Join(root, "block", "loop0", "size"), strconv.FormatInt(fi.Size()/512, 10))
	if err := os.Symlink(loopDev, filepath.Join(dev, "loop0")); err != nil {
		t.Fatalf("symlink loop device: %v", err)
	}

	m, err := FindMediumIn(root, dev, t.TempDir(), 5*time.Second)
	if err != nil {
		t.Fatalf("FindMediumIn: %v", err)
	}
	defer func() {
		if err := m.Unmount(); err != nil {
			t.Errorf("Unmount: %v", err)
		}
	}()
	if !hasMediumMarker(m.Mountpoint) {
		t.Errorf("mountpoint %s does not contain %s", m.Mountpoint, MediumMarker)
	}
	// Regression: Medium.MajorMinor used to be st_rdev of the mountpoint
	// directory, i.e. 0:0, which made MarkBootMedium fail and left a USB
	// medium selectable as an install target.
	if m.MajorMinor == "" || m.MajorMinor == "0:0" {
		t.Fatalf("Medium.MajorMinor = %q, want the mounted filesystem's device", m.MajorMinor)
	}
	if want, err := FilesystemMajorMinor(m.Mountpoint); err == nil && m.MajorMinor != want {
		t.Errorf("Medium.MajorMinor = %q, want %q from the mountpoint", m.MajorMinor, want)
	}
	if ft, _, err := mountInfoFor(m.Mountpoint); err == nil && ft != "" && m.FSType != ft {
		t.Errorf("Medium.FSType = %q, want %q from the mount table", m.FSType, ft)
	}

	// MarkBootMedium must resolve the mounted medium back to its disk.
	if err := os.MkdirAll(filepath.Join(root, "dev", "block"), 0o755); err != nil {
		t.Fatalf("mkdir dev/block: %v", err)
	}
	if err := os.Symlink(filepath.Join("..", "..", "block", "loop0"), filepath.Join(root, "dev", "block", m.MajorMinor)); err != nil {
		t.Fatalf("symlink dev/block/%s: %v", m.MajorMinor, err)
	}
	disks := []Disk{{Name: "loop0", Path: filepath.Join(dev, "loop0")}}
	if err := MarkBootMedium(root, disks, m.MajorMinor); err != nil {
		t.Errorf("MarkBootMedium(%s): %v", m.MajorMinor, err)
	} else if !disks[0].IsBootMedium {
		t.Error("loop0 was not marked as boot medium")
	}
}
