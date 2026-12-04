# Kveikur Roadmap

Focus, set by the owner in December 2026: **performance and energy, stability, audiophile playback**, and later **listening remotely from the owner's own server** (Subsonic/Navidrome, Jellyfin). Social and AI features are parked (see the end).

## Project snapshot

Kveikur is a native, folder-first music player for one listener with a large local library: a macOS app plus an iPhone beta on a shared core (`Sources/KveikurCore`, about 16k lines of Swift with the apps). It is an early product in daily use. Observed state:

- **Playback** (`Sources/KveikurCore/Audio/`):
  - decoding through `AVAudioFile` into Float32;
  - gapless queueing on one `AVAudioEngine` graph;
  - sample-rate matching, with an integer multiple when the exact rate is unsupported;
  - exclusive (hog) mode;
  - a bit-perfect flag (`PlaybackEngine.bitPerfect`): rates match, volume 1, no DSP;
  - ReplayGain capped by the *sample* peak, a 10-band and AutoEQ parametric EQ, and a signal path shown in the Output tab.
- **Not there yet:**
  - dither, crossfeed, true-peak measurement and a chosen resampler quality;
  - WavPack, APE, DSD (CoreAudio does not decode them);
  - a test that proves bit-perfect output or sample-accurate gapless joins. `testGaplessThenFormatChange` checks start times within ±0.25 s.
- **Performance:**
  - incremental rescans driven by FSEvents;
  - shared state that costs one stat per file when nothing changed;
  - core benchmarks with budgets in `Tools/kveikur-bench`, run by CI;
  - energy measurements of the running app (see Phase 1).
- **Stability:**
  - 67 tests in one 1,425-line file;
  - CI on pushes to `main` and on pull requests only. Two feature branches this cycle did not compile, and nobody noticed;
  - sync between devices is new and not yet tested on real devices;
  - Swift 5 language mode.
- **Constraints** (`AGENTS.md`):
  - destructive actions from the right-click menu only;
  - no secrets in the repo;
  - no writes into music folders except through explicit features;
  - heavy dependencies go into `Tools/`;
  - no new periodic work without a measurement.

## Where to start

### Stability: device disruptions survive cleanly

**Why this first:** offline-render tests now prove bit-perfect and gapless output up to the mixer (`Tests/KveikurCoreTests/OfflineRenderTests.swift`). The next stability risk is the live device: unplugging the DAC, another app changing the rate, sleep and wake. Phase 2 lists these, and they are not tested.

**First actions**
1. Add a fake backend behind `AudioHardware` (device list, rates, hog mode, change notifications) for tests.
2. Script the disruptions against it: the device disappears mid-track, the rate changes underneath, the default output switches.
3. Assert playback pauses or moves without a crash or a stuck engine. Then check by hand on the owner's DAC.

**Done when**
- The disruption tests pass in `swift test`.
- Unplugging the DAC during playback, done by hand, neither crashes nor leaves the engine running.

## Roadmap

### Phase 1 — Energy and speed have numbers (done in this cycle)

**Outcome:** idle, paused and playing costs are measured and documented, and hot paths are guarded in CI.

**Scope**
- [x] `Tools/kveikur-bench core --check`: shared-state, history import, playlist and scan benchmarks with budgets, run in CI.
- [x] `Tools/kveikur-bench energy` (`--guided`, `--auto`): CPU, idle and interrupt wake-ups and energy from `proc_pid_rusage`, in paused, playing, hidden and sync states. Results go to `~/Library/Logs/Kveikur/energy.csv`.
- [x] Rule in `AGENTS.md`: new periodic work needs before/after numbers.
- [x] The site's "zero CPU when paused" checked: paused is 0.05% CPU and about one wake-up a second (not zero). The site and README now carry measured numbers.
- [x] Visible-window playback cut from 13.3% CPU / 23.6 wake-ups/s / 29 mW to 2.7% / 4.1 / 3.2 mW (M1 Max, `energy --auto`).
  - Fix 1: the hidden karaoke overlay no longer renders or observes the clock.
  - Fix 2: the clock ticks once a second, on whole seconds, unless a view asks for more (word-synced lyrics ask for 10 Hz while shown).
  - Fix 3: the transport bar's hosting view has no intrinsic size.
- [x] `kveikur-bench profile`: relaunches Kveikur, plays with the window visible and saves a `sample` call tree.

**Exit criteria**
- Met: CI runs the core budgets; README and site carry measured numbers.

### Phase 2 — Stability you can rely on

**Outcome:** the player survives real-world disruptions, and regressions are caught before `main`.
**Why now:** stability comes before new audio features. A crash or a stuck engine costs more listening than any missing DSP.

