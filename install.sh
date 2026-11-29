#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Chuwi MiniBook X fixes for Fedora: install or update everything.
# Safe to run again: steps that are already done are left alone.
#
#   sudo ./install.sh           ask before installing; ask about the options
#   sudo ./install.sh --all     everything including 90 Hz, no questions
#
# See README.md for what each step does, and uninstall.sh to undo it all.

set -euo pipefail

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
FW_DIR=/usr/lib/firmware/minibook-x
VBT_NAME=vbt-90hz.bin
VBT_ARG="i915.vbt_firmware=minibook-x/$VBT_NAME"
ORIENTATION_ARGS=(video=DSI-1:panel_orientation=right_side_up
                  video=Unknown-1:panel_orientation=right_side_up)
DKMS_NAME=minibook-x-tablet
DKMS_VER=1.1
EXT_UUID=rotation-animation@minibook-x-fedora
EXT_DIR=/usr/local/share/gnome-shell/extensions/$EXT_UUID
EXT_SCHEMA=org.gnome.shell.extensions.rotation-animation

want_90hz=ask
want_anim=ask
assume_yes=0
reboot_needed=0
relogin_needed=0

usage() {
	cat <<EOF
Usage: sudo $0 [options]

  --all                    install everything, including 90 Hz, without asking
  --90hz                   also switch the panel to 90 Hz
  --no-90hz                do not switch the panel to 90 Hz
                           (an existing 90 Hz setup is kept)
  --rotation-animation     install the rotation animation (the default)
  --no-rotation-animation  do not install the rotation animation
                           (an existing one is kept)
  --yes                    do not ask (90 Hz is only added with --90hz)
  -h, --help               show this help
EOF
}

while [[ $# -gt 0 ]]; do
	case $1 in
	--all) want_90hz=yes; want_anim=yes; assume_yes=1 ;;
	--90hz) want_90hz=yes ;;
	--no-90hz) want_90hz=no ;;
	--rotation-animation) want_anim=yes ;;
	--no-rotation-animation) want_anim=no ;;
	--yes|-y) assume_yes=1 ;;
	-h|--help) usage; exit 0 ;;
	*) echo "Unknown option: $1" >&2; usage >&2; exit 64 ;;
	esac
	shift
done

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '\033[33mWARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Read answers from the terminal even when the script itself comes from a pipe.
ask() { # ask "question" default(y|n)
	local prompt=$1 def=$2 reply
	if [[ $assume_yes -eq 1 ]]; then [[ $def == y ]]; return; fi
	[[ $def == y ]] && prompt+=" [Y/n] " || prompt+=" [y/N] "
	if ! read -r -p "$prompt" reply </dev/tty; then reply=""; fi
	reply=${reply:-$def}
	[[ $reply == [yY]* ]]
}

# install_file SRC DEST MODE: copy if different; return 0 if something changed
install_file() {
	if [[ -f $2 ]] && cmp -s "$1" "$2"; then return 1; fi
	install -D -m "$3" "$1" "$2"
	info "installed $2"
	return 0
}

remove_file() {
	if [[ -e $1 ]]; then rm -rf "$1"; info "removed $1"; fi
}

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

# ---------------------------------------------------------------- checks

[[ $EUID -eq 0 ]] || die "run as root: sudo $0 $*"

. /etc/os-release
[[ ${ID:-} == fedora ]] || die "this installer is for Fedora (found ${PRETTY_NAME:-unknown})."

vendor=$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)
product=$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)
if [[ $vendor != CHUWI* || $product != "MiniBook X" ]]; then
	die "this is not a Chuwi MiniBook X (found \"$vendor\" \"$product\")."
fi

cat <<EOF
Chuwi MiniBook X fixes for Fedora
  machine: $vendor $product, BIOS $(cat /sys/class/dmi/id/bios_version 2>/dev/null)
  system:  $PRETTY_NAME, kernel $(uname -r)

This installs:
  - screen orientation for the kernel, the boot logo and the login screen
  - accelerometer settings for automatic rotation
  - tablet mode (hinge angle), which also switches off the keyboard and its light
  - correct screen orientation after suspend
  - optionally: the panel at 90 Hz instead of 50 Hz
  - optionally: an animated screen rotation in GNOME (turn and fade)
EOF

ask "Continue?" y || exit 0

[[ $want_90hz == ask && $assume_yes -eq 1 ]] && want_90hz=no
if [[ $want_90hz == ask ]]; then
	cat <<EOF

