# Fixing a hidden battery-drain bug on the Galaxy M12 (LineageOS 21)

**A tiny math mistake in the Linux kernel made a phone's clock run 18 minutes slow after it had slept for a while. Android then kept firing alarms that looked overdue, never let the CPU rest, and drained the battery. The fix is a few lines in one file.**

Device: Samsung Galaxy M12 (SM-M127G, Exynos 850) running an unofficial LineageOS 21 build.
Fix verified on one device. Back up your boot partition before trying anything here.

---

## The short version (no kernel knowledge needed)

Think of two clocks inside the phone:

- **Clock A** (the kernel's own clock) always tells the right time.
- **Clock B** (the one Android's alarm system reads) is a copy of Clock A, kept in a shared spot apps can read quickly.

To make that copy, the kernel does a multiplication. While the phone is awake that works fine. But every time the phone sleeps, the "time spent asleep" number grows, and once it passes about **18 minutes in total** the multiplication gets too big for the number it is stored in. It silently wraps around, like a car odometer rolling over to 000000.

Result: Clock B is now **exactly 18 minutes behind** Clock A, forever, until you reboot.

Why that hurts the battery: Android sets alarms like "wake me in 5 minutes" using Clock B, but the kernel checks them against Clock A. To the kernel, an alarm set for "5 minutes from Clock B's now" is already in the past, so it fires right away. Android sees that nothing is actually due yet, sets it again, and the loop repeats thousands of times per second. One CPU core runs at 100% even with the screen off, so the phone never really sleeps.

**The fix** stops the multiplication from overflowing by splitting the sleep time into whole seconds and leftover nanoseconds and only multiplying the small part.

| | Before the fix | After the fix |
|---|---|---|
| Gap between the two clocks | 0 s, then **1099.5 s** after ~18 min of sleep | **−0.1 s** after 6.5 days |
| Alarm thread | stuck at ~100% of one core | idle |
| CPU | one core busy non-stop, even with the screen off | awake only 2.9% of the time over 5.75 days |

## Is my phone affected?

Let the phone sleep for 20+ minutes in total, then run the checker from this repo:

```
adb push tools/clock-gap-check.sh /data/local/tmp/
adb shell sh /data/local/tmp/clock-gap-check.sh
```

- `gap: -0.0 s` and `RESULT: OK` means you are fine.
- `gap: 1099.5 s` and `RESULT: AFFECTED` means you have this bug. A reboot hides it for about 18 minutes of sleep, then it comes back.

Typical symptoms: heavy idle or overnight battery drain, the launcher or system showing as "running" for hours, and a restart helping only briefly.

## Is this a new discovery?

The bug itself is **not new**. It was found and fixed in mainline Linux in August 2019 (commit `b99328a60a48`, "timekeeping/vsyscall: Prevent math overflow in BOOTTIME update"). Other kernel trees, for example the Fairphone FP4's, already include that fix.

What was missing is that the Galaxy M12 kernel tree used by this ROM copied the code that *causes* the bug (the "generic `update_vsyscall()`" change) but never copied the fix. So it is rare, but anyone on this tree is hit, and as far as I could tell nobody had pinned it down for this device.

## What's in this repo

| File | What it is |
|---|---|
| [`patches/0001-timekeeping-vsyscall-Prevent-math-overflow-in-BOOTTI.patch`](patches/0001-timekeeping-vsyscall-Prevent-math-overflow-in-BOOTTI.patch) | The fix (one file, `kernel/time/vsyscall.c`) |
| [`tools/clock-gap-check.sh`](tools/clock-gap-check.sh) | Detector script, works from a normal `adb shell` |

---

## Technical details

### Affected software

| | |
|---|---|
| ROM | `lineage-21.0-20261012-UNOFFICIAL-m12` (LineageOS 21 / Android 14) |
| Kernel tree | `galaxym12development/android_kernel_samsung_exynos850`, branch `android-14.0`, Linux 4.19.148 |
| Cause in the tree | "timekeeping: Provide a generic update_vsyscall() implementation" was backported; "Prevent math overflow in BOOTTIME update" was not |

Any other kernel with the generic `update_vsyscall()` but without upstream `b99328a60a48` has the same problem. As far as I know, vanilla 4.19.y stable has no generic vDSO and is not affected.

### Root cause

`kernel/time/vsyscall.c` builds the vDSO base time for `CLOCK_BOOTTIME` like this:

```c
nsec += ((u64)(tk->wall_to_monotonic.tv_nsec +
               ktime_to_ns(tk->offs_boot)) << tk->tkr_mono.shift);
```

`offs_boot` is the total suspend time in nanoseconds. Shifting the whole value left by the clocksource shift overflows `u64` once it reaches `2^(64 - shift)` ns. With shift 24 that is `2^40 ns = 1099.511627776 s`, which matches the 1099.5 s gap I measured. After the overflow, `clock_gettime(CLOCK_BOOTTIME)` through the vDSO is behind the real boottime by a multiple of that amount. (I observed one wrap; further wraps would add more multiples, which is inferred from the arithmetic.)

Android's `SystemClock.elapsedRealtime()` (used by `AlarmManager`) reads `CLOCK_BOOTTIME` through the vDSO, while the kernel's hrtimers and timerfds use the correct boottime. `AlarmManager` arms its non-wakeup `ELAPSED_REALTIME` timerfd for a time that is in the future by its own clock but already past for the kernel. The timerfd fires at once, nothing is due, it re-arms, and this repeats about 15,000 times per second.

### The fix

The patch splits the offset into seconds and nanoseconds so only the sub-second part is shifted. It is a simplified equivalent of the upstream fix. If your tree can take it, prefer cherry-picking upstream commit [`b99328a60a48`](https://git.kernel.org/pub/scm/linux/kernel/git/torvalds/linux.git/commit/?id=b99328a60a482108f5195b4d611f90992ca016ba), which stores the offset as a `timespec64` instead of converting on every update. The patch here does a 64-bit division per vDSO update, which is fine on arm64.

The patch is GPL-2.0-only like the rest of the kernel.

### Evidence

Before the fix (logged every 30 s on the phone, `gap = /proc/uptime − nowELAPSED`):

```
18:19:35 up=1098.87 gap=-0.0   susp=20
18:28:26 up=1630.74 gap=1099.5 susp=22
```

When the gap appeared, total suspended time was about 1125 s (boottime 1630.7 s minus monotonic 505.2 s), just past the 1099.5 s threshold. The gap then stayed at 1099.5 s for hours, including through a framework restart, and only a reboot cleared it.

After the fix, six days later:

```
uptime            6.47 days
suspended time    6.26 days
suspend successes 4665
clock gap         -0.1 s
```

Over those 5.75 days on battery the phone went from 100% to 25% with about 41 minutes of screen time. Some idle drain remains while the phone is suspended (roughly 20-30 mA); that is a separate question from this bug and I have not found its cause.

### Building and flashing (what worked for me)

Everything here is specific to this device and ROM. You need an unlocked bootloader, Odin, and a backup of your boot partition. A wrong boot image can bootloop the phone.

1. **Back up first.** With root adb: `dd if=/dev/block/by-name/boot of=/data/local/tmp/boot_backup.img`, then pull it and keep an Odin-flashable copy.
2. Apply the patch and build with the ROM's toolchain: LineageOS prebuilt clang `r416183b` plus the aarch64/arm 4.9 GCC prebuilts, config `m12_defconfig`.
   - Set `PLATFORM_VERSION=14`, otherwise the Mali Kconfig fails with syntax errors.
   - Pass `CROSS_COMPILE_COMPAT=arm-linux-androideabi-`, otherwise `CONFIG_COMPAT_VDSO` is silently dropped.
   - The build host needs `flex`, `cpio` and `libssl-dev`.
   - Compare against the running kernel's `/proc/config.gz` with `scripts/diffconfig`. After the two fixes above my config matched.
3. Unpack your existing `boot.img` with `unpack_bootimg.py` and repack with `mkbootimg.py` using the printed arguments, replacing only the kernel with `arch/arm64/boot/Image`. The result must fit the partition (mine did: 39 MB against a 46 MB partition).
4. Flash through Odin (AP slot), or write it with `dd` and read it back to verify the checksum.

Updating the ROM overwrites the kernel and brings the bug back unless the new kernel includes the fix.

---

Written up by [@divya-abhishek](https://github.com/divya-abhishek). Credit for the upstream fix goes to Thomas Gleixner, who also credits Chris Clayton for the report and Vincenzo Frascino for testing.
