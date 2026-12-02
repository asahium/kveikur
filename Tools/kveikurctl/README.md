# kveikurctl

Controls the running Kveikur app. It does not play audio itself: every command goes to the app over `~/Library/Application Support/Kveikur/control.sock`.

```sh
cd Tools/kveikurctl && swift build -c release
.build/release/kveikurctl status
.build/release/kveikurctl search "Radiohead"
.build/release/kveikurctl play-album "OK Computer"
.build/release/kveikurctl like current
```

`like current` writes `~/Library/Application Support/Kveikur/state/likes.json`, the same file shared library state reads.
