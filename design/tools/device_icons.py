"""Device icons: a phone or a monitor with the logo of the platform it runs.

python device_icons.py           build the sheet on the FigCraft page "Device icons"
                                 and write app/lib/ui/device_icons.g.dart
python device_icons.py dart      only write the Dart file
python device_icons.py shot      render the sheet to out/device-icons.png

One geometry feeds both: every icon is a list of layers on a 24 px grid,
("stroke", d) for the device outline, ("fill", d) for the logo and ("cut", d) for
holes punched into the logo. Paths use only absolute M, L, C and Z, so the app's
parser stays tiny. Logos are drawn on a 100 px box and fitted into the screen.

The logos are simplified, monochrome marks of the platforms, used only to tell
devices apart.
"""
import json
import math
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DART = os.path.join(HERE, "..", "..", "app", "lib", "ui", "device_icons.g.dart")
PAGE = "Device icons"
STROKE = 1.6

# ---------------------------------------------------------------- path helpers
# A path is a list of commands: ("M", x, y), ("L", x, y), ("C", x1, y1, x2, y2, x, y), ("Z",)


def poly(pts):
    p = [("M", *pts[0])] + [("L", *q) for q in pts[1:]]
    return p + [("Z",)]


def rect(x0, y0, x1, y1):
    return poly([(x0, y0), (x1, y0), (x1, y1), (x0, y1)])


def ellipse(cx, cy, rx, ry):
    kx, ky = 0.5523 * rx, 0.5523 * ry
    return [("M", cx - rx, cy),
            ("C", cx - rx, cy - ky, cx - kx, cy - ry, cx, cy - ry),
            ("C", cx + kx, cy - ry, cx + rx, cy - ky, cx + rx, cy),
            ("C", cx + rx, cy + ky, cx + kx, cy + ry, cx, cy + ry),
            ("C", cx - kx, cy + ry, cx - rx, cy + ky, cx - rx, cy), ("Z",)]


def circle(cx, cy, r):
    return ellipse(cx, cy, r, r)


def rrect(x0, y0, x1, y1, r):
    k = 0.5523 * r
    return [("M", x0 + r, y0), ("L", x1 - r, y0), ("C", x1 - r + k, y0, x1, y0 + r - k, x1, y0 + r),
            ("L", x1, y1 - r), ("C", x1, y1 - r + k, x1 - r + k, y1, x1 - r, y1),
            ("L", x0 + r, y1), ("C", x0 + r - k, y1, x0, y1 - r + k, x0, y1 - r),
            ("L", x0, y0 + r), ("C", x0, y0 + r - k, x0 + r - k, y0, x0 + r, y0), ("Z",)]


def arc_pts(cx, cy, r, a0, a1, n=None):
    """Points on a circle; angles in degrees, 0 = right, 90 = down (screen y)."""
    n = n or max(4, int(abs(a1 - a0) / 6))
    return [(cx + r * math.cos(math.radians(a0 + (a1 - a0) * i / n)),
             cy + r * math.sin(math.radians(a0 + (a1 - a0) * i / n))) for i in range(n + 1)]


def band(cx, cy, r0, r1, a0, a1):
    """Part of a ring between radii r0 < r1 and angles a0 → a1."""
    return poly(arc_pts(cx, cy, r1, a0, a1) + arc_pts(cx, cy, r0, a1, a0))


def thick(pts, w, w_end=None):
    """A polyline drawn with width w (tapering to w_end), as a filled outline."""
    w_end = w if w_end is None else w_end
    n = len(pts)
    left, right = [], []
    for i, (x, y) in enumerate(pts):
        a = pts[max(i - 1, 0)]
        b = pts[min(i + 1, n - 1)]
        dx, dy = b[0] - a[0], b[1] - a[1]
        d = math.hypot(dx, dy) or 1
        h = (w + (w_end - w) * i / max(n - 1, 1)) / 2
        left.append((x - dy / d * h, y + dx / d * h))
        right.append((x + dy / d * h, y - dx / d * h))
    return poly(left + right[::-1])


def points(paths):
    for p in paths:
        for c in p:
            for i in range(1, len(c), 2):
                yield c[i], c[i + 1]


def transform(paths, k, ox, oy):
    return [[(c[0], *[(v * k + (ox if i % 2 == 0 else oy)) for i, v in enumerate(c[1:])])
             for c in p] for p in paths]


