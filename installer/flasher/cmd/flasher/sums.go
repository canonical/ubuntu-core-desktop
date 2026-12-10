package main

import (
	"fmt"
	"path/filepath"
	"strings"
)

// parseSHA256SUMS returns the lowercase hex SHA256 for name from a
// sha256sum(1)-style file. It refuses a file that does not name the file
// or that is malformed: the installer must not continue without a
// checksum for the image it is about to write.
func parseSHA256SUMS(data []byte, name string) (string, error) {
	sum, found, err := lookupSHA256SUMS(data, name)
	if err != nil {
		return "", err
	}
	if !found {
		return "", fmt.Errorf("no entry for %s", name)
	}
	return sum, nil
}

// lookupSHA256SUMS returns the checksum for name, whether it was found,
// and any parse error. Every non-comment line must be in sha256sum
// format: "<64 hex>  <file>" or "<64 hex> *<file>".
func lookupSHA256SUMS(data []byte, name string) (string, bool, error) {
	var found string
	for i, raw := range strings.Split(string(data), "\n") {
		line := strings.TrimRight(raw, "\r")
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) != 2 {
			return "", false, fmt.Errorf("line %d is not in sha256sum format: %q", i+1, line)
		}
		sum := strings.ToLower(fields[0])
		if !isSHA256Hex(sum) {
			return "", false, fmt.Errorf("line %d has a malformed SHA256: %q", i+1, line)
		}
		file := strings.TrimPrefix(fields[1], "*")
		file = strings.TrimPrefix(file, "./")
		if filepath.Base(file) != name {
			continue
		}
		if found != "" && found != sum {
			return "", false, fmt.Errorf("conflicting entries for %s", name)
		}
		found = sum
	}
	return found, found != "", nil
}

func isSHA256Hex(s string) bool {
	if len(s) != 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if (c < '0' || c > '9') && (c < 'a' || c > 'f') {
			return false
		}
	}
	return true
}