**Scope**
- [x] **Sample-level playback tests:** an offline-render harness on `AVAudioEngine` manual rendering (`PlaybackEngine(offline:)`, `OfflineRenderTests`).
  - 16/24-bit sources at 44.1 and 96 kHz come out bit-identical through the default chain, a flat EQ included;
  - EQ, volume and ReplayGain change the samples and turn `bitPerfect` off;
  - a sine split across two files at a non-zero crossing joins with no inserted or dropped sample (WAV, FLAC, ALAC, late `setNext`, and a 44.1 → 48 kHz rebuild);
  - injecting a 0.999 gain or a one-sample gap makes the tests fail;
  - not covered yet: AAC/MP3 priming, CUE segments, seek and pause, and the device stage after the mixer.
- [ ] Device disruption tests through the offline harness and `AudioHardware` with a fake backend:
  - DAC unplugged mid-track;
  - another app changing the device rate;
  - sleep and wake;
  - default output switched to AirPods.
  Expected: playback pauses or moves cleanly, with no crash and no stuck engine.
- [ ] Crash and hang reports kept locally through MetricKit (`MXDiagnosticPayload`), written to `~/Library/Logs/Kveikur/`, with no network involved.
- [ ] Sync proven on the owner's Mac and iPhone: handoff both ways, offline edits, a missing track, a reinstall.
- [ ] Split `Tests/KveikurCoreTests/KveikurCoreTests.swift` by area (audio, library, sync, lyrics).
- [ ] Work through pull requests, so CI runs before merging.
- [ ] A 100k-track stress case in `kveikur-bench core` (index, filter, rescan, shared-state refresh).

**Dependencies**
- The offline-render harness, for the device tests.

**Exit criteria**
- The device-disruption tests pass.
- Unplugging the DAC during playback, done by hand, neither crashes nor leaves the engine running.
- A week of daily use shows no crash in the MetricKit logs.

### Phase 3 — Audiophile signal path

**Outcome:** what reaches the DAC is either untouched or processed at the best quality, and the Output tab says which.
**Why now:** it builds on the Phase 2 offline-render harness, so every change is verified sample by sample.

**Scope**
- [ ] **Resampler quality:** when the device cannot take the source rate, convert with an explicit high-quality algorithm (`AVAudioConverter`, mastering quality) instead of the mixer's default. Name the resampler in the signal path.
- [ ] **TPDF dither** when the processed signal is reduced to an integer output depth. It must stay off in bit-perfect mode (test).
- [ ] **True-peak** (4× oversampled, BS.1770-4) in measured ReplayGain and in the Analysis tab. Clipping protection uses true peak.
- [ ] **Per-device profiles:** EQ/AutoEQ preset, ReplayGain mode and exclusive mode remembered per output device (DAC, headphones, speakers).
- [ ] **Crossfeed for headphones** (Bauer stereophonic-to-binaural), off by default and shown as DSP in the signal path.
- [ ] **Output depth visibility:** the device's physical format next to the source format, with a warning when the output is shallower than the source.

**Dependencies**
- Phase 2 sample-level tests.

**Exit criteria**
- Tests prove dither and crossfeed are absent in bit-perfect mode and present when enabled.
- A resampled 44.1 → 48 kHz sine keeps aliasing products below −120 dBFS in an offline render.

### Phase 4 — Formats and library quality

**Outcome:** the library can hold and judge any lossless rip.
**Why now:** it needs the stable, verified path from Phases 2 and 3. New decoders are the riskiest change to that path.

**Scope**
- [ ] **WavPack and APE decoders.** Small C libraries vendored as a separate target, behind the `AudioDecoder` protocol (`Sources/KveikurCore/Audio/Decoder.swift`). The size and licence of each need a check against "keep heavy dependencies out".
- [ ] **DSD** (DSF/DFF): DoP to DACs that support it, otherwise high-quality PCM conversion. The signal path says which.
- [ ] **Fake-lossless detection:** spectral cutoff and upsampling analysis, as a batch in a `Tools/` package, with a badge in the inspector.
- [ ] **Dynamic range** (DR, PLR) per track and album in the Analysis tab.
- [ ] **Rip verification** against AccurateRip/CUETools checksums, as a tool under `Tools/`.
- [ ] **Whole-track preloading** for files on spinning disks and network shares, so the disk can sleep while a track plays (an energy gain too, measured with `kveikur-bench energy`).

**Exit criteria**
- WavPack, APE and DSF files play gaplessly in the offline harness. Bit-perfect is verified for the PCM formats.
- The detector flags a known MP3-to-FLAC transcode and passes the original.

