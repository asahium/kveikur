# kveikur-bench

Numbers for Kveikur's performance and energy use. Not part of the app.

```sh
cd Tools/kveikur-bench && swift build -c release
.build/release/kveikur-bench core --check        # core benchmarks; exits 1 when one is over budget (CI runs this)
.build/release/kveikur-bench energy               # the running app, as it is now, for 60 s
.build/release/kveikur-bench energy --guided      # asks you to switch between the states below
.build/release/kveikur-bench energy --auto        # switches them itself
.build/release/kveikur-bench profile             # plays with the window visible and saves a `sample` call tree
```

`core` builds synthetic data (20k indexed tracks, 10k plays from another device, 10k files in 1,000 folders) and times shared-state merges and refreshes, history import, playlist resolution and library scans. Budgets are several times the measured numbers so a slow CI runner passes and a real regression fails.

`energy` reads the kernel's per-process counters (`proc_pid_rusage`, no root needed): CPU time, package idle wake-ups, interrupt wake-ups and billed energy, as rates over the window. Each row is appended to `~/Library/Logs/Kveikur/energy.csv` with the app version.

`--auto` pins the inspector to the Output tab and measures `paused`, `playing`, `playing-hidden`, `playing-analysis` (live spectrum), `karaoke-open`, `karaoke-closed` (closed again after ⌘L, which should cost the same as `playing`), `paused-after-play` (the audio engine stops 20 s after a pause), then `paused-sync` and `playing-sync` with Sync on. It quits Kveikur, backs up its preferences, relaunches it with `KVEIKUR_COMMANDS=1` (play/pause arrive as distributed notifications, see `AGENTS.md`), hides the window through `NSRunningApplication`, and at the end restores the preferences and relaunches Kveikur normally. It plays music for about four minutes; a playing state whose audio stopped mid-window (the queue ended) is reported and not written to the CSV.

`profile` uses the same safe session as `--auto`: it refuses while audio plays, relaunches Kveikur, plays for the sampling window with the window visible, writes `~/Library/Logs/Kveikur/profile-<time>.txt` and restores everything. Read the main thread's busy frames to see what redraws.
