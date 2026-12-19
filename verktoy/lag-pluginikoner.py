"""Lager svart-hvite, stilrene ikoner (glass og avrundede kanter) til RallarMekk-pluginene.

Kjør:  python verktoy\\lag-pluginikoner.py [utmappe]
Uten utmappe skrives de til en forhåndsvisningsmappe i %TEMP% (ingenting i Plugin-mappene endres).
Med utmappe «plugin» skrives de rett til Plugin/<navn>/HTML/EN/plugins/<navn>/html/images/icon.png.
"""
import math, os, sys, tempfile
from PIL import Image, ImageDraw, ImageFilter, ImageFont

N = 512; S = 4; W = N * S
HER = os.path.dirname(os.path.abspath(__file__))
def _font(*kandidater):
    """Første skrift som finnes: Windows, Linux/WSL eller macOS."""
    for f in kandidater:
        if os.path.exists(f): return f
    raise SystemExit("Fant ingen skrift. Installer DejaVu Sans (Debian/Ubuntu: sudo apt install fonts-dejavu-core).")


FONT = _font("C:/Windows/Fonts/seguisb.ttf", "C:/Windows/Fonts/arialbd.ttf",
             "/mnt/c/Windows/Fonts/seguisb.ttf",
             "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf", "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf",
             "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
             "/System/Library/Fonts/Supplemental/Arial Bold.ttf")
LW = 22 * S  # strektykkelse


def bakgrunn():
    img = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    # mørk glassflate: loddrett gradient
    grad = Image.new("RGBA", (W, W))
    gd = ImageDraw.Draw(grad)
    for y in range(W):
        t = y / W
        v = int(58 - 46 * t)
        gd.line([(0, y), (W, y)], fill=(v, v, v + 2, 255))
    mask = Image.new("L", (W, W), 0)
    m = 40 * S
    ImageDraw.Draw(mask).rounded_rectangle([m, m, W - m, W - m], radius=96 * S, fill=255)
    img.paste(grad, (0, 0), mask)
    # glassrefleks øverst
    gl = Image.new("L", (W, W), 0)
    ImageDraw.Draw(gl).rounded_rectangle([m, m, W - m, int(W * 0.47)], radius=96 * S, fill=34)
    hvit = Image.new("RGBA", (W, W), (255, 255, 255, 255))
    gl = Image.composite(gl, Image.new("L", (W, W), 0), mask)
    img.paste(hvit, (0, 0), gl)
    # tynn lys kant
    ImageDraw.Draw(img).rounded_rectangle([m, m, W - m, W - m], radius=96 * S, outline=(255, 255, 255, 70), width=4 * S)
    return img


def p(x, y):
    return (int(x * W), int(y * W))


def strek(d, pts, w=LW):
    d.line([p(*a) for a in pts], fill="white", width=w, joint="curve")
    for a in (pts[0], pts[-1]):
        x, y = p(*a); r = w // 2
        d.ellipse([x - r, y - r, x + r, y + r], fill="white")


def bue(d, cx, cy, r, a0, a1, w=LW):
    d.arc([p(cx - r, cy - r), p(cx + r, cy + r)], a0, a1, fill="white", width=w)
    for a in (a0, a1):
        x = cx + r * math.cos(math.radians(a)) - 0; y = cy + r * math.sin(math.radians(a))
        X, Y = p(x, y); rr = w // 2 - 2
        d.ellipse([X - rr, Y - rr, X + rr, Y + rr], fill="white")


def tekst(d, s, y, size):
    f = ImageFont.truetype(FONT, size * S)
    b = d.textbbox((0, 0), s, font=f)
    d.text(((W - (b[2] - b[0])) / 2 - b[0], y * W), s, font=f, fill="white")


def nrk(d):
    # radiomast med lydbølger + NRK
    cx, cy = 0.5, 0.40
    r = 0.035
    d.ellipse([p(cx - r, cy - r), p(cx + r, cy + r)], fill="white")
    for rr in (0.10, 0.17):
        bue(d, cx, cy, rr, 215, 325)
    strek(d, [(cx, cy + 0.05), (cx - 0.07, 0.60)])
    strek(d, [(cx, cy + 0.05), (cx + 0.07, 0.60)])
    tekst(d, "NRK", 0.64, 76)


def pocket(d):
    # podkastsymbol: mikrofonhode med sirkulære bølger
    cx, cy = 0.5, 0.47
    r = 0.06
    d.ellipse([p(cx - r, cy - r), p(cx + r, cy + r)], fill="white")
    bue(d, cx, cy, 0.14, 130, 410)
    bue(d, cx, cy, 0.21, 120, 420)
    strek(d, [(cx, cy + 0.06), (cx, 0.73)])


def tavle(d):
    # 4x2 flisbrett
    x0, y0, x1, y1 = 0.25, 0.33, 0.75, 0.67
    g = 0.025
    cw = (x1 - x0 - 3 * g) / 4; ch = (y1 - y0 - g) / 2
    for i in range(4):
        for j in range(2):
            a = (x0 + i * (cw + g), y0 + j * (ch + g))
            fyll = "white" if (i, j) in ((0, 0), (2, 1)) else None
            d.rounded_rectangle([p(*a), p(a[0] + cw, a[1] + ch)], radius=12 * S, outline="white", width=9 * S, fill=fyll)


IKONER = {"TrmNrkRadio": nrk, "TrmPocketCasts": pocket, "TrmTouchBoard": tavle}
IKONER = {n: f for n, f in IKONER.items() if os.path.isdir(os.path.join(HER, "..", "Plugin", n))}


def lag(navn):
    img = bakgrunn()
    lag_ = Image.new("RGBA", (W, W), (0, 0, 0, 0))
    IKONER[navn](ImageDraw.Draw(lag_))
    skygge = lag_.split()[3].filter(ImageFilter.GaussianBlur(8 * S))
    sk = Image.new("RGBA", (W, W), (0, 0, 0, 255)); sk.putalpha(skygge.point(lambda v: v * 0.5))
    img.alpha_composite(sk, (0, 6 * S))
    img.alpha_composite(lag_)
    return img.resize((N, N), Image.LANCZOS)


if __name__ == "__main__":
    mal = sys.argv[1] if len(sys.argv) > 1 else os.path.join(tempfile.gettempdir(), "trm-pluginikoner")
    os.makedirs(mal, exist_ok=True) if mal != "plugin" else None
    bilder = []
    for navn in IKONER:
        im = lag(navn)
        if mal == "plugin":
            ut = os.path.join(HER, "..", "Plugin", navn, "HTML", "EN", "plugins", navn, "html", "images", "icon.png")
        else:
            ut = os.path.join(mal, navn + ".png")
        im.save(ut); bilder.append((navn, im)); print(ut)
    if mal != "plugin":
        ark = Image.new("RGB", (4 * 200 + 50, 260), (244, 241, 234))
        f = ImageFont.truetype(FONT, 18); d = ImageDraw.Draw(ark)
        for i, (navn, im) in enumerate(bilder):
            ark.paste(im.resize((180, 180), Image.LANCZOS), (20 + i * 200, 20), im.resize((180, 180), Image.LANCZOS))
            d.text((20 + i * 200 + 10, 215), navn.replace("Trm", ""), font=f, fill=(29, 35, 43))
        ark.save(os.path.join(mal, "oversikt.png")); print(os.path.join(mal, "oversikt.png"))
