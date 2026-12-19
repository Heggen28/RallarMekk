# python lag-hjem-pakke.py  -> %TEMP%\hjem-touch.tar (Hjemmeforbindelse + MineFunksjoner + lokalt/hjem.conf)
import io, os, pathlib, tarfile
h = pathlib.Path(__file__).resolve().parent; rot = h.parent
d = {}
for n in ('HjemmeforbindelseApplet.lua', 'HjemmeforbindelseMeta.lua', 'strings.txt'):
    d['Hjemmeforbindelse/' + n] = (h / n).read_bytes()
for p in (rot / 'MineFunksjoner').iterdir():
    d['MineFunksjoner/' + p.name] = p.read_bytes()
for p in (h / 'system').iterdir():
    d[p.name] = p.read_bytes()
d['hjem.conf'] = (h / 'lokalt' / 'hjem.conf').read_bytes()
d = {n: b.replace(b'\r\n', b'\n') for n, b in d.items()}
ut = pathlib.Path(os.environ['TEMP']) / 'hjem-touch.tar'
with tarfile.open(ut, 'w', format=tarfile.USTAR_FORMAT) as t:
    for n, b in d.items():
        i = tarfile.TarInfo(n); i.size = len(b); i.mode = 0o755 if n.endswith('.sh') else 0o644; t.addfile(i, io.BytesIO(b))
print('OK', len(d), 'filer', ut)
