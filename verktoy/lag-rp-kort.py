import importlib.util, os, sys
"""Radio Paradise-kanalkort i samme stil som NRK-kortene. Kjør: python verktoy/lag-rp-kort.py [utmappe]"""
from PIL import Image, ImageDraw, ImageFilter, ImageFont
HER = os.path.dirname(os.path.abspath(__file__)); UT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HER, "..", "TileFavorites", "logos")
spec = importlib.util.spec_from_file_location("gk", os.path.join(HER, "lag-glasskort.py"))
G = importlib.util.module_from_spec(spec); sys.argv = [sys.argv[0]]; spec.loader.exec_module(G)
L, w, h, S, HVIT = G.L, G.w, G.h, G.S, G.HVIT

def rp_bolger():
    """Nøytral lydbølge (egen tegning)."""
    lag = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    G.sym_bolger(ImageDraw.Draw(lag), w / 2, h / 2)
    return lag.crop(lag.getbbox())

def rpkanal(stor, c1, c2):
    img = G.bunn(c1, c2)
    lag = Image.new("RGBA", (w, h), (0, 0, 0, 0)); d = ImageDraw.Draw(lag)
    bol = rp_bolger()
    G._inn(lag, bol, 11 * S, y=6 * S, x=8 * S)
    fl = ImageFont.truetype(L.FONT_LITE, 9 * S)
    bx = 8 * S + bol.width * (11 * S / bol.height) + 4 * S
    d.text((bx, 6.5 * S), "Radio Paradise", font=fl, fill=(255, 255, 255, 235))
    size = 30 * S
    while size > 12 * S:
        f = ImageFont.truetype(L.FONT, size)
        if d.textlength(stor, font=f) <= w - 16 * S: break
        size -= S
    bb = d.textbbox((0, 0), stor, font=f)
    d.text((8 * S - bb[0], h - 9 * S - bb[3]), stor, font=f, fill=HVIT)
    G.med_skygge(img, lag)
    return G.ferdig(img)

KAN = [  # navn på favoritten / i RP-pluginen, stor tekst, farger
    ("Main Mix", "#E8892B", "#5A2208"),
    ("Mellow Mix", "#5FA8A0", "#163E3A"),
    ("RockIt!", "#D0383B", "#3D0A10"),
    ("Global Mix", "#3F8FD0", "#112E55"),
    ("Serenity", "#7C6BC8", "#241C52"),
]
for stor, c1, c2 in KAN:
    kort = rpkanal(stor, c1, c2)
    for navn in (stor, f"{stor} - FLAC Interactive", f"{stor} - FLAC", f"Radio Paradise {stor}"):
        kort.save(os.path.join(UT, L.slug(navn) + ".png"))
    print(stor, L.slug(stor + " - FLAC Interactive"))
