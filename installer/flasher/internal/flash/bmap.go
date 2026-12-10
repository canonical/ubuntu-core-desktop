// Package flash implements the storage side of the minimal installer:
// parsing a bmap block map, hashing the compressed image, writing only
// the bmap-mapped ranges to the target with per-range SHA256 checks, and
// wiping old partition tables before the target is touched.
//
// The writer follows bmaptool and the oracle in
// installer/bmap_verify.py, and keeps the same semantics: ranges
// ascend, the decompressed stream is consumed sequentially, the last
// block may be partial, and the whole stream length is checked against
// ImageSize.
package flash

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/xml"
	"errors"
	"fmt"
	"os"
	"regexp"
	"strconv"
	"strings"
)

// Range is one mapped block range of the image: blocks First..Last
// inclusive (a single-block range has First == Last). Chksum is the
// lowercase hex SHA256 of the decompressed bytes of the range.
type Range struct {
	Index  int
	First  uint64
	Last   uint64
	Chksum string
}

// Offset returns the byte offset of the range start in the image.
func (r Range) Offset(blockSize uint64) uint64 {
	return r.First * blockSize
}

// Blocks returns the number of blocks covered by the range.
func (r Range) Blocks() uint64 {
	return r.Last - r.First + 1
}

// Length returns the byte length of the range. The last block of the
// image may be partial, so the end is clamped to imageSize.
func (r Range) Length(blockSize, imageSize uint64) uint64 {
	end := (r.Last + 1) * blockSize
	if end > imageSize {
		end = imageSize
	}
	start := r.First * blockSize
	if start >= end {
		return 0
	}
	return end - start
}

// Bmap is a parsed and validated bmap block map.
type Bmap struct {
	// Version is the bmap format version from the <bmap version="...">
	// attribute (only 2.x is accepted).
	Version string
	// ImageSize is the size in bytes of the uncompressed image.
	ImageSize uint64
	// BlockSize is the bmap block size in bytes.
	BlockSize uint64
	// BlocksCount is the number of blocks covering the image.
	BlocksCount uint64
	// MappedBlocksCount is the sum of the block counts of all ranges.
	MappedBlocksCount uint64
	// ChecksumType is the range checksum type (always "sha256").
	ChecksumType string
	// Checksum is the bmap file's own checksum (lowercase hex SHA256).
	Checksum string
	// Ranges are the mapped ranges, in strictly ascending block order.
	Ranges []Range
}

// MappedBytes returns the number of bytes the writer will transfer.
func (b *Bmap) MappedBytes() uint64 {
	var total uint64
	for _, r := range b.Ranges {
		total += r.Length(b.BlockSize, b.ImageSize)
	}
	return total
}

// bmapChecksumRe locates the value of <BmapFileChecksum>. The value is
// replaced by ASCII zeroes over exactly these bytes before hashing, as
// bmaptool and bmap_verify.py do.
var bmapChecksumRe = regexp.MustCompile(
	`(?s)<BmapFileChecksum>\s*([0-9a-fA-F]+)\s*</BmapFileChecksum>`)

// bmapXML mirrors the machine-readable part of a bmap file. The
// human-readable comments are ignored, but the file checksum is
// computed over the raw bytes, not over this re-serialisation.
type bmapXML struct {
	XMLName           xml.Name   `xml:"bmap"`
	Version           string     `xml:"version,attr"`
	ImageSize         uint64     `xml:"ImageSize"`
	BlockSize         uint64     `xml:"BlockSize"`
	BlocksCount       uint64     `xml:"BlocksCount"`
	MappedBlocksCount uint64     `xml:"MappedBlocksCount"`
	ChecksumType      string     `xml:"ChecksumType"`
	Checksum          string     `xml:"BmapFileChecksum"`
	Ranges            []rangeXML `xml:"BlockMap>Range"`
}

type rangeXML struct {
	Chksum string `xml:"chksum,attr"`
	Span   string `xml:",chardata"`
}

// ParseBmapFile reads and validates a bmap file.
func ParseBmapFile(path string) (*Bmap, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("flash: read bmap %s: %w", path, err)
	}
	bm, err := ParseBmap(raw)
	if err != nil {
		return nil, fmt.Errorf("flash: bmap %s: %w", path, err)
	}
	return bm, nil
}

// ParseBmap parses and validates a bmap file from raw bytes. The bmap's
// own checksum is verified first (it is the only thing that catches a
// truncated or bit-flipped map, which would otherwise parse as a
// smaller set of ranges and "succeed" with data silently missing), then
// the block geometry and the ranges.
func ParseBmap(raw []byte) (*Bmap, error) {
	var doc bmapXML
	if err := xml.Unmarshal(raw, &doc); err != nil {
		return nil, fmt.Errorf("parse XML: %w", err)
	}
	if doc.XMLName.Local != "bmap" {
		return nil, errors.New("not a bmap file (no <bmap> element)")
	}
	if doc.Version == "" {
		return nil, errors.New("no bmap version attribute")
	}
	major := doc.Version
	if i := strings.IndexByte(major, '.'); i >= 0 {
		major = major[:i]
	}
	if major != "2" {
		return nil, fmt.Errorf("unsupported bmap version %q (need 2.x with sha256 checksums)",
			doc.Version)
	}

	csType := strings.ToLower(strings.TrimSpace(doc.ChecksumType))
	if csType != "sha256" {
		return nil, fmt.Errorf("unsupported checksum type %q (need sha256)",
			strings.TrimSpace(doc.ChecksumType))
	}
	if err := verifyBmapChecksum(raw); err != nil {
		return nil, err
	}

	bm := &Bmap{
		Version:           doc.Version,
		ImageSize:         doc.ImageSize,
		BlockSize:         doc.BlockSize,
		BlocksCount:       doc.BlocksCount,
		MappedBlocksCount: doc.MappedBlocksCount,
		ChecksumType:      csType,
		Checksum:          strings.ToLower(strings.TrimSpace(doc.Checksum)),
	}

	for i, xr := range doc.Ranges {
		first, last, err := parseRangeSpan(xr.Span)
		if err != nil {
			return nil, fmt.Errorf("range %d: %w", i, err)
		}
		chk := strings.ToLower(strings.TrimSpace(xr.Chksum))
		if len(chk) != sha256.Size*2 || !isHex(chk) {
			return nil, fmt.Errorf("range %d (%d-%d): missing or malformed sha256 checksum",
				i, first, last)
		}
		bm.Ranges = append(bm.Ranges, Range{
			Index:  i,
			First:  first,
			Last:   last,
			Chksum: chk,
		})
	}
	if err := bm.validate(); err != nil {
		return nil, err
	}
	return bm, nil
}

