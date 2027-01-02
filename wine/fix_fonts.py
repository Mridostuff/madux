#!/usr/bin/env python3
"""Turn relative Wine font registry entries into full Z: paths.

Wine can leave the core fonts in the Fonts keys as bare file names instead of
full paths. Madium then recurses while reading the text scale factor and shows
a pure white window. This reads the prefix's system.reg and writes a .reg file
containing only the entries that need to be corrected.

Usage: fix_fonts.py <system.reg> <font-dir> <output.reg>
"""

import os
import re
import sys

KEYS = [
    r"Software\\Microsoft\\Windows NT\\CurrentVersion\\Fonts",
    r"Software\\Microsoft\\Windows\\CurrentVersion\\Fonts",
    r"Software\\Wow6432Node\\Microsoft\\Windows NT\\CurrentVersion\\Fonts",
    r"Software\\Wow6432Node\\Microsoft\\Windows\\CurrentVersion\\Fonts",
]


def main():
    if len(sys.argv) != 4:
        print(__doc__.strip(), file=sys.stderr)
        return 2

    reg_path, font_dir, out_path = sys.argv[1:4]
    font_dir = os.path.abspath(font_dir)
    text = open(reg_path, encoding="utf-8", errors="replace").read()

    sections = {}
    for match in re.finditer(r"^\[([^\]]+)\](.*?)(?=^\[|\Z)", text, re.M | re.S):
        sections[match.group(1)] = match.group(2)

    entries = []
    seen = set()
    for key in KEYS:
        body = sections.get(key, "")
        values = re.findall(r'^"((?:[^"\\]|\\.)*)"="((?:[^"\\]|\\.)*)"', body, re.M)
        for name, data in values:
            if not data or ":" in data[:2] or data.startswith("\\\\") or data.startswith("/"):
                continue
            filename = data.replace("\\\\", "\\")
            # Font entries are plain file names, never paths with directories.
            if "/" in filename or "\\" in filename:
                continue
            font_path = os.path.join(font_dir, filename)
            entry = (key, name)
            if entry in seen or not os.path.isfile(font_path):
                continue
            seen.add(entry)
            entries.append((key, name, "Z:" + font_path.replace("/", "\\")))

    temp_path = out_path + ".tmp"
    if not entries:
        open(temp_path, "w").close()
    else:
        with open(temp_path, "w", encoding="ascii", errors="replace") as out:
            out.write("Windows Registry Editor Version 5.00\n\n")
            current = None
            for key, name, value in entries:
                if key != current:
                    current = key
                    # .reg section headers need single backslashes; system.reg
                    # stores the hive key names with doubled backslashes.
                    out.write("\n[HKEY_LOCAL_MACHINE\\" + key.replace("\\\\", "\\") + "]\n")
                escaped = value.replace("\\", "\\\\").replace('"', '\\"')
                out.write('"%s"="%s"\n' % (name, escaped))
    os.replace(temp_path, out_path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
