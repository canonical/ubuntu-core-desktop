package flash

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/klauspost/compress/zstd"
)

// compressTo writes data zstd-compressed to dir/pc.img.zst.
func compressTo(t *testing.T, dir string, data []byte) string {
	t.Helper()
	path := filepath.Join(dir, "pc.img.zst")
	f, err := os.Create(path)
	if err != nil {
		t.Fatal(err)
	}
	zw, err := zstd.NewWriter(f, zstd.WithEncoderLevel(zstd.SpeedFastest))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := zw.Write(data); err != nil {
		t.Fatal(err)
	}
	if err := zw.Close(); err != nil {
		t.Fatal(err)
	}
	if err := f.Close(); err != nil {
		t.Fatal(err)
	}
	return path
}

// targetFile creates a file of size bytes filled with fill.
func targetFile(t *testing.T, dir string, size int, fill byte) *os.File {
	t.Helper()
	f, err := os.Create(filepath.Join(dir, "target.img"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.Write(bytes.Repeat([]byte{fill}, size)); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	return f
}

// randomData returns deterministic pseudo-random bytes.
func randomData(n int) []byte {
	data := make([]byte, n)
	x := uint64(0x9e3779b97f4a7c15)
	for i := range data {
		x ^= x << 13
		x ^= x >> 7
		x ^= x << 17
		data[i] = byte(x)
	}
	return data
}

func readAllAt(t *testing.T, f *os.File, off, length uint64) []byte {
	t.Helper()
	buf := make([]byte, length)
	if _, err := f.ReadAt(buf, int64(off)); err != nil {
		t.Fatal(err)
	}
	return buf
}

// expectImage returns what the target must contain: the image data in
// the mapped ranges and fill everywhere else.
func expectImage(data []byte, blockSize uint64, spans [][2]uint64, fill byte) []byte {
	want := bytes.Repeat([]byte{fill}, len(data))
	for _, s := range spans {
		end := (s[1] + 1) * blockSize
		if end > uint64(len(data)) {
			end = uint64(len(data))
		}
		copy(want[s[0]*blockSize:end], data[s[0]*blockSize:end])
	}
	return want
}

func TestWriteSynthetic(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(1<<20 + 777) // last block is partial (777 bytes)
	spans := [][2]uint64{{0, 1}, {4, 4}, {6, 40}, {100, 120}, {255, 256}}
	imagePath := compressTo(t, dir, data)
	bm, err := ParseBmap(buildBmapDoc(t, data, blockSize, spans))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	target := targetFile(t, dir, len(data), 0xAA)

	var last Progress
	var calls int
	progress := func(p Progress) {
		calls++
		if p.BytesWritten > p.TotalBytes {
			t.Fatalf("progress bytes %d exceed total %d", p.BytesWritten, p.TotalBytes)
		}
		last = p
	}
	if err := Write(context.Background(), imagePath, bm, target, progress); err != nil {
		t.Fatalf("Write: %v", err)
	}
	if calls == 0 {
		t.Fatal("no progress reported")
	}
	if last.BytesWritten != bm.MappedBytes() || last.TotalBytes != bm.MappedBytes() {
		t.Fatalf("final progress = %+v, want %d/%d", last, bm.MappedBytes(), bm.MappedBytes())
	}
	if last.RangesDone != len(bm.Ranges) || last.RangesTotal != len(bm.Ranges) {
		t.Fatalf("final progress ranges = %d/%d", last.RangesDone, last.RangesTotal)
	}
	if last.Rate <= 0 {
		t.Fatalf("final progress rate = %v", last.Rate)
	}
	if last.ETA != 0 {
		t.Fatalf("final progress ETA = %v, want 0", last.ETA)
	}

	got := readAllAt(t, target, 0, uint64(len(data)))
	want := expectImage(data, blockSize, spans, 0xAA)
	if !bytes.Equal(got, want) {
		for i := range want {
			if got[i] != want[i] {
				t.Fatalf("target differs at byte %d: got %#x, want %#x", i, got[i], want[i])
			}
		}
	}
	// Explicitly: mapped bytes are the image, holes are still 0xAA.
	for _, s := range spans {
		end := (s[1] + 1) * blockSize
		if end > uint64(len(data)) {
			end = uint64(len(data))
		}
		if !bytes.Equal(got[s[0]*blockSize:end], data[s[0]*blockSize:end]) {
			t.Fatalf("range %d-%d not byte-identical", s[0], s[1])
		}
	}
	if got[2*blockSize] != 0xAA || got[50*blockSize] != 0xAA || got[200*blockSize] != 0xAA {
		t.Fatal("a hole was written")
	}
}

// TestWriteLargeRangeStreams covers the hash-while-writing path: range 1
// is larger than maxPreverify.
func TestWriteLargeRange(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(maxPreverify + 4*blockSize + 11)
	blocks := uint64(len(data)+blockSize-1) / blockSize
	spans := [][2]uint64{{0, 1}, {2, blocks - 1}}
	imagePath := compressTo(t, dir, data)
	bm, err := ParseBmap(buildBmapDoc(t, data, blockSize, spans))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	if l := bm.Ranges[1].Length(bm.BlockSize, bm.ImageSize); l <= maxPreverify {
		t.Fatalf("range 1 is %d bytes, want more than maxPreverify (%d)", l, maxPreverify)
	}
	target := targetFile(t, dir, len(data), 0x5C)
	if err := Write(context.Background(), imagePath, bm, target, nil); err != nil {
		t.Fatalf("Write: %v", err)
	}
	got := readAllAt(t, target, 0, uint64(len(data)))
	if !bytes.Equal(got, expectImage(data, blockSize, spans, 0x5C)) {
		t.Fatal("target does not match the image")
	}
}

func TestWriteRangeChecksumMismatch(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(64 * blockSize)
	spans := [][2]uint64{{0, 0}, {10, 20}, {40, 50}}
	imagePath := compressTo(t, dir, data)

	doc := buildBmapDoc(t, data, blockSize, spans)
	// Corrupt range 1's checksum and re-sign the map, so the map is
	// internally consistent and only the range check can catch it.
	good := spanSum(data, blockSize, 10, 20)
	bad := strings.Repeat("0", 64)
	doc = []byte(strings.Replace(string(doc), good, bad, 1))
	doc = signBmap(t, doc)

	bm, err := ParseBmap(doc)
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	target := targetFile(t, dir, len(data), 0xAA)
	err = Write(context.Background(), imagePath, bm, target, nil)
	if err == nil {
		t.Fatal("Write accepted a corrupt range")
	}
	for _, want := range []string{"range 1", "checksum mismatch", "byte offset 40960"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("error = %v, want it to contain %q", err, want)
		}
	}
	// Range 0 was verified before writing; range 1 must not have been.
	if got := readAllAt(t, target, 0, blockSize); !bytes.Equal(got, data[:blockSize]) {
		t.Fatal("range 0 was not written")
	}
	if got := readAllAt(t, target, 10*blockSize, blockSize); !bytes.Equal(got, bytes.Repeat([]byte{0xAA}, blockSize)) {
		t.Fatal("range 1 was written despite the checksum mismatch")
	}
}

func TestWriteCorruptBmap(t *testing.T) {
	const blockSize = 4096
	data := randomData(32 * blockSize)
	doc := buildBmapDoc(t, data, blockSize, [][2]uint64{{0, 1}, {5, 9}})
	// Flip one byte of the bmap file itself without re-signing it.
	doc[len(doc)/2] ^= 0x20
	if _, err := ParseBmap(doc); err == nil {
		t.Fatal("ParseBmap accepted a corrupt bmap")
	}
}

func TestWriteTruncatedStream(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(64 * blockSize)
	spans := [][2]uint64{{0, 1}, {10, 20}, {40, 50}}
	doc := buildBmapDoc(t, data, blockSize, spans)
	bm, err := ParseBmap(doc)
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	// Cut the stream in the middle of range 2.
	cut := int(45 * blockSize)
	imagePath := compressTo(t, dir, data[:cut])
	target := targetFile(t, dir, len(data), 0xAA)
	err = Write(context.Background(), imagePath, bm, target, nil)
	if err == nil {
		t.Fatal("Write accepted a truncated stream")
	}
	for _, want := range []string{"range 2", "byte offset 163840", "ended"} {
		if !strings.Contains(err.Error(), want) {
			t.Fatalf("error = %v, want it to contain %q", err, want)
		}
	}
}

func TestWriteTrailingData(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(16 * blockSize)
	// The bmap describes 8 blocks; the stream has 16.
	declared := data[:8*blockSize]
	bm, err := ParseBmap(buildBmapDoc(t, declared, blockSize, [][2]uint64{{0, 0}, {7, 7}}))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	imagePath := compressTo(t, dir, data)
	target := targetFile(t, dir, len(declared), 0xAA)
	err = Write(context.Background(), imagePath, bm, target, nil)
	if err == nil || !strings.Contains(err.Error(), "trailing data") {
		t.Fatalf("error = %v, want trailing data", err)
	}
}

func TestWriteUnmappedTail(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(16 * blockSize)
	// The map ends at block 7; blocks 8..15 are an unmapped tail that the
	// writer must consume to prove the stream length, but not write.
	spans := [][2]uint64{{0, 0}, {7, 7}}
	bm, err := ParseBmap(buildBmapDoc(t, data, blockSize, spans))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	imagePath := compressTo(t, dir, data)
	target := targetFile(t, dir, len(data), 0xAA)
	if err := Write(context.Background(), imagePath, bm, target, nil); err != nil {
		t.Fatalf("Write: %v", err)
	}
	got := readAllAt(t, target, 0, uint64(len(data)))
	if !bytes.Equal(got, expectImage(data, blockSize, spans, 0xAA)) {
		t.Fatal("target does not match the image")
	}
	if got[7*blockSize] != data[7*blockSize] || got[8*blockSize] != 0xAA {
		t.Fatal("mapped tail block 7 or hole block 8 wrong")
	}
}

func TestWriteImageTooShort(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(16 * blockSize)
	// The bmap describes 24 blocks; the stream has 16.
	imageSize := uint64(24 * blockSize)
	doc := signBmap(t, bmapDoc(imageSize, blockSize, 24, 5,
		[]string{rangeElem(spanSum(data, blockSize, 0, 0), 0, 0),
			// Blocks 20-23 are past the end of the stream, so this
			// checksum is never reached; any well-formed value will do.
			rangeElem(strings.Repeat("ab", 32), 20, 23)}))
	bm, err := ParseBmap(doc)
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	imagePath := compressTo(t, dir, data)
	target := targetFile(t, dir, int(imageSize), 0xAA)
	err = Write(context.Background(), imagePath, bm, target, nil)
	if err == nil {
		t.Fatal("Write accepted a short stream")
	}
	if !strings.Contains(err.Error(), "range 1") && !strings.Contains(err.Error(), "declares ImageSize") {
		t.Fatalf("error = %v, want a short-stream error", err)
	}
}

func TestWriteRejectsInvalidBmap(t *testing.T) {
	dir := t.TempDir()
	target := targetFile(t, dir, 8192, 0xAA)
	bm := &Bmap{
		Version: "2.0", ImageSize: 8192, BlockSize: 4096, BlocksCount: 2,
		MappedBlocksCount: 2, ChecksumType: "sha256",
		Ranges: []Range{
			{Index: 0, First: 0, Last: 1, Chksum: strings.Repeat("0", 64)},
			{Index: 1, First: 1, Last: 1, Chksum: strings.Repeat("0", 64)},
		},
	}
	if err := Write(context.Background(), "unused", bm, target, nil); err == nil {
		t.Fatal("Write accepted overlapping ranges")
	}
	if err := Write(context.Background(), "unused", nil, target, nil); err == nil {
		t.Fatal("Write accepted a nil bmap")
	}
}

func TestWriteCancelled(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 * 4096)
	imagePath := compressTo(t, dir, data)
	bm, err := ParseBmap(buildBmapDoc(t, data, 4096, [][2]uint64{{0, 1}, {10, 20}}))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	target := targetFile(t, dir, len(data), 0xAA)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	err = Write(ctx, imagePath, bm, target, nil)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", err)
	}
	if got := readAllAt(t, target, 0, 4096); !bytes.Equal(got, bytes.Repeat([]byte{0xAA}, 4096)) {
		t.Fatal("a cancelled write touched the target")
	}
}

