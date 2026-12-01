// SPDX-License-Identifier: GPL-2.0-or-later
//
// OSK Backspace Fix: works around two bugs in the GNOME Shell 51 on-screen
// keyboard (js/ui/keyboard.js).
//
// 1. Holding the delete key starts continuous deletion from the key's
//    long-press gesture, but deletion is only stopped by the key's "released"
//    signal, which comes from a click. Once the long press has been
//    recognised the click is cancelled, so lifting the finger never stops it:
//    the text keeps being deleted, and so does anything typed afterwards. In
//    fields where the keyboard sends a real BackSpace instead (terminals, a
//    word that is still being composed, no input-method focus) the key stays
//    pressed and auto-repeats, with the error bell once the field is empty.
//    Only another tap on delete stops it. Upstream: gnome-shell issue #7485.
//    Fix: stop deleting when the long-press gesture ends or is cancelled.
//
// 2. When the keyboard is destroyed (GNOME does that whenever touch mode
//    ends, for example when a convertible leaves tablet mode), two handlers
//    it connected to the global input method with plain connect() stay
//    behind: the auto-capitalisation one and, if deletion was running, the
//    deletion one. The first logs "has been already disposed" errors on text
//    changes from then on; the second would keep deleting text until GNOME
//    Shell restarts. Fix: disconnect both when the keyboard is destroyed.
//
// This relies on private fields of keyboard.js, hence the exact
// shell-version in metadata.json. It also stays enabled on the lock screen
// ("unlock-dialog" session mode), where the on-screen keyboard is used to type
// the password; it adds no UI there.

import Clutter from 'gi://Clutter';
import GLib from 'gi://GLib';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import {Keyboard} from 'resource:///org/gnome/shell/ui/keyboard.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const DELETE_ICON = 'osk-delete-symbolic';

// Disconnects what a destroyed keyboard left connected to Main.inputMethod.
function releaseLeftovers(keyboard) {
    if (keyboard._surroundingTextId) {
        Main.inputMethod.disconnect(keyboard._surroundingTextId);
        keyboard._surroundingTextId = 0;
    }

    const controller = keyboard._keyboardController;
    if (!controller)
        return;

    if (controller._surroundingUpdateId) {
        Main.inputMethod.disconnect(controller._surroundingUpdateId);
        controller._surroundingUpdateId = 0;
    }
    if (controller._surroundingUpdateTimeoutId) {
        GLib.source_remove(controller._surroundingUpdateTimeoutId);
        controller._surroundingUpdateTimeoutId = 0;
    }
    // A BackSpace still held by the virtual keyboard device is released when
    // the controller disposes of that device.
    controller._deleteEnabled = false;
}

function findDeleteKeys(actor, found = []) {
    if (actor.keyButton && actor._icon?.icon_name === DELETE_ICON)
        found.push(actor);
    for (const child of actor.get_children())
        findDeleteKeys(child, found);
    return found;
}

export default class OskBackspaceFix extends Extension {
    enable() {
        this._gestures = new Map(); // long-press gesture -> its handler ids
        this._keyboards = new Map(); // keyboard -> its destroy handler id

        const hook = keyboard => this._hookKeyboard(keyboard);
        const origUpdateLayout = Keyboard.prototype._updateLayout;
        this._origUpdateLayout = origUpdateLayout;
        Keyboard.prototype._updateLayout = function (...args) {
            const ret = origUpdateLayout.apply(this, args);
            hook(this);
            return ret;
        };

        const keyboard = Main.keyboard?._keyboard;
        if (keyboard)
            this._hookKeyboard(keyboard);
    }

    disable() {
        Keyboard.prototype._updateLayout = this._origUpdateLayout;
        this._origUpdateLayout = null;

        for (const [gesture, ids] of this._gestures)
            ids.forEach(id => gesture.disconnect(id));
        this._gestures = null;

        for (const [keyboard, id] of this._keyboards)
            keyboard.disconnect(id);
        this._keyboards = null;
    }

    _hookKeyboard(keyboard) {
        if (!this._keyboards.has(keyboard)) {
            const id = keyboard.connect('destroy', () => {
                this._keyboards?.delete(keyboard);
                releaseLeftovers(keyboard);
            });
            this._keyboards.set(keyboard, id);
        }

        if (!keyboard._currentLayout)
            return;

        for (const key of findDeleteKeys(keyboard._currentLayout)) {
            const gesture = key.keyButton.get_actions()
                .find(a => a instanceof Clutter.LongPressGesture);
            if (!gesture || this._gestures.has(gesture))
                continue;

            const stop = () => keyboard._keyboardController?.toggleDelete(false);
            this._gestures.set(gesture, [
                gesture.connect('end', stop),
                gesture.connect('cancel', stop),
            ]);
            key.keyButton.connect('destroy', () => this._gestures?.delete(gesture));
        }
    }
}
