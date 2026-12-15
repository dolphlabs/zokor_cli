#!/bin/sh
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ZOKOR="$ROOT/bin/zokor"
WORK="$(mktemp -d)"

export SLANGC="${SLANGC:-slangc}"
case "$SLANGC" in
    */*)
        SLANGC_DIR="$(cd "$(dirname "$SLANGC")" && pwd)"
        PATH="$SLANGC_DIR:$PATH"
        export PATH
        ;;
esac

cleanup() {
    if [ -n "${WATCH_PID:-}" ]; then
        kill -TERM "$WATCH_PID" 2>/dev/null || true
        wait "$WATCH_PID" 2>/dev/null || true
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT INT TERM

fail() { echo "FAIL watch: $*" >&2; exit 1; }

# The server a watch log last started, from "[zokor] server started (pid N)".
last_server_pid() {
    sed -n 's/.*server started (pid \([0-9][0-9]*\)).*/\1/p' "$1" | tail -1
}

# Stopping the watcher must stop its server. The server runs in its own
# process group, so the signal that stops the watcher never reaches it;
# the watcher has to. It once took the wait that its own shutdown woke
# for the server crashing, forgot the server, and left it running, still
# writing to the terminal -- 31 of them were found on one machine.
server_stopped() {
    _pid=$(last_server_pid "$1")
    [ -n "$_pid" ] || fail "no server pid in $1"
    _w=0
    while kill -0 "$_pid" 2>/dev/null && [ "$_w" -lt 30 ]; do
        sleep 0.1
        _w=$((_w + 1))
    done
    if kill -0 "$_pid" 2>/dev/null; then
        kill -KILL -"$_pid" 2>/dev/null || kill -KILL "$_pid" 2>/dev/null
        cat "$1"
        fail "$2: the server (pid $_pid) outlived the watcher"
    fi
}

# Create a test project with slang.project and src/main.sl
cd "$WORK"
cat <<'EOF' > slang.project
name watch_app
version 0.1.0
EOF

mkdir -p src

# 1. Non-watch mode test: runs service and handles exit
cat <<'EOF' > src/main.sl
import "io";
println("FOREGROUND_RUN_ONCE");
io.flush();
EOF

OUT=$("$ZOKOR" start 2>&1)
case "$OUT" in
    *"FOREGROUND_RUN_ONCE"*) ;;
    *) fail "expected foreground run output, got: $OUT" ;;
esac
case "$OUT" in
    *"building src/main.sl -> bin/app"*"dev"*) ;;
    *) fail "expected foreground build progress header, got: $OUT" ;;
esac
case "$OUT" in
    *"[zokor] built bin/app ("*" in "*) ;;
    *) fail "expected foreground build summary with size and duration, got: $OUT" ;;
esac
echo "PASS non-watch start (with build progress)"

# 2. Watch mode test
cat <<'EOF' > src/main.sl
import "io";
import "time";

println("WATCH_APP_V1_READY");
io.flush();
while true {
    time.sleep(100000000);
}
EOF

# Launch zokor watch in background and capture output
"$ZOKOR" watch > "$WORK/watch.log" 2>&1 &
WATCH_PID=$!

# Wait for V1 to be reported ready in watch.log (up to 10s)
WAIT=0
while [ "$WAIT" -lt 100 ]; do
    if grep -q "WATCH_APP_V1_READY" "$WORK/watch.log" 2>/dev/null; then
        break
    fi
    sleep 0.1
    WAIT=$((WAIT + 1))
done

if ! grep -q "WATCH_APP_V1_READY" "$WORK/watch.log" 2>/dev/null; then
    cat "$WORK/watch.log"
    fail "watch app V1 failed to start"
fi
echo "PASS watch initial build and start"

# 3. Edit source file to V2 -> expect rebuild and reload
sleep 0.5
cat <<'EOF' > src/main.sl
import "io";
import "time";

println("WATCH_APP_V2_READY");
io.flush();
while true {
    time.sleep(100000000);
}
EOF

WAIT=0
while [ "$WAIT" -lt 100 ]; do
    if grep -q "WATCH_APP_V2_READY" "$WORK/watch.log" 2>/dev/null; then
        break
    fi
    sleep 0.1
    WAIT=$((WAIT + 1))
done

if ! grep -q "WATCH_APP_V2_READY" "$WORK/watch.log" 2>/dev/null; then
    cat "$WORK/watch.log"
    fail "watch app V2 failed to reload after valid edit"
fi
echo "PASS watch reload on source change"

# 4. Introduce a syntax error -> expect build error, but previous server should keep running
sleep 0.5
cat <<'EOF' > src/main.sl
THIS IS DELIBERATELY BROKEN SYNTAX!
EOF

WAIT=0
while [ "$WAIT" -lt 100 ]; do
    if grep -q "build failed. Keeping previous server running." "$WORK/watch.log" 2>/dev/null; then
        break
    fi
    sleep 0.1
    WAIT=$((WAIT + 1))
done

if ! grep -q "build failed. Keeping previous server running." "$WORK/watch.log" 2>/dev/null; then
    cat "$WORK/watch.log"
    fail "watch mode did not report compile failure and server retention"
fi
echo "PASS watch resilience on build error"

