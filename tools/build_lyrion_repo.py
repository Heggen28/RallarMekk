# -*- coding: utf-8 -*-
"""
Packages all Lyrion server plugins in Plugin/ into dist/<Plugin>-<version>.zip
with single root directory <Plugin>/..., verifies install.xml inside every archive,
computes SHA-1 (for Lyrion Extension Downloader) and SHA-256 checksums, and emits
dist/repo.xml.

It also builds the Squeezebox Touch package TouchRallarMekk-<version>.zip (the seven Touch
applets plus a first-boot setup script) and bundles it, with applets/manifest.json, inside the
TrmTouchBoard plugin. TrmTouchBoard offers it to every Touch in Settings > Advanced > Applet
Installer and serves the zip over plain HTTP from Lyrion, because SqueezePlay cannot download
from GitHub (no HTTPS). It is therefore not listed as an <applet> in repo.xml.

Usage:
  python tools/build_lyrion_repo.py [--repo-slug owner/rallarmekk] [--tag v0.9.0-beta.2]
"""
import argparse
import gzip
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import xml.etree.ElementTree as ET
import zipfile
from pathlib import Path
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parent.parent
PLUGINS_DIR = ROOT / "Plugin"
DIST_DIR = ROOT / "dist"

TEXT_EXTENSIONS = {".pm", ".xml", ".txt", ".html", ".htm", ".js", ".css", ".sh", ".lua", ".json"}

# Squeezebox Touch package (Applet Installer): the applets verktoy/inst.sh also installs by SSH
TOUCH_PACKAGE = "TouchRallarMekk"
TOUCH_APPLETS = ["TileFavorites", "TrmApp", "YrWeather", "Bilderamme", "MineFunksjoner", "Nattsenking", "Vekkerskjerm"]
TOUCH_HOST_PLUGIN = "TrmTouchBoard"

# Chromecast bridge: a Go program, built from TrmCast/daemon for every platform and packed in TrmCast/Bin
CAST_PLUGIN = "TrmCast"
CAST_SOURCE = ROOT / "TrmCast"
CAST_TARGETS = [  # file name, GOOS, GOARCH, GOARM
    ("trmcast-linux-aarch64", "linux", "arm64", ""),
    ("trmcast-linux-x86_64", "linux", "amd64", ""),
    ("trmcast-linux-armv7", "linux", "arm", "7"),
    ("trmcast-linux-armv6", "linux", "arm", "6"),
    ("trmcast-linux-x86", "linux", "386", ""),
    ("trmcast-macos-arm64", "darwin", "arm64", ""),
    ("trmcast-macos-x86_64", "darwin", "amd64", ""),
    ("trmcast-freebsd-x86_64", "freebsd", "amd64", ""),
    ("trmcast.exe", "windows", "amd64", ""),
]
ZIP_DATE = (2026, 12, 19, 12, 0, 0)
EXCLUDED_SUFFIXES = {".pyc", ".pyo", ".bak", ".tmp"}


def parse_install_xml(path: Path) -> dict[str, str]:
    tree = ET.fromstring(path.read_text(encoding="utf-8"))
    def txt(tag: str, default: str = "") -> str:
        el = tree.find(tag)
        return el.text.strip() if (el is not None and el.text) else default

    target = tree.find("targetApplication")
    min_ver = "8.0"
    max_ver = "*"
    if target is not None:
        m1 = target.find("minVersion")
        m2 = target.find("maxVersion")
        if m1 is not None and m1.text:
            min_ver = m1.text.strip()
        if m2 is not None and m2.text:
            max_ver = m2.text.strip()

    return {
        "name_token": txt("name"),
        "version": txt("version", "1.0.0"),
        "desc_token": txt("description"),
        "creator": txt("creator", "RallarMekk"),
        "icon": txt("icon"),
        "min_target": min_ver,
        "max_target": max_ver,
    }


def parse_strings(path: Path) -> dict[str, dict[str, str]]:
    out: dict[str, dict[str, str]] = {}
    if not path.is_file():
        return out
    cur_token = ""
    for line in path.read_text(encoding="utf-8").splitlines():
        if line and not line.startswith(("\t", " ")):
            cur_token = line.strip()
            out.setdefault(cur_token, {})
        elif cur_token:
            m = re.match(r"^\s+([A-Z]{2})\s+(.+)$", line)
            if m:
                out[cur_token][m.group(1)] = m.group(2).strip()
    return out


