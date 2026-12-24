import Clutter from 'gi://Clutter';
import {
    inspectEventNode,
    isPogoFoldDisabled,
    scanExternalKeyboards,
    GjsOskKeyboardPolicy,
    defaultSysfsIo,
} from '../extension/keyboardPolicy.js';

function assert(cond, msg) {
    if (!cond)
        throw new Error(`ASSERTION FAILED: ${msg}`);
}

class MockSeat {
    constructor(devices = []) {
        this._devices = devices;
        this._nextId = 1;
        this._handlers = new Map();
    }
    connect(sig, fn) {
        const id = this._nextId++;
        this._handlers.set(id, { sig, fn });
        return id;
    }
    disconnect(id) {
        this._handlers.delete(id);
    }
    emit(sig, ...args) {
        for (const { sig: s, fn } of [...this._handlers.values()]) {
            if (s === sig)
                fn(this, ...args);
        }
    }
    list_devices() {
        return this._devices;
    }
    handlerCount() {
        return this._handlers.size;
    }
}

function makeMockIo({ links = {}, files = {}, events = [] } = {}) {
    return {
        readLink: p => links[p] ?? null,
        readText: p => (Object.prototype.hasOwnProperty.call(files, p) ? files[p] : null),
        listInputEvents: () => [...events],
    };
}

const FULL_KEYS = '3f00733fff 0 0 130ff38b17d007 fffffffffffffffe';

// 1. Device classification tests
{
    const io = makeMockIo({
        events: ['event0', 'event3', 'event7', 'event8', 'event9', 'event10', 'event11', 'event12'],
        links: {
            '/sys/class/input/event0': '../../devices/platform/gpio-keys/input/input0/event0',
            '/sys/class/input/event3': '../../devices/virtual/input/input3/event3',
            '/sys/class/input/event7': '../../devices/virtual/misc/uhid/0005:0000:0000.0001/input/input7/event7',
            '/sys/class/input/event8': '../../devices/virtual/misc/uhid/0005:0000:0000.0001/input/input8/event8',
            '/sys/class/input/event9': '../../devices/platform/soc@0/usb1/1-1/input/input9/event9',
            '/sys/class/input/event10': '../../devices/virtual/input/input10/event10',
            '/sys/class/input/event11': '../../devices/virtual/input/input11/event11',
            '/sys/class/input/event12': '../../devices/platform/soc@0/usb1/1-2/input/input12/event12',
        },
        files: {
            // gpio-keys
            '/sys/class/input/event0/device/name': 'gpio-keys\n',
            '/sys/class/input/event0/device/id/bustype': '0019\n',
            '/sys/class/input/event0/device/capabilities/key': '8000000000000 0\n',
            // touchscreen
            '/sys/class/input/event3/device/name': 'NVTCapacitiveTouchScreen\n',
            '/sys/class/input/event3/device/id/bustype': '001c\n',
            '/sys/class/input/event3/device/capabilities/key': '800 0 0\n',
            // Bluetooth HID Keyboard (UHID) -> MUST MATCH
            '/sys/class/input/event7/device/name': 'Bluetooth HID Keyboard\n',
            '/sys/class/input/event7/device/id/bustype': '0005\n',
            '/sys/class/input/event7/device/capabilities/key': FULL_KEYS,
            // Bluetooth HID Mouse -> MUST NOT MATCH
            '/sys/class/input/event8/device/name': 'Bluetooth HID Mouse\n',
            '/sys/class/input/event8/device/id/bustype': '0005\n',
            '/sys/class/input/event8/device/capabilities/key': '1f0000 0 0 0 0\n',
            // USB keyboard without literal "Keyboard" in name (e.g. Keychron K3) -> MUST MATCH
            '/sys/class/input/event9/device/name': 'Keychron K3\n',
            '/sys/class/input/event9/device/id/bustype': '0003\n',
            '/sys/class/input/event9/device/capabilities/key': FULL_KEYS,
            // Lenovo Pogo keyboard (BUS_HOST 0x19) -> MUST MATCH
            '/sys/class/input/event10/device/name': 'Lenovo Keyboard Pack For Yoga Tab Keyboard\n',
            '/sys/class/input/event10/device/id/bustype': '0019\n',
            '/sys/class/input/event10/device/id/vendor': '17ef\n',
            '/sys/class/input/event10/device/id/product': '61ba\n',
            '/sys/class/input/event10/device/phys': 'input/lenovo_kb\n',
            '/sys/class/input/event10/device/capabilities/key': FULL_KEYS,
            // Virtual uinput keyboard under /devices/virtual/input/ -> MUST NOT MATCH
            '/sys/class/input/event11/device/name': 'RustDesk Virtual Keyboard\n',
            '/sys/class/input/event11/device/id/bustype': '0003\n',
            '/sys/class/input/event11/device/capabilities/key': FULL_KEYS,
            // Gaming mouse secondary macro HID -> MUST NOT MATCH
            '/sys/class/input/event12/device/name': 'Logitech G502 Gaming Mouse Keyboard\n',
            '/sys/class/input/event12/device/id/bustype': '0003\n',
            '/sys/class/input/event12/device/capabilities/key': FULL_KEYS,
        },
    });

    assert(inspectEventNode('event0', null, io) === null, 'gpio-keys must not match');
    assert(inspectEventNode('event3', null, io) === null, 'touchscreen must not match');
    assert(inspectEventNode('event7', null, io)?.isPogo === false, 'Bluetooth HID Keyboard must match');
    assert(inspectEventNode('event8', null, io) === null, 'Bluetooth HID Mouse must not match');
    assert(inspectEventNode('event9', null, io)?.name === 'Keychron K3', 'Keychron USB keyboard must match');
    assert(inspectEventNode('event10', null, io)?.isPogo === true, 'Lenovo Pogo must match as isPogo=true');
    assert(inspectEventNode('event11', null, io) === null, 'virtual uinput keyboard must not match');
    assert(inspectEventNode('event12', null, io) === null, 'gaming mouse keyboard must not match');

    const scanned = scanExternalKeyboards(null, io);
    assert(scanned.length === 3, `expected 3 external keyboards, got ${scanned.length}`);
}

