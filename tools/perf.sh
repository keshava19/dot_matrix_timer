#!/usr/bin/env bash
# Kernel-grade optimization perf harness.
#
# Drives scripted scenarios against the installed app via adb and slices
# `adb logcat -v epoch` by injected markers, emitting a stable summary that can
# be diffed between phases.
#
# Instruments expected in the build (see lib/perf_probe.dart and MainActivity):
#   I flutter : PERF,tick | PERF,rebuild | PERF,paint | PERF,setDimmed
#             | PERF,doneTimerFired | PERF,gridRect,<w>,<h>
#   D PERF_K  : onCreate | windowAttrs
#
# Usage:
#   tools/perf.sh baseline2      # record a battery into perf/baseline2/
#   tools/perf.sh postfix2       # record a battery into perf/postfix2/
#   tools/perf.sh calibrate      # screenshot + grid bounds for dot calibration
#   tools/perf.sh compare a b    # diff two recorded summaries
#
# Env overrides:
#   DEVICE            adb serial to target (default: emulator-5554 if present,
#                     else the single attached device). Use the physical Pixel
#                     with DEVICE=2B081FDH200HE1.
#   DOT1_X / DOT1_Y   physical tap point for the 1-minute (top-left) dot
#   SKIP_BUILD=1      reuse the currently installed APK
#   SKIP_LONG=1       skip S9-S11 (reboot / migration / stale-alarm)
set -uo pipefail

PKG=com.keshava.dotmatrix
ACT=$PKG/.MainActivity
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOT1_X=${DOT1_X:-134}
DOT1_Y=${DOT1_Y:-638}

# Pin every adb call to one device: a physical phone is often attached at the
# same time as the emulator, and bare `adb` then fails with "more than one
# device".
if [ -z "${DEVICE:-}" ]; then
  DEVICE=$(adb devices | awk '/^emulator-/{print $1; exit}')
  [ -n "$DEVICE" ] || DEVICE=$(adb devices | awk '/\tdevice$/{print $1; exit}')
fi
export ANDROID_SERIAL="$DEVICE"

log()  { printf '\033[36m[perf]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[perf:error]\033[0m %s\n' "$*" >&2; exit 1; }

need_adb() {
  [ -n "$DEVICE" ] || die "no adb device/emulator (set DEVICE=<serial>)"
  adb get-state >/dev/null 2>&1 || die "device $DEVICE not ready"
}

mark() { adb shell log -t PERF_MARK "$1" >/dev/null 2>&1; }

# Capture logcat from launch until stopped. $1 = output file
start_log() {
  adb logcat -c
  sleep 0.5
  adb logcat -v epoch >"$1" 2>&1 &
  LOGCAT_PID=$!
  sleep 1.5
}
stop_log() {
  [ -n "${LOGCAT_PID:-}" ] || return 0
  kill "$LOGCAT_PID" 2>/dev/null
  wait "$LOGCAT_PID" 2>/dev/null
  LOGCAT_PID=
}

reset_app() {
  # Wipe persisted timer state so each scenario begins from a known idle app,
  # then re-grant the permissions a fresh install would normally prompt for.
  adb shell pm clear "$PKG" >/dev/null 2>&1
  adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
  adb shell appops set "$PKG" SCHEDULE_EXACT_ALARM allow >/dev/null 2>&1 || true
}

launch_fresh() {
  reset_app
  # Never use `am start -W`: it blocks until the activity reports drawn, which
  # can hang behind a permission dialog. Poll for focus instead.
  timeout 20 adb shell am start -n "$ACT" >/dev/null 2>&1 || true
  local i
  for ((i = 0; i < 20; i++)); do
    adb shell dumpsys window 2>/dev/null | grep -q "mCurrentFocus.*$PKG" && break
    sleep 0.5
  done
  sleep 2
}

# Fails the run loudly if a tap did not actually start a timer.
assert_running() {
  local f=$1
  if ! grep -q "PERF,tick" "$f" 2>/dev/null; then
    die "timer did not start (no PERF,tick); check DOT1_X/DOT1_Y for this device"
  fi
}

# Slice $1 (logcat file) between markers $2..$3 inclusive on stdout.
slice() {
  local f=$1 s e
  s=$(grep -m1 "PERF_MARK.*\b$2\b" "$f" | awk '{print $1}')
  e=$(grep -m1 "PERF_MARK.*\b$3\b" "$f" | awk '{print $1}')
  [ -n "$s" ] && [ -n "$e" ] || return 1
  awk -v s="$s" -v e="$e" '$1+0 >= s+0 && $1+0 <= e+0' "$f"
}

