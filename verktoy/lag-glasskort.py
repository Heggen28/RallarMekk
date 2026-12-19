"""Glasskort (Apple TV-stil) til alle flistypene i TRM, så ingen flis blir en flat fargeboks.

Kjør:  python verktoy\\lag-glasskort.py [utmappe]
Standard utmappe er TileFavorites\\logos (samme mappe Touch-en og layoutsiden bruker).

Kortene finnes på Touch-en ved navn: flisas navn eller ref gjort om til slug (f.eks. «NRK P3» -> nrk_p3.png,
ref «storytel» -> storytel.png). Fliser uten eget kort får et kort for typen sin: _k_<type>.png.
Lager også de gamle kortene på nytt med samme navn (via lag-logoer.py).
"""
import importlib.util, math, os, sys
from PIL import Image, ImageDraw, ImageFilter, ImageFont

HER = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("lag_logoer", os.path.join(HER, "lag-logoer.py"))
L = importlib.util.module_from_spec(spec); spec.loader.exec_module(L)

W, H, S, R = L.W, L.H, L.S, L.R
w, h, r = W * S, H * S, R * S
_ARG = [a for a in sys.argv[1:] if not a.startswith("--")]
UT = _ARG[0] if _ARG else L.UT
HVIT = (255, 255, 255, 255)


# ---------------------------------------------------------------- glass (flytende glass, tvOS 26-aktig)
def glass2():
    g = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    # bred, myk glans øverst
    gl = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(gl).ellipse([-w * 0.35, -h * 1.1, w * 1.35, h * 0.42], fill=(255, 255, 255, 52))
    g.alpha_composite(gl.filter(ImageFilter.GaussianBlur(S * 4)))
    # mørkere bunn for dybde
    sk = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(sk).rectangle([0, h * 0.72, w, h], fill=(0, 0, 0, 70))
    g.alpha_composite(sk.filter(ImageFilter.GaussianBlur(S * 7)))
    # kantlys: sterkt oppe til venstre, svakt nede til høyre
    kant = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(kant).rounded_rectangle([S, S, w - 1 - S, h - 1 - S], r - S, outline=(255, 255, 255, 255), width=int(1.5 * S))
    gradm = Image.new("L", (w, h))
    px = gradm.load()
    for y in range(h):
        for x in range(w):
            t = (x / w) * 0.45 + (y / h) * 0.55
            px[x, y] = int(150 * (1 - t) + 28 * t)
    a = kant.split()[3]
    kant.putalpha(Image.composite(gradm, Image.new("L", (w, h), 0), a))
    g.alpha_composite(kant)
    # tynn speilrefleks langs toppen
    sp = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(sp).rounded_rectangle([r * 0.6, 3 * S, w - r * 0.6, 5 * S], 2 * S, fill=(255, 255, 255, 60))
    g.alpha_composite(sp.filter(ImageFilter.GaussianBlur(S)))
    return g


def bunn(c1, c2):
    img = L.gradient(w, h, c1, c2).convert("RGBA")
    # svak lys flekk øverst til venstre gir «frostet» følelse
    fl = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(fl).ellipse([-w * 0.2, -h * 0.5, w * 0.6, h * 0.6], fill=(255, 255, 255, 26))
    img.alpha_composite(fl.filter(ImageFilter.GaussianBlur(S * 10)))
    return img


def ferdig(img):
    img.alpha_composite(glass2())
    img.putalpha(L.maske(w, h, r))
    return img.resize((W, H), Image.LANCZOS)


def med_skygge(img, lag):
    sk = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    sk.paste((0, 0, 0, 110), (0, 2 * S), lag)
    img.alpha_composite(sk.filter(ImageFilter.GaussianBlur(S * 1.6)))
    img.alpha_composite(lag)


def tekst(d, txt, y, size, lite=False, fill=HVIT, maxw=None):
    font = L.FONT_LITE if lite else L.FONT
    size *= S
    while True:
        f = ImageFont.truetype(font, int(size))
        if d.textlength(txt, font=f) <= (maxw or w - 14 * S) or size < 9 * S: break
        size -= S
    L.tekst_midt(d, w / 2, y, txt, f, fill)
    return f


# ---------------------------------------------------------------- symboler (koordinater i kortets pikselrom)
LW = int(3.2 * S)

def _bue(d, cx, cy, rr, a0, a1, wd=LW):
    d.arc([cx - rr, cy - rr, cx + rr, cy + rr], a0, a1, fill=HVIT, width=wd)
    for a in (a0, a1):
        x = cx + rr * math.cos(math.radians(a)); y = cy + rr * math.sin(math.radians(a))
        d.ellipse([x - wd / 2, y - wd / 2, x + wd / 2, y + wd / 2], fill=HVIT)


