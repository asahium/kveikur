# kveikur-spectral

Looks through the Kveikur library for lossless files that show signs of a lossy past, of upsampling, or of padded bit depth, and reports per album folder with the evidence for every track. Nothing is written to the music folders or their tags.

```sh
swift build -c release
.build/release/kveikur-spectral --dry-run          # what would be measured
.build/release/kveikur-spectral                    # the whole library: flagged tracks only
.build/release/kveikur-spectral --all ~/Music/Bleachers   # one folder, every track with its cutoff
.build/release/kveikur-spectral --json ~/Music/Bleachers > spectral.json
```

## What it measures, and what it can't tell

It measures the signal. A spectrum does not prove where a file came from: a mastering low-pass or an old converter leaves an edge much like an encoder does, and a quiet recording can have nothing up high without ever having been lossy. Flags therefore say **likely**, carry the numbers they rest on, and have a 0-1 confidence that says how well the evidence fits the pattern (it is not a probability).

- **Spectrum.** Up to 48 windows of 8192 samples spread evenly over the track (Hann, per channel, power averaged), skipping windows below -80 dBFS. The spectrum is reduced to 200 Hz bands.
- **Cutoff.** The noise floor is the median of the top 7 % of the spectrum. The cutoff is the highest frequency standing 10 dB above that floor (two bands in a row, so a lone spur doesn't count), refined to the point halfway in dB between the passband just below and the floor. *Depth* is the drop from that passband to the floor, *width* the frequency span in which the level falls from 80 % to 20 % of the drop. A file with content up to its top band has no cutoff.
- **likely lossy transcode** (lossless files only): a cliff of at least 25 dB, with a cutoff below 20.7 kHz and well below Nyquist. Confidence is half depth (20 dB to 50 dB) and half width (1.5 kHz down to 0.5 kHz), times 1.0 near the common encoder low-passes (16, 19, 20 kHz, within 0.6 kHz) or 0.8 elsewhere, times 0.8 from 19.5 kHz up, where mastering filters and old converters produce the same edge. Flagged from 0.5.
- **likely upsampled** (88.2, 96, 176.4, 192 kHz files): a cliff of at least 25 dB with a cutoff between 8 and 24.5 kHz, so nothing above it. A 20-22 kHz edge in such a file is reported as this and not additionally as a lossy transcode.
- **padded bit depth** (24-bit lossless files): the samples are read as integers (a float32 holds 24 bits exactly) and the file is flagged when the low 8 bits are zero in every sample, i.e. it is effectively 16-bit. Confidence grows with the number of non-zero samples seen (full at 50 000), so a silent file never gets flagged. The scan stops at the first sample with a non-zero low byte.
- Lossy files (MP3, AAC, Opus, …) are not flagged; their cutoff is listed as a note.

The thresholds were set on synthetic signals and checked against a few folders of the real library (see the tests); they are heuristics and have not been tuned against a labelled set of transcodes.

## Where the results go

- stdout: per album a summary line and, for flagged tracks, the cutoff and the evidence; `--json` prints every album with its summary and every track's report (cutoff, depth, width, noise floor, flags with confidence and evidence, bit depth, whether the low byte is zero).
- `~/Library/Application Support/Kveikur/kveikur-spectral/results.json`: per track report keyed by path with the file's mtime and size; this is also the resume state. The app has no cache for this kind of data, so nothing is written elsewhere.

## Behaviour

- Runs at nice 10 on a utility-QoS thread, one track at a time, and waits while the Mac is on battery. `--fast` and `--battery` turn that off.
- Resumable: a track is skipped when its path, mtime and size match the last run (results are saved at the end of every album and every 20 s). `--force` measures everything again. Results of an older method version are discarded.
- Albums are the tracks of one folder, or of one CUE sheet. The track list comes from the app's `library.sqlite`, opened read-only, and the library roots from the `dev.kveikur.player` defaults (read only).
- `--dry-run` lists what would be done and writes nothing. `--limit N` stops after N albums that needed work.

`--help` lists every option.
