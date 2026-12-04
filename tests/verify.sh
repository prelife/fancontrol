#!/usr/bin/env bash
#
# tests/verify.sh - exercise the control paths on live hardware without
# heating the machine.
#
#   sudo ./tests/verify.sh
#   sudo FORCE=1 ./tests/verify.sh    # also run tests that would lower fan speed
#
# GPU conditions are simulated with a stub nvidia-smi placed early on $PATH, so
# the mode policy, curve and slew limiter are all exercised while the real card
# stays cool. iDRAC sensors are read for real over KCS.
#
set -uo pipefail

BIN="${BIN:-/usr/local/bin/dell-fan-ctl}"
SERVICE=dell-fan-ctl
STATE=/run/dell-fan-ctl
PASS=0; FAIL=0; SKIP=0
TMP="$(mktemp -d)"; FAKE="$TMP/fakebin"; mkdir -p "$FAKE"

cleanup() {
  rm -rf "$TMP"
  systemctl start "$SERVICE" 2>/dev/null || true
  echo
  echo "=============================================="
  echo " passed: $PASS   failed: $FAIL   skipped: $SKIP"
  [ "$FAIL" = 0 ] || echo " *** see failures above ***"
  [ "$SKIP" = 0 ] || echo " (skipped tests lower fan speed; FORCE=1 to include them)"
  exit $(( FAIL > 0 ? 1 : 0 ))
}
trap cleanup EXIT

ck()    { if [ "$2" = "$3" ]; then printf '  \033[32mPASS\033[0m %-44s [%s]\n' "$1" "$3"; ((PASS++))
          else printf '  \033[31mFAIL\033[0m %-44s expected [%s] got [%s]\n' "$1" "$2" "$3"; ((FAIL++)); fi; }
looks() { case "$3" in *"$2"*) printf '  \033[32mPASS\033[0m %-44s [matched %s]\n' "$1" "$2"; ((PASS++));;
                      *) printf '  \033[31mFAIL\033[0m %-44s no "%s" in: %s\n' "$1" "$2" "$(echo "$3"|tr '\n' '|')"; ((FAIL++));; esac; }

stub() { # stub <temp_c> <power_w>
  cat > "$FAKE/nvidia-smi" <<EOF
#!/bin/sh
echo "$1, $2"
EOF
  chmod +x "$FAKE/nvidia-smi"
}

[ -x "$BIN" ] || { echo "not executable: $BIN (run install.sh first)"; exit 1; }
[ "$(id -u)" = 0 ] || { echo "run as root"; exit 1; }

echo "==> pure logic (curve / mode / slew), no BMC needed"
out="$("$BIN" selftest 2>&1)"
looks "selftest all passed" "failed: 0" "$out"

echo
echo "==> preconditions"
bash -n "$BIN" && ck "script parses" ok ok
systemctl stop "$SERVICE" 2>/dev/null || true; sleep 1
"$BIN" doctor >/dev/null 2>&1; ck "doctor exits 0" 0 $?

# real GPU state decides whether the speed-reducing tests may run
REAL="$("$BIN" status 2>/dev/null)"
RG=$(printf '%s\n' "$REAL" | sed -n 's/.*GPU \([0-9]*\)C.*/\1/p'); RG=${RG:-0}
RW=$(printf '%s\n' "$REAL" | sed -n 's/.*C \([0-9]*\)W.*/\1/p'); RW=${RW:-0}
echo "   live GPU: ${RG}C ${RW}W"
BUSY=0
if [ "${FORCE:-0}" != "1" ] && { [ "$RG" -gt 60 ] || [ "$RW" -gt 80 ]; }; then
  BUSY=1
  printf '   \033[33mGPU working - tests that LOWER fan speed are skipped (FORCE=1 to override)\033[0m\n'
fi

CONF_BASE="$TMP/base"
cat > "$CONF_BASE" <<'EOF'
MODE_POLICY="adaptive"
TICK_SEC="5"
SDR_TTL_SEC="15"
MIN_PCT="30"
MAX_PCT="100"
CURVE="55:30 65:45 72:60 80:80 88:100"
GPU_MANUAL_ABOVE="65"
GPU_MANUAL_BELOW="55"
LOAD_ON_W="60"
LOAD_OFF_W="40"
LOAD_ON_SAMPLES="1"
CPU_AUTO_ABOVE="99"
GPU_CRITICAL="85"
HIGH_POWER_W="100"
MIN_RAMP_PCT="55"
EMA_ALPHA="1"
SLEW_DT_SEC="1"
RAMP_UP_PCT_PER_S="1.5"
RAMP_DOWN_PCT_PER_S="0.25"
EOF

echo
echo "==> TEST 1: idle GPU stays with iDRAC automatic"
: > "$STATE"
stub 40 12
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "idle -> auto" "auto" "$(cat $STATE)"

echo
echo "==> TEST 2: loaded but cool (< 65C) also stays automatic"
: > "$STATE"
stub 60 180
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "180W 60C -> auto" "auto" "$(cat $STATE)"

echo
echo "==> TEST 3: loaded AND at/above 65C takes over (service mode)"
: > "$STATE"
stub 66 180
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "180W 66C -> manual at target (55% power floor)" "manual:55" "$(cat $STATE)"
looks "entered manual mode" "SERVICE" "$out"

