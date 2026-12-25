# Writes expected.txt: each corpus line shaped top to bottom by
# HarfBuzz (through GObject introspection: gir1.2-harfbuzz-0.0) in the
# subset font: glyph@cluster+y advance+x offset+y offset per glyph, in
# font units (HarfBuzz's y goes up). Run from this folder:
# python3 -I shape.py > expected.txt
import gi
gi.require_version('HarfBuzz', '0.0')
from gi.repository import HarfBuzz as hb
font = hb.font_create(hb.face_create(hb.blob_create_from_file('NotoSansCJKjp-Subset.otf'), 0))
for line in open('corpus.txt', encoding='utf-8'):
    text = line.rstrip('\n')
    buf = hb.buffer_create()
    hb.buffer_add_utf8(buf, text.encode(), 0, -1)
    hb.buffer_guess_segment_properties(buf)
    hb.buffer_set_direction(buf, hb.direction_t.TTB)
    hb.shape(font, buf, None)
    infos = hb.buffer_get_glyph_infos(buf)
    pos = hb.buffer_get_glyph_positions(buf)
    print('%s\t%s' % (text, ' '.join('%d@%d%+d%+d%+d' % (i.codepoint, i.cluster, p.y_advance, p.x_offset, p.y_offset) for i, p in zip(infos, pos))))
