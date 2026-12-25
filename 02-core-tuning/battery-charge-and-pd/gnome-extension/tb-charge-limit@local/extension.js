import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {QuickMenuToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const HELPER_PATH = '/usr/local/sbin/tb-charge-ctl';
const PD_HELPER_PATH = '/usr/local/sbin/tb-usb-pd';
const POLL_INTERVAL_OPEN_SEC = 15;

const ChargeLimitToggle = GObject.registerClass(
class ChargeLimitToggle extends QuickMenuToggle {
    _init(onSelectMode, onQuickToggle, onToggleReverseCharge) {
        super._init({
            title: '充电保护',
            subtitle: '读取中…',
            iconName: 'battery-level-80-charging-symbolic',
            toggleMode: false,
        });

        this._onSelectMode = onSelectMode;
        this._onQuickToggle = onQuickToggle;
        this._onToggleReverseCharge = onToggleReverseCharge;

        this.menu.setHeader('battery-level-80-charging-symbolic', '硬件电池保护与 USB-PD', '控制 SM8650 硬件停充阈值、PD 功率与反向供电');

        this._statusItem = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
        this._statusLabel = new St.Label({
            text: '正在读取电池硬件状态…',
            style_class: 'tb-charge-qs-status',
            x_expand: true,
        });
        this._statusLabel.clutter_text.line_wrap = true;
        this._statusItem.add_child(this._statusLabel);
        this.menu.addMenuItem(this._statusItem);

        this._metaItem = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
        this._metaLabel = new St.Label({
            text: '',
            style_class: 'tb-charge-qs-meta',
            x_expand: true,
        });
        this._metaLabel.clutter_text.line_wrap = true;
        this._metaItem.add_child(this._metaLabel);
        this.menu.addMenuItem(this._metaItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._deskItem = new PopupMenu.PopupMenuItem('桌面护电（80% 停充 · 70% 回充）');
        this._deskItem.connect('activate', () => this._onSelectMode('desk'));
        this.menu.addMenuItem(this._deskItem);

        this._coolItem = new PopupMenu.PopupMenuItem('低温慢充（80% 上限 · 限流 3A）');
        this._coolItem.connect('activate', () => this._onSelectMode('cool'));
        this.menu.addMenuItem(this._coolItem);

        this._limit90Item = new PopupMenu.PopupMenuItem('平衡模式（90% 停充 · 85% 回充）');
        this._limit90Item.connect('activate', () => this._onSelectMode('limit90'));
        this.menu.addMenuItem(this._limit90Item);

        this._fullItem = new PopupMenu.PopupMenuItem('出行满充（100% 充满）');
        this._fullItem.connect('activate', () => this._onSelectMode('full'));
        this.menu.addMenuItem(this._fullItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._reverseItem = new PopupMenu.PopupMenuItem('USB-C 反向供电（8860mAh 充电宝模式）');
        this._reverseItem.connect('activate', () => this._onToggleReverseCharge());
        this.menu.addMenuItem(this._reverseItem);

        this.connect('clicked', () => this._onQuickToggle());
    }

    syncState(state, pdState, busy) {
        if (busy) {
            this.subtitle = '切换中…';
            this._statusLabel.text = '正在向 PMIC Glink 下发充电/USB-PD 策略…';
            return;
        }

        const mode = state.mode || 'unset';
        const isProtected = mode === 'desk' || mode === 'cool' || mode === 'limit90' || mode.startsWith('custom-');
        const isSourcing = pdState && pdState.power_role === 'source';
        this.checked = isProtected || isSourcing;

        if (isSourcing) {
            this.subtitle = '反向供电中';
            this.iconName = 'battery-level-80-symbolic';
        } else if (mode === 'desk') {
            this.subtitle = '护电 80%';
            this.iconName = 'battery-level-80-charging-symbolic';
        } else if (mode === 'cool') {
            this.subtitle = '慢充 80% · 3A';
            this.iconName = 'battery-level-80-charging-symbolic';
        } else if (mode === 'limit90') {
            this.subtitle = '平衡 90%';
            this.iconName = 'battery-level-90-charging-symbolic';
        } else if (mode === 'full') {
            this.subtitle = '满充 100%';
            this.iconName = 'battery-level-100-charged-symbolic';
        } else if (mode.startsWith('custom-')) {
            this.subtitle = `限充 ${state.end_threshold || state.configured_end || 80}%`;
            this.iconName = 'battery-level-80-charging-symbolic';
        } else {
            this.subtitle = '未激活';
            this.iconName = 'battery-good-symbolic';
        }

        const cap = state.capacity >= 0 ? `${state.capacity}%` : '--';
        const st = state.status || 'Unknown';
        let pdText = '';
        if (pdState && pdState.partner_connected) {
            if (isSourcing) {
                pdText = ` · USB-C 反向对外供电中`;
            } else if (pdState.usb_voltage_v > 0) {
                const proto = pdState.ucsi_usb_type || pdState.usb_type || 'USB';
                pdText = ` · ${proto} ${pdState.usb_voltage_v.toFixed(1)}V/${pdState.usb_power_w.toFixed(1)}W`;
            }
        }
        this._statusLabel.text = `电量 ${cap} (${st})${pdText} · 阈值 ${state.start_threshold || 0}%–${state.end_threshold || 0}%`;
        this._metaLabel.text = `电压 ${state.voltage_v || 0}V · 温度 ${state.temp_c || 0}°C · 限流 ${((state.charge_current_limit_ma || 0) / 1000).toFixed(1)}A · 循环 ${state.cycle_count || 0} 次`;

        this._deskItem.setOrnament(mode === 'desk' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._coolItem.setOrnament(mode === 'cool' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._limit90Item.setOrnament(mode === 'limit90' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._fullItem.setOrnament(mode === 'full' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._reverseItem.setOrnament(isSourcing ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._reverseItem.label.text = isSourcing
            ? '关闭 USB-C 反向供电（恢复正常受电）'
            : '开启 USB-C 反向供电（给手机/耳机充电）';
    }
});

const ChargeLimitIndicator = GObject.registerClass(
class ChargeLimitIndicator extends SystemIndicator {
    _init() {
        super._init();
        this._state = {mode: 'unset', capacity: -1};
        this._pdState = null;
        this._busy = false;
        this._destroyed = false;
        this._pollId = 0;
        this._lastRawJson = null;
        this._lastPdJson = null;
        this._qsMenu = Main.panel.statusArea.quickSettings?.menu ?? null;
        this._qsOpenId = 0;
        this._toggleMenuOpenId = 0;

        this._toggle = new ChargeLimitToggle(
            mode => this._setMode(mode),
            () => this._quickToggle(),
            () => this._toggleReverseCharge()
        );
        this.quickSettingsItems.push(this._toggle);

        this._toggleMenuOpenId = this._toggle.menu.connect('open-state-changed', (_m, isOpen) => {
            if (isOpen && !this._busy)
                this._refresh();
            this._syncMenuPolling();
        });
        if (this._qsMenu) {
            this._qsOpenId = this._qsMenu.connect('open-state-changed', (_m, isOpen) => {
                if (isOpen && !this._busy)
                    this._refresh();
                this._syncMenuPolling();
            });
        }

        // Stage 14: zero background Python subprocess forks while Quick Settings is closed.
        this._refresh();
    }

    _stopPolling() {
        if (this._pollId) {
            GLib.Source.remove(this._pollId);
            this._pollId = 0;
        }
    }

    _syncMenuPolling() {
        const isOpen = Boolean(this._qsMenu?.isOpen || this._toggle?.menu?.isOpen);
        if (!isOpen || this._destroyed) {
            this._stopPolling();
            return;
        }
        if (!this._pollId) {
            this._pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, POLL_INTERVAL_OPEN_SEC, () => {
                if (this._destroyed || !(this._qsMenu?.isOpen || this._toggle?.menu?.isOpen)) {
                    this._pollId = 0;
                    return GLib.SOURCE_REMOVE;
                }
                if (!this._busy)
                    this._refresh();
                return GLib.SOURCE_CONTINUE;
            });
        }
    }

    _quickToggle() {
        if (this._busy)
            return;
        const mode = this._state.mode || 'unset';
        if (mode === 'desk' || mode === 'cool' || mode === 'limit90')
            this._setMode('full');
        else
            this._setMode('desk');
    }

    _refresh() {
        if (!GLib.file_test(HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            this._toggle.syncState({mode: 'unset', capacity: -1, status: '等待部署 Phase 1'}, null, false);
            return;
        }
        try {
            const proc = Gio.Subprocess.new(
                [HELPER_PATH, 'status'],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE
            );
            proc.communicate_utf8_async(null, null, (p, res) => {
                if (this._destroyed)
                    return;
                try {
                    const [ok, stdout] = p.communicate_utf8_finish(res);
                    const trimmed = ok && stdout ? stdout.trim() : '';
                    if (trimmed && trimmed !== this._lastRawJson) {
                        this._state = JSON.parse(trimmed);
                        this._lastRawJson = trimmed;
                        this._toggle.syncState(this._state, this._pdState, this._busy);
                    }
                } catch (e) {
                    logError(e, 'ChargeLimitIndicator: parse error');
                }
            });
        } catch (e) {
            logError(e, 'ChargeLimitIndicator: status error');
        }

        if (GLib.file_test(PD_HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            try {
                const pdProc = Gio.Subprocess.new(
                    [PD_HELPER_PATH, 'status'],
                    Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE
                );
                pdProc.communicate_utf8_async(null, null, (p, res) => {
                    if (this._destroyed)
                        return;
                    try {
                        const [ok, stdout] = p.communicate_utf8_finish(res);
                        const trimmed = ok && stdout ? stdout.trim() : '';
                        if (trimmed && trimmed !== this._lastPdJson) {
                            this._pdState = JSON.parse(trimmed);
                            this._lastPdJson = trimmed;
                            this._toggle.syncState(this._state, this._pdState, this._busy);
                        }
                    } catch (e) {
                        logError(e, 'ChargeLimitIndicator: pd parse error');
                    }
                });
            } catch (e) {
                logError(e, 'ChargeLimitIndicator: pd status error');
            }
        }
    }

    _toggleReverseCharge() {
        if (this._busy)
            return;
        if (!GLib.file_test(PD_HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            Main.notify('USB-PD 工具未部署', '请先运行 sudo bash opt_20261224_wave2/apply_wave2_system.sh');
            return;
        }
        const target = (this._pdState && this._pdState.power_role === 'source') ? 'sink' : 'source';
        this._busy = true;
        this._lastPdJson = null;
        this._toggle.syncState(this._state, this._pdState, true);
        try {
            const proc = Gio.Subprocess.new(
                ['sudo', '-n', PD_HELPER_PATH, target],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE
            );
            proc.communicate_utf8_async(null, null, (p, res) => {
                if (this._destroyed)
                    return;
                this._busy = false;
                try {
                    const [_ok, stdout, stderr] = p.communicate_utf8_finish(res);
                    if (p.get_successful()) {
                        if (stdout && stdout.trim())
                            this._pdState = JSON.parse(stdout.trim());
                        Main.notify(
                            'TB710FU USB-C 供电角色',
                            target === 'source' ? '已开启反向供电（充电宝模式）' : '已切回正常受电模式'
                        );
                    } else {
                        Main.notify('USB-C 反向供电切换失败', (stderr || '').trim() || '对端设备可能不支持 PD 角色互换');
                    }
                } catch (e) {
                    Main.notify('USB-PD 切换异常', e.message);
                }
                this._toggle.syncState(this._state, this._pdState, false);
                this._refresh();
            });
        } catch (e) {
            this._busy = false;
            Main.notify('USB-PD 切换异常', e.message);
            this._toggle.syncState(this._state, this._pdState, false);
        }
    }

    _setMode(mode) {
        if (this._busy)
            return;
        if (!GLib.file_test(HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            Main.notify('电池保护未部署', '请先运行 sudo bash phase1_p0/apply_phase1.sh');
            return;
        }
        this._busy = true;
        this._lastRawJson = null;
        this._toggle.syncState(this._state, this._pdState, true);
        try {
            const proc = Gio.Subprocess.new(
                ['sudo', '-n', HELPER_PATH, 'set', mode],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE
            );
            proc.communicate_utf8_async(null, null, (p, res) => {
                if (this._destroyed)
                    return;
                this._busy = false;
                try {
                    const [_ok, stdout, stderr] = p.communicate_utf8_finish(res);
                    if (p.get_successful()) {
                        if (stdout && stdout.trim())
                            this._state = JSON.parse(stdout.trim());
                        const labels = {
                            desk: '已启用桌面护电：80% 硬件停充 / 70% 回充',
                            cool: '已启用低温慢充：80% 上限 · 限流 3.0A',
                            limit90: '已切换平衡模式：90% 停充 / 85% 回充',
                            full: '已切换出行满充：允许充至 100%',
                        };
                        Main.notify('TB710FU 充电保护', labels[mode] || `已切换至 ${mode}`);
                    } else {
                        Main.notify('充电保护切换失败', (stderr || '').trim() || '需要 sudo 免密权限');
                    }
                } catch (e) {
                    Main.notify('充电保护异常', e.message);
                }
                this._toggle.syncState(this._state, this._pdState, false);
                this._refresh();
            });
        } catch (e) {
            this._busy = false;
            Main.notify('充电保护异常', e.message);
            this._toggle.syncState(this._state, this._pdState, false);
        }
    }

    destroy() {
        this._destroyed = true;
        if (this._toggle?.menu && this._toggleMenuOpenId) {
            this._toggle.menu.disconnect(this._toggleMenuOpenId);
            this._toggleMenuOpenId = 0;
        }
        if (this._qsMenu && this._qsOpenId) {
            this._qsMenu.disconnect(this._qsOpenId);
            this._qsOpenId = 0;
        }
        this._qsMenu = null;
        this._stopPolling();
        this._toggle?.destroy();
        this._toggle = null;
        super.destroy();
    }
});

export default class ChargeLimitExtension extends Extension {
    enable() {
        this._indicator = new ChargeLimitIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }
}
