// Package ui is the installer's screen and state model. It is pure: it
// performs no terminal I/O, touches no block devices and starts no
// goroutines, so every screen and transition can be driven and asserted
// from a table-driven test. The command in cmd/flasher decodes keys,
// renders View and performs the side effects requested by Action.
package ui

import (
	"fmt"
	"strings"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/blockdev"
	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/flash"
)

// Screen identifies the visible screen.
type Screen int

const (
	// ScreenMediumSearch is shown while FindMedium looks for the medium.
	ScreenMediumSearch Screen = iota
	// ScreenDiskList lets the user choose a target disk.
	ScreenDiskList
	// ScreenConfirm asks for the exact device name before erasing.
	ScreenConfirm
	// ScreenVerifying waits for the image hash when it is still running.
	ScreenVerifying
	// ScreenWiping shows the wipe log.
	ScreenWiping
	// ScreenWriting shows the write progress.
	ScreenWriting
	// ScreenDone is the success screen.
	ScreenDone
	// ScreenError is a terminal failure with a rescue shell/reboot choice.
	ScreenError
)

func (s Screen) String() string {
	switch s {
	case ScreenMediumSearch:
		return "medium-search"
	case ScreenDiskList:
		return "disk-list"
	case ScreenConfirm:
		return "confirm"
	case ScreenVerifying:
		return "verifying"
	case ScreenWiping:
		return "wiping"
	case ScreenWriting:
		return "writing"
	case ScreenDone:
		return "done"
	case ScreenError:
		return "error"
	}
	return "unknown"
}

// Key is a decoded key press. Printable keys arrive as KeyRune with Rune
// set; everything else is one of the named keys.
type Key int

const (
	KeyNone Key = iota
	KeyUp
	KeyDown
	KeyLeft
	KeyRight
	KeyEnter
	KeyEsc
	KeyBackspace
	KeyCtrlC
	KeyRune
)

// KeyEvent is one decoded key.
type KeyEvent struct {
	Key  Key
	Rune rune
}

// Action is a side effect the caller must perform after a key press or an
// asynchronous update. The model has already changed to the matching
// screen when an action is returned.
type Action int

const (
	ActionNone Action = iota
	// ActionAbort restores the terminal, unmounts and exits non-zero.
	ActionAbort
	// ActionRescan re-enumerates the disks and calls SetDisks.
	ActionRescan
	// ActionStartWrite runs Wipe and then Write against Target.
	ActionStartWrite
	// ActionReboot unmounts, syncs and reboots.
	ActionReboot
	// ActionShell restores the terminal and starts a rescue shell.
	ActionShell
)

const (
	// MinRecommendedBytes is the size below which the disk list warns
	// that the target is small. The image itself is only ~5.25 GB, so a
	// smaller disk is allowed after the warning.
	MinRecommendedBytes = 16 << 30
	// maxWipeLines bounds the wipe log kept for the wiping screen.
	maxWipeLines = 10
	// maxConfirmInput bounds the typed confirmation.
	maxConfirmInput = 64
)

// Image is the installation image and its expected checksum.
type Image struct {
	Path           string
	BmapPath       string
	Bmap           *flash.Bmap
	ExpectedSHA256 string
}

// Model is the installer state machine.
type Model struct {
	screen  Screen
	spinner int

	mediumPath string

	image        Image
	hashStarted  bool
	hashBytes    int64
	hashTotal    int64
	hashFinished bool
	hashOK       bool
	hashError    string

	disks      []blockdev.Disk
	selectable []blockdev.Disk
	bootDisks  []string
	excluded   []string
	cursor     int
	notice     string

	target       *blockdev.Disk
	confirmInput string
	confirmError string
	pendingWrite bool

	destructiveStarted bool
	wipeLog            []string
	write              flash.Progress

	errorTitle string
	errorText  string
	errorShell bool
}

// New returns a model in the initial medium-search state.
func New() *Model {
	return &Model{screen: ScreenMediumSearch}
}

// Tick advances the spinner. The caller calls it on a timer.
func (m *Model) Tick() { m.spinner++ }

// MediumFound records the medium path and shows the disk list.
func (m *Model) MediumFound(path string) {
	m.mediumPath = path
	m.screen = ScreenDiskList
}

// MediumFailed shows the medium-search failure screen with a rescue
// shell and reboot choice.
func (m *Model) MediumFailed(err error) {
	m.fail("Installation medium not found",
		fmt.Sprintf("%s\n\nMake sure the USB stick or DVD is inserted, then reboot and try again.", err), true)
}

// ImageFailed shows a failure that happened after the medium was found:
// a missing or malformed SHA256SUMS, a bad bmap, an unusable image, or a
// medium whose disk cannot be excluded. In every case no target list is
// shown.
func (m *Model) ImageFailed(err error) {
	m.fail("Cannot use the installation medium",
		fmt.Sprintf("%s\n\nThe installer will not offer any target disks. Check the medium or write it again.", err), true)
}

