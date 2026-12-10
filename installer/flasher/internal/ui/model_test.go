package ui

import (
	"errors"
	"strings"
	"testing"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/blockdev"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/flash"
)

const goodSum = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

func testBmap(imageSize uint64) *flash.Bmap {
	return &flash.Bmap{
		Version:           "2.0",
		ImageSize:         imageSize,
		BlockSize:         4096,
		BlocksCount:       (imageSize + 4095) / 4096,
		MappedBlocksCount: 1,
		ChecksumType:      "sha256",
		Ranges:            []flash.Range{{Index: 0, First: 0, Last: 0, Chksum: goodSum}},
	}
}

func testImage() Image {
	return Image{
		Path:           "/run/medium/images/pc.img.zst",
		BmapPath:       "/run/medium/images/pc.img.bmap",
		Bmap:           testBmap(5 << 30),
		ExpectedSHA256: goodSum,
	}
}

func testDisks() []blockdev.Disk {
	return []blockdev.Disk{
		{Name: "sda", Path: "/dev/sda", SizeBytes: 8 << 30, Model: "USB Stick", Serial: "USB1", IsBootMedium: true},
		{Name: "nvme0n1", Path: "/dev/nvme0n1", SizeBytes: 500 << 30, Model: "Samsung SSD 980 PRO", Serial: "S6B0NL0R"},
		{Name: "sdb", Path: "/dev/sdb", SizeBytes: 14 << 30, Model: "SanDisk Ultra", Serial: "4C530001"},
		{Name: "sr0", Path: "/dev/sr0", Optical: true, Model: "QEMU DVD-ROM"},
	}
}

// readyModel is a model on the disk list with the image hash already
// verified, so selection and confirmation can be exercised.
func readyModel() *Model {
	m := New()
	m.SetImage(testImage())
	m.SetDisks(testDisks())
	m.StartHash(2 << 30)
	m.HashFinished(goodSum, nil)
	m.MediumFound("/dev/sda1")
	return m
}

// confirmTarget moves the cursor to name and confirms it with its exact
// kernel name.
func confirmTarget(t *testing.T, m *Model, name string) Action {
	t.Helper()
	for i, d := range m.selectable {
		if d.Name == name {
			m.cursor = i
		}
	}
	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionNone {
		t.Fatalf("selecting %s returned %v, want ActionNone", name, a)
	}
	if m.screen != ScreenConfirm {
		t.Fatalf("screen = %v, want confirm", m.screen)
	}
	for _, r := range name {
		m.HandleKey(KeyEvent{Key: KeyRune, Rune: r})
	}
	return m.HandleKey(KeyEvent{Key: KeyEnter})
}

func TestInitialScreen(t *testing.T) {
	m := New()
	if m.Screen() != ScreenMediumSearch {
		t.Fatalf("screen = %v, want medium search", m.Screen())
	}
	if !strings.Contains(m.View(80), "Searching for the installation medium") {
		t.Fatalf("view does not show the search: %q", m.View(80))
	}
}

func TestMediumFailureOffersShellAndReboot(t *testing.T) {
	m := New()
	m.MediumFailed(errors.New("no medium"))
	if m.Screen() != ScreenError {
		t.Fatalf("screen = %v, want error", m.Screen())
	}
	view := m.View(80)
	for _, want := range []string{"Installation medium not found", "no medium", "s  open a rescue shell", "r  reboot"} {
		if !strings.Contains(view, want) {
			t.Fatalf("view does not contain %q:\n%s", want, view)
		}
	}
	if got := m.HandleKey(KeyEvent{Key: KeyRune, Rune: 's'}); got != ActionShell {
		t.Fatalf("s = %v, want ActionShell", got)
	}
	if got := m.HandleKey(KeyEvent{Key: KeyRune, Rune: 'r'}); got != ActionReboot {
		t.Fatalf("r = %v, want ActionReboot", got)
	}
	if got := m.HandleKey(KeyEvent{Key: KeyEnter}); got != ActionNone {
		t.Fatalf("Enter = %v, want ActionNone (only r reboots after a failure)", got)
	}
}

