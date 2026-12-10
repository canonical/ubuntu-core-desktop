package flash

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"hash"
	"io"
	"os"
	"time"

	"github.com/klauspost/compress/zstd"
)

const (
	// writeChunk is the read/write granularity inside a range.
	writeChunk = 1 << 20
	// maxPreverify is the largest range that is checksummed before it is
	// written. Small ranges (partition tables, filesystem metadata, small
	// extents) are therefore never written to the target unless their
	// checksum matches; large ranges cannot be buffered by a minimal
	// installer and are hashed while they are written, then compared at
	// the end of the range, which is exactly what bmaptool and the oracle
	// in bmap_verify.py do. Either way a mismatch aborts the
	// install before it can report success.
	maxPreverify = 8 << 20
	// reportEvery throttles progress callbacks inside large ranges.
	reportEvery = 200 * time.Millisecond
)

// Progress is a snapshot of the writer's state. BytesWritten and
// TotalBytes count mapped (transferred) bytes, not the image size.
type Progress struct {
	BytesWritten uint64
	TotalBytes   uint64
	RangesDone   int
	RangesTotal  int
	// RangeIndex is the range being transferred (RangesDone once the
	// last range has finished).
	RangeIndex int
	// Rate is the average transfer rate in bytes per second so far.
	Rate float64
	// ETA is the estimated remaining time at Rate.
	ETA time.Duration
}

// Write streams the zstd-compressed image at imagePath, decompresses it
// sequentially, and writes only the ranges in bm to target at their
// image offsets. Each range is SHA256-verified against the bmap; the
// decompressed stream must be exactly bm.ImageSize bytes (one byte is
// read past the last range to catch trailing data). The target is
// synced before Write returns.
//
// The caller is responsible for verifying the compressed image's
// checksum (HashFile) before calling Write: that is the only check that
// can reject a corrupt image before the target is touched.
//
// Bytes outside the mapped ranges are left as they were on the target.
func Write(ctx context.Context, imagePath string, bm *Bmap, target *os.File, progress func(Progress)) error {
	if bm == nil {
		return errors.New("flash: nil bmap")
	}
	if target == nil {
		return errors.New("flash: nil target")
	}
	if err := bm.validate(); err != nil {
		return fmt.Errorf("flash: bmap: %w", err)
	}

	f, err := os.Open(imagePath)
	if err != nil {
		return fmt.Errorf("flash: open image %s: %w", imagePath, err)
	}
	defer f.Close()

	// One decoder goroutine: the installer runs in an initramfs and the
	// stream is consumed strictly sequentially, so extra concurrency only
	// costs memory.
	zr, err := zstd.NewReader(f, zstd.WithDecoderConcurrency(1))
	if err != nil {
		return fmt.Errorf("flash: zstd %s: %w", imagePath, err)
	}
	defer zr.Close()

	rep := &reporter{fn: progress, total: bm.MappedBytes(), ranges: len(bm.Ranges)}

	chunk := make([]byte, writeChunk)
	var preverify []byte // allocated lazily for small ranges
	var consumed uint64  // decompressed bytes consumed so far
	var written uint64   // mapped bytes written so far

	for i := range bm.Ranges {
		r := bm.Ranges[i]
		off := r.Offset(bm.BlockSize)
		length := r.Length(bm.BlockSize, bm.ImageSize)
		if err := ctx.Err(); err != nil {
			return err
		}
		if off < consumed {
			return fmt.Errorf("flash: range %d (block %d-%d) starts at byte %d, behind the %d-byte stream position",
				i, r.First, r.Last, off, consumed)
		}

		// Skip the hole between the previous range and this one. The
		// stream position must move forward monotonically: unmapped stream
		// bytes are bytes the target does not receive.
		if gap := off - consumed; gap > 0 {
			n, err := skipBytes(ctx, zr, gap, chunk)
			consumed += n
			if err != nil {
				if cerr := ctx.Err(); cerr != nil {
					return cerr
				}
				return fmt.Errorf("flash: range %d (byte offset %d): decompressed stream ended %d bytes early while skipping the hole: %w",
					i, off, gap-n, err)
			}
		}

		sum := sha256.New()
		if length <= maxPreverify {
			if uint64(cap(preverify)) < length {
				preverify = make([]byte, maxPreverify)
			}
			buf := preverify[:length]
			if _, err := io.ReadFull(zr, buf); err != nil {
				return fmt.Errorf("flash: range %d (byte offset %d): decompressed stream ended before the %d-byte range: %w",
					i, off, length, err)
			}
			consumed += length
			sum.Write(buf)
			if err := checkRangeSum(i, r, off, sum); err != nil {
				return err
			}
			if err := writeAtFull(target, buf, off); err != nil {
				return fmt.Errorf("flash: range %d (byte offset %d): write target: %w", i, off, err)
			}
		} else {
			for done := uint64(0); done < length; {
				if err := ctx.Err(); err != nil {
					return err
				}
				n := uint64(len(chunk))
				if left := length - done; left < n {
					n = left
				}
				buf := chunk[:n]
				if _, err := io.ReadFull(zr, buf); err != nil {
					return fmt.Errorf("flash: range %d (byte offset %d): decompressed stream ended early after %d of %d bytes: %w",
						i, off, done, length, err)
				}
				consumed += n
				sum.Write(buf)
				if err := writeAtFull(target, buf, off+done); err != nil {
					return fmt.Errorf("flash: range %d (byte offset %d): write target: %w",
						i, off+done, err)
				}
				done += n
				rep.report(written+done, i, false)
			}
			if err := checkRangeSum(i, r, off, sum); err != nil {
				return err
			}
		}
		written += length
		rep.report(written, i+1, true)
	}

	// Drain the unmapped tail, if the map does not end on the last block,
	// so the length check below sees the whole stream.
	if consumed < bm.ImageSize {
		left := bm.ImageSize - consumed
		n, err := skipBytes(ctx, zr, left, chunk)
		consumed += n
		if err != nil {
			if cerr := ctx.Err(); cerr != nil {
				return cerr
			}
			return fmt.Errorf("flash: decompressed stream ended %d bytes before ImageSize %d: %w",
				left-n, bm.ImageSize, err)
		}
	}

	// One byte past the last image byte: a stream that continues means
	// the image and the map do not belong together (or the bmap declares
	// a smaller image), even if every range checksum matched.
	var one [1]byte
	if n, err := zr.Read(one[:]); n > 0 {
		return fmt.Errorf("flash: decompressed stream continues past the %d-byte image (bmap ImageSize %d): trailing data",
			consumed+uint64(n), bm.ImageSize)
	} else if err != nil && !errors.Is(err, io.EOF) {
		return fmt.Errorf("flash: read decompressed stream past byte %d: %w", consumed, err)
	}
	if consumed != bm.ImageSize {
		return fmt.Errorf("flash: decompressed stream is %d bytes, bmap declares ImageSize %d",
			consumed, bm.ImageSize)
	}
	if want := bm.MappedBytes(); written != want {
		return fmt.Errorf("flash: wrote %d mapped bytes, bmap declares %d", written, want)
	}

	if err := target.Sync(); err != nil {
		return fmt.Errorf("flash: sync target: %w", err)
	}
	rep.report(written, len(bm.Ranges), true)
	return nil
}

