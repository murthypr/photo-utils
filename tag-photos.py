#!/usr/bin/env python3
"""Tag photos with search keywords from a local vision model (Ollama), written into
the files' own metadata so Recoll and digiKam can find them.

For each photo it writes the keywords twice:
  XMP-dc:Subject           plain keywords ("go-kart", "sunny"): what Recoll indexes
  XMP-digiKam:TagsList     the same under an AI parent ("AI/go-kart"): in digiKam all
                           model-made tags sit together under "AI", easy to review
plus one digiKam tag naming the model that made them, under "AI model"
("AI model/gemma4-26b-a4b-it-qat-0.2temp"), so a better model can redo them later.
Keywords you add yourself belong outside the AI tree, so a later re-tag never touches them.
Formats exiftool cannot write into (BMP) get a sidecar next to them: photo.bmp.xmp.

Usage:
  tag-photos.py FOLDER                     tag every photo under FOLDER (and sub-folders)
  tag-photos.py FOLDER --dry-run --limit 5 show the keywords for 5 photos, write nothing
  tag-photos.py FOLDER --limit 500         stop after 500 photos (the pilot)
  tag-photos.py FOLDER --stop-at 07:00     stop at 7 in the morning (overnight runs)
  tag-photos.py FOLDER --undo              remove the AI keywords this script wrote under FOLDER
  tag-photos.py FOLDER --min-free 8       reload the model when free memory drops below 8 GB
                                           (default 6)
  tag-photos.py FOLDER --reload-every 20   also reload every 20 photos regardless (default: off)
  tag-photos.py FOLDER --cleanup --dry-run show how the keyword clean-up would change photos
                                           already tagged under FOLDER; without --dry-run, do it
  tag-photos.py FOLDER --rescan [--dry-run] after moving or renaming photos or folders: reads the
                                           tags in every photo under FOLDER and updates the log
                                           (new paths added, old ones marked "gone"), so
                                           --cleanup and --undo find the photos again. Run it on
                                           a folder that holds both the old and the new places.

Keyword clean-up (applied to every new answer, and by --cleanup to photos tagged earlier):
  - keeps one of "daytime", "daylight", "day" (in that order of preference)
  - drops camera date stamps read off the photo ("2004", "2004 8 30", "dec 23 2003"),
    but keeps older dates the photo shows ("december 7 1941" on a memorial)
  - merges a plural into its singular when the model has used the singular before
    ("mountains" -> "mountain"), but never words like "glasses", "shorts" or "woods"
  - applies your decisions in keyword-rules.json next to this script: "merge" turns one
    keyword into another ("sea" -> "ocean"), "delete" drops a keyword. Edit that file,
    then run --cleanup on the folders already tagged; new photos follow it straight away.
--cleanup skips photos that were edited in digiKam (digiKam copies the keywords into
more fields); fix those few in digiKam's Tag Manager.

Memory: each progress line shows what Ollama's llama-server uses and how much memory is
still available. A fresh model takes about 17 GB and grew about 0.45 GB with every photo
in the pilot (Ollama 0.40.13). The script reloads it whenever available memory falls below
6 GB, so the Mini keeps 6 GB or more free and stays usable while tagging, however many
photos that takes. Each reload is logged ("after N photos, X GB available") and costs
about 26 seconds.

Safe to stop with Ctrl+C and run again: photos already tagged (in the log, or carrying
an AI/ tag) are skipped. Keep digiKam closed, or at least don't edit these photos,
while it runs. Every result goes to the log, tag-photos-log.jsonl next to this script.

Needs: Ollama with the model, exiftool, ImageMagick or python3-pil (for HEIC/BMP).
"""

import argparse
import base64
import re
import datetime as dt
import json
import os
import shutil
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

HERE = Path(__file__).resolve().parent
MODEL = "gemma4:26b-a4b-it-qat-0.2temp"     # temperature 0.2 is built into this model
SKILL = Path.home() / "Development/ollama-tests/skills/photo-keywords.md"
LOG = HERE / "tag-photos-log.jsonl"
RULES = HERE / "keyword-rules.json"   # your merge/delete decisions; optional
KEYWORDS = 8
MAX_ANSWER_TOKENS = 200     # 8 keywords take about 40; a runaway answer stops here
RELOAD_EVERY = 0           # optional fixed reload interval in photos; 0 = only the memory floor
MIN_FREE_GB = 6            # reload the model when available memory falls below this
KEEP_ALIVE = "10m"          # Ollama unloads the model 10 minutes after the last photo
AI_PARENT = "AI"
MODEL_PARENT = "AI model"   # digiKam tag recording which model tagged the photo

