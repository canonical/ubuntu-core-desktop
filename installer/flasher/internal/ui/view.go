package ui

import (
	"fmt"
	"strings"
)

var spinnerFrames = []rune{'|', '/', '-', '\\'}

// View renders the current screen as plain text. The caller clears the
// terminal and writes the result; View itself performs no I/O.
func (m *Model) View(width int) string {
	if width < 40 {
		width = 40
	}
	var b strings.Builder
	b.WriteString("Ubuntu Core Desktop installer\n\n")
	switch m.screen {
	case ScreenMediumSearch:
		m.viewMediumSearch(&b)
	case ScreenDiskList:
		m.viewDiskList(&b, width)
	case ScreenConfirm:
		m.viewConfirm(&b)
	case ScreenVerifying:
		m.viewVerifying(&b)
	case ScreenWiping:
		m.viewWiping(&b)
	case ScreenWriting:
		m.viewWriting(&b)
	case ScreenDone:
		m.viewDone(&b)
	case ScreenError:
		m.viewError(&b)
	}
	return strings.Join(wrapText(strings.TrimRight(b.String(), "\n"), width), "\n")
}

func (m *Model) viewMediumSearch(b *strings.Builder) {
	fmt.Fprintf(b, "Searching for the installation medium... %c\n\n", spinnerFrames[m.spinner%len(spinnerFrames)])
	b.WriteString("Looking for a USB stick or DVD that contains images/pc.img.zst.\n")
	b.WriteString("This can take up to 15 seconds.\n")
}

func (m *Model) viewDiskList(b *strings.Builder, width int) {
	b.WriteString("Select the disk to install Ubuntu Core Desktop on.\n\n")
	if len(m.selectable) == 0 {
		b.WriteString("  No selectable disks found. Connect a disk and press r to rescan.\n")
	}
	modelWidth := 22
	if width < 80 {
		modelWidth = 16
	}
	for i, d := range m.selectable {
		marker := " "
		if i == m.cursor {
			marker = ">"
		}
		fixed := 2 + 1 + 14 + 1 + 10 + 2 + modelWidth + 1
		serialWidth := width - fixed
		if serialWidth < 8 {
			serialWidth = 8
		}
		fmt.Fprintf(b, "  %s %-14s %10s  %-*s %s\n",
			marker, d.Path, sizeText(d.SizeBytes),
			modelWidth, truncate(textOrDash(d.Model), modelWidth),
			truncate(textOrDash(d.Serial), serialWidth))
		if d.SizeBytes > 0 && d.SizeBytes < MinRecommendedBytes {
			b.WriteString("      warning: smaller than the recommended 16 GiB\n")
		}
	}
	b.WriteString("\n")
	for _, p := range m.bootDisks {
		fmt.Fprintf(b, "  installer medium: %s (not selectable)\n", p)
	}
	for _, e := range m.excluded {
		fmt.Fprintf(b, "  %s\n", e)
	}
	if m.image.Bmap != nil {
		ranges := "ranges"
		if len(m.image.Bmap.Ranges) == 1 {
			ranges = "range"
		}
		fmt.Fprintf(b, "\n  Image: %s in %d %s; a target must be at least %s.\n",
			FormatBytes(m.image.Bmap.ImageSize), len(m.image.Bmap.Ranges), ranges,
			FormatBytes(m.image.Bmap.ImageSize))
	}
	if m.hashStarted && !m.hashFinished {
		fmt.Fprintf(b, "  %s\n", HashLine(m.hashBytes, m.hashTotal))
	}
	b.WriteString("\n  Up/Down or j/k to move, Enter to select, r to rescan.\n")
	if m.notice != "" {
		fmt.Fprintf(b, "\n  %s\n", m.notice)
	}
}

func (m *Model) viewConfirm(b *strings.Builder) {
	t := m.target
	if t == nil {
		return
	}
	b.WriteString("Confirm the installation target\n\n")
	fmt.Fprintf(b, "  Device:  %s\n", t.Path)
	fmt.Fprintf(b, "  Name:    %s\n", t.Name)
	fmt.Fprintf(b, "  Size:    %s\n", sizeText(t.SizeBytes))
	fmt.Fprintf(b, "  Model:   %s\n", textOrDash(t.Model))
	fmt.Fprintf(b, "  Serial:  %s\n", textOrDash(t.Serial))
	if m.image.Bmap != nil {
		fmt.Fprintf(b, "  Image:   %s\n", FormatBytes(m.image.Bmap.ImageSize))
	}
	b.WriteString("\n  ALL DATA WILL BE ERASED.\n\n")
	if t.SizeBytes > 0 && t.SizeBytes < MinRecommendedBytes {
		fmt.Fprintf(b, "  Warning: this disk is smaller than the recommended %s.\n\n",
			FormatBytes(MinRecommendedBytes))
	}
	fmt.Fprintf(b, "  Type the device name (%s) and press Enter to erase the disk.\n", t.Name)
	b.WriteString("  \"yes\" and \"y\" are not accepted. Esc goes back without writing.\n\n")
	fmt.Fprintf(b, "  > %s\n", m.confirmInput)
	if m.confirmError != "" {
		fmt.Fprintf(b, "\n  %s\n", m.confirmError)
	}
}