90 Hz panel (optional)
  This loads a patched copy of this machine's own Video BIOS Table, so the
  panel runs at 90 Hz instead of the factory 50 Hz. The BIOS is not modified,
  and uninstall.sh (or removing one kernel argument) brings 50 Hz back.
  It has been tested on one MiniBook X (N100, BIOS DNN20 V2.13), including
  suspend and resume. Panels vary, and it runs the panel above the
  manufacturer's setting: use it at your own risk.
  If the picture shows stripes or only half of it is visible after the
  reboot, press Esc or F8 while booting, choose the "rescue" entry (always
  50 Hz) and run uninstall.sh. README.md explains the other ways back.
EOF
	if ask "Switch the panel to 90 Hz?" n; then want_90hz=yes; else want_90hz=no; fi
fi

[[ $want_anim == ask && $assume_yes -eq 1 ]] && want_anim=yes
if [[ $want_anim == ask ]]; then
	cat <<EOF

Rotation animation (optional)
  A GNOME Shell extension: when the screen rotates, the old picture turns
  and fades into the new one instead of switching at once. Auto Rotate in
  the quick settings works as before, and the extension can be switched off
  at any time in the Extensions app.
EOF
	if ask "Install the rotation animation?" y; then want_anim=yes; else want_anim=no; fi
fi

# ---------------------------------------------------------------- 1. packages

