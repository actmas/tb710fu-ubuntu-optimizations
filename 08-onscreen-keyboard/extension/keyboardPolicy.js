// External physical keyboard detection & auto-popup suppression policy for GJS OSK.
// Suppresses automatic OSK pop-up and bottom edge-swipe whenever an active
// external keyboard (Lenovo Pogo when unfolded, USB, or Bluetooth HID)
// is connected, unless the user manually enables the Quick Settings toggle
// (`indicator-enabled`).

import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';

// Q(16), W(17), E(18), ENTER(28), A(30), S(31), Z(44), SPACE(57):
// all live in the lowest 64-bit word of /sys/class/input/eventN/device/capabilities/key.
export const TYPING_MASK =
    (1n << 16n) | (1n << 17n) | (1n << 18n) |
    (1n << 28n) | (1n << 30n) | (1n << 31n) |
    (1n << 44n) | (1n << 57n);

// Non-typing / virtual / system-button devices that may still expose key bits.
// Bluetooth HID keyboards (UHID) are intentionally NOT excluded: they count as external keyboards.
export const NON_KEYBOARD_NAME =
    /rustdesk|uinput|virtual|fake|mouse[ _-]?keyboard|handwriting|pen|pwrkey|power|pmic|consumer control|system control|touchscreen|touchpad|headset|gpio/i;

const LENOVO_POGO_VENDOR = '17ef';
const LENOVO_POGO_PRODUCT = '61ba';
const LENOVO_POGO_PHYS = 'input/lenovo_kb';
const LENOVO_POGO_NAME = 'Lenovo Keyboard Pack For Yoga Tab Keyboard';

export const defaultSysfsIo = {
    readText(path) {
        try {
            const [ok, bytes] = Gio.File.new_for_path(path).load_contents(null);
            if (!ok)
                return null;
            return new TextDecoder().decode(bytes);
        } catch (_e) {
            return null;
        }
    },
    readLink(path) {
        try {
            return GLib.file_read_link(path);
        } catch (_e) {
            return null;
        }
    },
    listInputEvents() {
        const events = [];
        try {
            const dir = Gio.File.new_for_path('/sys/class/input');
            const enumerator = dir.enumerate_children(
                'standard::name',
                Gio.FileQueryInfoFlags.NONE,
                null
            );
            let info;
            while ((info = enumerator.next_file(null)) !== null) {
                const name = info.get_name();
                if (/^event\d+$/.test(name))
                    events.push(name);
            }
            enumerator.close(null);
        } catch (_e) { /* ignore */ }
        return events;
    },
};

function hasTypingCapabilities(capsRaw) {
    if (!capsRaw)
        return false;
    const words = capsRaw.trim().split(/\s+/);
    const last = words.at(-1);
    if (!last || !/^[0-9a-fA-F]+$/.test(last))
        return false;
    try {
        const bits = BigInt(`0x${last}`);
        return (bits & TYPING_MASK) === TYPING_MASK;
    } catch (_e) {
        return false;
    }
}

export function inspectEventNode(eventName, deviceNameHint = null, io = defaultSysfsIo) {
    if (!eventName || !/^event\d+$/.test(eventName))
        return null;

    const base = `/sys/class/input/${eventName}`;
    const target = io.readLink(base);
    if (!target)
        return null;

    const sysName = (io.readText(`${base}/device/name`) ?? '').trim();
    const name = (deviceNameHint || sysName).trim();
    if (!name && !sysName)
        return null;

    if (NON_KEYBOARD_NAME.test(name) || NON_KEYBOARD_NAME.test(sysName))
        return null;
    if ((/\bmouse\b/i.test(name) && !/keyboard/i.test(name)) ||
        (/\bmouse\b/i.test(sysName) && !/keyboard/i.test(sysName)))
        return null;

    const busRaw = (io.readText(`${base}/device/id/bustype`) ?? '').trim();
    const busType = Number.parseInt(busRaw, 16);
    if (Number.isNaN(busType))
        return null;

    if (busType === 0x19) {
        // Lenovo TB710FU magnetic Pogo keyboard registers as BUS_HOST (0x19).
        const vendor = (io.readText(`${base}/device/id/vendor`) ?? '').trim().toLowerCase();
        const product = (io.readText(`${base}/device/id/product`) ?? '').trim().toLowerCase();
        const phys = (io.readText(`${base}/device/phys`) ?? '').trim();
        if (vendor !== LENOVO_POGO_VENDOR ||
            product !== LENOVO_POGO_PRODUCT ||
            phys !== LENOVO_POGO_PHYS ||
            sysName !== LENOVO_POGO_NAME)
            return null;
        if (!hasTypingCapabilities(io.readText(`${base}/device/capabilities/key`)))
            return null;
        return { event: eventName, target, name: sysName, busType, isPogo: true };
    }

    if (busType === 0x03 || busType === 0x05) {
        // Real USB (0x03) or Bluetooth / UHID (0x05) keyboards.
        // Reject uinput/virtual input devices under /devices/virtual/input/.
        // (Bluetooth UHID lives under /devices/virtual/misc/uhid/..., which is allowed.)
        if (target.includes('/devices/virtual/input/'))
            return null;
        if (!hasTypingCapabilities(io.readText(`${base}/device/capabilities/key`)))
            return null;
        return { event: eventName, target, name: name || sysName, busType, isPogo: false };
    }

    return null;
}

