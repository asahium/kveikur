# kveikur-loudness

Measures the loudness of the Kveikur library, per track and per album, and gives the app the numbers it would otherwise measure while you listen. Nothing is written to the music folders or their tags.

```sh
swift build -c release
.build/release/kveikur-loudness --dry-run          # what would be measured
.build/release/kveikur-loudness                    # the whole library
.build/release/kveikur-loudness ~/Music/Bleachers  # one folder or file
.build/release/kveikur-loudness --json ~/Music/Bleachers > loudness.json
```

## What it measures

- **Integrated loudness** per ITU-R BS.1770-4 / EBU R128: K-weighting, 400 ms blocks with 75 % overlap, absolute gate at -70 LUFS, relative gate 10 LU below the mean of what passed. It uses the meter in `KveikurCore` (`LoudnessMeter`). A 1 kHz sine at -20 dBFS reads -20.0 LUFS in stereo and -23.0 LUFS in mono, as the channel weighting says.
- **Sample peak** and **true peak**: the true peak oversamples 4x with the 48-tap polyphase filter of BS.1770-4 Annex 2 and takes the largest value (`TruePeakMeter` in `KveikurCore/Analysis`). The filter is used at every sample rate, which at 96 kHz and up is more than the Annex asks for. Its passband is not perfectly flat, so a true peak can read up to about 0.3 dB high.
- **Album** values over the tracks of one folder, or of one CUE sheet: the 400 ms blocks of all tracks are pooled and gated together, which is not the average of the track values. The album peak is the largest track peak.
- **ReplayGain 2.0** gain: -18 LUFS minus the loudness.

Only mono and stereo files are measured: `KveikurCore` has no surround weighting, so a file with more channels is reported and skipped instead of getting a number that is not R128.
A silent track has no loudness (everything is under the gate) and gets no gain.

## Where the results go

- `~/Library/Application Support/Kveikur/kveikur-loudness/results.json`: every track (loudness, gain, sample and true peak, keyed by path with the file's mtime and size) and every album. This is also the resume state.
- `~/Library/Application Support/Kveikur/replaygain.json`: the app's own cache of measured gains, written in the format `ReplayGainStore` uses (`{ path: { mtime, gain, peak } }`). The app uses it for tracks without ReplayGain tags, so nothing is measured at play time. Existing entries are kept; a file that can't be read is not overwritten. The tool writes the **true peak** as `peak`, so the app's "prevent clipping" setting is protected against inter-sample clipping as well. `--no-app-cache` turns this off. While Kveikur is running the tool refuses to write here (the app rewrites the file from memory), so quit it first or pass `--no-app-cache`.

  Checked against `ffmpeg -af ebur128=peak=true` on generated tones and noise: integrated loudness agrees within 0.05 LU; true peak never read below the exact value, and read at most 0.6 dB high (18 kHz tone at 48 kHz; ffmpeg reads 0.8 dB high there) and 0.1 dB high on a 1 kHz tone.
  The app reads this file when it starts and rewrites it from memory when it measures something itself, so run the tool while the app is closed (or restart the app afterwards), otherwise entries the app didn't see may be dropped.
- Album gain and album peak are only in `results.json` and `--json`: the app's cache has no album field (album gain in the app comes from tags).

## Behaviour

- Runs at nice 10 on a utility-QoS thread, one track at a time, and waits while the Mac is on battery. `--fast` and `--battery` turn that off.
- Resumable: an album is skipped when every file in it has the same path, mtime and size as when it was measured. Ctrl-C keeps finished albums; the album that was running is measured again. `--force` measures everything again.
- A track that fails to decode is reported and the album is left without an album value, so it is retried on the next run.
- `--dry-run` lists what would be done and writes nothing. `--limit N` stops after N albums that needed work.
- The track list comes from the app's `library.sqlite`, opened read-only, and the library roots from the `dev.kveikur.player` defaults (read only).

`--help` lists every option.
