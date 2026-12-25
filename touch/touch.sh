#!/bin/bash
# Touchscreen on the Surface Book 2, without opening memory access for any device.
#   sudo ./touch.sh try      load it until the next restart, installs nothing
#   sudo ./touch.sh stop     end the try
#   sudo ./touch.sh install  make it permanent
#   sudo ./touch.sh remove   undo install
#   ./touch.sh power         check sleep and idle, run it before and after a sleep
set -u
HERE="$(dirname "$(realpath "$0")")"
PCI=/sys/bus/pci/devices/0000:00:16.4
CLIENT=3e8d0870-271a-4208-8eb5-9acb9402ae04
MOK=/var/lib/shim-signed/mok
W=/var/lib/touch-try
HOOKS="/etc/kernel/postinst.d/zz-build-ipts /etc/kernel/header_postinst.d/zz-build-ipts"

die() { echo "STOP: $*" >&2; exit 1; }
loaded() { [ -d /sys/module/ipts ]; }

# The gate: only run while the memory protection (IOMMU) is fully on for the touch controller.
# This script never changes that protection, for touch or for any other device.
gate() {
  [ -e "$PCI" ] || die "touch controller 00:16.4 not found"
  local t; t=$(cat "$PCI/iommu_group/type" 2>/dev/null)
  case "$t" in
    DMA|DMA-FQ) ;;
    *) die "memory protection for touch is '${t:-off}', expected DMA or DMA-FQ. Nothing was loaded." ;;
  esac
  if grep -qE '(^| )(iommu=[^ ]*(pt|off)|iommu\.passthrough=(1|on|y|Y)|intel_iommu=[^ ]*off)' /proc/cmdline; then
    die "a boot setting relaxes the memory protection for all devices. Nothing was loaded."
  fi
}

# Attempts of the touch controller that the memory protection has blocked since $1
blocked() { journalctl -k -b --since "@$1" --no-pager 2>/dev/null | grep -E 'DMAR:.*00:16\.4.*fault'; }

touch_node() {
  local h
  for h in /sys/class/hidraw/*; do
    case "$(readlink -f "$h")" in *"$CLIENT"*) echo "/dev/${h##*/}"; return 0 ;; esac
  done
  return 1
}

wait_node() { local i; for i in $(seq 20); do touch_node && return 0; sleep 0.5; done; return 1; }

stop_try() {
  systemctl stop touch-try.service 'iptsd@*.service' 2>/dev/null
  if loaded; then rmmod ipts || die "driver did not unload. Please restart the PC."; fi
  rm -rf "$W"
}

do_try() {
  gate
  [ -e /usr/local/src/ipts ] && die "already installed, nothing to try"
  local t0 ko node args=() line faults
  t0=$(date +%s)
  ko="$HERE/ipts-$(uname -r).ko"
  [ -e "$ko" ] || die "no test driver for kernel $(uname -r)"
  systemctl stop touch-try.service 2>/dev/null
  rm -rf "$W"
  install -d -m 755 "$W"
  if ! loaded; then
    install -m 644 "$ko" "$W/ipts.ko"
    kmodsign sha512 "$MOK/MOK.priv" "$MOK/MOK.der" "$W/ipts.ko" ||
      { stop_try; die "signing failed"; }
    insmod "$W/ipts.ko" || { stop_try; die "the kernel refused the driver"; }
  fi
  if ! node=$(wait_node); then
    echo "The driver loaded, but no touch device appeared. Kernel messages:"
    journalctl -k -b --since "@$t0" --no-pager | grep -E 'ipts|DMAR|mei' | tail -n 15
    stop_try; die "touch did not start. Driver unloaded again."
  fi

  dpkg-deb -x "$HERE/iptsd_3.1.2-1_amd64.deb" "$W/pkg" ||
    { stop_try; die "could not unpack iptsd"; }
  while IFS= read -r line; do
    case "$line" in \#*|\[*|"") continue ;; esac
    args+=(-p "${line//\/%I/$node}")
  done < "$HERE/iptsd-lockdown.conf"
  systemd-run --quiet --collect --unit=touch-try "${args[@]}" \
    -E IPTSD_CONFIG_FILE="$W/pkg/usr/share/iptsd/surface-book-2-13.conf" "$W/pkg/usr/bin/iptsd" "$node" ||
    echo "iptsd did not start"
  sleep 4
  echo ">>> Now touch the screen with several fingers for 10 seconds."
  sleep 10

  echo "--- kernel";  journalctl -k -b --since "@$t0" --no-pager -o cat | grep -E 'ipts|DMAR' | tail -n 12
  echo "--- iptsd";   journalctl -u touch-try -b --since "@$t0" --no-pager -o cat | tail -n 8
  echo "---"
  faults=$(blocked "$t0" | wc -l)
  if [ "$faults" != 0 ]; then
    stop_try
    die "the memory protection blocked the touch controller $faults time(s).
      The driver is unloaded again and nothing was opened. Keep the output above, we discuss it first."
  fi
  systemctl is-active --quiet touch-try || { stop_try; die "iptsd stopped, see the messages above. Everything is unloaded again."; }
  echo "Running on $node, nothing was blocked, memory protection still $(cat "$PCI/iommu_group/type")."
  echo "After a sleep only one finger works until you run 'try' again. That is expected here."
  echo "End with: sudo ./touch.sh stop   (after a restart the driver is off as well)"
}

