"""Lager glass-kort (Apple TV-aktige) til Favorittfliser.

Kjør:  python verktoy\\lag-logoer.py
Resultat: TileFavorites\\logos\\*.png

Filnavnet er favorittnavnet med små bokstaver og _ i stedet for
mellomrom/tegn, f.eks. "NRK P2" -> nrk_p2.png. Legg til flere kanaler
i KANALER under og kjør på nytt.
"""
import os, re
from PIL import Image, ImageDraw, ImageFilter, ImageFont

W, H = 112, 78          # kortstørrelse på Touch (flis 112x104 minus navnelinje)
S = 4                   # tegn i 4x størrelse og skaler ned = glatte kanter
R = 14                  # hjørneradius

HER = os.path.dirname(os.path.abspath(__file__))
UT = os.path.join(HER, "..", "TileFavorites", "logos")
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
FONT_LITE = _font("C:/Windows/Fonts/segoeui.ttf", "C:/Windows/Fonts/arial.ttf",
                  "/mnt/c/Windows/Fonts/segoeui.ttf",
                  "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf", "/usr/share/fonts/dejavu/DejaVuSans.ttf",
                  "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
                  "/System/Library/Fonts/Supplemental/Arial.ttf")

# favorittnavn: (stor tekst, liten tekst over, farge topp, farge bunn)
KANALER = {
    "NRK P1":                      ("P1",    "NRK",            "#2F80ED", "#123E8C"),
    "NRK P2":                      ("P2",    "NRK",            "#E0187A", "#7A0A45"),
    "NRK Nyheter":                 ("Nyheter", "NRK",          "#3A6FF0", "#18307A"),
    "NRK Radio Super":             ("Super", "NRK",            "#19C3D6", "#0A6A86"),
    "NRK Jazz":                    ("Jazz",  "NRK",            "#8A4FD8", "#3A1A70"),
    "Main Mix - FLAC Interactive": ("Main Mix", "Radio Paradise", "#F2994A", "#9B3D12"),
    "RockIt! - FLAC Interactive":  ("RockIt!",  "Radio Paradise", "#EB5757", "#7A1620"),
    "Spotify":                     ("Spotify", "",             "#1ED760", "#0B6B32"),
}


def slug(name):
    return re.sub(r"[^a-z0-9]+", "_", name.lower().replace("+", "pluss")).strip("_")


def hexrgb(h):
    h = h.lstrip("#"); return tuple(int(h[i:i + 2], 16) for i in (0, 2, 4))


def maske(w, h, r):
    m = Image.new("L", (w, h), 0)
    ImageDraw.Draw(m).rounded_rectangle([0, 0, w - 1, h - 1], r, fill=255)
    return m


def gradient(w, h, a, b):
    a, b = hexrgb(a), hexrgb(b)
    g = Image.new("RGB", (w, h))
    px = g.load()
    for y in range(h):
        for x in range(w):
            t = min(1, (y / h) * 0.8 + (x / w) * 0.2)
            px[x, y] = tuple(int(a[i] + (b[i] - a[i]) * t) for i in range(3))
    return g


def glass(w, h, r):
    """Halvgjennomsiktig lag: lys glans øverst, tynn lys kant, svak skygge nederst."""
    g = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(g)
    # myk glans over øvre halvdel
    glans = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    gd = ImageDraw.Draw(glans)
    gd.ellipse([-w * 0.3, -h * 1.05, w * 1.3, h * 0.48], fill=(255, 255, 255, 46))
    glans = glans.filter(ImageFilter.GaussianBlur(S * 3))
    g.alpha_composite(glans)
    # skygge nederst
    sk = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(sk).rectangle([0, h * 0.7, w, h], fill=(0, 0, 0, 60))
    g.alpha_composite(sk.filter(ImageFilter.GaussianBlur(S * 6)))
    # lys kant (glass-rand)
    d.rounded_rectangle([S, S, w - 1 - S, h - 1 - S], r - S, outline=(255, 255, 255, 70), width=S)
    return g


def tekst_midt(d, cx, y, txt, font, fill):
    if not txt: return
    tw = d.textlength(txt, font=font)
    d.text((cx - tw / 2, y), txt, font=font, fill=fill)


def kort(stor, liten, c1, c2):
    w, h, r = W * S, H * S, R * S
    img = gradient(w, h, c1, c2).convert("RGBA")
    d = ImageDraw.Draw(img)
    # største skrift som får plass
    size = 46 * S
    while size > 12 * S:
        f = ImageFont.truetype(FONT, size)
        if d.textlength(stor, font=f) <= w - 16 * S: break
        size -= S
    f_liten = ImageFont.truetype(FONT_LITE, 11 * S)
    bb = d.textbbox((0, 0), stor, font=f)
    th = bb[3] - bb[1]
    top = (h - th) / 2 - bb[1] + (5 * S if liten else 0)
    # svak tekstskygge for dybde
    skygge = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    tekst_midt(ImageDraw.Draw(skygge), w / 2, top + 2 * S, stor, f, (0, 0, 0, 90))
    img.alpha_composite(skygge.filter(ImageFilter.GaussianBlur(S * 1.5)))
    tekst_midt(d, w / 2, top, stor, f, (255, 255, 255, 255))
    tekst_midt(d, w / 2, 7 * S, liten, f_liten, (255, 255, 255, 200))
    img.alpha_composite(glass(w, h, r))
    img.putalpha(maske(w, h, r))
    return img.resize((W, H), Image.LANCZOS)


