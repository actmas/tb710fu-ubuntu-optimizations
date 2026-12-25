import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const MONITOR_BIN = GLib.build_filenamev([GLib.get_home_dir(), '.local', 'bin', 'tb-gpu-top']);

function fmtMem(kib) {
    if (!Number.isFinite(kib))
        return '0 MiB';
    if (kib >= 1024 * 1024)
        return `${(kib / (1024 * 1024)).toFixed(2)} GiB`;
    return `${(kib / 1024).toFixed(0)} MiB`;
}

const GpuUsageIndicator = GObject.registerClass(
class GpuUsageIndicator extends PanelMenu.Button {
    _init() {
        super._init(0.5, 'Adreno GPU Usage', false);

        this._proc = null;
        this._cancellable = null;
        this._dataStream = null;
        this._restartTimeoutId = 0;
        this._destroyed = false;
        this._lastLabelText = 'GPU --%';
        this._lastStyleClass = 'tb-gpu-low';

        const box = new St.BoxLayout({
            style_class: 'tb-gpu-panel-box',
            y_align: Clutter.ActorAlign.CENTER,
        });

        this._icon = new St.Icon({
            icon_name: 'video-display-symbolic',
            style_class: 'system-status-icon tb-gpu-panel-icon',
        });

        this._label = new St.Label({
            text: 'GPU --%',
            style_class: 'tb-gpu-panel-label tb-gpu-low',
            y_align: Clutter.ActorAlign.CENTER,
        });

        box.add_child(this._icon);
        box.add_child(this._label);
        this.add_child(box);

        this._buildMenu();
        this._startStream();
    }

    _makeRow(labelText) {
        const item = new PopupMenu.PopupBaseMenuItem({
            reactive: false,
            can_focus: false,
        });
        const key = new St.Label({
            text: labelText,
            style_class: 'tb-gpu-menu-key',
            y_align: Clutter.ActorAlign.CENTER,
        });
        const val = new St.Label({
            text: '--',
            style_class: 'tb-gpu-menu-val',
            x_expand: true,
            x_align: Clutter.ActorAlign.END,
            y_align: Clutter.ActorAlign.CENTER,
        });
        item.add_child(key);
        item.add_child(val);
        return {item, val};
    }

    _buildMenu() {
        const header = new PopupMenu.PopupBaseMenuItem({
            reactive: false,
            can_focus: false,
        });
        this._titleLabel = new St.Label({
            text: 'Adreno 750 GPU',
            style_class: 'tb-gpu-menu-title',
            x_expand: true,
        });
        header.add_child(this._titleLabel);
        this.menu.addMenuItem(header);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._usageRow = this._makeRow('GPU 使用率');
        this._freqRow = this._makeRow('核心频率');
        this._memRow = this._makeRow('UMA 显存');
        this._tempRow = this._makeRow('GPU 温度');

        this.menu.addMenuItem(this._usageRow.item);
        this.menu.addMenuItem(this._freqRow.item);
        this.menu.addMenuItem(this._memRow.item);
        this.menu.addMenuItem(this._tempRow.item);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem('活跃 GPU 进程'));
        this._procSection = new PopupMenu.PopupMenuSection();
        this.menu.addMenuItem(this._procSection);

        this.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        const openItem = new PopupMenu.PopupMenuItem('打开完整 GPU 监控面板');
        openItem.connect('activate', () => {
            try {
                Gio.Subprocess.new(
                    ['ptyxis', '--title=Adreno 750 GPU Monitor', '--', MONITOR_BIN],
                    Gio.SubprocessFlags.NONE
                );
            } catch (e) {
                console.error(`[tb-gpu-usage] Failed to open tb-gpu-top: ${e}`);
            }
        });
        this.menu.addMenuItem(openItem);
    }

    _startStream() {
        if (this._destroyed)
            return;

        this._stopStream();
        this._cancellable = new Gio.Cancellable();

        try {
            this._proc = Gio.Subprocess.new(
                ['python3', MONITOR_BIN, '--stream', '-i', '5'],
                Gio.SubprocessFlags.STDOUT_PIPE | Gio.SubprocessFlags.STDERR_SILENCE
            );
            const stdout = this._proc.get_stdout_pipe();
            this._dataStream = new Gio.DataInputStream({base_stream: stdout});
            this._readNextLine();
        } catch (e) {
            console.error(`[tb-gpu-usage] Failed to spawn stream: ${e}`);
            this._scheduleRestart();
        }
    }

    _readNextLine() {
        if (this._destroyed || !this._dataStream || !this._cancellable)
            return;

        this._dataStream.read_line_async(
            GLib.PRIORITY_DEFAULT_IDLE,
            this._cancellable,
            (stream, res) => {
                if (this._destroyed)
                    return;
                try {
                    const [lineBytes] = stream.read_line_finish_utf8(res);
                    if (lineBytes === null) {
                        this._scheduleRestart();
                        return;
                    }
                    if (lineBytes.trim().length > 0)
                        this._applySnapshot(JSON.parse(lineBytes));
                    this._readNextLine();
                } catch (e) {
                    if (!e.matches?.(Gio.IOErrorEnum, Gio.IOErrorEnum.CANCELLED)) {
                        console.error(`[tb-gpu-usage] Stream read error: ${e}`);
                        this._scheduleRestart();
                    }
                }
            }
        );
    }

    _scheduleRestart() {
        if (this._destroyed || this._restartTimeoutId)
            return;
        this._stopStream();
        this._restartTimeoutId = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 5, () => {
            this._restartTimeoutId = 0;
            this._startStream();
            return GLib.SOURCE_REMOVE;
        });
    }

    _applySnapshot(snap) {
        this._lastSnap = snap;
        const busy = Math.round(snap.busy_pct ?? 0);
        const labelText = `GPU ${busy}%`;
        if (labelText !== this._lastLabelText) {
            this._label.text = labelText;
            this._lastLabelText = labelText;
        }

        const nextClass = busy >= 80
            ? 'tb-gpu-high'
            : (busy >= 45 ? 'tb-gpu-mid' : 'tb-gpu-low');
        if (nextClass !== this._lastStyleClass) {
            if (this._lastStyleClass)
                this._label.remove_style_class_name(this._lastStyleClass);
            this._label.add_style_class_name(nextClass);
            this._lastStyleClass = nextClass;
        }

        if (!this.menu.isOpen)
            return;

        if (snap.gpu_name)
            this._titleLabel.text = snap.gpu_name;

        const scaled = (snap.scaled_pct ?? 0).toFixed(1);
        this._usageRow.val.text = `${(snap.busy_pct ?? 0).toFixed(1)}% (满频 ${scaled}%)`;

        const freq = Math.round(snap.freq_mhz ?? 0);
        const maxFreq = Math.round(snap.max_freq_mhz ?? 0);
        const step = snap.step_idx ? ` · OPP ${snap.step_idx}/${snap.step_total}` : '';
        this._freqRow.val.text = `${freq} / ${maxFreq} MHz${step}`;

        this._memRow.val.text = `${fmtMem(snap.res_kib)} 常驻 / ${fmtMem(snap.tot_kib)}`;
        this._tempRow.val.text = `${(snap.peak_temp_c ?? 0).toFixed(1)}°C (均 ${(snap.avg_temp_c ?? 0).toFixed(1)}°C)`;

        this._procSection.removeAll();
        const procs = (snap.processes ?? [])
            .filter(p => (p.gpu_pct ?? 0) > 0 || (p.res_kib ?? 0) > 0)
            .slice(0, 5);

        if (procs.length === 0) {
            const empty = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
            empty.add_child(new St.Label({text: '当前无活跃 GPU 进程', style_class: 'tb-gpu-menu-key'}));
            this._procSection.addMenuItem(empty);
        } else {
            for (const p of procs) {
                const row = new PopupMenu.PopupBaseMenuItem({reactive: false, can_focus: false});
                row.add_child(new St.Label({
                    text: `${p.comm} (${p.pid})`,
                    style_class: 'tb-gpu-proc-name',
                    x_expand: true,
                    y_align: Clutter.ActorAlign.CENTER,
                }));
                row.add_child(new St.Label({
                    text: `${(p.gpu_pct ?? 0).toFixed(1)}% · ${fmtMem(p.res_kib)}`,
                    style_class: 'tb-gpu-proc-stat',
                    y_align: Clutter.ActorAlign.CENTER,
                }));
                this._procSection.addMenuItem(row);
            }
        }
    }

    _stopStream() {
        if (this._restartTimeoutId) {
            GLib.source_remove(this._restartTimeoutId);
            this._restartTimeoutId = 0;
        }
        if (this._cancellable) {
            this._cancellable.cancel();
            this._cancellable = null;
        }
        if (this._dataStream) {
            try {
                this._dataStream.close(null);
            } catch {
                // ignore
            }
            this._dataStream = null;
        }
        if (this._proc) {
            try {
                this._proc.force_exit();
            } catch {
                // ignore
            }
            this._proc = null;
        }
    }

    destroy() {
        this._destroyed = true;
        this._stopStream();
        super.destroy();
    }
});

export default class TbGpuUsageExtension extends Extension {
    enable() {
        this._indicator = new GpuUsageIndicator();
        // Place right next to Vitals on the left side of the top panel
        Main.panel.addToStatusArea(this.uuid, this._indicator, -1, 'left');
        // Refresh dropdown immediately when user opens it
        this._menuOpenId = this._indicator.menu.connect('open-state-changed', (_menu, isOpen) => {
            if (isOpen && this._indicator._lastSnap)
                this._indicator._applySnapshot(this._indicator._lastSnap);
        });
    }

    disable() {
        if (this._indicator && this._menuOpenId) {
            this._indicator.menu.disconnect(this._menuOpenId);
            this._menuOpenId = 0;
        }
        this._indicator?.destroy();
        this._indicator = null;
    }
}
