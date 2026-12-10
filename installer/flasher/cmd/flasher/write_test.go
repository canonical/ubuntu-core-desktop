package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/klauspost/compress/zstd"
)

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

// buildBmapDoc renders and signs a bmap whose ranges are the given spans,
// with checksums computed from data. It mirrors the bmap layout the
// flash package tests use.
func buildBmapDoc(t *testing.T, data []byte, blockSize uint64, spans [][2]uint64) []byte {
	t.Helper()
	imageSize := uint64(len(data))
	blocks := (imageSize + blockSize - 1) / blockSize
	var mapped uint64
	var ranges strings.Builder
	for _, s := range spans {
		mapped += s[1] - s[0] + 1
		end := (s[1] + 1) * blockSize
		if end > imageSize {
			end = imageSize
		}
		sum := sha256.Sum256(data[s[0]*blockSize : end])
		body := fmt.Sprintf("%d", s[0])
		if s[1] != s[0] {
			body = fmt.Sprintf("%d-%d", s[0], s[1])
		}
		fmt.Fprintf(&ranges, "<Range chksum=%q> %s </Range>\n", hex.EncodeToString(sum[:]), body)
	}
	zero := strings.Repeat("0", 64)
	doc := fmt.Sprintf(`<?xml version="1.0" ?>
<bmap version="2.0">
<ImageSize> %d </ImageSize>
<BlockSize> %d </BlockSize>
<BlocksCount> %d </BlocksCount>
<MappedBlocksCount> %d </MappedBlocksCount>
<ChecksumType> sha256 </ChecksumType>
<BmapFileChecksum> %s </BmapFileChecksum>
<BlockMap>
%s</BlockMap>
</bmap>
`, imageSize, blockSize, blocks, mapped, zero, ranges.String())
	sum := sha256.Sum256([]byte(doc))
	signed := strings.Replace(doc, zero, hex.EncodeToString(sum[:]), 1)
	return []byte(signed)
}

// buildFixture writes a small zstd image and its signed bmap.
func buildFixture(t *testing.T, dir string, data []byte, blockSize uint64, spans [][2]uint64) (string, string) {
	t.Helper()
	imgPath := filepath.Join(dir, "pc.img.zst")
	f, err := os.Create(imgPath)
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
	bmapPath := filepath.Join(dir, "pc.img.bmap")
	if err := os.WriteFile(bmapPath, buildBmapDoc(t, data, blockSize, spans), 0o644); err != nil {
		t.Fatal(err)
	}
	return imgPath, bmapPath
}

func fileSHA256(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func TestRunWriteSyntheticFile(t *testing.T) {
	dir := t.TempDir()
	const blockSize = 4096
	data := randomData(1<<20 + 777) // last block is partial
	spans := [][2]uint64{{0, 1}, {4, 4}, {6, 40}, {100, 120}, {255, 256}}
	imgPath, bmapPath := buildFixture(t, dir, data, blockSize, spans)

	targetPath := filepath.Join(dir, "target.img")
	if err := os.WriteFile(targetPath, bytes.Repeat([]byte{0xAA}, len(data)), 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	err := runWrite(context.Background(), writeConfig{
		imagePath:   imgPath,
		bmapPath:    bmapPath,
		devPath:     targetPath,
		expectedSHA: fileSHA256(t, imgPath),
		out:         &out,
	})
	if err != nil {
		t.Fatalf("runWrite: %v\noutput:\n%s", err, out.String())
	}

	got, err := os.ReadFile(targetPath)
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
	for _, want := range []string{"Image checksum OK", "Wiping", "Writing", "%", "range", "Installation complete"} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("output does not contain %q:\n%s", want, out.String())
		}
	}
}

func TestRunWriteChecksumMismatchLeavesTargetAlone(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 << 10)
	spans := [][2]uint64{{0, 3}}
	imgPath, bmapPath := buildFixture(t, dir, data, 4096, spans)

	targetPath := filepath.Join(dir, "target.img")
	original := bytes.Repeat([]byte{0xAA}, len(data))
	if err := os.WriteFile(targetPath, original, 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	err := runWrite(context.Background(), writeConfig{
		imagePath:   imgPath,
		bmapPath:    bmapPath,
		devPath:     targetPath,
		expectedSHA: strings.Repeat("0", 64),
		out:         &out,
	})
	if err == nil || !strings.Contains(err.Error(), "checksum mismatch") {
		t.Fatalf("error = %v, want a checksum mismatch", err)
	}
	got, err := os.ReadFile(targetPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, original) {
		t.Fatal("the target was modified despite the checksum mismatch")
	}
}