# 5. Fix syntax error to V3 -> expect successful build and reload
sleep 0.5
cat <<'EOF' > src/main.sl
import "io";
import "time";

println("WATCH_APP_V3_READY");
io.flush();
while true {
    time.sleep(100000000);
}
EOF

WAIT=0
while [ "$WAIT" -lt 100 ]; do
    if grep -q "WATCH_APP_V3_READY" "$WORK/watch.log" 2>/dev/null; then
        break
    fi
    sleep 0.1
    WAIT=$((WAIT + 1))
done

if ! grep -q "WATCH_APP_V3_READY" "$WORK/watch.log" 2>/dev/null; then
    cat "$WORK/watch.log"
    fail "watch app V3 failed to reload after fixing syntax error"
fi
echo "PASS watch recovery after syntax fix"

# 6. Graceful shutdown on SIGTERM, the server with it
kill -TERM "$WATCH_PID"
wait "$WATCH_PID" 2>/dev/null || true
unset WATCH_PID
server_stopped "$WORK/watch.log" "SIGTERM"

echo "PASS watch clean shutdown, server stopped"

# 7. A save during a build cancels that build and builds again, and the
# build it cancelled never runs: it was compiling sources already out of
# date. Before, the stale build ran and the new save waited for another
# one. The compiler reads the sources first and then takes 4 s more, as a
# long build does, so the save lands after the old sources were read.
cat <<EOF > "$WORK/slow-slangc"
#!/bin/sh
echo "SLANG_DEV=\${SLANG_DEV:-}" >> "$WORK/build-env.log"
"$SLANGC" "\$@" || exit \$?
sleep 4
EOF
chmod +x "$WORK/slow-slangc"
cat <<'EOF' > src/main.sl
import "io";
import "time";

println("WATCH_APP_V4_READY");
io.flush();
while true {
    time.sleep(100000000);
}
EOF
SLANGC="$WORK/slow-slangc" "$ZOKOR" watch > "$WORK/watch2.log" 2>&1 &
WATCH_PID=$!
sleep 1
cat <<'EOF' > src/main.sl
import "io";
import "time";

println("WATCH_APP_V5_READY");
io.flush();
while true {
    time.sleep(100000000);
}
EOF

WAIT=0
while [ "$WAIT" -lt 300 ]; do
    if grep -q "WATCH_APP_V5_READY" "$WORK/watch2.log" 2>/dev/null; then
        break
    fi
    sleep 0.1
    WAIT=$((WAIT + 1))
done
if ! grep -q "WATCH_APP_V5_READY" "$WORK/watch2.log" 2>/dev/null; then
    cat "$WORK/watch2.log"
    fail "a save during a build was not built"
fi
if grep -q "WATCH_APP_V4_READY" "$WORK/watch2.log" 2>/dev/null; then
    cat "$WORK/watch2.log"
    fail "the build cancelled by a save still ran"
fi
if ! grep -q "files changed during the build; restarting it" "$WORK/watch2.log" 2>/dev/null; then
    cat "$WORK/watch2.log"
    fail "the build in progress was not restarted"
fi
kill -TERM "$WATCH_PID"
wait "$WATCH_PID" 2>/dev/null || true
unset WATCH_PID
echo "PASS watch cancels a build made stale by a save"

# 8. Watch builds are slang development builds (SLANG_DEV=1, set in the
# build's environment beside everything else it inherits, so PATH and HOME
# still reach slangc and cc); --release builds optimized, even with
# SLANG_DEV=1 in the shell.
if grep -qv '^SLANG_DEV=1$' "$WORK/build-env.log"; then
    cat "$WORK/build-env.log"
    fail "a watch build was not a development build"
fi
cat <<EOF > "$WORK/record-slangc"
#!/bin/sh
echo "SLANG_DEV=\${SLANG_DEV:-}" >> "$WORK/release-env.log"
exec "$SLANGC" "\$@"
EOF
chmod +x "$WORK/record-slangc"
: > "$WORK/release-env.log"
SLANGC="$WORK/record-slangc" SLANG_DEV=1 "$ZOKOR" watch --release > "$WORK/watch3.log" 2>&1 &
WATCH_PID=$!
WAIT=0
while [ "$WAIT" -lt 300 ]; do
    if grep -q "WATCH_APP_V5_READY" "$WORK/watch3.log" 2>/dev/null; then
        break
    fi
    sleep 0.1
    WAIT=$((WAIT + 1))
done
# SIGTERM: a non-interactive shell starts background jobs with SIGINT
# ignored, so the Ctrl-C path is only reachable from a terminal. Both
# signals take the watcher through the same shutdown.
kill -TERM "$WATCH_PID"
wait "$WATCH_PID" 2>/dev/null || true
unset WATCH_PID
server_stopped "$WORK/watch3.log" "SIGTERM after a rebuild"
if ! grep -q "WATCH_APP_V5_READY" "$WORK/watch3.log" 2>/dev/null; then
    cat "$WORK/watch3.log"
    fail "watch --release did not build and start"
fi
if [ "$(cat "$WORK/release-env.log")" != "SLANG_DEV=" ]; then
    cat "$WORK/release-env.log"
    fail "watch --release made a development build"
fi
echo "PASS watch builds for development, and optimized with --release"
