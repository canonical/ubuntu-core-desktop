package ui

import (
	"strings"
	"testing"
	"time"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/flash"
)

func TestFormatBytes(t *testing.T) {
	tests := []struct {
		in   uint64
		want string
	}{
		{0, "0 B"},
		{1023, "1023 B"},
		{1024, "1.0 KiB"},
		{1536, "1.5 KiB"},
		{5 << 20, "5.0 MiB"},
		{5 << 30, "5.0 GiB"},
		{500 << 30, "500.0 GiB"},
	}
	for _, tt := range tests {
		if got := FormatBytes(tt.in); got != tt.want {
			t.Errorf("FormatBytes(%d) = %q, want %q", tt.in, got, tt.want)
		}
	}
}

func TestPercent(t *testing.T) {
	tests := []struct {
		done, total uint64
		want        int
	}{
		{0, 0, 0},
		{0, 100, 0},
		{1, 3, 33},
		{50, 100, 50},
		{99, 100, 99},
		{100, 100, 100},
		{200, 100, 100},
	}
	for _, tt := range tests {
		if got := Percent(tt.done, tt.total); got != tt.want {
			t.Errorf("Percent(%d, %d) = %d, want %d", tt.done, tt.total, got, tt.want)
		}
	}
}

func TestProgressBar(t *testing.T) {
	tests := []struct {
		percent, width int
		want           string
	}{
		{0, 10, "[..........]"},
		{50, 10, "[#####.....]"},
		{100, 4, "[####]"},
		{150, 4, "[####]"},
		{-1, 4, "[....]"},
		{50, 0, "[.]"},
	}
	for _, tt := range tests {
		if got := ProgressBar(tt.percent, tt.width); got != tt.want {
			t.Errorf("ProgressBar(%d, %d) = %q, want %q", tt.percent, tt.width, got, tt.want)
		}
	}
}

func TestFormatETA(t *testing.T) {
	tests := []struct {
		in   time.Duration
		want string
	}{
		{0, "0:00"},
		{30 * time.Second, "0:30"},
		{90 * time.Second, "1:30"},
		{time.Hour + time.Minute + time.Second, "1:01:01"},
	}
	for _, tt := range tests {
		if got := FormatETA(tt.in); got != tt.want {
			t.Errorf("FormatETA(%v) = %q, want %q", tt.in, got, tt.want)
		}
	}
}

func TestProgressLine(t *testing.T) {
	line := ProgressLine(flash.Progress{
		BytesWritten: 52, TotalBytes: 100,
		RangesDone: 3, RangesTotal: 10,
		Rate: 123.4 * (1 << 20), ETA: 21e9,
	})
	for _, want := range []string{"52%", "123.4 MiB/s", "0:21", "range 3/10", "52 B of 100 B"} {
		if !strings.Contains(line, want) {
			t.Errorf("ProgressLine = %q, missing %q", line, want)
		}
	}
}

func TestHashLine(t *testing.T) {
	if got := HashLine(50, 100); !strings.Contains(got, "50%") || !strings.Contains(got, "Verifying") {
		t.Errorf("HashLine(50,100) = %q", got)
	}
	if got := HashLine(1<<20, 0); !strings.Contains(got, "1.0 MiB") {
		t.Errorf("HashLine with unknown total = %q", got)
	}
}
