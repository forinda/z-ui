# The focus example's sounds (examples/focus.zig), made here rather than recorded, so they're ours to ship (MIT):
#   rain.wav  - 2 s of soft filtered noise that loops without a click (its two ends cross-faded), 16 kHz mono 16-bit
#   chime.wav - a 1.2 s two-tone bell (A5 then E6) with a soft decay, 16 kHz mono 16-bit
# Run: python3 -I tools/sounds/make_sounds.py  (writes examples/sounds/; seeded, so the same bytes each time)
import math, os, random, struct

RATE = 16000
HERE = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'examples', 'sounds')

def write(name, samples):
    data = b''.join(struct.pack('<h', max(-32768, min(32767, int(round(s * 32767))))) for s in samples)
    fmt = struct.pack('<HHIIHH', 1, 1, RATE, RATE * 2, 2, 16)
    body = b'WAVE' + b'fmt ' + struct.pack('<I', len(fmt)) + fmt + b'data' + struct.pack('<I', len(data)) + data
    with open(os.path.join(HERE, name), 'wb') as f:
        f.write(b'RIFF' + struct.pack('<I', len(body)) + body)

def rain():
    rng = random.Random(1006)
    n = RATE * 2
    fade = RATE // 4
    raw = [rng.uniform(-1, 1) for _ in range(n + fade)]
    # Two one-pole low-passes: a soft hiss, more rain than static.
    out, a, b = [], 0.0, 0.0
    for x in raw:
        a += 0.18 * (x - a)
        b += 0.35 * (a - b)
        out.append(b)
    # The tail cross-faded into the head: the loop's seam is smooth.
    loop = out[:n]
    for i in range(fade):
        t = i / fade
        loop[i] = out[n + i] * (1 - t) + out[i] * t
    peak = max(abs(s) for s in loop)
    return [s / peak * 0.35 for s in loop]

def chime():
    n = int(RATE * 1.2)
    out = []
    for i in range(n):
        t = i / RATE
        s = 0.0
        for start, f in ((0.0, 880.0), (0.18, 1318.5)):
            if t >= start:
                u = t - start
                env = math.exp(-u * 3.2) * min(1.0, u * 200)
                s += env * (math.sin(2 * math.pi * f * u) + 0.3 * math.sin(2 * math.pi * f * 2.01 * u))
        out.append(s * 0.3)
    return out

write('rain.wav', rain())
write('chime.wav', chime())