func TestErrorScreenOnlyRebootsOnR(t *testing.T) {
	tests := []struct {
		name  string
		setup func(*Model)
	}{
		{"medium failure", func(m *Model) { m.MediumFailed(errors.New("no medium")) }},
		{"image failure", func(m *Model) { m.ImageFailed(errors.New("bad SHA256SUMS")) }},
		{"hash mismatch", func(m *Model) {
			m.SetImage(testImage())
			m.StartHash(100)
			m.HashFinished(strings.Repeat("f", 64), nil)
		}},
		{"write failure", func(m *Model) {
			m.SetImage(testImage())
			m.WriteFinished(errors.New("short write"))
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			m := New()
			tt.setup(m)
			if m.Screen() != ScreenError {
				t.Fatalf("screen = %v, want error", m.Screen())
			}
			if got := m.HandleKey(KeyEvent{Key: KeyEnter}); got != ActionNone {
				t.Fatalf("Enter = %v, want ActionNone", got)
			}
			if got := m.HandleKey(KeyEvent{Key: KeyRune, Rune: 'r'}); got != ActionReboot {
				t.Fatalf("r = %v, want ActionReboot", got)
			}
			if got := m.HandleKey(KeyEvent{Key: KeyRune, Rune: 'R'}); got != ActionReboot {
				t.Fatalf("R = %v, want ActionReboot", got)
			}
			if got := m.HandleKey(KeyEvent{Key: KeyRune, Rune: 's'}); got != ActionShell {
				t.Fatalf("s = %v, want ActionShell", got)
			}
		})
	}
}

func TestSetDisksExcludesBootMediumAndOptical(t *testing.T) {
	m := readyModel()
	if len(m.selectable) != 2 {
		t.Fatalf("selectable = %d, want 2: %+v", len(m.selectable), m.selectable)
	}
	for _, d := range m.selectable {
		if d.IsBootMedium || d.Optical {
			t.Fatalf("selectable disk %s must not be boot/optical", d.Path)
		}
	}
	if len(m.bootDisks) != 1 || m.bootDisks[0] != "/dev/sda" {
		t.Fatalf("bootDisks = %v, want [/dev/sda]", m.bootDisks)
	}
	if len(m.excluded) != 1 || !strings.Contains(m.excluded[0], "/dev/sr0") {
		t.Fatalf("excluded = %v, want the optical drive", m.excluded)
	}
	view := m.View(80)
	if !strings.Contains(view, "installer medium: /dev/sda (not selectable)") {
		t.Fatalf("view does not show the boot-medium footer:\n%s", view)
	}
	if strings.Contains(view, "/dev/sda1") {
		t.Fatalf("view shows a boot-medium partition as a target:\n%s", view)
	}
}

func TestCursorMovement(t *testing.T) {
	m := readyModel()
	tests := []struct {
		name string
		key  KeyEvent
		want int
	}{
		{"down", KeyEvent{Key: KeyDown}, 1},
		{"down clamps", KeyEvent{Key: KeyDown}, 1},
		{"up", KeyEvent{Key: KeyUp}, 0},
		{"up clamps", KeyEvent{Key: KeyUp}, 0},
		{"j", KeyEvent{Key: KeyRune, Rune: 'j'}, 1},
		{"k", KeyEvent{Key: KeyRune, Rune: 'k'}, 0},
	}
	for _, tt := range tests {
		m.HandleKey(tt.key)
		if m.cursor != tt.want {
			t.Fatalf("%s: cursor = %d, want %d", tt.name, m.cursor, tt.want)
		}
	}
}

func TestTooSmallDiskRefused(t *testing.T) {
	m := New()
	m.SetImage(testImage()) // 5 GiB image
	m.SetDisks([]blockdev.Disk{
		{Name: "sdc", Path: "/dev/sdc", SizeBytes: 4 << 30, Model: "Tiny"},
	})
	m.MediumFound("/dev/sr0")
	m.StartHash(100)
	m.HashFinished(goodSum, nil)

	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionNone {
		t.Fatalf("Enter = %v, want ActionNone", a)
	}
	if m.screen != ScreenDiskList {
		t.Fatalf("screen = %v, want disk list", m.screen)
	}
	if !strings.Contains(m.notice, "too small") || !strings.Contains(m.notice, "Nothing has been written") {
		t.Fatalf("notice = %q, want a size refusal", m.notice)
	}
	if !strings.Contains(m.View(80), "too small") {
		t.Fatalf("view does not show the refusal:\n%s", m.View(80))
	}
}

func TestSmallDiskWarnsButIsAllowed(t *testing.T) {
	m := readyModel()
	m.cursor = 1 // sdb, 14 GiB: below 16 GiB but above the 5 GiB image
	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionNone {
		t.Fatalf("Enter = %v, want ActionNone", a)
	}
	if m.screen != ScreenConfirm {
		t.Fatalf("screen = %v, want confirm", m.screen)
	}
	if !strings.Contains(m.View(80), "smaller than the recommended") {
		t.Fatalf("confirm view has no small-disk warning:\n%s", m.View(80))
	}
}

