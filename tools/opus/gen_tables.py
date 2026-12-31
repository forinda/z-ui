"""C array initializers from the RFC 6716 reference source as Zig consts (zui's Opus tables)."""
import re, sys

TYPES = {"opus_uint8": "u8", "opus_int8": "i8", "opus_int16": "i16", "opus_uint16": "u16",
         "opus_int32": "i32", "opus_uint32": "u32", "opus_val16": "f32", "opus_val32": "f32",
         "unsigned char": "u8", "signed char": "i8", "short": "i16", "int": "i32", "float": "f32"}

def strip(src):
    src = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def parse_init(s, i):
    """A brace initializer at s[i] ('{'): nested lists of value strings; returns (value, next index)."""
    assert s[i] == "{"
    i += 1
    out, tok = [], ""
    while True:
        c = s[i]
        if c == "{":
            v, i = parse_init(s, i)
            out.append(v)
            continue
        if c in ",}":
            if tok.strip():
                out.append(tok.strip())
            tok = ""
            i += 1
            if c == "}":
                return out, i
            continue
        tok += c
        i += 1

def shape(v):
    if isinstance(v, list):
        return [len(v)] + (shape(v[0]) if v and isinstance(v[0], list) else [])
    return []

def emit(v, depth=0):
    if not v or not isinstance(v[0], list):
        vals = [fix(x) for x in v]
        lines, line = [], ""
        for x in vals:
            if len(line) + len(x) + 2 > 100:
                lines.append(line.rstrip())
                line = ""
            line += x + ", "
        lines.append(line.rstrip())
        return ".{\n" + "\n".join(lines) + "\n}"
    return ".{\n" + ",\n".join(emit(x, depth + 1) for x in v) + ",\n}"

DEFINES = {}

def load_defines(paths):
    """Simple numeric #defines from the headers beside the sources, for initializers that name them."""
    import glob, os
    for d in {os.path.dirname(p) for p in paths}:
        for h in glob.glob(os.path.join(d, "*.h")):
            for m in re.finditer(r"^#\s*define\s+(\w+)\s+(.+)$", strip(open(h).read()), flags=re.M):
                DEFINES.setdefault(m.group(1), m.group(2).strip())

def resolve(x, depth=0):
    """A value with its macros expanded and evaluated, if it's constant arithmetic."""
    for _ in range(8):
        y = re.sub(r"\b[A-Z_][A-Z0-9_]*\b", lambda m: "(" + DEFINES[m.group(0)] + ")" if m.group(0) in DEFINES else m.group(0), x)
        if y == x:
            break
        x = y
    if re.fullmatch(r"[0-9a-fA-Fx.eE+\-*/()<> ]+", x):
        v = eval(x.replace("/", "//"))
        return str(int(v)) if float(v).is_integer() else repr(v)
    return x

def fix(x):
    x = x.strip()
    if re.search(r"\b[A-Z_][A-Z0-9_]*\b", x) or re.search(r"\d\s*[-+*/]\s*\(?\d", x):
        x = resolve(x)
    x = re.sub(r"\b0x", "0x", x)
    x = re.sub(r"(\d)[uUlL]+\b", r"\1", x)
    x = re.sub(r"(\d+\.\d*(?:e-?\d+)?)f\b", r"\1", x)
    if re.fullmatch(r"-?[0-9a-fA-Fx.e-]+", x):
        return x
    raise SystemExit("not a number: " + x)

def main():
    want = set(sys.argv[2:]) if len(sys.argv) > 2 else None
    load_defines(sys.argv[1].split(","))
    for path in sys.argv[1].split(","):
        s = strip(open(path).read())
        for m in re.finditer(r"const\s+((?:unsigned |signed )?[a-z_0-9]+)\s+(silk_\w+|celt_\w+|\w+)\s*((?:\[[^\]]*\]\s*)+)=\s*", s):
            ty, name = m.group(1), m.group(2)
            if ty not in TYPES or (want and name not in want):
                continue
            v, _ = parse_init(s, m.end())
            dims = "".join("[%d]" % d for d in shape(v))
            zname = name[5:] if name.startswith("silk_") else name
            print("pub const %s: %s%s = %s;\n" % (zname, dims, TYPES[ty], emit(v)))

main()