def d_of(paths):
    out = []
    for p in paths:
        for c in p:
            out.append(c[0] + (" ".join(f"{v:.2f}".rstrip("0").rstrip(".") for v in c[1:])
                               if len(c) > 1 else ""))
    return " ".join(out)


# ---------------------------------------------------------------- logos (100 px box)
# Each logo: list of ("fill" | "cut", [paths]); cuts are applied after all fills.

def apple():
    body = [("M", 50, 31), ("C", 44, 27, 38, 26, 32, 27), ("C", 20, 29, 13, 40, 13, 54),
            ("C", 13, 70, 22, 88, 33, 92), ("C", 39, 94, 44, 90, 50, 90),
            ("C", 56, 90, 61, 94, 67, 92), ("C", 75, 89, 82, 78, 86, 68),
            ("C", 77, 64, 72, 56, 72, 47), ("C", 72, 40, 76, 34, 81, 31),
            ("C", 76, 26, 69, 25, 63, 26), ("C", 58, 27, 54, 29, 50, 31), ("Z",)]
    leaf = [("M", 50, 24), ("C", 50, 15, 56, 8, 65, 6), ("C", 66, 15, 59, 23, 50, 24), ("Z",)]
    return [("fill", [body, leaf])]


def android():
    head = [("M", 12, 76), ("C", 12, 52, 29, 34, 50, 34), ("C", 71, 34, 88, 52, 88, 76), ("Z",)]
    ant = [thick([(32, 42), (22, 22)], 5), thick([(68, 42), (78, 22)], 5),
           circle(22, 22, 2.5), circle(78, 22, 2.5)]
    return [("fill", [head] + ant), ("cut", [circle(33, 58, 5.5), circle(67, 58, 5.5)])]


def windows():
    g = 5
    return [("fill", [rect(8, 8, 50 - g / 2, 50 - g / 2), rect(50 + g / 2, 8, 92, 50 - g / 2),
                      rect(8, 50 + g / 2, 50 - g / 2, 92), rect(50 + g / 2, 50 + g / 2, 92, 92)])]


def tux():
    body = [("M", 50, 6), ("C", 36, 6, 31, 18, 31, 32), ("C", 31, 43, 27, 50, 21, 59),
            ("C", 14, 69, 14, 82, 24, 88), ("L", 76, 88), ("C", 86, 82, 86, 69, 79, 59),
            ("C", 73, 50, 69, 43, 69, 32), ("C", 69, 18, 64, 6, 50, 6), ("Z",)]
    feet = [ellipse(31, 89, 15, 6.5), ellipse(69, 89, 15, 6.5)]
    beak = [("M", 42, 36), ("C", 46, 33, 54, 33, 58, 36), ("C", 55, 41, 45, 41, 42, 36), ("Z",)]
    return [("fill", [body] + feet),
            ("cut", [ellipse(50, 66, 15, 19), circle(43.5, 26, 4), circle(56.5, 26, 4), beak])]


def steamos():
    return [("fill", [circle(60, 50, 19), band(60, 50, 29, 39, 95, 265)])]


def ubuntu():
    fills = [band(50, 50, 21, 32, 0, 360)]
    cuts = []
    for a in (180, 300, 60):
        x, y = 50 + 41 * math.cos(math.radians(a)), 50 + 41 * math.sin(math.radians(a))
        fills.append(circle(x, y, 9.5))
        cuts.append(band(x, y, 12, 16, 0, 360))  # clearance around the head
        # the gap in the ring at each head
        cuts.append(thick([(50 + 17 * math.cos(math.radians(a)), 50 + 17 * math.sin(math.radians(a))),
                           (50 + 33 * math.cos(math.radians(a)), 50 + 33 * math.sin(math.radians(a)))], 6))
    return [("fill", fills), ("cut", cuts)]


