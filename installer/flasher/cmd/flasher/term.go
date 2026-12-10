package main

import (
	"bufio"
	"io"
	"strings"
	"time"

	"golang.org/x/sys/unix"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/ui"
)

// terminal owns the raw-mode state and the full-screen renderer. Restore
// is idempotent so both the deferred cleanup and a signal path can call
// it.
type terminal struct {
	fd       int
	old      *unix.Termios
	out      *bufio.Writer
	restored bool
}

// isTerminal reports whether fd is a terminal (VGA console, ttyS0 or a
// pty all answer the termios ioctl).
func isTerminal(fd int) bool {
	_, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	return err == nil
}

// makeRaw switches fd to raw mode and returns the previous settings.
func makeRaw(fd int) (*unix.Termios, error) {
	old, err := unix.IoctlGetTermios(fd, unix.TCGETS)
	if err != nil {
		return nil, err
	}
	raw := *old
	raw.Iflag &^= unix.IGNBRK | unix.BRKINT | unix.PARMRK | unix.ISTRIP |
		unix.INLCR | unix.IGNCR | unix.ICRNL | unix.IXON
	raw.Oflag &^= unix.OPOST
	raw.Lflag &^= unix.ECHO | unix.ECHONL | unix.ICANON | unix.ISIG | unix.IEXTEN
	raw.Cflag &^= unix.CSIZE | unix.PARENB
	raw.Cflag |= unix.CS8
	raw.Cc[unix.VMIN] = 1
	raw.Cc[unix.VTIME] = 0
	if err := unix.IoctlSetTermios(fd, unix.TCSETS, &raw); err != nil {
		return nil, err
	}
	return old, nil
}

func (t *terminal) hideCursor() {
	t.out.WriteString("\x1b[?25l")
	t.out.Flush()
}

// restore shows the cursor again and puts the terminal back into cooked
// mode. It is safe to call more than once.
func (t *terminal) restore() {
	if t.restored {
		return
	}
	t.restored = true
	t.out.WriteString("\x1b[?25h\r\n")
	t.out.Flush()
	if t.old != nil {
		_ = unix.IoctlSetTermios(t.fd, unix.TCSETS, t.old)
	}
}

// render clears the screen and draws the model.
func (t *terminal) render(m *ui.Model) {
	t.out.WriteString("\x1b[H\x1b[2J")
	writeFrame(t.out, m.View(termWidth(t.fd)))
	t.out.Flush()
}

// writeFrame writes text with CRLF line endings. Raw mode clears OPOST,
// so a bare "\n" only moves the cursor down and leaves it in the current
// column: every line would start further right (the "staircase"). Writing
// "\r\n" is correct regardless of the terminal's ONLCR setting.
func writeFrame(w io.Writer, text string) {
	for _, line := range strings.Split(text, "\n") {
		io.WriteString(w, line)
		io.WriteString(w, "\r\n")
	}
}

func termWidth(fd int) int {
	ws, err := unix.IoctlGetWinsize(fd, unix.TIOCGWINSZ)
	if err != nil || ws.Col == 0 {
		return 80
	}
	return int(ws.Col)
}

// readKeys decodes keys forever and forwards them to keys. A read error
// (including EOF) is reported once on errs.
func readKeys(fd int, keys chan<- ui.KeyEvent, errs chan<- error) {
	for {
		k, err := readKey(fd)
		if err != nil {
			errs <- err
			return
		}
		keys <- k
	}
}

func readByte(fd int) (byte, error) {
	var b [1]byte
	for {
		n, err := unix.Read(fd, b[:])
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			return 0, err
		}
		if n == 0 {
			return 0, io.EOF
		}
		return b[0], nil
	}
}

// readKey decodes one key press. Arrows are ESC [ A/B/C/D (or the
// application-mode ESC O form); a lone ESC is Esc. Ctrl-C is 0x03 because
// raw mode disables ISIG, so it arrives as a byte, not a signal.
func readKey(fd int) (ui.KeyEvent, error) {
	b, err := readByte(fd)
	if err != nil {
		return ui.KeyEvent{}, err
	}
	switch b {
	case 0x03:
		return ui.KeyEvent{Key: ui.KeyCtrlC}, nil
	case '\r', '\n':
		return ui.KeyEvent{Key: ui.KeyEnter}, nil
	case 0x7f, 0x08:
		return ui.KeyEvent{Key: ui.KeyBackspace}, nil
	case 0x1b:
		return readEscape(fd), nil
	}
	if b >= 0x20 && b < 0x7f {
		return ui.KeyEvent{Key: ui.KeyRune, Rune: rune(b)}, nil
	}
	return ui.KeyEvent{Key: ui.KeyNone}, nil
}

func readEscape(fd int) ui.KeyEvent {
	if !readable(fd, 30*time.Millisecond) {
		return ui.KeyEvent{Key: ui.KeyEsc}
	}
	b, err := readByte(fd)
	if err != nil || (b != '[' && b != 'O') {
		return ui.KeyEvent{Key: ui.KeyEsc}
	}
	if !readable(fd, 30*time.Millisecond) {
		return ui.KeyEvent{Key: ui.KeyEsc}
	}
	c, err := readByte(fd)
	if err != nil {
		return ui.KeyEvent{Key: ui.KeyEsc}
	}
	switch c {
	case 'A':
		return ui.KeyEvent{Key: ui.KeyUp}
	case 'B':
		return ui.KeyEvent{Key: ui.KeyDown}
	case 'C':
		return ui.KeyEvent{Key: ui.KeyRight}
	case 'D':
		return ui.KeyEvent{Key: ui.KeyLeft}
	}
	return ui.KeyEvent{Key: ui.KeyEsc}
}

// readable polls fd for input without consuming it.
func readable(fd int, timeout time.Duration) bool {
	pfd := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
	n, err := unix.Poll(pfd, int(timeout/time.Millisecond))
	return err == nil && n > 0 && pfd[0].Revents&unix.POLLIN != 0
}
