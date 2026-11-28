#!/bin/bash

# Counts image files under a folder (default: current folder and all
# sub-folders, hidden ones included), with a count per extension.
# Read-only: nothing is modified.
#
# Matches extensions in any letter case (.jpg .JPG .PnG ...):
#   jpg jpeg png gif heic heif webp tif tiff bmp
#   dng cr2 cr3 nef arw orf rw2 raf   (camera RAW)
# Files with other or missing extensions are not opened or checked.
#
# Prints a progress line every PROGRESS_SECS while it scans. Runs at the lowest
# CPU priority (nice 19) and idle disk priority (ionice -c3) so the machine
# stays usable. Ctrl+C prints the totals counted so far.
#
# Usage: countImages.sh [root_folder]
# Environment: NICE_LEVEL (default 19), PROGRESS_SECS (default 10)
#
# The same count as a plain command, for checking:
#   find . -type f \( -iname '*.jpg' -o -iname '*.jpeg' ... \) | sed 's/.*\.//' \
#     | tr 'A-Z' 'a-z' | sort | uniq -c | sort -rn

# Re-run ourselves at low priority (once)
if [ -z "${COUNT_IMAGES_NICED:-}" ]; then
  export COUNT_IMAGES_NICED=1
  if command -v ionice > /dev/null; then
    exec nice -n "${NICE_LEVEL:-19}" ionice -c3 bash "${BASH_SOURCE[0]}" "$@"
  else
    exec nice -n "${NICE_LEVEL:-19}" bash "${BASH_SOURCE[0]}" "$@"
  fi
fi

ROOT="${1:-.}"
PROGRESS_SECS="${PROGRESS_SECS:-10}"
export LC_NUMERIC=en_US.UTF-8   # thousands separators in printf '%'"'"'d'

num() { printf "%'d" "$1"; }
hms() { printf '%d:%02d:%02d' $(($1 / 3600)) $(($1 % 3600 / 60)) $(($1 % 60)); }

[ -d "$ROOT" ] || { echo "Not a folder: $ROOT"; exit 1; }
start=$SECONDS

declare -A is_image
for e in jpg jpeg png gif heic heif webp tif tiff bmp dng cr2 cr3 nef arw orf rw2 raf; do
  is_image[$e]=1
done
declare -A per_ext   # extension -> count

print_summary() {
  echo "$1"
  printf '%-16s%s\n' 'Files scanned:' "$(num "$total_files")"
  printf '%-16s%s\n' 'Image files:'   "$(num "$images")"
  if [ "$images" -gt 0 ]; then
    for e in "${!per_ext[@]}"; do
      printf '%s %s\n' "${per_ext[$e]}" "$e"
    done | sort -rn | while read -r n e; do
      printf '  %-14s%10s\n' ".$e" "$(num "$n")"
    done
  fi
  printf '%-16s%s\n' 'Elapsed:' "$(hms $((SECONDS - start)))"
}

total_files=0; images=0
trap 'echo ""; print_summary "Interrupted - totals so far:"; exit 130' INT TERM

echo "Counting image files in: $ROOT (one progress line per ${PROGRESS_SECS}s)"
last=$SECONDS
while IFS= read -r -d '' path; do
  total_files=$((total_files + 1))
  name="${path##*/}"
  if [[ "$name" == *.* ]]; then
    ext="${name##*.}"
    ext="${ext,,}"
    if [ -n "${is_image[$ext]:-}" ]; then
      images=$((images + 1))
      per_ext[$ext]=$(( ${per_ext[$ext]:-0} + 1 ))
    fi
  fi

  if [ $((SECONDS - last)) -ge "$PROGRESS_SECS" ]; then
    last=$SECONDS
    dir="${path%/*}"
    [ ${#dir} -gt 60 ] && dir="...${dir: -57}"
    printf '[%s] %s files scanned | %s images so far | in %s\n' \
      "$(hms $((SECONDS - start)))" "$(num "$total_files")" "$(num "$images")" "$dir"
  fi
done < <(find "$ROOT" -type f -print0)

echo ""
print_summary "Done:"
