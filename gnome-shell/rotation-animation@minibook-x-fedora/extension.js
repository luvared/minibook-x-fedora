// SPDX-License-Identifier: GPL-2.0-or-later
//
// Rotation Animation: animates automatic screen rotation in GNOME Shell.
//
// Mutter applies a new orientation synchronously inside its iio-sensor-proxy
// callback, so once the screen has turned the old picture is gone and there
// is nothing left to animate. This extension therefore keeps mutter's own
// auto-rotation locked (org.gnome.settings-daemon.peripherals.touchscreen
// orientation-lock = true) and watches the accelerometer itself. When the
// device turns it:
//   1. paints the current screen into a texture and covers the screen with it,
//   2. unlocks mutter for a moment, so mutter claims the sensor, reads the new
//      orientation and applies the rotation exactly as it normally would,
//   3. locks mutter again as soon as the monitors have changed, and
//   4. turns the snapshot from its old angle to upright while it fades out,
//      over a black backdrop that fades out too and reveals the new layout.
//
// While the extension is enabled the user's own lock lives in its settings.
// The Auto Rotate quick toggle and the "Lock Screen Rotation" search action
// are redirected to it, and the system key gets the user's value back when
// the extension is disabled (for example when the screen locks).

import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Mtk from 'gi://Mtk';
import St from 'gi://St';

import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as SystemActions from 'resource:///org/gnome/shell/misc/systemActions.js';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const TOUCH_SCHEMA = 'org.gnome.settings-daemon.peripherals.touchscreen';
const LOCK_KEY = 'orientation-lock';
const LOCK_ACTION_ID = 'lock-orientation';

const SENSOR_NAME = 'net.hadess.SensorProxy';
const SENSOR_PATH = '/net/hadess/SensorProxy';

const DISPLAY_CONFIG_NAME = 'org.gnome.Mutter.DisplayConfig';
const DISPLAY_CONFIG_PATH = '/org/gnome/Mutter/DisplayConfig';

// Same mapping as meta_orientation_to_transform() in mutter, in quarter turns
// (one quarter turn = MTK_MONITOR_TRANSFORM_90).
const ORIENTATION_QUARTERS = new Map([
    ['normal', 0],
    ['left-up', 1],
    ['bottom-up', 2],
    ['right-up', 3],
]);

// How long to wait for mutter to rotate after unlocking it.
const ROTATION_TIMEOUT_MS = 1000;
// Delay before re-checking the orientation after the screen wakes up.
const WAKE_DELAY_MS = 600;

const LOG_PREFIX = 'Rotation Animation';

const mod4 = n => ((n % 4) + 4) % 4;

function isCancelled(error) {
    return error instanceof GLib.Error &&
        error.matches(Gio.IOErrorEnum, Gio.IOErrorEnum.CANCELLED);
}

// Logical transform (0-3) of the monitor that contains the built-in panel,
// from a org.gnome.Mutter.DisplayConfig.GetCurrentState reply.
function builtinTransform(reply) {
    const [, monitors, logicalMonitors] = reply.recursiveUnpack();
    const builtin = monitors.find(([, , props]) => props['is-builtin'])?.[0]?.[0];
    if (!builtin)
        return null;

    const logical = logicalMonitors.find(([, , , , , specs]) =>
        specs.some(([connector]) => connector === builtin));
    const transform = logical?.[3];
    return Number.isInteger(transform) && transform >= 0 && transform <= 3
        ? transform : null;
}

