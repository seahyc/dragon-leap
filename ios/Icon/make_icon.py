#!/usr/bin/env python3
"""Draws the iPhone app icon: the Mac icon's dragon, leaping, in the Mac palette. Writes light, dark and tinted
1024x1024 PNGs (full bleed, no transparency: iOS rounds the corners) into ../App/Assets.xcassets/AppIcon.appiconset.
Needs rsvg-convert (brew install librsvg).   Usage: make_icon.py [outdir]"""
import subprocess, sys, tempfile, os
from pathlib import Path

DRAGON = """
<g id="dragon" transform="translate(530 520) rotate(-13) scale(0.9) translate(-512 -585)">
  <g stroke="{horn}" stroke-width="46" stroke-linecap="round" fill="none">
    <path d="M327 224 L395 385"/><path d="M272 281 L350 298"/>
    <path d="M697 224 L629 385"/><path d="M752 281 L674 298"/>
  </g>
  <g fill="{horn}">
    <polygon points="202,421 319,444 333,600 236,651 292,580 185,537 278,497"/>
    <polygon points="822,421 705,444 691,600 788,651 732,580 839,537 746,497"/>
  </g>
  <g stroke="{whisker}" stroke-width="30" stroke-linecap="round" fill="none">
    <path d="M178 815 C146 700 262 660 352 712"/><path d="M846 815 C878 700 762 660 672 712"/>
  </g>
  <ellipse cx="512" cy="560" rx="219" ry="186" fill="url(#head)"/>
  <circle cx="512" cy="424" r="30" fill="{dot}"/>
  <circle cx="420" cy="559" r="53" fill="{eye}"/><circle cx="604" cy="559" r="53" fill="{eye}"/>
  <circle cx="438" cy="538" r="19" fill="{glint}"/><circle cx="622" cy="538" r="19" fill="{glint}"/>
  <ellipse cx="512" cy="709" rx="161" ry="115" fill="{muzzle}"/>
  <ellipse cx="358" cy="647" rx="35" ry="21" fill="{cheek}"/><ellipse cx="666" cy="647" rx="35" ry="21" fill="{cheek}"/>
  <circle cx="470" cy="713" r="16" fill="{nose}"/><circle cx="553" cy="713" r="16" fill="{nose}"/>
  <path d="M472 764 Q512 792 550 764" stroke="{nose}" stroke-width="15" stroke-linecap="round" fill="none"/>
</g>
"""

# The leap: the dragon rises out of waves, with speed streaks trailing behind it.
SCENE = """<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
<defs>
  <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{bg0}"/><stop offset="1" stop-color="{bg1}"/></linearGradient>
  <linearGradient id="head" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{head0}"/><stop offset="1" stop-color="{head1}"/></linearGradient>
</defs>
<rect width="1024" height="1024" fill="url(#bg)"/>
<g stroke="{trail}" stroke-linecap="round" fill="none">
  <path d="M120 470 C 190 400 250 330 330 290" stroke-width="22" opacity="0.55"/>
  <path d="M70 600 C 150 520 215 440 300 380" stroke-width="16" opacity="0.38"/>
  <path d="M150 340 C 205 300 250 262 300 238" stroke-width="12" opacity="0.30"/>
  <path d="M640 168 C 670 108 745 118 775 166 C 805 112 880 124 892 172" stroke-width="22" opacity="0.5"/>
</g>
{dragon}
<g stroke="{wave}" stroke-linecap="round" fill="none">
  <path d="M-20 960 C 90 915 190 915 300 960 C 410 1005 510 1005 620 960 C 730 915 830 915 940 960 C 990 980 1020 982 1044 972" stroke-width="30" opacity="{wave_op}"/>
  <path d="M-20 1018 C 90 982 190 982 300 1018 C 410 1054 510 1054 620 1018 C 730 982 830 982 940 1018" stroke-width="24" opacity="{wave_op2}"/>
</g>
</svg>"""

PALETTES = {
  # the Mac icon's palette
  "light": dict(bg0="#E0293C", bg1="#9C0F1F", head0="#FDD87C", head1="#F5B64C", horn="#F7A829", whisker="#FDE08A", dot="#DE2A3B",
                eye="#2B1A14", glint="#FFFFFF", muzzle="#FDE7A6", cheek="#FF9C91", nose="#B5651D", trail="#FFFFFF", wave="#F7A829", wave_op="0.85", wave_op2="0.5"),
  # dark: the red goes deep so the icon sits quietly on a dark home screen; the dragon keeps its gold
  "dark": dict(bg0="#3B0C14", bg1="#14060A", head0="#FDD87C", head1="#F5B64C", horn="#F7A829", whisker="#FDE08A", dot="#DE2A3B",
               eye="#2B1A14", glint="#FFFFFF", muzzle="#FDE7A6", cheek="#FF9C91", nose="#B5651D", trail="#FFFFFF", wave="#F7A829", wave_op="0.7", wave_op2="0.4"),
  # tinted: greys only; iOS maps their brightness onto the user's tint colour
  "tinted": dict(bg0="#1A1A1A", bg1="#000000", head0="#F2F2F2", head1="#CFCFCF", horn="#E0E0E0", whisker="#F2F2F2", dot="#7A7A7A",
                 eye="#111111", glint="#FFFFFF", muzzle="#FFFFFF", cheek="#B0B0B0", nose="#6A6A6A", trail="#FFFFFF", wave="#E0E0E0", wave_op="0.8", wave_op2="0.45"),
}

def render(name, out):
    p = PALETTES[name]
    svg = SCENE.format(dragon=DRAGON.format(**p), **p)
    with tempfile.NamedTemporaryFile("w", suffix=".svg", delete=False) as f:
        f.write(svg)
    subprocess.run(["rsvg-convert", "-w", "1024", "-h", "1024", "-o", str(out), f.name], check=True)
    os.unlink(f.name)

if __name__ == "__main__":
    out = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "App/Assets.xcassets/AppIcon.appiconset"
    out.mkdir(parents=True, exist_ok=True)
    for n in PALETTES:
        render(n, out / f"icon-{n}.png")
        print(out / f"icon-{n}.png")
