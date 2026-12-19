# -*- coding: utf-8 -*-
"""Kopierer flisekortene til TrmTouchBoard, så layoutsiden og fjernkontrollen har bildene i plugin-zipen.

Kjør etter lag-glasskort.py og lag-rp-kort.py:  python verktoy/kopier-kort.py
Med --sjekk kontrolleres bare at kopien er lik (feilkode 1 hvis ikke).
"""
import json, pathlib, shutil, sys

ROT = pathlib.Path(__file__).resolve().parent.parent
FRA = ROT / "TileFavorites" / "logos"
TIL = ROT / "Plugin" / "TrmTouchBoard" / "HTML" / "EN" / "plugins" / "TrmTouchBoard" / "html" / "logos"

kort = sorted(p.name for p in FRA.glob("*.png"))
liste = json.dumps([n[:-4] for n in kort], ensure_ascii=True, indent=0) + "\n"

if "--sjekk" in sys.argv:
    lik = (TIL / "logos.json").is_file() and (TIL / "logos.json").read_text(encoding="utf-8") == liste
    lik = lik and sorted(p.name for p in TIL.glob("*.png")) == kort
    lik = lik and all((TIL / n).read_bytes() == (FRA / n).read_bytes() for n in kort)
    print(f"{len(kort)} kort:", "like" if lik else "IKKE like, kjør verktoy/kopier-kort.py")
    sys.exit(0 if lik else 1)

if TIL.exists():
    shutil.rmtree(TIL)
TIL.mkdir(parents=True)
for n in kort:
    shutil.copyfile(FRA / n, TIL / n)
(TIL / "logos.json").write_bytes(liste.encode("utf-8"))
print(f"{len(kort)} kort kopiert til {TIL}")
