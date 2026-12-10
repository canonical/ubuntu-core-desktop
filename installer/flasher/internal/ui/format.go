package ui

import (
	"fmt"
	"strings"
	"time"

	"github.com/canonical/ubuntu-core-desktop/installer/flasher/internal/flash"
)

// FormatBytes renders a byte count with binary units ("476.9 GiB").
func FormatBytes(n uint64) string {
	const k = 1024
	if n < k {
		return fmt.Sprintf("%d B", n)
	}
	units := []string{"KiB", "MiB", "GiB", "TiB", "PiB", "EiB"}
	v := float64(n)
	i := -1
	for v >= k && i < len(units)-1 {
		v /= k
		i++
	}
	return fmt.Sprintf("%.1f %s", v, units[i])
}

// Percent returns done as a percentage of total, clamped to 0..100. A zero
// total is reported as 0 rather than a division by zero.
func Percent(done, total uint64) int {
	if total == 0 || done == 0 {
		return 0
	}
	if done >= total {
		return 100
	}
	return int(float64(done) / float64(total) * 100)
}

// ProgressBar renders a fixed-width ASCII bar for percent (0..100).
func ProgressBar(percent, width int) string {
	if width < 1 {
		width = 1
	}
	if percent < 0 {
		percent = 0
	}
	if percent > 100 {
		percent = 100
	}
	filled := percent * width / 100
	if filled > width {
		filled = width
	}
	return "[" + strings.Repeat("#", filled) + strings.Repeat(".", width-filled) + "]"
}

// FormatRate renders a transfer rate in bytes per second.
func FormatRate(bytesPerSecond float64) string {
	if bytesPerSecond <= 0 {
		return "0 B/s"
	}
	return FormatBytes(uint64(bytesPerSecond)) + "/s"
}

// FormatETA renders a duration as m:ss or h:mm:ss.
func FormatETA(d time.Duration) string {
	if d < 0 {
		d = 0
	}
	d = d.Round(time.Second)
	h := d / time.Hour
	d -= h * time.Hour
	m := d / time.Minute
	s := (d - m*time.Minute) / time.Second
	if h > 0 {
		return fmt.Sprintf("%d:%02d:%02d", h, m, s)
	}
	return fmt.Sprintf("%d:%02d", m, s)
}

// HashLine is the image-verification progress line.
func HashLine(done, total int64) string {
	if total <= 0 {
		return "Verifying the installation image ... " + FormatBytes(uint64(done))
	}
	pct := Percent(uint64(done), uint64(total))
	return fmt.Sprintf("Verifying the installation image ... %d%% %s", pct, ProgressBar(pct, 20))
}

// ProgressLine is the write-progress line: percent of mapped bytes, a bar,
// the byte counts, the rate, the ETA and the range count.
func ProgressLine(p flash.Progress) string {
	pct := Percent(p.BytesWritten, p.TotalBytes)
	return fmt.Sprintf("%3d%% %s %s of %s, %s, ETA %s, range %d/%d",
		pct, ProgressBar(pct, 20),
		FormatBytes(p.BytesWritten), FormatBytes(p.TotalBytes),
		FormatRate(p.Rate), FormatETA(p.ETA),
		p.RangesDone, p.RangesTotal)
}
