# Chuwi MiniBook X fixes for Fedora

One script that sets up a Chuwi MiniBook X running Fedora Workstation (GNOME)
as a proper convertible: upright screen from the boot logo on, automatic
rotation, tablet mode that switches the keyboard and its light off, correct
orientation after suspend, and optionally the panel at **90 Hz** instead of
50 Hz.

It is meant for a fresh install: run it once and the machine is set up again.
It is safe to run again at any time (for example after a kernel update); steps
that are already done are skipped.

Everything here uses Fedora's own packages (stock `iio-sensor-proxy`, GNOME,
dracut, DKMS). For a larger toolkit for Arch, CachyOS, Ubuntu and NixOS, see
[fstanis/chuwi-minibook](https://github.com/fstanis/chuwi-minibook).

## Install

```sh
curl -L https://github.com/luvared/minibook-x-fedora/archive/refs/heads/main.tar.gz | tar xz
sudo ./minibook-x-fedora-main/install.sh
```

The script shows what it will do and asks before switching to 90 Hz. To install
everything including 90 Hz without questions:

```sh
sudo ./minibook-x-fedora-main/install.sh --all
```

Then reboot. In GNOME, Settings > Displays > Scale 150% suits the 10.5" screen.

Check what is installed and active:

```sh
sudo minibook-x-status
```

Remove everything (back to 50 Hz, rotated screen, no tablet mode):

```sh
sudo ./minibook-x-fedora-main/uninstall.sh
```

The script refuses to run on anything that is not Fedora on a MiniBook X.

## Tested on

| | |
|---|---|
| Model | Chuwi MiniBook X, Intel N100 |
| BIOS | DNN20 V2.13 (09/05/2023) |
| System | Fedora 45 Workstation, GNOME 51 (Wayland), kernel 7.3 |

Reports from other variants (N150, other BIOS versions) are welcome: open an
issue with the output of `sudo minibook-x-status`.

Already working without changes on this machine: touchscreen, audio, microphone,
webcam, Fn keys, Wi-Fi, Bluetooth, battery, on-screen keyboard.

## What it changes

### Screen orientation

The panel is a 1200x1920 portrait panel mounted sideways. Two kernel arguments
fix it:

- `video=DSI-1:panel_orientation=right_side_up` for the i915 driver (desktop,
  login screen, text consoles).
- `video=Unknown-1:panel_orientation=right_side_up` for simpledrm, which shows
  the Fedora boot logo before i915 takes over. Without it the logo is sideways.

The arguments are written to every boot entry, to `/etc/kernel/cmdline` (used
for kernels installed later) and to `GRUB_CMDLINE_LINUX`. The script edits them
itself rather than with `grubby`, because `grubby --args=video=...` silently
replaces an existing `video=` argument instead of adding a second one.

### Automatic rotation

The display accelerometer (MXC4005, ACPI `MDA6655`) works with the stock kernel
driver. With the kernel argument above, GNOME reads the sensor relative to the
native portrait panel, so the right mount matrix is the identity
(`/etc/udev/hwdb.d/61-minibook-x.hwdb`). A matrix such as `0,-1,0;1,0,0`
rotates the picture 90 degrees too far in tablet mode.

### Tablet mode

The machine has no tablet mode switch. Windows computes the hinge angle from two
accelerometers: one in the lid and one in the base (I2C0, address 0x15), which
Linux does not bind by itself. `minibook-tablet-mode.service` (a small Python
script):

- instantiates the base accelerometer,
- computes the hinge angle every 0.5 s,
- publishes a virtual `SW_TABLET_MODE` switch. GNOME then enables
  auto-rotation and the on-screen keyboard, and libinput ignores the touchpad
  and keyboard.

A udev rule marks the base sensor as `ACCEL_LOCATION=base`, so
`iio-sensor-proxy` keeps using the lid sensor for rotation.

Tablet mode starts past about 200 degrees and ends below 185 degrees. It also
covers the screen folded fully back. Readings are ignored while the hinge is
vertical, because the angle cannot be measured then.

To switch the keyboard and its backlight off, the service calls the firmware
method `\_SB.ACMK.LTSM`, the same one the Windows driver uses. That method sets
the EC so the keyboard is disconnected. Nothing in Linux calls it, so a tiny
DKMS module (`minibook-x-tablet`) exposes it as
`/sys/module/minibook_x_tablet/parameters/tablet_mode`. The keyboard light
comes back at the first key press after returning to laptop mode (EC
behaviour).

DKMS rebuilds the module for each new kernel. With Secure Boot enabled, the
DKMS signing key must be enrolled once. The script tells you how.

### Orientation after suspend

`iio-sensor-proxy` keeps its last orientation while the lid is nearly flat or
closed, and the accelerometer returns garbage for about 250 ms after resume.
The screen could come back rotated. `iio-sensor-proxy-sleep.service` stops the
proxy before suspend and starts it fresh 0.5 s after resume.

### 90 Hz panel (optional)

The firmware drives the panel at 50 Hz. i915 can load a replacement Video BIOS
Table (VBT) from the initramfs (`i915.vbt_firmware=`), so the refresh rate can be
raised without modifying the BIOS. The script:

1. reads this machine's own VBT from debugfs (Chuwi's file is not shipped
   here),
