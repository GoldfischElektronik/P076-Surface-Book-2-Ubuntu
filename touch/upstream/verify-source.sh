#!/bin/sh
# Proves where touch/driver comes from: the linux-surface patch plus our-changes.patch.
# Needs patch, awk and diff. No root, changes nothing.
set -eu
HERE="$(dirname "$(realpath "$0")")"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
# Only the driver itself. The IOMMU exemption in the same file is left out on purpose.
awk '/^diff --git /{p=index($3,"a/drivers/hid/ipts/")==1} /^-- $/{p=0} p' \
  "$HERE/0005-ipts.patch" > "$TMP/driver.patch"
(cd "$TMP" && patch -p1 -s < driver.patch)
(cd "$TMP/drivers/hid/ipts" && patch -p1 -s < "$HERE/../our-changes.patch")
diff -r "$TMP/drivers/hid/ipts" "$HERE/../driver" && echo "OK: upstream + our-changes.patch = driver"