c() { grep -c "$1" 2>/dev/null || true; }

# --- scenarios ---------------------------------------------------------------

# S1: warmup (0-20s) + ambient (20-40s) platform traffic on a 1-min timer.
scenario_s1() {
  local out=$1
  launch_fresh
  start_log "$out/S1.log"
  mark S1_START
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 2
  assert_running "$out/S1.log"
  sleep 18
  mark S1_T20
  sleep 20
  mark S1_T40
  sleep 16
  mark S1_END
  stop_log
  local w a
  w=$(slice "$out/S1.log" S1_START S1_T20) || w=""
  a=$(slice "$out/S1.log" S1_T20 S1_T40) || a=""
  {
    echo "S1.warmup.setDimmed=$(printf '%s' "$w" | c 'PERF,setDimmed')"
    echo "S1.warmup.windowAttrs=$(printf '%s' "$w" | c 'PERF_K.*windowAttrs')"
    echo "S1.warmup.paint=$(printf '%s' "$w" | c 'PERF,paint')"
    echo "S1.ambient.setDimmed=$(printf '%s' "$a" | c 'PERF,setDimmed')"
    echo "S1.ambient.windowAttrs=$(printf '%s' "$a" | c 'PERF_K.*windowAttrs')"
    echo "S1.ambient.paint=$(printf '%s' "$a" | c 'PERF,paint')"
    echo "S1.total.setDimmed=$(slice "$out/S1.log" S1_START S1_END | c 'PERF,setDimmed')"
  } >"$out/S1.summary"
}

# S2: full 1-min run into the done phase; count ticks/rebuilds/paints, and
# verify the tick stream stops after the auto-reset deadline (endFlash 8s +
# doneTimeout 60s = 68s after completion).
scenario_s2() {
  local out=$1
  launch_fresh
  start_log "$out/S2.log"
  mark S2_START
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 2
  assert_running "$out/S2.log"
  mark S2_RUN
  sleep 58
  mark S2_DONE
  sleep 68
  mark S2_DEADLINE
  sleep 10
  mark S2_END
  stop_log
  local r d z
  r=$(slice "$out/S2.log" S2_RUN S2_DONE) || r=""
  d=$(slice "$out/S2.log" S2_DONE S2_DEADLINE) || d=""
  z=$(slice "$out/S2.log" S2_DEADLINE S2_END) || z=""
  {
    echo "S2.running.ticks=$(printf '%s' "$r" | c 'PERF,tick')"
    echo "S2.running.rebuilds=$(printf '%s' "$r" | c 'PERF,rebuild')"
    echo "S2.done.ticks_window=$(printf '%s' "$d" | c 'PERF,tick')"
    echo "S2.done.rebuilds_window=$(printf '%s' "$d" | c 'PERF,rebuild')"
    echo "S2.done.paints_window=$(printf '%s' "$d" | c 'PERF,paint')"
    echo "S2.ticksAfterAutoReset=$(printf '%s' "$z" | c 'PERF,tick')"
  } >"$out/S2.summary"
}

# S3: dismiss at end, ensure no dangling done timers fire afterwards.
scenario_s3() {
  local out=$1
  launch_fresh
  start_log "$out/S3.log"
  mark S3_START
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 1
  sleep 62                      # timer completes, done phase begins
  adb shell input tap 540 1200  # dismiss
  mark S3_DISMISSED
  sleep 70                      # longer than doneSleep (60s)
  mark S3_END
  stop_log
  local after
  after=$(slice "$out/S3.log" S3_DISMISSED S3_END) || after=""
  echo "S3.doneTimerFiredAfterDismiss=$(printf '%s' "$after" | c 'PERF,doneTimerFired')" \
    >"$out/S3.summary"
}

# S4: activity recreation cycles -> onCreate count.
scenario_s4() {
  local out=$1 cycles=${2:-5}
  launch_fresh
  start_log "$out/S4.log"
  mark S4_START
  local i
  for ((i=0; i<cycles; i++)); do
    adb shell am force-stop "$PKG" >/dev/null 2>&1; sleep 1
    timeout 20 adb shell am start -n "$ACT" >/dev/null 2>&1 || true; sleep 2
  done
  mark S4_END
  stop_log
  echo "S4.onCreateCount=$(slice "$out/S4.log" S4_START S4_END | c 'PERF_K.*onCreate')" \
    >"$out/S4.summary"
}