func TestConfirmationRequiresExactName(t *testing.T) {
	m := readyModel()
	m.cursor = 0 // nvme0n1
	m.HandleKey(KeyEvent{Key: KeyEnter})
	if m.screen != ScreenConfirm {
		t.Fatalf("screen = %v, want confirm", m.screen)
	}
	for _, r := range "yes" {
		m.HandleKey(KeyEvent{Key: KeyRune, Rune: r})
	}
	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionNone {
		t.Fatalf("\"yes\" + Enter = %v, want ActionNone", a)
	}
	if m.screen != ScreenConfirm {
		t.Fatalf("\"yes\" moved to %v, want to stay on confirm", m.screen)
	}
	if !strings.Contains(m.confirmError, "not accepted") {
		t.Fatalf("confirmError = %q", m.confirmError)
	}
	for i := 0; i < 3; i++ {
		m.HandleKey(KeyEvent{Key: KeyBackspace})
	}
	if m.confirmInput != "" {
		t.Fatalf("confirm input = %q after three backspaces, want empty", m.confirmInput)
	}
	for _, r := range "nvme0n1" {
		m.HandleKey(KeyEvent{Key: KeyRune, Rune: r})
	}
	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionStartWrite {
		t.Fatalf("exact name + Enter = %v, want ActionStartWrite", a)
	}
	if m.screen != ScreenWiping {
		t.Fatalf("screen = %v, want wiping", m.screen)
	}
	if !m.DestructiveStarted() {
		t.Fatal("DestructiveStarted = false after confirmation")
	}
}

func TestConfirmationEscGoesBack(t *testing.T) {
	m := readyModel()
	m.cursor = 0
	m.HandleKey(KeyEvent{Key: KeyEnter})
	for _, r := range "nvme" {
		m.HandleKey(KeyEvent{Key: KeyRune, Rune: r})
	}
	m.HandleKey(KeyEvent{Key: KeyEsc})
	if m.screen != ScreenDiskList {
		t.Fatalf("screen = %v, want disk list", m.screen)
	}
	if m.target != nil || m.confirmInput != "" {
		t.Fatalf("target/input not cleared: %+v %q", m.target, m.confirmInput)
	}
	if m.DestructiveStarted() {
		t.Fatal("Esc started the destructive phase")
	}
}

func TestConfirmWhileHashingWaitsForVerification(t *testing.T) {
	m := readyModel()
	m.StartHash(100) // reset: hashing again, not finished
	m.hashFinished = false
	m.cursor = 0
	if a := confirmTarget(t, m, "nvme0n1"); a != ActionNone {
		t.Fatalf("confirm while hashing = %v, want ActionNone", a)
	}
	if m.screen != ScreenVerifying {
		t.Fatalf("screen = %v, want verifying", m.screen)
	}
	if !strings.Contains(m.View(80), "Verifying the installation image") {
		t.Fatalf("view is not the verifying screen:\n%s", m.View(80))
	}
	if a := m.HashFinished(goodSum, nil); a != ActionStartWrite {
		t.Fatalf("HashFinished = %v, want ActionStartWrite", a)
	}
	if m.screen != ScreenWiping {
		t.Fatalf("screen = %v, want wiping", m.screen)
	}
}

func TestHashMismatchBlocksWrite(t *testing.T) {
	m := readyModel()
	m.StartHash(100)
	m.hashFinished = false
	m.cursor = 0
	confirmTarget(t, m, "nvme0n1")
	bad := strings.Repeat("f", 64)
	if a := m.HashFinished(bad, nil); a != ActionNone {
		t.Fatalf("HashFinished(mismatch) = %v, want ActionNone", a)
	}
	if m.screen != ScreenError {
		t.Fatalf("screen = %v, want error", m.screen)
	}
	if m.DestructiveStarted() {
		t.Fatal("a checksum mismatch started the destructive phase")
	}
	view := m.View(80)
	for _, want := range []string{"failed verification", "No data has been written"} {
		if !strings.Contains(view, want) {
			t.Fatalf("view does not contain %q:\n%s", want, view)
		}
	}
}

func TestHashReadErrorBlocksWrite(t *testing.T) {
	m := readyModel()
	m.StartHash(100)
	m.hashFinished = false
	m.cursor = 0
	confirmTarget(t, m, "nvme0n1")
	if a := m.HashFinished("", errors.New("input/output error")); a != ActionNone {
		t.Fatalf("HashFinished(err) = %v, want ActionNone", a)
	}
	if m.screen != ScreenError || m.DestructiveStarted() {
		t.Fatalf("screen = %v, destructive = %v; want error and no write", m.screen, m.DestructiveStarted())
	}
	if !strings.Contains(m.View(80), "input/output error") {
		t.Fatalf("view does not show the read error:\n%s", m.View(80))
	}
}

