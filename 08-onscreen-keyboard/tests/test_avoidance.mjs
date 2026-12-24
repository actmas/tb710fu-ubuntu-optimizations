import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import {
    isAvoidableWindow,
    computeAvoidanceGeometry,
    GjsOskWindowAvoidance,
} from '../extension/avoidance.js';

function assert(cond, msg) {
    if (!cond)
        throw new Error(`ASSERTION FAILED: ${msg}`);
}

class SignalHost {
    constructor() {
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
    handlerCount() {
        return this._handlers.size;
    }
}

class MockWindow extends SignalHost {
    constructor({ x, y, width, height, maximized = 0, fullscreen = false, type = Meta.WindowType.NORMAL, monitor = 0, autoSizeChanged = true }) {
        super();
        this._rect = { x, y, width, height };
        this._maximized = maximized;
        this._fullscreen = fullscreen;
        this._type = type;
        this._monitor = monitor;
        this._autoSizeChanged = autoSizeChanged;
        this.moves = [];
        this.maximizeCalls = 0;
        this.unmaximizeCalls = 0;
    }
    is_override_redirect() { return false; }
    is_skip_taskbar() { return false; }
    is_fullscreen() { return this._fullscreen; }
    get_window_type() { return this._type; }
    allows_move() { return true; }
    get_monitor() { return this._monitor; }
    get_frame_rect() { return { ...this._rect }; }
    get_maximize_flags() { return this._maximized; }
    move_resize_frame(_userOp, x, y, width, height) {
        this._rect = { x, y, width, height };
        this.moves.push({ op: 'move_resize', x, y, width, height });
    }
    move_frame(_userOp, x, y) {
        this._rect = { ...this._rect, x, y };
        this.moves.push({ op: 'move', x, y });
    }
    unmaximize() {
        this.unmaximizeCalls++;
        this._maximized = 0;
        if (this._autoSizeChanged) {
            GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 10, () => {
                this.emit('size-changed');
            });
        }
    }
    maximize() {
        this.maximizeCalls++;
        this._maximized = Meta.MaximizeFlags.BOTH;
    }
}

function makeHarness({ enableDrag = true } = {}) {
    const monitor = { x: 0, y: 0, width: 1600, height: 1000 };
    const display = new SignalHost();
    display.focus_window = null;
    display.get_monitor_geometry = () => ({ ...monitor });

    const layoutManager = new SignalHost();
    layoutManager.primaryIndex = 0;
    layoutManager.primaryMonitor = { ...monitor };
    layoutManager.monitors = [{ ...monitor }];
    layoutManager.getWorkAreaForMonitor = () => ({ x: 0, y: 32, width: 1600, height: 968 });

    const sessionMode = new SignalHost();
    sessionMode.isLocked = false;
    sessionMode.currentMode = 'user';
    sessionMode.parentMode = 'user';

    let laterId = 1;
    const laters = {
        add(_type, fn) {
            const id = laterId++;
            GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 5, () => fn());
            return id;
        },
        remove() {},
    };

    const Main = {
        layoutManager,
        sessionMode,
        panel: { visible: true, height: 32 },
    };
    const globalObj = {
        display,
        compositor: { get_laters: () => laters },
    };
    const ext = {
        settings: {
            get_boolean: key => (key === 'enable-drag' ? enableDrag : false),
        },
    };
    const avoidance = new GjsOskWindowAvoidance(ext, { Main, global: globalObj });
    avoidance.enable();
    return { avoidance, display, layoutManager, sessionMode, monitor };
}

function waitMs(ms) {
    const loop = new GLib.MainLoop(null, false);
    GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, ms, () => loop.quit());
    loop.run();
}

