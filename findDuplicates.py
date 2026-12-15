#!/usr/bin/env python3
"""
findDuplicates.py - find duplicate photos under one or more folders.

READ-ONLY: it never moves, changes or deletes anything. It prints a report;
you decide what to delete.

Photos are grouped when ANY of these is true (each group says which):
  identical    the files are byte-for-byte the same (safe to keep just one)
  same shot    same date taken (to the second) AND same camera model,
               e.g. a resized or re-saved copy that kept its camera info
  same name    same file name without extension (DSC03492.JPG and
               dsc03492.jpg in another folder), e.g. an edited or cropped
               copy whose camera info was stripped
               (same shot and same name count only when the pictures are
               also roughly alike, so different photos that happen to share
               a name or a second are not grouped)
  looks alike  the pictures look the same when shrunk to a tiny thumbnail,
               e.g. a resized copy with a new name and no camera info
               (needs Pillow: sudo apt install python3-pil)

In each group the line marked KEEP? is the most complete copy: most pixels,
then has a date taken, then biggest file. It is only a suggestion - an edited
or cropped copy may be one you want to keep too.

Not caught: a heavily cropped copy that was also renamed (it neither looks
alike as a whole nor shares a name).

Usage:
  findDuplicates.py <folder> [<folder> ...] [--csv report.csv]
                    [--no-visual] [--threshold N]

  --csv FILE      also write every group to a CSV file (opens in a spreadsheet)
  --no-visual     skip the "looks alike" check (faster)
  --threshold N   how alike counts as "looks alike": 0 = identical thumbnail,
                  default 6, higher finds more (and more false matches)

Examples:
  findDuplicates.py "/media/murthy/wd1TB/NAS Backup/My Pictures/Digital Camera Pictures/2007"
  findDuplicates.py ~/Pictures --csv ~/dupes-pictures.csv

Skipped: hidden files (including Mac ._ files), exiftool *_original backups,
and any folder named date-backups.
"""

import argparse
import csv
import hashlib
import json
import os
import subprocess
import sys
from collections import defaultdict

EXTS = {".jpg", ".jpeg", ".jpe", ".heic", ".heif", ".png", ".gif", ".tif", ".tiff",
        ".bmp", ".webp", ".arw", ".srf", ".sr2", ".cr2", ".cr3", ".crw", ".nef",
        ".nrw", ".dng", ".orf", ".rw2", ".raf", ".srw", ".pef"}
SKIP_DIRS = {"date-backups"}


def find_photos(roots):
    found = []
    for root in roots:
        if not os.path.isdir(root):
            sys.exit(f"ERROR: not a folder: {root}")
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS and not d.startswith("."))
            for name in sorted(filenames):
                if name.startswith(".") or name.endswith("_original"):
                    continue
                if os.path.splitext(name)[1].lower() in EXTS:
                    p = os.path.join(dirpath, name)
                    if os.path.isfile(p) and not os.path.islink(p):
                        found.append(os.path.abspath(p))
    return found


def read_exif(paths):
    """Date taken, camera model and image size for every file, in exiftool runs of 500."""
    info = {}
    for i in range(0, len(paths), 500):
        chunk = paths[i:i + 500]
        try:
            out = subprocess.run(
                ["exiftool", "-json", "-q", "-q", "-m", "-charset", "filename=utf8",
                 "-DateTimeOriginal", "-SubSecTimeOriginal", "-Model",
                 "-ImageWidth", "-ImageHeight", "-@", "-"],
                input="\n".join(chunk), capture_output=True, text=True, check=False).stdout
        except FileNotFoundError:
            sys.exit("ERROR: exiftool is needed. Install it with: sudo apt install libimage-exiftool-perl")
        for rec in json.loads(out or "[]"):
            info[os.path.abspath(rec.get("SourceFile", ""))] = rec
    return info


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def dhash(path, Image, ImageOps):
    """64-bit 'difference hash': brightness steps across a 9x8 thumbnail."""
    try:
        with Image.open(path) as im:
            im.draft("L", (160, 160))          # fast JPEG decode at small size
            im = ImageOps.exif_transpose(im)
            im = im.convert("L").resize((9, 8), Image.LANCZOS)
            px = list(im.tobytes())
    except Exception:
        return None
    bits = 0
    for r in range(8):
        for c in range(8):
            bits = (bits << 1) | (px[r * 9 + c] > px[r * 9 + c + 1])
    return bits


class Groups:
    def __init__(self, n):
        self.parent = list(range(n))
        self.reasons = defaultdict(set)

    def find(self, a):
        while self.parent[a] != a:
            self.parent[a] = self.parent[self.parent[a]]
            a = self.parent[a]
        return a

    def join(self, a, b, reason):
        ra, rb = self.find(a), self.find(b)
        if ra != rb:
            self.parent[rb] = ra
            self.reasons[ra] |= self.reasons.pop(rb, set())
        self.reasons[ra].add(reason)

    def join_all(self, members, reason):
        for m in members[1:]:
            self.join(members[0], m, reason)


def human(n):
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.0f} {unit}" if unit == "B" else f"{n:.1f} {unit}"
        n /= 1024


