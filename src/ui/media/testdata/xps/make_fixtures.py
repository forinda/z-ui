"""Makes the XPS fixtures (#979). Run here: python3 -I make_fixtures.py.

An XPS writer of its own (XPS 1.0 and OpenXPS, ECMA-388) puts packages
together with Python's zipfile; the font is a TrueType font written here
(three glyphs: H a box, i two boxes, .notdef), also kept obfuscated as an
.odttf part (§ 9.1.7.3: its first 32 bytes XORed with the GUID in its
name). Images are written by Pillow. No XPS renderer is installed, so the
tests check what each page draws (paths, colours, places) and the pixels
the software renderer makes of it at points worked out by hand.
"""
import io, struct, zipfile
from PIL import Image

XPS = "http://schemas.microsoft.com/xps/2005/06"
OXPS = "http://schemas.openxps.org/oxps/v1.0"

def font():
    """A TrueType font: 1000 units an em; glyph 1 'H' a 600-wide box, 2 'i' two boxes."""
    def boxes(rects):
        ends, xs, ys = [], [], []
        for (x0, y0, x1, y1) in rects:
            for (x, y) in ((x0, y0), (x0, y1), (x1, y1), (x1, y0)):
                xs.append(x); ys.append(y)
            ends.append(len(xs) - 1)
        g = struct.pack(">hhhhh", len(rects), min(xs), min(ys), max(xs), max(ys))
        g += b"".join(struct.pack(">H", e) for e in ends) + struct.pack(">H", 0)
        g += bytes([1]) * len(xs)  # on-curve, word coordinates
        px = 0
        for x in xs: g += struct.pack(">h", x - px); px = x
        py = 0
        for y in ys: g += struct.pack(">h", y - py); py = y
        return g + b"\0" * (len(g) % 2)
    glyphs = [b"", boxes([(50, 0, 550, 700)]), boxes([(100, 0, 200, 500), (100, 600, 200, 700)])]
    glyf, loca = b"", []
    for g in glyphs: loca.append(len(glyf)); glyf += g
    loca.append(len(glyf))
    advances = [500, 600, 300]
    tables = {
        b"head": struct.pack(">IIIIHHQQhhhhHHhhh", 0x10000, 0x10000, 0, 0x5F0F3CF5, 0, 1000, 0, 0, 0, 0, 600, 700, 0, 8, 2, 1, 0),
        b"hhea": struct.pack(">IhhhHhhhhhhhhhhhH", 0x10000, 800, -200, 0, 600, 0, 0, 600, 1, 0, 0, 0, 0, 0, 0, 0, 3),
        b"maxp": struct.pack(">IHHHHHHHHHHHHHH", 0x10000, 3, 8, 2, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0),
        b"hmtx": b"".join(struct.pack(">Hh", a, 0) for a in advances),
        b"loca": b"".join(struct.pack(">I", o) for o in loca),
        b"glyf": glyf,
        b"post": struct.pack(">IIhhIIIII", 0x30000, 0, -100, 50, 0, 0, 0, 0, 0),
    }
    # cmap format 4: H (72) to 1, i (105) to 2.
    segs = [(72, 72, 1), (105, 105, 2), (0xFFFF, 0xFFFF, 0)]
    n = len(segs)
    sub = struct.pack(">HHHHHHH", 4, 16 + 8 * n, 0, 2 * n, 2, 1, 2 * n - 4)
    sub += b"".join(struct.pack(">H", e) for _, e, _ in segs) + b"\0\0"
    sub += b"".join(struct.pack(">H", s) for s, _, _ in segs)
    sub += b"".join(struct.pack(">h", (g - s) if g else 1) for s, _, g in segs)
    sub += b"\0\0" * n
    tables[b"cmap"] = struct.pack(">HHHHI", 0, 1, 3, 1, 12) + sub
    tags = sorted(tables)
    out = struct.pack(">IHHHH", 0x10000, len(tags), 64, 2, 0)
    at = 12 + 16 * len(tags)
    body = b""
    for t in tags:
        d = tables[t]
        out += t + struct.pack(">III", 0, at + len(body), len(d))
        body += d + b"\0" * (-len(d) % 4)
    return out + body

GUID = "0B1C2D3E-4F50-6172-8394-A5B6C7D8E9F0"

def obfuscate(data, guid):
    hexes = guid.replace("-", "")
    key = [int(hexes[2 * (15 - k):2 * (15 - k) + 2], 16) for k in range(16)]
    return bytes(b ^ key[i % 16] if i < 32 else b for i, b in enumerate(data))