def _linje(d, pts, wd=LW):
    d.line(pts, fill=HVIT, width=wd, joint="curve")
    for x, y in (pts[0], pts[-1]):
        d.ellipse([x - wd / 2, y - wd / 2, x + wd / 2, y + wd / 2], fill=HVIT)


def sym_radio(d, cx, cy, k=1.0):
    rr = 3.2 * S * k
    d.ellipse([cx - rr, cy - rr, cx + rr, cy + rr], fill=HVIT)
    _bue(d, cx, cy, 9 * S * k, 215, 325); _bue(d, cx, cy, 15 * S * k, 220, 320)
    _linje(d, [(cx, cy + 3 * S * k), (cx - 7 * S * k, cy + 19 * S * k)])
    _linje(d, [(cx, cy + 3 * S * k), (cx + 7 * S * k, cy + 19 * S * k)])


def sym_bok(d, cx, cy, k=1.0, telefon=True):
    s = S * k
    if telefon:
        _bue(d, cx, cy + 2 * s, 17 * s, 200, 340)
        for sx in (-1, 1):
            x = cx + sx * 16 * s
            d.rounded_rectangle([x - 3.5 * s, cy - 2 * s, x + 3.5 * s, cy + 9 * s], 2 * s, fill=HVIT)
    y0, y1 = cy + 3 * s, cy + 19 * s
    for sx in (-1, 1):
        _linje(d, [(cx, y0 + 2 * s), (cx + sx * 6 * s, y0), (cx + sx * 13 * s, y0), (cx + sx * 13 * s, y1 - 2 * s), (cx + sx * 6 * s, y1 - 2 * s), (cx, y1)], wd=int(2.6 * S))
    _linje(d, [(cx, y0 + 2 * s), (cx, y1)], wd=int(2.6 * S))


def sym_podkast(d, cx, cy, k=1.0):
    s = S * k
    rr = 4.5 * s
    d.ellipse([cx - rr, cy - rr, cx + rr, cy + rr], fill=HVIT)
    _bue(d, cx, cy, 10 * s, 130, 410); _bue(d, cx, cy, 16 * s, 125, 415)
    _linje(d, [(cx, cy + 4 * s), (cx, cy + 18 * s)])


def sym_maane(d, cx, cy, k=1.0):
    s = S * k
    m = Image.new("L", (w, h), 0); md = ImageDraw.Draw(m)
    md.ellipse([cx - 15 * s, cy - 15 * s, cx + 15 * s, cy + 15 * s], fill=255)
    md.ellipse([cx - 7 * s, cy - 21 * s, cx + 21 * s, cy + 7 * s], fill=0)
    d.bitmap((0, 0), m, fill=HVIT)
    for (x, y, rr) in ((cx + 12 * s, cy + 4 * s, 1.6 * s), (cx + 18 * s, cy - 4 * s, 1.1 * s), (cx + 6 * s, cy + 12 * s, 1.0 * s)):
        d.ellipse([x - rr, y - rr, x + rr, y + rr], fill=HVIT)


def sym_play(d, cx, cy, k=1.0):
    s = S * k
    d.ellipse([cx - 8 * s, cy - 8 * s, cx + 8 * s, cy + 8 * s], fill=(255, 255, 255, 235))
    d.polygon([(cx - 2.5 * s, cy - 4.5 * s), (cx - 2.5 * s, cy + 4.5 * s), (cx + 5 * s, cy)], fill=(0, 0, 0, 0))


def sym_masker(d, cx, cy, k=1.0):
    s = S * k
    for sx, rot in ((-1, -12), (1, 12)):
        m = Image.new("RGBA", (w, h), (0, 0, 0, 0)); md = ImageDraw.Draw(m)
        x = cx + sx * 7 * s
        md.chord([x - 10 * s, cy - 14 * s, x + 10 * s, cy + 14 * s], -10, 190, fill=HVIT)
        md.rectangle([x - 10 * s, cy - 14 * s, x + 10 * s, cy - 2 * s], fill=HVIT)
        for ex in (-4, 4):
            md.ellipse([x + (ex - 2) * s, cy - 6 * s, x + (ex + 2) * s, cy - 3 * s], fill=(0, 0, 0, 0))
        if sx < 0: md.arc([x - 5 * s, cy, x + 5 * s, cy + 8 * s], 20, 160, fill=(0, 0, 0, 0), width=int(1.8 * S))
        else: md.arc([x - 5 * s, cy + 4 * s, x + 5 * s, cy + 12 * s], 200, 340, fill=(0, 0, 0, 0), width=int(1.8 * S))
        m = m.rotate(rot, center=(x, cy), resample=Image.BICUBIC)
        d._image.alpha_composite(m)