do_install() {
  gate
  [ -r "$MOK/MOK.priv" ] || die "signing key missing"
  echo "db14a8b02103597b92700eebd48d99efea10046a3fe317e141ca124fe405db31  $HERE/iptsd_3.1.2-1_amd64.deb" |
    sha256sum --check --quiet || die "the iptsd package was changed"
  stop_try
  local t0; t0=$(date +%s)
  apt-get install -y gcc make || die "could not install gcc and make"
  install -d /usr/local/src/ipts /etc/kernel/header_postinst.d /etc/systemd/system/iptsd@.service.d
  install -m 644 "$HERE"/driver/* /usr/local/src/ipts/
  local h; for h in $HOOKS; do install -m 755 "$HERE/zz-build-ipts" "$h"; done
  install -m 644 "$HERE/iptsd-lockdown.conf" /etc/systemd/system/iptsd@.service.d/lockdown.conf
  rm -f /lib/modules/*/updates/ipts.ko
  local k; for k in /lib/modules/*/build; do
    k=${k#/lib/modules/}; /etc/kernel/postinst.d/zz-build-ipts "${k%/build}"
  done
  [ -e "/lib/modules/$(uname -r)/updates/ipts.ko" ] || die "driver was not built. Undo with: sudo ./touch.sh remove"
  local p; p=$(mktemp -d); chmod 755 "$p"; install -m 644 "$HERE/iptsd_3.1.2-1_amd64.deb" "$p/iptsd.deb"
  apt-get install -y "$p/iptsd.deb"; local r=$?; rm -rf "$p"
  [ $r = 0 ] || die "iptsd was not installed. Undo with: sudo ./touch.sh remove"
  systemctl daemon-reload; udevadm control --reload
  modprobe ipts || die "driver did not load. Undo with: sudo ./touch.sh remove"
  wait_node > /dev/null || die "no touch device appeared. Undo with: sudo ./touch.sh remove"
  sleep 4
  systemctl --no-pager --lines=5 status 'iptsd@*'
  blocked "$t0" | grep . && die "the memory protection blocked the touch controller. Undo with: sudo ./touch.sh remove"
  echo "Installed. Undo with: sudo ./touch.sh remove"
}

do_remove() {
  stop_try
  dpkg -s iptsd > /dev/null 2>&1 && apt-get purge -y iptsd
  local m
  # shellcheck disable=SC2086
  rm -f $HOOKS
  rm -rf /usr/local/src/ipts /etc/systemd/system/iptsd@.service.d
  for m in /lib/modules/*/updates/ipts.ko; do
    [ -e "$m" ] || continue
    rm -f "$m"; m=${m#/lib/modules/}; depmod "${m%%/*}"
  done
  systemctl daemon-reload; udevadm control --reload
  echo "Removed. gcc and make stay installed; remove them with: sudo apt autoremove --purge gcc make"
}

case "${1:-}" in
  power) exec python3 "$HERE/power-check.py" ;;
  try|stop|install|remove) [ "$(id -u)" = 0 ] || die "please run: sudo ./touch.sh $1" ;;
  *) sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 1 ;;
esac
case "$1" in
  try) do_try ;;
  stop)
    echo "Blocked memory accesses by touch since startup: $(blocked 0 | wc -l)"
    stop_try; echo "Stopped. Touch is off again." ;;
  install) do_install ;;
  remove) do_remove ;;
esac