# Same prompt as Benchmark 2, so results match what was tested
PROMPT = ("List {n} keywords describing this photo for a search index: objects, setting, "
          "activity, season, time of day. Output only a comma-separated lowercase list.")

DIRECT = {".jpg", ".jpeg", ".png"}                            # sent to the model as they are
CONVERT = {".heic", ".heif", ".bmp", ".gif", ".tif", ".tiff", ".webp"}   # converted to JPEG first
SIDECAR = {".bmp"}                                            # exiftool can't write inside these
JUNK = {"no activity", "no season", "no time of day", "none", "n/a", "unknown"}


# ---------- Ollama ----------

def ollama_url():
    host = os.environ.get("OLLAMA_HOST", "127.0.0.1:11434").strip()
    if host.startswith("0.0.0.0"):
        host = host.replace("0.0.0.0", "127.0.0.1", 1)
    if not host.startswith("http"):
        host = "http://" + host
    return host.rstrip("/") + "/api/generate"


def unload_model(url, model):
    """Ask Ollama to unload the model now (it reloads, fresh, on the next photo)."""
    try:
        req = urllib.request.Request(url, data=json.dumps({"model": model, "keep_alive": 0}).encode(),
                                     headers={"Content-Type": "application/json"})
        urllib.request.urlopen(req, timeout=120).read()
    except Exception:
        pass


def memory_gb():
    """(GB used by llama-server, GB available on the machine); None where unknown."""
    llama = 0
    try:
        for pid in os.listdir("/proc"):
            if not pid.isdigit():
                continue
            try:
                if open(f"/proc/{pid}/comm").read().strip() != "llama-server":
                    continue
                for line in open(f"/proc/{pid}/status"):
                    if line.startswith("VmRSS:"):
                        llama += int(line.split()[1])
            except OSError:
                pass
        avail = None
        for line in open("/proc/meminfo"):
            if line.startswith("MemAvailable:"):
                avail = round(int(line.split()[1]) / 1048576, 1)
        return (round(llama / 1048576, 1) if llama else None), avail
    except OSError:
        return None, None


def ask_model(url, model, system, image_b64, n):
    payload = {"model": model, "prompt": PROMPT.format(n=n), "system": system,
               "images": [image_b64], "stream": False, "think": False, "keep_alive": KEEP_ALIVE,
               "options": {"num_predict": MAX_ANSWER_TOKENS}}
    req = urllib.request.Request(url, data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=1800) as r:
        return json.loads(r.read())


# ---------- images ----------

def image_b64(path):
    ext = path.suffix.lower()
    if ext in DIRECT:
        return base64.b64encode(path.read_bytes()).decode()
    problems = []
    tool = shutil.which("magick") or shutil.which("convert")
    if tool:
        out = subprocess.run([tool, str(path) + "[0]", "jpg:-"], capture_output=True, timeout=120)
        if out.returncode == 0 and out.stdout:
            return base64.b64encode(out.stdout).decode()
        problems.append("ImageMagick: " + out.stderr.decode(errors="replace").strip()[:150])
    try:
        import io
        from PIL import Image
        buf = io.BytesIO()
        Image.open(path).convert("RGB").save(buf, "JPEG", quality=95)
        return base64.b64encode(buf.getvalue()).decode()
    except ImportError:
        problems.append("Pillow not installed (sudo apt install python3-pil)")
    except Exception as e:
        problems.append(f"Pillow: {e}")
    raise RuntimeError("could not convert: " + "; ".join(problems))


def find_photos(folder):
    photos = []
    for root, dirs, files in os.walk(folder):
        dirs[:] = sorted(d for d in dirs if not d.startswith("."))   # skip .comments, .recoll ...
        for f in sorted(files):
            p = Path(root) / f
            if p.suffix.lower() in DIRECT | CONVERT and not f.startswith("."):
                photos.append(p)
    return photos


