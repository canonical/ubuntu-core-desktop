package flash

import (
	"encoding/binary"
	"errors"
	"fmt"
	"hash/crc32"
	"os"
)

const (
	sectorSize = 512
	// wipeSpan is the amount zeroed at each end of the disk and of every
	// existing partition.
	wipeSpan = 1 << 20
	// gptMaxEntries bounds the partition entry count taken from the
	// header (the GPT default is 128).
	gptMaxEntries = 4096
	// gptMaxEntryArray bounds how much of the partition entry array is
	// read: a corrupt header must not make the wipe read gigabytes.
	gptMaxEntryArray = 1 << 20
)

// Wipe removes the previous disk layout from dev before the image is
// written, without touching the rest of the disk:
//
//   - the first and last 1 MiB of the whole disk (the primary and backup
//     GPT headers, the protective MBR and any filesystem/RAID signatures
//     near either end);
//   - the first and last 1 MiB of every GPT partition that starts inside
//     the disk (filesystem superblocks and backup superblocks, so a
//     reinstall does not leave the old filesystems' UUIDs and metadata
//     readable at either end of the old partitions).
//
// This is what curtin does before an image write: its
// wipe_volume(dev, "superblock-recursive") runs wipefs -a and
// quick_zero(partitions=True), which writes 1 MiB at each end of the
// disk and of every pre-existing partition
// (curtin/block/__init__.py). wipefs -a probes for known signature
// offsets and erases the ones it finds; the fixed 1 MiB ranges here are
// a superset for every signature those probes know about, and they do
// not depend on a signature database being present in the initramfs.
// The partition list comes from the GPT itself rather than from sysfs,
// so the wipe works before udev has created partition devices (and on a
// plain image file). Only GPT entries are walked: msdos logical
// partitions (the extended-partition chain) are not followed, unlike
// curtin's quick_zero(partitions=True), which enumerates every kernel
// partition. That divergence is deliberate -- the image rewrites the
// partition table, so the old logical partitions disappear with it, and
// this installer never offers an msdos-partitioned disk a chance to keep
// them -- and it keeps the wipe independent of a kernel partition scan.
// Unlike wipe_volume(..., "zero") the rest of the disk (the old
// filesystems' data) is deliberately left alone: erasing it is a
// separate product decision (see
// 20261111-installer-bmap-write-optimization.md).
//
// Wipe tolerates a missing or invalid partition table: the disk edges
// are zeroed regardless, which is enough to make the firmware ignore a
// stale layout. Errors are returned for I/O failures only; a table that
// cannot be parsed is logged and skipped. Every offset derived from the
// on-disk table is range-checked and overflow-checked before it is used,
// so a corrupt or hostile table cannot make the wipe read the wrong
// sector or write outside the disk.
func Wipe(dev *os.File, sizeBytes uint64, log func(string)) error {
	if log == nil {
		log = func(string) {}
	}
	if dev == nil {
		return errors.New("flash: wipe: nil device")
	}
	if sizeBytes < 2*sectorSize {
		return fmt.Errorf("flash: wipe: disk is too small (%d bytes)", sizeBytes)
	}

	mbr := make([]byte, sectorSize)
	if _, err := dev.ReadAt(mbr, 0); err != nil {
		return fmt.Errorf("flash: wipe: read MBR: %w", err)
	}
	if mbr[510] == 0x55 && mbr[511] == 0xaa {
		for i := 0; i < 4; i++ {
			e := mbr[446+i*16 : 446+(i+1)*16]
			ptype := e[4]
			if ptype == 0 {
				continue
			}
			log(fmt.Sprintf("wipe: MBR partition %d has type 0x%02x", i+1, ptype))
		}
	} else {
		log("wipe: no valid MBR signature")
	}

	// The GPT header lives at LBA 1; a corrupt one must not stop the
	// wipe, so readGPTHeader only reports whether there is a usable
	// table.
	hdr, err := readGPTHeader(dev, 1)
	if err != nil {
		log("wipe: no usable GPT: " + err.Error())
	} else {
		log(fmt.Sprintf("wipe: GPT with %d partition entries of %d bytes at LBA %d",
			hdr.numEntries, hdr.entrySize, hdr.entryLBA))
		parts, err := readGPTPartitions(dev, sizeBytes, hdr, log)
		if err != nil {
			log("wipe: cannot read GPT partition entries: " + err.Error())
		}
		for _, p := range parts {
			log(fmt.Sprintf("wipe: partition %d: bytes %d-%d", p.index, p.start, p.end-1))
			span := p.end - p.start
			head := uint64(wipeSpan)
			if span < head {
				head = span
			}
			if err := zeroSpan(dev, sizeBytes, p.start, head); err != nil {
				return fmt.Errorf("flash: wipe: partition %d start: %w", p.index, err)
			}
			tail := uint64(wipeSpan)
			if span < tail {
				tail = span
			}
			if err := zeroSpan(dev, sizeBytes, p.end-tail, tail); err != nil {
				return fmt.Errorf("flash: wipe: partition %d end: %w", p.index, err)
			}
		}
	}

	// Zero the disk edges last: this destroys the table just parsed.
	if err := zeroSpan(dev, sizeBytes, 0, wipeSpan); err != nil {
		return fmt.Errorf("flash: wipe: disk start: %w", err)
	}
	if sizeBytes > wipeSpan {
		if err := zeroSpan(dev, sizeBytes, sizeBytes-wipeSpan, wipeSpan); err != nil {
			return fmt.Errorf("flash: wipe: disk end: %w", err)
		}
	}
	if err := dev.Sync(); err != nil {
		return fmt.Errorf("flash: wipe: sync: %w", err)
	}
	return nil
}

