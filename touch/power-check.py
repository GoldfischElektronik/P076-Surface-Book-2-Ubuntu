#!/usr/bin/env python3
"""Shows how well the PC sleeps and idles. Needs no root and changes nothing.

Run it before and after a sleep: the second run reports what happened in between.
"""
import glob, json, os, re, sys, time

STATE = os.path.expanduser("~/.local/state/touch-power.json")
CLIENT = "3e8d0870-271a-4208-8eb5-9acb9402ae04"  # the touch controller, as a client of mei_me
IDLE_SECONDS = 10


def read(path, default="0"):
    try:
        with open(path) as f:
            return f.read().strip()
    except OSError:
        return default


def find_touch():
    """PCI address of the touch controller, for example 0000:00:16.4. It differs between models."""
    for link in glob.glob(f"/sys/bus/mei/devices/*-{CLIENT}"):
        address = os.path.basename(os.path.dirname(os.path.realpath(link)))
        if os.path.exists(f"/sys/bus/pci/devices/{address}"):
            return address
    sys.exit("STOP: no touch controller found on this PC")


def snapshot():
    boot = time.clock_gettime(time.CLOCK_BOOTTIME)
    stats = "/sys/power/suspend_stats/"
    return {
        "boot_id": read("/proc/sys/kernel/random/boot_id"),
        "time": boot,
        "asleep": boot - time.clock_gettime(time.CLOCK_MONOTONIC),
        "deep": int(read(stats + "total_hw_sleep")) / 1e6,
        "sleeps": int(read(stats + "success")),
        "failed": int(read(stats + "fail")),
        "wh": sum(int(read(p)) for p in glob.glob("/sys/class/power_supply/BAT*/energy_now")) / 1e6,
    }


def interrupts():
    for line in read("/proc/interrupts").splitlines():
        if TOUCH in line:
            return sum(int(n) for n in re.findall(r"\s(\d+)(?=\s)", line.split("IR-PCI")[0] + " "))
    return 0


def iptsd_ticks():
    total = 0
    for p in glob.glob("/proc/[0-9]*/comm"):
        if read(p, "") == "iptsd":
            f = read(p.replace("comm", "stat")).rsplit(")", 1)[-1].split()
            total += int(f[11]) + int(f[12])
    return total


TOUCH = find_touch()
charger = any(read(p) == "1" for p in glob.glob("/sys/class/power_supply/ADP*/online"))
now = snapshot()
try:
    with open(STATE) as f:
        old = json.load(f)
except (OSError, ValueError):
    old = None

print("Touch driver:", "loaded" if os.path.isdir("/sys/module/ipts") else "not loaded")

if not old or old["boot_id"] != now["boot_id"]:
    print("Sleep:        first check since startup. Let the PC sleep, then run this again.")
else:
    d = {k: now[k] - old[k] for k in now if k != "boot_id"}
    if d["failed"]:
        print(f"Sleep:        NOT OK, {d['failed']} failed attempt(s) to sleep")
    if d["asleep"] < 60:
        print(f"Sleep:        {abs(d['asleep']):.0f} s asleep since the last check, too short to judge")
    else:
        share = min(100, 100 * d["deep"] / d["asleep"])
        verdict = "OK" if share >= 90 else "NOT OK, the battery will drain"
        print(f"Sleep:        {verdict}. Asleep {d['asleep'] / 60:.1f} min, {share:.0f} % of it in the deepest state")
        used = -d["wh"]
        if charger or used < 0:
            print("Battery:      charger was connected, no result")
        else:
            print(f"Battery:      {used:.2f} Wh used in {d['time'] / 60:.0f} min, including the time awake")

print(f"Idle:         measuring {IDLE_SECONDS} s, do not touch the screen ...")
irq, ticks, awake = interrupts(), iptsd_ticks(), 0
for _ in range(IDLE_SECONDS * 4):
    time.sleep(0.25)
    awake += read(f"/sys/bus/pci/devices/{TOUCH}/power/runtime_status") != "suspended"
irq, ticks = interrupts() - irq, iptsd_ticks() - ticks
busy = 100 * awake / (IDLE_SECONDS * 4)
cpu = 100 * ticks / os.sysconf("SC_CLK_TCK") / IDLE_SECONDS
print(f"              {'OK' if busy <= 10 and cpu < 2 else 'NOT OK'}. Touch controller powered {busy:.0f} % of the time, "
      f"{irq} interrupts, iptsd {cpu:.1f} % CPU")

os.makedirs(os.path.dirname(STATE), exist_ok=True)
with open(STATE, "w") as f:
    json.dump(snapshot(), f)
