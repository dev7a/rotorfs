#!/usr/bin/env python3
"""Remove the metadata chunks from PNG files, in place.

    python3 script/strip_png_metadata.py FILE...

macOS's image writers (ImageIO, and so sips and NSBitmapImageRep) give every
PNG an eXIf chunk, and sips adds XMP in an iTXt chunk; neither changes how the
image looks. This keeps the chunks that make the pixels and say how they
display (KEEP) and drops every other ancillary chunk: eXIf, the text chunks
tEXt, zTXt and iTXt, tIME and the rest. Every kept chunk is copied byte for
byte, image data included, so the pixels can't change. A file with a damaged
chunk, a critical chunk this script doesn't know, or bytes after IEND stops
the script before it writes that file. Standard library only.

docs/design/render.sh runs it on every render, and site/README.md's recipe
for the site's icons ends with it.
"""
import pathlib
import struct
import sys
import zlib

SIGNATURE = b"\x89PNG\r\n\x1a\n"
# The critical chunks, then the ancillary ones that decide how the pixels
# display: transparency, color space, gamma and chromaticities, significant
# bits, HDR mastering and light levels, and pixel density.
KEEP = {b"IHDR", b"PLTE", b"IDAT", b"IEND",
        b"tRNS", b"cHRM", b"gAMA", b"iCCP", b"sRGB", b"cICP", b"sBIT", b"mDCV", b"cLLI", b"pHYs"}


def chunks(data):
    """Each chunk's type and its bytes, length and CRC included."""
    if not data.startswith(SIGNATURE):
        raise ValueError("not a PNG file")
    at = len(SIGNATURE)
    while at + 12 <= len(data):
        length, kind = struct.unpack(">I4s", data[at:at + 8])
        end = at + 12 + length
        if end > len(data) or struct.unpack(">I", data[end - 4:end])[0] != zlib.crc32(data[at + 4:end - 4]):
            raise ValueError(f"damaged {kind!r} chunk")
        yield kind, data[at:end]
        at = end
        if kind == b"IEND":
            if at != len(data):
                raise ValueError("bytes after IEND")
            return
    raise ValueError("no IEND chunk")


def strip(path):
    """Rewrites path without its metadata chunks; returns their types."""
    kept, removed = [SIGNATURE], []
    for kind, chunk in chunks(path.read_bytes()):
        if kind in KEEP:
            kept.append(chunk)
        elif kind[0] & 0x20:  # a lowercase first letter marks an ancillary chunk
            removed.append(kind.decode("ascii", "replace"))
        else:
            raise ValueError(f"unknown critical chunk {kind!r}")
    if removed:
        staged = path.with_name(path.name + ".stripping")
        staged.write_bytes(b"".join(kept))
        staged.replace(path)
    return removed


def main(arguments):
    if not arguments:
        print("usage: " + __doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    failed = False
    for argument in arguments:
        path = pathlib.Path(argument)
        try:
            removed = strip(path)
        except (OSError, ValueError) as error:
            print(f"{path}: {error}", file=sys.stderr)
            failed = True
            continue
        print(f"{path}: removed {', '.join(removed)}" if removed else f"{path}: no metadata")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
