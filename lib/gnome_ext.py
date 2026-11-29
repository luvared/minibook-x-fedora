#!/usr/bin/python3 -I
# SPDX-License-Identifier: GPL-2.0-or-later
"""Enable or disable a GNOME Shell extension for the user running this.

`gnome-extensions enable` only works for extensions that the running shell
has already loaded, and a newly installed extension is only loaded at the
next login. So this edits the org.gnome.shell lists directly: the shell picks
the change up at once for an extension it knows, and at the next login for a
new one.

Run it as the user, with their session bus (DBUS_SESSION_BUS_ADDRESS) set:
  gnome_ext.py enable  UUID
  gnome_ext.py disable UUID [SCHEMA_DIR]

With SCHEMA_DIR (the extension's schemas/ directory), "disable" also makes
sure the Rotation Animation extension has handed auto-rotation back: while it
is enabled it keeps GNOME's own rotation lock on and stores the user's choice
in its own settings. A running shell restores that when it disables the
extension; when no shell reacts (not logged in to GNOME), it is restored here.
"""
import sys
import time

import gi
gi.require_version('Gio', '2.0')
from gi.repository import Gio, GLib

TOUCH_SCHEMA = 'org.gnome.settings-daemon.peripherals.touchscreen'


def set_list(settings, key, values):
    if list(settings.get_strv(key)) != values:
        settings.set_strv(key, values)
        return True
    return False


def wait_until(predicate, seconds):
    # Changes made by another process arrive as dconf notifications, which
    # need the main context to run.
    context = GLib.MainContext.default()
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        while context.pending():
            context.iteration(False)
        if predicate():
            return True
        time.sleep(0.05)
    return predicate()


def enable(uuid):
    shell = Gio.Settings.new('org.gnome.shell')
    enabled = list(shell.get_strv('enabled-extensions'))
    changed = False
    if uuid not in enabled:
        changed |= set_list(shell, 'enabled-extensions', enabled + [uuid])
    disabled = list(shell.get_strv('disabled-extensions'))
    changed |= set_list(shell, 'disabled-extensions', [u for u in disabled if u != uuid])
    Gio.Settings.sync()
    print('enabled' if changed else 'already enabled')


def disable(uuid, schema_dir=None):
    shell = Gio.Settings.new('org.gnome.shell')
    enabled = list(shell.get_strv('enabled-extensions'))
    changed = set_list(shell, 'enabled-extensions', [u for u in enabled if u != uuid])
    Gio.Settings.sync()
    result = 'disabled' if changed else 'was not enabled'

    if schema_dir:
        restored = hand_back_rotation(schema_dir, 3 if changed else 0)
        if restored:
            result += '; restored the Auto Rotate setting'
    print(result)


def hand_back_rotation(schema_dir, wait):
    source = Gio.SettingsSchemaSource.new_from_directory(
        schema_dir, Gio.SettingsSchemaSource.get_default(), False)
    schema = source.lookup('org.gnome.shell.extensions.rotation-animation', False)
    if schema is None:
        return False
    ext = Gio.Settings.new_full(schema, None, None)
    if wait_until(lambda: not ext.get_boolean('managing'), wait):
        return False
    # No shell disabled it: give the rotation lock back ourselves.
    Gio.Settings.new(TOUCH_SCHEMA).set_boolean('orientation-lock',
                                               ext.get_boolean('orientation-locked'))
    ext.set_boolean('managing', False)
    Gio.Settings.sync()
    return True


def main(argv):
    if len(argv) >= 3 and argv[1] == 'enable':
        enable(argv[2])
    elif len(argv) >= 3 and argv[1] == 'disable':
        disable(argv[2], argv[3] if len(argv) > 3 else None)
    else:
        print(__doc__, file=sys.stderr)
        return 64
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
