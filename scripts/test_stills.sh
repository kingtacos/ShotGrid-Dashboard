#!/bin/sh
# Quick test stills: dev build, run the given screens hidden on demo data, wait for
# the test app to quit (2 minutes at most), then print its test lines.
#   scripts/test_stills.sh run,review
set -e
cd "$(dirname "$0")/.."
./build_app.sh --dev | grep -E "error:|Built"
rm -rf build/test
since=$(wc -l < logs/dashboard.log)
# Ignore saved window state: after a crash, macOS can hold the next launch on a
# "reopen windows?" decision a hidden test app never shows.
APP="${SGD_APP:-build/dev/ShotGrid Dashboard Dev.app}"  # SGD_APP: e.g. the lite dev build
PROC="$(basename "$APP")/Contents/MacOS"
open -g -n --env SGD_TEST="${1:-1}" "$APP" --args -ApplePersistenceIgnoreState YES ${SGD_ARGS:-}
sleep 1
for _ in $(seq 120); do
    pgrep -f "$PROC" >/dev/null || break
    sleep 1
done
pkill -f "$PROC" 2>/dev/null || true
tail -n +"$((since + 1))" logs/dashboard.log | grep "test: " | cut -c1-240
ls build/test 2>/dev/null
