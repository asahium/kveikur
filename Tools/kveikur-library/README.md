# kveikur-library

For moving a music collection into iCloud Drive without losing what Kveikur knows about it. Copy the music first (the old folder stays), then run this on the Mac that has the files. An app update there can wait.

```sh
swift build -c release
.build/release/kveikur-library --from ~/Music/Library          # the copy is iCloud Drive/Music; --to changes that
.build/release/kveikur-library check  --from ~/Music/Library   # is the copy complete, how much is uploaded
.build/release/kveikur-library relink --from ~/Music/Library   # last, with Kveikur closed
```

- `share` (the default) writes into `<new folder>/Kveikur`, where devices with Sync on look: an index snapshot (tags already read by the app are reused when size and date match), the lyrics cache, listening history, likes, album ratings and playlists. Run it again after adding music or lyrics; only differences are written. Files that are only in iCloud are not downloaded.
- `check` compares every file of the old folder with the copy by size and counts uploads. It changes nothing.
- `relink` points this Mac's own history and playlists at the new folder, after a backup to `~/Library/Application Support/Kveikur/tools/kveikur-library/`.

Music files are only read, the old folder is never changed, and nothing is deleted. The app's database is read through a copy. Its own index and device ID live in `~/Library/Application Support/Kveikur/tools/kveikur-library/`. Plays without artist and title tags have no name other devices would recognise, so they stay on this Mac.
