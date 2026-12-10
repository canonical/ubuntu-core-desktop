package flash

import (
	"bytes"
	"encoding/binary"
	"hash/crc32"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const (
	testEntrySize  = 128
	testNumEntries = 128
	testEntryLBA   = 2
)

type gptPart struct {
	first uint64 // first LBA
	last  uint64 // last LBA, inclusive
}

// buildGPT writes a protective MBR, a primary GPT header plus its
// partition entry array, and a backup entry array plus header at the
// last LBA, the way a real installer lays a disk out.
func buildGPT(t *testing.T, f *os.File, sizeBytes uint64, parts []gptPart) {
	t.Helper()
	lastLBA := sizeBytes/sectorSize - 1

	entries := make([]byte, testEntrySize*testNumEntries)
	for i, p := range parts {
		e := entries[i*testEntrySize : (i+1)*testEntrySize]
		// Non-zero type GUID marks the entry as used.
		copy(e[0:16], []byte{0x0c, 0xa1, 0x8b, 0x28, 0x12, 0x4f, 0x11, 0xdc,
			0xba, 0x4b, 0x00, 0xa0, 0xc9, 0x3e, 0xc9, 0x3b})
		binary.LittleEndian.PutUint64(e[16:24], uint64(i+1)) // unique GUID
		binary.LittleEndian.PutUint64(e[32:40], p.first)
		binary.LittleEndian.PutUint64(e[40:48], p.last)
	}
	entriesCRC := crc32.ChecksumIEEE(entries)

	makeHeader := func(myLBA, altLBA, entryLBA uint64) []byte {
		h := make([]byte, sectorSize)
		copy(h[0:8], "EFI PART")
		binary.LittleEndian.PutUint32(h[8:12], 0x00010000) // revision
		binary.LittleEndian.PutUint32(h[12:16], 92)        // header size
		binary.LittleEndian.PutUint64(h[24:32], myLBA)
		binary.LittleEndian.PutUint64(h[32:40], altLBA)
		binary.LittleEndian.PutUint64(h[40:48], 34) // first usable LBA
		binary.LittleEndian.PutUint64(h[48:56], lastLBA-33)
		binary.LittleEndian.PutUint64(h[56:72], 0x1122334455667788) // disk GUID
		binary.LittleEndian.PutUint64(h[72:80], entryLBA)
		binary.LittleEndian.PutUint32(h[80:84], testNumEntries)
		binary.LittleEndian.PutUint32(h[84:88], testEntrySize)
		binary.LittleEndian.PutUint32(h[88:92], entriesCRC)
		binary.LittleEndian.PutUint32(h[16:20], crc32.ChecksumIEEE(h[:92]))
		return h
	}

	mbr := make([]byte, sectorSize)
	e := mbr[446:462]
	e[4] = 0xEE // protective partition type
	binary.LittleEndian.PutUint32(e[8:12], 1)
	binary.LittleEndian.PutUint32(e[12:16], uint32(lastLBA))
	mbr[510], mbr[511] = 0x55, 0xAA

	writes := []struct {
		off  uint64
		data []byte
	}{
		{0, mbr},
		{testEntryLBA * sectorSize, entries},
		{sectorSize, makeHeader(1, lastLBA, testEntryLBA)},
		{(lastLBA - 32) * sectorSize, entries},
		{lastLBA * sectorSize, makeHeader(lastLBA, 1, lastLBA-32)},
	}
	for _, w := range writes {
		if err := writeAtFull(f, w.data, w.off); err != nil {
			t.Fatal(err)
		}
	}
}

func newWipeTestFile(t *testing.T, size int) *os.File {
	t.Helper()
	f, err := os.Create(filepath.Join(t.TempDir(), "disk.img"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	if _, err := f.Write(bytes.Repeat([]byte{0x5A}, size)); err != nil {
		t.Fatal(err)
	}
	return f
}

func checkSpan(t *testing.T, f *os.File, off, length uint64, fill byte) {
	t.Helper()
	buf := make([]byte, length)
	if _, err := f.ReadAt(buf, int64(off)); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(buf, bytes.Repeat([]byte{fill}, int(length))) {
		for i, b := range buf {
			if b != fill {
				t.Fatalf("byte %d (offset %d) = %#x, want %#x", i, off+uint64(i), b, fill)
			}
		}
	}
}

func TestWipeGPT(t *testing.T) {
	const size = 8 << 20
	f := newWipeTestFile(t, size)
	parts := []gptPart{
		{first: 2048, last: 2559},  // 1 MiB .. 1.25 MiB
		{first: 6144, last: 12287}, // 3 MiB .. 6 MiB
	}
	buildGPT(t, f, size, parts)

	var logs []string
	if err := Wipe(f, size, func(s string) { logs = append(logs, s) }); err != nil {
		t.Fatalf("Wipe: %v", err)
	}
	joined := strings.Join(logs, "\n")
	for _, want := range []string{"GPT with 128 partition entries of 128 bytes", "partition 1", "partition 2"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("log %q does not mention %q", joined, want)
		}
	}

	// Disk edges, including the primary GPT and the backup at the last LBA.
	checkSpan(t, f, 0, 1<<20, 0)
	checkSpan(t, f, size-(1<<20), 1<<20, 0)
	// Partition 1 is shorter than 1 MiB: entirely zeroed.
	checkSpan(t, f, 1<<20, 256<<10, 0)
	// Partition 2 is 3 MiB: only its first and last MiB are zeroed.
	checkSpan(t, f, 3<<20, 1<<20, 0)
	checkSpan(t, f, 5<<20, 1<<20, 0)
	checkSpan(t, f, 4<<20, 1<<20, 0x5A)
	// Between the partitions, and after partition 1, data survives.
	checkSpan(t, f, 1<<20+256<<10, 1<<20, 0x5A)
	checkSpan(t, f, 2<<20, 1<<20, 0x5A)

	if st, err := f.Stat(); err != nil {
		t.Fatal(err)
	} else if st.Size() != size {
		t.Fatalf("Wipe changed the file size: %d, want %d", st.Size(), size)
	}
}

func TestWipeNoGPT(t *testing.T) {
	const size = 4 << 20
	f := newWipeTestFile(t, size)

	var logs []string
	if err := Wipe(f, size, func(s string) { logs = append(logs, s) }); err != nil {
		t.Fatalf("Wipe: %v", err)
	}
	joined := strings.Join(logs, "\n")
	if !strings.Contains(joined, "no valid MBR signature") || !strings.Contains(joined, "no usable GPT") {
		t.Fatalf("log = %q", joined)
	}
	checkSpan(t, f, 0, 1<<20, 0)
	checkSpan(t, f, size-(1<<20), 1<<20, 0)
	checkSpan(t, f, 1<<20, size-(2<<20), 0x5A)
}

func TestWipeCorruptGPTHeader(t *testing.T) {
	const size = 4 << 20
	f := newWipeTestFile(t, size)
	buildGPT(t, f, size, []gptPart{{first: 2048, last: 4095}}) // 1 MiB .. 2 MiB

	// Damage the primary header without fixing its CRC.
	var b [1]byte
	if _, err := f.ReadAt(b[:], sectorSize+40); err != nil {
		t.Fatal(err)
	}
	b[0] ^= 0xFF
	if err := writeAtFull(f, b[:], sectorSize+40); err != nil {
		t.Fatal(err)
	}

	var logs []string
	if err := Wipe(f, size, func(s string) { logs = append(logs, s) }); err != nil {
		t.Fatalf("Wipe: %v", err)
	}
	if !strings.Contains(strings.Join(logs, "\n"), "header CRC mismatch") {
		t.Fatalf("log = %q", strings.Join(logs, "\n"))
	}
	// The corrupt table must not be trusted: the partition is not wiped.
	checkSpan(t, f, 1<<20, 1<<20, 0x5A)
	// The disk edges are still zeroed, which is what matters for the
	// next boot.
	checkSpan(t, f, 0, 1<<20, 0)
	checkSpan(t, f, size-(1<<20), 1<<20, 0)
}

func TestWipeTinyDisk(t *testing.T) {
	f := newWipeTestFile(t, 512)
	if err := Wipe(f, 512, nil); err == nil {
		t.Fatal("Wipe accepted a 512-byte disk")
	}
	if err := Wipe(nil, 1<<20, nil); err == nil {
		t.Fatal("Wipe accepted a nil device")
	}
}

// patchGPTHeader rewrites fields of the GPT header at lba and fixes its
// CRC, the way a corrupt or hostile table would still look valid.
func patchGPTHeader(t *testing.T, f *os.File, lba uint64, mutate func(h []byte)) {
	t.Helper()
	h := make([]byte, sectorSize)
	if _, err := f.ReadAt(h, int64(lba*sectorSize)); err != nil {
		t.Fatal(err)
	}
	mutate(h)
	binary.LittleEndian.PutUint32(h[16:20], 0)
	binary.LittleEndian.PutUint32(h[16:20], crc32.ChecksumIEEE(h[:92]))
	if err := writeAtFull(f, h, lba*sectorSize); err != nil {
		t.Fatal(err)
	}
}

// runWipe runs Wipe and checks the invariants every run must keep: no
// error, no file growth (a write outside [0,size) would extend it), and
// both disk edges zeroed.
func runWipe(t *testing.T, f *os.File, size uint64) []string {
	t.Helper()
	var logs []string
	if err := Wipe(f, size, func(s string) { logs = append(logs, s) }); err != nil {
		t.Fatalf("Wipe: %v", err)
	}
	st, err := f.Stat()
	if err != nil {
		t.Fatal(err)
	}
	if uint64(st.Size()) != size {
		t.Fatalf("Wipe changed the file size to %d, want %d", st.Size(), size)
	}
	checkSpan(t, f, 0, 1<<20, 0)
	checkSpan(t, f, size-(1<<20), 1<<20, 0)
	return logs
}

// TestWipeRejectsBadGPT feeds Wipe headers whose on-disk values are
// absurd or overflow-prone. None may panic, write outside the disk, or
// let the wipe trust the table: the partition at 1..2 MiB must survive.
func TestWipeRejectsBadGPT(t *testing.T) {
	const size = 4 << 20
	cases := []struct {
		name   string
		mutate func(h []byte)
		want   string
	}{
		{
			name: "huge entry LBA",
			mutate: func(h []byte) {
				binary.LittleEndian.PutUint64(h[72:80], 1<<62)
			},
			want: "outside the usable range",
		},
		{
			name: "zero entry size",
			mutate: func(h []byte) {
				binary.LittleEndian.PutUint32(h[84:88], 0)
			},
			want: "implausible partition entry size",
		},
		{
			name: "huge entry size",
			mutate: func(h []byte) {
				binary.LittleEndian.PutUint32(h[84:88], 1<<20)
			},
			want: "implausible partition entry size",
		},
		{
			name: "huge entry count",
			mutate: func(h []byte) {
				binary.LittleEndian.PutUint32(h[80:84], 0xFFFFFFFF)
			},
			want: "implausible partition entry count",
		},
		{
			name: "entry array crosses the end",
			mutate: func(h []byte) {
				binary.LittleEndian.PutUint64(h[72:80], size/sectorSize-4)
			},
			want: "crosses the end",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f := newWipeTestFile(t, size)
			buildGPT(t, f, size, []gptPart{{first: 2048, last: 4095}})
			patchGPTHeader(t, f, 1, tc.mutate)
			logs := runWipe(t, f, size)
			if joined := strings.Join(logs, "\n"); !strings.Contains(joined, tc.want) {
				t.Fatalf("log = %q, want it to contain %q", joined, tc.want)
			}
			// The table was not trusted, so the partition was not wiped.
			checkSpan(t, f, 1<<20, 1<<20, 0x5A)
		})
	}
}

// TestWipeSkipsInvalidPartitionEntries covers entries that parse but
// describe an impossible extent.
func TestWipeSkipsInvalidPartitionEntries(t *testing.T) {
	const size = 4 << 20
	cases := []struct {
		name string
		part gptPart
		want string
	}{
		{
			name: "last before first",
			part: gptPart{first: 3000, last: 2000},
			want: "invalid extent",
		},
		{
			name: "starts past the disk",
			part: gptPart{first: size/sectorSize + 8, last: size/sectorSize + 20},
			want: "past the end of the disk",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			f := newWipeTestFile(t, size)
			buildGPT(t, f, size, []gptPart{tc.part})
			logs := runWipe(t, f, size)
			if joined := strings.Join(logs, "\n"); !strings.Contains(joined, tc.want) {
				t.Fatalf("log = %q, want it to contain %q", joined, tc.want)
			}
			// Nothing between the disk edges was wiped.
			checkSpan(t, f, 1<<20, 2<<20, 0x5A)
		})
	}
}

// TestWipeClampsOverflowingPartitionEnd covers an entry whose last LBA
// is the maximum uint64: (last+1)*512 must not wrap to 0.
func TestWipeClampsOverflowingPartitionEnd(t *testing.T) {
	const size = 4 << 20
	f := newWipeTestFile(t, size)
	buildGPT(t, f, size, []gptPart{{first: 2048, last: ^uint64(0)}})
	logs := runWipe(t, f, size)
	if joined := strings.Join(logs, "\n"); !strings.Contains(joined, "wipe: partition 1: bytes 1048576-4194303") {
		t.Fatalf("log = %q, want the partition clamped to the disk", joined)
	}
	// The partition head is zeroed; the middle of the disk survives.
	checkSpan(t, f, 1<<20, 1<<20, 0)
	checkSpan(t, f, 2<<20, 1<<20, 0x5A)
}
