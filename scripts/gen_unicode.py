#!/usr/bin/env python3
"""Generates src/unicode_tables.c3 from the official Unicode Character Database.

Usage: scripts/gen_unicode.py [UCD_DIR]

UCD_DIR defaults to /usr/share/unicode/ucd and must contain
GraphemeBreakProperty.txt (in auxiliary/), DerivedCoreProperties.txt,
EastAsianWidth.txt and emoji/emoji-data.txt. The official
auxiliary/GraphemeBreakTest.txt is copied to test/data/ for the C3 test.
"""
import os
import sys
import shutil
import re

UCD = sys.argv[1] if len(sys.argv) > 1 else "/usr/share/unicode/ucd"
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Grapheme_Cluster_Break classes; the numeric value is stored in bits 0-3.
CLASSES = ["Other", "CR", "LF", "Control", "Extend", "ZWJ", "Regional_Indicator",
           "Prepend", "SpacingMark", "L", "V", "T", "LV", "LVT"]
CLASS_ID = {name: i for i, name in enumerate(CLASSES)}
NAMES = {
    "Other": "GB_OTHER", "CR": "GB_CR", "LF": "GB_LF", "Control": "GB_CONTROL",
    "Extend": "GB_EXTEND", "ZWJ": "GB_ZWJ", "Regional_Indicator": "GB_RI",
    "Prepend": "GB_PREPEND", "SpacingMark": "GB_SPACING_MARK", "L": "GB_L",
    "V": "GB_V", "T": "GB_T", "LV": "GB_LV", "LVT": "GB_LVT",
}
INCBS = ["None", "Consonant", "Linker", "Extend"]


def read_version(path):
    with open(path, encoding="utf-8") as f:
        for line in f:
            if line.startswith("# Version:"):
                return line.split(":", 1)[1].strip()
            m = re.match(r"# \w+-([0-9][0-9.]*)\.txt", line)
            if m:
                return m.group(1)
            if not line.startswith("#"):
                break
    return None


def parse_ranges(path, want=None):
    """Yields (start, end, fields-list) for data lines; optionally keeps field[0] in want."""
    out = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            if ";" not in line:
                continue
            body = line.split("#", 1)[0].strip()
            if not body:
                continue
            parts = [p.strip() for p in body.split(";")]
            rng = parts[0]
            if ".." in rng:
                a, b = rng.split("..")
            else:
                a = b = rng
            if want is not None and parts[1] not in want:
                continue
            out.append((int(a, 16), int(b, 16), parts[1:]))
    out.sort(key=lambda x: x[0])
    return out


