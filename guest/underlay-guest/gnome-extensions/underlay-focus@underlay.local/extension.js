// Reports the focused window's app class to the Underlay desk helper on the
// session bus. The helper translates Command shortcuts for the focused app
// and keeps terminals on their own Ctrl+C interrupt.
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';

const SERVICE = 'org.underlay.Window';
const PATH = '/org/underlay/Window';
const IFACE = 'org.underlay.Window';

export default class UnderlayFocusExtension extends Extension {
    enable() {
        this._lastClass = null;
        this._focusId = global.display.connect('notify::focus-window', () => this._report(false));
        this._watchId = Gio.bus_watch_name(
            Gio.BusType.SESSION,
            SERVICE,
            Gio.BusNameWatcherFlags.NONE,
            () => this._report(true),
            () => {});
        this._report(false);
    }

    disable() {
        if (this._focusId) {
            global.display.disconnect(this._focusId);
            this._focusId = 0;
        }
        if (this._watchId) {
            Gio.bus_unwatch_name(this._watchId);
            this._watchId = 0;
        }
        this._lastClass = null;
    }

    _report(force) {
        const window = global.display.focus_window;
        const cls = window
            ? (window.get_wm_class() || window.get_gtk_application_id() || window.get_sandboxed_app_id() || '')
            : '';
        if (!force && cls === this._lastClass)
            return;
        this._lastClass = cls;
        try {
            Gio.DBus.session.call(
                SERVICE, PATH, IFACE, 'ActiveApp',
                new GLib.Variant('(s)', [cls]),
                null, Gio.DBusCallFlags.NO_AUTO_START, 1000, null,
                (connection, result) => {
                    try {
                        connection.call_finish(result);
                    } catch (e) {
                        // The desk helper is not running; the next focus change
                        // or name watch will report again.
                        this._lastClass = null;
                    }
                });
        } catch (e) {
            // No session bus yet, or the helper is not there.
            this._lastClass = null;
        }
    }
}