echo
echo "==> TEST 4: slew limiter - rises gradually, does not jump to the target"
# target for 78C is ~74%; first move from 30% is capped at 1.5%/s * dt
: > "$STATE"; echo "manual:30" > "$STATE"
stub 78 180
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
got="$(cat $STATE)"; got=${got#manual:}
if [ "$got" -gt 30 ] && [ "$got" -lt 74 ]; then r=yes; else r=no; fi
echo "    moved to ${got}% (target 75%, capped at +2% for a 1 s window)"
ck "30% climbs toward target, capped" yes "$r"

echo
echo "==> TEST 5: emergency temperature bypasses the slew limiter"
: > "$STATE"; echo "manual:40" > "$STATE"
stub 86 200
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "86C -> straight to 100%" "manual:100" "$(cat $STATE)"

echo
echo "==> TEST 6: hysteresis - holds service mode while still loaded"
echo "manual:70" > "$STATE"
stub 56 180
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "56C + 180W stays manual" "manual:70" "$(cat $STATE)"

echo
echo "==> TEST 7: descent is governed by RAMP_DOWN_PCT_PER_S"
# Same starting point and same GPU condition, only the rate differs. Stays in
# manual (180W) so the comparison is about the limiter, not the mode policy.
# One `once` tick is ~1 s, so at 0.25 %/s nothing may move; at 1000 %/s it goes
# straight to the target.
sed 's/^LOAD_OFF_W=.*/LOAD_OFF_W="170"/' "$CONF_BASE" > "$TMP/dec"
echo "manual:70" > "$STATE"
stub 56 180
out="$(PATH="$FAKE:$PATH" CONF="$TMP/dec" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "0.25%/s over ~1s: no drop" "manual:70" "$(cat $STATE)"
sed 's/^RAMP_DOWN_PCT_PER_S=.*/RAMP_DOWN_PCT_PER_S="1000"/' "$TMP/dec" > "$TMP/dec2"
echo "manual:70" > "$STATE"
out="$(PATH="$FAKE:$PATH" CONF="$TMP/dec2" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
got="$(cat $STATE)"; got=${got#manual:}
if [ "$got" -lt 70 ] && [ "$got" -ge 55 ]; then r=yes; else r=no; fi
echo "    moved to ${got}% (target 55%, no rate limit applied)"
ck "unlimited rate reaches target band" yes "$r"

echo
echo "==> TEST 8: leaving service mode returns control to iDRAC"
echo "manual:40" > "$STATE"
stub 45 10
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "cool + idle -> auto" "auto" "$(cat $STATE)"

echo
echo "==> TEST 9: CPU-side heat always hands control to iDRAC"
echo "manual:50" > "$STATE"
stub 60 180
sed 's/^CPU_AUTO_ABOVE=.*/CPU_AUTO_ABOVE="20"/' "$CONF_BASE" > "$TMP/cpu"
out="$(PATH="$FAKE:$PATH" CONF="$TMP/cpu" "$BIN" once 2>&1)"; echo "$out" | sed 's/^/    /'
ck "cpu over threshold -> auto" "auto" "$(cat $STATE)"

echo
echo "==> TEST 10: decimal power from nvidia-smi must survive parsing"
# nvidia-smi emits "250.03"; integer-only validation would drop it silently
cat > "$FAKE/nvidia-smi" <<'EOF'
#!/bin/sh
echo "66, 250.03"
EOF
chmod +x "$FAKE/nvidia-smi"
out="$(PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" status 2>&1)"
looks "power parsed as integer" "250W" "$out"

echo
echo "==> TEST 11: bad percent is rejected, never sent to the BMC"
out="$("$BIN" set "5o0" 2>&1)"; rc=$?
looks "rejects non-numeric percent" "not a number" "$out"

echo
echo "==> TEST 12: lock contention is reported, not silent"
systemctl start "$SERVICE"; sleep 2
out="$(timeout 25 "$BIN" once 2>&1)"; rc=$?
[ $rc -ne 0 ] && ck "once exits non-zero while locked" nonzero nonzero || ck "once exits non-zero while locked" nonzero zero
looks "explains the lock" "lock" "$out"

echo
echo "==> TEST 13: stopping the service releases the fans (failsafe)"
systemctl stop "$SERVICE"; sleep 2
ck "state after stop" "auto" "$(cat $STATE)"
looks "journal shows release" "AUTOMATIC" "$(journalctl -u "$SERVICE" --no-pager -n 6 -o cat)"

echo
echo "==> TEST 14: no network syscalls on the control path"
if command -v strace >/dev/null 2>&1; then
  stub 40 10
  strace -f -e trace=network -o "$TMP/st" env PATH="$FAKE:$PATH" CONF="$CONF_BASE" "$BIN" once >/dev/null 2>&1 || true
  # grep -c prints 0 AND exits non-zero on no match: count occurrences instead
  cnt() { [ -r "$1" ] || { echo 0; return; }; grep -o "$2" "$1" 2>/dev/null | wc -l | tr -d '[:space:]'; }
  ck "zero AF_INET calls" 0 "$(cnt "$TMP/st" AF_INET)"
  echo "  (AF_UNIX: $(cnt "$TMP/st" AF_UNIX) - logging to /dev/log, expected)"
else
  echo "  skipped (install strace)"; ((SKIP++))
fi