def package(name, pages, parts=(), ns=XPS, docs=None):
    """pages: (width, height, markup); parts: (name, bytes); docs: lists of page indexes per document."""
    rel_type = (ns + "/fixedrepresentation") if ns == OXPS else "http://schemas.microsoft.com/xps/2005/06/fixedrepresentation"
    docs = docs or [list(range(len(pages)))]
    with zipfile.ZipFile(name, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr("[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="fdseq" ContentType="application/vnd.ms-package.xps-fixeddocumentsequence+xml"/>'
            '<Default Extension="fdoc" ContentType="application/vnd.ms-package.xps-fixeddocument+xml"/>'
            '<Default Extension="fpage" ContentType="application/vnd.ms-package.xps-fixedpage+xml"/></Types>')
        z.writestr("_rels/.rels", '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            f'<Relationship Id="R0" Type="{rel_type}" Target="/FixedDocSeq.fdseq"/></Relationships>')
        z.writestr("FixedDocSeq.fdseq", f'<FixedDocumentSequence xmlns="{ns}">' +
            "".join(f'<DocumentReference Source="/Documents/{d + 1}/FixedDoc.fdoc"/>' for d in range(len(docs))) + "</FixedDocumentSequence>")
        for d, ids in enumerate(docs):
            z.writestr(f"Documents/{d + 1}/FixedDoc.fdoc", f'<FixedDocument xmlns="{ns}">' +
                "".join(f'<PageContent Source="Pages/{i + 1}.fpage" Width="{pages[i][0]}" Height="{pages[i][1]}"/>' for i in ids) + "</FixedDocument>")
            for i in ids:
                w, h, markup = pages[i]
                z.writestr(f"Documents/{d + 1}/Pages/{i + 1}.fpage", f'<FixedPage xmlns="{ns}" xmlns:x="http://schemas.microsoft.com/xps/2005/06/resourcedictionary-key" Width="{w}" Height="{h}" xml:lang="en">{markup}</FixedPage>')
        for n, data in parts:
            z.writestr(n.lstrip("/"), data)

def png(im):
    b = io.BytesIO(); im.save(b, "PNG"); return b.getvalue()

# Shapes: a red box, a stroked blue line, a translucent green box moved by a
# canvas, a clip, a gradient, a resource dictionary's brush, PathGeometry.
shapes = (
    '<Path Data="M 10,10 L 60,10 60,40 10,40 Z" Fill="#FFFF0000"/>'
    '<Path Data="M 10,60 L 90,60" Stroke="#FF0000FF" StrokeThickness="4"/>'
    '<Canvas RenderTransform="1,0,0,1,100,0" Opacity="0.5"><Path Data="M 0,10 H 40 V 40 H 0 Z" Fill="#FF00FF00"/></Canvas>'
    '<Canvas Clip="M 150,0 L 175,0 175,100 150,100 Z"><Path Data="M 150,10 h 40 v 30 h -40 z" Fill="#FF000000"/></Canvas>'
    '<FixedPage.Resources><ResourceDictionary><SolidColorBrush x:Key="Teal" Color="#FF008080"/></ResourceDictionary></FixedPage.Resources>'
    '<Path Data="F1 M 10,70 L 30,70 30,90 10,90 Z" Fill="{StaticResource Teal}"/>'
    '<Path><Path.Fill><LinearGradientBrush MappingMode="Absolute" StartPoint="100,60" EndPoint="180,60">'
    '<LinearGradientBrush.GradientStops><GradientStop Color="#FF000000" Offset="0"/><GradientStop Color="#FFFFFFFF" Offset="1"/></LinearGradientBrush.GradientStops>'
    '</LinearGradientBrush></Path.Fill><Path.Data><PathGeometry><PathFigure StartPoint="100,50" IsClosed="true">'
    '<PolyLineSegment Points="180,50 180,90 100,90"/></PathFigure></PathGeometry></Path.Data></Path>'
)
package("shapes.xps", [(200, 100, shapes)])

# Text: the same font plain and obfuscated, advances from the font and from
# Indices, an escaped UnicodeString.
ttf = font()
text = (
    '<Glyphs FontUri="/Resources/Fonts/font.ttf" FontRenderingEmSize="20" OriginX="10" OriginY="30" UnicodeString="HiH" Fill="#FF000000"/>'
    f'<Glyphs FontUri="/Resources/Fonts/{GUID}.odttf" FontRenderingEmSize="40" OriginX="10" OriginY="80" UnicodeString="{{}}iH" Indices=";,100" Fill="#FF0000FF"/>'
)
package("text.xps", [(200, 100, text)], parts=[("/Resources/Fonts/font.ttf", ttf), (f"/Resources/Fonts/{GUID}.odttf", obfuscate(ttf, GUID))])

# An image: a 4 x 2 PNG on a box, its viewbox the whole image.
im = Image.new("RGB", (4, 2), (255, 0, 0))
for x in range(2, 4):
    for y in range(2): im.putpixel((x, y), (0, 0, 255))
image = ('<Path Data="M 20,20 L 100,20 100,60 20,60 Z"><Path.Fill><ImageBrush ImageSource="/Resources/Images/a.png" Viewbox="0,0,4,2" ViewboxUnits="Absolute" '
    'Viewport="20,20,80,40" ViewportUnits="Absolute" TileMode="None"/></Path.Fill></Path>')
package("image.xps", [(120, 80, image)], parts=[("/Resources/Images/a.png", png(im))])

# Two documents of OpenXPS, two pages and one.
page = lambda c: (50, 50, f'<Path Data="M 0,0 L 50,0 50,50 0,50 Z" Fill="{c}"/>')
package("oxps.oxps", [page("#FFFF0000"), page("#FF00FF00"), page("#FF0000FF")], ns=OXPS, docs=[[0, 1], [2]])

# Hostile: the sequence naming itself as a document.
with zipfile.ZipFile("cycle.xps", "w") as z:
    z.writestr("_rels/.rels", '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="R0" Type="http://schemas.microsoft.com/xps/2005/06/fixedrepresentation" Target="/FixedDocSeq.fdseq"/></Relationships>')
    z.writestr("FixedDocSeq.fdseq", f'<FixedDocumentSequence xmlns="{XPS}"><DocumentReference Source="/FixedDocSeq.fdseq"/></FixedDocumentSequence>')
