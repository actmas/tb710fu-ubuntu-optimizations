import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';
import {QuickMenuToggle, SystemIndicator} from 'resource:///org/gnome/shell/ui/quickSettings.js';

const HELPER_PATH = '/usr/local/sbin/tb-wifi-ap';
const POLL_INTERVAL_SEC = 15;

const WifiApToggle = GObject.registerClass(
class WifiApToggle extends QuickMenuToggle {
    _init(onToggleAp, onSelectMode, onSelectRoute) {
        super._init({
            title: '并发热点',
            subtitle: '已关闭',
            iconName: 'network-wireless-hotspot-symbolic',
            toggleMode: false,
        });

        this._onToggleAp = onToggleAp;
        this._onSelectMode = onSelectMode;
        this._onSelectRoute = onSelectRoute;

        this.menu.setHeader(
            'network-wireless-hotspot-symbolic',
            'Wi-Fi 6/7 双信道并发热点 (STA+AP)',
            '点击磁贴左侧或下方开关一键启停 · 默认继承本机代理'
        );

        this._syncingSwitch = false;
        this._powerSwitchItem = new PopupMenu.PopupSwitchMenuItem('一键开启并发热点', false);
        this._powerSwitchItem.connect('toggled', (_item, state) => {
            if (!this._syncingSwitch)
                this._onToggleAp(state);
        });
        this.menu.addMenuItem(this._powerSwitchItem);

        this._statusItem = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
        this._statusLabel = new St.Label({
            text: '未开启',
            x_expand: true,
        });
        this._statusLabel.clutter_text.line_wrap = true;
        this._statusItem.add_child(this._statusLabel);
        this.menu.addMenuItem(this._statusItem);

        this._metaItem = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
        this._metaLabel = new St.Label({
            text: '',
            x_expand: true,
        });
        this._metaLabel.clutter_text.line_wrap = true;
        this._metaItem.add_child(this._metaLabel);
        this.menu.addMenuItem(this._metaItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._wifi6Item = new PopupMenu.PopupMenuItem('Wi-Fi 6 · 5GHz 80MHz (推荐 · WPA2/WPA3 全兼容)');
        this._wifi6Item.connect('activate', () => this._onSelectMode('wifi6'));
        this.menu.addMenuItem(this._wifi6Item);

        this._2gItem = new PopupMenu.PopupMenuItem('2.4GHz 独立双射频超稳模式 (上游漫游零干扰)');
        this._2gItem.connect('activate', () => this._onSelectMode('2g'));
        this.menu.addMenuItem(this._2gItem);

        this._wifi7Item = new PopupMenu.PopupMenuItem('Wi-Fi 7 · 5GHz 80MHz (实验 · 仅 WPA3-SAE)');
        this._wifi7Item.connect('activate', () => this._onSelectMode('wifi7'));
        this.menu.addMenuItem(this._wifi7Item);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._inheritItem = new PopupMenu.PopupMenuItem('转发模式：继承本机代理（默认 · 实时跟随 TUN/VPN）');
        this._inheritItem.connect('activate', () => this._onSelectRoute('inherit'));
        this.menu.addMenuItem(this._inheritItem);

        this._directItem = new PopupMenu.PopupMenuItem('转发模式：强制直连（绕过代理）');
        this._directItem.connect('activate', () => this._onSelectRoute('direct'));
        this.menu.addMenuItem(this._directItem);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._openGuiItem = new PopupMenu.PopupMenuItem('打开热点管理面板（二维码 / 设备 / 改密码）…');
        this._openGuiItem.connect('activate', () => {
            try {
                Gio.Subprocess.new([GLib.build_filenamev([GLib.get_home_dir(), '.local', 'bin', 'tb-wifi-ap-gui'])], Gio.SubprocessFlags.NONE);
            } catch (e) {
                Main.notify('无法打开热点管理面板', e.message);
            }
        });
        this.menu.addMenuItem(this._openGuiItem);

        this.connect('clicked', () => this._onToggleAp());
    }

    syncState(st, busy) {
        if (busy) {
            this.subtitle = '切换中…';
            this._statusLabel.text = '正在配置 WCN7850 虚拟 AP 与 nftables…';
            this._powerSwitchItem.setSensitive(false);
            return;
        }
        this._powerSwitchItem.setSensitive(true);
        const running = Boolean(st && st.running);
        this._syncingSwitch = true;
        this._powerSwitchItem.setToggleState(running);
        this._syncingSwitch = false;
        const mode = (st && (running ? st.actual_mode : st.mode)) || 'wifi6';
        const rawRoute = (st && st.route_mode) || 'inherit';
        const route = (rawRoute === 'clash' || rawRoute === 'inherit') ? 'inherit' : 'direct';
        const proxyActive = Boolean(st && st.proxy_active);
        const proxyIface = (st && st.proxy_iface) || 'TUN';
        const localHttpOnly = Boolean(st && st.local_http_proxy && !proxyActive);
        const clients = (st && Array.isArray(st.clients)) ? st.clients : [];

        const routeLabel = route === 'direct'
            ? '强制直连'
            : (proxyActive
                ? `继承代理 (${proxyIface})`
                : (localHttpOnly ? '继承代理 (需开TUN)' : '继承代理 (当前直连)'));

        this.checked = running;
        if (running) {
            const labelMap = {wifi7: 'Wi-Fi 7', wifi6: 'Wi-Fi 6', '2g': '2.4G'};
            const chStr = st.channel ? `CH${st.channel}` : '';
            this.subtitle = `${labelMap[mode] || mode} ${chStr}${clients.length ? ` · ${clients.length}台` : ''}`.trim();
            const dualTag = st.concurrent_dual_ch ? `双信道并发 (STA CH${st.sta_channel} + AP CH${st.channel})` : `信道 CH${st.channel} (${st.width_mhz || 80}MHz)`;
            this._statusLabel.text = `SSID: ${st.ssid}  密码: ${st.psk}`;
            this._metaLabel.text = `${dualTag} · ${routeLabel} · 已连 ${clients.length} 台`;
        } else if (st && st.ath12k_patch_state === 'pending_reboot') {
            this.subtitle = '待重启生效';
            this._statusLabel.text = '防卡死内核补丁已部署，请重启一次后再开启并发热点';
            this._metaLabel.text = `预设 ${(st && st.ssid) || 'TB710FU-WiFi7'} · ${routeLabel}`;
        } else {
            this.subtitle = '已关闭';
            this._statusLabel.text = `已就绪 · SSID: ${(st && st.ssid) || 'TB710FU-WiFi7'} · 密码: ${(st && st.psk) || 'tb710fu88'}`;
            const staDesc = st && st.sta_connected
                ? `上游 ${st.sta_ssid} (CH${st.sta_channel})`
                : '点击磁贴一键开启';
            this._metaLabel.text = `${staDesc} · ${routeLabel}`;
        }

        this._wifi7Item.setOrnament(mode === 'wifi7' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._wifi6Item.setOrnament(mode === 'wifi6' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._2gItem.setOrnament(mode === '2g' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._inheritItem.setOrnament(route === 'inherit' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
        this._directItem.setOrnament(route === 'direct' ? PopupMenu.Ornament.CHECK : PopupMenu.Ornament.NONE);
    }
});

const WifiApIndicator = GObject.registerClass(
class WifiApIndicator extends SystemIndicator {
    _init() {
        super._init();
        this._state = {running: false, mode: 'wifi6', route_mode: 'inherit', proxy_active: false, clients: []};
        this._busy = false;
        this._destroyed = false;
        this._pollId = 0;
        this._qsMenu = Main.panel.statusArea.quickSettings?.menu ?? null;
        this._qsOpenId = 0;

        this._panelIcon = this._addIndicator();
        this._panelIcon.iconName = 'network-wireless-hotspot-symbolic';
        this._panelIcon.visible = false;

        this._toggle = new WifiApToggle(
            force => this._toggleAp(force),
            mode => this._applyOption('--mode', mode),
            route => this._applyOption('--route', route)
        );
        this.quickSettingsItems.push(this._toggle);

        this._toggle.menu.connect('open-state-changed', (_m, isOpen) => {
            if (isOpen && !this._busy)
                this._refresh();
        });
        if (this._qsMenu) {
            this._qsOpenId = this._qsMenu.connect('open-state-changed', (_m, isOpen) => {
                if (isOpen && !this._busy)
                    this._refresh();
            });
        }

        this._refresh();
    }

    _syncPollTimer() {
        if (this._destroyed || !this._state.running) {
            if (this._pollId) {
                GLib.Source.remove(this._pollId);
                this._pollId = 0;
            }
            return;
        }
        if (!this._pollId) {
            this._pollId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, POLL_INTERVAL_SEC, () => {
                if (this._destroyed || !this._state.running) {
                    this._pollId = 0;
                    return GLib.SOURCE_REMOVE;
                }
                if (!this._busy)
                    this._refresh();
                return GLib.SOURCE_CONTINUE;
            });
        }
    }

    _refresh() {
        if (!GLib.file_test(HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            this._toggle.syncState(this._state, false);
            return;
        }
        try {
            const proc = Gio.Subprocess.new(
                ['sudo', '-n', HELPER_PATH, 'status'],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_PIPE
            );
            proc.communicate_utf8_async(null, null, (p, res) => {
                if (this._destroyed)
                    return;
                try {
                    const [ok, stdout] = p.communicate_utf8_finish(res);
                    if (ok && stdout && stdout.trim()) {
                        this._state = JSON.parse(stdout.trim());
                        this._panelIcon.visible = Boolean(this._state.running);
                        this._toggle.syncState(this._state, this._busy);
                        this._syncPollTimer();
                    }
                } catch (e) {
                    logError(e, 'WifiApIndicator: status parse error');
                }
            });
        } catch (e) {
            logError(e, 'WifiApIndicator: status error');
        }
    }

    _runAction(argv, okTitle, okBodyFn) {
        if (this._busy)
            return;
        if (!GLib.file_test(HELPER_PATH, GLib.FileTest.IS_EXECUTABLE)) {
            Main.notify('并发热点未部署', '请先运行 sudo bash opt_20261224_wave3/apply_wave3_system.sh');
            return;
        }
        this._busy = true;
        this._toggle.syncState(this._state, true);
        try {
            const proc = Gio.Subprocess.new(
                ['sudo', '-n', HELPER_PATH, ...argv],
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
                        Main.notify(okTitle, okBodyFn(this._state));
                    } else {
                        Main.notify('并发热点操作失败', (stderr || '').trim() || '请检查 hostapd/sudo 配置');
                    }
                } catch (e) {
                    Main.notify('并发热点异常', e.message);
                }
                this._panelIcon.visible = Boolean(this._state && this._state.running);
                this._toggle.syncState(this._state, false);
                this._syncPollTimer();
                this._refresh();
            });
        } catch (e) {
            this._busy = false;
            Main.notify('并发热点异常', e.message);
            this._toggle.syncState(this._state, false);
        }
    }

    _toggleAp(force) {
        const wantOn = (typeof force === 'boolean') ? force : !this._state.running;
        if (wantOn) {
            this._runAction(
                ['start'],
                'Wi-Fi 7 双信道热点已开启',
                st => `SSID: ${st.ssid} · 密码: ${st.psk} · CH${st.channel} (${st.actual_mode})`
            );
        } else {
            this._runAction(['stop'], 'Wi-Fi 7 双信道热点已关闭', () => '虚拟 ap0 与 NAT 规则已清理');
        }
    }

    _applyOption(flag, val) {
        if (this._state.running) {
            this._runAction(
                ['start', flag, val],
                '已切换并发热点配置',
                st => `模式: ${st.actual_mode} · CH${st.channel} · 转发: ${st.route_mode}`
            );
        } else {
            this._runAction(
                ['config', flag, val],
                '已保存并发热点预设',
                () => `将在下次开启时生效 (${val})`
            );
        }
    }

    destroy() {
        this._destroyed = true;
        if (this._qsMenu && this._qsOpenId) {
            this._qsMenu.disconnect(this._qsOpenId);
            this._qsOpenId = 0;
        }
        this._qsMenu = null;
        if (this._pollId) {
            GLib.Source.remove(this._pollId);
            this._pollId = 0;
        }
        this._toggle?.destroy();
        this._toggle = null;
        super.destroy();
    }
});

export default class WifiApExtension extends Extension {
    enable() {
        this._indicator = new WifiApIndicator();
        Main.panel.statusArea.quickSettings.addExternalIndicator(this._indicator);
    }

    disable() {
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }
}