# S5: wall-clock jump, foreground and background. Setting the clock needs
# `adb root`; on a Play-store image the calls silently fail and only the
# foreground/no-crash half is meaningful.
scenario_s5() {
  local out=$1 host_epoch
  host_epoch=$(date +%s)

  # Foreground: a jump must not crash or background the app.
  launch_fresh
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 2
  adb shell date -s "@$((host_epoch + 600))" >/dev/null 2>&1 || true
  sleep 3
  {
    echo "S5.foreground.appForeground=$(adb shell dumpsys window 2>/dev/null | grep -c "mCurrentFocus.*$PKG")"
    echo "S5.foreground.crash=$(adb shell dumpsys dropbox 2>/dev/null | grep -c "$PKG")"
  } >"$out/S5.summary"
  adb shell date -s "@$(date +%s)" >/dev/null 2>&1 || true

  # Background: a +40 min jump must not expire a running timer.
  launch_fresh
  adb shell input tap 540 960; sleep 2
  adb shell input keyevent KEYCODE_HOME; sleep 2
  adb shell date -s "@$((host_epoch + 2400))" >/dev/null 2>&1 || true
  sleep 5
  echo "S5.background.finishedNotifications=$(adb shell dumpsys notification --noredact 2>/dev/null | grep -c 'Timer finished')" >>"$out/S5.summary"
  adb shell date -s "@$(date +%s)" >/dev/null 2>&1 || true
  adb shell am start -n "$ACT" >/dev/null 2>&1; sleep 3
  adb shell screencap -p >"$out/S5.background.png" 2>/dev/null
  adb shell input tap 540 1200 >/dev/null 2>&1; sleep 1
}

# S6: forced doze, verify the end alarm still delivers.
scenario_s6() {
  local out=$1
  launch_fresh
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 2
  adb shell dumpsys deviceidle force-idle >/dev/null 2>&1 || true
  adb shell input keyevent KEYCODE_SLEEP >/dev/null 2>&1 || true
  log "S6 sleeping (65s) in doze..." >&2
  sleep 65
  local notified
  notified=$(adb shell dumpsys notification --noredact 2>/dev/null | grep -c "$PKG" || true)
  adb shell dumpsys deviceidle unforce >/dev/null 2>&1 || true
  adb shell input keyevent KEYCODE_WAKEUP >/dev/null 2>&1 || true
  {
    echo "S6.notificationEntries=$notified"
    echo "S6.dozeForced=yes"
  } >"$out/S6.summary"
}

# S7: wakeup/alarm counts. NOTE: batterystats is NOT CPU-idle-residency proof.
scenario_s7() {
  local out=$1
  local b a
  b=$(adb shell dumpsys batterystats --charged "$PKG" 2>/dev/null | grep -c -i "wakeup" || true)
  launch_fresh
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 30
  a=$(adb shell dumpsys batterystats --charged "$PKG" 2>/dev/null | grep -c -i "wakeup" || true)
  adb shell input tap 540 1200 >/dev/null 2>&1
  {
    echo "S7.wakeups.before=$b"
    echo "S7.wakeups.after=$a"
    echo "S7.note=batterystats only; use Perfetto for CPU idle residency"
  } >"$out/S7.summary"
}

# S8: observed display refresh mode (observational; no 1 Hz assertion, D9).
scenario_s8() {
  local out=$1
  launch_fresh
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 3
  {
    echo "S8.displayMode=$(adb shell dumpsys display 2>/dev/null | grep -m1 -oE 'fps=[0-9.]+' || echo unknown)"
    echo "S8.supportedModes=$(adb shell dumpsys display 2>/dev/null | grep -m1 -oE 'mSupportedModes=\[[^]]*\]' || echo unknown)"
  } >"$out/S8.summary"
  adb shell input tap 540 1200 >/dev/null 2>&1
}

