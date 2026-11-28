# Benchmark

Measures how fast AeroSpace switches workspaces and answers CLI queries, using windows of a controllable test app.

```bash
./build-debug.sh  # or swift build -c release --product AeroSpaceApp --product aerospace
bench/run-bench.sh .build/release/AeroSpaceApp .build/release/aerospace my-label 30
```

The script quits the running AeroSpace, starts the given server binary with `bench-config.toml`,
opens `benchapp` windows on workspaces `BENCH_A` and `BENCH_B` (3 windows of a responsive app,
and 1 window of an app that blocks its main thread for 40ms every 50ms, `SLOW_MS=0` disables it),
and switches between the workspaces.

Metrics:
- `new shown`/`old hidden`/`settle`: time from the `aerospace workspace` invocation until all windows of the new
  workspace are in place / all windows of the old workspace are hidden / both
- `holes`: how long the old windows were already hidden while the new ones were not yet in place (wallpaper flicker)
- `AX writes/switch`: position/size writes received by the test apps
- `frame changes/switch`: actual window moves/resizes. With 8 windows, 8 is the minimum
- `server cpu`/`apps cpu`: CPU time spent by AeroSpace and by the test apps
- `cli query`: latency of `aerospace list-workspaces --focused`

`bench/openclose.sh <server> <cli> <label> [iterations]` measures how long it takes until the layout settles after
a window is opened or closed (`new window first tiled`, `layout settled`), based on the frame changes the test app
reports itself, plus the server's CPU time per open+close.

`bench/exposure.swift <ms> <window-ids> <command...>` measures how much of the screen area that stays covered by the
given windows shows the desktop while a command runs (e.g. `aerospace fullscreen on`).

The scripts only need the `aerospace` CLI subset `workspace`, `list-workspaces --focused`, `list-windows --workspace|--all
--format`, so other window managers that speak it can be measured with the same harness (see ~/window-manager/poc).
The windows are looked up in WindowServer by `%{window-id-native}`. For a window manager whose `%{window-id}` already
is the macOS window id, set `BENCH_WINDOW_ID_FORMAT='%{window-id}'`.

Results are noisy (the slow app answers AX requests at random moments), run the builds you compare interleaved.

Don't run it while Mission Control/App Exposé is open: macOS reports scaled frames for all windows in that mode.
