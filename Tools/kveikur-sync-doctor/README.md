# kveikur-sync-doctor

Read-only diagnosis of Kveikur's "Sync with other devices" folder. Not part of the app, and it never writes anything: files are read with plain reads (no file coordination, no iCloud download requests), the preferences are only read.

```sh
cd Tools/kveikur-sync-doctor && swift build -c release
.build/release/kveikur-sync-doctor                       # folder from the app's preferences
.build/release/kveikur-sync-doctor --folder <dir>        # a specific sync folder
.build/release/kveikur-sync-doctor --local <dir>         # a specific local state folder
swift test                                               # synthetic two-device folders in temp dirs
```

The sync folder is found like the app does: the bookmark or `syncPath` in the `dev.kveikur.player` defaults, else `~/Library/Mobile Documents/com~apple~CloudDocs/Kveikur`. The local state folder is `~/Library/Application Support/Kveikur/state`.

It reports:

- whether sync is enabled;
- devices seen (from `queue/device-<id>.json` offers and `state/history-<device>-<year>.jsonl` names): name, last offer time, generation, playing state, queue length;
- claims (`queue/claim-<id>.json`) and whether they claim the current offer, an older generation, or an offer that no longer exists;
- stale offers (older than 24 h, the app ignores them) and offers dated in the future (clock skew, more than 5 min ahead);
- iCloud placeholders (`.name.icloud`) not downloaded yet;
- iCloud conflict copies (`likes 2.json`, `device-<id> 2.json`, `history-<device>-<year> 2.jsonl`);
- files that fail to decode, including history lines that do not parse;
- likes, ratings, playlists and history events (per device and year) in the shared folder and in the local copy;
- differences between the local copy and the shared folder: events present on one side only (per device), likes whose state differs, and ratings and playlists that differ. A running app merges these on its next refresh, so they are information, not errors.

Exit code: `0` clean, `1` when a conflict copy or an undecodable file is found, `2` on a usage error. Stale offers, clock skew, placeholders and differences between local and shared do not change the exit code.
