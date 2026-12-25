#!/bin/bash
# Touchscreen on the Surface Book 2, without opening memory access for any device. (P076)
#   sudo ./touch.sh try      load it until the next restart, installs nothing
#   sudo ./touch.sh stop     end the try
#   sudo ./touch.sh install  make it permanent
#   sudo ./touch.sh remove   undo install
#   ./touch.sh power         check sleep and idle, run it before and after a sleep
set -u
HERE="$(dirname "$(realpath "$0")")"
K="$(uname -r)"
CLIENT=3e8d0870-271a-4208-8eb5-9acb9402ae04
MOK=/var/lib/shim-signed/mok
W=/var/lib/touch-try                # files of 'try', deleted by 'stop'
STATE=/var/lib/ipts-touch           # remembers what 'install' added
SRC=/usr/local/src/ipts
LOCKDOWN=/etc/systemd/system/iptsd@.service.d/lockdown.conf
HOOKS="/etc/kernel/postinst.d/zz-build-ipts /etc/kernel/header_postinst.d/zz-build-ipts"
DEB=iptsd_3.1.2-1_amd64.deb
DEB_VERSION=3.1.2-1
DEB_URL=https://github.com/linux-surface/iptsd/releases/download/v3.1.2/$DEB
DEB_SHA256=db14a8b02103597b92700eebd48d99efea10046a3fe317e141ca124fe405db31
PCI=                                # set by find_touch
TMP=

die() { echo "STOP: $*" >&2; exit 1; }
loaded() { [ -d /sys/module/ipts ]; }
trap '[ -z "$TMP" ] || rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------- checks, they change nothing

# Finds the PCI device behind the touch controller. Its address differs between models.
find_touch() {
  local d p
  for d in /sys/bus/mei/devices/*-"$CLIENT"; do
    [ -e "$d" ] || continue
    p=$(dirname "$(readlink -f "$d")")
    [[ "${p##*/}" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]] && { PCI=$p; return 0; }
  done
  return 1
}

need_touch() {
  find_touch && return
  local d
  for d in /sys/bus/pci/devices/*; do
    case "$(cat "$d/vendor" "$d/device" 2>/dev/null | tr '\n' ' ')" in
      "0x8086 0x9d3e ") die "the touch controller ${d##*/} is there, but the kernel driver mei_me does not offer it. Nothing was changed." ;;
      "0x8086 0x34e4 ") die "this touch controller (8086:34e4) is not supported by Ubuntu's kernel. Nothing was changed." ;;
    esac
  done
  die "no supported touch controller found on this PC. Nothing was changed."
}

# The gate: only run while the memory protection (IOMMU) is fully on for the touch controller.
# This script never changes that protection, for touch or for any other device.
gate() {
  need_touch
  local t; t=$(cat "$PCI/iommu_group/type" 2>/dev/null)
  case "$t" in
    DMA|DMA-FQ) ;;
    *) die "memory protection for touch is '${t:-off}', expected DMA or DMA-FQ. Nothing was loaded." ;;
  esac
  if grep -qE '(^| )(iommu=[^ ]*(pt|off)|iommu\.passthrough=(1|on|y|Y)|intel_iommu=[^ ]*off)' /proc/cmdline; then
    die "a boot setting relaxes the memory protection for all devices. Nothing was loaded."
  fi
  [ -n "$(journalctl -k -b -n 1 -q --no-pager 2>/dev/null)" ] ||
    die "the kernel log cannot be read, so a blocked access would go unnoticed. Nothing was loaded."
}

# True if 'install' of this script was run here, also with the first version, which kept no STATE
installed() { [ -d "$STATE" ] || grep -qs 'our-changes\.patch' "$SRC/main.c"; }
our_lockdown() { head -n 1 "$LOCKDOWN" 2>/dev/null | grep -qF "# Installed as $LOCKDOWN"; }
iptsd_version() { dpkg-query -W -f '${db:Status-Status} ${Version}' iptsd 2>/dev/null | sed -n 's/^installed //p'; }

