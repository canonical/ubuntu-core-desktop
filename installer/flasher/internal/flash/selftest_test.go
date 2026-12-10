package flash

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/klauspost/compress/zstd"
)

// repoRoot finds the repository root from this source file.
func repoRoot(t *testing.T) string {
	t.Helper()
	_, file, _, ok := runtime.Caller(0)
	if !ok {
		t.Skip("cannot locate this source file to find the repository root")
	}
	return filepath.Clean(filepath.Join(filepath.Dir(file), "..", "..", "..", ".."))
}

// compressFile zstd-compresses srcPath into dstPath and returns the
// number of input bytes and the time it took.
func compressFile(t *testing.T, srcPath, dstPath string) (int64, time.Duration) {
	t.Helper()
	src, err := os.Open(srcPath)
	if err != nil {
		t.Fatalf("open %s: %v", srcPath, err)
	}
	defer src.Close()
	dst, err := os.Create(dstPath)
	if err != nil {
		t.Fatalf("create %s: %v", dstPath, err)
	}
	zw, err := zstd.NewWriter(dst,
		zstd.WithEncoderLevel(zstd.SpeedFastest),
		zstd.WithEncoderConcurrency(2))
	if err != nil {
		t.Fatalf("zstd encoder: %v", err)
	}
	buf := make([]byte, 1<<20)
	start := time.Now()
	n, err := io.CopyBuffer(zw, src, buf)
	if err != nil {
		t.Fatalf("compress %s: %v", srcPath, err)
	}
	if err := zw.Close(); err != nil {
		t.Fatalf("close encoder: %v", err)
	}
	if err := dst.Close(); err != nil {
		t.Fatalf("close %s: %v", dstPath, err)
	}
	return n, time.Since(start)
}