// 1. Pure geometry tests
{
    const monitor = { x: 0, y: 0, width: 1600, height: 1000 };
    const kbBottom = { x: 183, y: 646, width: 1234, height: 328 };

    // 1a. Maximized window -> shrinks to fit cleanly above kbTop - 10
    const g1 = computeAvoidanceGeometry({
        saved: { x: 0, y: 32, width: 1600, height: 968, maximized: Meta.MaximizeFlags.BOTH },
        kbRect: kbBottom,
        monitor,
        panelHeight: 32,
    });
    assert(g1.action === 'adjust', 'maximized should adjust');
    assert(g1.y === 32 && g1.height === 604, `expected y=32,h=604 got y=${g1.y},h=${g1.height}`);
    assert(g1.y + g1.height === 636, 'bottom should sit 10px above kbTop 646');

    // 1b. Medium floating window near bottom -> shifts up without shrinking
    const g2 = computeAvoidanceGeometry({
        saved: { x: 300, y: 500, width: 800, height: 420, maximized: 0 },
        kbRect: kbBottom,
        monitor,
        panelHeight: 32,
    });
    assert(g2.action === 'adjust', 'bottom-overlapping floating should adjust');
    assert(g2.height === 420 && g2.y === 216, `expected y=216,h=420 got y=${g2.y},h=${g2.height}`);

    // 1c. Small window already above keyboard -> untouched
    const g3 = computeAvoidanceGeometry({
        saved: { x: 100, y: 60, width: 700, height: 450, maximized: 0 },
        kbRect: kbBottom,
        monitor,
        panelHeight: 32,
    });
    assert(g3.action === 'none', 'non-overlapping top window should be none');

    // 1d. Keyboard dragged to top half -> restore
    const g4 = computeAvoidanceGeometry({
        saved: { x: 0, y: 32, width: 1600, height: 968, maximized: Meta.MaximizeFlags.BOTH },
        kbRect: { x: 183, y: 40, width: 1234, height: 328 },
        monitor,
        panelHeight: 32,
    });
    assert(g4.action === 'restore', 'top-half keyboard should restore');

    // 1e. Portrait mode maximized window
    const g5 = computeAvoidanceGeometry({
        saved: { x: 0, y: 32, width: 1000, height: 1568, maximized: Meta.MaximizeFlags.BOTH },
        kbRect: { x: 20, y: 1145, width: 960, height: 439 },
        monitor: { x: 0, y: 0, width: 1000, height: 1600 },
        panelHeight: 32,
    });
    assert(g5.action === 'adjust' && g5.y === 32 && g5.height === 1103, `portrait unexpected: ${JSON.stringify(g5)}`);

    // 1f. Fullscreen window ignored
    const fsWin = new MockWindow({ x: 0, y: 0, width: 1600, height: 1000, fullscreen: true });
    assert(!isAvoidableWindow(fsWin, 0), 'fullscreen must not be avoided');
}

// 2. Stateful Wayland unmaximize + resize + drag-to-top restore + drag-back-to-bottom + close restore
{
    const { avoidance, display } = makeHarness({ enableDrag: true });
    const win = new MockWindow({ x: 0, y: 32, width: 1600, height: 968, maximized: Meta.MaximizeFlags.BOTH });
    display.focus_window = win;
    const kbBottom = { x: 183, y: 646, width: 1234, height: 328 };

    avoidance.onKeyboardOpen(kbBottom, 0);
    assert(win.unmaximizeCalls === 1, 'should unmaximize maximized Wayland window');
    assert(avoidance.isAdjusting(), 'should report adjusting during Wayland unmaximize');
    waitMs(60);
    assert(win.get_frame_rect().height === 604 && win.get_frame_rect().y === 32,
        `after unmaximize commit expected y=32,h=604 got ${JSON.stringify(win.get_frame_rect())}`);

    // Drag floating keyboard to top -> should restore immediately
    avoidance.onKeyboardMoved({ x: 183, y: 40, width: 1234, height: 328 }, 0);
    assert(win.maximizeCalls === 1, 'dragging keyboard to top must call maximize()');
    waitMs(240);
    assert(win.get_frame_rect().height === 968,
        'dragging keyboard to top must restore maximized window height');

    // Drag keyboard back to bottom -> re-avoids cleanly
    avoidance.onKeyboardMoved(kbBottom, 0);
    waitMs(60);
    assert(win.get_frame_rect().height === 604, 'dragging back to bottom should re-avoid');

    // Simulate Electron min-height clamp (+55px taller than applied) -> close MUST still restore!
    win._rect.height = 659;
    avoidance.onKeyboardClose(false);
    waitMs(280);
    assert(win.maximizeCalls >= 2 && win.get_frame_rect().height === 968,
        'closing keyboard must restore maximized window even with height clamp');
    avoidance.disable();
    assert(display.handlerCount() === 0, 'disable must disconnect all signals');
}