# Everything the driver needs. Each problem gives one sentence that says what to do.
requirements() {
  local c m missing=() foreign
  command -v dpkg-deb apt-get > /dev/null || die "this script needs Ubuntu or Debian."
  [ "$(dpkg --print-architecture)" = amd64 ] || die "this script needs a 64-bit PC (amd64)."
  [ "$(printf '%s\n' 6.12 "$K" | sort -V | head -n 1)" = 6.12 ] ||
    die "kernel $K is too old. Install a kernel 6.12 or newer."
  case "$K" in *surface*) die "a linux-surface kernel is running. It has its own touch driver, use that one." ;; esac

  foreign=$(find "/lib/modules/$K" -name 'ipts.ko*' ! -path "/lib/modules/$K/updates/ipts.ko" 2>/dev/null | head -n 1)
  [ -z "$foreign" ] && foreign=$(grep -s '/ipts\.ko' "/lib/modules/$K/modules.builtin")
  if [ -z "$foreign" ] && ! installed; then
    for m in /lib/modules/*/updates/ipts.ko "$SRC"; do [ -e "$m" ] && foreign=$m; done
    [ -z "$foreign" ] && loaded && [ ! -d "$W" ] && foreign="already loaded"
  fi
  [ -z "$foreign" ] || die "there is another ipts touch driver on this PC ($foreign). Remove that one first."

  for c in gcc:gcc make:make strip:binutils kmodsign:sbsigntool mokutil:mokutil; do
    command -v "${c%:*}" > /dev/null || missing+=("${c#*:}")
  done
  [ -e "/lib/modules/$K/build/Module.symvers" ] || missing+=("linux-headers-$K")
  [ ${#missing[@]} = 0 ] || die "packages are missing. Run: sudo apt install ${missing[*]}"

  [ -r "$MOK/MOK.priv" ] && [ -r "$MOK/MOK.der" ] ||
    die "there is no signing key yet. See 'Create a signing key' in the README."
  if ! LC_ALL=C mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot disabled'; then
    LC_ALL=C mokutil --test-key "$MOK/MOK.der" 2>/dev/null | grep -q 'is already enrolled' ||
      die "this PC does not trust the signing key yet. See 'Create a signing key' in the README."
  fi
}

# Puts a checked copy of the iptsd package into a folder that only root can change
get_iptsd() {
  TMP=$(mktemp -d) || die "cannot create a temporary folder"
  if [ -e "$HERE/$DEB" ]; then
    cp "$HERE/$DEB" "$TMP/$DEB" || die "cannot read $HERE/$DEB"
  else
    echo "Downloading $DEB_URL"
    if command -v wget > /dev/null; then wget -q -O "$TMP/$DEB" "$DEB_URL"
    else curl -fsSL -o "$TMP/$DEB" "$DEB_URL"; fi || die "the download of iptsd failed. Nothing was changed."
  fi
  echo "$DEB_SHA256  $TMP/$DEB" | sha256sum --check --status ||
    die "the iptsd package does not have the expected checksum. Nothing was changed."
}

# ---------------------------------------------------------------- helpers

# Attempts of the touch controller that the memory protection has blocked since $1
blocked() {
  local a=${PCI##*/}; a=${a#*:}
  journalctl -k -b --since "@$1" --no-pager 2>/dev/null | grep -E "DMAR:.*${a//./\\.}.*fault"
}

touch_node() {
  local h
  for h in /sys/class/hidraw/*; do
    case "$(readlink -f "$h")" in *"$CLIENT"*) echo "/dev/${h##*/}"; return 0 ;; esac
  done
  return 1
}

wait_node() { local i; for i in $(seq 20); do touch_node && return 0; sleep 0.5; done; return 1; }

