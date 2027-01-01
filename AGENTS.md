# AGENTS.md

Kveikur is a native macOS music player for music kept in folders (yazi-style columns, vim keys, gapless bit-perfect playback), plus an iPhone beta. Repo: <https://github.com/asahium/kveikur>, MIT. The owner talks in Russian; code, comments, commits and docs are in English.

## Layout

| Path | What |
| --- | --- |
| `Sources/KveikurCore` | Shared library (macOS + iOS): `Audio` (decoders, engine, DSP, ReplayGain), `Player`, `Library` (scanner, SQLite index, CUE, duplicates, discography, history), `Metadata` (tag read/write, artwork), `Lyrics` (formats, providers), `Scrobble`, `Playlists`, `Search`, `Analysis`. |
| `Sources/Kveikur` | macOS app (AppKit + SwiftUI): `Browser` (columns, keymap, file actions), `Inspector` (info/lyrics/queue/analysis/output tabs), `Views` (settings, karaoke, stats, EQ, tag editor, duplicates, missing albums). |
| `iOS/` | iPhone app, generated with xcodegen from `iOS/project.yml`; depends on `KveikurCore` from the root package. |
| `Tests/KveikurCoreTests` | XCTest for the core. |
| `Tools/` | Command-line helpers that are **not** part of the app, each its own package. See `Tools/README.md`. |
| `docs/` | GitHub Pages site (`index.html`, screenshots in `docs/img`). |
| `scripts/` | `bundle.sh` (build + ad-hoc sign `build/Kveikur.app`), `dmg.sh`, `ios-resign.sh`, `make-icon.swift`. |

## Build, test, run

- `swift test`: core tests. Network and sample-library tests are skipped unless `KVEIKUR_NETWORK=1` / `KVEIKUR_SAMPLES=<dir>` is set.
- `./scripts/bundle.sh release` (or `make app`) builds `build/Kveikur.app`. Install over the user's copy with:
  `osascript -e 'tell application id "dev.kveikur.player" to quit'; pkill -x Kveikur; command rm -rf /Applications/Kveikur.app && ditto build/Kveikur.app /Applications/Kveikur.app && open /Applications/Kveikur.app`