def sym_bolger(d, cx, cy, k=1.0):
    """Lydbølge: fem loddrette streker."""
    s = S * k
    for i, hoyde in enumerate((7, 14, 10, 16, 6)):
        x = cx + (i - 2) * 7 * s
        _linje(d, [(x, cy - hoyde * s), (x, cy + hoyde * s)])


def sym_note(d, cx, cy, k=1.0):
    s = S * k
    _linje(d, [(cx - 6 * s, cy + 10 * s), (cx - 6 * s, cy - 12 * s), (cx + 10 * s, cy - 16 * s), (cx + 10 * s, cy + 6 * s)])
    for x, y in ((cx - 10 * s, cy + 11 * s), (cx + 6 * s, cy + 7 * s)):
        d.ellipse([x - 5 * s, y - 4 * s, x + 5 * s, y + 4 * s], fill=HVIT)


def sym_ruter(d, cx, cy, k=1.0):
    s = S * k
    for i in range(3):
        for j in range(2):
            x = cx - 15 * s + i * 11 * s; y = cy - 10 * s + j * 11 * s
            d.rounded_rectangle([x, y, x + 8 * s, y + 8 * s], 2 * s, fill=HVIT if (i + j) % 2 == 0 else None, outline=HVIT, width=int(1.6 * S))


# ---------------------------------------------------------------- korttyper
def symbolkort(symbol, overskrift, c1, c2, play=False):
    img = bunn(c1, c2)
    lag = Image.new("RGBA", (w, h), (0, 0, 0, 0)); d = ImageDraw.Draw(lag)
    cy = h / 2 + (3 * S if overskrift else 0)
    symbol(d, w / 2, cy - 6 * S)
    if play: sym_play(d, w / 2 + 20 * S, cy + 10 * S, 0.9)
    med_skygge(img, lag)
    if overskrift:
        tekst(ImageDraw.Draw(img), overskrift, 5 * S, 10, lite=True, fill=(255, 255, 255, 215))
    return ferdig(img)


def ordkort(stor, liten, c1, c2, maxsize=40):
    img = bunn(c1, c2)
    lag = Image.new("RGBA", (w, h), (0, 0, 0, 0)); d = ImageDraw.Draw(lag)
    size = maxsize * S
    while size > 12 * S:
        f = ImageFont.truetype(L.FONT, size)
        if d.textlength(stor, font=f) <= w - 16 * S: break
        size -= S
    bb = d.textbbox((0, 0), stor, font=f)
    top = (h - (bb[3] - bb[1])) / 2 - bb[1] + (5 * S if liten else 0)
    L.tekst_midt(d, w / 2, top, stor, f, HVIT)
    med_skygge(img, lag)
    if liten:
        tekst(ImageDraw.Draw(img), liten, 6 * S, 10, lite=True, fill=(255, 255, 255, 215))
    return ferdig(img)


NRK_BLA = ("#3A6FF0", "#132E73")
KORT = {}

# Apper (ref + vanlige navn)
for navn in ("nrk", "NRK Radio"):            KORT[navn] = lambda: symbolkort(sym_radio, "NRK", *NRK_BLA)
for navn in ("storytel", "Storytel", "Mine lydbøker"): KORT[navn] = lambda: symbolkort(sym_bok, "Lydbøker", "#FF7A3D", "#9C2F08")
for navn in ("pocket", "Pocket Casts"):      KORT[navn] = lambda: symbolkort(sym_podkast, "Pocket Casts", "#F4524B", "#8A1611")
for navn in ("horespill", "NRK Hørespill"):  KORT[navn] = lambda: symbolkort(sym_masker, "NRK Hørespill", "#B07A3E", "#4A2A0E")
for navn in ("roon", "Roon"): KORT[navn] = lambda: ordkort("Roon", "Bytt til", "#5B5FE0", "#1E1F66")
for navn in ("sleep", "Sovetimer"):          KORT[navn] = lambda: symbolkort(sym_maane, "Sovetimer", "#3B3F8F", "#121433")
KORT["Fortsett lydbok"]  = lambda: symbolkort(sym_bok, "Fortsett", "#FF7A3D", "#9C2F08", play=True)
KORT["Fortsett podkast"] = lambda: symbolkort(sym_podkast, "Fortsett", "#F4524B", "#8A1611", play=True)

