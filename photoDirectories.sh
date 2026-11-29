#!/usr/bin/env bash
#
# photoDirectories - level one layer of photo event folders.
#
# Expected layout:   <photos>/<YYYY>/<YYYY-MM-DD - Suffix>/...
#
#   Case 1  The folder holds no subfolders (just photos)  -> left alone.
#   Case 2  The folder holds exactly one subfolder and nothing else:
#             2005/2005-08-28 - Sony/xxx  ->  2005/2005-08-28 - xxx - Sony
#   Case 3  The folder holds several subfolders and nothing else.
#           Each subfolder gets the date of its earliest photo (camera
#           "date taken", read with exiftool):
#             2005/2005-07-27 - Sony/San Diego   (earliest photo 2005-06-30)
#                 ->  2005/2005-06-30 - San Diego - Sony
#             2005/2005-07-27 - Sony/San Jose    (earliest photo 2005-07-27)
#                 ->  2005/2005-07-27 - San Jose - Sony
#           Subfolders whose earliest photos fall on the same day are
#           numbered in the order the photos were taken:
#                 ->  2005/2005-07-27 - 1. San Jose - Sony
#                 ->  2005/2005-07-27 - 2. Wedding Prep - Sony
#           It STOPS (reports a problem) if a subfolder has no photo with a
#           date taken, if two subfolders start at exactly the same time, or
#           if an earliest photo is later than the folder date.
#           If an earliest photo is in an EARLIER year, the subfolder is
#           still renamed with that date but stays in the current year
#           folder; it is listed at the end so you can move it yourself:
#             2006/2006-01-01 - Sony/Christmas 2005  (earliest 2005-12-19)
#                 ->  2006/2005-12-19 - Christmas 2005 - Sony
#
#   A folder whose name has more than one " - " is treated as already
#   levelled and left alone.
#   In cases 2 and 3 the now-empty original folder is removed with rmdir.
#
#   Also left alone: a folder whose only subfolders are ".comments"
#   (keyword XML files) and/or "photooriginals" or "photo originals"
#   (originals kept by the photo editor; upper/lower case ignored for
#   these two names only), with or without photos next to them. If such a folder
#   also has other subfolders, it is reported as a problem.
#
# Usage:
#   photoDirectories dry-run <photos-folder | year-folder>
#   photoDirectories apply   <photos-folder | year-folder>  [-y]
#   photoDirectories undo    [undo-log-file]                [-y]
#
#   <photos-folder> is the folder that holds the year folders (2005, 2006, ...).
#   You can also point it at a single year folder, e.g. .../Photos/2005
#
# Safety rules (the whole point of this script):
#   * It never deletes a file. There is no `rm` anywhere in this script.
#     The only removal is `rmdir`, which the system itself refuses to do
#     on a folder that is not empty.
#   * Everything is planned and checked BEFORE anything is touched. If any
#     folder looks unusual (files next to subfolders, unexpected name, hidden
#     subfolder, name clash, ...) the script lists every problem and STOPS
#     without changing anything.
#   * Moves use `mv -n -T` (never overwrite, never move "into" something),
#     and each move is verified afterwards, including a count of the items
#     inside the moved folder.
#   * Each step is written to an undo log BEFORE it is carried out, so even
#     an interrupted run can be undone with `photoDirectories undo`.

set -u
set -o pipefail
shopt -s nullglob dotglob

SCRIPT_DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
LOG_DIR="$SCRIPT_DIR/undo-logs"

DATE_RE='^([0-9]{4}-[0-9]{2}-[0-9]{2}) - (.+)$'
YEAR_RE='^[0-9]{4}$'
TAB=$'\t'
NL=$'\n'

ASSUME_YES=0
ROOT=""