func TestWriteProgressAndDone(t *testing.T) {
	m := readyModel()
	if a := confirmTarget(t, m, "nvme0n1"); a != ActionStartWrite {
		t.Fatalf("confirm = %v, want ActionStartWrite", a)
	}
	m.AppendWipeLog("wipe: no valid MBR signature")
	m.UpdateWrite(flash.Progress{
		BytesWritten: 52, TotalBytes: 100,
		RangesDone: 3, RangesTotal: 10,
		Rate: 123.4 * (1 << 20), ETA: 21e9,
	})
	if m.screen != ScreenWriting {
		t.Fatalf("screen = %v, want writing", m.screen)
	}
	view := m.View(80)
	for _, want := range []string{"52%", "123.4 MiB/s", "0:21", "range 3/10", "Do not remove the installation medium or power off."} {
		if !strings.Contains(view, want) {
			t.Fatalf("writing view does not contain %q:\n%s", want, view)
		}
	}
	if a := m.WriteFinished(nil); a != ActionNone {
		t.Fatalf("WriteFinished = %v, want ActionNone", a)
	}
	if m.screen != ScreenDone {
		t.Fatalf("screen = %v, want done", m.screen)
	}
	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionReboot {
		t.Fatalf("done + Enter = %v, want ActionReboot", a)
	}
}

func TestWriteFailureSaysTargetIncomplete(t *testing.T) {
	m := readyModel()
	confirmTarget(t, m, "nvme0n1")
	m.WriteFinished(errors.New("short write"))
	if m.screen != ScreenError {
		t.Fatalf("screen = %v, want error", m.screen)
	}
	if !m.DestructiveStarted() {
		t.Fatal("DestructiveStarted = false after a failed write")
	}
	view := m.View(80)
	if !strings.Contains(view, "target is incomplete") || !strings.Contains(view, "short write") {
		t.Fatalf("failure view does not explain the incomplete target:\n%s", view)
	}
}

func TestWipeLogIsTrimmed(t *testing.T) {
	m := New()
	for i := 0; i < 15; i++ {
		m.AppendWipeLog("line")
	}
	if len(m.wipeLog) != maxWipeLines {
		t.Fatalf("wipe log has %d lines, want %d", len(m.wipeLog), maxWipeLines)
	}
}

func TestCtrlCAbortsEveryScreen(t *testing.T) {
	screens := []Screen{
		ScreenMediumSearch, ScreenDiskList, ScreenConfirm, ScreenVerifying,
		ScreenWiping, ScreenWriting, ScreenDone, ScreenError,
	}
	for _, s := range screens {
		m := readyModel()
		m.screen = s
		if a := m.HandleKey(KeyEvent{Key: KeyCtrlC}); a != ActionAbort {
			t.Fatalf("screen %v: Ctrl-C = %v, want ActionAbort", s, a)
		}
	}
}

func TestRescanKey(t *testing.T) {
	m := readyModel()
	if a := m.HandleKey(KeyEvent{Key: KeyRune, Rune: 'r'}); a != ActionRescan {
		t.Fatalf("r = %v, want ActionRescan", a)
	}
}

func TestRescanKeepsCursorOnSameDisk(t *testing.T) {
	m := readyModel()
	m.cursor = 1 // sdb
	// Simulate a rescan that returns the same disks in a new order.
	disks := []blockdev.Disk{
		testDisks()[3],
		testDisks()[1],
		testDisks()[2],
		testDisks()[0],
	}
	m.SetDisks(disks)
	if got := m.selectable[m.cursor].Name; got != "sdb" {
		t.Fatalf("cursor moved to %s after rescan, want sdb", got)
	}
}

func TestBootDiskNames(t *testing.T) {
	m := readyModel()
	names := m.BootDiskNames()
	if len(names) != 1 || names[0] != "sda" {
		t.Fatalf("BootDiskNames = %v, want [sda]", names)
	}
}

func TestNon512ByteSectorDiskRefused(t *testing.T) {
	m := readyModel()
	m.SetDisks([]blockdev.Disk{
		{Name: "sdc", Path: "/dev/sdc", SizeBytes: 64 << 30, LogicalBlockSize: 4096},
	})
	m.cursor = 0

	if a := m.HandleKey(KeyEvent{Key: KeyEnter}); a != ActionNone {
		t.Fatalf("Enter = %v, want ActionNone", a)
	}
	if m.screen != ScreenDiskList {
		t.Fatalf("screen = %v, want disk list", m.screen)
	}
	if !strings.Contains(m.notice, "512-byte") || !strings.Contains(m.notice, "Nothing has been written") {
		t.Fatalf("notice = %q, want a sector-size refusal", m.notice)
	}
}