// 2b. monitors-changed while avoided maximizes cleanly into new orientation
{
    const { avoidance, display, layoutManager } = makeHarness({ enableDrag: true });
    const win = new MockWindow({ x: 0, y: 32, width: 1600, height: 968, maximized: Meta.MaximizeFlags.BOTH });
    display.focus_window = win;
    avoidance.onKeyboardOpen({ x: 183, y: 646, width: 1234, height: 328 }, 0);
    waitMs(60);
    assert(win.get_frame_rect().height === 604, 'should avoid before rotation');
    layoutManager.emit('monitors-changed');
    assert(win.maximizeCalls === 1, 'rotation must re-maximize without stale coords');
    avoidance.disable();
}

// 3. Fallback timer when unmaximize does NOT emit size-changed
{
    const { avoidance, display } = makeHarness({ enableDrag: true });
    const win = new MockWindow({
        x: 0, y: 32, width: 1600, height: 968,
        maximized: Meta.MaximizeFlags.BOTH,
        autoSizeChanged: false,
    });
    display.focus_window = win;
    avoidance.onKeyboardOpen({ x: 183, y: 646, width: 1234, height: 328 }, 0);
    waitMs(320);
    assert(win.get_frame_rect().height === 604,
        `fallback unmaximize timer should apply avoidance, got ${JSON.stringify(win.get_frame_rect())}`);
    avoidance.onKeyboardClose(true);
    waitMs(240);
    assert(win.maximizeCalls >= 1 && win.get_frame_rect().height === 968, 'immediate close should restore');
    avoidance.disable();
}

// 4. App-switch while keyboard open restores Window A and avoids Window B; unmanaged window safely clears
{
    const { avoidance, display } = makeHarness({ enableDrag: true });
    const winA = new MockWindow({ x: 200, y: 500, width: 800, height: 420, maximized: 0 });
    const winB = new MockWindow({ x: 300, y: 480, width: 900, height: 440, maximized: 0 });
    display.focus_window = winA;
    avoidance.onKeyboardOpen({ x: 183, y: 646, width: 1234, height: 328 }, 0);
    assert(winA.get_frame_rect().y === 216, `winA expected y=216 got ${winA.get_frame_rect().y}`);

    display.focus_window = winB;
    display.emit('notify::focus-window');
    waitMs(180);
    assert(winA.get_frame_rect().y === 500, `winA should restore to 500 got ${winA.get_frame_rect().y}`);
    assert(winB.get_frame_rect().y === 196, `winB expected y=196 got ${winB.get_frame_rect().y}`);

    // Closing winB while avoided should not crash on keyboard close
    winB.emit('unmanaged');
    avoidance.onKeyboardClose(true);
    avoidance.disable();
}

// 5. enable-drag=false defers to GJS-OSK native nonDragBlocker struts
{
    const { avoidance, display } = makeHarness({ enableDrag: false });
    const win = new MockWindow({ x: 0, y: 32, width: 1600, height: 968, maximized: Meta.MaximizeFlags.BOTH });
    display.focus_window = win;
    avoidance.onKeyboardOpen({ x: 183, y: 646, width: 1234, height: 328 }, 0);
    assert(win.unmaximizeCalls === 0 && win.moves.length === 0, 'enable-drag=false should defer to native struts');
    avoidance.disable();
}

print('ALL_AVOIDANCE_TESTS_PASSED');
