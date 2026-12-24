import GLib from 'gi://GLib';
import Meta from 'gi://Meta';

const DEFAULT_MARGIN = 10;
const DEFAULT_MIN_HEIGHT = 280;
const BOTTOM_REGION_RATIO = 0.42;

export function isAvoidableWindow(win, monitorIndex = null) {
    if (!win)
        return false;
    try {
        if (typeof win.is_override_redirect === 'function' && win.is_override_redirect())
            return false;
        if (typeof win.is_skip_taskbar === 'function' && win.is_skip_taskbar())
            return false;
        if (typeof win.is_fullscreen === 'function' && win.is_fullscreen())
            return false;
        const type = typeof win.get_window_type === 'function' ? win.get_window_type() : Meta.WindowType.NORMAL;
        if (type !== Meta.WindowType.NORMAL && type !== Meta.WindowType.DIALOG)
            return false;
        if (typeof win.allows_move === 'function' && !win.allows_move())
            return false;
        if (monitorIndex !== null && typeof win.get_monitor === 'function' && win.get_monitor() !== monitorIndex)
            return false;
        return true;
    } catch {
        return false;
    }
}

export function computeAvoidanceGeometry({
    saved,
    kbRect,
    monitor,
    panelHeight = 36,
    margin = DEFAULT_MARGIN,
    minHeight = DEFAULT_MIN_HEIGHT,
}) {
    if (!saved || !kbRect || !monitor)
        return { action: 'none' };
    if (kbRect.height < 40 || kbRect.width < 40)
        return { action: 'none' };

    const kbTop = kbRect.y;
    // If user dragged the floating keyboard into the upper region of the screen,
    // restore any previously shrunk/shifted window so the bottom stays visible.
    if (kbTop < monitor.y + monitor.height * BOTTOM_REGION_RATIO)
        return { action: 'restore' };

    const horizOverlap = saved.x < (kbRect.x + kbRect.width) && (saved.x + saved.width) > kbRect.x;
    const vertOverlap = (saved.y + saved.height) > (kbTop - margin);
    if (!horizOverlap || (!vertOverlap && !saved.maximized))
        return { action: 'none' };

    const safePanel = Math.max(0, Math.min(96, Math.round(panelHeight)));
    const availTop = monitor.y + safePanel;
    const usableHeight = Math.max(minHeight, Math.floor(kbTop - margin - availTop));
    const targetHeight = Math.min(saved.height, usableHeight);
    const targetY = Math.max(availTop, Math.min(saved.y, Math.floor(kbTop - margin - targetHeight)));
    const targetX = saved.x;
    const targetWidth = saved.width;

    const changed = Math.abs(targetY - saved.y) > 2 ||
        Math.abs(targetHeight - saved.height) > 2 ||
        Boolean(saved.maximized);
    if (!changed)
        return { action: 'none' };

    return {
        action: 'adjust',
        x: targetX,
        y: targetY,
        width: targetWidth,
        height: targetHeight,
        availTop,
    };
}

export class GjsOskWindowAvoidance {
    constructor(extension, { Main, global: globalObj }) {
        this._ext = extension;
        this._Main = Main;
        this._global = globalObj;

        this._enabled = false;
        this._kbOpen = false;
        this._kbRect = null;
        this._kbMonitorIndex = 0;

        this._active = false;
        this._window = null;
        this._saved = null;
        this._applied = null;
        this._lastAppWindow = null;

        this._adjusting = false;
        this._adjustingTimer = 0;
        this._unmaximizeId = 0;
        this._unmaximizeLater = 0;
        this._unmaximizeFallbackId = 0;
        this._settleTimer = 0;
        this._restoreTimer = 0;
        this._restoreRetryTimer = 0;
        this._focusTimer = 0;
        this._windowUnmanagedId = 0;

        this._focusSignalId = 0;
        this._monitorSignalId = 0;
        this._sessionSignalId = 0;
    }

    enable() {
        if (this._enabled)
            return;
        this._enabled = true;
        this._trackFocusedApp();

        this._focusSignalId = this._global.display.connect('notify::focus-window', () => {
            this._trackFocusedApp();
            if (!this._enabled || !this._kbOpen)
                return;
            if (this._focusTimer) {
                GLib.source_remove(this._focusTimer);
                this._focusTimer = 0;
            }
            this._focusTimer = GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 120, () => {
                this._focusTimer = 0;
                if (this._enabled && this._kbOpen)
                    this._apply();
            });
        });