# ---------- metadata ----------

def sidecar_of(photo):
    return Path(str(photo) + ".xmp")          # digiKam's naming: photo.jpg.xmp


def target_of(photo):
    """The file the tags go into: the photo itself, or its sidecar for BMP (and for any
    photo that already has one, such as a file whose name doesn't match its contents)."""
    side = sidecar_of(photo)
    if photo.suffix.lower() in SIDECAR or side.exists():
        return side
    return photo


def exiftool(args):
    out = subprocess.run(["exiftool", "-m", "-q", "-q"] + args, capture_output=True,
                         text=True, timeout=120)
    if out.returncode != 0:
        raise RuntimeError("exiftool: " + (out.stderr.strip() or out.stdout.strip())[:300])
    return out.stdout


def has_ai_tags(photo):
    target = target_of(photo)
    if not target.exists():
        return False
    out = exiftool(["-s3", "-sep", "\n", "-XMP-digiKam:TagsList", str(target)])
    return any(line.startswith(AI_PARENT + "/") for line in out.splitlines())


def marker_tag(model):
    """'gemma4:26b-a4b-it-qat-0.2temp' -> 'AI model/gemma4-26b-a4b-it-qat-0.2temp'"""
    return f"{MODEL_PARENT}/" + model.replace(":", "-").replace("/", "-")


def tag_args(keywords, marker=None, add=True):
    args = []
    if marker:                                   # digiKam tag only: keeps Recoll keywords clean
        args += [f"-XMP-digiKam:TagsList-={marker}"]
        if add:
            args += [f"-XMP-digiKam:TagsList+={marker}"]
    for k in keywords:
        # remove first, then add: the keyword ends up there exactly once
        args += [f"-XMP-dc:Subject-={k}", f"-XMP-digiKam:TagsList-={AI_PARENT}/{k}"]
        if add:
            args += [f"-XMP-dc:Subject+={k}", f"-XMP-digiKam:TagsList+={AI_PARENT}/{k}"]
    return args


def write_sidecar(photo, keywords, marker):
    side = sidecar_of(photo)
    if side.exists():
        exiftool(["-overwrite_original", "-P"] + tag_args(keywords, marker) + [str(side)])
    else:   # exiftool creates it from the photo's own metadata plus the new tags
        exiftool(["-o", str(side)] + tag_args(keywords, marker) + [str(photo)])


def write_tags(photo, keywords, marker):
    """Returns where the tags went: "file" or "sidecar"."""
    target = target_of(photo)
    if target != photo:
        write_sidecar(photo, keywords, marker)
        return "sidecar"
    try:
        exiftool(["-overwrite_original", "-P"] + tag_args(keywords, marker) + [str(photo)])
        return "file"
    except RuntimeError as e:
        # e.g. a JPEG saved with a .heic name: exiftool won't write inside it,
        # so the tags go into a sidecar instead (digiKam and Recoll read those too)
        if "Not a valid" in str(e) or "looks more like" in str(e):
            write_sidecar(photo, keywords, marker)
            return "sidecar"
        raise


def remove_tags(photo, keywords, marker):
    target = target_of(photo)
    if target.exists():
        exiftool(["-overwrite_original", "-P"] + tag_args(keywords, marker, add=False)
                 + [str(target)])


# ---------- answers ----------

DAY_WORDS = ("daytime", "daylight", "day")        # keep only the first one present
MONTHS = r"(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?"
DATE_STAMP = re.compile(r"^[\d\s\-.:',]+$"                          # 2004, 2004 8 30, 6 20
                        rf"|^{MONTHS}\s+\d{{1,2}}(,?\s+\d{{2,4}})?$"   # dec 23 2003
                        rf"|^\d{{1,2}}\s+{MONTHS}\s+\d{{2,4}}$")       # 23 dec 2003
NOT_PLURAL = {"glasses", "sunglasses", "eyeglasses", "shorts", "pants", "jeans", "trousers",
              "clothes", "stairs", "scissors", "binoculars", "news", "overalls", "goggles",
              "leggings", "pajamas", "pyjamas", "tongs", "headphones", "earphones", "series",
              "species", "woods", "ruins", "remains", "goods", "surroundings", "savings",
              "sports", "arts", "crafts", "suds", "physics", "politics", "means"}