func (m *Model) viewVerifying(b *strings.Builder) {
	b.WriteString("Verifying the installation image\n\n")
	fmt.Fprintf(b, "  %s\n\n", HashLine(m.hashBytes, m.hashTotal))
	b.WriteString("The image is checked before anything is written.\n")
	b.WriteString("The target has not been modified.\n\n")
	b.WriteString("Do not remove the installation medium.\n")
}

func (m *Model) viewWiping(b *strings.Builder) {
	t := m.target
	if t != nil {
		fmt.Fprintf(b, "Preparing the target %s (%s)\n\n", t.Path, t.Name)
	}
	b.WriteString("Removing the old partition table and filesystem signatures.\n\n")
	if len(m.wipeLog) == 0 {
		b.WriteString("  working...\n")
	}
	for _, line := range m.wipeLog {
		fmt.Fprintf(b, "  %s\n", line)
	}
	b.WriteString("\nDo not remove the installation medium or power off.\n")
}

func (m *Model) viewWriting(b *strings.Builder) {
	t := m.target
	if t != nil {
		fmt.Fprintf(b, "Writing the image to %s (%s)\n\n", t.Path, t.Name)
	}
	// Two lines keep the 80-column frame from wrapping: the bar and
	// percent first, the byte counts/rate/ETA/range count second.
	p := m.write
	pct := Percent(p.BytesWritten, p.TotalBytes)
	fmt.Fprintf(b, "  %3d%% %s\n", pct, ProgressBar(pct, 20))
	fmt.Fprintf(b, "  %s of %s, %s, ETA %s, range %d/%d\n\n",
		FormatBytes(p.BytesWritten), FormatBytes(p.TotalBytes),
		FormatRate(p.Rate), FormatETA(p.ETA), p.RangesDone, p.RangesTotal)
	b.WriteString("Do not remove the installation medium or power off.\n")
}

func (m *Model) viewDone(b *strings.Builder) {
	b.WriteString("Installation complete.\n\n")
	b.WriteString("Remove the installation medium and press Enter to reboot.\n")
}

func (m *Model) viewError(b *strings.Builder) {
	fmt.Fprintf(b, "%s\n\n", m.errorTitle)
	for _, line := range strings.Split(m.errorText, "\n") {
		fmt.Fprintf(b, "%s\n", line)
	}
	b.WriteString("\n")
	if m.errorShell {
		b.WriteString("  s  open a rescue shell\n")
	}
	b.WriteString("  r  reboot\n")
}

func sizeText(n uint64) string {
	if n == 0 {
		return "unknown"
	}
	return FormatBytes(n)
}

func textOrDash(s string) string {
	if strings.TrimSpace(s) == "" {
		return "-"
	}
	return s
}

func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	if n <= 1 {
		return string(r[:n])
	}
	return string(r[:n-1]) + "~"
}

// wrapText breaks every line at width runes so the terminal never wraps a
// frame itself. Long unbreakable words are hard-split; a continuation
// drops the leading spaces of the original line.
func wrapText(text string, width int) []string {
	lines := strings.Split(text, "\n")
	out := make([]string, 0, len(lines))
	for _, line := range lines {
		out = append(out, wrapLine(line, width)...)
	}
	return out
}

func wrapLine(line string, width int) []string {
	r := []rune(line)
	if len(r) <= width {
		return []string{line}
	}
	var out []string
	for len(r) > width {
		cut := width
		for i := width; i > width/2; i-- {
			if r[i-1] == ' ' {
				cut = i
				break
			}
		}
		out = append(out, strings.TrimRight(string(r[:cut]), " "))
		r = r[cut:]
		for len(r) > 0 && r[0] == ' ' {
			r = r[1:]
		}
	}
	out = append(out, string(r))
	return out
}
