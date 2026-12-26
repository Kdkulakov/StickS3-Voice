#!/usr/bin/env python3
"""Build the StickS3 glyph subset from IBM Plex Sans SemiBold and Pillow.

Source: https://github.com/IBM/plex/tree/master/packages/plex-sans/fonts/complete/ttf
"""
import argparse
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont


RANGES = ((32, 126), (0x00B0, 0x00B0), (0x00B7, 0x00B7), (0x0401, 0x0451), (0x2014, 0x2014), (0x2026, 0x2026))


def rasterize(font, char):
    left, top, right, bottom = font.getbbox(char, anchor="ls")
    width, height = right - left, bottom - top
    advance = round(font.getlength(char))
    if width == 0 or height == 0:
        return b"", (0, 0, advance, 0, 0)
    glyph = Image.new("L", (width, height))
    ImageDraw.Draw(glyph).text((-left, -top), char, font=font, fill=255, anchor="ls")
    flags = [int(pixel >= 100) for pixel in glyph.tobytes()]
    flags.extend([0] * (-len(flags) % 8))
    bitmap = bytes(sum(flags[i + j] << (7 - j) for j in range(8)) for i in range(0, len(flags), 8))
    return bitmap, (width, height, advance, left, top)


def make_font(path, name, size):
    font = ImageFont.truetype(str(path), size=size)
    bitmap = bytearray()
    glyphs = []
    for start, end in RANGES:
        for codepoint in range(start, end + 1):
            data, metric = rasterize(font, chr(codepoint))
            glyphs.append("    {" + ", ".join(map(str, (len(bitmap), *metric))) + "},")
            bitmap.extend(data)
    lines = [f"inline constexpr uint8_t {name}Bitmap[] = {{"]
    for i in range(0, len(bitmap), 16):
        lines.append("    " + ", ".join(f"0x{b:02x}" for b in bitmap[i:i + 16]) + ",")
    lines += ["};", f"inline constexpr lgfx::GFXglyph {name}Glyphs[] = {{", *glyphs, "};"]
    lines += [f"inline const lgfx::GFXfont {name}(",
              f"    const_cast<uint8_t*>({name}Bitmap), const_cast<lgfx::GFXglyph*>({name}Glyphs),",
              f"    32, {RANGES[-1][1]:#06x}, {size + 2}, {len(RANGES)}, const_cast<lgfx::EncodeRange*>(ranges));", ""]
    return lines


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("font", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    lines = ["#pragma once", "", "// Rasterized IBM Plex Sans SemiBold. See firmware/fonts/OFL-IBM-Plex.txt.",
             "namespace displayFont {", "inline constexpr lgfx::EncodeRange ranges[] = {"]
    base = 0
    for start, end in RANGES:
        lines.append(f"    {{{start:#06x}, {end:#06x}, {base}}},")
        base += end - start + 1
    lines += ["};", ""]
    for name, size in (("compact", 14), ("body", 17), ("heading", 21)):
        lines += make_font(args.font, name, size)
    args.output.write_text("\n".join(lines + ["}", ""]))


if __name__ == "__main__":
    main()
