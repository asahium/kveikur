# kveikur-backup

Export and import of likes, ratings, playlists and listening history. Not part of the app.

```sh
cd Tools/kveikur-backup && swift build -c release
.build/release/kveikur-backup export ~/Backups                    # writes ~/Backups/kveikur-backup-YYYY-MM-DD/
.build/release/kveikur-backup import ~/Backups/kveikur-backup-2026-12-03 --dry-run
.build/release/kveikur-backup import ~/Backups/kveikur-backup-2026-12-03
swift test                                                        # synthetic state + database in temp dirs
```

Options for both commands: `--state <dir>` (default `~/Library/Application Support/Kveikur/state`), `--db <file>` (default `~/Library/Application Support/Kveikur/library.sqlite`), `--playlists <dir>` (default the `playlistsFolder` preference, else `~/Music/Kveikur Playlists`). The preferences are only read.

## export

Writes a new dated folder (`-2`, `-3` if the name is taken; nothing is overwritten):

| File | Content |
| --- | --- |
| `backup.json` | Native bundle, read back by `import`: `format` (`kveikur-backup`), `version` (1), `createdAt`, `state` (`likesAdded`, `likesRemoved`, `ratings`, `playlists`, `history`), `plays`, `playEvents`, `playlistFiles`. Dates are Unix seconds. |
| `plays.csv` | Every row of the `plays` table, untagged tracks included: `played_at` (UTC ISO 8601), `played_at_unix`, `artist`, `title`, `album`, `duration_seconds`, `path`. RFC 4180 quoting, CRLF line ends. |
| `listenbrainz.json` | A JSON array of listens, `{"listened_at": <unix s>, "track_metadata": {"artist_name", "track_name", "release_name"?, "additional_info": {"media_player", "submission_client", "duration"?}}}`. Plays without artist or title are left out (ListenBrainz rejects them) and counted in the output. To submit through the API, send slices of at most 1000 as `{"listen_type": "import", "payload": [...]}`. |
| `state/` | The state files as they are on disk: `likes.json`, `ratings.json`, `playlists.json`, `history-<device>-<year>.jsonl`. |
| `playlists/` | The `.m3u8` / `.m3u` files of the playlists folder. |

`library.sqlite` is read through a read-only connection (nothing is created or changed), the other files are copied.

## import

Merges `backup.json` into the app's local state and refuses while Kveikur is running (`NSRunningApplication` for `dev.kveikur.player`). `--dry-run` prints what would be added and changes nothing; it also works while the app runs.

- Likes, ratings and playlists go through `UserStateStore.merge`, the rule the app uses between devices: the newest like, rating and playlist revision wins, events are added by ID.
- `plays` rows are added unless the database already has a play of the same title within 90 s (the core's own duplicate rule for imported plays; rows without a title match on path and time). Original paths are kept, so untagged tracks come back.
- `play_events` go through `LibraryStore.importPlaybackEvents`, which skips IDs already stored.
- Playlist files are copied only when no file of that name exists.
- Nothing is deleted or overwritten. Importing the same bundle again adds nothing.

Known edge: `importPlaybackEvents` adds its own `plays` row for an event unless a play with the same title (SQLite `lower()`, ASCII only) is within 90 s. A tagged play whose title has accents or non-ASCII capitals can therefore get one extra `shared:` row when restoring into an empty database. The plays are imported first to keep this rare.