// 2. Pogo fold/unfold + Quick Settings manual override + hotplug transitions
{
    const files = {
        '/sys/class/input/event10/device/name': 'Lenovo Keyboard Pack For Yoga Tab Keyboard\n',
        '/sys/class/input/event10/device/id/bustype': '0019\n',
        '/sys/class/input/event10/device/id/vendor': '17ef\n',
        '/sys/class/input/event10/device/id/product': '61ba\n',
        '/sys/class/input/event10/device/phys': 'input/lenovo_kb\n',
        '/sys/class/input/event10/device/capabilities/key': FULL_KEYS,
    };
    const links = {
        '/sys/class/input/event10': '../../devices/virtual/input/input10/event10',
    };
    const events = [];
    const io = makeMockIo({ links, files, events });
    const seat = new MockSeat();
    const transitions = [];
    const policy = new GjsOskKeyboardPolicy({
        seat,
        io,
        onStateChange: st => transitions.push(st),
    });
    policy.enable();

    // No external keyboard attached -> never suppressed
    assert(!policy.hasActiveExternalKeyboard(), 'initially no external keyboard');
    assert(!policy.shouldSuppressAutoOpen(false), 'no keyboard + toggle OFF -> allow auto open');
    assert(!policy.shouldSuppressAutoOpen(true), 'no keyboard + toggle ON -> allow auto open');

    // Attach Pogo keyboard -> suppressed when toggle OFF, allowed when toggle ON
    events.push('event10');
    seat.emit('device-added');
    assert(policy.hasActiveExternalKeyboard(), 'attached Pogo should be active');
    assert(transitions.length === 1 && transitions[0].attached === true, 'attach transition fires');
    assert(policy.shouldSuppressAutoOpen(false) === true, 'Pogo + toggle OFF -> suppress');
    assert(policy.shouldSuppressAutoOpen(true) === false, 'Pogo + toggle ON -> allow');

    // Fold Pogo keyboard back -> treated as inactive immediately
    files['/run/tb710fu-pogo-fold-event10/state'] = 'input10 disabled\n';
    assert(isPogoFoldDisabled('event10', links['/sys/class/input/event10'], io) === true, 'fold disabled detected');
    assert(policy.hasActiveExternalKeyboard() === false, 'folded Pogo must not suppress');
    assert(policy.shouldSuppressAutoOpen(false) === false, 'folded Pogo + toggle OFF -> allow');
    assert(transitions.length === 2 && transitions[1].detached === true, 'fold triggers detached transition');

    // Unfold Pogo back -> active again
    files['/run/tb710fu-pogo-fold-event10/state'] = 'input10 enabled\n';
    assert(policy.hasActiveExternalKeyboard() === true, 'unfolded Pogo should be active');
    assert(policy.shouldSuppressAutoOpen(false) === true, 'unfolded Pogo + toggle OFF -> suppress');

    // Physical key event check (Pogo vs virtual keyboard)
    const pogoKeyEvent = {
        type: () => Clutter.EventType.KEY_PRESS,
        get_source_device: () => ({
            get_device_node: () => '/dev/input/event10',
            get_device_name: () => 'Lenovo Keyboard Pack For Yoga Tab Keyboard',
        }),
    };
    const virtualKeyEvent = {
        type: () => Clutter.EventType.KEY_PRESS,
        get_source_device: () => ({
            get_device_node: () => null,
            get_device_name: () => 'Virtual keyboard device for seat',
        }),
    };
    assert(policy.isPhysicalKeyEvent(pogoKeyEvent) === true, 'Pogo key event must be detected');
    assert(policy.isPhysicalKeyEvent(virtualKeyEvent) === false, 'virtual OSK key event must NOT be physical');

    policy.disable();
    assert(seat.handlerCount() === 0, 'disable must disconnect seat handlers');
}

// 3. Portable live sysfs sanity check (ensures non-keyboard devices never leak into scan)
{
    const live = scanExternalKeyboards(null, defaultSysfsIo);
    const names = live.map(d => `${d.event}:${d.name}`);
    print(`LIVE_EXTERNAL_KEYBOARDS=${JSON.stringify(names)}`);
    assert(
        !live.some(d => /mouse|touchscreen|pen|gpio|pwrkey|headset/i.test(d.name)),
        `non-keyboard leaked into live scan: ${JSON.stringify(names)}`
    );
}

print('ALL_KEYBOARD_POLICY_TESTS_PASSED');
