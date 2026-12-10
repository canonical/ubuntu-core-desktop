#!/usr/bin/env python3
"""Verify an image and its bmap block map before the installer ships.

Usage: bmap_verify.py --verify IMAGE BMAP SOURCE_TYPE

Runs the embedded bmap writer against /dev/null: checks the map's own
checksum, every range checksum against the decompressed stream, and the
stream length against ImageSize, so a stale or damaged image/bmap pair
fails the build instead of the user's install. SOURCE_TYPE is the
compressor prefix the installer uses: dd-zst, dd-gz, dd-xz, dd-bz2 or
dd-raw.

The writer streams the decompressed image sequentially and writes only
mapped ranges to the target; ranges carry checksums which are verified
against the stream. It refuses a map whose own checksum does not match,
whose ranges are not strictly ascending and inside the image, or any
range without a checksum. Range lengths are computed from ImageSize
(the last block may be partial). Ranges not listed in the bmap are left
unspecified on the target.

The Go flasher in installer/flasher/internal/flash implements the same
semantics; keep the two in step.
"""
import os
import sys

HELPER = '''def _bmap_stream_cmd(source_type):
    """Command that turns the image file into an uncompressed byte
    stream, or None for source types this writer does not handle."""
    return {
        "dd-zst": ["zstd", "-d", "-c"],
        "dd-gz": ["zcat"],
        "dd-xz": ["xzcat"],
        "dd-bz2": ["bzcat"],
        "dd-raw": ["cat"],
    }.get(source_type)


def _bmap_for_image(image_path):
    """The bmap that accompanies image_path, or None. bmaptool looks
    for <image>.bmap and then strips one extension at a time
    (image.wic.bz2 -> image.wic.bmap, the Yocto layout); do the same
    for the compression suffixes this writer can stream."""
    import os
    candidates = [image_path + ".bmap"]
    for ext in (".zst", ".gz", ".xz", ".bz2"):
        if image_path.endswith(ext):
            candidates.append(image_path[:-len(ext)] + ".bmap")
    for candidate in candidates:
        if os.path.exists(candidate):
            return candidate
    return None


def _write_image_bmap(image_path, bmap_path, devnode, stream_cmd):
    """Write an image to a block device, transferring only the block
    ranges listed in a bmap block map. bmap ranges ascend, so both the
    decompressed stream and the device offset move forward
    monotonically. Ranges not listed in the bmap are not written and
    are left unspecified on the target (use blkdiscard first if zeroed
    free space is required)."""
    import hashlib
    import os
    import re
    import subprocess
    with open(bmap_path, "rb") as fp:
        raw = fp.read()

    def int_tag(tag):
        m = re.search(rb"<" + tag + rb">[ ]*([0-9]+)", raw)
        if not m:
            raise RuntimeError("bmap %s has no %s" % (bmap_path, tag.decode()))
        return int(m.group(1))

    # Refuse a map that is not self-consistent: without this, a truncated
    # or bit-flipped bmap parses as a subset of ranges and the install
    # "succeeds" with data silently missing.
    ver = re.search(rb'<bmap version="([0-9]+)[.]([0-9]+)"', raw)
    if not ver:
        raise RuntimeError("%s is not a bmap file (no <bmap version=...>)"
                           % bmap_path)
    v = (int(ver.group(1)), int(ver.group(2)))
    if v >= (2, 0) or v == (1, 4):
        ct = re.search(rb"<ChecksumType>[ ]*([A-Za-z0-9-]+)", raw)
        if not ct:
            raise RuntimeError("bmap %s has no ChecksumType" % bmap_path)
        cs_type = ct.group(1).strip().lower().decode()
        file_tag = b"BmapFileChecksum"
        chk_attr = b"chksum"
    elif v == (1, 3):
        cs_type = "sha1"
        file_tag = b"BmapFileSHA1"
        chk_attr = b"sha1"
    else:
        # 1.0-1.2 maps carry no checksums at all
        cs_type = file_tag = chk_attr = None
    if file_tag:
        gm = re.search(rb"<" + file_tag + rb">[ ]*([0-9a-fA-F]+)", raw)
        if not gm:
            raise RuntimeError("bmap %s has no %s: refusing a map that "
                               "cannot be verified"
                               % (bmap_path, file_tag.decode()))
        zeroed = raw[:gm.start(1)] + b"0" * len(gm.group(1)) + raw[gm.end(1):]
        digest = hashlib.new(cs_type)
        digest.update(zeroed)
        if digest.hexdigest() != gm.group(1).decode().lower():
            raise RuntimeError("bmap %s checksum mismatch: the map itself "
                               "is corrupt" % bmap_path)

    block_size = int_tag(b"BlockSize")
    blocks_cnt = int_tag(b"BlocksCount")
    image_size = int_tag(b"ImageSize")
    if block_size <= 0 or \\
            blocks_cnt != (image_size + block_size - 1) // block_size:
        raise RuntimeError("bmap %s is inconsistent: %d blocks of %d bytes "
                           "do not cover %d bytes"
                           % (bmap_path, blocks_cnt, block_size, image_size))

    ranges = []
    for m in re.finditer(rb"<Range([^>]*)>[ ]*([0-9-]+)[ ]*</Range>", raw):
        attrs, span = m.group(1), m.group(2)
        if b"-" in span:
            first, last = (int(x) for x in span.split(b"-"))
        else:
            first = last = int(span)
        chk = (re.search(chk_attr + b'="([0-9a-fA-F]+)"', attrs)
               if chk_attr else None)
        if chk_attr and not chk:
            raise RuntimeError("bmap %s range %d-%d has no checksum"
                               % (bmap_path, first, last))
        # strictly ascending, non-overlapping and inside the image: the
        # stream can only move forward, so anything else would write
        # stream bytes from the wrong offset
        prev_last = ranges[-1][1] if ranges else -1
        if not prev_last < first <= last < blocks_cnt:
            raise RuntimeError("bmap %s range %d-%d is out of order or "
                               "outside the %d-block image"
                               % (bmap_path, first, last, blocks_cnt))
        ranges.append((first, last, chk.group(1).decode().lower() if chk
                       else None))
    if not ranges:
        raise RuntimeError("bmap %s contains no ranges" % bmap_path)

    total = sum(min((last + 1) * block_size, image_size) - first * block_size
                for first, last, _ in ranges)
    LOG.info("bmap %s: writing %d bytes in %d ranges from %s",
             bmap_path, total, len(ranges), image_path)
    proc = subprocess.Popen(stream_cmd + [image_path], stdout=subprocess.PIPE)
    stream = proc.stdout
    consumed = 0  # bytes of the decompressed stream consumed so far
    try:
        with open(devnode, "wb", buffering=0) as out:
            for first, last, chksum in ranges:
                skip = first * block_size - consumed
                while skip > 0:
                    chunk = stream.read(min(skip, 1 << 20))
                    if not chunk:
                        raise RuntimeError("image stream ended early (skip)")
                    skip -= len(chunk)
                    consumed += len(chunk)
                # the device offset must jump to the range start: unmapped
                # stream regions correspond to target regions that stay
                # unspecified (not merely shifted)
                out.seek(first * block_size)
                want = (min((last + 1) * block_size, image_size)
                        - first * block_size)
                digest = hashlib.new(cs_type) if cs_type else None
                done = 0
                while done < want:
                    chunk = stream.read(min(want - done, 1 << 20))
                    if not chunk:
                        raise RuntimeError("image stream ended early (data)")
                    # unbuffered writes may be short: finish each chunk
                    view = memoryview(chunk)
                    while view:
                        view = view[out.write(view):]
                    if digest:
                        digest.update(chunk)
                    done += len(chunk)
                    consumed += len(chunk)
                if chksum and digest.hexdigest() != chksum:
                    raise RuntimeError(
                        "bmap range %d-%d checksum mismatch: image/bmap pair "
                        "does not match" % (first, last))
            # drain the tail and check the whole stream: a truncated image
            # must not pass the range checks by ending on a range boundary
            while True:
                chunk = stream.read(1 << 20)
                if not chunk:
                    break
                consumed += len(chunk)
            # surface write-back errors (a failing target) here, not as a
            # silently unbootable disk after reboot
            if not os.path.samefile(devnode, os.devnull):
                os.fsync(out.fileno())
    finally:
        stream.close()
        returncode = proc.wait()
    if returncode != 0:
        raise RuntimeError("%s failed with exit code %d"
                           % (" ".join(stream_cmd), returncode))
    if consumed != image_size:
        raise RuntimeError("image stream is %d bytes, bmap declares %d"
                           % (consumed, image_size))


'''


def fail(msg):
    sys.exit("bmap_verify: " + msg)


def verify(image, bmap, source_type):
    """Run the shipped writer against /dev/null."""
    import logging
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    ns = {"LOG": logging.getLogger("bmap_verify")}
    exec(HELPER, ns)
    cmd = ns["_bmap_stream_cmd"](source_type)
    if cmd is None:
        fail("cannot stream source type %s" % source_type)
    if ns["_bmap_for_image"](image) != bmap:
        fail("the installer would not find %s for %s" % (bmap, image))
    ns["_write_image_bmap"](image, bmap, os.devnull, cmd)
    print("bmap_verify: %s matches %s" % (image, bmap))


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--verify":
        verify(*sys.argv[2:])
    else:
        sys.exit(__doc__)