def arch():
    p = [("M", 50, 4), ("C", 46, 14, 43, 21, 38, 31), ("C", 42, 35, 47, 38, 53, 41),
         ("C", 45, 38, 39, 36, 35, 37), ("C", 27, 54, 18, 72, 6, 94),
         ("C", 21, 85, 33, 79, 44, 76), ("C", 42, 71, 41, 66, 42, 62),
         ("C", 44, 55, 48, 51, 54, 51), ("C", 60, 51, 63, 57, 62, 63),
         ("C", 62, 68, 61, 72, 59, 76), ("C", 70, 79, 81, 85, 94, 94),
         ("C", 90, 86, 86, 79, 81, 72), ("C", 76, 68, 72, 65, 66, 62),
         ("C", 71, 63, 75, 65, 78, 67), ("C", 69, 50, 60, 30, 50, 4), ("Z",)]
    return [("fill", [p])]


def omarchy():
    # traced from omarchy.org/brand/omarchy-logo.png on a 15 x 15 grid (40 px cells of
    # 600): the mark is the square maze, the light areas are holes
    u = 100 / 600
    holes = [(40, 40, 280, 80), (40, 40, 80, 280), (40, 320, 80, 560), (40, 520, 280, 560),
             (120, 120, 480, 480), (320, 80, 440, 120), (320, 40, 560, 80),
             (520, 40, 560, 560), (360, 520, 560, 560), (320, 520, 360, 600.5)]
    return [("fill", [rect(0, 0, 100, 100)]),
            ("cut", [rect(x0 * u, y0 * u, x1 * u, y1 * u) for x0, y0, x1, y1 in holes])]


def fedora():
    bubble = poly([(92, 50), (92, 92), (50, 92)] + arc_pts(50, 50, 42, 90, 360, 60)[1:])
    cuts = [rect(41, 42, 50, 76), rect(30, 49, 58, 57),
            band(59, 42, 9, 18, 180, 300), band(32, 76, 9, 18, 0, 120)]
    return [("fill", [bubble]), ("cut", cuts)]


def debian():
    pts = []
    for i in range(41):
        t = i / 40
        r = 36 - 24 * t
        a = math.radians(160 + 540 * t)
        pts.append((50 + r * math.cos(a), 52 + r * math.sin(a)))
    return [("fill", [thick(pts, 13, 6), circle(*pts[-1], 3)])]


def mint():
    body = poly([(8, 12), (40, 12)] + arc_pts(72, 34, 20, 270, 360, 12)[0:1]
                + [(72, 12)] + arc_pts(72, 32, 20, 270, 360, 12)[1:]
                + arc_pts(72, 72, 20, 0, 90, 12) + arc_pts(32, 72, 20, 90, 180, 12)
                + [(12, 30), (8, 30)])
    w = 6.5
    l_m = [(29, 26), (29, 62)] + arc_pts(37, 62, 8, 180, 90, 6)[1:] + [(64, 70)]
    m1 = [(45, 70), (45, 48)] + arc_pts(52, 48, 7, 180, 360, 10)[1:] + [(59, 67)]
    m2 = [(59, 48)] + arc_pts(66, 48, 7, 180, 360, 10)[1:] + [(73, 70)]
    return [("fill", [body]), ("cut", [thick(l_m, w), thick(m1, w), thick(m2, w)])]


LOGOS = {"apple": apple, "android": android, "windows": windows, "linux": tux,
         "steamos": steamos, "ubuntu": ubuntu, "arch": arch, "omarchy": omarchy,
         "fedora": fedora, "debian": debian, "mint": mint}

# ---------------------------------------------------------------- devices (24 px grid)
# Each device: outline paths (stroked) and its screen (cx, cy, size) where the logo goes.
DEVICES = {
    "phone": ([rrect(6.5, 2.5, 17.5, 21.5, 2.6), [("M", 10.5, 19), ("L", 13.5, 19)]],
              (12, 10.8, 7.4)),
    "tablet": ([rrect(4, 2.5, 20, 21.5, 2.2), [("M", 10.5, 19), ("L", 13.5, 19)]],
               (12, 10.8, 9)),
    "laptop": ([rrect(4.5, 4.5, 19.5, 15.5, 1.6), [("M", 2.5, 19), ("L", 21.5, 19)]],
               (12, 10, 7.2)),
    "desktop": ([rrect(2.5, 3.5, 21.5, 16.5, 2),
                 [("M", 12, 16.5), ("L", 12, 20.5)], [("M", 8.5, 20.5), ("L", 15.5, 20.5)]],
                (12, 10, 8)),
}
# which logos make sense on which device (for the sheet only; the app combines freely)
PAIRS = {"phone": ["apple", "android"], "tablet": ["apple", "android"],
         "laptop": [k for k in LOGOS if k != "android"],
         "desktop": [k for k in LOGOS if k != "android"]}