// SetImage records the image, its bmap and the expected checksum.
func (m *Model) SetImage(img Image) { m.image = img }

// StartHash records that hashing has begun and the compressed image size.
func (m *Model) StartHash(total int64) {
	m.hashStarted = true
	m.hashTotal = total
	m.hashBytes = 0
}

// HashProgress updates the verification percentage.
func (m *Model) HashProgress(done, total int64) {
	m.hashBytes = done
	if total > 0 {
		m.hashTotal = total
	}
}

// HashFinished records the image hash result. A mismatch or read error
// aborts with the target untouched. If the user already confirmed and the
// hash was the only thing still running, the write starts now and
// ActionStartWrite is returned.
func (m *Model) HashFinished(sum string, err error) Action {
	m.hashFinished = true
	switch {
	case err != nil:
		m.hashOK = false
		m.hashError = err.Error()
	case strings.TrimSpace(m.image.ExpectedSHA256) == "":
		m.hashOK = false
		m.hashError = "SHA256SUMS has no checksum for the image"
	case !strings.EqualFold(sum, m.image.ExpectedSHA256):
		m.hashOK = false
		m.hashError = fmt.Sprintf("checksum mismatch: expected %s, got %s",
			strings.ToLower(m.image.ExpectedSHA256), strings.ToLower(sum))
	default:
		m.hashOK = true
		m.hashError = ""
	}
	if !m.hashOK {
		m.pendingWrite = false
		m.fail("Installation image failed verification",
			fmt.Sprintf("%s\n\nNo data has been written.", m.hashError), true)
		return ActionNone
	}
	if m.pendingWrite {
		m.pendingWrite = false
		m.startWrite()
		return ActionStartWrite
	}
	return ActionNone
}

// SetDisks replaces the disk list, re-derives the selectable set, keeps
// the cursor on the same device when it still exists and rebuilds the
// boot-medium/optical footer.
func (m *Model) SetDisks(disks []blockdev.Disk) {
	var selected string
	if m.cursor >= 0 && m.cursor < len(m.selectable) {
		selected = m.selectable[m.cursor].Name
	}

	m.disks = append([]blockdev.Disk(nil), disks...)
	m.selectable = blockdev.SelectableDisks(m.disks)
	m.bootDisks = m.bootDisks[:0]
	m.excluded = m.excluded[:0]
	for _, d := range m.disks {
		if d.IsBootMedium {
			m.bootDisks = append(m.bootDisks, d.Path)
			continue
		}
		if d.Optical || strings.HasPrefix(d.Name, "sr") {
			m.excluded = append(m.excluded, fmt.Sprintf("%s (optical drive, not selectable)", d.Path))
		}
	}

	m.cursor = 0
	if selected != "" {
		for i, d := range m.selectable {
			if d.Name == selected {
				m.cursor = i
				break
			}
		}
	}
	if m.cursor >= len(m.selectable) && len(m.selectable) > 0 {
		m.cursor = len(m.selectable) - 1
	}
	m.notice = ""
}

// SetNotice shows a one-line message under the disk list.
func (m *Model) SetNotice(s string) { m.notice = s }

// AppendWipeLog adds a line to the wiping screen, keeping the last
// maxWipeLines lines.
func (m *Model) AppendWipeLog(line string) {
	if line == "" {
		return
	}
	m.wipeLog = append(m.wipeLog, line)
	if len(m.wipeLog) > maxWipeLines {
		m.wipeLog = m.wipeLog[len(m.wipeLog)-maxWipeLines:]
	}
}

// UpdateWrite records write progress; the first update moves the wiping
// screen on to the writing screen.
func (m *Model) UpdateWrite(p flash.Progress) {
	m.write = p
	if m.screen == ScreenWiping {
		m.screen = ScreenWriting
	}
}

// WriteFinished ends the destructive phase: success shows the done
// screen, an error shows the failure screen and says the target is
// incomplete.
func (m *Model) WriteFinished(err error) Action {
	if err != nil {
		m.fail("Installation failed",
			fmt.Sprintf("%s\n\nThe target is incomplete: do not boot from it. Retry the installation or choose another disk.", err), true)
		return ActionNone
	}
	m.screen = ScreenDone
	return ActionNone
}

// HandleKey applies one key press and returns the side effect the caller
// must perform.
func (m *Model) HandleKey(k KeyEvent) Action {
	if k.Key == KeyCtrlC {
		return ActionAbort
	}
	switch m.screen {
	case ScreenDiskList:
		return m.handleDiskListKey(k)
	case ScreenConfirm:
		return m.handleConfirmKey(k)
	case ScreenDone:
		if k.Key == KeyEnter {
			return ActionReboot
		}
	case ScreenError:
		switch k.Key {
		case KeyRune:
			switch k.Rune {
			case 'r', 'R':
				return ActionReboot
			case 's', 'S':
				if m.errorShell {
					return ActionShell
				}
			}
		}
	}
	return ActionNone
}

