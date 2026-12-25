# Writes corpus.txt: Japanese, Chinese and Korean text for vertical
# lines, then strings made at random (random.seed(796)) from kana,
# CJK punctuation, fullwidth forms, Han and Hangul. Only what HarfBuzz
# and zui both draw upright is kept: Vertical_Orientation U or Tu, or
# Tr where the font has a vertical form (the rest zui turns sideways,
# which HarfBuzz leaves to the layout above it). Run from this folder:
# python3 -I corpus.py <VerticalOrientation.txt> <NotoSansCJK-Regular.ttc>
import random, sys, gi
gi.require_version('HarfBuzz', '0.0')
from gi.repository import HarfBuzz as hb
vo = {}
for line in open(sys.argv[1], encoding='utf-8'):
    line = line.split('#')[0].strip()
    if not line: continue
    cps, v = [x.strip() for x in line.split(';')]
    lo, _, hi = cps.partition('..')
    for c in range(int(lo, 16), int(hi or lo, 16) + 1): vo[c] = v
font = hb.font_create(hb.face_create(hb.blob_create_from_file(sys.argv[2]), 0))
def glyph(ch, vertical):
    buf = hb.buffer_create()
    hb.buffer_add_utf8(buf, ch.encode(), 0, -1)
    hb.buffer_guess_segment_properties(buf)
    if vertical: hb.buffer_set_direction(buf, hb.direction_t.TTB)
    hb.shape(font, buf, [])
    return [i.codepoint for i in hb.buffer_get_glyph_infos(buf)]
# A vertical form: the glyph differs from the horizontal line's (`vert`).
def upright(ch):
    v = vo.get(ord(ch), 'R')
    if v in ('U', 'Tu'): return True
    return v == 'Tr' and glyph(ch, True) != glyph(ch, False)
words = ['縦書きのテキスト。', '「日本語」ー漢字、かなカナ！？', '（括弧）〜…', '東京は日本の首都です。',
         '中文竖排文字，标点符号。', '한국어 세로쓰기', '『二重鉤括弧』と〔亀甲括弧〕', 'ラーメン、コーヒー、ケーキ。',
         '春夏秋冬', '一二三四五六七八九十', '〈山括弧〉《二重山括弧》【隅付き括弧】', 'ぁぃぅぇぉっゃゅょゎ',
         'ァィゥェォッャュョヮヵヶ', '＝＋－×÷％＆＃＠', '：；，．！？', '〒〓〆〇々']
pool = [chr(c) for c in list(range(0x3041, 0x3097)) + list(range(0x30a1, 0x30fb)) + [0x30fc, 0x3001, 0x3002]
        + list(range(0x3008, 0x3012)) + list(range(0x3014, 0x301c)) + list(range(0xff01, 0xff20))
        + list(range(0x4e00, 0x4e00 + 120)) + list(range(0xac00, 0xac00 + 40))]
random.seed(796)
for _ in range(60): words.append(''.join(random.choice(pool) for _ in range(random.randint(1, 12))))
with open('corpus.txt', 'w', encoding='utf-8') as out:
    for w in words:
        kept = ''.join(ch for ch in w if upright(ch))
        if kept: out.write(kept + '\n')
