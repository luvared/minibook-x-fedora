#!/usr/bin/python3 -I
# SPDX-License-Identifier: GPL-2.0-or-later
"""Add or remove kernel command line arguments on Fedora.

grubby is not used on purpose: `grubby --args=video=X` replaces an existing
`video=Y` argument instead of adding a second one, and these fixes need two
video= arguments (one per connector).

Every argument has a key: the text up to the first "=", and for video= the text
up to the first ":" as well (so video=DSI-1:... and video=Unknown-1:... are
different keys). "set" replaces an argument with the same key or appends it;
"remove" drops every argument with that key.

The places that are edited, when they exist:
  /boot/loader/entries/*.conf   the "options" line of each boot entry (BLS)
  /etc/kernel/cmdline           used for kernels installed later
  /etc/default/grub             GRUB_CMDLINE_LINUX, used by grub2-mkconfig

Usage:
  kargs.py set    [--skip-rescue] ARG...
  kargs.py remove [--skip-rescue] KEY...
"""

import glob
import os
import re
import sys

BLS_GLOB = "/boot/loader/entries/*.conf"
KERNEL_CMDLINE = "/etc/kernel/cmdline"
DEFAULT_GRUB = "/etc/default/grub"


def key_of(arg):
    if arg.startswith("video=") and ":" in arg:
        return arg[:arg.index(":") + 1]
    return arg.split("=", 1)[0] + ("=" if "=" in arg else "")


def apply(tokens, op, args):
    out = list(tokens)
    for a in args:
        same = [i for i, t in enumerate(out) if key_of(t) == key_of(a)]
        if op == "set":
            if same:
                out[same.pop(0)] = a      # keep the position of the first one
            else:
                out.append(a)
        for i in reversed(same):
            del out[i]
    return out


def write_atomic(path, text):
    st = os.stat(path)
    tmp = path + ".kargs-tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chown(tmp, st.st_uid, st.st_gid)
    os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, path)


def edit_bls(path, op, args):
    lines = open(path).read().split("\n")
    changed = False
    for i, line in enumerate(lines):
        if line.startswith("options "):
            old = line[len("options "):].split()
            new = apply(old, op, args)
            if new != old:
                lines[i] = "options " + " ".join(new)
                changed = True
    if changed:
        write_atomic(path, "\n".join(lines))
    return changed


def edit_kernel_cmdline(path, op, args):
    text = open(path).read()
    old = text.split()
    new = apply(old, op, args)
    if new != old:
        write_atomic(path, " ".join(new) + "\n")
        return True
    return False


GRUB_RE = re.compile(r'^(GRUB_CMDLINE_LINUX=)(["\']?)(.*?)\2\s*$')


def edit_default_grub(path, op, args):
    lines = open(path).read().split("\n")
    changed = False
    for i, line in enumerate(lines):
        m = GRUB_RE.match(line)
        if m:
            old = m.group(3).split()
            new = apply(old, op, args)
            if new != old:
                lines[i] = '%s"%s"' % (m.group(1), " ".join(new))
                changed = True
    if changed:
        write_atomic(path, "\n".join(lines))
    return changed


def main(argv):
    if len(argv) < 2 or argv[0] not in ("set", "remove"):
        print(__doc__.split("Usage:")[1].strip(), file=sys.stderr)
        return 64
    op, rest = argv[0], argv[1:]
    skip_rescue = "--skip-rescue" in rest
    args = [a for a in rest if a != "--skip-rescue"]

    entries = sorted(glob.glob(BLS_GLOB))
    if not entries:
        print("kargs: no boot entries in %s" % os.path.dirname(BLS_GLOB), file=sys.stderr)
        return 1
    changed = []
    for path in entries:
        if skip_rescue and "rescue" in os.path.basename(path):
            continue
        if edit_bls(path, op, args):
            changed.append(path)
    if os.path.exists(KERNEL_CMDLINE) and edit_kernel_cmdline(KERNEL_CMDLINE, op, args):
        changed.append(KERNEL_CMDLINE)
    if os.path.exists(DEFAULT_GRUB) and edit_default_grub(DEFAULT_GRUB, op, args):
        changed.append(DEFAULT_GRUB)
    for path in changed:
        print("    updated %s" % path)
    if not changed:
        print("    already up to date")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
