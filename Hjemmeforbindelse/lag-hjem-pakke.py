# Usage:
#   python lag-hjem-pakke.py                             -> %TEMP%\hjem-touch.tar (Hjemmeforbindelse + MineFunksjoner + lokalt/hjem.conf)
#   python lag-hjem-pakke.py --radio [--hjem-conf PATH]  -> %TEMP%\hjem-radio.tar (Hjemmeforbindelse + RadioLock + hjem.conf)
import argparse
import io
import os
import pathlib
import tarfile

ap = argparse.ArgumentParser(description="Build Home Connection tar package for Squeezebox Touch or Radio")
ap.add_argument("--radio", action="store_true", help="Build Squeezebox Radio package (with RadioLock instead of MineFunksjoner)")
ap.add_argument("--hjem-conf", type=pathlib.Path, default=None, help="Path to local hjem.conf (defaults to Hjemmeforbindelse/lokalt/hjem.conf)")
args = ap.parse_args()

h = pathlib.Path(__file__).resolve().parent
rot = h.parent
d = {}
for n in ("HjemmeforbindelseApplet.lua", "HjemmeforbindelseMeta.lua", "strings.txt"):
    d["Hjemmeforbindelse/" + n] = (h / n).read_bytes()

if args.radio:
    for p in (rot / "RadioApplets" / "RadioLock").iterdir():
        if p.is_file():
            d["RadioLock/" + p.name] = p.read_bytes()
else:
    for p in (rot / "MineFunksjoner").iterdir():
        if p.is_file():
            d["MineFunksjoner/" + p.name] = p.read_bytes()

for p in (h / "system").iterdir():
    if p.is_file():
        d[p.name] = p.read_bytes()

conf_path = args.hjem_conf if args.hjem_conf else (h / "lokalt" / "hjem.conf")
d["hjem.conf"] = conf_path.read_bytes()
d = {n: b.replace(b"\r\n", b"\n") for n, b in d.items()}

out_name = "hjem-radio.tar" if args.radio else "hjem-touch.tar"
ut = pathlib.Path(os.environ["TEMP"]) / out_name
with tarfile.open(ut, "w", format=tarfile.USTAR_FORMAT) as t:
    for n, b in d.items():
        i = tarfile.TarInfo(n)
        i.size = len(b)
        i.mode = 0o755 if n.endswith(".sh") else 0o644
        t.addfile(i, io.BytesIO(b))
print("OK", len(d), "filer", ut)