### Phase 5 — Your own server: Navidrome / Subsonic, then Jellyfin

**Outcome:** the owner's library on a home server plays on the Mac and iPhone like a local folder: original files, gapless, bit-perfect where the local path allows, and available offline.
**Why now (and not earlier):** it puts a network between the files and the DAC. It is worth doing only once Phases 2 and 3 can prove that remote tracks play as cleanly as local ones. Folder browsing still applies: the Subsonic API exposes the server's folders (`getIndexes`, `getMusicDirectory`), so a server becomes one more root in the yazi columns.

**Scope**
- [ ] **OpenSubsonic client first.** One API covers Navidrome, gonic, Airsonic-Advanced and others:
  - token authentication (salted MD5 per the spec), with the password kept in the Keychain or UserDefaults, never in the repo;
  - a server added as a library root next to local folders.
- [ ] **Originals, not transcodes:** fetch with `download` (or `stream` with `format=raw`). The signal path shows "server · original FLAC 24/96". Transcoding stays an explicit choice for mobile data only.
- [ ] **Play from a local cache file:**
  - download the current track in one burst to a cache, then decode it with the existing `AudioDecoder` path;
  - prefetch the next track so gapless joins and instant seeks work as they do locally.
  Bursts let Wi-Fi and the radio sleep between tracks; measure with `kveikur-bench energy`.
- [ ] **Offline:** pin albums or playlists to keep on the device, with an LRU cache size limit, and on iOS a background `URLSession` for downloads.
- [ ] **Server as the sync backend (optional):**
  - Subsonic `star`/`setRating` ↔ likes and album ratings;
  - `scrobble` ↔ history;
  - `savePlayQueue`/`getPlayQueue` ↔ queue handoff.
  The iCloud folder then becomes one of two sync options.
- [ ] **Jellyfin next**, through its own REST API (it has no built-in Subsonic API): libraries, original-file streaming, favourites and play state, behind the same "remote root" seam.

**Dependencies**
- Phases 2 and 3: the offline-render tests and signal-path reporting extend to remote tracks.
- Phase 1: energy numbers for network playback.
- Answers to the open questions on server and network below.

**Exit criteria**
- An album from Navidrome plays gaplessly, and in the offline harness its PCM is bit-identical to the same file played locally.
- A pinned album plays in airplane mode.
- Measured energy while playing from the server stays within a stated budget of local playback (target to be set from the first measurement).
- Stars, ratings and plays round-trip with the server's web UI.

## Good ideas

### Now
- **Karaoke and Analysis budgets:** while shown, karaoke costs 22.3% CPU and 50 mW, and the Analysis tab 14.0% and 39 mW (M1 Max, `energy --auto`). Plain playback with the window visible costs 2.7%. Directions:
  - draw the static background once;
  - redraw only the active line's fill;
  - cap the spectrum at the display's needs and skip frames when nothing changed;
  - compute the FFT off the main thread.
  Target: half of today's cost, re-measured with the `karaoke-open` and `playing-analysis` states. Medium.
- **Keep the energy numbers current:** rerun `kveikur-bench energy --auto` (it refuses to start while audio plays) after UI or playback changes, and update the README table.
- **ReplayGain mode shown in the signal path:** track, album or off, plus pre-amp. The data is already in `ReplayGainStore`. Small.
- **Stop timers that are not needed:** the 1 s scrobble tick and the 15 s save tick while paused (paused is already only about 1.2 wake-ups/s, so measure first). Small.

### Next
- **Convolution (FIR) correction:** load an impulse response (`.wav`) for headphone or room correction, beyond the parametric AutoEQ. Medium to large.
- **Background loudness scan:** measure ReplayGain and true peak for untagged albums at utility priority, so playback never waits for analysis. Medium.
- **`kveikurctl`:** merge with the SIGPIPE fix and read timeouts (branch `feature/kveikurctl`). It also gives scripted energy runs a stable control path. Small.

### Settings for later (picked from Feishin)
Each one is off by default and follows the guidelines: the folders are the library, the native engine, energy first.
- **Fetch lyrics for the whole library in advance:**
  - the download-only half of `Tools/kveikur-lyrics --no-align`, inside the app;
  - runs when idle, on mains power only, rate-limited and resumable;
  - writes into the lyrics cache, never into music folders.
  Word timing (Demucs + MMS) stays in `Tools/`. Needs `kveikur-bench energy` numbers before it ships. Small to medium.
