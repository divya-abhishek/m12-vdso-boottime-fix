#!/system/bin/sh
# clock-gap-check.sh - detect the vDSO CLOCK_BOOTTIME overflow bug.
#
# Compares the kernel's real boottime (/proc/uptime) with the boottime that
# Android's AlarmManager sees (SystemClock.elapsedRealtime, which reads
# CLOCK_BOOTTIME through the vDSO).  On a healthy kernel the two agree within
# a fraction of a second.  On an affected kernel the Java clock falls behind by
# a multiple of 2^40 ns (~1099.5 s) once total suspend time passes ~18 minutes.
#
# Usage (phone must have suspended for at least ~20 minutes in total first):
#   adb push clock-gap-check.sh /data/local/tmp/ && adb shell sh /data/local/tmp/clock-gap-check.sh
#
# Works from a plain adb shell (no root needed).

UP=$(awk '{print $1}' /proc/uptime)
JE=$(dumpsys alarm 2>/dev/null | grep -m1 -o "nowELAPSED=[0-9]*" | cut -d= -f2)

if [ -z "$JE" ]; then
  echo "could not read nowELAPSED from 'dumpsys alarm'"
  exit 2
fi

GAP=$(awk -v u="$UP" -v j="$JE" 'BEGIN { printf "%.1f", u - j / 1000 }')
echo "kernel boottime : ${UP} s"
echo "java elapsed    : $(awk -v j="$JE" 'BEGIN { printf "%.1f", j / 1000 }') s"
echo "gap             : ${GAP} s"

if awk -v g="$GAP" 'BEGIN { exit !(g > 2 || g < -2) }'; then
  echo "RESULT: AFFECTED - Java clock is out of sync with the kernel."
  echo "        (a reboot clears it temporarily; the gap returns after ~18 min of suspend)"
  exit 1
fi
echo "RESULT: OK - clocks agree."
exit 0