export function isPogoFoldDisabled(eventName, target, io = defaultSysfsIo) {
    if (!eventName || !target)
        return false;
    try {
        const inputId = GLib.path_get_basename(GLib.path_get_dirname(target));
        const state = io.readText(`/run/tb710fu-pogo-fold-${eventName}/state`);
        return state !== null && state.trim() === `${inputId} disabled`;
    } catch (_e) {
        return false;
    }
}

export function scanExternalKeyboards(seat = null, io = defaultSysfsIo) {
    const candidates = new Map();
    try {
        for (const device of seat?.list_devices?.() ?? []) {
            const node = device?.get_device_node?.();
            if (!node)
                continue;
            const eventName = GLib.path_get_basename(node);
            if (/^event\d+$/.test(eventName) && !candidates.has(eventName))
                candidates.set(eventName, device.get_device_name?.() ?? null);
        }
    } catch (_e) { /* ignore seat enumeration errors */ }

    for (const eventName of io.listInputEvents()) {
        if (!candidates.has(eventName))
            candidates.set(eventName, null);
    }

    const matched = [];
    for (const [eventName, nameHint] of candidates.entries()) {
        const info = inspectEventNode(eventName, nameHint, io);
        if (info)
            matched.push(info);
    }
    return matched;
}

export class GjsOskKeyboardPolicy {
    constructor({ seat = null, io = defaultSysfsIo, onStateChange = null } = {}) {
        this._seat = seat;
        this._io = io;
        this._onStateChange = onStateChange;
        this._enabled = false;
        this._devices = [];
        this._knownNonKeyboardEvents = new Set();
        this._lastActive = false;
        this._addedId = 0;
        this._removedId = 0;
    }

    enable() {
        if (this._enabled)
            return;
        this._enabled = true;
        if (this._seat?.connect) {
            this._addedId = this._seat.connect('device-added', () => this.refresh(true));
            this._removedId = this._seat.connect('device-removed', () => this.refresh(true));
        }
        this.refresh(false);
    }

    disable() {
        if (!this._enabled)
            return;
        this._enabled = false;
        if (this._seat?.disconnect) {
            if (this._addedId)
                this._seat.disconnect(this._addedId);
            if (this._removedId)
                this._seat.disconnect(this._removedId);
        }
        this._addedId = 0;
        this._removedId = 0;
        this._devices = [];
        this._knownNonKeyboardEvents.clear();
        this._lastActive = false;
    }

    refresh(notify = true) {
        this._devices = scanExternalKeyboards(this._seat, this._io);
        this._knownNonKeyboardEvents.clear();
        const activeDevices = this.getActiveDevices();
        const active = activeDevices.length > 0;
        const wasActive = this._lastActive;
        this._lastActive = active;
        if (notify && active !== wasActive) {
            this._onStateChange?.({
                active,
                attached: active && !wasActive,
                detached: !active && wasActive,
                devices: activeDevices,
            });
        }
        return active;
    }

    hasPogoDevice() {
        return this._devices.some(d => d.isPogo);
    }

    getActiveDevices() {
        return this._devices.filter(
            d => !d.isPogo || !isPogoFoldDisabled(d.event, d.target, this._io)
        );
    }

    hasActiveExternalKeyboard(notifyOnFlip = true) {
        const activeDevices = this.getActiveDevices();
        const active = activeDevices.length > 0;
        if (notifyOnFlip && this._enabled && active !== this._lastActive) {
            const wasActive = this._lastActive;
            this._lastActive = active;
            this._onStateChange?.({
                active,
                attached: active && !wasActive,
                detached: !active && wasActive,
                devices: activeDevices,
            });
        }
        return active;
    }

    shouldSuppressAutoOpen(manualOverrideEnabled) {
        return this.hasActiveExternalKeyboard() && !Boolean(manualOverrideEnabled);
    }

    isPhysicalKeyEvent(event) {
        if (!event || event.type?.() !== Clutter.EventType.KEY_PRESS)
            return false;
        let source = null;
        try {
            source = event.get_source_device?.() ?? null;
        } catch (_e) {
            return false;
        }
        const node = source?.get_device_node?.();
        if (!node)
            return false;
        const eventName = GLib.path_get_basename(node);
        if (!/^event\d+$/.test(eventName))
            return false;

        let dev = this._devices.find(d => d.event === eventName);
        if (!dev) {
            if (this._knownNonKeyboardEvents.has(eventName))
                return false;
            const inspected = inspectEventNode(
                eventName,
                source.get_device_name?.() ?? null,
                this._io
            );
            if (!inspected) {
                this._knownNonKeyboardEvents.add(eventName);
                return false;
            }
            this._devices.push(inspected);
            dev = inspected;
        }
        if (dev.isPogo && isPogoFoldDisabled(dev.event, dev.target, this._io))
            return false;
        return true;
    }
}