def is_date_stamp(keyword):
    """A camera's date imprint, not a date the photo shows: only years from the digital
    camera era count ("2004 8 30" goes, "december 7 1941" on a memorial stays)."""
    if not DATE_STAMP.match(keyword):
        return False
    years = [int(y) for y in re.findall(r"\b\d{4}\b", keyword)]
    return all(1990 <= y <= 2039 for y in years)


def singular(keyword, vocab):
    """'mountains' -> 'mountain' if the model has used 'mountain' before; else unchanged."""
    *head, last = keyword.split(" ")
    if last in NOT_PLURAL or last.endswith(("ss", "us", "is")) or len(last) < 4:
        return keyword
    if last.endswith("ies"):
        options = [last[:-3] + "y"]
    elif last.endswith("es"):
        options = [last[:-2], last[:-1]]                  # beaches -> beach, trees -> tree
    elif last.endswith("s"):
        options = [last[:-1]]
    else:
        return keyword
    for o in options:
        candidate = " ".join(head + [o])
        if candidate in vocab:
            return candidate
    return keyword


def load_rules():
    """Your merge/delete decisions from keyword-rules.json (next to this script)."""
    if not RULES.is_file():
        return {}, set()
    try:
        data = json.loads(RULES.read_text())
    except json.JSONDecodeError as e:
        sys.exit(f"{RULES.name} is not valid JSON ({e}); fix it and run again")
    merge = {str(a).strip().lower(): str(b).strip().lower()
             for a, b in (data.get("merge") or {}).items()}
    delete = {str(k).strip().lower() for k in (data.get("delete") or [])}
    return merge, delete


MERGE, DELETE = load_rules()


def apply_merge(keyword):
    seen = set()
    while keyword in MERGE and keyword not in seen:     # follows a -> b -> c, never loops
        seen.add(keyword)
        keyword = MERGE[keyword]
    return keyword


def tidy_keywords(words, vocab):
    out = []
    for k in words:
        if is_date_stamp(k) or k in DELETE:
            continue
        k = apply_merge(singular(apply_merge(k), vocab))
        if k in DELETE:
            continue
        if k not in out:
            out.append(k)
    present = [d for d in DAY_WORDS if d in out]
    for extra in present[1:]:
        out.remove(extra)
    return out


def clean_keywords(answer):
    words = []
    for k in answer.replace("\n", ",").split(","):
        k = k.strip().strip(".").strip('"').strip("'").lower()
        k = k.replace("/", "-").replace("|", "-")       # "/" would make a digiKam sub-tag
        if k and k not in JUNK and k not in words and len(k) <= 40:
            words.append(k)
    return words


# ---------- log ----------

def read_log():
    rows = []
    if LOG.is_file():
        for line in LOG.read_text().splitlines():
            try:
                rows.append(json.loads(line))
            except json.JSONDecodeError:
                pass
    return rows


def stop_time(text):
    if not text:
        return None
    h, m = (int(x) for x in text.split(":"))
    now = dt.datetime.now()
    t = now.replace(hour=h, minute=m, second=0, microsecond=0)
    return t if t > now else t + dt.timedelta(days=1)


STATES = ("tagged", "untagged", "gone")   # "gone": moved or renamed away (found by --rescan)


def latest_rows(folder=None):
    """The latest tagged/untagged/gone row per photo (under folder, if given)."""
    latest = {}
    for r in read_log():
        if r.get("status") in STATES and (folder is None or Path(r["path"]).is_relative_to(folder)):
            latest[r["path"]] = r
    return latest


def undo(folder):
    folder = folder.resolve()
    tagged = {p: (r["keywords"], r.get("model", MODEL))
              for p, r in latest_rows(folder).items() if r["status"] == "tagged"}
    if not tagged:
        sys.exit(f"Nothing in the log was tagged under {folder}")
    print(f"Removing AI keywords from {len(tagged)} photos under {folder}")
    with LOG.open("a") as log:
        for i, (path, (kws, model)) in enumerate(sorted(tagged.items()), 1):
            try:
                remove_tags(Path(path), kws, marker_tag(model))
                status = "untagged"
            except Exception as e:
                status = f"undo failed: {e}"
            log.write(json.dumps({"time": time.strftime("%Y-%m-%d %H:%M:%S"), "path": path,
                                  "status": status, "keywords": kws}) + "\n")
            log.flush()
            print(f"[{i}/{len(tagged)}] {status}  {path}")


