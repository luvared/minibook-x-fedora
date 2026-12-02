# Chuwi MiniBook X fixes for Fedora

One script that sets up a Chuwi MiniBook X running Fedora Workstation (GNOME)
as a proper convertible: upright screen from the boot logo on, automatic
rotation, tablet mode that switches the keyboard and its light off, correct
orientation after suspend, optionally the panel at **90 Hz** instead of
50 Hz, and optionally an animated screen rotation (the picture turns and fades
instead of switching at once).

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

The script shows what it will do and asks about the two options (90 Hz, off by
default, and the rotation animation, on by default). The on-screen keyboard
fix is always installed on GNOME 51 (`--no-osk-fix` skips it). To install
everything including 90 Hz without questions:

```sh
sudo ./minibook-x-fedora-main/install.sh --all
```

Then reboot (or, if only the GNOME Shell extensions changed, log out and back
in).
In GNOME, Settings > Displays > Scale 150% suits the 10.5" screen.

Check what is installed and active:

```sh
sudo minibook-x-status
```

To update, download it again the same way and run `install.sh` again. It only
changes what is new. Each version's changes are listed under
[Releases](https://github.com/luvared/minibook-x-fedora/releases).

Remove everything (back to 50 Hz, rotated screen, no tablet mode, no GNOME
Shell extensions):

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
webcam, Fn keys, Wi-Fi, Bluetooth, battery. The on-screen keyboard works too,
apart from a GNOME bug in its delete key (see
[On-screen keyboard fix](#on-screen-keyboard-fix)).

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

Folding the machine often presses a key, and libinput 1.32 (the version in
Fedora 45) has a bug there. If a key is down when libinput switches the
keyboard off for tablet mode, the touchpad keeps thinking that key is down.
Back in laptop mode, the first key press then disables the touchpad for good:
clicks still work, but the pointer does not move. So the service waits until
no key is down (at most 1 second) before it switches tablet mode on. If a key
is still down, it switches anyway and resets the touchpad when tablet mode
ends. The touchpad is then gone for about half a second.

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
that works on Windows (224640 kHz). Both change the horizontal timing.

On other distributions, the VBT patcher in
[fstanis/chuwi-minibook](https://github.com/fstanis/chuwi-minibook) can
shorten the front porch the same way since December 2026:
`update-vbt-clock 90 --vfp 41` gives 227669 kHz instead of 227673 kHz, also
90.0 Hz (see its `docs/vbt-patch.md`).

This timing has only been in use since November 2026, so there are no
long-term results yet. So far, video playback and suspend/resume work without
problems. On Windows, one user reported occasional artifacts after a year at
90 Hz (in the forum thread linked above). Wi-Fi was unaffected: same channel,
signal and packet loss as at 50 Hz.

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

### Rotation animation (optional)

GNOME switches to the new orientation at once. The
`rotation-animation@minibook-x-fedora` GNOME Shell extension animates it
instead: the old picture turns to the new orientation and shrinks to fit
(450 ms), and once GNOME has laid itself out for the new screen size it fades
away and reveals the new layout. Leaving tablet mode is animated as well.

Mutter applies a rotation as soon as the accelerometer reports it, so by the
time the shell hears about it the old picture is already gone. The extension
therefore keeps mutter's own auto-rotation locked
(`org.gnome.settings-daemon.peripherals.touchscreen orientation-lock`) and
watches the accelerometer itself. On every turn it takes a snapshot of the
screen, covers the screen with it and turns the snapshot while the shell is
still idle, so the turn runs at the full frame rate. Only then does it unlock
mutter, just long enough for mutter to rotate exactly as it normally would,
and lock it again. Laying out the shell and the windows for the new size
takes a few hundred milliseconds on the N100, during which hardly any frames
are drawn; the turned snapshot stays on screen meanwhile, and the cross-fade
starts once frames arrive on time again. It only does this in tablet mode,
which is the only time GNOME rotates the screen.

What stays the same:

- The Auto Rotate button in the quick settings and the "Lock Screen Rotation"
  search result work as before. While the extension is enabled they store your
  choice in the extension's own settings, and the system setting gets it back
  when the extension is disabled.
- The lock screen has no animation: GNOME disables extensions there and
  rotates by itself.
- Turning the extension off in the Extensions app gives everything back to
  GNOME at once.

It needs GNOME 51 (Fedora 45). The installer skips it on other versions.
The installer installs it for all users in
`/usr/local/share/gnome-shell/extensions/` and enables it for the user who ran
`sudo`. It starts at the next login. Other users can enable it in the
Extensions app.

Settings (as your user):

```sh
ext=/usr/local/share/gnome-shell/extensions/rotation-animation@minibook-x-fedora/schemas
gsettings --schemadir "$ext" set org.gnome.shell.extensions.rotation-animation duration 600
gsettings --schemadir "$ext" set org.gnome.shell.extensions.rotation-animation invert-direction true
```

`duration` is the turn in milliseconds (0-3000); the final fade takes half of
it. `invert-direction` turns the picture
the other way round. `panel-offset` is learned by itself after the first turn
(3 on this panel).

If the extension folder is ever deleted by hand while the extension is
enabled, Auto Rotate may look switched off at the next login: switch it on
again in the quick settings.

### On-screen keyboard fix

GNOME 51 has a bug in the on-screen keyboard
([gnome-shell#7485](https://gitlab.gnome.org/GNOME/gnome-shell/-/issues/7485)):
after a long press on the delete key, lifting the finger does not stop it.
The text keeps being deleted, including anything typed afterwards, and in
terminals the key keeps repeating BackSpace with the error bell. Only another
tap on delete stops it. The cause: the long press starts continuous deletion,
but only the key's "released" signal stops it, and that signal never comes
once the long press has cancelled the click.

The `osk-backspace-fix@minibook-x-fedora` extension stops the deletion when
the long-press gesture ends. It also fixes a second problem in the same code:
when GNOME leaves touch mode (folding back from tablet mode) it destroys the
keyboard but leaves two of its handlers connected, which then fill the
journal with "has been already disposed" errors on every text change.

It adds nothing to the screen and has no settings. It needs GNOME 51 (it
relies on GNOME's own keyboard code); the installer skips it on other
versions, and it can be switched off in the Extensions app. It stays on for
the lock screen, where the on-screen keyboard types the password.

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
| `/usr/local/share/gnome-shell/extensions/rotation-animation@minibook-x-fedora/` | rotation animation (optional) |
| `/usr/local/share/gnome-shell/extensions/osk-backspace-fix@minibook-x-fedora/` | on-screen keyboard fix |

## Related projects

- [fstanis/chuwi-minibook](https://github.com/fstanis/chuwi-minibook): EC driver, thermald, patched iio-sensor-proxy with dual-accelerometer tablet mode, VBT patcher
- [sonnyp/linux-minibook-x](https://github.com/sonnyp/linux-minibook-x): the original hardware notes
- [rhalkyard/minibook-dual-accelerometer](https://github.com/rhalkyard/minibook-dual-accelerometer): an early dual-accelerometer driver, also using `LTSM`
- [Arch Wiki: Chuwi MiniBook X (2023)](https://wiki.archlinux.org/title/Chuwi_MiniBook_X_(2023))

## License

GPL-2.0-or-later. See [LICENSE](LICENSE).