def ramme(farge, tykk):
    w, h, r = W * S, H * S, R * S
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(img).rounded_rectangle([tykk * S // 2, tykk * S // 2, w - 1 - tykk * S // 2, h - 1 - tykk * S // 2],
                                          r, outline=farge, width=tykk * S)
    return img.resize((W, H), Image.LANCZOS)


def tomt_kort(c1, c2, alpha=255):
    w, h, r = W * S, H * S, R * S
    img = gradient(w, h, c1, c2).convert("RGBA")
    img.alpha_composite(glass(w, h, r))
    m = maske(w, h, r)
    if alpha < 255:
        m = m.point(lambda v: v * alpha // 255)
    img.putalpha(m)
    return img.resize((W, H), Image.LANCZOS)


def vekkerklokke_kort(c1="#F2B233", c2="#A8560E"):
    """Kort med vekkerklokke-symbol (flisa øverst til høyre)."""
    w, h, r = W * S, H * S, R * S
    img = gradient(w, h, c1, c2).convert("RGBA")
    import math
    symbol = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(symbol)
    hvit = (255, 255, 255, 255)
    cx, cy, rad = w / 2, h / 2 + 4 * S, 23 * S        # urkasse (silhuett)
    # bøyle over toppen, fra bjelle til bjelle
    d.arc([cx - 27 * S, cy - rad - 16 * S, cx + 27 * S, cy - rad + 22 * S], 205, 335, fill=hvit, width=3 * S)
    # bjeller: halvkupler vippet utover, med liten knott
    for side in (-1, 1):
        bx, by = cx + side * 17 * S, cy - 16 * S
        vinkel = side * 38
        kuppel = Image.new("RGBA", (w, h), (0, 0, 0, 0))
        kd = ImageDraw.Draw(kuppel)
        kd.pieslice([bx - 12 * S, by - 12 * S, bx + 12 * S, by + 12 * S], 180, 360, fill=hvit)
        kd.rectangle([bx - 13 * S, by - S, bx + 13 * S, by + 1 * S], fill=hvit)
        kd.ellipse([bx - 2.5 * S, by - 15 * S, bx + 2.5 * S, by - 10 * S], fill=hvit)
        kuppel = kuppel.rotate(-vinkel, center=(bx, by + 4 * S), resample=Image.BICUBIC)
        symbol.alpha_composite(kuppel)
    # stang med knapp øverst
    d.rectangle([cx - 1.5 * S, cy - rad - 7 * S, cx + 1.5 * S, cy - rad + 2 * S], fill=hvit)
    d.rounded_rectangle([cx - 6 * S, cy - rad - 10 * S, cx + 6 * S, cy - rad - 6 * S], 1.5 * S, fill=hvit)
    # bein
    for side in (-1, 1):
        d.line([cx + side * 13 * S, cy + 17 * S, cx + side * 20 * S, cy + 27 * S], fill=hvit, width=4 * S)
        fx, fy = cx + side * 20 * S, cy + 27 * S
        d.ellipse([fx - 2.5 * S, fy - 2.5 * S, fx + 2.5 * S, fy + 2.5 * S], fill=hvit)
    # urkasse: helt fylt, visere skåret ut (kl. 3 som på eksemplet)
    d.ellipse([cx - rad, cy - rad, cx + rad, cy + rad], fill=hvit)
    hull = (0, 0, 0, 0)
    d.line([cx, cy, cx, cy - 15 * S], fill=hull, width=2 * S)
    d.line([cx, cy, cx + 11 * S, cy], fill=hull, width=2 * S)
    d.ellipse([cx - 3 * S, cy - 3 * S, cx + 3 * S, cy + 3 * S], fill=hull)
    # skygge under symbolet for dybde
    skygge = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    skygge.paste((0, 0, 0, 90), (0, 2 * S), symbol)
    img.alpha_composite(skygge.filter(ImageFilter.GaussianBlur(S * 1.5)))
    img.alpha_composite(symbol)
    img.alpha_composite(glass(w, h, r))
    img.putalpha(maske(w, h, r))
    return img.resize((W, H), Image.LANCZOS)


if __name__ == "__main__":
    os.makedirs(UT, exist_ok=True)
    for navn, (stor, liten, c1, c2) in KANALER.items():
        kort(stor, liten, c1, c2).save(os.path.join(UT, slug(navn) + ".png"))
    # felles deler som modulen bruker
    tomt_kort("#3A4250", "#1E232B").save(os.path.join(UT, "_kort.png"))          # bak bilder fra serveren
    tomt_kort("#2A3038", "#1A1E23", 90).save(os.path.join(UT, "_tom.png"))       # tom plass
    glass(W * S, H * S, R * S).resize((W, H), Image.LANCZOS).save(os.path.join(UT, "_glass.png"))
    ramme((60, 208, 112, 255), 4).save(os.path.join(UT, "_spiller.png"))
    ramme((255, 210, 60, 255), 4).save(os.path.join(UT, "_starter.png"))
    vekkerklokke_kort().save(os.path.join(UT, "_vekkerklokke.png"))   # flisa øverst til høyre
    print("Lagret i", os.path.abspath(UT))
