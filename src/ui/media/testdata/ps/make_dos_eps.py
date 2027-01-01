# A DOS EPS (EPSF 3.0, Adobe TN 5002, section "Preview: DOS EPS binary file header"):
# the 30-byte header, then the PostScript, then a TIFF preview. Usage: make_dos_eps.py ps tiff out
import struct, sys
ps = open(sys.argv[1], 'rb').read()
tiff = open(sys.argv[2], 'rb').read()
head = 30
hdr = struct.pack('<4sIIIIIIH', b'\xc5\xd0\xd3\xc6', head, len(ps), 0, 0, head + len(ps), len(tiff), 0xffff)
open(sys.argv[3], 'wb').write(hdr + ps + tiff)