- **Rule-based smart playlists:** a saved `LibraryQuery` (`g:jazz y:<1980 r:>=8 is:liked`), listed next to the built-in smart lists. The query language, its matcher and the `:add`/`:pl` commands exist already, so what is left is saving, listing and refreshing. Small to medium.
- **Playlist folders:** a slash in a playlist name (`Rock/80s/Mix`), or real subfolders of the playlists folder, shown as columns. Small.
- **Auto DJ when the queue ends:** stop, a random album, or a similar album. Similarity comes from local data: artist, genre, era, history, ratings. Whole albums in order, so they stay gapless. Medium.
- **Playback reporting to the server:** Subsonic `scrobble` and OpenSubsonic playback reporting, with Phase 5.
- **Not taken:** a second playback backend (mpv or web), because the native engine is the product and mpv is a heavy dependency. Themes, because Nord is the identity. Multi-server UI: one server plus local roots covers it, and a server is just another root. Internet radio waits for Phase 5 and server-configured stations.

### Later
- **Parked by focus:** an LLM assistant and lyrics translation, object-storage libraries (S3/B2), interop with b2-player/cmus state, social features. They are still recorded so they are not forgotten. Remote listening from the owner's own server is Phase 5.

## Project guidelines
- Bit-perfect is the default. Anything that changes samples (volume, EQ, ReplayGain, resampling, dither, crossfeed) appears in the signal path and turns `bitPerfect` off. A test proves both.
- Energy first:
  - no periodic work without numbers from `Tools/kveikur-bench energy`;
  - background work rides events or the existing ticks;
  - files are rewritten only when their bytes change.
- Every performance or quality claim (README, site, commit) cites a measurement: `kveikur-bench`, an offline render or a test.
- New decoders and DSP go behind existing seams (`AudioDecoder`, the EQ/DSP chain), each with offline-render tests.
- Shared logic lives in `KveikurCore` and is used by both apps.
- Work through pull requests, so CI runs before `main`.
- The folders are the library. Destructive file actions stay mouse-only.

## Risks and dependencies
- **Hidden conversions in `AVAudioEngine`:** the mixer may resample or convert behind our back. Mitigation: the offline-render tests, plus a check of the output unit's format in the signal path.
- **CoreAudio decoders:** formats outside CoreAudio need vendored C code. Risks: size, licence, security of parsing untrusted files. Mitigation: a separate target, fuzzed with malformed files in tests.
- **Hardware variety:** USB DACs differ in supported rates, depths and DoP. Mitigation: a fake `AudioHardware` backend for tests, plus a manual checklist on the owner's DACs.
- **Free iPhone signing:** the app expires every 7 days and the auto re-sign agent is not loaded.

## Open questions
- Which server runs at home: Navidrome (Subsonic API) or Jellyfin? That decides which client comes first.
- How do the devices reach it outside home: Tailscale or WireGuard, or a public HTTPS endpoint? It changes authentication and certificate handling.
- How much offline storage on the iPhone, and should mobile data ever get transcoded streams, or originals only?
- Which DACs and headphones should the per-device profiles and DSD support be checked against?
- Vendored C decoders (WavPack, APE): acceptable in the app, or only if each stays under a size budget?
- Should crossfeed and convolution be in the app at all, or stay out to keep it lean?

## Evidence reviewed
- `README.md`, `AGENTS.md`, `Tools/README.md`: promises, constraints and conventions.
- `Sources/KveikurCore/Audio/PlaybackEngine.swift`:
  - the `bitPerfect` and `resampling` definitions and the signal-path text;
  - the gapless design on one graph;
  - hog mode and rate matching.
- `Sources/KveikurCore/Audio/Decoder.swift`: `AVAudioFile` Float32 decoding behind `AudioDecoder`.
- `Sources/KveikurCore/Audio/SourceFormat.swift`: the supported extensions.
- `Sources/KveikurCore/Audio/DSP.swift`, `ReplayGainStore.swift`: EQ kinds, gain capped by the sample peak.
- `Tests/KveikurCoreTests/KveikurCoreTests.swift`: 24 test classes, 67 tests; the gapless test checks timing only.
- Searches for dither, crossfeed, true peak, DSD and preload in `Sources/`: nothing found.
- `.github/workflows/ci.yml`: CI triggers and the benchmark step.
- `Tools/kveikur-bench core --check` (2 December 2026, release build), all within budget:

  | Benchmark | Measured |
  |---|---|
  | Shared-state refresh, nothing new | 0.6 ms |
  | Merge of 10k plays | 157 ms |
  | Full rescan, 10k files | 648 ms |
  | Rescan of one changed album | 2.0 ms |

- `Tools/kveikur-bench energy --auto`: see Phase 1 and `README.md`.
