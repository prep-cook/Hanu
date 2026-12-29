#!/usr/bin/env bash
# The offline entrypoint for local and hosted checks. Never install into zig-out.
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "check: $*" >&2; exit 1; }
profile=${1:-}
case "$profile:$#:${2:-}" in
    fast:1:|nightly:1:|nightly:2:--hard-only|hc-ui:1:) ;;
    *) die 'usage: tests/check.sh fast | nightly [--hard-only] | hc-ui' ;;
esac
unset ZIG_LOCAL_PKG_DIR ZIG_LOCAL_CACHE_DIR ZIG_GLOBAL_CACHE_DIR ZIG_LIB_DIR ZIG_LIBC HANU_API_KEY
for name in "${!HC_@}" "${!HANU_@}"; do
    case $name in
        HANU_M3_RUNNER|HANU_M3_IMAGE|HANU_M3_HC|HANU_ZIG_PKG_DIR|HANU_RUN_HARD) ;;
        *) unset "$name" ;;
    esac
done
[[ $(zig version) == 0.17.1 ]] || die 'expected Zig 0.17.1'
python=$(command -v python3 || command -v python) || die 'need Python 3'
os=$(uname -s)
runner=${HANU_M3_RUNNER:-container}
if [[ $profile == hc-ui ]]; then
    runner=namespace
    [[ -x ${HANU_M3_HC:-/root/.local/bin/herdr-core} ]] || die 'hc-ui requires a private copy of hc (set HANU_M3_HC)'
