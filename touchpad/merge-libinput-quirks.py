#!/usr/bin/env python3
"""Upsert (or remove) the ThinkPad T15 Gen 1 touchpad sections in a libinput quirks file.

Usage: merge-libinput-quirks.py SRC DST [--remove]

Reads SRC (may be empty), writes DST. Managed sections are replaced in place (or appended if
missing); with --remove they are dropped. All unrelated sections and the preamble are preserved.
If the result is empty, DST is written as an empty file.
"""
import sys

MANAGED_ORDER = [
    "[Synaptics TM3471-020 Pressure Fix]",
    "[ThinkPad T15 Gen 1 SynPS/2 TouchPad Pressure Fix]",
]
MANAGED_BLOCKS = {
    "[Synaptics TM3471-020 Pressure Fix]": [
        "[Synaptics TM3471-020 Pressure Fix]",
        "MatchName=Synaptics TM3471-020",
        "MatchUdevType=touchpad",
        "AttrPressureRange=6:4",
        "AttrPalmPressureThreshold=120",
        "AttrThumbPressureThreshold=60",
    ],
    "[ThinkPad T15 Gen 1 SynPS/2 TouchPad Pressure Fix]": [
        "[ThinkPad T15 Gen 1 SynPS/2 TouchPad Pressure Fix]",
        "MatchName=SynPS/2 Synaptics TouchPad",
        "MatchUdevType=touchpad",
        "MatchDMIModalias=dmi:*:svnLENOVO:*:pvrThinkPadT15Gen1:*",
        "AttrPressureRange=6:4",
        "AttrPalmPressureThreshold=120",
        "AttrThumbPressureThreshold=60",
    ],
}


def trim_blank_edges(block):
    start, end = 0, len(block)
    while start < end and block[start].strip() == "":
        start += 1
    while end > start and block[end - 1].strip() == "":
        end -= 1
    return block[start:end]


def main(argv):
    args = [a for a in argv[1:] if a != "--remove"]
    remove = "--remove" in argv[1:]
    if len(args) != 2:
        sys.stderr.write(__doc__)
        return 2
    src_path, dst_path = args

    with open(src_path, "r", encoding="utf-8", errors="ignore") as f:
        lines = [line.rstrip("\r\n") for line in f]

    preamble = []
    sections = []
    current_header = None
    current_lines = []
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            if current_header is None:
                preamble = current_lines
            else:
                sections.append((current_header, current_lines))
            current_header = stripped
            current_lines = [line]
        else:
            current_lines.append(line)
    if current_header is None:
        preamble = current_lines
    else:
        sections.append((current_header, current_lines))

    out_blocks = []
    trimmed_preamble = trim_blank_edges(preamble)
    if trimmed_preamble:
        out_blocks.append(trimmed_preamble)

    seen_managed = set()
    for header, block in sections:
        if header in MANAGED_BLOCKS:
            if not remove and header not in seen_managed:
                out_blocks.append(MANAGED_BLOCKS[header])
            seen_managed.add(header)
        else:
            trimmed = trim_blank_edges(block)
            if trimmed:
                out_blocks.append(trimmed)

    if not remove:
        for header in MANAGED_ORDER:
            if header not in seen_managed:
                out_blocks.append(MANAGED_BLOCKS[header])

    rendered = "\n\n".join("\n".join(b) for b in out_blocks)
    if rendered:
        rendered += "\n"
    with open(dst_path, "w", encoding="utf-8") as f:
        f.write(rendered)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
