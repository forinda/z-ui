"""Makes the ZIP fixtures (#979). Run here: python3 -I make_fixtures.py.

Python's zipfile writes them: stored and deflated entries, a ZIP64 archive
(force_zip64: the ZIP64 end records and extra fields), an archive with a
comment, and OPC interleaved pieces (a part split into [0].piece ...
[n].last.piece, as XPS packages may be).
"""
import zipfile

text = b"The quick brown fox jumps over the lazy dog.\n" * 40
with zipfile.ZipFile("plain.zip", "w") as z:
    z.writestr(zipfile.ZipInfo("stored.txt"), text, compress_type=zipfile.ZIP_STORED)
    z.writestr(zipfile.ZipInfo("dir/deflated.txt"), text, compress_type=zipfile.ZIP_DEFLATED)
    z.writestr(zipfile.ZipInfo("empty"), b"", compress_type=zipfile.ZIP_DEFLATED)
    z.comment = b"a comment at the end"
with zipfile.ZipFile("zip64.zip", "w", allowZip64=True) as z:
    with z.open(zipfile.ZipInfo("big.txt"), "w", force_zip64=True) as f:
        f.write(text)
with zipfile.ZipFile("pieces.zip", "w", compression=zipfile.ZIP_DEFLATED) as z:
    z.writestr("Documents/1/Pages/1.fpage/[0].piece", text[:700])
    z.writestr("Documents/1/Pages/1.fpage/[1].piece", text[700:1300])
    z.writestr("Documents/1/Pages/1.fpage/[2].last.piece", text[1300:])
open("text.txt", "wb").write(text)

# ZIP64 by hand (zipfile writes its end records only past 65,535 entries
# or 4 GiB): one stored entry whose directory sizes and offset are in a
# ZIP64 extra field, a ZIP64 end record and locator, a classic end record
# of 0xffff and 0xffffffff fields.
import struct, zlib
name = b"big.txt"
crc = zlib.crc32(text)
local = struct.pack("<IHHHHHIIIHH", 0x04034b50, 45, 0, 0, 0, 0, crc, len(text), len(text), len(name), 0) + name + text
extra = struct.pack("<HHQQQ", 1, 24, len(text), len(text), 0)
central = struct.pack("<IHHHHHHIIIHHHHHII", 0x02014b50, 45, 45, 0, 0, 0, 0, crc, 0xffffffff, 0xffffffff, len(name), len(extra), 0, 0, 0, 0, 0xffffffff) + name + extra
z64 = struct.pack("<IQHHIIQQQQ", 0x06064b50, 44, 45, 45, 0, 0, 1, 1, len(central), len(local))
loc = struct.pack("<IIQI", 0x07064b50, 0, len(local) + len(central), 1)
eocd = struct.pack("<IHHHHIIH", 0x06054b50, 0, 0, 0xffff, 0xffff, 0xffffffff, 0xffffffff, 0)
open("zip64.zip", "wb").write(local + central + z64 + loc + eocd)
