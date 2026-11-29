#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Chuwi MiniBook X fixes for Fedora: remove everything install.sh added and
# go back to the stock setup (50 Hz, rotated screen, no tablet mode).
# The packages install.sh pulled in (dkms, gcc, make, kernel-devel) are kept.
#
#   sudo ./uninstall.sh [--yes]

set -euo pipefail

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
DKMS_NAME=minibook-x-tablet

assume_yes=0
case ${1:-} in
--yes|-y) assume_yes=1 ;;
"") ;;
*) echo "Usage: sudo $0 [--yes]" >&2; exit 64 ;;
esac

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
remove_file() { if [[ -e $1 || -L $1 ]]; then rm -rf "$1"; info "removed $1"; fi; }

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo $0" >&2; exit 1; }

if [[ $assume_yes -eq 0 ]]; then
	cat <<EOF
This removes the Chuwi MiniBook X fixes: screen orientation, accelerometer
settings, tablet mode, the suspend fix and the 90 Hz panel setting.
After the reboot the screen will be rotated and the panel back at 50 Hz.
EOF
	read -r -p "Continue? [y/N] " reply </dev/tty || reply=""
	[[ $reply == [yY]* ]] || exit 0
fi

step "Services"
for unit in minibook-tablet-mode.service iio-sensor-proxy-sleep.service; do
	if [[ -f /etc/systemd/system/$unit ]]; then
		systemctl disable --now "$unit" 2>/dev/null || true
		remove_file "/etc/systemd/system/$unit"
	fi
done
systemctl daemon-reload
remove_file /usr/local/sbin/minibook-tablet-mode
remove_file /run/minibook-tablet-mode

step "Kernel module"
modprobe -r minibook_x_tablet 2>/dev/null || true
for d in /var/lib/dkms/"$DKMS_NAME"/*/; do
	[[ -d $d ]] || continue
	v=$(basename "$d")
	[[ $v == source || $v == kernel-* ]] && continue
	dkms remove "$DKMS_NAME/$v" --all || true
done
remove_file "/var/lib/dkms/$DKMS_NAME"
for d in /usr/src/"$DKMS_NAME"-*; do remove_file "$d"; done

step "Accelerometer settings"
remove_file /etc/udev/hwdb.d/61-minibook-x.hwdb
remove_file /etc/udev/rules.d/61-minibook-x-base-accel.rules
legacy=/etc/udev/hwdb.d/61-sensor-local.hwdb
if [[ -f $legacy ]] && grep -q pnMiniBookX "$legacy" && [[ $(grep -c '^sensor:' "$legacy") -eq 1 ]]; then
	remove_file "$legacy"
fi
systemd-hwdb update
udevadm trigger --subsystem-match=iio --action=change
systemctl try-restart iio-sensor-proxy.service

step "Kernel arguments"
python3 -I "$SRC/lib/kargs.py" remove video=DSI-1: video=Unknown-1: i915.vbt_firmware=

step "90 Hz panel table"
had_dracut=0
[[ -f /etc/dracut.conf.d/minibook-x-vbt.conf ]] && had_dracut=1
remove_file /etc/dracut.conf.d/minibook-x-vbt.conf
remove_file /usr/lib/firmware/minibook-x
if [[ $had_dracut -eq 1 ]]; then
	for img in /boot/initramfs-*.img; do
		k=${img#/boot/initramfs-}; k=${k%.img}
		[[ -d /lib/modules/$k ]] || continue
		info "rebuilding the initramfs for $k (this takes a minute)"
		dracut -f --kver "$k"
	done
fi

remove_file /usr/local/sbin/minibook-x-vbt
remove_file /usr/local/sbin/minibook-x-status

step "Done"
info "Reboot to go back to the stock setup."
