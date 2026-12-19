# python lag-pakke.py <mac> [nokkel.pub]  (bygger komplett TRM 2.0 Touch-pakke)
import io, os, pathlib, re, sys, tarfile
mac = sys.argv[1].lower()
nok = sys.argv[2] if len(sys.argv) > 2 else None
sk = ['TileFavorites', 'YrWeather', 'Bilderamme']
assert re.fullmatch('([0-9a-f]{2}:){5}[0-9a-f]{2}', mac), 'MAC'
rot = pathlib.Path(__file__).resolve().parent.parent
f = {}
for d in ('TileFavorites', 'TrmApp', 'YrWeather', 'Bilderamme', 'MineFunksjoner', 'Nattsenking', 'Vekkerskjerm'):
    for p in sorted((rot / d).rglob('*')):
        if p.is_file():
            f[p.relative_to(rot).as_posix()] = p
f['inst.sh'] = rot / 'verktoy' / 'inst.sh'
d = {n: p.read_bytes() for n, p in f.items()}
d = {n: b.replace(b'\r\n', b'\n') if n.endswith(('.lua', '.txt', '.sh')) else b for n, b in d.items()}
d['valg.txt'] = f'MAC={mac}\nSPILLER={sk[0]}\nSTOPPET={sk[1]}\nAV={sk[2]}\n'.encode()
if nok:
    d['nokkel.pub'] = pathlib.Path(nok).read_bytes().replace(b'\r\n', b'\n')
ut = pathlib.Path(os.environ['TEMP']) / 'altiett-touch.tar'
with tarfile.open(ut, 'w', format=tarfile.USTAR_FORMAT) as t:
    for n, b in d.items():
        i = tarfile.TarInfo(n); i.size = len(b); i.mode = 0o644; t.addfile(i, io.BytesIO(b))
with tarfile.open(ut) as t:
    for m in t:
        b = t.extractfile(m).read()
        assert b == d[m.name], m.name
        if m.name in f and m.name.endswith('.png'):
            assert b == f[m.name].read_bytes() and b[:4] == b'\x89PNG', m.name
print('OK', len(d), 'filer', ut.stat().st_size, 'byte', ut)
