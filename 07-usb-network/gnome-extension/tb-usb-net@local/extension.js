import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {QuickMenuToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const HELPER_PATH = '/usr/local/sbin/tb-usb-net.sh';
const POLL_INTERVAL_SEC = 4;

const UsbNetToggle = GObject.registerClass(
class UsbNetToggle extends QuickMenuToggle {
    _init(onSelectMode, onQuickToggle) {
        super._init({
            title: 'USB 网络',
            subtitle: '已关闭',
            iconName: 'network-wired-symbolic',
            toggleMode: false,
        });

        this._onSelectMode = onSelectMode;
        this._onQuickToggle = onQuickToggle;

        this.menu.setHeader('network-wired-symbolic', 'USB 网络模式', '分享本机网络或接入外部 USB 网络');

        // Live status detail row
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

        // Optional warning row (e.g., detected phone needing missing rndis_host/ipheth driver)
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

        // 3 mode items: Share, Client, Off
        this._shareItem = new PopupMenu.PopupMenuItem('USB 分享网络（共享给其他设备）');
        this._shareItem.connect('activate', () => this._onSelectMode('share'));
        this.menu.addMenuItem(this._shareItem);

        this._clientItem = new PopupMenu.PopupMenuItem('USB 访问网络（接入外部设备）');
        this._clientItem.connect('activate', () => this._onSelectMode('client'));
        this.menu.addMenuItem(this._clientItem);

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
            this._statusLabel.text = '正在切换 USB 角色与网络配置…';
            this._warnItem.visible = false;
            return;
        }

        const isActive = mode === 'share' || mode === 'client';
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
        } else {
            this.iconName = 'network-wired-symbolic';
            this.subtitle = '已关闭';
            this._statusLabel.text = 'USB 网络共享与访问均已关闭';
            this._warnItem.visible = false;
        }

        this._shareItem.setOrnament(
            mode === 'share' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE
        );
        this._clientItem.setOrnament(
            mode === 'client' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE
        );
        this._offItem.setOrnament(
            !isActive ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE
        );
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
            hint: '',
        };
        this._lastActiveMode = 'share';
        this._busy = false;
        this._destroyed = false;
        this._pollId = 0;

        this._indicator = this._addIndicator();
        this._indicator.icon_name = 'network-wired-symbolic';
        this._indicator.visible = false;

        this._toggle = new UsbNetToggle(
            mode => this._switchMode(mode),
            () => this._handleQuickToggle()
        );
        this.quickSettingsItems.push(this._toggle);

        this._toggle.menu.connect('open-state-changed', (_menu, isOpen) => {
            if (isOpen)
                this._refreshStatus();
        });

        this._refreshStatus();
        this._startPolling();
    }

    _handleQuickToggle() {
        if (this._busy)
            return;
        const mode = this._state.mode || 'off';
        if (mode === 'share' || mode === 'client')
            this._switchMode('off');
        else
            this._switchMode(this._lastActiveMode || 'share');
    }

    _syncUI() {
        const mode = this._state.mode || 'off';
        if (mode === 'share' || mode === 'client')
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
        } else {
            this._indicator.visible = false;
        }
    }

    _startPolling() {
        if (this._pollId)
            return;
        this._pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, POLL_INTERVAL_SEC, () => {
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
                    if (ok && stdout && stdout.trim()) {
                        const parsed = JSON.parse(stdout.trim());
                        this._state = Object.assign({}, this._state, parsed);
                        this._syncUI();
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
            Main.notify('USB 网络切换失败', '未找到 /usr/local/sbin/tb-usb-net.sh');
            return;
        }

        this._busy = true;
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
                            off: '已关闭 USB 网络',
                        };
                        Main.notify('USB 网络', msgMap[mode] || `已切换至 ${mode}`);
                    } else {
                        const errText = (stderr || '').trim() || '请确认已配置 sudo 免密权限';
                        Main.notify('USB 网络切换失败', errText);
                    }
                } catch (e) {
                    Main.notify('USB 网络切换异常', e.message);
                }
                this._refreshStatus();
            });
        } catch (e) {
            this._busy = false;
            Main.notify('USB 网络切换异常', e.message);
            this._syncUI();
        }
    }

    destroy() {
        this._destroyed = true;
        if (this._pollId) {
            GLib.Source.remove(this._pollId);
            this._pollId = 0;
        }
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