# NRK-kanaler (både id og navn)
KANAL = [
    ("p1", "NRK P1 Riks", "P1", "NRK", "#2F80ED", "#123E8C"),
    ("p1pluss", "NRK P1+", "P1+", "NRK", "#56CCF2", "#1B5E86"),
    ("p2", "NRK P2", "P2", "NRK", "#E0187A", "#7A0A45"),
    ("p3", "NRK P3", "P3", "NRK", "#F2C94C", "#A15C07"),
    ("alltid_nyheter", "NRK Alltid Nyheter", "Nyheter", "NRK", "#3A6FF0", "#18307A"),
    ("radio_super", "NRK Radio Super", "Super", "NRK", "#19C3D6", "#0A6A86"),
    ("klassisk", "NRK Klassisk", "Klassisk", "NRK", "#B9975B", "#5A3F14"),
    ("jazz", "NRK Jazz", "Jazz", "NRK", "#8A4FD8", "#3A1A70"),
    ("mp3", "NRK mP3", "mP3", "NRK", "#27AE60", "#0E5A2F"),
    ("sport", "NRK Sport", "Sport", "NRK", "#EB5757", "#7A1620"),
    ("sapmi", "NRK Sápmi", "Sápmi", "NRK", "#D64541", "#1F4E9A"),
    ("p1_buskerud", "NRK P1 Buskerud", "P1", "NRK · Buskerud", "#2F80ED", "#123E8C"),
    ("p1_finnmark", "NRK P1 Finnmark", "P1", "NRK · Finnmark", "#2F80ED", "#123E8C"),
    ("p1_hordaland", "NRK P1 Hordaland", "P1", "NRK · Hordaland", "#2F80ED", "#123E8C"),
    ("p1_innlandet", "NRK P1 Innlandet", "P1", "NRK · Innlandet", "#2F80ED", "#123E8C"),
    ("p1_nordland", "NRK P1 Nordland", "P1", "NRK · Nordland", "#2F80ED", "#123E8C"),
    ("p1_oslo_akershus", "NRK P1 Oslo og Akershus", "P1", "NRK · Oslo", "#2F80ED", "#123E8C"),
    ("p1_ostfold", "NRK P1 Østfold", "P1", "NRK · Østfold", "#2F80ED", "#123E8C"),
    ("p1_rogaland", "NRK P1 Rogaland", "P1", "NRK · Rogaland", "#2F80ED", "#123E8C"),
    ("p1_sorlandet", "NRK P1 Sørlandet", "P1", "NRK · Sørlandet", "#2F80ED", "#123E8C"),
    ("p1_troms", "NRK P1 Troms", "P1", "NRK · Troms", "#2F80ED", "#123E8C"),
    ("p1_trondelag", "NRK P1 Trøndelag", "P1", "NRK · Trøndelag", "#2F80ED", "#123E8C"),
    ("p1_vestfold_telemark", "NRK P1 Vestfold og Telemark", "P1", "NRK · Vestfold", "#2F80ED", "#123E8C"),
]
for ref, navn, stor, liten, c1, c2 in KANAL:
    KORT[ref] = KORT[navn] = (lambda a=stor, b=liten, c=c1, e=c2: ordkort(a, b, c, e))
KORT["NRK Nyheter"] = KORT["alltid_nyheter"]

# Lyrion-apper og strømmetjenester
for navn in ("spotty", "Spotty", "Spotify"): KORT[navn] = lambda: ordkort("Spotify", "", "#1ED760", "#0B6B32", 30)
for navn in ("tidal", "TIDAL"):              KORT[navn] = lambda: ordkort("TIDAL", "", "#3A3F47", "#0B0C0E", 30)
for navn in ("radioparadise", "Radio Paradise"): KORT[navn] = lambda: ordkort("Paradise", "Radio", "#F2994A", "#9B3D12", 30)
KORT["Drivkraft"]   = lambda: ordkort("Drivkraft", "NRK podkast", "#1F9D63", "#0B4A2C")
KORT["P4"]          = lambda: ordkort("P4", "Radio", "#F2B233", "#A8560E")
KORT["Radio Rock"]  = lambda: ordkort("Rock", "Radio", "#4B4F57", "#1B1D21")
KORT["Radio Vinyl"] = lambda: ordkort("Vinyl", "Radio", "#D6543A", "#6E1E10")
KORT["Main Mix - FLAC Interactive"] = lambda: ordkort("Main Mix", "Radio Paradise", "#F2994A", "#9B3D12")
KORT["RockIt! - FLAC Interactive"]  = lambda: ordkort("RockIt!", "Radio Paradise", "#EB5757", "#7A1620")