func (m *Model) handleDiskListKey(k KeyEvent) Action {
	switch k.Key {
	case KeyUp:
		m.moveCursor(-1)
	case KeyDown:
		m.moveCursor(1)
	case KeyEnter:
		return m.selectDisk()
	case KeyRune:
		switch k.Rune {
		case 'k':
			m.moveCursor(-1)
		case 'j':
			m.moveCursor(1)
		case 'r', 'R':
			m.notice = ""
			return ActionRescan
		}
	}
	return ActionNone
}

func (m *Model) moveCursor(delta int) {
	m.notice = ""
	if len(m.selectable) == 0 {
		m.cursor = 0
		return
	}
	m.cursor += delta
	if m.cursor < 0 {
		m.cursor = 0
	}
	if m.cursor >= len(m.selectable) {
		m.cursor = len(m.selectable) - 1
	}
}

// selectDisk checks the target size and moves to the confirmation screen.
func (m *Model) selectDisk() Action {
	if len(m.selectable) == 0 {
		m.notice = "No selectable disks found. Connect a disk and press r to rescan."
		return ActionNone
	}
	d := m.selectable[m.cursor]
	imgSize := m.imageSize()
	if imgSize == 0 {
		m.notice = "The installation image size is not known yet; cannot select a target."
		return ActionNone
	}
	if d.SizeBytes > 0 && d.SizeBytes < imgSize {
		m.notice = fmt.Sprintf("%s is too small: %s, the image needs %s. Nothing has been written.",
			d.Path, FormatBytes(d.SizeBytes), FormatBytes(imgSize))
		return ActionNone
	}
	if d.LogicalBlockSize != 0 && d.LogicalBlockSize != 512 {
		m.notice = fmt.Sprintf("%s uses %d-byte sectors; the image needs 512-byte sectors and would not boot. Nothing has been written.",
			d.Path, d.LogicalBlockSize)
		return ActionNone
	}
	t := d
	m.target = &t
	m.confirmInput = ""
	m.confirmError = ""
	m.notice = ""
	m.screen = ScreenConfirm
	return ActionNone
}

func (m *Model) handleConfirmKey(k KeyEvent) Action {
	switch k.Key {
	case KeyEsc:
		m.screen = ScreenDiskList
		m.target = nil
		m.confirmInput = ""
		m.confirmError = ""
	case KeyBackspace:
		if m.confirmInput != "" {
			r := []rune(m.confirmInput)
			m.confirmInput = string(r[:len(r)-1])
		}
		m.confirmError = ""
	case KeyEnter:
		return m.confirm()
	case KeyRune:
		if k.Rune >= 0x20 && k.Rune < 0x7f && len([]rune(m.confirmInput)) < maxConfirmInput {
			m.confirmInput += string(k.Rune)
			m.confirmError = ""
		}
	}
	return ActionNone
}

func (m *Model) confirm() Action {
	if m.target == nil {
		m.screen = ScreenDiskList
		return ActionNone
	}
	if m.confirmInput != m.target.Name {
		m.confirmError = fmt.Sprintf("Type %q exactly to confirm; \"yes\" and \"y\" are not accepted. Nothing has been written.",
			m.target.Name)
		return ActionNone
	}
	return m.beginInstall()
}

func (m *Model) beginInstall() Action {
	m.confirmError = ""
	if !m.hashFinished {
		m.pendingWrite = true
		m.screen = ScreenVerifying
		return ActionNone
	}
	if !m.hashOK {
		m.fail("Installation image failed verification",
			fmt.Sprintf("%s\n\nNo data has been written.", m.hashError), true)
		return ActionNone
	}
	m.startWrite()
	return ActionStartWrite
}

func (m *Model) startWrite() {
	m.pendingWrite = false
	m.screen = ScreenWiping
	m.destructiveStarted = true
	m.wipeLog = nil
	m.write = flash.Progress{}
}

func (m *Model) fail(title, text string, shell bool) {
	m.screen = ScreenError
	m.errorTitle = title
	m.errorText = text
	m.errorShell = shell
	m.pendingWrite = false
}

func (m *Model) imageSize() uint64 {
	if m.image.Bmap == nil {
		return 0
	}
	return m.image.Bmap.ImageSize
}

// Screen returns the current screen.
func (m *Model) Screen() Screen { return m.screen }

// Target returns the selected target, or nil.
func (m *Model) Target() *blockdev.Disk { return m.target }

// BootDiskNames returns the kernel names of the disks currently marked as
// the installer medium, so a rescan can keep them excluded even when the
// major:minor mapping fails again.
func (m *Model) BootDiskNames() []string {
	var names []string
	for _, d := range m.disks {
		if d.IsBootMedium {
			names = append(names, d.Name)
		}
	}
	return names
}

// Image returns a copy of the image description.
func (m *Model) Image() Image { return m.image }

// DestructiveStarted reports whether Wipe/Write have been started.
func (m *Model) DestructiveStarted() bool { return m.destructiveStarted }
