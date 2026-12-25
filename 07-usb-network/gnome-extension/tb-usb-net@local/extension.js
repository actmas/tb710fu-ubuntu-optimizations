import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {QuickMenuToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const HELPER_PATH = '/usr/local/sbin/tb-usb-net.sh';
const POLL_INTERVAL_ACTIVE_SEC = 4;
const POLL_INTERVAL_IDLE_SEC = 30;

const ACTIVE_MODES = new Set(['share', 'client', 'mtp', 'iso', 'disk', 'serial']);

const UsbNetToggle = GObject.registerClass(
class UsbNetToggle extends QuickMenuToggle {
    _init(onSelectMode, onQuickToggle) {
        super._init({
            title: 'USB-C 模式',
            subtitle: '已关闭',
            iconName: 'network-wired-symbolic',
            toggleMode: false,
        });

        this._onSelectMode = onSelectMode;
        this._onQuickToggle = onQuickToggle;

        this.menu.setHeader('network-wired-symbolic', 'USB-C 多功能模式', '网络共享 · 外设联网 · MTP · 虚拟启动盘 · 串口');

        this._statusItem = new PopupMenu.PopupBaseMenuItem({
            reactive: false,
            can_focus: false,
        });
        this._statusLabel = new St.Label({
            text: '正在读取状态…',
            style_class: 'usb-net-qs-status',
            x_expand: true,
        });
        this._statusLabel.clutter_text.line_wrap = true;
        this._statusItem.add_child(this._statusLabel);
        this.menu.addMenuItem(this._statusItem);

        this._warnItem = new PopupMenu.PopupBaseMenuItem({
            reactive: false,
            can_focus: false,
        });
        this._warnLabel = new St.Label({
            text: '',
            style_class: 'usb-net-qs-warn',
            x_expand: true,
        });
        this._warnLabel.clutter_text.line_wrap = true;
        this._warnItem.add_child(this._warnLabel);
        this._warnItem.visible = false;
        this.menu.addMenuItem(this._warnItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._shareItem = new PopupMenu.PopupMenuItem('USB 分享网络（NCM + NAT）');
        this._shareItem.connect('activate', () => this._onSelectMode('share'));
        this.menu.addMenuItem(this._shareItem);

        this._clientItem = new PopupMenu.PopupMenuItem('USB 访问网络（接入手机 / 网卡）');
        this._clientItem.connect('activate', () => this._onSelectMode('client'));
        this.menu.addMenuItem(this._clientItem);

        this._mtpItem = new PopupMenu.PopupMenuItem('USB 文件传输（MTP → /srv/TB710FU-USB）');
        this._mtpItem.connect('activate', () => this._onSelectMode('mtp'));
        this.menu.addMenuItem(this._mtpItem);

        this._isoItem = new PopupMenu.PopupMenuItem('USB 虚拟启动盘（自动挂载 ~/ISO 最新镜像）');
        this._isoItem.connect('activate', () => this._onSelectMode('iso-auto'));
        this.menu.addMenuItem(this._isoItem);

        this._serialItem = new PopupMenu.PopupMenuItem('USB 串口调试（CDC-ACM /dev/ttyGS0）');
        this._serialItem.connect('activate', () => this._onSelectMode('serial'));
        this.menu.addMenuItem(this._serialItem);

        this._offItem = new PopupMenu.PopupMenuItem('关闭');
        this._offItem.connect('activate', () => this._onSelectMode('off'));
        this.menu.addMenuItem(this._offItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        const settingsItem = new PopupMenu.PopupMenuItem('网络设置…');
        settingsItem.connect('activate', () => {
            try {
                Gio.Subprocess.new(['gnome-control-center', 'network'], Gio.SubprocessFlags.NONE);
            } catch (e) {
                logError(e, 'UsbNetToggle: failed to open network settings');
            }
        });
        this.menu.addMenuItem(settingsItem);

        this.connect('clicked', () => this._onQuickToggle());
    }

    syncState(state, busy) {
        const mode = state.mode || 'off';

        if (busy) {
            this.subtitle = '切换中…';
            this.iconName = 'network-wired-acquiring-symbolic';
            this._statusLabel.text = '正在切换 USB-C 角色与 Gadget 功能…';
            this._warnItem.visible = false;
            return;
        }

        const isActive = ACTIVE_MODES.has(mode);
        this.checked = isActive;

        if (mode === 'share') {
            this.iconName = 'network-transmit-symbolic';
            if (state.clients && state.clients.length > 0)
                this.subtitle = `分享中 · ${state.clients.length} 台设备`;
            else
                this.subtitle = state.carrier ? '分享中 · 已连接' : '分享中';

            const parts = [`${state.iface || 'usb0'} (${state.ip || '10.42.43.1'})`];
            if (state.clients && state.clients.length > 0)
                parts.push(`客户端: ${state.clients.join(', ')}`);
            else if (state.carrier)
                parts.push('链路已连，等待客户端获取 IP');
            else
                parts.push('等待连接电脑或其他设备');
            this._statusLabel.text = parts.join(' · ');
            this._warnItem.visible = false;
        } else if (mode === 'client') {
            this.iconName = 'network-receive-symbolic';
            if (state.iface && state.ip) {
                this.subtitle = `已联网 · ${state.ip}`;
                this._statusLabel.text = `${state.iface} · 本机 IP ${state.ip}`;
                this._warnItem.visible = false;
            } else if (state.iface) {
                this.subtitle = '正在获取 IP…';
                this._statusLabel.text = `已识别 ${state.iface} (${state.nm_state || 'DHCP'})`;
                this._warnItem.visible = false;
            } else {
                this.subtitle = '访问网络 · 待连接';
                if (state.usb_devices && state.usb_devices.length > 0) {
                    this._statusLabel.text = `已检测到 USB 设备: ${state.usb_devices[0]}`;
                    if (state.hint) {
                        this._warnLabel.text = state.hint;
                        this._warnItem.visible = true;
                    } else {
                        this._warnItem.visible = false;
                    }
                } else {
                    this._statusLabel.text = `主机模式 (${state.usb_role || 'host'}) · 请插入共享网络的设备`;
                    this._warnItem.visible = false;
                }
            }
        } else if (mode === 'mtp') {
            this.iconName = 'drive-removable-media-symbolic';
            this.subtitle = 'MTP 文件传输';
            this._statusLabel.text = '已绑定 MTP 共享目录：/srv/TB710FU-USB（插入电脑即可传文件）';
            this._warnItem.visible = false;
        } else if (mode === 'iso' || mode === 'disk') {
            this.iconName = 'media-optical-symbolic';
            this.subtitle = mode === 'iso' ? '虚拟启动盘' : '虚拟 U 盘';
            this._statusLabel.text = `已挂载镜像：${state.iface || state.mass_image || '未知'}（USB 3.0）`;
            this._warnItem.visible = false;
        } else if (mode === 'serial') {
            this.iconName = 'utilities-terminal-symbolic';
            this.subtitle = 'USB 串口';
            this._statusLabel.text = `CDC-ACM 串口已就绪：${state.iface || '/dev/ttyGS0'}`;
            this._warnItem.visible = false;
        } else {
            this.iconName = 'network-wired-symbolic';
            this.subtitle = '已关闭';
            this._statusLabel.text = '所有 USB-C Gadget 与网络共享模式均已关闭';
            this._warnItem.visible = false;
        }

        this._shareItem.setOrnament(mode === 'share' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._clientItem.setOrnament(mode === 'client' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._mtpItem.setOrnament(mode === 'mtp' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._isoItem.setOrnament((mode === 'iso' || mode === 'disk') ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._serialItem.setOrnament(mode === 'serial' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._offItem.setOrnament(!isActive ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
    }
});

const UsbNetSystemIndicator = GObject.registerClass(
class UsbNetSystemIndicator extends SystemIndicator {
    _init() {
        super._init();

        this._state = {
            mode: 'off',
            usb_role: '',
            typec_role: '',
            gadget_bound: false,
            iface: '',
            carrier: false,
            ip: '',
            clients: [],
            nm_state: '',
            usb_devices: [],
            mass_image: '',
            hint: '',
        };
        this._lastActiveMode = 'share';
        this._busy = false;
        this._destroyed = false;
        this._pollId = 0;
        this._pollIntervalSec = 0;
        this._lastRawJson = null;
        this._qsMenu = Main.panel.statusArea.quickSettings?.menu ?? null;
        this._qsOpenId = 0;
        this._toggleMenuOpenId = 0;

        this._indicator = this._addIndicator();
        this._indicator.icon_name = 'network-wired-symbolic';
        this._indicator.visible = false;

        this._toggle = new UsbNetToggle(
            mode => this._switchMode(mode),
            () => this._handleQuickToggle()
        );
        this.quickSettingsItems.push(this._toggle);

        this._toggleMenuOpenId = this._toggle.menu.connect('open-state-changed', (_menu, isOpen) => {
            if (isOpen && !this._busy)
                this._refreshStatus();
            this._syncPolling();
        });
        if (this._qsMenu) {
            this._qsOpenId = this._qsMenu.connect('open-state-changed', (_menu, isOpen) => {
                if (isOpen && !this._busy)
                    this._refreshStatus();
                this._syncPolling();
            });
        }

        // Stage 14: zero background forks while mode === 'off' and menu is closed;
        // _refreshStatus() calls _syncPolling() and arms 4s polling if an active mode is running.
        this._refreshStatus();
    }

    _handleQuickToggle() {
        if (this._busy)
            return;
        const mode = this._state.mode || 'off';
        if (ACTIVE_MODES.has(mode))
            this._switchMode('off');
        else
            this._switchMode(this._lastActiveMode || 'share');
    }

    _syncUI() {
        const mode = this._state.mode || 'off';
        if (mode === 'share' || mode === 'client' || mode === 'mtp')
            this._lastActiveMode = mode;

        this._toggle.syncState(this._state, this._busy);

        if (this._busy) {
            this._indicator.icon_name = 'network-wired-acquiring-symbolic';
            this._indicator.visible = true;
        } else if (mode === 'share') {
            this._indicator.icon_name = 'network-transmit-symbolic';
            this._indicator.visible = true;
        } else if (mode === 'client') {
            this._indicator.icon_name = 'network-receive-symbolic';
            this._indicator.visible = true;
        } else if (mode === 'mtp') {
            this._indicator.icon_name = 'drive-removable-media-symbolic';
            this._indicator.visible = true;
        } else if (mode === 'iso' || mode === 'disk') {
            this._indicator.icon_name = 'media-optical-symbolic';
            this._indicator.visible = true;
        } else if (mode === 'serial') {
            this._indicator.icon_name = 'utilities-terminal-symbolic';
            this._indicator.visible = true;
        } else {
            this._indicator.visible = false;
        }
    }

    _stopPolling() {
        if (this._pollId) {
            GLib.Source.remove(this._pollId);
            this._pollId = 0;
        }
        this._pollIntervalSec = 0;
    }

    _syncPolling() {
        if (this._destroyed) {
            this._stopPolling();
            return;
        }
        if (ACTIVE_MODES.has(this._state.mode || 'off'))
            this._startPolling(POLL_INTERVAL_ACTIVE_SEC);
        else if (this._qsMenu?.isOpen || this._toggle?.menu?.isOpen)
            this._startPolling(POLL_INTERVAL_IDLE_SEC);
        else
            this._stopPolling();
    }

    _startPolling(intervalSec = POLL_INTERVAL_IDLE_SEC) {
        if (this._pollId && this._pollIntervalSec === intervalSec)
            return;
        if (this._pollId) {
            GLib.Source.remove(this._pollId);
            this._pollId = 0;
        }
        this._pollIntervalSec = intervalSec;
        this._pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, intervalSec, () => {
            if (this._destroyed)
                return GLib.SOURCE_REMOVE;
            if (!this._busy)
                this._refreshStatus();
            return GLib.SOURCE_CONTINUE;
        });
    }

    _refreshStatus() {
        if (!GLib.file_test(HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            this._toggle.syncState(this._state, false);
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
                    if (trimmed) {
                        if (trimmed !== this._lastRawJson) {
                            const parsed = JSON.parse(trimmed);
                            this._state = Object.assign({}, this._state, parsed);
                            this._lastRawJson = trimmed;
                            this._syncUI();
                        }
                        this._syncPolling();
                    }
                } catch (e) {
                    logError(e, 'UsbNetSystemIndicator: failed to parse status');
                }
            });
        } catch (e) {
            logError(e, 'UsbNetSystemIndicator: failed to run status');
        }
    }

    _switchMode(mode) {
        if (this._busy)
            return;
        if (!GLib.file_test(HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            Main.notify('USB-C 模式切换失败', '未找到 /usr/local/sbin/tb-usb-net.sh');
            return;
        }

        this._busy = true;
        this._lastRawJson = null;
        this._syncUI();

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
                    const [_ok, _stdout, stderr] = p.communicate_utf8_finish(res);
                    if (p.get_successful()) {
                        const msgMap = {
                            share: '已开启 USB 分享网络 (网关 10.42.43.1 · NCM + NAT)',
                            client: '已开启 USB 访问网络 (主机模式 · 自动 DHCP)',
                            mtp: '已开启 MTP 文件传输 (目录 /srv/TB710FU-USB)',
                            'iso-auto': '已挂载虚拟启动盘 ISO (USB 3.0 CD-ROM)',
                            serial: '已开启 USB 串口调试 (/dev/ttyGS0)',
                            off: '已关闭 USB-C 功能模式',
                        };
                        Main.notify('USB-C 模式', msgMap[mode] || `已切换至 ${mode}`);
                    } else {
                        const errText = (stderr || '').trim() || '请确认已配置 sudo 免密权限';
                        Main.notify('USB-C 模式切换失败', errText);
                    }
                } catch (e) {
                    Main.notify('USB-C 模式切换异常', e.message);
                }
                this._refreshStatus();
            });
        } catch (e) {
            this._busy = false;
            Main.notify('USB-C 模式切换异常', e.message);
            this._syncUI();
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

export default class UsbNetSwitcherExtension extends Extension {
    enable() {
        this._indicator = new UsbNetSystemIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }
}