export default class RotationAnimationExtension extends Extension {
    enable() {
        this._settings = this.getSettings();
        this._touchSettings = new Gio.Settings({schema_id: TOUCH_SCHEMA});
        this._monitorManager = global.backend.get_monitor_manager();
        this._systemActions = SystemActions.getDefault();
        this._cancellable = new Gio.Cancellable();

        this._sensorConnection = null;
        this._sensorWatchId = 0;
        this._sensorProxy = null;
        this._sensorCancellable = null;
        this._claimState = 'released'; // 'released' | 'claiming' | 'claimed'

        this._currentTransform = null;
        this._stateSerial = 0;
        this._stateRefreshPending = false;
        this._syncAfterRefresh = false;
        this._learnQuarters = null;

        this._rotation = null;
        this._skip = null;
        this._toggle = null;
        this._toggleRetryId = 0;
        this._relockId = 0;
        this._lockFixId = 0;
        this._wakeId = 0;

        // Take over the system lock. If the shell went away while we owned
        // it (crash, log out), the user's value is already in our settings.
        if (!this._settings.get_boolean('managing')) {
            this._settings.set_boolean('orientation-locked',
                this._touchSettings.get_boolean(LOCK_KEY));
            this._settings.set_boolean('managing', true);
        }
        this._userLocked = this._settings.get_boolean('orientation-locked');
        this._mutterLockWanted = true;
        this._writeMutterLock();

        this._touchSettings.connectObject(`changed::${LOCK_KEY}`,
            () => this._onSystemLockChanged(), this);
        this._monitorManager.connectObject(
            'monitors-changed', () => this._onMonitorsChanged(),
            'notify::panel-orientation-managed', () => this._onManagedChanged(),
            this);
        try {
            this._monitorManager.connectObject('power-save-mode-changed',
                () => this._onPowerSaveChanged(), this);
        } catch (e) {
            console.debug(`${LOG_PREFIX}: no power-save-mode-changed signal: ${e.message}`);
        }

        this._patchSystemActions();
        if (!this._tryPatchToggle()) {
            // The quick settings indicators are created asynchronously at
            // startup; wait for the Auto Rotate toggle to appear.
            let tries = 0;
            this._toggleRetryId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, 250, () => {
                if (this._tryPatchToggle() || ++tries >= 80) {
                    this._toggleRetryId = 0;
                    return GLib.SOURCE_REMOVE;
                }
                return GLib.SOURCE_CONTINUE;
            });
        }

        this._openSensorConnection();