// checkRangeSum compares the SHA256 of a range with the bmap value.
func checkRangeSum(i int, r Range, off uint64, sum hash.Hash) error {
	got := hex.EncodeToString(sum.Sum(nil))
	if got != r.Chksum {
		return fmt.Errorf("flash: range %d (blocks %d-%d, byte offset %d): checksum mismatch: image and bmap do not match (bmap %s, image %s)",
			i, r.First, r.Last, off, r.Chksum, got)
	}
	return nil
}

// skipBytes consumes exactly n bytes of r, returning how many it
// managed to read. ctx is checked before every chunk: skipping a hole
// can mean decompressing gigabytes, and Ctrl-C must not wait for it.
func skipBytes(ctx context.Context, r io.Reader, n uint64, buf []byte) (uint64, error) {
	var done uint64
	for done < n {
		if err := ctx.Err(); err != nil {
			return done, err
		}
		step := uint64(len(buf))
		if n-done < step {
			step = n - done
		}
		m, err := io.ReadFull(r, buf[:step])
		done += uint64(m)
		if err != nil {
			return done, err
		}
	}
	return done, nil
}

// writeAtFull writes all of b at off, retrying short writes.
func writeAtFull(f *os.File, b []byte, off uint64) error {
	for len(b) > 0 {
		n, err := f.WriteAt(b, int64(off))
		if err != nil {
			return err
		}
		if n <= 0 {
			return io.ErrShortWrite
		}
		b = b[n:]
		off += uint64(n)
	}
	return nil
}

// reporter throttles progress callbacks and computes rate and ETA.
type reporter struct {
	fn     func(Progress)
	total  uint64
	ranges int
	start  time.Time
	last   time.Time
}

func (p *reporter) report(written uint64, rangesDone int, force bool) {
	now := time.Now()
	if p.start.IsZero() {
		p.start = now
		p.last = now
	} else if !force && now.Sub(p.last) < reportEvery {
		return
	}
	p.last = now
	if p.fn == nil {
		return
	}
	prog := Progress{
		BytesWritten: written,
		TotalBytes:   p.total,
		RangesDone:   rangesDone,
		RangesTotal:  p.ranges,
		RangeIndex:   rangesDone,
	}
	if elapsed := now.Sub(p.start).Seconds(); elapsed > 0 && written > 0 {
		prog.Rate = float64(written) / elapsed
		if prog.Rate > 0 && written < p.total {
			remaining := float64(p.total-written) / prog.Rate
			prog.ETA = time.Duration(remaining * float64(time.Second))
		}
	}
	if rangesDone >= p.ranges {
		prog.RangeIndex = p.ranges - 1
	}
	p.fn(prog)
}
