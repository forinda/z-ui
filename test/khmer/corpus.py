# Writes test/khmer/corpus.txt: words, then random strings from the
# Khmer block (seed 823: built from its shaping categories, bases most
# often, with ZWJ, ZWNJ and U+25CC now and then; seed 8: any code points
# of the block). Run from this folder:
#     python3 -I corpus.py ../../src/ui/text/indic_tables.zig > corpus.txt
import random, re, sys
tables = open(sys.argv[1]).read()
cat = {}
for lo, hi, c in re.findall(r'\.lo = 0x([0-9A-F]+), \.hi = 0x([0-9A-F]+), \.category = \.(\S+),', tables):
    for cp in range(int(lo, 16), int(hi, 16) + 1): cat[cp] = c
lo, hi = 0x1780, 0x17FF
words = ['ខ្មែរ', 'ភាសា', 'ស្ត្រី', 'ព្រះ', 'ក្រុង', 'សួស្តី', 'អរគុណ', 'ឆ្នាំ', 'ប៉ុន្តែ', 'កើត', 'ចៀន', 'ឿ', 'កោះ',
         'កៅ', 'ង្ក្រ', 'ង្រ្ក', 'ញ៉ូ', 'ម៉ោង', 'ស្រ្តី', 'ប្រទេស', 'ក៏', 'ប៊ី', 'ាក', 'ក\u200Cុ', 'ក\u200D៉', 'ក្\u200Dក', '៘']
for text in words: print('khmr\t%s' % text)
r = random.Random(823)
extra = [0x200C, 0x200D, 0x25CC]
by = {}
for cp in range(lo, hi + 1):
    if cp in cat: by.setdefault(cat[cp], []).append(cp)
kinds = sorted(by)
for _ in range(120):
    s = []
    for _ in range(r.randint(1, 9)):
        x = r.random()
        if x < 0.35: s.append(r.choice(by['c'] + by['ra'] + by['v']))
        elif x < 0.42: s.append(r.choice(extra))
        elif x < 0.55: s.append(0x17D2)
        else: s.append(r.choice(by[r.choice(kinds)]))
    print('khmr\t%s' % ''.join(map(chr, s)))
r = random.Random(8)
for _ in range(60):
    print('khmr\t%s' % ''.join(chr(r.randint(lo, hi)) for _ in range(r.randint(1, 6))))