def _file_bytes(file_path: Path) -> bytes:
    data = file_path.read_bytes()
    if file_path.suffix.lower() in TEXT_EXTENSIONS:
        data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    return data


def build_touch_package(version: str, zip_path: Path) -> str:
    """Zip for SqueezePlay's Applet Installer. It is unpacked into applets/<name>/, entries are
    relative to that folder. The installer on the Touch crashes on the first entry after a folder
    entry, and cannot write files in folders it has not created, so the zip must be flat: the
    applets are packed in pakke.tar.gz, which oppsett.sh unpacks. Returns the SHA-1 of the zip."""
    src = ROOT / TOUCH_PACKAGE
    entries: list[tuple[str, bytes]] = []
    for name in (f"{TOUCH_PACKAGE}Meta.lua", f"{TOUCH_PACKAGE}Applet.lua", "strings.txt", "oppsett.sh"):
        entries.append((name, _file_bytes(src / name)))

    tar_raw = io.BytesIO()
    with tarfile.open(fileobj=tar_raw, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        for applet in TOUCH_APPLETS:
            adir = ROOT / applet
            for need in (f"{applet}Applet.lua", f"{applet}Meta.lua"):
                if not (adir / need).is_file():
                    raise RuntimeError(f"Touch applet {applet} is missing {need}")
            for file_path in [adir, *sorted(adir.rglob("*"))]:
                if file_path.suffix.lower() in EXCLUDED_SUFFIXES or "__pycache__" in file_path.parts:
                    continue
                ti = tarfile.TarInfo(file_path.relative_to(ROOT).as_posix())
                ti.mtime = 1797681600  # fixed date, so equal sources give an equal checksum
                if file_path.is_dir():
                    ti.type, ti.mode = tarfile.DIRTYPE, 0o755
                    tf.addfile(ti)
                else:
                    data = _file_bytes(file_path)
                    ti.size, ti.mode = len(data), 0o644
                    tf.addfile(ti, io.BytesIO(data))
    entries.append(("pakke.tar.gz", gzip.compress(tar_raw.getvalue(), compresslevel=9, mtime=0)))

    with zipfile.ZipFile(zip_path, "w") as zf:
        for name, data in entries:
            zi = zipfile.ZipInfo(name, date_time=ZIP_DATE)
            zi.external_attr = 0o100644 << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(zi, data, compresslevel=9)

    with zipfile.ZipFile(zip_path, "r") as zf:
        if zf.testzip() is not None:
            raise RuntimeError(f"Corrupt {zip_path.name}")
        names = zf.namelist()
        for need in (f"{TOUCH_PACKAGE}Meta.lua", "oppsett.sh", "pakke.tar.gz"):
            if need not in names:
                raise RuntimeError(f"{zip_path.name} is missing {need}")
        for info in zf.infolist():
            if info.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
                raise RuntimeError(f"{info.filename}: compression not supported by SqueezePlay")
            if "/" in info.filename:
                raise RuntimeError(f"{info.filename}: the installer on the Touch cannot handle folders")

    return hashlib.sha1(zip_path.read_bytes()).hexdigest()


def build_cast_binaries(version: str) -> dict[str, bytes]:
    """Builds the Chromecast bridge and checks that every file equals the tested one (Bin.sha256).
    The build is reproducible, but only with the Go version that made Bin.sha256."""
    config = (CAST_SOURCE / "daemon/internal/config/config.go").read_text(encoding="utf-8")
    if f'const Version = "{version}"' not in config:
        raise RuntimeError(f"{CAST_PLUGIN}: install.xml and config.go have different versions")
    expected = dict(reversed(line.split()) for line in
                    (CAST_SOURCE / "Bin.sha256").read_text(encoding="utf-8").splitlines() if line.strip())
    out: dict[str, bytes] = {}
    with tempfile.TemporaryDirectory() as tmp:
        for name, goos, goarch, goarm in CAST_TARGETS:
            target = Path(tmp) / name
            env = {**os.environ, "CGO_ENABLED": "0", "GOOS": goos, "GOARCH": goarch, "GOARM": goarm}
            subprocess.run(["go", "build", "-trimpath", "-buildvcs=false", "-ldflags", "-s -w",
                            "-o", str(target), "./cmd/trmcast"],
                           cwd=CAST_SOURCE / "daemon", env=env, check=True)
            data = target.read_bytes()
            if hashlib.sha256(data).hexdigest() != expected.get(name):
                raise RuntimeError(f"{name} differs from the tested file in TrmCast/Bin.sha256")
            out[f"Bin/{name}"] = data
    print(f"Built {len(out)} {CAST_PLUGIN} binaries, all equal to the tested files")
    return out


def package_plugin(plugin_dir: Path, zip_path: Path, extra: dict[str, bytes] | None = None) -> tuple[str, str]:
    files_to_pack: list[tuple[str, bytes, bool]] = []
    dirs_to_pack: set[str] = {f"{plugin_dir.name}/"}

    def _register_parents(arcname: str) -> None:
        parts = arcname.split("/")[:-1]
        for i in range(1, len(parts) + 1):
            dirs_to_pack.add("/".join(parts[:i]) + "/")

    for file_path in sorted(plugin_dir.rglob("*")):
        if not file_path.is_file():
            continue
        if file_path.suffix.lower() in EXCLUDED_SUFFIXES or "__pycache__" in file_path.parts:
            continue
        arcname = f"{plugin_dir.name}/{file_path.relative_to(plugin_dir).as_posix()}"
        _register_parents(arcname)
        data = file_path.read_bytes()
        if file_path.suffix.lower() in TEXT_EXTENSIONS:
            data = data.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
        files_to_pack.append((arcname, data, file_path.suffix == ".sh"))

    for rel, data in sorted((extra or {}).items()):
        arcname = f"{plugin_dir.name}/{rel.replace(chr(92), '/')}"
        _register_parents(arcname)
        files_to_pack.append((arcname, data, False))

    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for dir_arc in sorted(dirs_to_pack):
            zdir = zipfile.ZipInfo(dir_arc, date_time=ZIP_DATE)
            zdir.external_attr = (0o040755 << 16) | 0x10
            zdir.compress_type = zipfile.ZIP_STORED
            zf.writestr(zdir, b"")
        for arcname, data, is_exec in files_to_pack:
            zi = zipfile.ZipInfo(arcname, date_time=ZIP_DATE)
            zi.external_attr = (0o100755 if is_exec else 0o100644) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            zf.writestr(zi, data)

    # Verify archive contains <Plugin>/install.xml
    expected_install = f"{plugin_dir.name}/install.xml"
    with zipfile.ZipFile(zip_path, "r") as zf:
        names = zf.namelist()
        if expected_install not in names:
            raise RuntimeError(f"Zip {zip_path.name} missing required {expected_install}")
        ET.fromstring(zf.read(expected_install).decode("utf-8"))

    raw = zip_path.read_bytes()
    return hashlib.sha1(raw).hexdigest(), hashlib.sha256(raw).hexdigest()


def main() -> None:
    parser = argparse.ArgumentParser(description="Build Lyrion plugin zips and repo.xml")
    parser.add_argument(
        "--repo-slug",
        default=os.environ.get("GITHUB_REPOSITORY", "Heggen28/RallarMekk"),
        help="GitHub owner/repo slug used in release download URLs",
    )
    parser.add_argument(
        "--tag",
        default=os.environ.get("GITHUB_REF_NAME", "v0.9.0-beta.2"),
        help="Release tag used in release download URLs",
    )
    args = parser.parse_args()

    if DIST_DIR.exists():
        shutil.rmtree(DIST_DIR)
    DIST_DIR.mkdir(parents=True, exist_ok=True)

    plugins = sorted(d for d in PLUGINS_DIR.iterdir() if d.is_dir() and (d / "install.xml").is_file())
    if not plugins:
        raise RuntimeError(f"No plugins found under {PLUGINS_DIR}")

    plugin_entries = []
    sha256_lines = []

    # Squeezebox Touch package, bundled into the TrmTouchBoard plugin
    touch_version = args.tag[1:] if args.tag.startswith("v") else args.tag
    touch_zip_name = f"{TOUCH_PACKAGE}-{touch_version}.zip"
    touch_zip_path = DIST_DIR / touch_zip_name
    touch_sha1 = build_touch_package(touch_version, touch_zip_path)
    touch_raw = touch_zip_path.read_bytes()
    sha256_lines.append(f"{hashlib.sha256(touch_raw).hexdigest()}  {touch_zip_name}")
    touch_strings = parse_strings(ROOT / TOUCH_PACKAGE / "strings.txt").get("TRM_TITLE", {})
    manifest = [{
        "name": TOUCH_PACKAGE,
        "version": touch_version,
        "file": touch_zip_name,
        "sha": touch_sha1,
        "target": "fab4",
        "minTarget": "7.7",
        "maxTarget": "*",
        "title": {"EN": touch_strings.get("EN", "RallarMekk"),
                  "NO": touch_strings.get("NO", "RallarMekk")},
        "desc": {"EN": "Tiles, weather, photo frame, alarm screen and night dimming for Squeezebox Touch. "
                       "Sets itself up and restarts the Touch once.",
                 "NO": "Fliser, vær, bilderamme, vekkerskjerm og nattsenking for Squeezebox Touch. "
                       "Setter seg opp selv og starter Touch-en på nytt én gang."},
        "creator": "RallarMekk",
    }]
    touch_extra = {
        f"applets/{touch_zip_name}": touch_raw,
        "applets/manifest.json": (json.dumps(manifest, ensure_ascii=False, indent=1) + "\n").encode("utf-8"),
    }
    print(f"Packaged {touch_zip_name} for Squeezebox Touch (sha1={touch_sha1[:12]}...)")

    for pdir in plugins:
        meta = parse_install_xml(pdir / "install.xml")
        strs = parse_strings(pdir / "strings.txt")

        tmap = strs.get(meta["name_token"], {})
        dmap = strs.get(meta["desc_token"], {})
        title_en = tmap.get("EN") or pdir.name
        title_no = tmap.get("NO") or title_en
        desc_en = dmap.get("EN") or title_en
        desc_no = dmap.get("NO") or desc_en

        zip_name = f"{pdir.name}-{meta['version']}.zip"
        zip_path = DIST_DIR / zip_name
        extra = touch_extra if pdir.name == TOUCH_HOST_PLUGIN else None
        if pdir.name == CAST_PLUGIN:
            extra = build_cast_binaries(meta["version"])
        sha1_hex, sha256_hex = package_plugin(pdir, zip_path, extra)
        sha256_lines.append(f"{sha256_hex}  {zip_name}")

        # The plugin page in Lyrion shows this icon before the plugin is installed
        icon_file = f"HTML/EN/{meta['icon']}"
        if not meta["icon"] or not (pdir / icon_file).is_file():
            raise RuntimeError(f"{pdir.name}: icon in install.xml is missing or not found")
        icon_url = f"https://raw.githubusercontent.com/{args.repo_slug}/{args.tag}/Plugin/{pdir.name}/{icon_file}"
        dl_url = f"https://github.com/{args.repo_slug}/releases/download/{args.tag}/{zip_name}"
        plugin_entries.append(
            f"""    <plugin name="{escape(pdir.name)}" version="{escape(meta['version'])}" minTarget="{escape(meta['min_target'])}" maxTarget="{escape(meta['max_target'])}">
      <title lang="EN">{escape(title_en)}</title>
      <title lang="NO">{escape(title_no)}</title>
      <desc lang="EN">{escape(desc_en)}</desc>
      <desc lang="NO">{escape(desc_no)}</desc>
      <icon>{escape(icon_url)}</icon>
      <url>{escape(dl_url)}</url>
      <sha>{sha1_hex}</sha>
      <creator>{escape(meta['creator'])}</creator>
    </plugin>"""
        )
        print(f"Packaged {zip_name} (sha1={sha1_hex[:12]}...)")

    repo_xml = (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        "<extensions>\n"
        "  <details>\n"
        '    <title lang="EN">RallarMekk Plugins</title>\n'
        '    <title lang="NO">RallarMekk-tillegg</title>\n'
        "  </details>\n"
        "  <plugins>\n"
        + "\n".join(plugin_entries)
        + "\n  </plugins>\n"
        "</extensions>\n"
    )
    ET.fromstring(repo_xml)
    repo_path = DIST_DIR / "repo.xml"
    repo_path.write_bytes(repo_xml.encode("utf-8"))

    sums_path = DIST_DIR / "SHA256SUMS.txt"
    sums_path.write_bytes(("\n".join(sha256_lines) + "\n").encode("utf-8"))
    print(f"Generated {repo_path} with {len(plugins)} plugins.")


if __name__ == "__main__":
    main()
