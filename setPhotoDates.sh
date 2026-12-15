#!/usr/bin/env bash
#
# setPhotoDates.sh - correct the "date taken" of photos in one folder,
# for example when the camera's clock was wrong.
#
# The photos are all moved by the same amount, so that the EARLIEST photo
# lands on the date (and, if you give one, the time) you give. Every photo
# moves by exactly the same amount, so they stay in the order they were taken.
#   Example: photos dated 2003/01/20, new date 2007-03-20
#            -> every photo moves forward 1520 days to 2007/03/20;
#               the time of day is not changed.
#   Example: earliest photo 2003/01/01 00:01:19, new date "2007-02-06 04:32:19"
#            -> every photo moves forward 1497 days 4 hours 31 minutes.
#
# To change only SOME of the photos in a folder, add --only-before=YYYY-MM-DD:
# only photos whose date taken is before that day are moved; all other photos
# are left exactly as they are (not touched, not backed up).
#   Example: a camera clock reset to 2003/01/01 partway through a 2007 trip:
#     setPhotoDates.sh dry-run <folder> "2007-02-06 04:32:19" --only-before=2004-01-01
#
# The dates, and what happens to each:
#   Date taken (inside the photo: DateTimeOriginal, plus CreateDate and
#     ModifyDate, the other two dates the camera writes there)
#                          -> moved by the same amount.
#   File modified date     -> chosen per photo, automatically:
#                             * the new date taken, if that is LATER than
#                               the photo's current modified date;
#                             * otherwise NOW (the time of the change).
#                             Either way the modified date ends up later
#                             than before, so backup tools such as
#                             FreeFileSync and GoodSync see the change.
#   File created date      -> kept as it is: the photo is changed inside
#                             the same file, so the disk doesn't treat it
#                             as a new file.
# No date is ever set in the future: if any new date would be later than
# now, it STOPS.
# Not changed: the picture itself, the camera make/model, and everything
# else stored in the file.
#
# Usage:
#   setPhotoDates.sh dry-run <folder> <NEW-DATE> [--only-before=YYYY-MM-DD]
#   setPhotoDates.sh apply   <folder> <NEW-DATE> [--only-before=YYYY-MM-DD] [-y] [--mtime=MODE]
#   setPhotoDates.sh undo    [backup-folder]         [-y]
#
#   NEW-DATE        YYYY-MM-DD           move by whole days; times of day stay
#                   "YYYY-MM-DD HH:MM[:SS]"  the earliest photo gets exactly
#                                        this date and time (put it in quotes)
#   --only-before=YYYY-MM-DD
#                   change only photos taken before this day; leave the rest
#   --mtime=auto    (default) as described above
#   --mtime=now     always set the modified date to now
#   --mtime=taken   always set it to the new date taken. Careful: when
#                   dates move BACK, the modified date ends up older than
#                   your backup copy's, and a "newer file wins" backup rule
#                   could copy the old photo back over your fix.
#
# Why it matters: photo apps (Immich, digiKam, Shotwell, Google Photos...)
# use the date taken inside the photo. Recoll and backup tools use the
# file's modified date.
#
# Only photos directly inside <folder> are changed (not subfolders).
#
# Safety:
#   * Nothing is changed until everything has been checked. Any photo
#     without a date taken, or any other doubt, and it STOPS.
#   * Before changing anything, every photo that will change is copied to a
#     backup folder (photo-utils/date-backups/<date-time>/) and each copy is
#     checked byte for byte against the original.
#   * undo puts the exact original files back from that backup.
#   * Backups are never deleted by this script. Delete them yourself once
#     you're happy with the result.

set -u
set -o pipefail

SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
BACKUP_ROOT="$SCRIPT_DIR/date-backups"
EXT='jpg|jpeg|jpe|heic|heif|png|tif|tiff|arw|srf|sr2|cr2|cr3|crw|nef|nrw|dng|orf|rw2|raf|srw|pef'
TAB=$'\t'
NL=$'\n'
ASSUME_YES=0
MTIME_MODE=auto
ONLY_BEFORE=""

usage() {
    sed -n '3,/^$/p' "$0" | sed 's/^# \{0,1\}//; s/^#$//'
}

die() { printf 'ERROR: %s\n' "$*" >&2; exit 2; }