def _inn(img, logo, hoyde, y=None, x=None, maxb=None):
    """Legger en tegning inn på kortet i ønsket høyde."""
    lw, lh = logo.size
    k = min(hoyde / lh, (maxb or w - 20 * S) / lw)
    l = logo.resize((max(1, int(lw * k)), max(1, int(lh * k))), Image.LANCZOS)
    px = int((w - l.width) / 2) if x is None else int(x)
    py = int((h - l.height) / 2) if y is None else int(y)
    img.alpha_composite(l, (px, py))


# Typekort: brukes når flisa ikke har eget kort eller bilde
TYPE = {
    "_k_nrk_live": lambda: symbolkort(sym_radio, "Direkte", *NRK_BLA),
    "_k_nrk_pod":  lambda: symbolkort(sym_podkast, "Podkast", *NRK_BLA),
    "_k_st_book":  KORT["Storytel"],
    "_k_resume_st": KORT["Fortsett lydbok"],
    "_k_resume_pc": KORT["Fortsett podkast"],
    "_k_lms_fav":  lambda: symbolkort(sym_note, "Favoritt", "#2BB673", "#0D4F30"),
    "_k_lms_app":  lambda: symbolkort(sym_ruter, "Lyrion", "#4B5563", "#111827"),
    "_k_app":      lambda: symbolkort(sym_ruter, "App", "#4B5563", "#111827"),
}


def lagre(navn, fn, ferdige):
    s = L.slug(navn) if not navn.startswith("_") else navn
    if s in ferdige: return
    fn().save(os.path.join(UT, s + ".png")); ferdige.add(s)


if __name__ == "__main__":
    os.makedirs(UT, exist_ok=True)
    L.glass = lambda *_a: glass2()          # gamle kanalkort får også det nye glasset
    L.UT = UT
    ferdige = set()
    for navn, fn in list(KORT.items()) + list(TYPE.items()):
        lagre(navn, fn, ferdige)
    # gamle kort (Favorittfliser) som ikke er laget over
    for navn, (stor, liten, c1, c2) in L.KANALER.items():
        lagre(navn, lambda a=stor, b=liten, c=c1, e=c2: ordkort(a, b, c, e), ferdige)
    L.tomt_kort("#3A4250", "#1E232B").save(os.path.join(UT, "_kort.png"))
    L.tomt_kort("#2A3038", "#1A1E23", 90).save(os.path.join(UT, "_tom.png"))
    glass2().resize((W, H), Image.LANCZOS).save(os.path.join(UT, "_glass.png"))
    L.ramme((60, 208, 112, 255), 4).save(os.path.join(UT, "_spiller.png"))
    L.ramme((255, 210, 60, 255), 4).save(os.path.join(UT, "_starter.png"))
    L.vekkerklokke_kort().save(os.path.join(UT, "_vekkerklokke.png"))
    # små merker i hjørnet på fliser med eget bilde: nøytrale symboler, ingen logoer
    def symbolmerke(symbol, farge, k):
        lag = Image.new("RGBA", (w, h), (0, 0, 0, 0))
        symbol(ImageDraw.Draw(lag), w / 2, h / 2, k)
        bb = lag.getbbox(); lag = lag.crop(bb)
        n = 22 * S
        img = Image.new("RGBA", (n, n), (0, 0, 0, 0)); d = ImageDraw.Draw(img)
        d.ellipse([0, 0, n - 1, n - 1], fill=(0, 0, 0, 150))
        d.ellipse([S, S, n - 1 - S, n - 1 - S], fill=L.hexrgb(farge) + (255,))
        kk = (n - 9 * S) / max(lag.size)
        lag = lag.resize((max(1, int(lag.width * kk)), max(1, int(lag.height * kk))), Image.LANCZOS)
        img.alpha_composite(lag, ((n - lag.width) // 2, (n - lag.height) // 2))
        return img.resize((22, 22), Image.LANCZOS)
    for fil, symbol, farge in (("_merke_spotify", sym_note, "#0B6B32"), ("_merke_tidal", sym_bolger, "#14161A"),
                               ("_merke_radioparadise", sym_radio, "#9B3D12"), ("_merke_storytel", sym_bok, "#9C2F08"),
                               ("_merke_pocketcasts", sym_podkast, "#8A1611")):
        symbolmerke(symbol, farge, 1.0).save(os.path.join(UT, fil + ".png"))
    print(len(ferdige), "kort lagret i", os.path.abspath(UT))