- iOS: `make ios-sim`, `make ios-device` (paired iPhone over Wi‑Fi, free Apple ID; `LAUNCH=0` skips launching), `make ios-autosign` installs a launchd agent that re-signs before the 7-day profile expires.
- CI (`.github/workflows/ci.yml`): `swift test`, macOS bundle, unsigned iOS simulator build. Release (`release.yml`): a `v*` tag builds the DMG, publishes the GitHub release and bumps the cask in [asahium/homebrew-tap](https://github.com/asahium/homebrew-tap) when the `HOMEBREW_TAP_TOKEN` secret is set.
- Swift 6 toolchain with `swiftLanguageModes: [.v5]`; macOS 15+, iOS 18+.
- The owner's zsh aliases `rm` and `ls`: call `command rm` / `command ls` in shell commands.

## Rules that must not be broken

- **Destructive actions only from the right-click menu.** Move to Trash, rename and tag editing must not get keyboard shortcuts or keymap bindings, so nothing is deleted by a stray key.
- **No secrets in the repo.** Last.fm key/secret/session, ListenBrainz and Genius tokens live only in UserDefaults (`dev.kveikur.player`). The iOS `Info.plist` holds `$(KVEIKUR_LASTFM_*)` placeholders that `make ios-device` fills from the Mac's defaults at build time.
- **Don't write into the user's music folders** except through explicit features: tag editing, sidecar lyrics (`saveLyricsSidecar`), and `kveikur-lyrics`, which writes `<track>.lyricsfile.yaml` files marked `# kveikur-lyrics` and never overwrites files without that marker. When the sync folder is inside the library (`Music/Kveikur`), the app writes in that `Kveikur` folder only.
- **Don't download from iCloud unasked.** Opening a file that is only in iCloud downloads it. Anything that reads tracks the user did not play or act on checks `CloudFile.isDownloaded` first (`metadata(for:downloading: false)`).
- **Keep heavy dependencies out of the app.** ML, Python and big packages go into a tool under `Tools/` (e.g. Demucs + MMS alignment lives in `Tools/kveikur-lyrics/aligner`).
- **No new periodic work without a measurement.** A new timer, polling loop or repeating background task needs before/after numbers from `Tools/kveikur-bench energy` (CPU, wake-ups, energy) in its commit message, and must stop when nothing needs it. Prefer events (FSEvents, Combine, app activation) and the existing 15 s save tick. Core changes on hot paths run `kveikur-bench core --check`.
- When touching the user's preferences for testing, back them up first and restore afterwards:
  `defaults export dev.kveikur.player /tmp/prefs-bak.plist` … `defaults delete dev.kveikur.player; defaults import dev.kveikur.player /tmp/prefs-bak.plist` (import alone keeps keys the backup lacks).

## Conventions

- Look: Nord colours (`Theme.swift`), no artwork in the browser, the folders are the library (nothing is imported or moved).
- A new command needs all of: a `Command` case and binding in `Browser/Keymap.swift`, handling in `MainViewController.perform`, an entry in `Views/ShortcutOverlay.swift`, and a menu item in `AppDelegate` where it fits. New settings: an `@Published` property on `AppModel` persisted to UserDefaults, and a control in `SettingsView`; mirror it in `iOS/Kveikur/MobileModel.swift` + `SettingsView.swift` when it applies to the phone.
- Comments only for constraints the code can't show. Match the density and naming of the surrounding code.
- Commits: short and imperative, prefixed with the area when useful (`Lyrics: …`, `Page: …`, `kveikur-lyrics: …`). Push to `main`.
- When a user-facing feature changes, update `README.md` and the feature cards on `docs/index.html`.

## Data on disk

All under `~/Library/Application Support/Kveikur/` unless noted.

- `library.sqlite`: tag/folder index and listening history (WAL; the app and tools may read it concurrently).
- `lyrics/<sha256(path)[:32]>.lrc` + `.lrc.source` / `.miss`: lyrics cache in enhanced LRC (word stamps). Resolution order in `LyricsService`: cache, sidecar `.lyricsfile.yaml` / `.lyricsfile` / `.lrc` / `.txt`, embedded tags, then online (LRCLIB, NetEase, Genius), keeping the best of word-synced > line-synced > plain.
- `<sync folder>/`: `queue/` (handoff), `state/` (likes, ratings, playlists, history), `index/<deviceID>.library` (zlib JSON snapshot of the tag index) and `lyrics/`. `SharedLibrary` names tracks by their path inside the folder that holds the sync folder. The live SQLite file must never go there.
- `musicbrainz.json`: discography cache for Missing Albums (30-day TTL, 1 request/1.1 s).
- `lyrics-batch.json`: tracks `kveikur-lyrics` failed to align. Logs go to `~/Library/Logs/Kveikur/`.

## Debug hooks

- macOS screenshots: `KVEIKUR_SNAPSHOT=1` with `KVEIKUR_SNAPSHOT_FILE`, `_WINDOW`, `_SIZE=WxH`, `_DELAY` (default 2 s), `_ACTIONS` (comma-separated `Command` raw values), `_STEP`, `_SHORTCUTS`. The capture goes through the window server, so the app must be visible.
- macOS remote commands: launched with `KVEIKUR_COMMANDS=1` (`open -a Kveikur --env KVEIKUR_COMMANDS=1`), the app performs `Command` raw values posted as the object of the distributed notification `dev.kveikur.command`. `Tools/kveikur-bench` uses it to switch states for energy runs.
- iOS simulator: `SIMCTL_CHILD_KVEIKUR_SHEET=playing|lyrics|queue|info|settings|stats`, `SIMCTL_CHILD_KVEIKUR_OPEN=<folder under Documents>`, `SIMCTL_CHILD_KVEIKUR_PLAY=1`.

## Tools/kveikur-library

Run on the Mac that has the music after copying it into iCloud Drive: shares the index, lyrics, history, likes and playlists through `<music>/Kveikur` in the formats of `SharedLibrary`, `LyricsService.publishCache` and `UserStateStore`, so changes to those formats affect it. Reads the app's database only through a copy; `relink` is the one command that writes the app's data, after a backup. `Tools/package.sh` zips it with `kveikur-lyrics` for a Mac without Xcode.

## Tools/kveikur-lyrics

Batch lyrics for the whole library: downloads missing lyrics, then word-syncs them with Demucs vocal separation + MMS forced alignment (Python worker run through uv; needs `uv` and `ffmpeg`). With `--transcribe`, Whisper writes down lyrics nobody has online. Excludes folders named `OST` by default. Run it detached with `Tools/kveikur-lyrics/background.sh start|status|stop` (launchd, log `~/Library/Logs/Kveikur/lyrics-batch.log`). It is resumable; failures caused by the worker (out of memory, crashes) are retried on the next run. Its `Sources/KveikurCore` is a symlink to the app's core, so core changes affect it too: rebuild it after changing `KveikurCore`.
