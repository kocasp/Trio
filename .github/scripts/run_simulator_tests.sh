#!/bin/bash
# Usage: run_simulator_tests.sh <log name> <minutes per attempt> <xcodebuild arguments…>
# Runs already built tests. A run that hangs is sampled (<log name>-hang-<attempt>.txt) and ended, then tried once more
# on a freshly started simulator. Tests that fail are never tried again.
set -uo pipefail
NAME=$1; LIMIT=$(( $2 * 60 )); shift 2

for ATTEMPT in 1 2; do
  LOG="$NAME-$ATTEMPT.log"
  HANG="$NAME-hang-$ATTEMPT.txt"
  xcodebuild test-without-building "$@" > "$LOG" 2>&1 &
  RUN=$!
  START=$SECONDS
  while kill -0 $RUN 2>/dev/null && (( SECONDS - START < LIMIT )); do sleep 5; done

  if ! kill -0 $RUN 2>/dev/null; then
    wait $RUN; RC=$?
    tail -n 60 "$LOG"
    echo "$NAME: attempt $ATTEMPT ended with code $RC after $(( SECONDS - START )) s"
    exit $RC
  fi

  echo "::warning::$NAME: attempt $ATTEMPT hung for $(( LIMIT / 60 )) minutes, see $HANG"
  { ps axo pid,etime,%cpu,comm | grep -iE "trio|xctest|xcodebuild|simulator" | grep -v grep; } > "$HANG" 2>&1
  PID=$(pgrep -x Trio | head -1)
  if [ -n "$PID" ]; then sample "$PID" 5 -file "$HANG.sample" >/dev/null 2>&1 && cat "$HANG.sample" >> "$HANG"; rm -f "$HANG.sample"
  else echo "The app was not running." >> "$HANG"; fi
  tail -n 40 "$LOG"
  head -n 120 "$HANG"
  kill -9 $RUN 2>/dev/null; wait $RUN 2>/dev/null
  xcrun simctl shutdown all || true
done
echo "::error::$NAME: both attempts hung"
exit 1