# Vendor and product of the touch device $1, for example 045E:0021
touch_id() {
  sed -n 's/^HID_ID=[0-9A-F]*:0*\([0-9A-F]\{4\}\):0*\([0-9A-F]\{4\}\)$/\1:\2/p' \
    "/sys/class/hidraw/${1##*/}/device/uevent"
}

# The iptsd preset in folder $1 for the device ID $2
preset() {
  local f
  for f in "$1"/*.conf; do
    grep -qiE "^Vendor *= *0x${2%:*} *\$" "$f" && grep -qiE "^Product *= *0x${2#*:} *\$" "$f" && { echo "$f"; return 0; }
  done
  return 1
}

stop_try() {
  systemctl stop touch-try.service 'iptsd@*.service' 2>/dev/null
  if loaded; then rmmod ipts || die "driver did not unload. Please restart the PC."; fi
  rm -rf "$W"
}

# ---------------------------------------------------------------- commands

do_try() {
  gate
  installed && die "already installed, nothing to try"
  requirements
  [ -z "$(iptsd_version)" ] || die "iptsd is already installed and would start twice. Use 'install' instead of 'try'."
  get_iptsd
  local t0 node id conf d args=() line faults
  t0=$(date +%s)
  systemctl stop touch-try.service 2>/dev/null
  rm -rf "$W"
  install -d -m 755 "$W"
  if ! loaded; then
    echo "Building the driver for $K ..."
    IPTS_ROOT="$W/mods" IPTS_SRC="$HERE/driver" "$HERE/zz-build-ipts" "$K"
    # The build script always reports success, so look for the result.
    [ -e "$W/mods/$K/updates/ipts.ko" ] || { stop_try; die "the driver was not built, see the messages above."; }
    for d in $(modinfo -F depends "$W/mods/$K/updates/ipts.ko" | tr ',' ' '); do modprobe "$d"; done
    insmod "$W/mods/$K/updates/ipts.ko" || { stop_try; die "the kernel refused the driver"; }
  fi
  if ! node=$(wait_node); then
    echo "The driver loaded, but no touch device appeared. Kernel messages:"
    journalctl -k -b --since "@$t0" --no-pager -o cat | grep -E 'ipts|DMAR|mei' | tail -n 15
    stop_try; die "touch did not start. Driver unloaded again."
  fi

  dpkg-deb -x "$TMP/$DEB" "$W/pkg" ||
    { stop_try; die "could not unpack iptsd"; }
  id=$(touch_id "$node")
  conf=$(preset "$W/pkg/usr/share/iptsd" "$id") ||
    { stop_try; die "iptsd has no settings for this touch device (${id:-unknown ID}). Driver unloaded again."; }
  echo "Touch device $id, settings $(basename "$conf" .conf)"
  while IFS= read -r line; do
    case "$line" in \#*|\[*|"") continue ;; esac
    args+=(-p "${line//\/%I/$node}")
  done < "$HERE/iptsd-lockdown.conf"
  systemd-run --quiet --collect --unit=touch-try "${args[@]}" \
    -E IPTSD_CONFIG_FILE="$conf" "$W/pkg/usr/bin/iptsd" "$node" ||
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
      The driver is unloaded again. Please report the output above, and do not work around it."
  fi
  systemctl is-active --quiet touch-try || { stop_try; die "iptsd stopped, see the messages above. Everything is unloaded again."; }
  echo "Running on $node, nothing was blocked, memory protection still $(cat "$PCI/iommu_group/type")."
  echo "After a sleep only one finger works until you run 'try' again. That is expected here."
  echo "End with: sudo ./touch.sh stop   (after a restart the driver is off as well)"
}

do_install() {
  gate
  requirements
  local t0 have h k node id
  have=$(iptsd_version)
  [ -z "$have" ] || [ "$have" = "$DEB_VERSION" ] ||
    die "iptsd $have is already installed, but this needs $DEB_VERSION. Remove it first: sudo apt remove iptsd"
  [ ! -e "$LOCKDOWN" ] || our_lockdown || die "$LOCKDOWN already exists and is not from this script."
  get_iptsd
  stop_try
  t0=$(date +%s)
  # From here on 'remove' can undo everything, also after an error.
  # The first version kept no STATE, but it always installed iptsd itself.
  if [ -z "$have" ] || { [ ! -d "$STATE" ] && installed; }; then h=iptsd-added; else h=; fi
  install -d "$STATE"; [ -z "$h" ] || touch "$STATE/$h"
  install -d "$SRC" /etc/kernel/header_postinst.d "$(dirname "$LOCKDOWN")"
  install -m 644 "$HERE"/driver/* "$SRC/"
  for h in $HOOKS; do install -m 755 "$HERE/zz-build-ipts" "$h"; done
  install -m 644 "$HERE/iptsd-lockdown.conf" "$LOCKDOWN"
  rm -f /lib/modules/*/updates/ipts.ko
  for k in /lib/modules/*/build; do
    k=${k#/lib/modules/}; /etc/kernel/postinst.d/zz-build-ipts "${k%/build}"
  done
  [ -e "/lib/modules/$K/updates/ipts.ko" ] || die "driver was not built. Undo with: sudo ./touch.sh remove"
  if [ -z "$have" ]; then
    chmod 755 "$TMP"; chmod 644 "$TMP/$DEB"       # apt reads the package as its own user
    apt-get install -y "$TMP/$DEB" || die "iptsd was not installed. Undo with: sudo ./touch.sh remove"
  fi
  systemctl daemon-reload; udevadm control --reload
  modprobe ipts || die "driver did not load. Undo with: sudo ./touch.sh remove"
  node=$(wait_node) || die "no touch device appeared. Undo with: sudo ./touch.sh remove"
  sleep 4
  systemctl --no-pager --lines=5 status 'iptsd@*'
  if blocked "$t0" | grep .; then
    do_remove
    die "the memory protection blocked the touch controller, so everything was removed again.
      Please report the lines above, and do not work around it."
  fi
  id=$(touch_id "$node")
  preset /usr/share/iptsd "$id" > /dev/null ||
    echo "Note: iptsd has no settings for this touch device (${id:-unknown ID}), so touch may not work."
  echo "Installed. Undo with: sudo ./touch.sh remove"
}

do_remove() {
  installed || die "not installed, nothing to remove"
  stop_try
  if [ -e "$STATE/iptsd-added" ]; then
    [ -z "$(iptsd_version)" ] || apt-get purge -y iptsd
  elif [ -n "$(iptsd_version)" ]; then
    echo "iptsd stays installed. To remove it as well: sudo apt purge iptsd"
  fi
  # shellcheck disable=SC2086
  rm -f $HOOKS
  if our_lockdown; then rm -f "$LOCKDOWN"; fi
  rmdir --ignore-fail-on-non-empty "$(dirname "$LOCKDOWN")" 2>/dev/null
  rm -rf "$SRC" "$STATE"
  local m
  for m in /lib/modules/*/updates/ipts.ko; do
    [ -e "$m" ] || continue
    rm -f "$m"; m=${m#/lib/modules/}; depmod "${m%%/*}"
  done
  systemctl daemon-reload; udevadm control --reload
  echo "Removed. Packages that you installed yourself, such as gcc and make, stay."
}

case "${1:-}" in
  power) exec python3 "$HERE/power-check.py" ;;
  try|stop|install|remove) [ "$(id -u)" = 0 ] || die "please run: sudo ./touch.sh $1" ;;
  *) sed -n '2,7s/^# \{0,1\}//p' "$0"; exit 1 ;;
esac
case "$1" in
  try) do_try ;;
  stop)
    find_touch && echo "Blocked memory accesses by touch since startup: $(blocked 0 | wc -l)"
    stop_try; echo "Stopped. Touch is off again." ;;
  install) do_install ;;
  remove) do_remove ;;
esac
