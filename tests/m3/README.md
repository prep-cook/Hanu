# M3 offline integration fixtures (Linux)

Build Hanu, then from the repository root run e.g.:

```sh
box=$(mktemp -d)/case
bash tests/m3/namespace.sh "$box" "$PWD/zig-out/bin/hanu" python3 -IB /tmp/matrix.py live
```

Use a **new** case directory each time. Never run fixtures/`hc` directly on your own server. The launcher requires permission to create mount, PID and network namespaces; it masks HOME, buses and host PTYs, provisions private HOME/XDG paths, copies `herdr-core` from `/root/.local/bin`, and raises only private loopback. No real credentials or gateway are needed. Raw peer frames, selected lineages and PTY/hc observations are in `case/records`.

* `matrix.py live|prefix|segment|drops`: active PGID/epoch, actual WS prefix, carrier errors, budget, TTL and partial streams.
* `matrix.py hard`: **482 real seconds** in Bash to cross `min(soft+480,3300)` before the next tool continuation. This is not a clock mock.
* `resume.py`: headless restarts and 12 in-flight commands across Bash, partial model streams and retry timers.
* `ui.py`: actual disposable hc server and fullscreen vaxis UI; tests picker, context, spill, branch refs and restart. Stops only its own verified server.
* `pty_overlay.py`: private PTY byte assertions for completion, pager cap/navigation and OSC on restart.
* `zig build fuzz-lineage -Dtui=false -Doptimize=ReleaseFast --fuzz=1000` and `zig build fuzz-overlay -Doptimize=ReleaseFast --fuzz=1000`: independent state-machine and decoder fuzz oracles.