confirm() {
    (( ASSUME_YES )) && return 0
    [[ -t 0 ]] || die "Not running in a terminal, so I can't ask for confirmation. Add -y to confirm."
    local ans
    printf '\n'
    read -r -p "$1 Type 'yes' to continue: " ans
    [[ $ans == yes ]]
}

need_exiftool() {
    command -v exiftool >/dev/null 2>&1 \
        || die "exiftool is needed. Install it with: sudo apt install libimage-exiftool-perl"
}

hash_of() { sha256sum -- "$1" | cut -d' ' -f1; }

# "2003:01:20 10:15:00" -> "2003/01/20 10:15:00"
show() { local s=${1/:/\/}; printf '%s' "${s/:/\/}"; }

# "2003:01:20 10:15:00" -> seconds, counting the camera's time as UTC, so
# that daylight-saving changes on this computer never add or lose an hour.
exif_epoch() { local t=$1; date -u -d "${t:0:4}-${t:5:2}-${t:8:2} ${t:11}" +%s; }

# 131460 -> "1 day 12 hours 31 minutes" (sign ignored)
describe_shift() {
    local a=${1#-} out="" d h m s
    d=$(( a / 86400 )); h=$(( a % 86400 / 3600 )); m=$(( a % 3600 / 60 )); s=$(( a % 60 ))
    (( d )) && out+="$d day$( (( d == 1 )) || echo s) "
    (( h )) && out+="$h hour$( (( h == 1 )) || echo s) "
    (( m )) && out+="$m minute$( (( m == 1 )) || echo s) "
    (( s )) && out+="$s second$( (( s == 1 )) || echo s) "
    printf '%s' "${out% }"
}

# ---------------------------------------------------------------- planning

FILES=() OLD=() NEW=() MT=() PROBLEMS=() KEPT=() KEPT_T=()
SHIFT_SECS=0
WITH_TIME=0

make_plan() {
    local dir=$1 target=$2
    [[ -d $dir ]] || die "Not a folder: $dir"
    DIR=$(readlink -f -- "$dir") || die "Can't resolve: $dir"

    # New date: YYYY-MM-DD, or YYYY-MM-DD HH:MM[:SS] (a T instead of the space is fine too).
    local tdate ttime=""
    if [[ $target =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})([\ T]([0-9]{2}):([0-9]{2})(:([0-9]{2}))?)?$ ]]; then
        tdate=${BASH_REMATCH[1]}
        if [[ -n ${BASH_REMATCH[2]} ]]; then
            WITH_TIME=1
            ttime="${BASH_REMATCH[3]}:${BASH_REMATCH[4]}:${BASH_REMATCH[6]:-00}"
        fi
    else
        die "New date must look like YYYY-MM-DD or \"YYYY-MM-DD HH:MM:SS\", e.g. 2007-03-20 (got: $target)"
    fi
    if (( WITH_TIME )); then
        [[ $(date -u -d "$tdate $ttime" '+%F %T' 2>/dev/null) == "$tdate $ttime" ]] \
            || die "Not a real date and time: $target"
        TARGET="$tdate $ttime"
    else
        [[ $(date -u -d "$tdate" +%F 2>/dev/null) == "$tdate" ]] \
            || die "Not a real date: $target"
        TARGET=$tdate
    fi

    local all=()
    mapfile -d '' all < <(
        find "$DIR" -mindepth 1 -maxdepth 1 -type f \
             -regextype posix-extended -iregex ".*\.($EXT)" -print0 2>/dev/null | LC_ALL=C sort -z
    )
    (( ${#all[@]} > 0 )) || die "No photos found directly inside: $DIR"

    [[ -w $DIR ]] || PROBLEMS+=("Can't write in this folder (permissions): $DIR")

    # Read every photo's date taken in one exiftool run.
    declare -A dto=()
    local path t
    while IFS=$TAB read -r path t; do
        dto[$path]=$t
    done < <(
        printf '%s\0' "${all[@]}" \
            | xargs -0 -r exiftool -q -q -m -p "\${Directory}/\${FileName}${TAB}\${DateTimeOriginal}" 2>/dev/null
    )

    # Photos on or after this are left alone (only with --only-before).
    local cutoff=""
    [[ -n $ONLY_BEFORE ]] && cutoff="${ONLY_BEFORE//-/:} 00:00:00"

    local f earliest=""
    for f in "${all[@]}"; do
        if [[ $f == *"$TAB"* || $f == *"$NL"* ]]; then
            PROBLEMS+=("${f##*/}: file name contains a tab or line break."); continue
        fi
        t=${dto[$f]:-}
        if [[ ! $t =~ ^[0-9]{4}:[0-9]{2}:[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ || $t == 0000* ]]; then
            PROBLEMS+=("${f##*/}: has no usable date taken (${t:-none}), so I can't tell whether or how to move it.")
            continue
        fi
        if [[ -n $cutoff && ! $t < $cutoff ]]; then
            KEPT+=("$f"); KEPT_T+=("$t"); continue          # left alone
        fi
        [[ -L $f ]] && { PROBLEMS+=("${f##*/}: is a link, not a photo file."); continue; }
        [[ -w $f ]] || { PROBLEMS+=("${f##*/}: can't be changed (permissions)."); continue; }
        FILES+=("$f")
        [[ -z $earliest || $t < $earliest ]] && earliest=$t
    done
    (( ${#PROBLEMS[@]} > 0 )) && return
    (( ${#FILES[@]} > 0 )) || die "No photos dated before $ONLY_BEFORE in: $DIR (nothing to change)."

    if (( WITH_TIME )); then
        SHIFT_SECS=$(( $(date -u -d "$TARGET" +%s) - $(exif_epoch "$earliest") ))
    else
        local d0=${earliest:0:10}; d0=${d0//:/-}
        SHIFT_SECS=$(( $(date -u -d "$TARGET" +%s) - $(date -u -d "$d0" +%s) ))
    fi

    for f in "${FILES[@]}"; do
        t=${dto[$f]}
        OLD+=("$t")
        NEW+=("$(date -u -d "@$(( $(exif_epoch "$t") + SHIFT_SECS ))" '+%Y:%m:%d %H:%M:%S')")
    done

    # Modified date for each photo (see --mtime).
    local m new_epoch i
    for i in "${!FILES[@]}"; do
        m=$(stat -c %Y -- "${FILES[$i]}")
        new_epoch=$(date -d "$(show "${NEW[$i]}" | tr / -)" +%s)
        case $MTIME_MODE in
            taken) MT[$i]=taken ;;
            now)   MT[$i]=now ;;
            *)     if (( new_epoch > m )); then MT[$i]=taken; else MT[$i]=now; fi ;;
        esac
    done

    # Never set a date in the future.
    local now
    now=$(date '+%Y:%m:%d %H:%M:%S')
    for i in "${!FILES[@]}"; do
        if [[ ${NEW[$i]} > $now ]]; then
            PROBLEMS+=("${FILES[$i]##*/}: new date $(show "${NEW[$i]}") would be in the future.")
        fi
    done
}

print_plan() {
    printf 'Folder: %s\n\n' "$DIR"
    if (( ${#PROBLEMS[@]} > 0 )); then
        printf 'PROBLEMS (nothing will be changed until these are resolved):\n'
        local p; for p in "${PROBLEMS[@]}"; do printf '  * %s\n' "$p"; done
        return
    fi
    local i n_taken=0 n_now=0
    if (( ${#KEPT[@]} > 0 )); then
        printf 'Left alone (taken on or after %s):\n' "$ONLY_BEFORE"
        for i in "${!KEPT[@]}"; do
            printf '  %-28s %s  (not changed)\n' "${KEPT[$i]##*/}" "$(show "${KEPT_T[$i]}")"
        done
        printf '\nChanged:\n'
    fi
    for i in "${!FILES[@]}"; do
        printf '  %-28s %s  ->  %s   (modified date: %s)\n' "${FILES[$i]##*/}" \
            "$(show "${OLD[$i]}")" "$(show "${NEW[$i]}")" \
            "$([[ ${MT[$i]} == taken ]] && echo 'date taken' || echo now)"
        [[ ${MT[$i]} == taken ]] && n_taken=$((n_taken + 1)) || n_now=$((n_now + 1))
    done
    printf '\nModified dates: %d set to the new date taken, %d set to now.\n' "$n_taken" "$n_now"
    if (( ${#KEPT[@]} > 0 )); then
        printf '%d photos left alone, %d photos changed. ' "${#KEPT[@]}" "${#FILES[@]}"
    else
        printf '\n%d photos. ' "${#FILES[@]}"
    fi
    local how="times of day stay the same"
    (( SHIFT_SECS % 86400 == 0 )) || how="times of day change too"
    if (( SHIFT_SECS == 0 )); then
        printf 'The earliest photo is already on %s; nothing to change.\n' "$TARGET"
    elif (( SHIFT_SECS > 0 )); then
        printf 'Every changed date moves FORWARD %s; %s.\n' "$(describe_shift "$SHIFT_SECS")" "$how"
    else
        printf 'Every changed date moves BACK %s; %s.\n' "$(describe_shift "$SHIFT_SECS")" "$how"
    fi

    # Show where the changed photos land next to the ones left alone.
    if (( ${#KEPT[@]} > 0 && SHIFT_SECS != 0 )); then
        local lastkept="" firstnew="" t
        for t in "${KEPT_T[@]}"; do [[ -z $lastkept || $t > $lastkept ]] && lastkept=$t; done
        for t in "${NEW[@]}";    do [[ -z $firstnew || $t < $firstnew ]] && firstnew=$t; done
        printf 'Latest photo left alone: %s.  First changed photo will be: %s.\n' \
            "$(show "$lastkept")" "$(show "$firstnew")"
        [[ $firstnew > $lastkept ]] \
            || printf 'NOTE: some changed photos will now come BEFORE photos that were left alone.\n'
    fi
}

# ---------------------------------------------------------------- commands

cmd_dry_run() {
    (( $# == 2 )) || { usage; exit 2; }
    need_exiftool
    make_plan "$1" "$2"
    print_plan
    printf '\nDRY RUN: nothing was changed.\n'
    (( ${#PROBLEMS[@]} == 0 )) || exit 1
}

BK=""
fail() {
    printf '\nSTOPPED: %s\n' "$1" >&2
    if [[ -n $BK ]]; then
        printf 'Your original photos are safe in: %s\n' "$BK" >&2
        printf 'To put them back:  %s undo "%s"\n' "$0" "$BK" >&2
    fi
    exit 3
}

cmd_apply() {
    (( $# == 2 )) || { usage; exit 2; }
    need_exiftool
    make_plan "$1" "$2"
    print_plan
    (( ${#PROBLEMS[@]} == 0 )) || { printf '\nSTOPPED: nothing was changed.\n'; exit 1; }
    (( SHIFT_SECS != 0 )) || exit 0

    # Enough room for the backup copies (plus 10%)?
    local need avail
    need=$(du -cb -- "${FILES[@]}" | tail -n 1 | cut -f1)
    mkdir -p -- "$BACKUP_ROOT" || die "Can't create backup folder: $BACKUP_ROOT"
    avail=$(( $(df -P -B1 -- "$BACKUP_ROOT" | awk 'NR==2 {print $4}') ))
    (( avail > need + need / 10 )) \
        || die "Not enough free space for the backup copies (need $need bytes, have $avail) in $BACKUP_ROOT"

    confirm "Change the dates of these ${#FILES[@]} photos?" || { printf 'Cancelled. Nothing was changed.\n'; exit 1; }

    BK="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
    [[ ! -e $BK ]] || die "Backup folder already exists, try again in a second: $BK"
    mkdir -- "$BK" || die "Can't create: $BK"
    local LOG="$BK/undo.log"
    {
        printf '# setPhotoDates undo log\n'
        printf '# created: %s\n' "$(date)"
        printf '# folder: %s\n' "$DIR"
        printf '# new date: %s (shift %d seconds = %s%s)\n' "$TARGET" "$SHIFT_SECS" \
            "$( (( SHIFT_SECS < 0 )) && echo '-')" "$(describe_shift "$SHIFT_SECS")"
        [[ -n $ONLY_BEFORE ]] && printf '# only photos taken before: %s\n' "$ONLY_BEFORE"
        printf 'MTIME\t%s\n' "$MTIME_MODE"
    } > "$LOG" || fail "Can't write the undo log."

    # 1. Back up every photo that will change and check each copy byte for byte.
    printf '\nBacking up %d photos to %s ...\n' "${#FILES[@]}" "$BK"
    local i f b h
    for i in "${!FILES[@]}"; do
        f=${FILES[$i]}
        b="$BK/${f##*/}"
        cp -p -- "$f" "$b"     || fail "Couldn't back up: $f"
        cmp -s -- "$f" "$b"    || fail "Backup copy doesn't match the original: $f"
        h=$(hash_of "$f")      || fail "Couldn't read: $f"
        printf 'BEFORE\t%s\t%s\t%s\n' "$f" "$b" "$h" >> "$LOG" || fail "Can't write the undo log."
    done

    # 2. Change the three camera dates (exiftool writes a new file and only
    #    then replaces the old one, so a photo is never half-written).
    printf 'Changing dates ...\n'
    local a=${SHIFT_SECS#-} sh_val shift_arg
    sh_val="0:0:$(( a / 86400 )) $(( a % 86400 / 3600 )):$(( a % 3600 / 60 )):$(( a % 60 ))"
    if (( SHIFT_SECS > 0 )); then
        shift_arg="-AllDates+=$sh_val"
    else
        shift_arg="-AllDates-=$sh_val"
    fi
    # -overwrite_original_in_place writes the change into the same file, so
    # the file keeps its created date. (The backups made above protect the
    # photos if this is interrupted.)
    printf 'EDITING\n' >> "$LOG" || fail "Can't write the undo log."
    exiftool -q -q -m -overwrite_original_in_place -P "$shift_arg" -- "${FILES[@]}" \
        || fail "exiftool reported an error while changing dates."

    # 3. Check each photo, set its file date, and record the result.
    local got
    for i in "${!FILES[@]}"; do
        f=${FILES[$i]}
        got=$(exiftool -q -q -m -s -s -s -DateTimeOriginal -- "$f")
        [[ $got == "${NEW[$i]}" ]] \
            || fail "Date taken of ${f##*/} is '$got', expected '${NEW[$i]}'."
        if [[ ${MT[$i]} == taken ]]; then
            touch -d "$(show "${NEW[$i]}" | tr / -)" -- "$f" || fail "Couldn't set the file date of: $f"
        else
            touch -- "$f" || fail "Couldn't set the file date of: $f"
        fi
        h=$(hash_of "$f") || fail "Couldn't read: $f"
        printf 'AFTER\t%s\t%s\n' "$f" "$h" >> "$LOG" || fail "Can't write the undo log."
    done

    printf '\nDone: %d photos changed; the earliest of them is now %s.\n' "${#FILES[@]}" "$TARGET"
    (( ${#KEPT[@]} > 0 )) && printf '%d photos were left alone.\n' "${#KEPT[@]}"
    printf 'Original photos are kept in: %s\n' "$BK"
    printf 'To put them back:  %s undo\n' "$0"
}

cmd_undo() {
    local bk=${1:-}
    if [[ -z $bk ]]; then
        local all=("$BACKUP_ROOT"/*/undo.log)
        (( ${#all[@]} > 0 )) && [[ -f ${all[-1]} ]] || die "No backups to undo found in: $BACKUP_ROOT"
        bk=${all[-1]%/undo.log}
    fi
    bk=${bk%/}
    local LOG="$bk/undo.log"
    [[ -f $LOG ]] || die "No undo log in: $bk (already undone? then it is named undo.log.undone)"

    declare -A before_hash=() backup=() after_hash=() restoring=()
    local order=() kind a b c editing=0 mtime_mode=taken
    while IFS=$TAB read -r kind a b c; do
        case $kind in
            BEFORE)  order+=("$a"); backup[$a]=$b; before_hash[$a]=$c ;;
            AFTER)   after_hash[$a]=$b ;;
            EDITING) editing=1 ;;
            MTIME)   mtime_mode=$a ;;
            RESTORE) restoring[$a]=1 ;;
            \#*|'') ;;
            *) die "Undo log line not understood; stopping without changes: $kind" ;;
        esac
    done < "$LOG"
    (( ${#order[@]} > 0 )) || die "Undo log lists no photos: $LOG"

    local todo=() problems=() f h
    declare -A cur_mtime=()
    for f in "${order[@]}"; do
        [[ -f ${backup[$f]} ]] || { problems+=("Backup copy missing: ${backup[$f]}"); continue; }
        [[ $(hash_of "${backup[$f]}") == "${before_hash[$f]}" ]] \
            || { problems+=("Backup copy doesn't match what was saved: ${backup[$f]}"); continue; }
        if [[ ! -e $f ]]; then
            todo+=("$f")                           # photo gone: put it back
            continue
        fi
        cur_mtime[$f]=$(stat -c %Y -- "$f")
        h=$(hash_of "$f")
        if [[ $h == "${before_hash[$f]}" ]]; then
            :                                      # already the original
        elif [[ -n ${after_hash[$f]:-} && $h == "${after_hash[$f]}" ]]; then
            todo+=("$f")
        elif [[ -n ${restoring[$f]:-} ]]; then
            todo+=("$f")                           # an earlier undo was interrupted
        elif (( editing )) && [[ -z ${after_hash[$f]:-} ]]; then
            todo+=("$f")                           # the date change was interrupted
        else
            problems+=("${f##*/} was changed after the date change (by something else), so I won't overwrite it.")
        fi
    done

    printf 'Backup: %s\n\n' "$bk"
    for f in "${todo[@]}"; do printf '  restore original  %s\n' "$f"; done
    if (( ${#problems[@]} > 0 )); then
        printf '\nPROBLEMS:\n'
        for f in "${problems[@]}"; do printf '  * %s\n' "$f"; done
        printf '\nSTOPPED: nothing was changed.\n'
        exit 1
    fi
    if (( ${#todo[@]} == 0 )); then
        printf 'All photos are already back to their originals.\n'
        mv -n -- "$LOG" "$LOG.undone"
        exit 0
    fi
    confirm "Put back the original ${#todo[@]} photos?" || { printf 'Cancelled. Nothing was changed.\n'; exit 1; }

    # Copy the original contents back into the same file, so it keeps its
    # created date. The backup stays untouched, so if this is interrupted,
    # running undo again finishes the job.
    for f in "${todo[@]}"; do
        printf 'RESTORE\t%s\n' "$f" >> "$LOG" || { printf "STOPPED: can't write the undo log\n" >&2; exit 3; }
        if [[ -e $f ]]; then
            cat -- "${backup[$f]}" > "$f"         || { printf 'STOPPED: could not put back %s; run undo again\n' "$f" >&2; exit 3; }
        else
            cp -p -- "${backup[$f]}" "$f"         || { printf 'STOPPED: could not put back %s; run undo again\n' "$f" >&2; exit 3; }
        fi
        # Modified date: with --mtime=taken, back to the original. Otherwise
        # back to the original only if that is later than the current one,
        # else now - so backup tools notice the restore too.
        if [[ $mtime_mode == taken ]] || [[ $(stat -c %Y -- "${backup[$f]}") -gt ${cur_mtime[$f]:-0} ]]; then
            touch -r "${backup[$f]}" -- "$f"      || { printf 'STOPPED: could not reset the date of %s\n' "$f" >&2; exit 3; }
        else
            touch -- "$f"                         || { printf 'STOPPED: could not set the date of %s\n' "$f" >&2; exit 3; }
        fi
        [[ $(hash_of "$f") == "${before_hash[$f]}" ]] \
            || { printf 'STOPPED: %s does not match its original after restoring; run undo again\n' "$f" >&2; exit 3; }
    done
    mv -n -- "$LOG" "$LOG.undone"
    printf '\nUndo complete: %d original photos put back.\n' "${#todo[@]}"
    printf 'The backup copies are still in %s; delete them when you no longer need them.\n' "$bk"
}

# ---------------------------------------------------------------- main

[[ $# -ge 1 ]] || { usage; exit 2; }
CMD=$1; shift
ARGS=()
for a in "$@"; do
    case $a in
        -y|--yes) ASSUME_YES=1 ;;
        --mtime=now) MTIME_MODE=now ;;
        --mtime=auto) MTIME_MODE=auto ;;
        --mtime=taken) MTIME_MODE=taken ;;
        --only-before=*)
            ONLY_BEFORE=${a#--only-before=}
            [[ $ONLY_BEFORE =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && $(date -u -d "$ONLY_BEFORE" +%F 2>/dev/null) == "$ONLY_BEFORE" ]] \
                || die "--only-before needs a real date like 2004-01-01 (got: $ONLY_BEFORE)" ;;
        -h|--help) usage; exit 0 ;;
        -*) die "Unknown option: $a" ;;
        *) ARGS+=("$a") ;;
    esac
done

case $CMD in
    dry-run) cmd_dry_run "${ARGS[@]}" ;;
    apply)   cmd_apply   "${ARGS[@]}" ;;
    undo)    (( ${#ARGS[@]} <= 1 )) || die "undo takes at most one backup folder."
             [[ -z $ONLY_BEFORE ]] || die "--only-before is not used with undo."
             cmd_undo "${ARGS[@]}" ;;
    -h|--help|help) usage ;;
    *) usage; exit 2 ;;
esac