def main():
    ap = argparse.ArgumentParser(description="Find duplicate photos (read-only).",
                                 formatter_class=argparse.RawDescriptionHelpFormatter, epilog=__doc__)
    ap.add_argument("folders", nargs="+")
    ap.add_argument("--csv")
    ap.add_argument("--no-visual", action="store_true")
    ap.add_argument("--threshold", type=int, default=6)
    a = ap.parse_args()

    paths = find_photos(a.folders)
    if not paths:
        sys.exit("No photos found.")
    print(f"Scanning {len(paths)} photos ...", file=sys.stderr)

    exif = read_exif(paths)
    files = []
    for p in paths:
        e = exif.get(p, {})
        dto = str(e.get("DateTimeOriginal", "") or "")
        if dto.startswith("0000"):
            dto = ""
        w, h = e.get("ImageWidth"), e.get("ImageHeight")
        files.append({
            "path": p,
            "size": os.path.getsize(p),
            "taken": dto,
            "subsec": str(e.get("SubSecTimeOriginal", "") or ""),
            "model": str(e.get("Model", "") or "").strip(),
            "w": w if isinstance(w, int) else 0,
            "h": h if isinstance(h, int) else 0,
        })

    g = Groups(len(files))

    # 1. identical bytes (hash only files whose size matches another file)
    by_size = defaultdict(list)
    for i, f in enumerate(files):
        by_size[f["size"]].append(i)
    by_hash = defaultdict(list)
    for same in by_size.values():
        if len(same) > 1:
            for i in same:
                by_hash[sha256(files[i]["path"])].append(i)
    for same in by_hash.values():
        if len(same) > 1:
            g.join_all(same, "identical")

    # Picture fingerprints, used by "looks alike" and to confirm the weaker matches.
    dh = [None] * len(files)
    visual_note = ""
    if not a.no_visual:
        try:
            from PIL import Image, ImageOps
        except ImportError:
            Image = None
            visual_note = ("NOTE: pictures were not compared: Pillow is not installed "
                           "(sudo apt install python3-pil). 'same shot' and 'same name' "
                           "groups are then unconfirmed.")
        if Image:
            print("Comparing pictures ...", file=sys.stderr)
            dh = [dhash(f["path"], Image, ImageOps) for f in files]

    def distance(i, j):
        return None if dh[i] is None or dh[j] is None else bin(dh[i] ^ dh[j]).count("1")

    # A same-shot or same-name match counts only if the pictures are at least
    # roughly alike (a crop or resize stays close; a different photo does not).
    loose = max(20, a.threshold)

    def join_confirmed(same, reason):
        for x in range(len(same)):
            for y in range(x + 1, len(same)):
                d = distance(same[x], same[y])
                if d is None or d <= loose:
                    g.join(same[x], same[y], reason)

    # 2. same date taken + same camera
    by_shot = defaultdict(list)
    for i, f in enumerate(files):
        if f["taken"] and f["model"]:
            by_shot[(f["taken"], f["subsec"], f["model"])].append(i)
    for same in by_shot.values():
        if len(same) > 1:
            join_confirmed(same, "same shot")

    # 3. same file name (without extension), in different files
    by_name = defaultdict(list)
    for i, f in enumerate(files):
        by_name[os.path.splitext(os.path.basename(f["path"]))[0].lower()].append(i)
    for same in by_name.values():
        if len(same) > 1:
            join_confirmed(same, "same name")

    # 4. looks alike
    have = [i for i in range(len(files)) if dh[i] is not None]
    for x in range(len(have)):
        for y in range(x + 1, len(have)):
            if distance(have[x], have[y]) <= a.threshold:
                g.join(have[x], have[y], "looks alike")

    # collect groups
    members = defaultdict(list)
    for i in range(len(files)):
        members[g.find(i)].append(i)
    groups = [(root, idx) for root, idx in members.items() if len(idx) > 1]

    def keep_score(i):
        f = files[i]
        return (f["w"] * f["h"], bool(f["taken"]), f["size"])

    report = []
    for root, idx in groups:
        idx.sort(key=keep_score, reverse=True)
        report.append((sorted(g.reasons[root]), idx))
    report.sort(key=lambda r: files[r[1][0]]["path"])

    base = os.path.commonpath([os.path.dirname(f["path"]) for f in files])
    rel = lambda p: os.path.relpath(p, base)

    extra_files = extra_bytes = 0
    print(f"Folder: {base}\n")
    for n, (reasons, idx) in enumerate(report, 1):
        print(f"Group {n}: {', '.join(reasons)}")
        for k, i in enumerate(idx):
            f = files[i]
            dims = f"{f['w']}x{f['h']}" if f["w"] else "?x?"
            taken = f["taken"] or "no date taken"
            print(f"  {'KEEP?' if k == 0 else '     '} {rel(f['path'])}   {dims}  {human(f['size'])}  {taken}")
            if k:
                extra_files += 1
                extra_bytes += f["size"]
        print()

    if not report:
        print("No duplicates found.")
    else:
        print(f"{len(report)} groups; {extra_files} files other than the KEEP? ones "
              f"({human(extra_bytes)}). Nothing was changed.")
    if visual_note:
        print(visual_note)

    if a.csv:
        with open(a.csv, "w", newline="") as out:
            w = csv.writer(out)
            w.writerow(["group", "reasons", "suggestion", "path", "width", "height",
                        "bytes", "date_taken", "camera"])
            for n, (reasons, idx) in enumerate(report, 1):
                for k, i in enumerate(idx):
                    f = files[i]
                    w.writerow([n, "; ".join(reasons), "keep?" if k == 0 else "",
                                f["path"], f["w"], f["h"], f["size"], f["taken"], f["model"]])
        print(f"CSV written: {a.csv}")


if __name__ == "__main__":
    main()