        this._refreshState();
    }

    disable() {
        if (this._sensorWatchId)
            Gio.bus_unwatch_name(this._sensorWatchId);
        this._sensorWatchId = 0;
        if (this._claimState !== 'released')
            this._release();
        this._onSensorVanished();
        // Closing our private connection also drops our claim in
        // iio-sensor-proxy, in case the release above is not sent in time.
        this._sensorConnection?.close(null, null);
        this._sensorConnection = null;

        if (this._rotation)
            this._finishRotation(this._rotation, false);

        for (const id of ['_toggleRetryId', '_relockId', '_lockFixId', '_wakeId']) {
            if (this[id])
                GLib.source_remove(this[id]);
            this[id] = 0;
        }

        this._cancellable.cancel();
        this._cancellable = null;

        this._monitorManager.disconnectObject(this);
        this._touchSettings.disconnectObject(this);

        // Hand auto-rotation back to mutter with the user's choice, then put
        // the shell's own toggle and search action back on the system key.
        this._touchSettings.set_boolean(LOCK_KEY, this._userLocked);
        this._settings.set_boolean('managing', false);
        this._unpatchToggle();
        this._unpatchSystemActions();

        this._settings = null;
        this._touchSettings = null;
        this._monitorManager = null;
        this._systemActions = null;
    }

    // ---- The user's lock and the shell UI --------------------------------

    _setUserLocked(locked) {
        if (this._userLocked === locked)
            return;

        this._userLocked = locked;
        this._skip = null;
        this._settings.set_boolean('orientation-locked', locked);
        this._updateLockUi();
        this._syncClaim();
        if (!locked)
            this._syncOrientation();
    }

    _updateLockUi() {
        this._systemActions._updateOrientationLockStatus();
        if (this._toggle)
            this._toggle.checked = !this._userLocked;
    }

    _patchSystemActions() {
        const actions = this._systemActions;

        actions._updateOrientationLockStatus = () => {
            const locked = this._userLocked;
            const action = actions._actions.get(LOCK_ACTION_ID);
            if (action) {
                action.name = locked
                    ? C_('search-result', 'Unlock Screen Rotation')
                    : C_('search-result', 'Lock Screen Rotation');
                action.iconName = locked
                    ? 'rotation-locked-symbolic'
                    : 'rotation-allowed-symbolic';
            }
            actions.notify('orientation-lock-icon');
        };

        actions.activateLockOrientation = () => {
            if (!actions._actions.get(LOCK_ACTION_ID)?.available)
                throw new Error('The lock-orientation action is not available!');
            this._setUserLocked(!this._userLocked);
        };

        actions._updateOrientationLockStatus();
    }

    _unpatchSystemActions() {
        const actions = this._systemActions;
        delete actions._updateOrientationLockStatus;
        delete actions.activateLockOrientation;
        actions._updateOrientationLockStatus();
    }

    _tryPatchToggle() {
        const quickSettings = Main.panel.statusArea.quickSettings;
        const toggle = quickSettings?._autoRotate?.quickSettingsItems?.[0];
        if (!toggle?._settings)
            return false;

        // The toggle shows the inverse of the system key; show ours instead.
        Gio.Settings.unbind(toggle, 'checked');
        toggle.checked = !this._userLocked;
        this._toggle = toggle;
        return true;
    }

    _unpatchToggle() {
        if (!this._toggle)
            return;

        this._toggle._settings.bind(LOCK_KEY, this._toggle, 'checked',
            Gio.SettingsBindFlags.INVERT_BOOLEAN);
        this._toggle = null;
    }

    // ---- Mutter's lock ----------------------------------------------------

    _writeMutterLock() {
        if (this._touchSettings.get_boolean(LOCK_KEY) !== this._mutterLockWanted)
            this._touchSettings.set_boolean(LOCK_KEY, this._mutterLockWanted);
    }

    _relockMutter() {
        if (this._relockId) {
            GLib.source_remove(this._relockId);
            this._relockId = 0;
        }
        this._mutterLockWanted = true;
        this._writeMutterLock();
    }

    _scheduleRelock() {
        if (this._relockId)
            return;

        // Not from inside mutter's own monitors-changed emission.
        this._relockId = GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
            this._relockId = 0;
            this._relockMutter();
            return GLib.SOURCE_REMOVE;
        });
    }

    _onSystemLockChanged() {
        const value = this._touchSettings.get_boolean(LOCK_KEY);
        if (value === this._mutterLockWanted)
            return;

        // Someone else (a keyboard shortcut, gsettings, an older shell
        // component) changed the key: take it as a request to lock or unlock
        // auto-rotation, and put the key back the way we need it.
        this._setUserLocked(value);
        if (!this._lockFixId) {
            this._lockFixId = GLib.idle_add(GLib.PRIORITY_DEFAULT, () => {
                this._lockFixId = 0;
                this._writeMutterLock();
                return GLib.SOURCE_REMOVE;
            });
        }
    }

    // ---- Accelerometer ----------------------------------------------------

    // iio-sensor-proxy keeps one claim per D-Bus client (unique bus name).
    // Mutter runs in this same process and uses the shared system bus
    // connection, so on that connection mutter's ReleaseAccelerometer (sent
    // every time we lock it again after a rotation) would drop our claim as
    // well, and no further orientation changes would reach us. Use a private
    // connection so that our claim is our own.
    _openSensorConnection() {
        const cancellable = this._cancellable;
        let address;
        try {
            address = Gio.dbus_address_get_for_bus_sync(Gio.BusType.SYSTEM, null);
        } catch (e) {
            console.error(`${LOG_PREFIX}: no system bus address: ${e.message}`);
            return;
        }

        Gio.DBusConnection.new_for_address(address,
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT |
            Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            null, cancellable, (_source, result) => {
                let connection;
                try {
                    connection = Gio.DBusConnection.new_for_address_finish(result);
                } catch (e) {
                    if (!isCancelled(e))
                        console.error(`${LOG_PREFIX}: could not connect to the system bus: ${e.message}`);
                    return;
                }
                if (cancellable.is_cancelled()) {
                    connection.close(null, null);
                    return;
                }

                connection.set_exit_on_close(false);
                this._sensorConnection = connection;
                this._sensorWatchId = Gio.bus_watch_name_on_connection(connection,
                    SENSOR_NAME, Gio.BusNameWatcherFlags.NONE,
                    () => this._onSensorAppeared(),
                    () => this._onSensorVanished());
            });
    }

    _onSensorAppeared() {
        if (this._sensorCancellable || !this._sensorConnection)
            return;

        const cancellable = new Gio.Cancellable();
        this._sensorCancellable = cancellable;
        Gio.DBusProxy.new(this._sensorConnection, Gio.DBusProxyFlags.NONE,
            null, SENSOR_NAME, SENSOR_PATH, SENSOR_NAME, cancellable,
            (_source, result) => {
                let proxy;
                try {
                    proxy = Gio.DBusProxy.new_finish(result);
                } catch (e) {
                    if (!isCancelled(e))
                        console.error(`${LOG_PREFIX}: no sensor proxy: ${e.message}`);
                    return;
                }
                if (this._sensorCancellable !== cancellable)
                    return;

                this._sensorProxy = proxy;
                proxy.connectObject('g-properties-changed',
                    (_proxy, changed) => this._onSensorPropertiesChanged(changed),
                    this);
                this._syncClaim();
            });
    }

    _onSensorVanished() {
        this._sensorCancellable?.cancel();
        this._sensorCancellable = null;
        this._sensorProxy?.disconnectObject(this);
        this._sensorProxy = null;
        this._claimState = 'released';
    }

    _onSensorPropertiesChanged(changed) {
        const props = changed.deepUnpack();
        if ('HasAccelerometer' in props)
            this._syncClaim();
        if ('AccelerometerOrientation' in props && this._claimState === 'claimed')
            this._syncOrientation();
    }

    _hasAccelerometer() {
        return this._sensorProxy?.get_cached_property('HasAccelerometer')?.unpack() ?? false;
    }

    _orientationQuarters() {
        const value = this._sensorProxy?.get_cached_property('AccelerometerOrientation')?.unpack();
        return ORIENTATION_QUARTERS.get(value) ?? null;
    }

    _wantClaim() {
        return this._sensorProxy !== null &&
            this._hasAccelerometer() &&
            !this._userLocked &&
            this._monitorManager.get_panel_orientation_managed();
    }

    _syncClaim() {
        if (this._wantClaim()) {
            if (this._claimState === 'released')
                this._claim();
        } else if (this._claimState !== 'released') {
            this._release();
        }
    }

    _claim() {
        const proxy = this._sensorProxy;
        this._claimState = 'claiming';
        proxy.call('ClaimAccelerometer', null, Gio.DBusCallFlags.NONE, -1,
            this._sensorCancellable, (_proxy, result) => {
                try {
                    proxy.call_finish(result);
                } catch (e) {
                    if (isCancelled(e))
                        return;
                    console.error(`${LOG_PREFIX}: could not claim the accelerometer: ${e.message}`);
                    if (this._sensorProxy === proxy && this._claimState === 'claiming')
                        this._claimState = 'released';
                    return;
                }
                if (this._sensorProxy !== proxy || this._claimState !== 'claiming')
                    return;

                this._claimState = 'claimed';
                this._fetchOrientation();
            });
    }

    _release() {
        this._claimState = 'released';
        this._sensorProxy?.call('ReleaseAccelerometer', null,
            Gio.DBusCallFlags.NONE, -1, null, (proxy, result) => {
                try {
                    proxy.call_finish(result);
                } catch (e) {
                    console.debug(`${LOG_PREFIX}: release failed: ${e.message}`);
                }
            });
    }

    // iio-sensor-proxy does not send PropertiesChanged to clients that have
    // not claimed the sensor, so read the orientation once after claiming
    // (mutter does the same).
    _fetchOrientation() {
        const proxy = this._sensorProxy;
        proxy.get_connection().call(SENSOR_NAME, SENSOR_PATH,
            'org.freedesktop.DBus.Properties', 'Get',
            new GLib.Variant('(ss)', [SENSOR_NAME, 'AccelerometerOrientation']),
            new GLib.VariantType('(v)'), Gio.DBusCallFlags.NO_AUTO_START, -1,
            this._sensorCancellable, (connection, result) => {
                let reply;
                try {
                    reply = connection.call_finish(result);
                } catch (e) {
                    if (!isCancelled(e))
                        console.error(`${LOG_PREFIX}: could not read the orientation: ${e.message}`);
                    return;
                }
                if (this._sensorProxy !== proxy)
                    return;

                proxy.set_cached_property('AccelerometerOrientation',
                    reply.get_child_value(0).get_variant());
                this._syncOrientation();
            });
    }

    // ---- Display state ----------------------------------------------------

    _refreshState() {
        const serial = ++this._stateSerial;
        this._stateRefreshPending = true;
        Gio.DBus.session.call(DISPLAY_CONFIG_NAME, DISPLAY_CONFIG_PATH,
            DISPLAY_CONFIG_NAME, 'GetCurrentState', null, null,
            Gio.DBusCallFlags.NONE, -1, this._cancellable,
            (connection, result) => {
                let transform = null;
                try {
                    transform = builtinTransform(connection.call_finish(result));
                } catch (e) {
                    if (isCancelled(e))
                        return;
                    console.error(`${LOG_PREFIX}: could not read the display state: ${e.message}`);
                }
                if (serial !== this._stateSerial)
                    return;

                this._stateRefreshPending = false;
                this._currentTransform = transform;
                this._learnOffset();
                if (this._syncAfterRefresh) {
                    this._syncAfterRefresh = false;
                    this._syncOrientation();
                }
            });
    }

    // After mutter has rotated for a known orientation, the difference
    // between the two tells how the panel is mounted.
    _learnOffset() {
        const quarters = this._learnQuarters;
        this._learnQuarters = null;
        if (quarters === null || this._currentTransform === null)
            return;

        const offset = mod4(quarters - this._currentTransform);
        if (this._settings.get_int('panel-offset') !== offset)
            this._settings.set_int('panel-offset', offset);
    }

    _predictTransform(quarters) {
        const offset = this._settings.get_int('panel-offset');
        return offset < 0 ? null : mod4(quarters - offset);
    }

    _onMonitorsChanged() {
        const rotation = this._rotation;
        if (rotation && !rotation.rotated) {
            rotation.rotated = true;
            this._scheduleRelock();
            this._currentTransform = rotation.target;
            this._learnQuarters = rotation.quarters;
            this._animate(rotation);
        }
        this._refreshState();
    }

    _onManagedChanged() {
        this._skip = null;
        const managed = this._monitorManager.get_panel_orientation_managed();

        // Leaving tablet mode: mutter turns the panel back to its normal
        // transform right after this notification, so the old picture can
        // still be captured here.
        if (!managed && !this._rotation && !this._stateRefreshPending &&
            this._currentTransform !== null && this._currentTransform !== 0)
            this._startRotation(null, 0, () => {});

        this._syncClaim();
        if (managed && this._claimState === 'claimed')
            this._syncOrientation();
    }

    _onPowerSaveChanged() {
        // While the screen is off mutter does not track the sensor, so a
        // turn made in that time is applied once the screen is back on.
        if (this._wakeId)
            GLib.source_remove(this._wakeId);
        this._wakeId = GLib.timeout_add(GLib.PRIORITY_DEFAULT, WAKE_DELAY_MS, () => {
            this._wakeId = 0;
            this._skip = null;
            this._syncOrientation();
            return GLib.SOURCE_REMOVE;
        });
    }

    // ---- Rotation ---------------------------------------------------------

    _syncOrientation() {
        if (this._rotation)
            return; // checked again when the current one ends
        if (this._claimState !== 'claimed' || this._userLocked ||
            !this._monitorManager.get_panel_orientation_managed())
            return;
        if (this._stateRefreshPending) {
            this._syncAfterRefresh = true;
            return;
        }

        const quarters = this._orientationQuarters();
        if (quarters === null)
            return;

        const target = this._predictTransform(quarters);
        if (target !== null && target === this._currentTransform)
            return;
        if (this._skip?.quarters === quarters &&
            this._skip?.transform === this._currentTransform)
            return;

        this._startRotation(quarters, target, () => {
            this._mutterLockWanted = false;
            this._writeMutterLock();
        });
    }

    // `trigger` makes mutter rotate; `target` is the expected logical
    // transform, or null if it is not known.
    _startRotation(quarters, target, trigger) {
        const [width, height] = global.stage.get_size();
        const rotation = {
            quarters,
            target,
            from: this._currentTransform,
            width,
            height,
            overlay: null,
            backdrop: null,
            snapshot: null,
            rotated: false,
            timeoutId: 0,
        };
        this._rotation = rotation;

        if (Main.layoutManager.monitors.length === 1) {
            try {
                this._createOverlay(rotation);
            } catch (e) {
                console.error(`${LOG_PREFIX}: could not take a snapshot: ${e.message}`);
                this._destroyOverlay(rotation);
            }
        }

        rotation.timeoutId = GLib.timeout_add(GLib.PRIORITY_DEFAULT,
            ROTATION_TIMEOUT_MS, () => {
                rotation.timeoutId = 0;
                if (!rotation.rotated) {
                    // Mutter had nothing to do; do not try this again until
                    // something changes.
                    this._skip = {quarters, transform: this._currentTransform};
                    this._finishRotation(rotation);
                }
                return GLib.SOURCE_REMOVE;
            });

        trigger();
    }

    _createOverlay(rotation) {
        const uiGroup = Main.layoutManager.uiGroup;
        const {width, height} = rotation;
        const scale = Main.layoutManager.monitors[0].geometry_scale;
        const content = global.stage.paint_to_content(
            new Mtk.Rectangle({x: 0, y: 0, width, height}),
            scale, global.stage.get_color_state(), Clutter.PaintFlag.NO_CURSORS);

        const overlay = new Clutter.Actor({
            name: 'rotation-animation-overlay',
            width,
            height,
        });
        const backdrop = new St.Widget({
            style: 'background-color: black;',
            width,
            height,
        });
        const snapshot = new Clutter.Actor({content, width, height});
        overlay.add_child(backdrop);
        overlay.add_child(snapshot);

        uiGroup.add_child(overlay);
        uiGroup.set_child_above_sibling(overlay, null);
        global.compositor.disable_unredirect();
        Object.assign(rotation, {overlay, backdrop, snapshot});
    }

    _destroyOverlay(rotation) {
        if (rotation.overlay) {
            rotation.overlay.destroy();
            global.compositor.enable_unredirect();
        }
        rotation.overlay = null;
        rotation.backdrop = null;
        rotation.snapshot = null;
    }

    _animate(rotation) {
        const {overlay, backdrop, snapshot} = rotation;
        if (!overlay) {
            this._finishRotation(rotation);
            return;
        }

        const [width, height] = global.stage.get_size();
        overlay.set_size(width, height);
        backdrop.set_size(width, height);
        snapshot.set_pivot_point(0.5, 0.5);
        snapshot.set_position((width - rotation.width) / 2,
            (height - rotation.height) / 2);

        // Quarter turns from the old logical transform to the new one, if
        // known and consistent with how the screen size changed.
        let turns = null;
        if (rotation.target !== null && rotation.from !== null)
            turns = mod4(rotation.target - rotation.from);
        const oldLandscape = rotation.width > rotation.height;
        const newLandscape = width > height;
        if (turns !== null && rotation.width !== rotation.height &&
            (turns % 2 === 1) !== (oldLandscape !== newLandscape))
            turns = null;

        const duration = this._settings.get_int('duration');
        const done = () => this._finishRotation(rotation);

        if (turns === null || turns === 0) {
            // Direction unknown: fade in from black.
            snapshot.hide();
            backdrop.ease({
                opacity: 0,
                duration: duration * 0.6,
                mode: Clutter.AnimationMode.EASE_OUT_QUAD,
                onStopped: done,
            });
            return;
        }

        // Transform k draws the picture k quarter turns counter-clockwise on
        // the panel. To look exactly as before, the old picture must start
        // (new - old) quarter turns clockwise, which is a positive
        // rotation-angle-z in Clutter.
        let angle = [0, 90, 180, -90][turns];
        if (this._settings.get_boolean('invert-direction'))
            angle = -angle;
        const scale = turns % 2 === 1
            ? Math.min(width / rotation.width, height / rotation.height) : 1;

        snapshot.rotation_angle_z = angle;
        snapshot.ease({
            rotation_angle_z: 0,
            scale_x: scale,
            scale_y: scale,
            duration,
            mode: Clutter.AnimationMode.EASE_IN_OUT_CUBIC,
        });
        snapshot.ease({
            opacity: 0,
            delay: duration * 0.35,
            duration: duration * 0.65,
            mode: Clutter.AnimationMode.EASE_IN_QUAD,
        });
        backdrop.ease({
            opacity: 0,
            delay: duration * 0.25,
            duration: duration * 0.75,
            mode: Clutter.AnimationMode.EASE_IN_OUT_QUAD,
            onStopped: done,
        });
    }

    _finishRotation(rotation, resync = true) {
        if (this._rotation !== rotation)
            return;

        this._rotation = null;
        if (rotation.timeoutId) {
            GLib.source_remove(rotation.timeoutId);
            rotation.timeoutId = 0;
        }
        this._destroyOverlay(rotation);
        this._relockMutter();
        if (resync)
            this._syncOrientation();
    }
}
