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
EXT_ROOT=/usr/local/share/gnome-shell/extensions
ANIM_UUID=rotation-animation@minibook-x-fedora
OSK_UUID=osk-backspace-fix@minibook-x-fedora

assume_yes=0
case ${1:-} in
--yes|-y) assume_yes=1 ;;
"") ;;
*) echo "Usage: sudo $0 [--yes]" >&2; exit 64 ;;
esac

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
remove_file() { if [[ -e $1 || -L $1 ]]; then rm -rf "$1"; info "removed $1"; fi; }

# The desktop user who ran sudo, for the per-user GNOME settings.
session_user=${SUDO_USER:-}
if [[ -z $session_user && -n ${PKEXEC_UID:-} ]]; then session_user=$(id -nu "$PKEXEC_UID"); fi
[[ $session_user == root ]] && session_user=""

# as_session_user CMD...: run CMD as that user on their session bus.
# Fails without running anything when they have no session.
as_session_user() {
	local uid
	[[ -n $session_user ]] || return 1
	uid=$(id -u "$session_user")
	[[ -S /run/user/$uid/bus ]] || return 1
	runuser -u "$session_user" -- env -C / XDG_RUNTIME_DIR="/run/user/$uid" \
		DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$@"
}

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo $0" >&2; exit 1; }

if [[ $assume_yes -eq 0 ]]; then
	cat <<EOF
This removes the Chuwi MiniBook X fixes: screen orientation, accelerometer
settings, tablet mode, the suspend fix, the 90 Hz panel setting, the
rotation animation and the on-screen keyboard fix.
After the reboot the screen will be rotated and the panel back at 50 Hz.
EOF
	read -r -p "Continue? [y/N] " reply </dev/tty || reply=""
	[[ $reply == [yY]* ]] || exit 0
fi

for uuid in "$ANIM_UUID" "$OSK_UUID"; do
	dir=$EXT_ROOT/$uuid
	if [[ $uuid == "$ANIM_UUID" ]]; then step "Rotation animation"; else step "On-screen keyboard fix"; fi
	if [[ ! -d $dir ]]; then
		info "not installed"
		continue
	fi
	# Switch it off first: a running shell then undoes what the extension
	# changed (the rotation animation hands auto-rotation back).
	args=(disable "$uuid")
	[[ -d $dir/schemas ]] && args+=("$dir/schemas")
	if result=$(as_session_user python3 -I - "${args[@]}" <"$SRC/lib/gnome_ext.py" 2>&1); then
		info "$result for $session_user"
	elif [[ $uuid == "$ANIM_UUID" ]]; then
		info "If Auto Rotate is off at the next login, switch it on again in the quick settings."
	fi
	remove_file "$dir"
done
rmdir "$EXT_ROOT" /usr/local/share/gnome-shell 2>/dev/null || true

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
