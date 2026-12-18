# Writes test/use/corpus.txt: words, then random strings from each
# script's block (seed 779: built from the block's USE categories, bases
# most often, with ZWJ, ZWNJ, CGJ and U+25CC now and then; seed 7: any
# code points of the block). Run from this folder:
#     python3 -I corpus.py ../../src/ui/text/use_tables.zig > corpus.txt
import random, re, sys
tables = open(sys.argv[1]).read()
cat = {}
for lo, hi, c in re.findall(r'\.lo = 0x([0-9A-F]+), \.hi = 0x([0-9A-F]+), \.category = \.(\S+) \}', tables):
    for cp in range(int(lo, 16), int(hi, 16) + 1): cat[cp] = c
blocks = [('sinh', 0x0D80, 0x0DFF), ('tibt', 0x0F00, 0x0FFF), ('bali', 0x1B00, 0x1B7F), ('java', 0xA980, 0xA9DF),
          ('batk', 0x1BC0, 0x1BFF), ('cakm', 0x11100, 0x1114F), ('lana', 0x1A20, 0x1AAF), ('sund', 0x1B80, 0x1BBF),
          ('tirh', 0x11480, 0x114DF), ('shrd', 0x11180, 0x111DF), ('brah', 0x11000, 0x1107F), ('bugi', 0x1A00, 0x1A1F),
          ('cham', 0xAA00, 0xAA5F), ('lepc', 0x1C00, 0x1C4F), ('khoj', 0x11200, 0x1124F), ('modi', 0x11600, 0x1165F),
          ('takr', 0x11680, 0x116CF), ('limb', 0x1900, 0x194F), ('mtei', 0xABC0, 0xABFF), ('tavt', 0xAA80, 0xAADF),
          ('tale', 0x1950, 0x197F), ('saur', 0xA880, 0xA8DF)]
words = [('sinh', 'ශ්‍රී ලංකාව'), ('sinh', 'කෝ'), ('sinh', 'ක්‍ෂ'), ('sinh', 'ස්වර්ණ'), ('sinh', 'කො'), ('sinh', 'අා'),
         ('tibt', 'བོད་སྐད་'), ('tibt', 'སྒྲུབ'), ('tibt', 'ཧཱུྃ'), ('tibt', 'བསྒྲུབས'), ('tibt', 'ཀྵ'),
         ('bali', 'ᬆ'), ('bali', 'ᬓᬾᬢ'), ('java', 'ꦗꦮ'), ('java', 'ꦏꦿꦶ'), ('java', 'ꦂꦏ'),
         ('lana', 'ᨠ᩠ᨠ'), ('lana', 'ᨣᩤ᩠ᨶ'), ('brah', '\U00011013\U00011046\U00011013'), ('brah', '\U00011052\U0001107F\U00011053')]
for tag, text in words: print('%s\t%s' % (tag, text))
r = random.Random(779)
extra = [0x200C, 0x200D, 0x034F, 0x25CC]
for tag, lo, hi in blocks:
    by = {}
    for cp in range(lo, hi + 1):
        if cp in cat: by.setdefault(cat[cp], []).append(cp)
    kinds = sorted(by)
    for _ in range(25):
        s = []
        for _ in range(r.randint(1, 8)):
            x = r.random()
            if x < 0.35 and 'b' in by: s.append(r.choice(by['b']))
            elif x < 0.42: s.append(r.choice(extra))
            else: s.append(r.choice(by[r.choice(kinds)]))
        print('%s\t%s' % (tag, ''.join(map(chr, s))))
r = random.Random(7)
for tag, lo, hi in blocks:
    for _ in range(15):
        print('%s\t%s' % (tag, ''.join(chr(r.randint(lo, hi)) for _ in range(r.randint(1, 6)))))
