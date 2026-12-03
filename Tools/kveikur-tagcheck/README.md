# kveikur-tagcheck

Lints the Kveikur library index, folder by folder. Report only: nothing is written to the music folders, and the index (`library.sqlite`) is opened read-only, so the app can keep running. Not part of the app.

```sh
cd Tools/kveikur-tagcheck && swift build -c release
.build/release/kveikur-tagcheck                  # all library roots
.build/release/kveikur-tagcheck ~/Music/Album    # one folder or file
.build/release/kveikur-tagcheck --json           # machine-readable
.build/release/kveikur-tagcheck --replaygain     # also check partial ReplayGain tags (reads every file)
```

Checks, per folder (an album folder, or a cue sheet for cue tracks)

- more than one album name, more than one album artist (tracks with no album artist are not a conflict)
- tracks without a track number, duplicate track numbers, gaps (judged per album and disc, so multi-disc folders and folders with several albums work)
- tracks without an artist or a title
- mixed sample rates, mixed bit depths (lossy files have no bit depth and are ignored there)
- with `--replaygain`: track or album gain on some tracks of a folder but not others
- file and folder names that are not NFC on disk (the app keys paths in NFC). Only audio files, cue sheets and folders count; `--all-names` also checks covers and sidecars.

The output is grouped by folder with counts and a per-rule summary, also saved to `~/Library/Logs/Kveikur/kveikur-tagcheck-report.txt` (`.json` with `--json`). Exit code 0 unless the index can't be read.

Background use

- Runs at nice 10 on a utility-QoS task (`--fast` for normal priority).
- The index pass takes about a second. Only `--replaygain` reads the files: one at a time, waiting while the Mac is on battery (polling every minute, `--battery` to keep going), and remembering each file by path, mtime and size in `~/Library/Application Support/Kveikur/kveikur-tagcheck/replaygain.json`. After Ctrl-C a rerun reads only new or changed files; a second Ctrl-C quits at once.
- `--dry-run` lists the folders (and how many files would be read for `--replaygain`).

The index only has what the scanner stores: ReplayGain tags are not in it, hence the optional file read. Open Kveikur once before a run so the index is current.

Tests: `swift test` (a temporary `LibraryStore` with synthetic rows for each rule, NFD names in a temporary folder, the resume logic).