# Plan built by make_plan
PLAN_TYPE=()     # MOVE | RMDIR | HEADER
PLAN_SRC=()
PLAN_DST=()
PLAN_COUNT=()    # number of items inside a folder being moved
PLAN_WHEN=()     # earliest date taken (YYYYmmddHHMMSS) when numbered by date
HAVE_EXIFTOOL=0
OTHER_YEAR=()    # new folders whose date is in another year (left for you to move)
N_LEVELLED=0
PROBLEMS=()
NOTES=()
declare -A CLAIMED=()
N_EVENTS=0
N_LEAVE=0
N_COMMENTS=0
N_ORIG=0
N_BOTH=0
N_SINGLE=0
N_MULTI=0

# ---------------------------------------------------------------- helpers

usage() {
    cat <<'EOF'
Usage:
  photoDirectories dry-run <photos-folder | year-folder>
        Show what would change. Changes nothing.

  photoDirectories apply <photos-folder | year-folder> [-y]
        Show the plan, ask for confirmation, then make the changes.
        Every step is recorded in an undo log.

  photoDirectories undo [undo-log-file] [-y]
        Reverse a previous apply. Without a file name, the most recent
        undo log is used.

  -y    Don't ask for confirmation.
EOF
}

die()     { printf 'ERROR: %s\n' "$*" >&2; exit 2; }
problem() { PROBLEMS+=("$1"); }
note()    { NOTES+=("$1"); }

has_bad_chars() { [[ $1 == *"$TAB"* || $1 == *"$NL"* ]]; }