func TestRunWriteTooSmallLeavesTargetAlone(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 << 10)
	spans := [][2]uint64{{0, 3}}
	imgPath, bmapPath := buildFixture(t, dir, data, 4096, spans)

	targetPath := filepath.Join(dir, "target.img")
	original := bytes.Repeat([]byte{0xAA}, 8<<10)
	if err := os.WriteFile(targetPath, original, 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	err := runWrite(context.Background(), writeConfig{
		imagePath:   imgPath,
		bmapPath:    bmapPath,
		devPath:     targetPath,
		expectedSHA: fileSHA256(t, imgPath),
		out:         &out,
	})
	if err == nil || !strings.Contains(err.Error(), "needs") {
		t.Fatalf("error = %v, want a too-small refusal", err)
	}
	got, err := os.ReadFile(targetPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, original) {
		t.Fatal("the target was modified despite being too small")
	}
}

func TestRunWriteRefusesUnverifiedImage(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 << 10)
	imgPath, bmapPath := buildFixture(t, dir, data, 4096, [][2]uint64{{0, 3}})

	targetPath := filepath.Join(dir, "target.img")
	original := bytes.Repeat([]byte{0xAA}, len(data))
	if err := os.WriteFile(targetPath, original, 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	err := runWrite(context.Background(), writeConfig{
		imagePath: imgPath,
		bmapPath:  bmapPath,
		devPath:   targetPath,
		out:       &out,
	})
	if err == nil || !strings.Contains(err.Error(), unverifiedImage) {
		t.Fatalf("error = %v, want the unverified-image refusal", err)
	}
	got, err := os.ReadFile(targetPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, original) {
		t.Fatal("the target was modified despite the missing checksum")
	}
}

func TestRunWriteUsesSHA256SUMSNextToImage(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 << 10)
	spans := [][2]uint64{{0, 3}}
	imgPath, bmapPath := buildFixture(t, dir, data, 4096, spans)
	sums := fmt.Sprintf("%s  pc.img.zst\n", fileSHA256(t, imgPath))
	if err := os.WriteFile(filepath.Join(dir, "SHA256SUMS"), []byte(sums), 0o644); err != nil {
		t.Fatal(err)
	}

	targetPath := filepath.Join(dir, "target.img")
	if err := os.WriteFile(targetPath, bytes.Repeat([]byte{0xAA}, len(data)), 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	if err := runWrite(context.Background(), writeConfig{
		imagePath: imgPath,
		bmapPath:  bmapPath,
		devPath:   targetPath,
		out:       &out,
	}); err != nil {
		t.Fatalf("runWrite: %v\noutput:\n%s", err, out.String())
	}
	if !strings.Contains(out.String(), "Image checksum OK") {
		t.Fatalf("output does not show the checksum:\n%s", out.String())
	}
	got, err := os.ReadFile(targetPath)
	if err != nil {
		t.Fatal(err)
	}
	for _, s := range spans {
		off := s[0] * 4096
		end := (s[1] + 1) * 4096
		if !bytes.Equal(got[off:end], data[off:end]) {
			t.Fatalf("range %d-%d does not match the source image", s[0], s[1])
		}
	}
}

func TestRunWriteSHA256SUMSMismatchLeavesTargetAlone(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 << 10)
	imgPath, bmapPath := buildFixture(t, dir, data, 4096, [][2]uint64{{0, 3}})
	sums := fmt.Sprintf("%s  pc.img.zst\n", strings.Repeat("0", 64))
	if err := os.WriteFile(filepath.Join(dir, "SHA256SUMS"), []byte(sums), 0o644); err != nil {
		t.Fatal(err)
	}

	targetPath := filepath.Join(dir, "target.img")
	original := bytes.Repeat([]byte{0xAA}, len(data))
	if err := os.WriteFile(targetPath, original, 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	err := runWrite(context.Background(), writeConfig{
		imagePath: imgPath,
		bmapPath:  bmapPath,
		devPath:   targetPath,
		out:       &out,
	})
	if err == nil || !strings.Contains(err.Error(), "checksum mismatch") {
		t.Fatalf("error = %v, want a checksum mismatch", err)
	}
	got, err := os.ReadFile(targetPath)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, original) {
		t.Fatal("the target was modified despite the checksum mismatch")
	}
}

func TestRunWriteExplicitSHAOverridesSHA256SUMS(t *testing.T) {
	dir := t.TempDir()
	data := randomData(64 << 10)
	imgPath, bmapPath := buildFixture(t, dir, data, 4096, [][2]uint64{{0, 3}})
	sums := fmt.Sprintf("%s  pc.img.zst\n", strings.Repeat("0", 64))
	if err := os.WriteFile(filepath.Join(dir, "SHA256SUMS"), []byte(sums), 0o644); err != nil {
		t.Fatal(err)
	}

	targetPath := filepath.Join(dir, "target.img")
	if err := os.WriteFile(targetPath, bytes.Repeat([]byte{0xAA}, len(data)), 0o600); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	if err := runWrite(context.Background(), writeConfig{
		imagePath:   imgPath,
		bmapPath:    bmapPath,
		devPath:     targetPath,
		expectedSHA: fileSHA256(t, imgPath),
		out:         &out,
	}); err != nil {
		t.Fatalf("runWrite with explicit --sha256: %v\noutput:\n%s", err, out.String())
	}
}
