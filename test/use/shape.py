# Writes expected.txt: each corpus line shaped by HarfBuzz (through
# GObject introspection: gir1.2-harfbuzz-0.0) with the font for its
# script. Run from this folder: python3 -I shape.py > expected.txt
import gi
gi.require_version('HarfBuzz', '0.0')
from gi.repository import HarfBuzz as hb
fonts = {'sinh': 'NotoSansSinhala', 'tibt': 'NotoSerifTibetan', 'bali': 'NotoSansBalinese', 'java': 'NotoSansJavanese',
         'batk': 'NotoSansBatak', 'cakm': 'NotoSansChakma', 'lana': 'NotoSansTaiTham', 'sund': 'NotoSansSundanese',
         'tirh': 'NotoSansTirhuta', 'shrd': 'NotoSansSharada', 'brah': 'NotoSansBrahmi', 'bugi': 'NotoSansBuginese',
         'cham': 'NotoSansCham', 'lepc': 'NotoSansLepcha', 'khoj': 'NotoSansKhojki', 'modi': 'NotoSansModi',
         'takr': 'NotoSansTakri', 'limb': 'NotoSansLimbu', 'mtei': 'NotoSansMeeteiMayek', 'tavt': 'NotoSansTaiViet',
         'tale': 'NotoSansTaiLe', 'saur': 'NotoSansSaurashtra'}
cache = {}
for line in open('corpus.txt', encoding='utf-8'):
    tag, text = line.rstrip('\n').split('\t')
    if tag not in cache:
        face = hb.face_create(hb.blob_create_from_file('%s-Regular.ttf' % fonts[tag]), 0)
        cache[tag] = hb.font_create(face)
    buf = hb.buffer_create()
    hb.buffer_add_utf8(buf, text.encode(), 0, -1)
    hb.buffer_guess_segment_properties(buf)
    hb.shape(cache[tag], buf, None)
    infos = hb.buffer_get_glyph_infos(buf)
    pos = hb.buffer_get_glyph_positions(buf)
    out = ' '.join('%d@%d+%d%+d%+d' % (i.codepoint, i.cluster, p.x_advance, p.x_offset, p.y_offset) for i, p in zip(infos, pos))
    print('%s\t%s\t%s' % (tag, text, out))