func TestHashFile(t *testing.T) {
	dir := t.TempDir()
	data := randomData(3<<20 + 12345)
	path := filepath.Join(dir, "image.zst")
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	var last int64
	var calls int
	got, err := HashFile(context.Background(), path, func(n int64) {
		calls++
		if n < last {
			t.Fatalf("progress went backwards: %d after %d", n, last)
		}
		last = n
	})
	if err != nil {
		t.Fatalf("HashFile: %v", err)
	}
	if got != hex.EncodeToString(sum[:]) {
		t.Fatalf("hash = %s, want %x", got, sum)
	}
	if last != int64(len(data)) || calls == 0 {
		t.Fatalf("final progress = %d after %d calls, want %d", last, calls, len(data))
	}
	if _, err := HashFile(context.Background(), filepath.Join(dir, "missing"), nil); err == nil {
		t.Fatal("HashFile accepted a missing file")
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := HashFile(ctx, path, nil); !errors.Is(err, context.Canceled) {
		t.Fatalf("cancelled HashFile error = %v", err)
	}
}

// TestWriteCancelledBeforeHole cancels after the first range, before the
// writer starts decompressing the multi-MiB hole that precedes the last
// range. The write must stop with context.Canceled and leave the hole
// untouched.
func TestWriteCancelledBeforeHole(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(8 << 20)
	blocks := uint64(len(data)+blockSize-1) / blockSize
	// Block 0, then a hole of almost 8 MiB, then the last block.
	spans := [][2]uint64{{0, 0}, {blocks - 1, blocks - 1}}
	bm, err := ParseBmap(buildBmapDoc(t, data, blockSize, spans))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	imagePath := compressTo(t, dir, data)
	target := targetFile(t, dir, len(data), 0xAA)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	start := time.Now()
	err = Write(ctx, imagePath, bm, target, func(p Progress) {
		if p.RangesDone >= 1 {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", err)
	}
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Fatalf("cancellation took %s", elapsed)
	}
	if got := readAllAt(t, target, 0, blockSize); !bytes.Equal(got, data[:blockSize]) {
		t.Fatal("the first range was not written")
	}
	if got := readAllAt(t, target, blockSize, blockSize); !bytes.Equal(got, bytes.Repeat([]byte{0xAA}, blockSize)) {
		t.Fatal("a cancelled write touched the hole")
	}
}

// TestWriteCancelledDuringTailDrain cancels after the only range, so the
// next thing the writer does is decompress the multi-MiB unmapped tail.
// skipBytes must honour the context instead of draining it.
func TestWriteCancelledDuringTailDrain(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(8 << 20)
	bm, err := ParseBmap(buildBmapDoc(t, data, blockSize, [][2]uint64{{0, 0}}))
	if err != nil {
		t.Fatalf("ParseBmap: %v", err)
	}
	imagePath := compressTo(t, dir, data)
	target := targetFile(t, dir, len(data), 0xAA)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	start := time.Now()
	err = Write(ctx, imagePath, bm, target, func(p Progress) {
		if p.RangesDone == len(bm.Ranges) {
			cancel()
		}
	})
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled (the tail drain ignored the context)", err)
	}
	if elapsed := time.Since(start); elapsed > 10*time.Second {
		t.Fatalf("cancellation took %s", elapsed)
	}
	if got := readAllAt(t, target, 0, blockSize); !bytes.Equal(got, data[:blockSize]) {
		t.Fatal("the mapped range was not written")
	}
}

// cancelReader cancels a context once cancelAfter bytes have been read.
type cancelReader struct {
	r           io.Reader
	read        int64
	cancelAfter int64
	cancel      func()
}

func (c *cancelReader) Read(p []byte) (int, error) {
	n, err := c.r.Read(p)
	c.read += int64(n)
	if c.read >= c.cancelAfter {
		c.cancel()
		c.cancelAfter = 1 << 62 // cancel once
	}
	return n, err
}

// TestSkipBytesCancelledMidway cancels in the middle of a long skip and
// checks that skipBytes stops there instead of consuming the rest.
func TestSkipBytesCancelledMidway(t *testing.T) {
	data := randomData(8 << 20)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	r := &cancelReader{
		r:           bytes.NewReader(data),
		cancelAfter: 2 << 20,
		cancel:      cancel,
	}
	n, err := skipBytes(ctx, r, uint64(len(data)), make([]byte, 1<<20))
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("error = %v, want context.Canceled", err)
	}
	if n >= uint64(len(data)) {
		t.Fatalf("skipBytes consumed %d bytes, want it to stop early", n)
	}
	if n < 2<<20 {
		t.Fatalf("skipBytes stopped after %d bytes, before the cancellation point", n)
	}
}