2. checks that the panel timing is exactly the factory one, and refuses
   otherwise,
3. writes a patched copy to `/usr/lib/firmware/minibook-x/vbt-90hz.bin` and
   keeps the original as `vbt-stock.bin`,
4. adds the kernel argument and rebuilds the initramfs.

The timing used:

| | pixel clock | horizontal (active/front/sync/back) | vertical (active/front/sync/back) | refresh | DSI per lane |
|---|---|---|---|---|---|
| factory | 136887 kHz | 1200/40/12/16 | 1920/**205**/2/32 | 50.0 Hz | ~821 Mbit/s |
| this script | 227673 kHz | 1200/40/12/16 | 1920/**41**/2/32 | 90.0 Hz | ~1366 Mbit/s |
| pixel clock only | 246394 kHz | 1200/40/12/16 | 1920/205/2/32 | 90.0 Hz | ~1478 Mbit/s |

Only the vertical front porch is shortened, so the link runs about 8 % slower
than when only the pixel clock is raised. On the tested machine, two other
timings both gave half a picture with stripes in the middle under Linux: a
CVT reduced-blanking one (245000 kHz) and the
[CRU preset](https://forum.chuwi.com/t/minibook-x-2023-50hz-choppy-ghosting/41613)
that works on Windows (224640 kHz). Both change the horizontal timing. This
timing has been in daily use with video playback and suspend/resume without
problems. Wi-Fi was unaffected: same channel, signal and packet loss as at
50 Hz.

> **Use at your own risk.** It has been tested on one unit, panels vary
> between units, and it runs the panel above the manufacturer's setting.

**If the picture is wrong after the reboot** (stripes, half a picture), press
Esc or F8 repeatedly while booting to show the GRUB menu. Pick the "rescue"
entry if there is one (the script never adds 90 Hz to it), or press `e` on the
normal entry and delete `i915.vbt_firmware=minibook-x/vbt-90hz.bin` for that
boot. Once at 50 Hz, run `sudo ./uninstall.sh` to remove everything, then
`sudo ./install.sh --no-90hz` to put the other fixes back. If the firmware file
is missing or invalid, i915 falls back to the factory table by itself.

You can inspect any VBT with `sudo minibook-x-vbt info`.

## Files

| Path | What |
|---|---|
| `/usr/local/sbin/minibook-tablet-mode` | tablet mode service |
| `/usr/local/sbin/minibook-x-vbt` | VBT inspector and 90 Hz patcher |
| `/usr/local/sbin/minibook-x-status` | status report |
| `/etc/systemd/system/minibook-tablet-mode.service` | |
| `/etc/systemd/system/iio-sensor-proxy-sleep.service` | |
| `/etc/udev/hwdb.d/61-minibook-x.hwdb` | accelerometer mount matrix |
| `/etc/udev/rules.d/61-minibook-x-base-accel.rules` | marks the base accelerometer |
| `/usr/src/minibook-x-tablet-1.1/` | DKMS module source |
| `/usr/lib/firmware/minibook-x/` | patched and factory VBT (90 Hz only) |
| `/etc/dracut.conf.d/minibook-x-vbt.conf` | puts the VBT in the initramfs (90 Hz only) |

## Related projects

- [fstanis/chuwi-minibook](https://github.com/fstanis/chuwi-minibook): EC driver, thermald, patched iio-sensor-proxy with dual-accelerometer tablet mode, VBT patcher
- [sonnyp/linux-minibook-x](https://github.com/sonnyp/linux-minibook-x): the original hardware notes
- [rhalkyard/minibook-dual-accelerometer](https://github.com/rhalkyard/minibook-dual-accelerometer): an early dual-accelerometer driver, also using `LTSM`
- [Arch Wiki: Chuwi MiniBook X (2023)](https://wiki.archlinux.org/title/Chuwi_MiniBook_X_(2023))

## License

GPL-2.0-or-later. See [LICENSE](LICENSE).
