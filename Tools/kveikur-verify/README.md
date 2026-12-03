# kveikur-verify

Library integrity check. Report only: nothing is written to the music folders. Not part of the app.

```sh
cd Tools/kveikur-verify && swift build -c release
.build/release/kveikur-verify                  # all library roots (from Kveikur's settings)
.build/release/kveikur-verify ~/Music/Album    # one folder or file
.build/release/kveikur-verify --dry-run        # list what would be checked
```

What it checks

- **FLAC**: decodes the whole file and compares the MD5 of the samples with the one in STREAMINFO (interleaved signed little-endian samples, `ceil(bits/8)` bytes each, as the FLAC format defines it). An all-zero MD5 means "not set" and is reported as *no checksum*, not as an error.
- **All formats**: decodes to the end and reports decode errors, unreadable files and truncation (decoded length short of the declared length; for WAV the data chunk size in the header counts too; lossy formats get a 2% margin because their length is estimated).
- **CUE sheets**: reports sheets whose image file is missing, using the app's own lookup (so `image.wav` for `image.flac` counts as found).

A FLAC that stops early gives a decode error from Core Audio ("stream ended early: cut short or damaged"); it can't tell a cut file from a damaged one.

The report has the sections corrupt (MD5 mismatch), decode errors, truncated, missing CUE images, no checksum, and an ok count. It goes to stdout and to `~/Library/Logs/Kveikur/kveikur-verify-report.txt`. Exit code: 0 all fine, 1 something is corrupt, undecodable, truncated or a CUE image is missing, 130 stopped with Ctrl-C.

Background use

- Runs at nice 10 on a utility-QoS thread, one file at a time (`--fast` for normal priority).
- Waits while the Mac is on battery, polling every minute (`--battery` to keep going).
- Results are kept per file (path, mtime, size) in `~/Library/Application Support/Kveikur/kveikur-verify/state.json`, saved every 10 files and on Ctrl-C. A rerun checks only new or changed files and still reports the earlier results; `--recheck` checks everything again. CUE sheets are cheap and always rechecked.
- Ctrl-C stops after the current file; a second Ctrl-C quits at once.

Tests: `swift test` (synthetic WAV / FLAC / ALAC written with `AVAudioFile`).
