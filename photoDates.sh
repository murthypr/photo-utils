#!/usr/bin/env bash
#
# photoDates.sh - list the dates of every photo in a folder, as CSV.
#
# Columns:
#   photoname          file name (with -r: path relative to the folder)
#   OriginalDateTime   camera "date taken" stored inside the photo (EXIF
#                      DateTimeOriginal). Empty if the photo has none.
#   CreatedDateTime    when this copy of the file was created on this disk.
#                      Empty if the file system doesn't record it.
#   ModifiedDateTime   when the file's contents were last changed.
#   CameraMake         camera maker stored inside the photo (EXIF Make).
#   CameraModel        camera model stored inside the photo (EXIF Model).
#                      Both are empty if the photo doesn't record them.
#
# Usage:
#   photoDates.sh [-r] [-t] [folder]            print the CSV on screen
#   photoDates.sh [-r] [-t] [folder] > out.csv  save it to a file
#
#   folder   defaults to the current folder
#   -t       include the time (YYYY/MM/DD HH:MM:SS); without it, dates
#            only (YYYY/MM/DD)
#   -r       also include photos in subfolders (hidden folders such as
#            .comments are skipped)
#
# This script only reads. It never changes, moves or deletes anything.

set -u
set -o pipefail

SEP=$'\x1f'    # field separator for exiftool output (never in file names)
EXT='jpg|jpeg|jpe|heic|heif|png|tif|tiff|gif|webp|bmp|arw|srf|sr2|cr2|cr3|crw|nef|nrw|dng|orf|rw2|raf|srw|pef|x3f|3fr|erf|kdc|mrw|mos|raw|rwl|iiq'

usage() {
    sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//; s/^#$//'
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

# Remove spaces at the start and end (some cameras pad these fields).
trim() {
    local s=$1
    s=${s#"${s%%[![:space:]]*}"}
    s=${s%"${s##*[![:space:]]}"}
    printf '%s' "$s"
}

# Quote a CSV field only when it has a value.
csv_opt() {
    [[ -n $1 ]] && csv "$1"
}

csv() {
    local s=${1//\"/\"\"}
    printf '"%s"' "$s"
}

recursive=0
with_time=0
dir=""
for a in "$@"; do
    case $a in
        -r|--recursive) recursive=1 ;;
        -t|--time) with_time=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "Unknown option: $a (try --help)" ;;
        *) [[ -z $dir ]] || die "Only one folder, please. (Put quotes around paths with spaces.)"
           dir=$a ;;
    esac
done
[[ -n $dir ]] || dir=.
[[ -d $dir ]] || die "Not a folder: $dir"
command -v exiftool >/dev/null 2>&1 \
    || die "exiftool is needed. Install it with: sudo apt install libimage-exiftool-perl"

# Remove trailing slashes so paths match exactly between find and exiftool.
while [[ $dir == */ && $dir != / ]]; do dir=${dir%/}; done

# Find the photos (by file extension, any upper/lower case), sorted by name.
files=()
if (( recursive )); then
    mapfile -d '' files < <(
        find "$dir" -mindepth 1 \( -type d -name '.*' -prune \) -o \
             \( -type f -regextype posix-extended -iregex ".*\.($EXT)" -print0 \) 2>/dev/null \
            | LC_ALL=C sort -z
    )
else
    mapfile -d '' files < <(
        find "$dir" -mindepth 1 -maxdepth 1 -type f \
             -regextype posix-extended -iregex ".*\.($EXT)" -print0 2>/dev/null \
            | LC_ALL=C sort -z
    )
fi

# Date format and length: dates only by default, date and time with -t.
if (( with_time )); then
    exif_fmt='%Y/%m/%d %H:%M:%S'; keep=19
else
    exif_fmt='%Y/%m/%d'; keep=10
fi

# Read every photo's date taken with one exiftool run (much faster than
# one run per photo). Keyed by the same path that find printed.
declare -A taken=() make=() model=()
if (( ${#files[@]} > 0 )); then
    while IFS=$SEP read -r path t mk md; do
        taken[$path]=$t
        make[$path]=$(trim "$mk")
        model[$path]=$(trim "$md")
    done < <(
        printf '%s\0' "${files[@]}" \
            | xargs -0 -r exiftool -q -q -m -fast2 -d "$exif_fmt" \
                  -p "\${Directory}/\${FileName}${SEP}\${DateTimeOriginal}${SEP}\${Make}${SEP}\${Model}" 2>/dev/null
    )
fi

# Quote a CSV field: wrap in double quotes, double any quotes inside.

printf 'photoname, OriginalDateTime, CreatedDateTime, ModifiedDateTime, CameraMake, CameraModel\n'
for f in "${files[@]}"; do
    name=${f#"$dir"/}
    created=""
    modified=""
    if st=$(stat -c '%w|%y' -- "$f" 2>/dev/null); then
        created=${st%%|*}
        modified=${st#*|}
        [[ $created == "-" ]] && created=""
        created=${created:0:keep}     # drop fractions of a second and time zone
        modified=${modified:0:keep}
        created=${created//-//}       # 2008-09-20 -> 2008/09/20
        modified=${modified//-//}
    fi
    printf '%s, %s, %s, %s, %s, %s\n' "$(csv "$name")" "${taken[$f]:-}" "$created" "$modified" \
        "$(csv_opt "${make[$f]:-}")" "$(csv_opt "${model[$f]:-}")"
done

printf '%d photos listed.\n' "${#files[@]}" >&2
