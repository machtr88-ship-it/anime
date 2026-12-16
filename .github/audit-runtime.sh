#!/usr/bin/env bash
# Runs inside the emulator. Installs the APK, launches it, stresses it with random input, and reports crashes / ANRs / slow start.
FLAVOR="$1"
OUT=runtime-summary.txt; : > $OUT
APK=$(grep -i "$(echo $FLAVOR | tr A-Z a-z)" apks.txt | head -1)
echo "APK: $APK" | tee -a $OUT
adb install -r -g "$APK" 2>&1 | tee -a $OUT
PKG=$(adb shell pm list packages -3 | head -1 | cut -d: -f2 | tr -d '\r')
echo "Package: $PKG" | tee -a $OUT
adb logcat -c
# 1) cold start time, 3 times
for i in 1 2 3; do
  adb shell am force-stop $PKG; sleep 2
  adb shell am start -W -n "$(adb shell cmd package resolve-activity --brief $PKG | tail -1 | tr -d '\r')" | grep -E "TotalTime|WaitTime|Status" | tr '\n' ' ' | tee -a $OUT; echo | tee -a $OUT
  sleep 4
done
adb exec-out screencap -p > screen-start.png
# 2) monkey stress: 3 rounds with different seeds, 2500 events each, keeps going after crashes so ALL crashes are listed
for seed in 11 222 3333; do
  echo "--- monkey seed $seed" | tee -a $OUT
  adb shell monkey -p $PKG -s $seed --throttle 120 --ignore-crashes --ignore-timeouts --ignore-security-exceptions \
     --pct-syskeys 0 --pct-appswitch 2 --pct-motion 25 --pct-touch 55 --pct-nav 3 --pct-majornav 10 -v 2500 2>&1 | grep -E "CRASH|ANR|Events injected|Long Msg|Exception|// Allowing" | head -40 | tee -a $OUT
  adb exec-out screencap -p > screen-$seed.png
  adb logcat -d > logcat-$seed.txt
done
# 3) rotation + background/foreground + low-memory
adb shell settings put system accelerometer_rotation 0
for r in 1 0 1 0; do adb shell settings put system user_rotation $r; sleep 2; done
adb shell input keyevent KEYCODE_HOME; sleep 2
adb shell am send-trim-memory $PKG RUNNING_CRITICAL
adb shell monkey -p $PKG 1 >/dev/null 2>&1; sleep 4
adb logcat -d > logcat-final.txt
# 4) harvest
{
  echo; echo "===== FATAL EXCEPTIONS (unique) ====="
  grep -h -A12 "FATAL EXCEPTION" logcat-*.txt | grep -E "FATAL|Exception|Error|at com\.animeplayer" | sort | uniq -c | sort -rn | head -40
  echo; echo "===== ANR ====="
  grep -h -E "ANR in|Input dispatching timed out" logcat-*.txt | sort -u | head -10
  echo; echo "===== StrictMode / skipped frames ====="
  grep -h -E "StrictMode|Skipped [0-9]+ frames" logcat-*.txt | sort | uniq -c | sort -rn | head -10
  echo; echo "===== app errors (E/ from the app, top) ====="
  grep -h -E " E .*(AnimePlayer|animeplayer|awystudio)" logcat-*.txt | cut -c1-200 | sort | uniq -c | sort -rn | head -20
} | tee -a $OUT