// parseRangeSpan parses a Range body: "N" or "first-last".
func parseRangeSpan(span string) (uint64, uint64, error) {
	s := strings.TrimSpace(span)
	if s == "" {
		return 0, 0, errors.New("empty block range")
	}
	if i := strings.IndexByte(s, '-'); i >= 0 {
		first, err := strconv.ParseUint(strings.TrimSpace(s[:i]), 10, 64)
		if err != nil {
			return 0, 0, fmt.Errorf("bad range start %q", s)
		}
		last, err := strconv.ParseUint(strings.TrimSpace(s[i+1:]), 10, 64)
		if err != nil {
			return 0, 0, fmt.Errorf("bad range end %q", s)
		}
		return first, last, nil
	}
	n, err := strconv.ParseUint(s, 10, 64)
	if err != nil {
		return 0, 0, fmt.Errorf("bad block number %q", s)
	}
	return n, n, nil
}

// verifyBmapChecksum implements the bmap's own checksum exactly as
// bmaptool does: the SHA256 of the whole file with the checksum value
// replaced by the same number of ASCII zeroes. Every other byte (the
// comments, the whitespace, the XML itself) is hashed as written.
func verifyBmapChecksum(raw []byte) error {
	m := bmapChecksumRe.FindSubmatchIndex(raw)
	if m == nil {
		return errors.New("no <BmapFileChecksum>: refusing a map that cannot be verified")
	}
	want := strings.ToLower(string(raw[m[2]:m[3]]))
	zeroed := make([]byte, len(raw))
	copy(zeroed, raw)
	for i := m[2]; i < m[3]; i++ {
		zeroed[i] = '0'
	}
	sum := sha256.Sum256(zeroed)
	got := hex.EncodeToString(sum[:])
	if got != want {
		return fmt.Errorf("bmap file checksum mismatch: the map itself is corrupt (recorded %s, computed %s)",
			want, got)
	}
	return nil
}

// validate checks the block geometry and the ranges. It is called by
// ParseBmap and again by Write, so a Bmap built by hand is held to the
// same rules.
func (b *Bmap) validate() error {
	if b.BlockSize == 0 {
		return errors.New("block size is 0")
	}
	if b.ImageSize == 0 {
		return errors.New("image size is 0")
	}
	wantBlocks := (b.ImageSize + b.BlockSize - 1) / b.BlockSize
	if b.BlocksCount != wantBlocks {
		return fmt.Errorf("%d blocks of %d bytes do not cover %d bytes (need %d blocks)",
			b.BlocksCount, b.BlockSize, b.ImageSize, wantBlocks)
	}
	if len(b.Ranges) == 0 {
		return errors.New("no mapped ranges")
	}
	var mapped uint64
	var prevLast uint64
	for i, r := range b.Ranges {
		if r.First > r.Last {
			return fmt.Errorf("range %d: start block %d is after end block %d",
				i, r.First, r.Last)
		}
		if i > 0 && r.First <= prevLast {
			return fmt.Errorf("range %d (%d-%d): not strictly after the previous range ending at block %d",
				i, r.First, r.Last, prevLast)
		}
		if r.Last >= b.BlocksCount {
			return fmt.Errorf("range %d (%d-%d): outside the %d-block image",
				i, r.First, r.Last, b.BlocksCount)
		}
		if r.Offset(b.BlockSize) >= b.ImageSize {
			return fmt.Errorf("range %d (%d-%d): starts at byte %d, past the %d-byte image",
				i, r.First, r.Last, r.Offset(b.BlockSize), b.ImageSize)
		}
		if len(r.Chksum) != sha256.Size*2 || !isHex(r.Chksum) {
			return fmt.Errorf("range %d (%d-%d): missing or malformed sha256 checksum",
				i, r.First, r.Last)
		}
		mapped += r.Blocks()
		prevLast = r.Last
	}
	if mapped != b.MappedBlocksCount {
		return fmt.Errorf("ranges cover %d blocks but MappedBlocksCount is %d",
			mapped, b.MappedBlocksCount)
	}
	if b.MappedBytes() == 0 {
		return errors.New("mapped ranges cover 0 bytes")
	}
	return nil
}

func isHex(s string) bool {
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') && (c < 'A' || c > 'F') {
			return false
		}
	}
	return true
}
