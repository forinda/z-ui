# Writes the APNG fixtures and Pillow's composited frames of each as PNG
# (<name>_<n>.png, the frames expected). Run here: python3 -I make_fixtures.py
from PIL import Image, ImageDraw

W, H = 12, 8

def frame(i, translucent=False):
    im = Image.new('RGBA', (W, H), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    a = 128 if translucent else 255
    d.rectangle([i * 3, 1, i * 3 + 4, 5], fill=(40 * i + 50, 200 - 30 * i, 90, a))
    d.point((W - 1, H - 1), fill=(255, 255, 0, 255))
    return im

def write(name, frames, pillow_frames=True, **kw):
    frames[0].save(name + '.png', save_all=True, append_images=frames[1:], **kw)
    if not pillow_frames:
        return
    im = Image.open(name + '.png')
    for n in range(im.n_frames):
        im.seek(n)
        im.convert('RGBA').save(f'{name}_{n}.png')

# Disposal none, background and previous; blend source and over.
write('dispose', [frame(i) for i in range(4)], duration=[100, 50, 0, 200], loop=3,
      disposal=[0, 1, 2, 0], blend=[0, 1, 1, 0])
# Translucent frames blended over each other, forever. Pillow's reader
# blends translucent frames wrong; their frames are ffmpeg's, by the spec:
#   ffmpeg -i over.png -fps_mode passthrough -frames:v 3 -pix_fmt rgba f%d.png
# (f1, f2, f3 renamed over_0, over_1, over_2).
write('over', [frame(i, True) for i in range(3)], pillow_frames=False, duration=40, loop=0, disposal=0, blend=1)
# A default image that isn't a frame of the animation.
write('hidden', [Image.new('RGBA', (W, H), (9, 9, 9, 255))] + [frame(i) for i in range(2)],
      duration=100, default_image=True)