step "Packages needed to build the tablet mode module"
kver=$(uname -r)
missing=()
for p in dkms gcc make python3 "kernel-devel-$kver"; do rpm -q "$p" &>/dev/null || missing+=("$p"); done
if [[ ${#missing[@]} -eq 0 ]]; then
	info "already installed"
elif ! dnf install -y "${missing[@]}"; then
	# The headers of an older running kernel may be gone from the mirrors.
	warn "could not install ${missing[*]}; trying without kernel-devel-$kver"
	dnf install -y dkms gcc make python3 kernel-devel
fi

# ---------------------------------------------------------------- 2. orientation

step "Screen orientation (kernel arguments)"
# DSI-1 is the panel under i915. Unknown-1 is the same panel under simpledrm,
# which shows the boot logo before i915 takes over.
python3 -I "$SRC/lib/kargs.py" set "${ORIENTATION_ARGS[@]}"
if ! grep -qw -- "${ORIENTATION_ARGS[0]}" /proc/cmdline; then reboot_needed=1; fi

# ---------------------------------------------------------------- 3. accelerometers

step "Accelerometer settings (udev)"
udev_changed=0
install_file "$SRC/udev/61-minibook-x.hwdb" /etc/udev/hwdb.d/61-minibook-x.hwdb 0644 && udev_changed=1
install_file "$SRC/udev/61-minibook-x-base-accel.rules" /etc/udev/rules.d/61-minibook-x-base-accel.rules 0644 && udev_changed=1
# Older manual setups of these fixes used another file name.
legacy=/etc/udev/hwdb.d/61-sensor-local.hwdb
if [[ -f $legacy ]] && grep -q pnMiniBookX "$legacy" && [[ $(grep -c '^sensor:' "$legacy") -eq 1 ]]; then
	remove_file "$legacy"; udev_changed=1
fi
if [[ $udev_changed -eq 1 ]]; then
	systemd-hwdb update
	udevadm trigger --subsystem-match=iio --action=change
	udevadm settle
	systemctl try-restart iio-sensor-proxy.service
else
	info "already up to date"
fi

# ---------------------------------------------------------------- 4. kernel module

step "Keyboard and backlight off in tablet mode (DKMS module $DKMS_NAME/$DKMS_VER)"
module_changed=0
for d in /var/lib/dkms/"$DKMS_NAME"/*/; do
	[[ -d $d ]] || continue
	v=$(basename "$d")
	[[ $v == "$DKMS_VER" || $v == source || $v == kernel-* ]] && continue
	dkms remove "$DKMS_NAME/$v" --all || true
	remove_file "/usr/src/$DKMS_NAME-$v"
	module_changed=1
done
src_dir=/usr/src/$DKMS_NAME-$DKMS_VER
if ! diff -rq "$SRC/dkms" "$src_dir" &>/dev/null; then
	dkms remove "$DKMS_NAME/$DKMS_VER" --all &>/dev/null || true
	rm -rf "$src_dir"
	install -d "$src_dir"
	install -m 0644 "$SRC/dkms/"* "$src_dir/"
	module_changed=1
fi
if [[ ! -d /lib/modules/$kver/build ]]; then
	warn "no kernel headers for $kver: the module was not built."
	warn "Reboot into the newest kernel and run this script again."
elif [[ $module_changed -eq 1 || $(dkms status -m "$DKMS_NAME" -v "$DKMS_VER" -k "$kver") != *installed* ]]; then
	[[ -n $(dkms status -m "$DKMS_NAME" -v "$DKMS_VER") ]] || dkms add "$DKMS_NAME/$DKMS_VER"
	dkms install "$DKMS_NAME/$DKMS_VER" -k "$kver" --force
	module_changed=1
else
	info "already built for $kver"
fi

if [[ $(mokutil --sb-state 2>/dev/null) == *"SecureBoot enabled"* ]]; then
	if [[ $(mokutil --test-key /var/lib/dkms/mok.pub 2>&1) != *"already enrolled"* ]]; then
		warn "Secure Boot is on and the DKMS signing key is not enrolled yet,"
		warn "so the kernel will refuse to load the module. Run:"
		warn "    sudo mokutil --import /var/lib/dkms/mok.pub"
		warn "choose a one-time password, reboot, and pick \"Enroll MOK\" in the blue screen."
	fi
fi

# ---------------------------------------------------------------- 5. services

step "Tablet mode service and suspend fix (systemd)"
svc_changed=0
install_file "$SRC/bin/minibook-tablet-mode" /usr/local/sbin/minibook-tablet-mode 0755 && svc_changed=1
install_file "$SRC/bin/minibook-x-vbt" /usr/local/sbin/minibook-x-vbt 0755 || true
install_file "$SRC/status.sh" /usr/local/sbin/minibook-x-status 0755 || true
install_file "$SRC/systemd/minibook-tablet-mode.service" /etc/systemd/system/minibook-tablet-mode.service 0644 && svc_changed=1
install_file "$SRC/systemd/iio-sensor-proxy-sleep.service" /etc/systemd/system/iio-sensor-proxy-sleep.service 0644 || true
systemctl daemon-reload
systemctl enable iio-sensor-proxy-sleep.service
systemctl enable minibook-tablet-mode.service
if [[ $svc_changed -eq 1 || $module_changed -eq 1 ]] || ! systemctl -q is-active minibook-tablet-mode.service; then
	# Reload the module so the new build is used; unloading leaves laptop mode on.
	systemctl stop minibook-tablet-mode.service
	modprobe -r minibook_x_tablet 2>/dev/null || true
	systemctl start minibook-tablet-mode.service
	info "minibook-tablet-mode.service (re)started"
else
	info "already running"
fi

# ---------------------------------------------------------------- 6. 90 Hz

current_vbt_arg=$(grep -o 'i915.vbt_firmware=[^ ]*' /proc/cmdline || true)
if [[ $want_90hz == yes ]]; then
	step "Panel at 90 Hz (patched Video BIOS Table)"
	vbt_changed=0
	live=""
	for f in /sys/kernel/debug/dri/*/i915_vbt; do [[ -r $f ]] && { live=$f; break; }; done
	[[ -n $live ]] || die "cannot read the Video BIOS Table from debugfs (/sys/kernel/debug/dri/*/i915_vbt)."
	install -d -m 0755 "$FW_DIR"
	# Older manual setups used other file names.
	[[ -f $FW_DIR/vbt-original-50hz.bin && ! -f $FW_DIR/vbt-stock.bin ]] && mv "$FW_DIR/vbt-original-50hz.bin" "$FW_DIR/vbt-stock.bin"
	if [[ $(/usr/local/sbin/minibook-x-vbt info "$live" 2>&1) == *"stock (50 Hz)"* && ! -f $FW_DIR/vbt-stock.bin ]]; then
		install -m 0644 "$live" "$FW_DIR/vbt-stock.bin"
		info "saved the factory table as $FW_DIR/vbt-stock.bin"
	fi
	tmp=$(mktemp)
	/usr/local/sbin/minibook-x-vbt patch "$live" "$tmp" >/dev/null || { rm -f "$tmp"; die "the Video BIOS Table of this machine is not the expected one; 90 Hz was not applied."; }
	if ! cmp -s "$tmp" "$FW_DIR/$VBT_NAME" 2>/dev/null; then
		install -m 0644 "$tmp" "$FW_DIR/$VBT_NAME"; vbt_changed=1
		info "wrote $FW_DIR/$VBT_NAME"
	fi
	rm -f "$tmp"
	/usr/local/sbin/minibook-x-vbt info "$FW_DIR/$VBT_NAME" | sed -n 's/^timing: */    timing: /p'
	install_file "$SRC/dracut/minibook-x-vbt.conf" /etc/dracut.conf.d/minibook-x-vbt.conf 0644 && vbt_changed=1
	python3 -I "$SRC/lib/kargs.py" set --skip-rescue "$VBT_ARG"
	[[ $current_vbt_arg == "$VBT_ARG" ]] || reboot_needed=1

	# i915 loads in the initramfs, so the table has to be inside it.
	for img in /boot/initramfs-*.img; do
		k=${img#/boot/initramfs-}; k=${k%.img}
		[[ -d /lib/modules/$k && $k != *rescue* ]] || continue
		if [[ $vbt_changed -eq 1 || $(lsinitrd "$img" 2>/dev/null) != *"minibook-x/$VBT_NAME"* ]]; then
			info "rebuilding the initramfs for $k (this takes a minute)"
			dracut -f --kver "$k"
		fi
	done
	remove_file "$FW_DIR/vbt-90a.bin"
elif [[ -n $current_vbt_arg ]]; then
	step "Panel at 90 Hz"
	info "kept as it is ($current_vbt_arg). uninstall.sh removes it."
fi

# ---------------------------------------------------------------- 7. rotation animation

ext_src=$SRC/gnome-shell/$EXT_UUID
if [[ $want_anim == yes ]]; then
	step "Rotation animation (GNOME Shell extension)"
	shell_ver=$(gnome-shell --version 2>/dev/null | grep -o '[0-9]\+' | head -n 1 || true)
	supported=$(python3 -I -c 'import json, sys; print(" ".join(json.load(open(sys.argv[1]))["shell-version"]))' "$ext_src/metadata.json")
	if [[ -z $shell_ver ]]; then
		warn "GNOME Shell is not installed, so the rotation animation was skipped."
	elif [[ " $supported " != *" $shell_ver "* ]]; then
		warn "the rotation animation is made for GNOME $supported and this is GNOME $shell_ver, so it was skipped."
	else
		ext_changed=0
		install_file "$ext_src/extension.js" "$EXT_DIR/extension.js" 0644 && ext_changed=1
		install_file "$ext_src/metadata.json" "$EXT_DIR/metadata.json" 0644 && ext_changed=1
		install_file "$ext_src/schemas/$EXT_SCHEMA.gschema.xml" "$EXT_DIR/schemas/$EXT_SCHEMA.gschema.xml" 0644 && ext_changed=1
		if [[ $ext_changed -eq 1 || ! -f $EXT_DIR/schemas/gschemas.compiled ]]; then
			glib-compile-schemas "$EXT_DIR/schemas"
		fi
		if [[ $ext_changed -eq 1 ]]; then
			relogin_needed=1
		else
			info "already up to date"
		fi

		# A copy in the user's own extension folder would be loaded instead.
		if [[ -n $session_user ]]; then
			home=$(getent passwd "$session_user" | cut -d: -f6)
			old=$home/.local/share/gnome-shell/extensions/$EXT_UUID
			if [[ -d $old ]]; then
				warn "$old is loaded instead of the copy installed here."
				warn "Delete that folder, then log out and back in."
			fi
		fi

		if result=$(as_session_user python3 -I - enable "$EXT_UUID" <"$SRC/lib/gnome_ext.py" 2>&1); then
			info "$result for $session_user"
			[[ $result == enabled ]] && relogin_needed=1
		else
			info "To turn it on, log in to GNOME and run: gnome-extensions enable $EXT_UUID"
		fi
	fi
elif [[ -d $EXT_DIR ]]; then
	step "Rotation animation"
	info "kept as it is. uninstall.sh removes it."
fi

# ---------------------------------------------------------------- done

step "Done"
if [[ $reboot_needed -eq 1 ]]; then
	info "Reboot to finish (the orientation and refresh rate are set at boot)."
elif [[ $relogin_needed -eq 1 ]]; then
	info "Log out and back in to start the rotation animation."
else
	info "Everything is active. No reboot needed."
fi
info "Check the state at any time with: sudo minibook-x-status"
info "GNOME tip: Settings > Displays > Scale 150% suits this 10.5\" screen."
