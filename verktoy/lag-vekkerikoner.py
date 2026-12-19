# Tegner vekkerskjermens to glasskort (egen tegning, svart-hvitt, samme glass som flisene)
import math, pathlib
from PIL import Image, ImageDraw, ImageFilter
rot = pathlib.Path(__file__).resolve().parent.parent / 'Vekkerskjerm' / 'bilder'
W, H, S, R = 228, 180, 4, 22
BG = (16, 20, 24)
def maske(w, h, r):
    m = Image.new('L', (w, h), 0); ImageDraw.Draw(m).rounded_rectangle([0, 0, w - 1, h - 1], r, fill=255); return m
def glass(w, h, r):
    """Samme flytende glass som de nye flisene (lag-glasskort.py): glans, frostet flekk, kantlys og speilstripe."""
    g = Image.new('RGBA', (w, h), (0, 0, 0, 0))
    fl = Image.new('RGBA', (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(fl).ellipse([-w * .2, -h * .5, w * .6, h * .6], fill=(255, 255, 255, 34))
    g.alpha_composite(fl.filter(ImageFilter.GaussianBlur(S * 14)))
    gl = Image.new('RGBA', (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(gl).ellipse([-w * .35, -h * 1.1, w * 1.35, h * .42], fill=(255, 255, 255, 46))
    g.alpha_composite(gl.filter(ImageFilter.GaussianBlur(S * 5)))
    sk = Image.new('RGBA', (w, h), (0, 0, 0, 0)); ImageDraw.Draw(sk).rectangle([0, h * .72, w, h], fill=(0, 0, 0, 80))
    g.alpha_composite(sk.filter(ImageFilter.GaussianBlur(S * 9)))
    kant = Image.new('RGBA', (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(kant).rounded_rectangle([S, S, w - 1 - S, h - 1 - S], r - S, outline=(255, 255, 255, 255), width=int(1.5 * S))
    gx = Image.linear_gradient('L').rotate(90).resize((w, h))   # 255 til venstre, 0 til høyre
    gy = Image.linear_gradient('L').resize((w, h))               # 0 øverst, 255 nederst
    from PIL import ImageChops
    grad = ImageChops.add(gy.point(lambda v: int(v * .55)), ImageChops.invert(gx).point(lambda v: int(v * .45))).point(lambda v: int(190 - v * 0.65))
    kant.putalpha(Image.composite(grad, Image.new('L', (w, h), 0), kant.split()[3]))
    g.alpha_composite(kant)
    sp = Image.new('RGBA', (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(sp).rounded_rectangle([r * .6, 3 * S, w - r * .6, 5 * S], 2 * S, fill=(255, 255, 255, 60))
    g.alpha_composite(sp.filter(ImageFilter.GaussianBlur(S)))
    return g
def klokke(d, cx, cy, bolger):
    hv, t = (245, 245, 245, 255), 5 * S
    rund = lambda x, y, r: d.ellipse((x - r, y - r, x + r, y + r), fill=hv)
    def strek(x1, y1, x2, y2):
        d.line((x1, y1, x2, y2), fill=hv, width=t); rund(x1, y1, t / 2); rund(x2, y2, t / 2)
    def bue(r, a, b, x=cx, y=cy):
        d.arc((x - r, y - r, x + r, y + r), a, b, fill=hv, width=t)
        for v in (a, b):
            m = math.radians(v); rund(x + (r - t / 2) * math.cos(m), y + (r - t / 2) * math.sin(m), t / 2)
    K = 33 * S
    d.ellipse((cx - K, cy - K, cx + K, cy + K), outline=hv, width=t)
    strek(cx, cy - 17 * S, cx, cy); strek(cx, cy, cx + 12 * S, cy + 7 * S)          # visere
    for s in (-1, 1):
        strek(cx + s * 22 * S, cy + 28 * S, cx + s * 29 * S, cy + 37 * S)            # føtter
        bue(17 * S, *((190, 330) if s < 0 else (210, 350)), x=cx + s * 27 * S, y=cy - 25 * S)   # bjeller
    strek(cx, cy - 41 * S, cx, cy - 34 * S)
    if bolger:
        for r in (54, 68):
            bue(r * S, -24, 24); bue(r * S, 156, 204)
def kort(navn, bolger, trykt):
    w, h, r = W * S, H * S, R * S
    g = Image.new('RGB', (w, h)); a, b = ((104, 20) if trykt else (66, 18)); ImageDraw.Draw(g)
    for y in range(h):
        v = int(a + (b - a) * y / h); ImageDraw.Draw(g).line((0, y, w, y), fill=(v, v, v))
    g = g.convert('RGBA')
    ik = Image.new('RGBA', (w, h), (0, 0, 0, 0)); klokke(ImageDraw.Draw(ik), w // 2, 68 * S, bolger)
    skygge = Image.new('RGBA', (w, h), (0, 0, 0, 0)); skygge.paste((0, 0, 0, 120), (0, 3 * S), ik)
    g.alpha_composite(skygge.filter(ImageFilter.GaussianBlur(S * 2)))
    g.alpha_composite(ik)
    g.alpha_composite(glass(w, h, r))
    ut = Image.new('RGB', (w, h), BG); ut.paste(g.convert('RGB'), (0, 0), maske(w, h, r))
    ut.resize((W, H), Image.LANCZOS).save(rot / (navn + ('_trykt' if trykt else '') + '.png'))
for t in (False, True):
    kort('slumre', True, t); kort('av', False, t)
