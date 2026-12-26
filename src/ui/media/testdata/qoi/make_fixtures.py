# Writes the QOI fixtures and Pillow's decode of each as PNG (the
# expected pixels). Run here: python3 -I make_fixtures.py
from PIL import Image
w, h = 23, 11
rgba = Image.new('RGBA', (w, h))
for y in range(h):
    for x in range(w):
        # runs, small diffs, luma steps, an index revisit and alpha
        rgba.putpixel((x, y), (min(255, x * 11), min(255, y * 23), (x * y) % 256, 255 if x < 12 else 40 + y * 10))
rgba.save('rgba.qoi')
Image.open('rgba.qoi').save('rgba.png')
rgb = rgba.convert('RGB')
rgb.save('rgb.qoi')
Image.open('rgb.qoi').save('rgb.png')
