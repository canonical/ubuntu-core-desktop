package main

import (
	"bufio"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"golang.org/x/sys/unix"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/ui"
)

// openPTY returns a pty master/slave pair. The test skips when the host
// has no /dev/ptmx (some minimal containers).
func openPTY(t *testing.T) (master, slave *os.File) {
	t.Helper()
	m, err := os.OpenFile("/dev/ptmx", os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		t.Skipf("cannot open /dev/ptmx: %v", err)
	}
	if err := unix.IoctlSetPointerInt(int(m.Fd()), unix.TIOCSPTLCK, 0); err != nil {
		m.Close()
		t.Fatalf("unlock ptmx: %v", err)
	}
	n, err := unix.IoctlGetInt(int(m.Fd()), unix.TIOCGPTN)
	if err != nil {
		m.Close()
		t.Fatalf("pty number: %v", err)
	}
	s, err := os.OpenFile(fmt.Sprintf("/dev/pts/%d", n), os.O_RDWR|unix.O_NOCTTY, 0)
	if err != nil {
		m.Close()
		t.Fatalf("open pty slave: %v", err)
	}
	return m, s
}

// readPTY reads until the master has been idle for 100ms after the first
// byte (or the 2s deadline expires).
func readPTY(t *testing.T, f *os.File) []byte {
	t.Helper()
	fd := int(f.Fd())
	buf := make([]byte, 4096)
	var out []byte
	deadline := time.Now().Add(2 * time.Second)
	for {
		if time.Now().After(deadline) {
			t.Fatalf("timed out reading the pty (got %d bytes)", len(out))
		}
		pfd := []unix.PollFd{{Fd: int32(fd), Events: unix.POLLIN}}
		n, err := unix.Poll(pfd, 100)
		if err == unix.EINTR {
			continue
		}
		if err != nil {
			t.Fatalf("poll pty: %v", err)
		}
		if n == 0 {
			if len(out) > 0 {
				return out
			}
			continue
		}
		m, err := unix.Read(fd, buf)
		if m > 0 {
			out = append(out, buf[:m]...)
		}
		if err != nil && err != unix.EAGAIN && err != unix.EINTR {
			t.Fatalf("read pty: %v", err)
		}
	}
}

// TestRenderCRLFFits80Columns renders a frame with a very long line on a
// real pty in raw mode and checks that every line break is CRLF (the
// staircase bug) and that no line exceeds 80 columns.
func TestRenderCRLFFits80Columns(t *testing.T) {
	master, slave := openPTY(t)
	defer master.Close()
	defer slave.Close()

	if err := unix.IoctlSetWinsize(int(slave.Fd()), unix.TIOCSWINSZ,
		&unix.Winsize{Col: 80, Row: 24}); err != nil {
		t.Fatalf("set winsize: %v", err)
	}
	old, err := makeRaw(int(slave.Fd()))
	if err != nil {
		t.Fatalf("makeRaw: %v", err)
	}
	defer func() {
		if err := unix.IoctlSetTermios(int(slave.Fd()), unix.TCSETS, old); err != nil {
			t.Errorf("restore termios: %v", err)
		}
	}()

	// A long unbreakable word forces the width limiter to split it.
	m := ui.New()
	m.ImageFailed(errors.New(strings.Repeat("x", 300)))

	term := &terminal{fd: int(slave.Fd()), out: bufio.NewWriter(slave)}
	term.render(m)

	frame := readPTY(t, master)
	text := string(frame)
	if !strings.Contains(text, "\x1b[H\x1b[2J") {
		t.Fatalf("frame has no clear/home sequence: %q", text)
	}
	for i, b := range frame {
		if b == '\n' && (i == 0 || frame[i-1] != '\r') {
			t.Fatalf("bare \\n at byte %d (staircase): %q", i, text)
		}
	}
	lines := strings.Split(text, "\r\n")
	for i, line := range lines {
		line = strings.TrimPrefix(line, "\x1b[H\x1b[2J")
		if n := utf8.RuneCountInString(line); n > 80 {
			t.Fatalf("line %d is %d columns, want <= 80: %q", i, n, line)
		}
	}
}

// TestWriteFrameCRLF is the cheap non-pty companion: every newline the
// renderer emits is preceded by a carriage return.
func TestWriteFrameCRLF(t *testing.T) {
	var b strings.Builder
	writeFrame(&b, "one\ntwo\n")
	got := b.String()
	if got != "one\r\ntwo\r\n\r\n" {
		t.Fatalf("writeFrame = %q", got)
	}
	for i := 0; i < len(got); i++ {
		if got[i] == '\n' && (i == 0 || got[i-1] != '\r') {
			t.Fatalf("bare \\n at byte %d in %q", i, got)
		}
	}
}