        this._monitorSignalId = this._Main.layoutManager.connect('monitors-changed', () => {
            this._onMonitorsChanged();
        });

        this._sessionSignalId = this._Main.sessionMode.connect('updated', () => {
            const mode = this._Main.sessionMode;
            if (mode?.isLocked || (mode?.currentMode !== 'user' && mode?.parentMode !== 'user'))
                this.reset(true);
        });
    }

    disable() {
        if (!this._enabled)
            return;
        this._enabled = false;
        this._kbOpen = false;
        this._kbRect = null;
        this.reset(true);
        this._clearAuxTimers();
        if (this._focusSignalId)
            this._global.display.disconnect(this._focusSignalId);
        if (this._monitorSignalId)
            this._Main.layoutManager.disconnect(this._monitorSignalId);
        if (this._sessionSignalId)
            this._Main.sessionMode.disconnect(this._sessionSignalId);
        this._focusSignalId = 0;
        this._monitorSignalId = 0;
        this._sessionSignalId = 0;
        this._lastAppWindow = null;
    }

    isAdjusting() {
        return this._adjusting || Boolean(this._unmaximizeId || this._unmaximizeLater || this._unmaximizeFallbackId);
    }

    onKeyboardOpen(kbRect, monitorIndex) {
        if (!this._enabled)
            return;
        this._cancelRestoreTimer();
        this._cancelRestoreRetryTimer();
        this._kbOpen = true;
        this._kbRect = kbRect ? { ...kbRect } : null;
        this._kbMonitorIndex = monitorIndex ?? this._Main.layoutManager.primaryIndex ?? 0;
        this._trackFocusedApp();
        this._apply();
    }

    onKeyboardMoved(kbRect, monitorIndex) {
        if (!this._enabled || !this._kbOpen)
            return;
        this._kbRect = kbRect ? { ...kbRect } : null;
        if (monitorIndex !== undefined && monitorIndex !== null)
            this._kbMonitorIndex = monitorIndex;
        this._apply();
    }

    onKeyboardClose(immediate = false) {
        this._kbOpen = false;
        this._kbRect = null;
        if (this._focusTimer) {
            GLib.source_remove(this._focusTimer);
            this._focusTimer = 0;
        }
        this.reset(immediate);
    }

    reset(immediate = false) {
        this._cancelRestoreTimer();
        if (!this._active && !this._window)
            return;
        if (immediate) {
            this._restoreNow();
            return;
        }
        this._restoreTimer = GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 40, () => {
            this._restoreTimer = 0;
            this._restoreNow();
        });
    }

    _clearAuxTimers() {
        if (this._focusTimer) {
            GLib.source_remove(this._focusTimer);
            this._focusTimer = 0;
        }
        if (this._settleTimer) {
            GLib.source_remove(this._settleTimer);
            this._settleTimer = 0;
        }
        if (this._adjustingTimer) {
            GLib.source_remove(this._adjustingTimer);
            this._adjustingTimer = 0;
        }
        this._cancelRestoreRetryTimer();
        this._adjusting = false;
    }

    _cancelRestoreTimer() {
        if (this._restoreTimer) {
            GLib.source_remove(this._restoreTimer);
            this._restoreTimer = 0;
        }
    }

    _cancelRestoreRetryTimer() {
        if (this._restoreRetryTimer) {
            GLib.source_remove(this._restoreRetryTimer);
            this._restoreRetryTimer = 0;
        }
    }

    _onMonitorsChanged() {
        const win = this._window;
        const saved = this._saved;
        this._clearState();
        this._cancelRestoreRetryTimer();
        if (win && saved?.maximized) {
            try {
                win.maximize();
            } catch { }
        }
    }

    _trackFocusedApp() {
        const win = this._global.display.focus_window;
        if (isAvoidableWindow(win))
            this._lastAppWindow = win;
    }

    _resolveTargetWindow(monitorIndex) {
        const focused = this._global.display.focus_window;
        if (isAvoidableWindow(focused, monitorIndex))
            return focused;
        if (isAvoidableWindow(this._lastAppWindow, monitorIndex))
            return this._lastAppWindow;
        return null;
    }

    _getPanelHeight(monitor, monitorIndex) {
        try {
            const wa = this._Main.layoutManager.getWorkAreaForMonitor(monitorIndex);
            if (wa && wa.y > monitor.y && (wa.y - monitor.y) <= 96)
                return wa.y - monitor.y;
        } catch { }
        try {
            if (this._Main.panel && this._Main.panel.visible && this._Main.panel.height > 0)
                return this._Main.panel.height;
        } catch { }
        return 36;
    }

    _setAdjustingGrace(ms = 350) {
        this._adjusting = true;
        if (this._adjustingTimer) {
            GLib.source_remove(this._adjustingTimer);
            this._adjustingTimer = 0;
        }
        this._adjustingTimer = GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, ms, () => {
            this._adjustingTimer = 0;
            this._adjusting = false;
        });
    }

    _attachUnmanaged(win) {
        this._detachUnmanaged();
        if (!win)
            return;
        try {
            this._windowUnmanagedId = win.connect('unmanaged', () => {
                this._clearState();
            });
        } catch {
            this._windowUnmanagedId = 0;
        }
    }

    _detachUnmanaged() {
        if (this._windowUnmanagedId && this._window) {
            try {
                this._window.disconnect(this._windowUnmanagedId);
            } catch { }
        }
        this._windowUnmanagedId = 0;
    }

    _cancelUnmaximize() {
        if (this._unmaximizeId && this._window) {
            try {
                this._window.disconnect(this._unmaximizeId);
            } catch { }
        }
        if (this._unmaximizeLater) {
            try {
                this._global.compositor.get_laters().remove(this._unmaximizeLater);
            } catch { }
        }
        if (this._unmaximizeFallbackId)
            GLib.source_remove(this._unmaximizeFallbackId);
        this._unmaximizeId = 0;
        this._unmaximizeLater = 0;
        this._unmaximizeFallbackId = 0;
    }

    _clearState() {
        this._cancelUnmaximize();
        this._detachUnmanaged();
        this._cancelRestoreTimer();
        if (this._settleTimer) {
            GLib.source_remove(this._settleTimer);
            this._settleTimer = 0;
        }
        this._active = false;
        this._window = null;
        this._saved = null;
        this._applied = null;
    }

    _apply() {
        if (!this._enabled || !this._kbOpen || !this._kbRect)
            return;

        // When drag is disabled, GJS-OSK's native nonDragBlocker adds compositor struts.
        if (this._ext?.settings && !this._ext.settings.get_boolean('enable-drag')) {
            if (this._active)
                this.reset(true);
            return;
        }

        let monitor;
        try {
            monitor = this._Main.layoutManager.monitors[this._kbMonitorIndex] ??
                this._Main.layoutManager.primaryMonitor ??
                this._global.display.get_monitor_geometry(this._kbMonitorIndex);
        } catch {
            return;
        }
        if (!monitor)
            return;

        const win = this._resolveTargetWindow(this._kbMonitorIndex);
        if (!win)
            return;

        if (this._window && this._window !== win)
            this._restoreNow();

        if (this._unmaximizeId || this._unmaximizeLater)
            return;

        let saved = this._saved;
        let isNewTarget = false;
        if (!this._active || this._window !== win) {
            let rect;
            let maximized = 0;
            try {
                rect = win.get_frame_rect();
                maximized = typeof win.get_maximize_flags === 'function' ? win.get_maximize_flags() : 0;
            } catch {
                return;
            }
            saved = { x: rect.x, y: rect.y, width: rect.width, height: rect.height, maximized };
            isNewTarget = true;
        }

        const panelHeight = this._getPanelHeight(monitor, this._kbMonitorIndex);
        const plan = computeAvoidanceGeometry({
            saved,
            kbRect: this._kbRect,
            monitor,
            panelHeight,
        });

        if (plan.action === 'restore' || (plan.action === 'none' && this._active)) {
            if (this._active)
                this._restoreNow();
            return;
        }
        if (plan.action !== 'adjust')
            return;

        if (isNewTarget) {
            this._window = win;
            this._saved = saved;
            this._attachUnmanaged(win);
            if (saved.maximized) {
                this._active = true;
                this._beginUnmaximize(win);
                return;
            }
        }

        if (this._active && this._applied &&
            Math.abs(this._applied.x - plan.x) <= 2 &&
            Math.abs(this._applied.y - plan.y) <= 2 &&
            Math.abs(this._applied.width - plan.width) <= 2 &&
            Math.abs(this._applied.height - plan.height) <= 2) {
            return;
        }

        this._active = true;
        this._applied = { x: plan.x, y: plan.y, width: plan.width, height: plan.height };
        this._setAdjustingGrace(400);

        try {
            win.move_resize_frame(true, plan.x, plan.y, plan.width, plan.height);
        } catch {
            this._clearState();
            return;
        }

        if (this._settleTimer) {
            GLib.source_remove(this._settleTimer);
            this._settleTimer = 0;
        }
        const expectedTop = plan.availTop;
        this._settleTimer = GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 500, () => {
            this._settleTimer = 0;
            if (!this._enabled || !this._kbOpen || !this._active || this._window !== win)
                return;
            try {
                const actual = win.get_frame_rect();
                if (actual.y < expectedTop - 8) {
                    this._setAdjustingGrace(250);
                    win.move_frame(true, plan.x, expectedTop);
                    this._applied.y = expectedTop;
                }
            } catch { }
        });
    }

    _beginUnmaximize(win) {
        this._cancelUnmaximize();
        this._setAdjustingGrace(600);

        const finish = () => {
            this._cancelUnmaximize();
            if (!this._enabled || !this._kbOpen || this._window !== win)
                return;
            const laters = this._global.compositor?.get_laters?.();
            if (laters && Meta.LaterType?.BEFORE_REDRAW !== undefined) {
                this._unmaximizeLater = laters.add(Meta.LaterType.BEFORE_REDRAW, () => {
                    this._unmaximizeLater = 0;
                    if (this._enabled && this._kbOpen && this._window === win)
                        this._apply();
                    return GLib.SOURCE_REMOVE;
                });
            } else {
                this._apply();
            }
        };

        try {
            this._unmaximizeId = win.connect('size-changed', () => {
                if (typeof win.get_maximize_flags === 'function' && win.get_maximize_flags())
                    return;
                finish();
            });
            this._unmaximizeFallbackId = GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 260, () => {
                this._unmaximizeFallbackId = 0;
                finish();
            });
            win.unmaximize();
        } catch {
            this._clearState();
        }
    }

    _restoreNow() {
        const wasUnmaximizing = Boolean(this._unmaximizeId || this._unmaximizeLater || this._unmaximizeFallbackId);
        const win = this._window;
        const saved = this._saved;
        const applied = this._applied;

        this._clearState();
        this._cancelRestoreRetryTimer();
        if (!win || !saved)
            return;

        this._setAdjustingGrace(350);
        try {
            const rect = win.get_frame_rect();
            let monitor = null;
            try {
                monitor = this._global.display.get_monitor_geometry(win.get_monitor());
            } catch { }
            const offscreen = Boolean(monitor && (
                rect.x < monitor.x - 32 ||
                rect.y < monitor.y - 32 ||
                rect.x + rect.width > monitor.x + monitor.width + 32 ||
                rect.y + rect.height > monitor.y + monitor.height + 32
            ));

            if (saved.maximized) {
                const draggedFarAway = Boolean(applied && Math.abs(rect.x - applied.x) > 100);
                if (wasUnmaximizing || !draggedFarAway || offscreen) {
                    win.maximize();
                    this._restoreRetryTimer = GLib.timeout_add_once(GLib.PRIORITY_DEFAULT, 200, () => {
                        this._restoreRetryTimer = 0;
                        if (!this._enabled || this._active)
                            return;
                        try {
                            const nowFlags = typeof win.get_maximize_flags === 'function' ? win.get_maximize_flags() : 0;
                            const nowRect = win.get_frame_rect();
                            if (!nowFlags || nowRect.height < saved.height - 60) {
                                win.move_resize_frame(true, saved.x, saved.y, saved.width, saved.height);
                                GLib.idle_add_once(GLib.PRIORITY_DEFAULT_IDLE, () => {
                                    if (!this._enabled || this._active)
                                        return;
                                    try { win.maximize(); } catch { }
                                });
                            }
                        } catch { }
                    });
                }
            } else {
                const draggedByUser = Boolean(applied && (
                    Math.abs(rect.x - applied.x) > 60 ||
                    Math.abs(rect.y - applied.y) > 100
                ));
                if (wasUnmaximizing || !draggedByUser || offscreen) {
                    win.move_resize_frame(true, saved.x, saved.y, saved.width, saved.height);
                }
            }
        } catch { }
    }
}