// gptHeader is the subset of the GPT header the wipe needs.
type gptHeader struct {
	entryLBA   uint64
	numEntries uint32
	entrySize  uint32
}

// readGPTHeader reads and validates the GPT header at lba. The header
// CRC is checked: a stale or half-overwritten header would otherwise
// send the wipe into arbitrary LBAs.
func readGPTHeader(dev *os.File, lba uint64) (*gptHeader, error) {
	buf := make([]byte, sectorSize)
	if _, err := dev.ReadAt(buf, int64(lba*sectorSize)); err != nil {
		return nil, fmt.Errorf("read LBA %d: %w", lba, err)
	}
	if string(buf[0:8]) != "EFI PART" {
		return nil, errors.New("no GPT signature")
	}
	headerSize := binary.LittleEndian.Uint32(buf[12:16])
	if headerSize < 92 || headerSize > sectorSize {
		return nil, fmt.Errorf("implausible header size %d", headerSize)
	}
	wantCRC := binary.LittleEndian.Uint32(buf[16:20])
	check := make([]byte, headerSize)
	copy(check, buf[:headerSize])
	for i := 16; i < 20; i++ {
		check[i] = 0
	}
	if got := crc32.ChecksumIEEE(check); got != wantCRC {
		return nil, fmt.Errorf("header CRC mismatch (recorded %#08x, computed %#08x)",
			wantCRC, got)
	}
	if myLBA := binary.LittleEndian.Uint64(buf[24:32]); myLBA != lba {
		return nil, fmt.Errorf("header at LBA %d claims to be at LBA %d", lba, myLBA)
	}
	hdr := &gptHeader{
		entryLBA:   binary.LittleEndian.Uint64(buf[72:80]),
		numEntries: binary.LittleEndian.Uint32(buf[80:84]),
		entrySize:  binary.LittleEndian.Uint32(buf[84:88]),
	}
	if hdr.entrySize < 128 || hdr.entrySize > 4096 || hdr.entrySize%8 != 0 {
		return nil, fmt.Errorf("implausible partition entry size %d", hdr.entrySize)
	}
	if hdr.numEntries == 0 || hdr.numEntries > gptMaxEntries {
		return nil, fmt.Errorf("implausible partition entry count %d", hdr.numEntries)
	}
	return hdr, nil
}

// mulOK returns a*b, reporting whether the product fits in a uint64.
func mulOK(a, b uint64) (uint64, bool) {
	if a == 0 || b == 0 {
		return 0, true
	}
	if a > ^uint64(0)/b {
		return 0, false
	}
	return a * b, true
}

// addOK returns a+b, reporting whether the sum fits in a uint64.
func addOK(a, b uint64) (uint64, bool) {
	if a > ^uint64(0)-b {
		return 0, false
	}
	return a + b, true
}

