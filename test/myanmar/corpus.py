# Writes test/myanmar/corpus.txt: words, then random strings from the
# Myanmar block (seed 824: built from its shaping categories, bases most
# often, with ZWJ, ZWNJ, U+25CC and variation selectors now and then;
# seed 9: any code points of the block). Run from this folder:
#     python3 -I corpus.py ../../src/ui/text/indic_tables.zig > corpus.txt
import random, re, sys
tables = open(sys.argv[1]).read()
cat = {}
for lo, hi, c in re.findall(r'\.lo = 0x([0-9A-F]+), \.hi = 0x([0-9A-F]+), \.category = \.(\S+),', tables):
    for cp in range(int(lo, 16), int(hi, 16) + 1): cat[cp] = c
lo, hi = 0x1000, 0x109F
words = ['မြန်မာ', 'မင်္ဂလာပါ', 'ကျေးဇူးတင်ပါတယ်', 'နေကောင်းလား', 'ဘာသာ', 'စာ', 'ကြွ', 'ကျွန်ုပ်', 'သင်္ချိုင်း',
         'ဦး', 'ဥ\u102E', 'ပြော်', 'ကော်', 'ချို့', 'ရှိ', 'လှ', 'ငွေ', 'မြို့', 'ဗုဒ္ဓ', 'တက္ကသိုလ်', 'ေက', 'ကေ\uFE00',
         'က\u200Cု', 'က\u200Dေ', 'ကြေ', 'ဿ', 'ႁႂ', 'ၵႃႈ', 'ုက']
for text in words: print('mymr\t%s' % text)
r = random.Random(824)
extra = [0x200C, 0x200D, 0x25CC, 0xFE00]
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
        elif x < 0.52: s.append(r.choice([0x1039, 0x103A]))
        else: s.append(r.choice(by[r.choice(kinds)]))
    print('mymr\t%s' % ''.join(map(chr, s)))
r = random.Random(9)
for _ in range(60):
    print('mymr\t%s' % ''.join(chr(r.randint(lo, hi)) for _ in range(r.randint(1, 6))))
