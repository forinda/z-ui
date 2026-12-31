#!/bin/sh
# PostScript and EPS fixtures for zui.media.ps (#978), made with Ghostscript 10.06 (gs, ps2epsi);
# the *.ref.png are its renders, for checking by hand and the tests' tolerance.
set -e
gs -q -dSAFER -dBATCH -dNOPAUSE -dEPSCrop -r72 -dGraphicsAlphaBits=4 -sDEVICE=png16m -o shapes.ref.png shapes.eps
# An EPSI: an 8-bit preview in comments (ps2epsi), and a DOS EPS with a TIFF preview at 36 dpi.
ps2epsi shapes.eps shapes.epsi
gs -q -dSAFER -dBATCH -dNOPAUSE -dEPSCrop -r36 -sDEVICE=tiff24nc -sCompression=none -o prev.tif shapes.eps
python3 make_dos_eps.py shapes.eps prev.tif dos.eps && rm prev.tif