// gptPartition is a used partition entry with its byte span clamped to
// the disk.
type gptPartition struct {
	index int
	start uint64 // inclusive byte offset
	end   uint64 // exclusive byte offset
}

// readGPTPartitions walks the partition entry array and returns the
// used entries that start inside the disk. Every offset comes from
// on-disk values, so each one is range- and overflow-checked: a wrapped
// entry LBA must not make the wipe read the MBR as a partition array,
// and a wrapped partition extent must not move a write off the disk.
// Unusable entries are logged and skipped.
func readGPTPartitions(dev *os.File, sizeBytes uint64, hdr *gptHeader, log func(string)) ([]gptPartition, error) {
	entrySize := uint64(hdr.entrySize)
	count := uint64(hdr.numEntries)
	arrayBytes, ok := mulOK(entrySize, count)
	if !ok {
		return nil, fmt.Errorf("entry array of %d x %d bytes overflows", entrySize, count)
	}
	if arrayBytes > gptMaxEntryArray {
		return nil, fmt.Errorf("entry array is %d bytes, refusing to read more than %d",
			arrayBytes, gptMaxEntryArray)
	}
	// The array must start on a real sector, after the MBR (LBA 0) and
	// the header (LBA 1).
	if sectors := sizeBytes / sectorSize; hdr.entryLBA < 2 || hdr.entryLBA >= sectors {
		return nil, fmt.Errorf("entry array LBA %d is outside the usable range of the %d-sector disk",
			hdr.entryLBA, sectors)
	}
	arrayStart, ok := mulOK(hdr.entryLBA, sectorSize)
	if !ok {
		return nil, fmt.Errorf("entry array LBA %d overflows its byte offset", hdr.entryLBA)
	}
	arrayEnd, ok := addOK(arrayStart, arrayBytes)
	if !ok || arrayEnd > sizeBytes {
		return nil, fmt.Errorf("entry array at LBA %d (%d bytes) crosses the end of the %d-byte disk",
			hdr.entryLBA, arrayBytes, sizeBytes)
	}
	raw := make([]byte, arrayBytes)
	if _, err := dev.ReadAt(raw, int64(arrayStart)); err != nil {
		return nil, fmt.Errorf("read entry array: %w", err)
	}

	var parts []gptPartition
	for i := uint64(0); i < count; i++ {
		e := raw[i*entrySize : (i+1)*entrySize]
		// A zero type GUID marks an unused entry.
		used := false
		for _, b := range e[0:16] {
			if b != 0 {
				used = true
				break
			}
		}
		if !used {
			continue
		}
		first := binary.LittleEndian.Uint64(e[32:40])
		last := binary.LittleEndian.Uint64(e[40:48])
		if last < first {
			log(fmt.Sprintf("wipe: partition %d: invalid extent (first LBA %d, last LBA %d), skipped",
				i+1, first, last))
			continue
		}
		partStart, ok := mulOK(first, sectorSize)
		if !ok || partStart >= sizeBytes {
			log(fmt.Sprintf("wipe: partition %d: starts at LBA %d, past the end of the disk, skipped",
				i+1, first))
			continue
		}
		// Clamp the end to the disk; an extent whose end overflows or
		// lies past the last sector simply runs to the end of the disk.
		partEnd := sizeBytes
		if next, ok := addOK(last, 1); ok {
			if v, ok := mulOK(next, sectorSize); ok && v < sizeBytes {
				partEnd = v
			}
		}
		parts = append(parts, gptPartition{index: int(i) + 1, start: partStart, end: partEnd})
	}
	return parts, nil
}

// zeroSpan writes zeroes over [off, off+length), clamped to the disk.
func zeroSpan(dev *os.File, sizeBytes, off, length uint64) error {
	if off >= sizeBytes {
		return nil
	}
	if length > sizeBytes-off {
		length = sizeBytes - off
	}
	zeroes := make([]byte, wipeSpan)
	for length > 0 {
		n := uint64(len(zeroes))
		if length < n {
			n = length
		}
		if err := writeAtFull(dev, zeroes[:n], off); err != nil {
			return fmt.Errorf("zero %d bytes at byte %d: %w", n, off, err)
		}
		off += n
		length -= n
	}
	return nil
}
