package main

import (
	"bytes"
	"context"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/blockdev"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/ui"
)

func writeSysAttr(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
}

func addFakeDisk(t *testing.T, sysRoot, devRoot, name string, sizeBytes uint64, model, serial string) {
	t.Helper()
	dir := filepath.Join(sysRoot, "devices", "virtual", "block", name)
	writeSysAttr(t, filepath.Join(dir, "size"), fmt.Sprintf("%d", sizeBytes/512))
	if model != "" {
		writeSysAttr(t, filepath.Join(dir, "device", "model"), model)
	}
	if serial != "" {
		writeSysAttr(t, filepath.Join(dir, "device", "serial"), serial)
	}
	writeSysAttr(t, filepath.Join(dir, "removable"), "0")
	writeSysAttr(t, filepath.Join(dir, "queue", "rotational"), "1")
	if err := os.WriteFile(filepath.Join(devRoot, name), nil, 0o644); err != nil {
		t.Fatal(err)
	}
}

// fakeInstallTree builds a fake /sys + /dev: sda is the boot medium (with
// sda1), nvme0n1 is the target (a regular file of imageSize bytes) and sdb
// is another candidate.
func fakeInstallTree(t *testing.T, imageSize int) (sysRoot, devRoot string) {
	t.Helper()
	sysRoot = t.TempDir()
	devRoot = t.TempDir()
	if err := os.MkdirAll(filepath.Join(sysRoot, "devices", "virtual", "block"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Join("devices", "virtual", "block"), filepath.Join(sysRoot, "block")); err != nil {
		t.Fatal(err)
	}

	addFakeDisk(t, sysRoot, devRoot, "sda", 8<<30, "USB Stick", "USB1")
	partDir := filepath.Join(sysRoot, "devices", "virtual", "block", "sda", "sda1")
	writeSysAttr(t, filepath.Join(partDir, "partition"), "1")
	writeSysAttr(t, filepath.Join(partDir, "size"), fmt.Sprintf("%d", (1<<30)/512))
	if err := os.WriteFile(filepath.Join(devRoot, "sda1"), nil, 0o644); err != nil {
		t.Fatal(err)
	}

	addFakeDisk(t, sysRoot, devRoot, "nvme0n1", 64<<30, "Samsung SSD 980 PRO", "S6B0NL0R")
	if err := os.WriteFile(filepath.Join(devRoot, "nvme0n1"),
		bytes.Repeat([]byte{0xAA}, imageSize), 0o600); err != nil {
		t.Fatal(err)
	}

	addFakeDisk(t, sysRoot, devRoot, "sdb", 32<<30, "SanDisk Ultra", "4C530001")

	if err := os.MkdirAll(filepath.Join(sysRoot, "dev", "block"), 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(sysRoot, "dev", "block", "8:1")
	target := filepath.Join("..", "..", "devices", "virtual", "block", "sda", "sda1")
	if err := os.Symlink(target, link); err != nil {
		t.Fatal(err)
	}
	return sysRoot, devRoot
}

// TestLoadMediumDrivesFullInstall exercises the interactive wiring without
// a terminal: load the medium, verify the image, exclude the boot medium,
// confirm the target by name and write it to the fake device file.
func TestLoadMediumDrivesFullInstall(t *testing.T) {
	dir := t.TempDir()
	images := filepath.Join(dir, "images")
	if err := os.MkdirAll(images, 0o755); err != nil {
		t.Fatal(err)
	}
	const blockSize = 4096
	data := randomData(1<<20 + 777)
	spans := [][2]uint64{{0, 1}, {4, 4}, {6, 40}, {100, 120}, {255, 256}}
	imgPath, bmapPath := buildFixture(t, images, data, blockSize, spans)
	sums := fmt.Sprintf("%s  pc.img.zst\n%s  pc.img.bmap\n",
		fileSHA256(t, imgPath), fileSHA256(t, bmapPath))
	if err := os.WriteFile(filepath.Join(images, "SHA256SUMS"), []byte(sums), 0o644); err != nil {
		t.Fatal(err)
	}

	sysRoot, devRoot := fakeInstallTree(t, len(data))
	med := &blockdev.Medium{
		Path:       "/dev/sda1",
		MajorMinor: "8:1",
		Mountpoint: dir,
		FSType:     "vfat",
	}

	m := ui.New()
	ctx := context.Background()
	ch, err := loadMedium(ctx, m, med, sysRoot, devRoot)
	if err != nil {
		t.Fatalf("loadMedium: %v", err)
	}
	if m.Screen() != ui.ScreenDiskList {
		t.Fatalf("screen = %v, want disk list", m.Screen())
	}

	var h hashResult
	for {
		select {
		case h = <-ch:
		case <-time.After(10 * time.Second):
			t.Fatal("timed out waiting for the image hash")
		}
		if h.finished {
			break
		}
	}
	if h.err != nil {
		t.Fatalf("hash: %v", h.err)
	}
	if a := m.HashFinished(h.sum, h.err); a != ui.ActionNone {
		t.Fatalf("HashFinished before confirmation = %v, want ActionNone", a)
	}

	view := m.View(200)
	for _, want := range []string{
		fmt.Sprintf("installer medium: %s (not selectable)", filepath.Join(devRoot, "sda")),
		filepath.Join(devRoot, "nvme0n1"),
		filepath.Join(devRoot, "sdb"),
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("disk list view missing %q:\n%s", want, view)
		}
	}
	if strings.Contains(view, filepath.Join(devRoot, "sda1")) {
		t.Fatalf("boot-medium partition offered as a target:\n%s", view)
	}
	// The selectable list is [nvme0n1, sdb]; select the first one.
	if a := m.HandleKey(ui.KeyEvent{Key: ui.KeyEnter}); a != ui.ActionNone {
		t.Fatalf("select = %v, want ActionNone", a)
	}
	if m.Screen() != ui.ScreenConfirm {
		t.Fatalf("screen = %v, want confirm", m.Screen())
	}
	for _, r := range "nvme0n1" {
		m.HandleKey(ui.KeyEvent{Key: ui.KeyRune, Rune: r})
	}
	if a := m.HandleKey(ui.KeyEvent{Key: ui.KeyEnter}); a != ui.ActionStartWrite {
		t.Fatalf("confirm = %v, want ActionStartWrite", a)
	}

	job := startWrite(ctx, m)
	var writeErr error
	select {
	case writeErr = <-job.result:
	case <-time.After(30 * time.Second):
		t.Fatal("timed out waiting for the write")
	}
	if writeErr != nil {
		t.Fatalf("write: %v", writeErr)
	}
	if a := m.WriteFinished(writeErr); a != ui.ActionNone {
		t.Fatalf("WriteFinished = %v, want ActionNone", a)
	}
	if m.Screen() != ui.ScreenDone {
		t.Fatalf("screen = %v, want done", m.Screen())
	}

	got, err := os.ReadFile(filepath.Join(devRoot, "nvme0n1"))
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range spans {
		off := s[0] * blockSize
		end := (s[1] + 1) * blockSize
		if end > uint64(len(data)) {
			end = uint64(len(data))
		}
		if !bytes.Equal(got[off:end], data[off:end]) {
			t.Fatalf("range %d-%d does not match the source image", s[0], s[1])
		}
	}
}

// mediumFixture builds a medium directory with images/* and a fake
// sysfs/dev tree whose sda1 is the medium.
func mediumFixture(t *testing.T) (dir, sysRoot, devRoot string) {
	t.Helper()
	dir = t.TempDir()
	images := filepath.Join(dir, "images")
	if err := os.MkdirAll(images, 0o755); err != nil {
		t.Fatal(err)
	}
	data := randomData(64 << 10)
	imgPath, bmapPath := buildFixture(t, images, data, 4096, [][2]uint64{{0, 3}})
	sums := fmt.Sprintf("%s  pc.img.zst\n%s  pc.img.bmap\n",
		fileSHA256(t, imgPath), fileSHA256(t, bmapPath))
	if err := os.WriteFile(filepath.Join(images, "SHA256SUMS"), []byte(sums), 0o644); err != nil {
		t.Fatal(err)
	}
	sysRoot, devRoot = fakeInstallTree(t, len(data))
	return dir, sysRoot, devRoot
}

func TestRescanKeepsBootMediumExcluded(t *testing.T) {
	dir, sysRoot, devRoot := mediumFixture(t)
	m := ui.New()
	med := &blockdev.Medium{Path: "/dev/sda1", MajorMinor: "8:1", Mountpoint: dir}

	// Establish the initial state the way the installer does: loadMedium
	// marks the boot medium and records it in the model.
	ch, err := loadMedium(context.Background(), m, med, sysRoot, devRoot)
	if err != nil {
		t.Fatalf("loadMedium: %v", err)
	}
	for {
		h := <-ch
		if h.finished {
			if h.err != nil {
				t.Fatalf("hash: %v", h.err)
			}
			break
		}
	}
	boot := filepath.Join(devRoot, "sda")
	if !strings.Contains(m.View(200), "installer medium: "+boot+" (not selectable)") {
		t.Fatalf("loadMedium did not mark the boot medium:\n%s", m.View(200))
	}

	if err := rescanDisks(m, med, sysRoot, devRoot); err != nil {
		t.Fatalf("first rescan: %v", err)
	}
	if !strings.Contains(m.View(200), "installer medium: "+boot+" (not selectable)") {
		t.Fatalf("first rescan lost the boot-medium exclusion:\n%s", m.View(200))
	}

	// The mapping now fails; the rescan must fail rather than show a list
	// that might re-offer the medium, and the old exclusion must survive.
	med.MajorMinor = "9:9"
	if err := rescanDisks(m, med, sysRoot, devRoot); err == nil {
		t.Fatal("rescan with an unresolvable medium succeeded")
	}
	view := m.View(200)
	if !strings.Contains(view, "installer medium: "+boot+" (not selectable)") {
		t.Fatalf("failed rescan lost the boot-medium exclusion:\n%s", view)
	}

	// An unknown medium is a refusal too.
	med.MajorMinor = ""
	if err := rescanDisks(m, med, sysRoot, devRoot); err == nil {
		t.Fatal("rescan with an unknown medium succeeded")
	}
	if err := rescanDisks(m, nil, sysRoot, devRoot); err == nil {
		t.Fatal("rescan with a nil medium succeeded")
	}
}

func TestLoadMediumRefusesUnknownBootMedium(t *testing.T) {
	dir, sysRoot, devRoot := mediumFixture(t)

	for _, majorMinor := range []string{"", "9:9"} {
		m := ui.New()
		med := &blockdev.Medium{Path: "/dev/sda1", MajorMinor: majorMinor, Mountpoint: dir}
		if _, err := loadMedium(context.Background(), m, med, sysRoot, devRoot); err == nil {
			t.Fatalf("loadMedium with major:minor %q succeeded", majorMinor)
		}
		if m.Screen() == ui.ScreenDiskList {
			t.Fatalf("loadMedium with major:minor %q showed the disk list", majorMinor)
		}
		if strings.Contains(m.View(200), "Select the disk to install") {
			t.Fatalf("loadMedium with major:minor %q offered targets:\n%s", majorMinor, m.View(200))
		}
	}
}

func TestRebootMessage(t *testing.T) {
	tests := []struct {
		success, willReboot bool
		want                string
	}{
		{true, true, "Installation complete. Rebooting."},
		{false, true, "Rebooting. The installation did not complete; the target is incomplete."},
		{true, false, "Installation complete. Not running as PID 1; run \"reboot\" to restart the machine."},
		{false, false, "The installation did not complete; the target is incomplete. Not running as PID 1; run \"reboot\" to restart the machine."},
	}
	for _, tt := range tests {
		if got := rebootMessage(tt.success, tt.willReboot); got != tt.want {
			t.Errorf("rebootMessage(%v, %v) = %q, want %q", tt.success, tt.willReboot, got, tt.want)
		}
	}
}
