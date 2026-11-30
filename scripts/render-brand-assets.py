#!/usr/bin/env python3
"""Render the checked-in DroidAlly vector artwork with the macOS graphics tools."""

from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parent.parent
BRAND = ROOT / "Brand"
RESOURCES = ROOT / "Resources"
SVG_NS = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG_NS)


def render(source, destination, pixels):
    destination.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["/usr/bin/sips", "-s", "format", "png", "-z", str(pixels), str(pixels), str(source), "--out", str(destination)],
        check=True,
        stdout=subprocess.DEVNULL,
    )


def device_paths():
    root = ET.parse(BRAND / "logo/droidally-mark.svg").getroot()
    return "".join(ET.tostring(child, encoding="unicode") for child in root if child.tag != f"{{{SVG_NS}}}title")


def tile(paths):
    return f"""<defs><linearGradient id="tile" x2="0" y2="1">
  <stop stop-color="#182940"/><stop offset="1" stop-color="#10192d"/>
</linearGradient></defs>
<rect x="2" y="2" width="60" height="60" rx="14" fill="url(#tile)"/>
<g transform="translate(7 7) scale(.78)">{paths}</g>"""


def write_svg(path, body, width, height, title):
    path.write_text(
        f'<svg xmlns="{SVG_NS}" width="{width}" height="{height}" viewBox="0 0 {width} {height}">\n'
        f"<title>{title}</title>\n{body}\n</svg>\n",
        encoding="utf-8",
    )


def main():
    artwork = tile(device_paths())
    web = BRAND / "web"
    web.mkdir(parents=True, exist_ok=True)
    favicon = web / "favicon.svg"
    write_svg(favicon, artwork, 64, 64, "DroidAlly")
    for name, color in (("light", "#10192d"), ("dark", "#eef8f4")):
        body = (
            f"<g>{artwork}</g>"
            f'<text x="80" y="44" fill="{color}" font-family="system-ui, sans-serif" '
            'font-size="38" font-weight="700" letter-spacing="-1.2">DroidAlly</text>'
        )
        write_svg(web / f"droidally-wordmark-{name}.svg", body, 253, 64, "DroidAlly")

    iconset = RESOURCES / "DroidAlly.iconset"
    with tempfile.TemporaryDirectory(prefix="droidally-brand-") as scratch:
        master = Path(scratch) / "master.svg"
        master.write_text(favicon.read_text().replace('width="64" height="64"', 'width="1024" height="1024"', 1))
        for pixels in (16, 32, 128, 256, 512):
            render(master, iconset / f"icon_{pixels}x{pixels}.png", pixels)
            render(master, iconset / f"icon_{pixels}x{pixels}@2x.png", pixels * 2)
    subprocess.run(["/usr/bin/iconutil", "-c", "icns", str(iconset), "-o", str(RESOURCES / "DroidAlly.icns")], check=True)

    for source in sorted((BRAND / "macos").glob("*.svg")):
        render(source, RESOURCES / "SidebarIcons" / f"DroidAllySidebar-{source.stem.lower()}.png", 48)


if __name__ == "__main__":
    main()