def fit(layers, cx, cy, size):
    pts = list(points([p for _, ps in layers if _ == "fill" for p in ps]))
    x0, x1 = min(p[0] for p in pts), max(p[0] for p in pts)
    y0, y1 = min(p[1] for p in pts), max(p[1] for p in pts)
    k = size / max(x1 - x0, y1 - y0)
    ox, oy = cx - (x0 + x1) / 2 * k, cy - (y0 + y1) / 2 * k
    return [(kind, transform(ps, k, ox, oy)) for kind, ps in layers]


def logo_layers(name, cx=12, cy=12, size=24):
    """A logo's (kind, d) layers fitted into a size box centred at (cx, cy); fills first."""
    fitted = fit(LOGOS[name](), cx, cy, size)
    return ([(k, d_of(ps)) for k, ps in fitted if k == "fill"]
            + [(k, d_of(ps)) for k, ps in fitted if k == "cut"])


def device_layers(name):
    return [("stroke", d_of(DEVICES[name][0]))]


def icon(device, logo):
    """The composed icon, as the app draws it: outline, then the logo in the screen."""
    layers = device_layers(device)
    if logo:
        cx, cy, size = DEVICES[device][1]
        layers += logo_layers(logo, cx, cy, size)
    return layers


# ---------------------------------------------------------------- Dart
def write_dart():
    lines = ["// GENERATED by design/tools/device_icons.py, do not edit.",
             "//",
             "// Device icons in two parts that the app puts together: the device shape",
             "// (outline, stroked) and the platform logo, drawn into the shape's screen.",
             "// 24 px grid; paths use absolute M L C Z only.",
             "",
             f"const double deviceIconStroke = {STROKE};",
             "",
             "/// Device outline and its screen: centre x, centre y, logo size.",
             "const Map<String, (String, double, double, double)> deviceShapes = {"]
    for name, (outline, (cx, cy, size)) in DEVICES.items():
        lines.append(f"  '{name}': ('{d_of(outline)}', {float(cx)}, {float(cy)}, {float(size)}),")
    lines += ["};", "",
              "/// Logos filling a 24 px box: (cut, path) layers; cut = hole in the fills.",
              "const Map<String, List<(bool, String)>> deviceLogos = {"]
    for name in LOGOS:
        lines.append(f"  '{name}': [")
        for k, d in logo_layers(name):
            lines.append(f"    ({'true' if k == 'cut' else 'false'}, '{d}'),")
        lines.append("  ],")
    lines.append("};")
    with open(DART, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    print("wrote", os.path.relpath(DART))


# ---------------------------------------------------------------- FigCraft sheet
def figcraft():
    import fc
    import styled
    V = styled.V

    def vec(name, d, kind, color, bg, s):
        props = {"fills": [], "strokeCap": "round", "strokeJoin": "round"}
        if kind == "stroke":
            props.update(stroke=V(color), strokeWeight=STROKE * s / 24)
        else:
            props.update(fill=V(color if kind == "fill" else bg))
        return {"type": "vector", "name": name, "path": styled.scale_path(d, s / 24, 0, 0),
                "xy": (0, 0), "kids": [], "props": props}

    def glyph(layers, name, s, color="color/mute", bg="color/surface-2"):
        kids = [vec(f"{k} {i}", d, k, color, bg, s) for i, (k, d) in enumerate(layers)]
        return {"type": "frame", "name": name, "w": s, "h": s, "kids": kids,
                "props": {"fills": [], "clip": False, "sizingH": "fixed", "sizingV": "fixed"}}

    def tile(dev, logo, s, offline=False):
        g = glyph(icon(dev, logo), f"Device icon / {dev} + {logo}", round(s * 0.62),
                  "color/faint" if offline else "color/mute")
        g["xy"] = ((s - g["w"]) / 2, (s - g["h"]) / 2)
        return {"type": "frame", "name": f"Avatar / {dev} + {logo}", "w": s, "h": s,
                "kids": [g],
                "props": {"fill": V("color/surface-2"), "cornerRadius": s / 3.5, "clip": True,
                          "sizingH": "fixed", "sizingV": "fixed"}}

    wf = styled.wf
    T, F, row, col = wf.T, wf.F, wf.row, wf.col

    def labelled(node, text):
        return col(text, node, T(text, 12, color=wf.MUTE), gap=8, crossAlign="center",
                   sizingH="hug")

    def hrow(name, kids, gap):
        return row(name, *kids, gap=gap, align="max", sizingH="hug")

    def sheet(mode):
        shapes = hrow("Device shapes", [labelled(glyph(device_layers(d), f"Shape / {d}", 72,
                                                       "color/ink"), d) for d in DEVICES], 32)
        logos = hrow("Logos", [labelled(glyph(logo_layers(n), f"Logo / {n}", 48, "color/ink",
                                              "color/bg"), n) for n in LOGOS], 32)
        combos = col("Combinations", *[
            hrow(f"Row / {d}", [labelled(glyph(icon(d, n), f"Icon / {d} + {n}", 56,
                                               "color/ink", "color/bg"), f"{d} + {n}")
                                for n in PAIRS[d]], 20)
            for d in DEVICES], gap=20, sizingH="hug")
        pairs = (("phone", "apple"), ("phone", "android"), ("tablet", "apple"),
                 ("tablet", "android"), ("laptop", "apple"), ("laptop", "windows"),
                 ("laptop", "linux"), ("desktop", "windows"), ("desktop", "steamos"),
                 ("desktop", "ubuntu"), ("desktop", "arch"), ("desktop", "fedora"))
        avatars = hrow("Avatars", [col(f"{d} + {n}", tile(d, n, 48), tile(d, n, 32),
                                       tile(d, n, 32, True), gap=8, crossAlign="center",
                                       sizingH="hug") for d, n in pairs], 24)
        legend = T("Two parts, put together by the app: the device shape (phone, tablet, "
                   "laptop, desktop) and the platform logo in its screen. Unknown platform: "
                   "the shape alone; neither known: the plain device icon as before. "
                   "Source: design/tools/device_icons.py -> app/lib/ui/device_icons.g.dart",
                   13, color=wf.MUTE, wrap=True)
        return F(f"Device icons · {mode}",
                 T("Device icons", 28, "Semi Bold"), legend,
                 T("Device shapes", 16, "Semi Bold"), shapes,
                 T("Platform logos", 16, "Semi Bold"), logos,
                 T("Combinations", 16, "Semi Bold"), combos,
                 T("Avatars: 48, 32, 32 offline", 16, "Semi Bold"), avatars,
                 layout="vertical", gap=20, padding=40, w=1500, sizingH="fixed",
                 sizingV="hug", fills=[wf.BG])

    styled.goto_page_named = None
    pages = styled._json(fc.call("run_command", {"command": "page.list", "params": {}}))
    pg = next((p for p in pages if p["name"] == PAGE), None)
    if not pg:
        fc.call("run_command", {"command": "page.add", "params": {"name": PAGE}})
        pages = styled._json(fc.call("run_command", {"command": "page.list", "params": {}}))
        pg = next(p for p in pages if p["name"] == PAGE)
    fc.call("run_command", {"command": "page.select", "params": {"id": pg["id"]}})
    ids = []
    for i, mode in enumerate(styled.MODES):
        tree = styled.restyle(sheet(mode), unmatched=set())
        ids.append(styled.place(tree, (i * 1600, 0), mode, set()))
    print("sheet ok", ids)
    json.dump(ids, open(os.path.join(HERE, "out", "device-icons-ids.json"), "w"))
    return ids


def shot():
    import fc
    ids = json.load(open(os.path.join(HERE, "out", "device-icons-ids.json")))
    for i, nid in enumerate(ids):
        m = fc.call("screenshot", {"ids": [nid]})
        for c in m.get("result", {}).get("content", []):
            if c.get("type") == "image":
                import base64
                p = os.path.join(HERE, "out", f"device-icons-{i}.png")
                open(p, "wb").write(base64.b64decode(c["data"]))
                print("saved", p)
            elif c.get("type") == "text":
                print(c["text"][:300])


if __name__ == "__main__":
    what = sys.argv[1] if len(sys.argv) > 1 else "all"
    if what in ("all", "dart"):
        write_dart()
    if what in ("all", "sheet"):
        figcraft()
    if what in ("all", "shot", "sheet"):
        shot()