# S9: reboot restore (best-effort; requires the boot receiver from Phase 1).
scenario_s9() {
  local out=$1
  launch_fresh
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 2
  log "rebooting device to test restore..." >&2
  adb reboot >/dev/null 2>&1
  adb wait-for-device
  local i
  for ((i=0;i<60;i++)); do
    [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break
    sleep 2
  done
  sleep 5
  timeout 20 adb shell am start -n "$ACT" >/dev/null 2>&1 || true; sleep 4
  adb shell screencap -p >"$out/S9.after-reboot.png" 2>/dev/null
  echo "S9.afterRebootScreenshot=$out/S9.after-reboot.png" >"$out/S9.summary"
}

# S10: legacy-pref migration (requires an older build to seed prefs).
scenario_s10() {
  local out=$1
  {
    echo "S10.legacyMigration=covered-by-test\/android_legacy_import"
    echo "S10.note=seeding legacy/* prefs requires an older APK; see test assertions"
  } >"$out/S10.summary"
}

# S11: stale alarm rejection after cancel.
scenario_s11() {
  local out=$1
  launch_fresh
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 2
  # Hold 800ms to cancel.
  adb shell input swipe 540 1200 540 1200 800; sleep 1
  sleep 70
  local entries
  entries=$(adb shell dumpsys notification --noredact 2>/dev/null | grep -c "Timer finished" || true)
  {
    echo "S11.staleAlarmsAfterCancel=$entries"
    echo "S11.expected=0"
  } >"$out/S11.summary"
}

# --- driver ------------------------------------------------------------------

calibrate() {
  need_adb
  launch_fresh
  adb shell screencap -p >/tmp/opencode/calibrate.idle.png
  log "idle screenshot -> /tmp/opencode/calibrate.idle.png"
  adb shell input tap "$DOT1_X" "$DOT1_Y"; sleep 1
  adb shell screencap -p >/tmp/opencode/calibrate.tap.png
  log "after tap($DOT1_X,$DOT1_Y) screenshot -> /tmp/opencode/calibrate.tap.png"
  log "verify the readout shows 01:00; adjust DOT1_X/DOT1_Y if not."
}

build_apk() {
  [ "${SKIP_BUILD:-0}" = 1 ] && { log "SKIP_BUILD=1, using installed app"; return; }
  log "building profile APK with PERF probes..."
  ( cd "$ROOT" && flutter build apk --profile --target-platform android-x64 \
      --dart-define=PERF=true ) || die "build failed"
}

install_apk() {
  [ "${SKIP_INSTALL:-0}" = 1 ] && { log "SKIP_INSTALL=1, using installed app"; return; }
  local apk="$ROOT/build/app/outputs/flutter-apk/app-profile.apk"
  [ -f "$apk" ] || die "missing $apk"
  log "installing $apk"
  adb install -r -t "$apk" >/dev/null || die "install failed"
}

compare() {
  local a=$1 b=$2
  [ -f "perf/$a/summary.txt" ] || die "missing perf/$a/summary.txt"
  [ -f "perf/$b/summary.txt" ] || die "missing perf/$b/summary.txt"
  join -t= -j1 \
    <(sort "perf/$a/summary.txt" | grep =) \
    <(sort "perf/$b/summary.txt" | grep =) \
    | awk -F'[=]' '{ if ($2 != $3) printf "%-42s %10s -> %-10s\n", $1, $2, $3 }'
}

main() {
  local phase=${1:-}
  case "$phase" in
    calibrate) need_adb; calibrate; return 0 ;;
    compare)   shift; compare "$@" ; return 0 ;;
    ""|help|-h|--help)
      sed -n '2,30p' "${BASH_SOURCE[0]}"; return 0 ;;
  esac

  need_adb
  local out="$ROOT/perf/$phase"
  mkdir -p "$out"
  build_apk
  install_apk

  log "phase=$phase -> $out"
  scenario_s1 "$out"; log "S1 done"
  scenario_s2 "$out"; log "S2 done"
  scenario_s3 "$out"; log "S3 done"
  scenario_s4 "$out" 5; log "S4 done"
  if [ "${SKIP_S5:-0}" = 1 ]; then
    echo "S5.skipped=requires adb root to set the wall clock" >"$out/S5.summary"
    log "S5 skipped (no root)"
  else
    scenario_s5 "$out"; log "S5 done"
  fi
  scenario_s6 "$out"; log "S6 done"
  scenario_s7 "$out"; log "S7 done"
  scenario_s8 "$out"; log "S8 done"
  if [ "${SKIP_LONG:-0}" != 1 ]; then
    scenario_s9 "$out";  log "S9 done"
    scenario_s10 "$out"; log "S10 done"
    scenario_s11 "$out"; log "S11 done"
  fi

  cat "$out"/S*.summary >"$out/summary.txt" 2>/dev/null
  {
    echo "phase=$phase"
    echo "device=$(adb shell getprop ro.product.model 2>/dev/null | tr -d '\r')"
    echo "sdk=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r')"
    echo "date=$(date -Iseconds)"
    echo "abi=$(adb shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r')"
    echo "build=profile --dart-define=PERF=true"
  } >"$out/env.txt"

  log "summary:"
  sed 's/^/  /' "$out/summary.txt"
}

LOGCAT_PID=
trap 'stop_log' EXIT
main "$@"
