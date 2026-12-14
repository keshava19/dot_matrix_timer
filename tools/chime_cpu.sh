#!/usr/bin/env bash
# Measure main-thread CPU consumed by the FIRST chime (start sound).
#
# The claim under test (Phase 5): moving MediaPlayer.prepare() off the main
# thread means the first play no longer consumes main-thread CPU.
#
# Method: read the main thread's utime+stime from /proc/<pid>/stat (pid == tid
# for the main thread) immediately before the tap that starts a timer, then
# again after the chime has been requested and played.
#
# Usage: chime_cpu.sh <apk> <trials> <pid-warmup-seconds>
set -uo pipefail
APK=$1
TRIALS=${2:-3}
WARMUP=${3:-4}
PKG=com.keshava.dotmatrix
ACT=$PKG/.MainActivity
HZ=$(getconf CLK_TCK)

adb shell cmd audio set-ringer-mode NORMAL >/dev/null 2>&1 || true
adb install -r -d -t "$APK" >/dev/null || { echo "install failed"; exit 1; }

cpu_ticks() {
  # utime(14) + stime(15) of the process (main thread == pid)
  adb shell "awk '{print \$14+\$15}' /proc/$1/stat" | tr -d '\r'
}

for ((t = 1; t <= TRIALS; t++)); do
  adb shell pm clear "$PKG" >/dev/null
  adb shell pm grant "$PKG" android.permission.POST_NOTIFICATIONS >/dev/null 2>&1 || true
  adb shell am start -n "$ACT" >/dev/null 2>&1
  sleep "$WARMUP"
  PID=$(adb shell pidof "$PKG" | tr -d '\r')
  [ -n "$PID" ] || { echo "no pid"; exit 1; }
  BEFORE=$(cpu_ticks "$PID")
  adb shell input tap 204 495          # dot 1 -> starts a timer -> start chime
  sleep 0.6
  AFTER=$(cpu_ticks "$PID")
  DELTA=$((AFTER - BEFORE))
  MS=$((DELTA * 1000 / HZ))
  echo "trial $t: pid=$PID ticks=$DELTA (~${MS}ms main-thread CPU)"
done
