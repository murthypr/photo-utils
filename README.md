# photo-utils

Scripts for organizing a large family photo library on Linux.
They need `exiftool` (`sudo apt install libimage-exiftool-perl`).

| Script | What it does | Changes files? |
|---|---|---|
| `photoDirectories.sh` | Levels event folders: moves subfolders up one level and names them `YYYY-MM-DD - name - Camera`, dated by each subfolder's earliest photo. | Moves and renames folders. `dry-run`, `apply`, `undo`. |
| `photoDates.sh` | Lists each photo's date taken, created date, modified date, camera make and model as CSV. `-t` adds times, `-r` includes subfolders. | No, read-only. |
| `setPhotoDates.sh` | Corrects the date taken of all photos in a folder (e.g. a camera with a wrong clock), keeping times of day and order. Backs up every photo first. | Writes dates into photos. `dry-run`, `apply`, `undo`. |
| `countImages.sh` | Counts image files under a folder, per extension. | No, read-only. |
| `tag-photos.py` | Tags photos with keywords from a local vision model (Ollama), written into the photos' own metadata. Rules in `keyword-rules.json`. | Writes keywords into photos. `--dry-run`, `--undo`. |

## Safety

The scripts that change things never delete a photo. They check everything
first and stop on anything unexpected, and every change can be undone:

- `photoDirectories.sh` records each move in `undo-logs/` before doing it.
- `setPhotoDates.sh` copies every photo to `date-backups/` (checked byte for
  byte) before changing it; `undo` puts the exact originals back.

`undo-logs/` and `date-backups/` stay on your machine; `.gitignore` keeps them
out of the repository.

Run any script with `--help` for details.