name_too_long() {
    local LC_ALL=C
    (( ${#1} > 255 ))
}

# Show a path relative to the folder given on the command line.
rel() {
    if [[ -n $ROOT && $1 == "$ROOT"/* ]]; then
        printf '%s' "${1#"$ROOT"/}"
    else
        printf '%s' "$1"
    fi
}

# Count everything inside a folder (files and folders, at any depth).
# Prints the count; returns non-zero if anything could not be read.
count_items() {
    local n
    n=$(find "$1" -mindepth 1 -printf 'x' | wc -c) || return 1
    printf '%s' "$n"
}

# For one dated folder, find the earliest camera "date taken" (EXIF
# DateTimeOriginal) inside each of its subfolders, at any depth.
# Result: EARLY[<subfolder name>]=YYYYmmddHHMMSS (missing if none).
#   * One exiftool run per dated folder (not one per subfolder).
#   * The file list comes from `find`, which never follows links, so a
#     link pointing elsewhere (or back to itself) can't make it run forever.
#   * Hidden folders such as .comments are skipped.
declare -A EARLY=()
scan_dates() {
    local ev=$1 t dir r s
    EARLY=()
    while IFS=$TAB read -r t dir; do
        [[ $t =~ ^[0-9]{14}$ && $t != 0000* ]] || continue
        [[ $dir == "$ev"/* ]] || continue
        r=${dir#"$ev"/}
        s=${r%%/*}
        if [[ -z ${EARLY[$s]+x} || $t < ${EARLY[$s]} ]]; then
            EARLY[$s]=$t
        fi
    done < <(
        find "$ev" -mindepth 1 \( -type d -name '.*' -prune \) -o \( -type f ! -name "*$NL*" -print0 \) 2>/dev/null \
            | xargs -0 -r exiftool -q -q -m -fast2 -d '%Y%m%d%H%M%S' \
                  -p "\${DateTimeOriginal}${TAB}\${Directory}" 2>/dev/null
    )
}

# One-line progress message on the terminal (not shown when output is
# redirected to a file).
progress() {
    [[ -t 2 ]] || return 0
    local msg=$1
    (( ${#msg} > 100 )) && msg="${msg:0:97}..."
    printf '\r\033[K%s' "$msg" >&2
}
progress_done() {
    [[ -t 2 ]] || return 0
    printf '\r\033[K' >&2
}

fmt_time() {
    local t=$1
    printf '%s-%s-%s %s:%s:%s' "${t:0:4}" "${t:4:2}" "${t:6:2}" "${t:8:2}" "${t:10:2}" "${t:12:2}"
}

confirm() {
    (( ASSUME_YES )) && return 0
    if [[ ! -t 0 ]]; then
        die "Not running in a terminal, so I can't ask for confirmation. Add -y to confirm."
    fi
    local ans
    printf '\n'
    read -r -p "$1 Type 'yes' to continue: " ans
    [[ $ans == yes ]]
}

# ---------------------------------------------------------------- planning

plan_event() {
    local ev=$1
    local parent=${ev%/*}
    local name=${ev##*/}
    N_EVENTS=$((N_EVENTS + 1))

    # More than one " - " in the name: treat as already levelled, skip.
    if [[ $name == *" - "*" - "* ]]; then
        N_LEVELLED=$((N_LEVELLED + 1))
        return
    fi

    if [[ ! -r $ev || ! -x $ev ]]; then
        problem "$(rel "$ev"): can't read this folder (permissions)."
        return
    fi

    local subs=() others=() p
    for p in "$ev"/*; do
        if [[ -L $p ]]; then
            others+=("${p##*/} (a link)")
        elif [[ -d $p ]]; then
            subs+=("${p##*/}")
        else
            others+=("${p##*/}")
        fi
    done

    # Case 1: no subfolders -> nothing to do.
    if (( ${#subs[@]} == 0 )); then
        N_LEAVE=$((N_LEAVE + 1))
        return
    fi

    # Known helper subfolders made by other programs:
    #   .comments       keyword XML files from the tagging run
    #   photooriginals  originals kept by the photo editor; also
    #   photo originals "photo originals" with one space. Both in any upper/lower case.
    # A folder whose only subfolders are these is left exactly as it is.
    local real=() s has_comments=0 has_orig=0
    for s in "${subs[@]}"; do
        if [[ $s == .comments ]]; then
            has_comments=1
        elif [[ ${s,,} == photooriginals || ${s,,} == "photo originals" ]]; then
            has_orig=1
        else
            real+=("$s")
        fi
    done
    if (( ${#real[@]} == 0 )); then
        if (( has_comments && has_orig )); then
            N_BOTH=$((N_BOTH + 1))
        elif (( has_comments )); then
            N_COMMENTS=$((N_COMMENTS + 1))
        else
            N_ORIG=$((N_ORIG + 1))
        fi
        return
    fi
    if (( has_comments || has_orig )); then
        local which=""
        (( has_comments )) && which=".comments"
        (( has_orig )) && which+="${which:+ and }photooriginals"
        local eg="'${real[0]}'"
        (( ${#real[@]} > 1 )) && eg+=", ..."
        problem "$(rel "$ev"): has $which AND other subfolder(s) ($eg). Not sure what to do."
        return
    fi

    # From here on, the folder has subfolders. Be strict.
    if (( ${#others[@]} > 0 )); then
        local eg="'${others[0]}'"
        (( ${#others[@]} > 1 )) && eg+=", '${others[1]}'"
        (( ${#others[@]} > 2 )) && eg+=", ..."
        problem "$(rel "$ev"): has ${#subs[@]} subfolder(s) AND ${#others[@]} other item(s) ($eg). Not sure what to do with those."
        return
    fi
    if has_bad_chars "$name"; then
        problem "$(rel "$ev"): folder name contains a tab or line break."
        return
    fi
    if [[ ! $name =~ $DATE_RE ]]; then
        problem "$(rel "$ev"): has subfolders, but its name isn't in the form 'YYYY-MM-DD - Suffix'."
        return
    fi
    local date=${BASH_REMATCH[1]}
    local suffix=${BASH_REMATCH[2]}

    local evdev
    evdev=$(stat -c %d -- "$ev") || { problem "$(rel "$ev"): can't inspect this folder."; return; }

    # Check every subfolder before deciding anything.
    local total=${#subs[@]}
    local k bad=0 sub src cnt sdev
    local cnts=()
    for k in "${!subs[@]}"; do
        sub=${subs[$k]}
        src="$ev/$sub"
        cnts[$k]=""
        if has_bad_chars "$sub"; then
            problem "$(rel "$src"): subfolder name contains a tab or line break."; bad=1; continue
        fi
        if [[ $sub == .* ]]; then
            problem "$(rel "$src"): hidden subfolder (name starts with '.'). Not sure it should be moved."; bad=1; continue
        fi
        sdev=$(stat -c %d -- "$src") || { problem "$(rel "$src"): can't inspect this subfolder."; bad=1; continue; }
        if [[ $sdev != "$evdev" ]]; then
            problem "$(rel "$src"): is on a different disk/mount than its parent."; bad=1; continue
        fi
        if ! cnt=$(count_items "$src" 2>/dev/null); then
            problem "$(rel "$src"): something inside can't be read (permissions)."; bad=1; continue
        fi
        cnts[$k]=$cnt
    done
    (( bad )) && return

    # Decide the numbering order.
    # Several subfolders: by the camera "date taken" of each subfolder's
    # earliest photo. No usable date, or two equal times -> problem.
    local order=() times=() t prev
    if (( total == 1 )); then
        order=(0)
        times=("")
    else
        if (( ! HAVE_EXIFTOOL )); then
            problem "$(rel "$ev"): has $total subfolders. Numbering them by date taken needs exiftool (install: sudo apt install libimage-exiftool-perl)."
            return
        fi
        progress "Reading photo dates in $(rel "$ev") ..."
        scan_dates "$ev"
        for k in "${!subs[@]}"; do
            t=${EARLY[${subs[$k]}]:-}
            times[$k]=$t
            if [[ -z $t ]]; then
                problem "$(rel "$ev/${subs[$k]}"): no photo with a camera 'date taken', so its place in the order is unclear."
                bad=1
            fi
        done
        (( bad )) && return
        mapfile -t order < <(
            for k in "${!subs[@]}"; do printf '%s %s\n' "${times[$k]}" "$k"; done \
                | LC_ALL=C sort -k1,1 -k2,2n | cut -d' ' -f2
        )
        if (( ${#order[@]} != total )); then
            problem "$(rel "$ev"): couldn't put the subfolders in date order."
            return
        fi
        prev=""
        for k in "${order[@]}"; do
            if [[ ${times[$k]} == "$prev" ]]; then
                problem "$(rel "$ev"): two subfolders have the same earliest date taken ($(fmt_time "$prev")), so their order is unclear."
                return
            fi
            prev=${times[$k]}
        done
    fi

    # Several subfolders: each one is dated by its earliest photo.
    # That date must be on or before the folder's date. It may be in an
    # earlier year: the folder is still renamed but stays in the current
    # year folder, and is listed so you can move it yourself.
    # Subfolders sharing a date are numbered 1., 2., ... in photo order;
    # a subfolder with a date of its own gets no number.
    local newdates=() d
    declare -A per_date=() seq_in_date=()
    if (( total > 1 )); then
        for k in "${order[@]}"; do
            t=${times[$k]}
            d="${t:0:4}-${t:4:2}-${t:6:2}"
            if [[ $d > $date ]]; then
                problem "$(rel "$ev/${subs[$k]}"): earliest photo ($d) is later than the folder date ($date)."
                bad=1
            fi
            newdates[$k]=$d
            per_date[$d]=$(( ${per_date[$d]:-0} + 1 ))
        done
        (( bad )) && return
    fi

    # Work out the new names, in that order.
    local dst newname n
    local srcs=() dsts=() outcnts=() outwhens=()
    for k in "${order[@]}"; do
        sub=${subs[$k]}
        src="$ev/$sub"
        if (( total == 1 )); then
            newname="$date - $sub - $suffix"
        else
            d=${newdates[$k]}
            if (( ${per_date[$d]} > 1 )); then
                n=$(( ${seq_in_date[$d]:-0} + 1 ))
                seq_in_date[$d]=$n
                newname="$d - $n. $sub - $suffix"
            else
                newname="$d - $sub - $suffix"
            fi
        fi
        dst="$parent/$newname"
        if name_too_long "$newname"; then
            problem "$(rel "$src"): new name would be too long for the file system."; bad=1; continue
        fi
        if [[ -e $dst || -L $dst ]]; then
            problem "$(rel "$src"): target '$(rel "$dst")' already exists."; bad=1; continue
        fi
        if [[ -n ${CLAIMED[$dst]+x} ]]; then
            problem "$(rel "$src"): target '$(rel "$dst")' would also be created from '$(rel "${CLAIMED[$dst]}")'."; bad=1; continue
        fi
        srcs+=("$src"); dsts+=("$dst"); outcnts+=("${cnts[$k]}"); outwhens+=("${times[$k]:-}")
    done
    (( bad )) && return

    local i
    if (( total == 1 )); then
        N_SINGLE=$((N_SINGLE + 1))
        plan_add HEADER "$ev" "one subfolder" 0 ""
    else
        N_MULTI=$((N_MULTI + 1))
        plan_add HEADER "$ev" "$total subfolders, each dated by its earliest photo" 0 ""
    fi
    for i in "${!srcs[@]}"; do
        CLAIMED[${dsts[$i]}]=${srcs[$i]}
        plan_add MOVE "${srcs[$i]}" "${dsts[$i]}" "${outcnts[$i]}" "${outwhens[$i]}"
        newname=${dsts[$i]##*/}
        if [[ ${newname:0:4} != "${date:0:4}" ]]; then
            OTHER_YEAR+=("${dsts[$i]}")
        fi
    done
    plan_add RMDIR "$ev" "" 0 ""
}

plan_add() {
    PLAN_TYPE+=("$1"); PLAN_SRC+=("$2"); PLAN_DST+=("$3"); PLAN_COUNT+=("$4"); PLAN_WHEN+=("$5")
}

make_plan() {
    [[ -n ${1:-} ]] || { usage; exit 2; }
    [[ -d $1 ]] || die "Not a folder: $1"
    ROOT=$(readlink -f -- "$1") || die "Can't resolve: $1"
    [[ $ROOT != / ]] || die "Refusing to work on /"
    command -v exiftool >/dev/null 2>&1 && HAVE_EXIFTOOL=1

    local years=() y ev
    if [[ ${ROOT##*/} =~ $YEAR_RE ]]; then
        years=("$ROOT")
    else
        for y in "$ROOT"/*; do
            [[ -d $y && ! -L $y && ${y##*/} =~ $YEAR_RE ]] && years+=("$y")
        done
    fi
    (( ${#years[@]} > 0 )) || die "No year folders (like 2005) found in: $ROOT"

    local evs=()
    for y in "${years[@]}"; do
        [[ -r $y && -x $y ]] || { problem "$(rel "$y"): can't read this year folder."; continue; }
        for ev in "$y"/*; do
            if [[ -L $ev ]]; then
                [[ -d $ev ]] && note "$(rel "$ev"): is a link to a folder; left alone."
                continue
            fi
            [[ -d $ev ]] || continue
            evs+=("$ev")
        done
    done

    printf 'Checking %d folders in %s ...\n' "${#evs[@]}" "$ROOT" >&2
    local idx=0
    for ev in "${evs[@]}"; do
        idx=$((idx + 1))
        progress "[$idx/${#evs[@]}] $(rel "$ev")"
        plan_event "$ev"
    done
    progress_done
}

print_plan() {
    local i
    printf 'Photos folder: %s\n\n' "$ROOT"
    for i in "${!PLAN_TYPE[@]}"; do
        case ${PLAN_TYPE[$i]} in
            HEADER) printf '%s   [%s]\n' "$(rel "${PLAN_SRC[$i]}")" "${PLAN_DST[$i]}" ;;
            MOVE)
                if [[ -n ${PLAN_WHEN[$i]} ]]; then
                    printf '    move   %s   (%s item(s) inside; first photo taken %s)\n      ->   %s\n' \
                        "$(rel "${PLAN_SRC[$i]}")" "${PLAN_COUNT[$i]}" "$(fmt_time "${PLAN_WHEN[$i]}")" "$(rel "${PLAN_DST[$i]}")"
                else
                    printf '    move   %s   (%s item(s) inside)\n      ->   %s\n' \
                        "$(rel "${PLAN_SRC[$i]}")" "${PLAN_COUNT[$i]}" "$(rel "${PLAN_DST[$i]}")"
                fi
                ;;
            RMDIR)  printf '    remove now-empty folder   %s\n\n' "$(rel "${PLAN_SRC[$i]}")" ;;
        esac
    done
    local n
    for n in "${NOTES[@]}"; do printf 'NOTE: %s\n' "$n"; done
    printf '\nSummary: %d folders checked\n' "$N_EVENTS"
    printf '   %5d already levelled (more than one " - " in name), left as they are\n' "$N_LEVELLED"
    printf '   %5d left as they are (no subfolders)\n' "$N_LEAVE"
    printf '   %5d with .comments subfolder, left as they are\n' "$N_COMMENTS"
    printf '   %5d with photooriginals subfolder, left as they are\n' "$N_ORIG"
    if (( N_BOTH > 0 )); then
        printf '   %5d with both .comments and photooriginals, left as they are\n' "$N_BOTH"
    fi
    printf '   %5d with one subfolder    -> will be levelled\n' "$N_SINGLE"
    printf '   %5d with several subfolders -> will be levelled\n' "$N_MULTI"
    printf '   %5d with problems\n' "${#PROBLEMS[@]}"
    print_other_year "will be"
    if (( ${#PROBLEMS[@]} > 0 )); then
        printf '\nPROBLEMS (the script will not change anything until these are resolved):\n'
        for n in "${PROBLEMS[@]}"; do printf '  * %s\n' "$n"; done
    fi
}

# ---------------------------------------------------------------- commands

cmd_dry_run() {
    make_plan "$@"
    print_plan
    printf '\nDRY RUN: nothing was changed.\n'
    (( ${#PROBLEMS[@]} == 0 )) || exit 1
}

LOG=""
STEPS_DONE=0

apply_fail() {
    printf '\nSTOPPED: %s\n' "$1" >&2
    printf 'Completed steps before stopping: %d\n' "$STEPS_DONE" >&2
    printf 'No files were deleted. To reverse what was done, run:\n' >&2
    printf '    %s undo "%s"\n' "$0" "$LOG" >&2
    exit 3
}

cmd_apply() {
    make_plan "$@"
    print_plan
    if (( ${#PROBLEMS[@]} > 0 )); then
        printf '\nSTOPPED: nothing was changed.\n'
        exit 1
    fi
    if (( N_SINGLE + N_MULTI == 0 )); then
        printf '\nNothing to do.\n'
        exit 0
    fi
    confirm "Make these changes?" || { printf 'Cancelled. Nothing was changed.\n'; exit 1; }

    mkdir -p -- "$LOG_DIR" || die "Can't create undo log folder: $LOG_DIR"
    LOG="$LOG_DIR/photoDirectories-$(date +%Y%m%d-%H%M%S).log"
    [[ ! -e $LOG ]] || die "Undo log already exists, try again in a second: $LOG"
    {
        printf '# photoDirectories undo log\n'
        printf '# created: %s\n' "$(date)"
        printf '# photos folder: %s\n' "$ROOT"
    } > "$LOG" || die "Can't write undo log: $LOG"

    local i src dst after
    for i in "${!PLAN_TYPE[@]}"; do
        src=${PLAN_SRC[$i]}
        dst=${PLAN_DST[$i]}
        case ${PLAN_TYPE[$i]} in
            MOVE)
                [[ -d $src && ! -L $src ]]  || apply_fail "Source folder is gone: $src"
                [[ ! -e $dst && ! -L $dst ]] || apply_fail "Target appeared in the meantime: $dst"
                printf 'MOVE\t%s\t%s\n' "$src" "$dst" >> "$LOG" || apply_fail "Can't write to undo log."
                mv -n -T -- "$src" "$dst"   || apply_fail "Move failed: $src"
                [[ -d $dst && ! -L $dst && ! -e $src && ! -L $src ]] \
                    || apply_fail "Couldn't confirm the move of: $src"
                after=$(count_items "$dst" 2>/dev/null) \
                    || apply_fail "Couldn't recount items in: $dst"
                [[ $after == "${PLAN_COUNT[$i]}" ]] \
                    || apply_fail "Item count changed ($after now, ${PLAN_COUNT[$i]} before) for: $dst"
                printf 'moved   %s\n   ->   %s\n' "$(rel "$src")" "$(rel "$dst")"
                STEPS_DONE=$((STEPS_DONE + 1))
                ;;
            RMDIR)
                printf 'RMDIR\t%s\n' "$src" >> "$LOG" || apply_fail "Can't write to undo log."
                rmdir -- "$src" || apply_fail "Folder isn't empty, so it was left in place: $src"
                [[ ! -e $src ]] || apply_fail "Couldn't confirm removal of: $src"
                printf 'removed empty folder   %s\n' "$(rel "$src")"
                STEPS_DONE=$((STEPS_DONE + 1))
                ;;
        esac
    done
    printf '\nDone. %d steps completed. No files were deleted.\n' "$STEPS_DONE"
    printf 'Undo log: %s\n' "$LOG"
    printf 'To reverse everything:  %s undo\n' "$0"
    print_other_year "are now"
}

# List levelled folders whose new date is in another year than the year
# folder they sit in, so they can be moved by hand.
print_other_year() {
    (( ${#OTHER_YEAR[@]} > 0 )) || return 0
    printf '\nTO MOVE YOURSELF: these folders %s dated in a different year than\n' "$1"
    printf 'the year folder they are in (the script leaves them where they are):\n'
    local p
    for p in "${OTHER_YEAR[@]}"; do
        printf '  * %s   (belongs in %s)\n' "$(rel "$p")" "$(p=${p##*/}; printf '%s' "${p:0:4}")"
    done
}

cmd_undo() {
    local log=${1:-}
    if [[ -z $log ]]; then
        local logs=("$LOG_DIR"/photoDirectories-*.log)
        (( ${#logs[@]} > 0 )) || die "No undo logs found in: $LOG_DIR"
        log=${logs[-1]}
    fi
    [[ -f $log ]] || die "Undo log not found: $log"

    # Read and check the whole log first.
    local types=() as=() bs=() line f lineno=0
    while IFS= read -r line || [[ -n $line ]]; do
        lineno=$((lineno + 1))
        [[ -z $line || $line == \#* ]] && continue
        IFS=$TAB read -r -a f <<< "$line"
        if [[ ${f[0]} == MOVE && ${#f[@]} == 3 && ${f[1]} == /* && ${f[2]} == /* ]]; then
            types+=(MOVE); as+=("${f[1]}"); bs+=("${f[2]}")
        elif [[ ${f[0]} == RMDIR && ${#f[@]} == 2 && ${f[1]} == /* ]]; then
            types+=(RMDIR); as+=("${f[1]}"); bs+=("")
        else
            die "Undo log line $lineno isn't understood; stopping without changes: $line"
        fi
    done < "$log"
    (( ${#types[@]} > 0 )) || die "Undo log has no steps: $log"

    # Work out, in reverse order, what needs to happen now.
    local acts=() aa=() ab=() problems=() i a b
    for (( i=${#types[@]}-1; i>=0; i-- )); do
        a=${as[$i]}; b=${bs[$i]}
        if [[ ${types[$i]} == RMDIR ]]; then
            if [[ ! -e $a && ! -L $a ]]; then
                acts+=(MKDIR); aa+=("$a"); ab+=("")
            elif [[ -d $a && ! -L $a ]]; then
                :   # already there (e.g. a previous undo got this far)
            else
                problems+=("$a: exists but isn't a folder.")
            fi
        else
            # MOVE a -> b was done; undo is b -> a
            if [[ -d $b && ! -L $b && ! -e $a && ! -L $a ]]; then
                acts+=(BACK); aa+=("$b"); ab+=("$a")
            elif [[ ! -e $b && ! -L $b && -d $a && ! -L $a ]]; then
                :   # already back in place
            elif [[ -e $b && -e $a ]]; then
                problems+=("Both '$b' and '$a' exist; not sure which is right.")
            else
                problems+=("Neither '$b' nor '$a' exists; the folder was moved or renamed by something else.")
            fi
        fi
    done

    printf 'Undo log: %s\n\n' "$log"
    for i in "${!acts[@]}"; do
        if [[ ${acts[$i]} == MKDIR ]]; then
            printf 're-create folder   %s\n' "${aa[$i]}"
        else
            printf 'move back   %s\n       ->   %s\n' "${aa[$i]}" "${ab[$i]}"
        fi
    done
    if (( ${#problems[@]} > 0 )); then
        printf '\nPROBLEMS:\n'
        for a in "${problems[@]}"; do printf '  * %s\n' "$a"; done
        printf '\nSTOPPED: nothing was changed.\n'
        exit 1
    fi
    if (( ${#acts[@]} == 0 )); then
        printf 'Everything in this log is already undone.\n'
        mv -n -- "$log" "$log.undone"
        exit 0
    fi
    confirm "Undo these changes?" || { printf 'Cancelled. Nothing was changed.\n'; exit 1; }

    local done=0
    for i in "${!acts[@]}"; do
        a=${aa[$i]}; b=${ab[$i]}
        if [[ ${acts[$i]} == MKDIR ]]; then
            [[ ! -e $a && ! -L $a ]] || { printf 'STOPPED: appeared in the meantime: %s\n' "$a" >&2; exit 3; }
            mkdir -- "$a" || { printf 'STOPPED: could not create %s\n' "$a" >&2; exit 3; }
        else
            [[ -d $a && ! -L $a && ! -e $b && ! -L $b ]] \
                || { printf 'STOPPED: situation changed for %s\n' "$a" >&2; exit 3; }
            mv -n -T -- "$a" "$b" || { printf 'STOPPED: could not move %s back\n' "$a" >&2; exit 3; }
            [[ -d $b && ! -e $a && ! -L $a ]] \
                || { printf 'STOPPED: could not confirm the move back of %s\n' "$a" >&2; exit 3; }
        fi
        done=$((done + 1))
    done
    mv -n -- "$log" "$log.undone"
    printf '\nUndo complete: %d steps. No files were deleted.\n' "$done"
    printf 'The log was renamed to: %s\n' "$log.undone"
}

# ---------------------------------------------------------------- main

[[ $# -ge 1 ]] || { usage; exit 2; }
CMD=$1; shift
ARGS=()
for a in "$@"; do
    case $a in
        -y|--yes) ASSUME_YES=1 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "Unknown option: $a" ;;
        *) ARGS+=("$a") ;;
    esac
done
(( ${#ARGS[@]} <= 1 )) || die "Too many arguments. (Put quotes around paths that contain spaces.)"

case $CMD in
    dry-run|--dry-run) cmd_dry_run "${ARGS[@]}" ;;
    apply|--apply)     cmd_apply   "${ARGS[@]}" ;;
    undo|--undo)       cmd_undo    "${ARGS[@]}" ;;
    -h|--help|help)    usage ;;
    *) usage; exit 2 ;;
esac