def log_vocab():
    """Every keyword the model has given so far: what 'used the singular before' means."""
    vocab = set()
    for r in read_log():
        vocab.update(r.get("keywords") or [])
        vocab.update(r.get("raw_keywords") or [])
    return vocab


def read_tags(target):
    out = exiftool(["-j", "-XMP-digiKam:TagsList", "-XMP-dc:Subject", "-IPTC:Keywords",
                    "-XMP-lr:HierarchicalSubject", "-XPKeywords", str(target)])
    data = json.loads(out)[0] if out.strip() else {}
    as_list = lambda v: v if isinstance(v, list) else ([] if v is None else [v])
    return {k: [str(x) for x in as_list(data.get(k))] for k in
            ("TagsList", "Subject", "Keywords", "HierarchicalSubject", "XPKeywords")}


def cleanup(folder, dry_run):
    folder = folder.resolve()
    latest = latest_rows(folder)
    todo = sorted(p for p, r in latest.items() if r["status"] == "tagged")
    if not todo:
        sys.exit(f"Nothing in the log was tagged under {folder}")
    vocab = log_vocab()
    print(f"Keyword clean-up of {len(todo)} tagged photos under {folder}"
          + ("   DRY RUN: nothing is written" if dry_run else ""))
    counts = {}
    with LOG.open("a") as log:
        for i, path in enumerate(todo, 1):
            photo, prev = Path(path), latest[path]
            try:
                target = target_of(photo)
                tags = read_tags(target)
                own = [t for t in tags["TagsList"]
                       if not t.startswith((AI_PARENT + "/", MODEL_PARENT + "/"))]
                current = [t[len(AI_PARENT) + 1:] for t in tags["TagsList"]
                           if t.startswith(AI_PARENT + "/")]
                if own or tags["Keywords"] or tags["HierarchicalSubject"] or tags["XPKeywords"]:
                    status = "skipped: edited in digiKam, fix by hand"
                elif not current:
                    status = "skipped: no AI tags in the file"
                else:
                    new = tidy_keywords(current, vocab)
                    if new == current:
                        status = "no change"
                    else:
                        gone = [k for k in current if k not in new]
                        added = [k for k in new if k not in current]
                        status = "cleaned" if not dry_run else "would clean"
                        print(f"[{i}/{len(todo)}] {photo.name[:36]:36} remove: {', '.join(gone)}"
                              + (f"   add: {', '.join(added)}" if added else ""))
                        if not dry_run:
                            args = []
                            for k in gone:
                                args += [f"-XMP-dc:Subject-={k}",
                                         f"-XMP-digiKam:TagsList-={AI_PARENT}/{k}"]
                            for k in added:
                                args += [f"-XMP-dc:Subject-={k}", f"-XMP-dc:Subject+={k}",
                                         f"-XMP-digiKam:TagsList-={AI_PARENT}/{k}",
                                         f"-XMP-digiKam:TagsList+={AI_PARENT}/{k}"]
                            exiftool(["-overwrite_original", "-P"] + args + [str(target)])
                            log.write(json.dumps({
                                "time": time.strftime("%Y-%m-%d %H:%M:%S"), "path": path,
                                "model": prev.get("model", MODEL), "status": "tagged",
                                "keywords": new, "cleaned_from": current}, ensure_ascii=False) + "\n")
                            log.flush()     # one whole line at a time: safe beside a tagging run
            except Exception as e:
                status = f"error: {e}"
            if status.startswith(("skipped", "error")):
                print(f"[{i}/{len(todo)}] {photo.name[:36]:36} {status}")
            key = status.split(":")[0]
            counts[key] = counts.get(key, 0) + 1
    print("Summary: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))


def read_tagslists(targets):
    """{target path: [TagsList entries]} for many files, one exiftool run per 500."""
    out = {}
    for i in range(0, len(targets), 500):
        chunk = targets[i:i + 500]
        run = subprocess.run(["exiftool", "-m", "-q", "-q", "-fast", "-j", "-XMP-digiKam:TagsList",
                              "-@", "-"], input="\n".join(map(str, chunk)) + "\n",
                             capture_output=True, text=True, timeout=1800)
        for d in json.loads(run.stdout or "[]"):
            v = d.get("TagsList")
            out[d["SourceFile"]] = [str(x) for x in (v if isinstance(v, list) else [v] if v else [])]
        print(f"  read {min(i + 500, len(targets))}/{len(targets)} files")
    return out


def rescan(folder, dry_run):
    """After photos were moved or renamed: bring the log in line with the tags in the files."""
    folder = folder.resolve()
    print(f"Rescanning {folder}" + ("   DRY RUN: the log is not changed" if dry_run else ""))
    photos = [p.resolve() for p in find_photos(folder)]
    targets = [target_of(p) for p in photos]
    tags = read_tagslists([t for t in targets if t.exists()])
    latest = latest_rows(folder)
    model_of = {marker_tag(MODEL): MODEL}
    found, added, changed = set(), [], []
    for photo, target in zip(photos, targets):
        tl = tags.get(str(target), [])
        kws = [t[len(AI_PARENT) + 1:] for t in tl if t.startswith(AI_PARENT + "/")]
        if not kws:
            continue
        path = str(photo)
        found.add(path)
        marker = next((t for t in tl if t.startswith(MODEL_PARENT + "/")), marker_tag(MODEL))
        model = model_of.get(marker, marker[len(MODEL_PARENT) + 1:])
        prev = latest.get(path)
        if prev and prev["status"] == "tagged" and prev.get("keywords") == kws:
            continue                                   # same place, same tags: nothing to do
        row = {"path": path, "model": model, "status": "tagged", "keywords": kws, "rescanned": True}
        (changed if prev and prev["status"] == "tagged" else added).append(row)
    gone = [{"path": p, "status": "gone", "keywords": r.get("keywords")}
            for p, r in latest.items() if r["status"] == "tagged" and p not in found
            and not Path(p).exists()]
    print(f"{len(found)} photos carry AI tags under this folder")
    print(f"  {len(added)} new to the log (moved or renamed here, or copied in)")
    print(f"  {len(changed)} with different AI tags than the log had (edited, e.g. in digiKam)")
    print(f"  {len(gone)} log entries whose file is no longer there (moved away or renamed)")
    for r in (added + gone)[:10]:
        print(f"    {r['status']:6} {r['path']}")
    if dry_run or not (added or changed or gone):
        return
    with LOG.open("a") as log:
        for r in added + changed + gone:
            log.write(json.dumps({"time": time.strftime("%Y-%m-%d %H:%M:%S"), **r},
                                 ensure_ascii=False) + "\n")
            log.flush()
    print("Log updated.")


# ---------- main ----------

def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("folder", type=Path)
    ap.add_argument("--limit", type=int, default=0, help="stop after this many photos")
    ap.add_argument("--dry-run", action="store_true", help="show keywords, write nothing")
    ap.add_argument("--stop-at", default="", help="HH:MM, e.g. 07:00")
    ap.add_argument("--model", default=MODEL)
    ap.add_argument("--keywords", type=int, default=KEYWORDS)
    ap.add_argument("--reload-every", type=int, default=RELOAD_EVERY,
                    help="also reload the model after this many photos (default 0 = off)")
    ap.add_argument("--min-free", type=float, default=MIN_FREE_GB,
                    help="reload the model when available memory falls below this many GB")
    ap.add_argument("--undo", action="store_true", help="remove the AI keywords written under FOLDER")
    ap.add_argument("--cleanup", action="store_true",
                    help="tidy the AI keywords of photos already tagged under FOLDER")
    ap.add_argument("--rescan", action="store_true",
                    help="after moving or renaming photos: update the log from the tags in the files")
    a = ap.parse_args()
    sys.stdout.reconfigure(line_buffering=True)

    if not a.folder.is_dir():
        sys.exit(f"Not a folder: {a.folder}")
    if not shutil.which("exiftool"):
        sys.exit("exiftool not found: sudo apt install libimage-exiftool-perl")
    if a.undo:
        return undo(a.folder)
    if a.cleanup:
        return cleanup(a.folder, a.dry_run)
    if a.rescan:
        return rescan(a.folder, a.dry_run)
    if not SKILL.is_file():
        sys.exit(f"Missing skill file {SKILL}")
    system = SKILL.read_text()
    url = ollama_url()
    until = stop_time(a.stop_at)

    done = {p for p, r in latest_rows().items() if r["status"] == "tagged"}
    vocab = log_vocab()
    photos = [p for p in find_photos(a.folder) if str(p.resolve()) not in done]
    if a.limit:
        photos = photos[:a.limit]
    print(f"Model: {a.model}   Ollama: {url}")
    print(f"Tags: keywords under {AI_PARENT}/, model marked as {marker_tag(a.model)}")
    print(f"Folder: {a.folder.resolve()}")
    print(f"{len(photos)} photos to do ({len(done)} already in the log)"
          + ("   DRY RUN: nothing is written" if a.dry_run else "")
          + (f"   stops at {until:%a %H:%M}" if until else ""))
    if not photos:
        return

    start = time.time()
    counts = {}
    since_reload = 0
    with LOG.open("a") as log:
        for i, photo in enumerate(photos, 1):
            if until and dt.datetime.now() >= until:
                print(f"Reached the stop time {a.stop_at}. Run again to continue.")
                break
            rec = {"time": time.strftime("%Y-%m-%d %H:%M:%S"), "path": str(photo.resolve()),
                   "model": a.model}
            t0 = time.time()
            try:
                if has_ai_tags(photo):
                    rec["status"] = "skipped: already has AI tags"
                else:
                    _, avail = memory_gb()
                    if since_reload and ((a.reload_every and since_reload >= a.reload_every)
                                         or (avail is not None and avail < a.min_free)):
                        unload_model(url, a.model)          # next request loads it fresh
                        rec["reloaded"] = f"after {since_reload} photos, {avail} GB available"
                        since_reload = 0
                    since_reload += 1
                    r = None
                    for attempt in (1, 2):
                        try:
                            r = ask_model(url, a.model, system, image_b64(photo), a.keywords)
                            break
                        except (urllib.error.URLError, ConnectionError) as e:
                            if attempt == 2:
                                raise RuntimeError(f"Ollama not reachable: {e}")
                            time.sleep(30)
                    answer = r.get("response", "")
                    raw = clean_keywords(answer)
                    kws = tidy_keywords(raw, vocab | set(raw))
                    vocab.update(kws)
                    rec.update({"answer": answer, "keywords": kws,
                                "write_tokens": r.get("eval_count")})
                    if kws != raw:
                        rec["raw_keywords"] = raw
                    if (r.get("eval_count") or 0) >= MAX_ANSWER_TOKENS:
                        rec["status"] = "review: answer hit the length cap (model repeating itself)"
                    elif not (a.keywords // 2 <= len(kws) <= a.keywords + 4):
                        rec["status"] = f"review: {len(kws)} keywords"
                    elif a.dry_run:
                        rec["status"] = "dry-run"
                    else:
                        rec["written_to"] = write_tags(photo, kws, marker_tag(a.model))
                        rec["status"] = "tagged"
            except KeyboardInterrupt:
                print("\nStopped. Run again to continue where it left off.")
                break
            except Exception as e:
                rec["status"] = f"error: {e}"
            rec["seconds"] = round(time.time() - t0, 1)
            rec["llama_gb"], rec["available_gb"] = memory_gb()
            log.write(json.dumps(rec, ensure_ascii=False) + "\n")
            log.flush()
            key = rec["status"].split(":")[0]
            counts[key] = counts.get(key, 0) + 1
            per = (time.time() - start) / i
            eta = dt.datetime.now() + dt.timedelta(seconds=per * (len(photos) - i))
            mem = f"{rec['llama_gb'] or '-'}G/{rec['available_gb'] or '-'}G free"
            if rec.get("reloaded"):
                print(f"  (reloaded the model {rec['reloaded']})")
            print(f"[{i}/{len(photos)} {rec['seconds']:5.1f}s  avg {per:4.0f}s  done ~{eta:%a %H:%M}  "
                  f"{mem}] {photo.name[:36]:36} {rec['status'][:22]:22} {', '.join(rec.get('keywords', []))}")
    print("Summary: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())))
    print(f"Log: {LOG}")


if __name__ == "__main__":
    main()