fi
case $os in
    Linux)
        case $runner in
            container)
                tests/m3/container.sh --print-image >/dev/null
                command -v docker >/dev/null || die 'need Docker or set HANU_M3_RUNNER=namespace' ;;
            namespace) ;;
            *) die 'HANU_M3_RUNNER must be container or namespace' ;;
        esac ;;
    Darwin) [[ $profile != hc-ui && $# == 1 ]] || die 'hc-ui and --hard-only require Linux' ;;
    *) die "unsupported platform: $os" ;;
esac

echo "== $os $* / static checks =="
# No engine (or other external command) is available to the negative control.
if msg=$(PATH=/dev/null HANU_M3_IMAGE=--help "$BASH" tests/m3/container.sh tests/check.sh matrix.py drops 2>&1) ||
    [[ $msg != 'invalid HANU_M3_IMAGE:'* ]]; then
    die 'container launcher must reject --help before invoking docker'
fi
pinned=$(unset HANU_M3_IMAGE; tests/m3/container.sh --print-image)
[[ $pinned =~ @sha256:[0-9a-f]{64}$ ]] && grep -Fxq "  HANU_M3_IMAGE: $pinned" .github/workflows/ci.yml ||
    die 'M3 image digest missing or different from CI'
zig fmt --check build.zig build.zig.zon src tests/fixup
"$python" -IB - <<'PY'
import ast, pathlib, subprocess
for root in ('src', 'tests', 'tools'):
    for path in pathlib.Path(root).rglob('*'):
        if path.is_file() and chr(0x273b).encode() in path.read_bytes():
            raise SystemExit(f'{path}: forbidden glyph U+273B')
for root in ('tests', 'tools'):
    for path in sorted(pathlib.Path(root).rglob('*')):
        if path.suffix == '.py':
            ast.parse(path.read_bytes(), filename=str(path))
        elif path.suffix == '.sh' or path == pathlib.Path('tools/hanu-eval'):
            subprocess.run(['bash', '-n', path], check=True)
PY
# The PTY tests read frames through this VT model; check it without a PTY.
"$python" -IB tests/m3/fixture.py selftest

work=$(mktemp -d "${TMPDIR:-/tmp}/hanu-check.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
work=$(cd "$work" && pwd -P)
EMPTY_DIR=$work/empty
PKG_DIR=${HANU_ZIG_PKG_DIR:-$PWD/zig-pkg}
H_OUT=$work/headless
T_OUT=$work/tui
headless=$H_OUT/bin/hanu
tui=$T_OUT/bin/hanu
mkdir "$EMPTY_DIR"

# --system disables fetching. Keep even the compiler's global cache disjoint.
hbuild() {
    ZIG_LOCAL_CACHE_DIR=$H_OUT/local ZIG_GLOBAL_CACHE_DIR=$H_OUT/global \
        zig build "$@" -Dtui=false --system "$EMPTY_DIR"
}
tbuild() {
    [[ -d $PKG_DIR ]] || die "missing offline TUI packages: $PKG_DIR (set HANU_ZIG_PKG_DIR)"
    ZIG_LOCAL_CACHE_DIR=$T_OUT/local ZIG_GLOBAL_CACHE_DIR=$T_OUT/global \
        zig build "$@" --system "$PKG_DIR"
}
# Only in this disposable source tree: panic after a hidden-cursor fullscreen
# frame, take both paths for held diagnostics and hold a relaunch at one step.
fullscreen_build() {
    mkdir "$work/full"
    cp -R "$PWD/src" "$PWD/build.zig" "$PWD/build.zig.zon" "$work/full/"
    sed -i '
        /try app.loop();/i\
    if (base.get("TEST_EARLY_EXIT") != null) return;
        /app.shutdown();/i\
        if (resuming or next.* != null) {\
            std.log.warn("held during fullscreen", .{});\
            std.log.err("background shutdown", .{});\
        }
        /app.shutdown();/a\
    if (base.get("TEST_HOLD")) |at| while (std.mem.eql(u8, at, "joins")) {\
        if (Io.Dir.cwd().access(io, "/tmp/go", .{})) break else |_| io.sleep(.fromMilliseconds(5), .awake) catch {};\
    };
        /prefs.flush_log();/i\
    if (base.get("TEST_HOLD")) |at| while (std.mem.eql(u8, at, "exec")) {\
        if (Io.Dir.cwd().access(io, "/tmp/go", .{})) break else |_| io.sleep(.fromMilliseconds(5), .awake) catch {};\
    };
        /try Frame.paint(s, frame.allocator(), w,/a\
    if (!s.drawn) std.log.info("routine notice", .{});\
    if (std.mem.eql(u8, s.editor.bytes.items, if (s.overlay == null) "panic-chat" else "panic-panel")) {\
        std.log.warn("held during fullscreen", .{});\
        try w.writeAll(v.ctlseqs.hide_cursor);\
        try w.flush();\
        @panic("test fullscreen panic");\
    }
    ' "$work/full/src/tui/app.zig"
    (cd "$work/full" && tbuild -p "$work/full-out")
}
smoke() (
    mkdir "$1.home"
    cd "$1.home"
    clean=(env -i HOME="$PWD" PATH="$PATH" "$1")
    "${clean[@]}" --help >"$work/help.log"
    grep -Fq 'Usage: hanu' "$work/help.log" || die "$1 --help: missing usage"
    rc=0
    "${clean[@]}" probe >"$work/probe.log" || rc=$?
    cat "$work/probe.log"
    [[ $rc == 77 ]] && grep -q '^SKIP: .*no gateway request sent' "$work/probe.log" || die "$1 probe: expected skip/77, got $rc"
    echo "$1: --help=0, probe=77"
)
m3() {
    local binary=$1 script=$2 scratch
    shift 2
    echo "== $runner / $binary / $script $* =="
    if [[ $runner == container ]]; then
        tests/m3/container.sh "$binary" "$script" "$@"
    else
        scratch=$(mktemp -d "$work/m3.XXXXXXXX")
        tests/m3/namespace.sh "$scratch/case" "$binary" python3 -IB "/tmp/$script" "$@"
    fi
}

if [[ $profile == hc-ui ]]; then
    tbuild -p "$T_OUT"
    m3 "$tui" ui.py
    m3 "$tui" ui.py fullscreen
    exit 0
fi
# The real 482-second wait has its own timeout in GitHub Actions.
if [[ ${2:-} == --hard-only ]]; then
    hbuild -p "$H_OUT"
    m3 "$headless" matrix.py hard
    exit 0
fi

echo '== headless / empty --system =='
hbuild test --summary all
hbuild -p "$H_OUT"
if ZIG_LOCAL_CACHE_DIR=$H_OUT/local ZIG_GLOBAL_CACHE_DIR=$H_OUT/global \
    zig build tui-probe --system "$EMPTY_DIR" --color off >"$work/negative.log" 2>&1; then
    die 'tui-probe unexpectedly succeeded with empty --system'
fi
cat "$work/negative.log"
grep -Fq "lazy dependency package not found: $EMPTY_DIR/vaxis-" "$work/negative.log" || die 'unrelated negative control failure'
entries=$(ls -A "$EMPTY_DIR")
[[ -z $entries ]] || die 'empty --system was populated'
echo 'PASS: empty --system rejected tui-probe (missing vaxis)'

echo "== TUI / offline --system $PKG_DIR =="
tbuild test --summary all
tbuild -p "$T_OUT"
smoke "$headless"
smoke "$tui"
"$python" -IB tests/ci/session_git.py "$headless"
"$python" -IB tests/ci/config_output.py "$headless"
"$python" -IB tests/ci/credentials.py "$headless"
"$python" -IB tests/ci/doc_links.py
"$python" -IB tests/ci/user_agent.py "$headless"
"$python" -IB tests/ci/feedback_cli.py "$headless"
"$python" -IB tests/ci/feedback_mine_cli.py "$headless"
"$python" -IB tests/ci/model_profile_cli.py "$headless"
"$python" -IB tests/ci/eval_unit.py
"$python" -IB tests/ci/eval_ab.py "$headless"
if [[ -e .git ]]; then
    ZIG_GLOBAL_CACHE_DIR=$H_OUT/global bash tests/ci/version.sh
fi

if [[ $os == Darwin ]]; then
    "$python" -IB tests/m3/feedback.py "$headless"
    "$python" -IBu tests/ci/macos_smoke.py "$headless" "$tui"
else
    m3 "$headless" matrix.py drops
    m3 "$headless" matrix.py private
    m3 "$headless" matrix.py effects
    m3 "$headless" matrix.py jsonl_multi_turn
    m3 "$headless" matrix.py signals
    m3 "$headless" matrix.py jsonl_stdin_modes
    m3 "$headless" feedback.py
    m3 "$headless" fixup.py wire
    m3 "$headless" w4_budget.py soft-headless
    m3 "$headless" w5_limits.py
    m3 "$headless" w6_workers.py
    m3 "$headless" mcp.py
    m3 "$headless" images.py
    m3 "$tui" apis.py
    m3 "$tui" messages.py
    m3 "$tui" matrix.py prefix
    m3 "$tui" matrix.py no_terminal
    m3 "$tui" matrix.py compact
    m3 "$tui" wave1.py
    m3 "$tui" wave2.py
    m3 "$tui" wave3.py
    m3 "$tui" w4_budget.py cost
    m3 "$tui" resume_picker.py
    m3 "$tui" resume_env.py
    m3 "$tui" fork.py
    m3 "$tui" progress.py
    m3 "$tui" click.py
    m3 "$tui" reader.py
    m3 "$tui" picture.py
    m3 "$tui" previews.py
    m3 "$tui" language.py
    m3 "$tui" look.py
    m3 "$tui" typeahead.py
    m3 "$tui" image_paste.py
    m3 "$tui" file_picker.py
    m3 "$tui" export.py
    m3 "$tui" feedback_tui.py
    m3 "$tui" settings.py
    m3 "$tui" model_picker.py
    m3 "$tui" providers.py
    m3 "$tui" config.py
    m3 "$tui" config_collections.py
    m3 "$tui" config_connection.py
    m3 "$tui" setup.py
    m3 "$tui" groups.py
    m3 "$tui" external.py
    m3 "$tui" alert.py
    m3 "$tui" tmux_copy.py
    fullscreen_build
    m3 "$work/full-out/bin/hanu" fullscreen.py
fi

if [[ $profile == nightly ]]; then
    if [[ $os == Linux ]]; then
        m3 "$headless" matrix.py cwd
        for case_name in diagnosis live segment; do m3 "$tui" matrix.py "$case_name"; done
        for case_name in binary projection signals; do m3 "$headless" fixup.py "$case_name"; done
        for case_name in controls opaque; do m3 "$tui" fixup.py "$case_name"; done
        # Observer failure injection is a separate executable, not a production flag.
        ZIG_LOCAL_CACHE_DIR=$H_OUT/local ZIG_GLOBAL_CACHE_DIR=$H_OUT/global \
            bash tests/fixup/build-observer.sh "$work/observer"
        for case_name in rewind batch; do m3 "$work/observer" fixup.py "$case_name"; done
        m3 "$headless" resume.py
        m3 "$tui" w3_recovery.py
        m3 "$tui" w4_budget.py
        m3 "$tui" pty_overlay.py
        # Panic after rendering the first alternate frame, only in this disposable build.
        mkdir "$work/panic"
        cp -R "$PWD/src" "$PWD/build.zig" "$PWD/build.zig.zon" "$work/panic/"
        sed -i '/try Frame.paint(s, frame.allocator(), w,/a\    if (s.terminal.state.alt_screen) @panic("test panel panic");' "$work/panic/src/tui/app.zig"
        (cd "$work/panic" && tbuild -p "$work/panic-out")
        m3 "$work/panic-out/bin/hanu" pty_overlay.py panic
        if [[ ${HANU_RUN_HARD:-0} == 1 ]]; then m3 "$headless" matrix.py hard; fi
        echo '== bounded fuzz =='
        hbuild fuzz-lineage -Doptimize=ReleaseFast --fuzz=1000
        tbuild fuzz-overlay -Doptimize=ReleaseFast --fuzz=1000
    fi
    echo '== ReleaseSafe =='
    hbuild test -Doptimize=ReleaseSafe --summary all
    tbuild test -Doptimize=ReleaseSafe --summary all
fi
echo "PASS: $os $profile"
