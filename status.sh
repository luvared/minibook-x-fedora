#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Chuwi MiniBook X fixes for Fedora: show what is installed and active.
# Installed as /usr/local/sbin/minibook-x-status. Run with sudo for full output.

ok()   { printf '  \033[32mok\033[0m    %-24s %s\n' "$1" "$2"; }
bad()  { printf '  \033[31mno\033[0m    %-24s %s\n' "$1" "$2"; }
note() { printf '  --    %-24s %s\n' "$1" "$2"; }
has_arg() { [[ " $(cat /proc/cmdline) " == *" $1 "* ]]; }

echo "Machine"
note "model" "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null) / $(cat /sys/class/dmi/id/product_name 2>/dev/null)"
note "BIOS" "$(cat /sys/class/dmi/id/bios_version 2>/dev/null) ($(cat /sys/class/dmi/id/bios_date 2>/dev/null))"
note "system" "$(. /etc/os-release; echo "$PRETTY_NAME"), kernel $(uname -r)"
note "Secure Boot" "$(mokutil --sb-state 2>/dev/null | head -1)"

echo
echo "Screen orientation"
for a in video=DSI-1:panel_orientation=right_side_up video=Unknown-1:panel_orientation=right_side_up; do
	if has_arg "$a"; then ok "kernel argument" "$a"; else bad "kernel argument" "$a (missing from this boot)"; fi
done

echo
echo "Accelerometers"
lid=""
for d in /sys/bus/iio/devices/iio:device*; do
	[[ -e $d ]] || continue
	parent=$(basename "$(readlink -f "$d/..")")
	loc=$(udevadm info -q property "$d" 2>/dev/null | sed -n 's/^ACCEL_LOCATION=//p')
	mat=$(udevadm info -q property "$d" 2>/dev/null | sed -n 's/^ACCEL_MOUNT_MATRIX=//p')
	note "$(basename "$d")" "$(cat "$d/name") on $parent${loc:+, location=$loc}${mat:+, matrix=$mat}"
	[[ $parent == i2c-MDA6655* ]] && lid=$d
done
[[ -n $lid ]] || bad "display accelerometer" "not found"

echo
echo "Tablet mode"
if systemctl -q is-active minibook-tablet-mode.service; then
	ok "service" "minibook-tablet-mode.service is running"
else
	bad "service" "minibook-tablet-mode.service is $(systemctl is-active minibook-tablet-mode.service)"
fi
[[ -r /run/minibook-tablet-mode/state ]] && note "last reading" "$(cat /run/minibook-tablet-mode/state)"
if [[ -r /sys/module/minibook_x_tablet/parameters/tablet_mode ]]; then
	ok "keyboard module" "loaded, firmware tablet_mode=$(cat /sys/module/minibook_x_tablet/parameters/tablet_mode)"
else
	bad "keyboard module" "minibook_x_tablet is not loaded"
fi
note "DKMS" "$(dkms status -m minibook-x-tablet 2>/dev/null | tr '\n' ' ')"
if systemctl -q is-enabled iio-sensor-proxy-sleep.service 2>/dev/null; then
	ok "suspend fix" "iio-sensor-proxy-sleep.service is enabled"
else
	bad "suspend fix" "iio-sensor-proxy-sleep.service is not enabled"
fi

echo
echo "Refresh rate"
vbt_arg=$(grep -o 'i915.vbt_firmware=[^ ]*' /proc/cmdline)
if [[ -n $vbt_arg ]]; then note "kernel argument" "$vbt_arg"; else note "kernel argument" "none (factory table, 50 Hz)"; fi
info=$(cat /sys/kernel/debug/dri/*/i915_display_info 2>/dev/null)
if [[ -n $info ]]; then
	mode=$(grep -m1 -o 'mode="1200x1920": [0-9]* [0-9]*' <<<"$info")
	note "panel mode" "${mode:-unknown} (refresh in Hz, pixel clock in kHz)"
else
	note "panel mode" "run with sudo to read it"
fi