// TestSelfTestRealImage writes the real pc.img through the real bmap
// into a scratch file, compares every mapped range with the source
// image, and cross-checks the image/bmap pair with the curtin writer
// oracle. It is opt-in because it moves several GiB of data:
//
//	FLASHER_SELFTEST=1 go test -run SelfTest -v ./internal/flash
//
// The scratch file lives on disk (default
// /var/tmp/opencode/flasher-selftest, override with
// FLASHER_SELFTEST_DIR), never in RAM, and is removed at the end.
func TestSelfTestRealImage(t *testing.T) {
	if testing.Short() {
		t.Skip("skipping the real-image self-test in short mode")
	}
	if os.Getenv("FLASHER_SELFTEST") != "1" {
		t.Skip("set FLASHER_SELFTEST=1 to write the real image to a scratch file")
	}

	root := repoRoot(t)
	imgPath := filepath.Join(root, "build", "pc.img")
	bmapPath := imgPath + ".bmap"
	if _, err := os.Stat(imgPath); err != nil {
		t.Skipf("no %s: skipping the self-test", imgPath)
	}
	if _, err := os.Stat(bmapPath); err != nil {
		t.Skipf("no %s: skipping the self-test", bmapPath)
	}

	bm, err := ParseBmapFile(bmapPath)
	if err != nil {
		t.Fatalf("ParseBmapFile: %v", err)
	}
	t.Logf("bmap: image %d bytes, block size %d, %d mapped blocks in %d ranges, %d mapped bytes",
		bm.ImageSize, bm.BlockSize, bm.MappedBlocksCount, len(bm.Ranges), bm.MappedBytes())

	dir := os.Getenv("FLASHER_SELFTEST_DIR")
	if dir == "" {
		dir = "/var/tmp/opencode/flasher-selftest"
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatalf("create scratch dir %s: %v", dir, err)
	}
	var st syscall.Statfs_t
	if err := syscall.Statfs(dir, &st); err != nil {
		t.Fatalf("statfs %s: %v", dir, err)
	}
	free := st.Bavail * uint64(st.Bsize)

	// The writer takes a zstd stream. Prefer the compressed image the ISO
	// ships; without it, compress pc.img into the scratch dir first.
	compressedPath := filepath.Join(root, "build", "pc.img.zst")
	need := bm.ImageSize + (64 << 20)
	var tmpCompressed string
	if _, err := os.Stat(compressedPath); err != nil {
		tmpCompressed = filepath.Join(dir, "flash-selftest.img.zst")
		compressedPath = tmpCompressed
		need += bm.ImageSize/2 + (64 << 20) // room for the compressed copy
	}
	if free < need {
		t.Fatalf("%s has %d bytes free, need %d", dir, free, need)
	}
	t.Logf("scratch dir %s: %d bytes free, need %d", dir, free, need)

	if tmpCompressed != "" {
		n, elapsed := compressFile(t, imgPath, tmpCompressed)
		t.Logf("compressed %d bytes to %s in %s (%.1f MiB/s)",
			n, tmpCompressed, elapsed.Round(time.Millisecond),
			float64(n)/elapsed.Seconds()/(1<<20))
	}

	targetPath := filepath.Join(dir, "flash-selftest.img")
	_ = os.Remove(targetPath) // stale file from a killed run
	target, err := os.OpenFile(targetPath, os.O_RDWR|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		t.Fatalf("create %s: %v", targetPath, err)
	}
	defer func() {
		if err := target.Close(); err != nil {
			t.Errorf("close target: %v", err)
		}
		if err := os.Remove(targetPath); err != nil {
			t.Errorf("remove %s: %v", targetPath, err)
		} else {
			t.Logf("removed %s", targetPath)
		}
		if tmpCompressed != "" {
			if err := os.Remove(tmpCompressed); err != nil {
				t.Errorf("remove %s: %v", tmpCompressed, err)
			} else {
				t.Logf("removed %s", tmpCompressed)
			}
		}
	}()
	if err := target.Truncate(int64(bm.ImageSize)); err != nil {
		t.Fatalf("truncate %s: %v", targetPath, err)
	}

	start := time.Now()
	var lastLog time.Time
	err = Write(context.Background(), compressedPath, bm, target, func(p Progress) {
		if p.BytesWritten == p.TotalBytes || time.Since(lastLog) >= 10*time.Second {
			lastLog = time.Now()
			t.Logf("write: %d/%d bytes (%.1f%%), ranges %d/%d, %.1f MiB/s, ETA %s",
				p.BytesWritten, p.TotalBytes,
				100*float64(p.BytesWritten)/float64(p.TotalBytes),
				p.RangesDone, p.RangesTotal,
				p.Rate/(1<<20), p.ETA.Round(time.Second))
		}
	})
	if err != nil {
		t.Fatalf("Write: %v", err)
	}
	elapsed := time.Since(start)
	t.Logf("wrote %d bytes in %d ranges in %s (%.1f MiB/s of mapped data)",
		bm.MappedBytes(), len(bm.Ranges), elapsed.Round(time.Millisecond),
		float64(bm.MappedBytes())/elapsed.Seconds()/(1<<20))

	// Every mapped range must be byte-identical to the source image.
	src, err := os.Open(imgPath)
	if err != nil {
		t.Fatalf("open %s: %v", imgPath, err)
	}
	defer src.Close()
	bufA := make([]byte, 1<<20)
	bufB := make([]byte, 1<<20)
	cmpStart := time.Now()
	var compared uint64
	for i, r := range bm.Ranges {
		off := r.Offset(bm.BlockSize)
		length := r.Length(bm.BlockSize, bm.ImageSize)
		for done := uint64(0); done < length; {
			n := uint64(len(bufA))
			if left := length - done; left < n {
				n = left
			}
			a, b := bufA[:n], bufB[:n]
			if _, err := src.ReadAt(a, int64(off+done)); err != nil {
				t.Fatalf("range %d: read source at %d: %v", i, off+done, err)
			}
			if _, err := target.ReadAt(b, int64(off+done)); err != nil {
				t.Fatalf("range %d: read target at %d: %v", i, off+done, err)
			}
			if !bytes.Equal(a, b) {
				for j := range a {
					if a[j] != b[j] {
						t.Fatalf("range %d differs at byte %d (source %#x, target %#x)",
							i, off+done+uint64(j), a[j], b[j])
					}
				}
			}
			done += n
			compared += n
		}
	}
	t.Logf("compared %d mapped bytes with %s in %s", compared, imgPath,
		time.Since(cmpStart).Round(time.Millisecond))
	if compared != bm.MappedBytes() {
		t.Fatalf("compared %d bytes, bmap declares %d", compared, bm.MappedBytes())
	}

	// The oracle: installer/bmap_verify.py, which runs the same writer
	// semantics against /dev/null.
	oraclePath := filepath.Join(root, "installer", "bmap_verify.py")
	oracle := exec.Command("python3", oraclePath, "--verify", imgPath, bmapPath, "dd-raw")
	oracleOut, err := oracle.CombinedOutput()
	t.Logf("oracle %s --verify %s %s dd-raw:\n%s", oraclePath, imgPath, bmapPath, oracleOut)
	if err != nil {
		t.Fatalf("oracle failed: %v", err)
	}
	if !strings.Contains(string(oracleOut), "matches") {
		t.Fatalf("oracle did not report a match: %s", oracleOut)
	}

	fmt.Printf("flash self-test: %d mapped bytes in %d ranges, %s, target %s\n",
		bm.MappedBytes(), len(bm.Ranges), elapsed.Round(time.Millisecond), targetPath)
}