def main():
    gbp_path = os.path.join(UCD, "auxiliary", "GraphemeBreakProperty.txt")
    gbt_path = os.path.join(UCD, "auxiliary", "GraphemeBreakTest.txt")
    dcp_path = os.path.join(UCD, "DerivedCoreProperties.txt")
    eaw_path = os.path.join(UCD, "EastAsianWidth.txt")
    emoji_path = os.path.join(UCD, "emoji", "emoji-data.txt")

    version = read_version(gbp_path) or "unknown"
    if not version:
        raise SystemExit("cannot read Unicode version from " + gbp_path)

    # Boundaries of every interval where any property changes.
    cuts = {0, 0x110000}

    def add_cuts(a, b):
        cuts.add(a)
        cuts.add(b + 1)

    gcb_lines = parse_ranges(gbp_path)
    for a, b, f in gcb_lines:
        assert f[0] in CLASS_ID, f
        add_cuts(a, b)

    ext_ranges = []
    ep_ranges = []
    em_ranges = []
    for a, b, f in parse_ranges(emoji_path):
        if f[0] == "Extended_Pictographic":
            ext_ranges.append((a, b))
            add_cuts(a, b)
        elif f[0] == "Emoji_Presentation":
            ep_ranges.append((a, b))
            add_cuts(a, b)
        elif f[0] == "Emoji_Modifier":
            em_ranges.append((a, b))

    incb_ranges = []
    for a, b, f in parse_ranges(dcp_path):
        if len(f) >= 2 and f[0] == "InCB":
            v = f[1]
            assert v in INCBS, f
            incb_ranges.append((a, b, INCBS.index(v)))
            add_cuts(a, b)

    eaw_ranges = []
    for a, b, f in parse_ranges(eaw_path):
        v = f[0]
        if v != "N":
            eaw_ranges.append((a, b, v))
            if v in ("W", "F", "H"):
                add_cuts(a, b)

    brk = sorted(cuts)

    out_ranges = []

    bounds = sorted(cuts)

    # Build per-property value arrays over the interval starts.
    def build(ranges):
        n = len(ranges)
        out = []
        i = 0
        for bi in range(len(bounds) - 1):
            a = bounds[bi]
            b = bounds[bi + 1] - 1
            while i < n and ranges[i][1] < a:
                i += 1
            v = None
            if i < n and ranges[i][0] <= a <= ranges[i][1]:
                v = ranges[i][2]
            out.append(v)
        return out

    gcb_vals = build([(a, b, CLASS_ID[f[0]]) for a, b, f in gcb_lines])
    incb_vals = build(incb_ranges)
    eaw_vals = build([(a, b, v) for a, b, v in eaw_ranges])
    ext_mask = [False] * (len(bounds) - 1)
    ep_mask = [False] * (len(bounds) - 1)

    def fill_mask(ranges, mask):
        i = 0
        n = len(ranges)
        for bi in range(len(bounds) - 1):
            a = bounds[bi]
            while i < n and ranges[i][1] < a:
                i += 1
            if i < n and ranges[i][0] <= a <= ranges[i][1]:
                mask[bi] = True

    fill_mask(ext_ranges, ext_mask)
    fill_mask(ep_ranges, ep_mask)

    for bi in range(len(bounds) - 1):
        a = bounds[bi]
        b = bounds[bi + 1] - 1
        cls = gcb_vals[bi] if gcb_vals[bi] is not None else 0
        ic = incb_vals[bi] if incb_vals[bi] is not None else 0
        eaw = eaw_vals[bi] if eaw_vals[bi] is not None else "N"
        w = 2 if (eaw in ("W", "F") or ep_mask[bi]) else 1
        if cls in (CLASS_ID["Extend"], CLASS_ID["ZWJ"]):
            w = 1 if eaw == "H" else 0
        elif cls == CLASS_ID["Control"]:
            w = 0
        props = cls | (0x10 if ext_mask[bi] else 0) | (ic << 5) | (w << 7)
        if out_ranges and out_ranges[-1][1] == props and out_ranges[-1][0][1] + 1 == a:
            out_ranges[-1][0][1] = b
        else:
            out_ranges.append([[a, b], props])

    # ASCII (< 0x80) is answered by gb_ascii_props; the table covers [0x80, 0x10FFFF]
    # as a full partition so a lookup always finds the interval holding cp.
    merged = []
    for (a, b), props in out_ranges:
        if b < 0x80:
            continue
        if a < 0x80:
            a = 0x80
        merged.append((a, props))

    starts = ", ".join("0x%X" % a for a, _ in merged)
    props_list = ", ".join("0x%03X" % p for _, p in merged)
    count = len(merged)

    # wrap long literals
    def wrap(items, per_line=12):
        lines = []
        for i in range(0, len(items), per_line):
            lines.append("  " + ", ".join(items[i:i + per_line]) + ",")
        return "\n".join(lines)

    text = f"""module cub;

// Generated by scripts/gen_unicode.py from the Unicode {version} Character Database.
// Do not edit by hand; regenerate from the official data files.

const String UNICODE_VERSION = "{version}";

// Grapheme_Cluster_Break class values (bits 0-3 of a packed property word).
const ushort GB_OTHER        = 0;
const ushort GB_CR           = 1;
const ushort GB_LF           = 2;
const ushort GB_CONTROL      = 3;
const ushort GB_EXTEND       = 4;
const ushort GB_ZWJ          = 5;
const ushort GB_RI           = 6;
const ushort GB_PREPEND      = 7;
const ushort GB_SPACING_MARK = 8;
const ushort GB_L            = 9;
const ushort GB_V            = 10;
const ushort GB_T            = 11;
const ushort GB_LV           = 12;
const ushort GB_LVT          = 13;

// Other property bits of a packed property word.
const ushort GB_EXT_PICT     = 0x10; // Extended_Pictographic
const ushort GB_INCB_SHIFT   = 5;    // 0 none, 1 Consonant, 2 Linker, 3 Extend
const ushort GB_INCB_NONE    = 0;
const ushort GB_INCB_CONSONANT = 1;
const ushort GB_INCB_LINKER  = 2;
const ushort GB_INCB_EXTEND  = 3;
const ushort GB_WIDTH_SHIFT  = 7;    // display cells: 0, 1 or 2

const sz UNICODE_RANGE_COUNT = {count};

// Sorted range starts; the properties of cp are the entry with the largest start <= cp.
const uint[UNICODE_RANGE_COUNT] UNICODE_STARTS = {{
{wrap(["0x%X" % a for a, _ in merged])}
}};

const ushort[UNICODE_RANGE_COUNT] UNICODE_PROPS = {{
{wrap(["0x%03X" % p for _, p in merged])}
}};
"""
    out_path = os.path.join(ROOT, "src", "unicode_tables.c3")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write(text)
    print("wrote", out_path, "ranges:", count, "unicode", version)

    data_dir = os.path.join(ROOT, "test", "data")
    os.makedirs(data_dir, exist_ok=True)
    dst = os.path.join(data_dir, "GraphemeBreakTest.txt")
    if os.path.exists(gbt_path):
        shutil.copyfile(gbt_path, dst)
        print("copied", dst)


if __name__ == "__main__":
    main()
