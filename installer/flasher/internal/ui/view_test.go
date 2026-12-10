package ui

import (
	"errors"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestDiskListView(t *testing.T) {
	m := readyModel()
	view := m.View(80)
	for _, want := range []string{
		"Select the disk to install Ubuntu Core Desktop on.",
		"/dev/nvme0n1",
		"/dev/sdb",
		"Samsung SSD 980 PRO",
		"S6B0NL0R",
		"installer medium: /dev/sda (not selectable)",
		"/dev/sr0 (optical drive, not selectable)",
		"Up/Down or j/k to move, Enter to select, r to rescan.",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("disk list view missing %q:\n%s", want, view)
		}
	}
	if strings.Count(view, "/dev/sda") != 1 {
		t.Fatalf("boot medium appears more than once (only the footer is allowed):\n%s", view)
	}
}

func TestDiskListViewShowsHashing(t *testing.T) {
	m := readyModel()
	m.hashFinished = false
	m.hashBytes = 50
	m.hashTotal = 100
	if !strings.Contains(m.View(80), "Verifying the installation image ... 50%") {
		t.Fatalf("disk list does not show hash progress:\n%s", m.View(80))
	}
}

func TestConfirmView(t *testing.T) {
	m := readyModel()
	m.cursor = 0
	m.HandleKey(KeyEvent{Key: KeyEnter})
	view := m.View(80)
	for _, want := range []string{
		"Confirm the installation target",
		"Device:  /dev/nvme0n1",
		"Name:    nvme0n1",
		"ALL DATA WILL BE ERASED.",
		"Type the device name (nvme0n1)",
		"\"yes\" and \"y\" are not accepted",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("confirm view missing %q:\n%s", want, view)
		}
	}
}

func TestVerifyingView(t *testing.T) {
	m := readyModel()
	m.screen = ScreenVerifying
	m.hashFinished = false
	m.hashBytes = 1 << 20
	m.hashTotal = 4 << 20
	view := m.View(80)
	for _, want := range []string{
		"Verifying the installation image",
		"25%",
		"The target has not been modified.",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("verifying view missing %q:\n%s", want, view)
		}
	}
}

func TestWipingViewShowsLog(t *testing.T) {
	m := readyModel()
	m.screen = ScreenWiping
	m.AppendWipeLog("wipe: no usable GPT: no GPT signature")
	view := m.View(80)
	for _, want := range []string{
		"Removing the old partition table and filesystem signatures.",
		"wipe: no usable GPT: no GPT signature",
		"Do not remove the installation medium or power off.",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("wiping view missing %q:\n%s", want, view)
		}
	}
}

func TestDoneView(t *testing.T) {
	m := readyModel()
	m.screen = ScreenDone
	view := m.View(80)
	for _, want := range []string{
		"Installation complete.",
		"Remove the installation medium and press Enter to reboot.",
	} {
		if !strings.Contains(view, want) {
			t.Fatalf("done view missing %q:\n%s", want, view)
		}
	}
}

func TestErrorViewWithoutShell(t *testing.T) {
	m := New()
	m.fail("Installation failed", "something broke", false)
	view := m.View(80)
	if !strings.Contains(view, "r  reboot") {
		t.Fatalf("error view has no reboot choice:\n%s", view)
	}
	if strings.Contains(view, "rescue shell") {
		t.Fatalf("error view offers a shell when none is allowed:\n%s", view)
	}
}

func TestSpinnerAdvances(t *testing.T) {
	m := New()
	first := m.View(80)
	m.Tick()
	if second := m.View(80); second == first {
		t.Fatalf("spinner did not advance:\n%s", second)
	}
}

func TestImageFailedView(t *testing.T) {
	m := New()
	m.ImageFailed(errors.New("SHA256SUMS: no entry for pc.img.zst"))
	view := m.View(80)
	if !strings.Contains(view, "Cannot use the installation medium") ||
		!strings.Contains(view, "no entry for pc.img.zst") {
		t.Fatalf("image failure view:\n%s", view)
	}
}

func TestViewFitsWidth(t *testing.T) {
	m := New()
	m.ImageFailed(errors.New(strings.Repeat("x", 300)))
	for i, line := range strings.Split(m.View(80), "\n") {
		if n := utf8.RuneCountInString(line); n > 80 {
			t.Fatalf("line %d is %d columns, want <= 80: %q", i, n, line)
		}
	}
}
