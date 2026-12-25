#!/usr/bin/env python3
"""Offline unit & mock-sysfs verification suite for TB710FU Power V2.4 / V2.5.

Runs 100% in temporary directories without modifying any live system state.
"""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parent.parent
POWERD_PATH = REPO / "src" / "tb_powerd.py"
SLEEP_HOOK_PATH = REPO / "src" / "tb_power_sleep_hook.sh"


def load_powerd():
    spec = importlib.util.spec_from_file_location("tb_powerd_v24", POWERD_PATH)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class FakeVariant:
    def __init__(self, val):
        self._val = val

    def unpack(self):
        return self._val


class FakeFdList:
    def __init__(self, fd):
        self._fd = fd

    def get(self, idx):
        assert idx == 0
        return self._fd


class FakeBus:
    def __init__(self):
        self.inhibit_calls = 0

    def call_with_unix_fd_list_sync(self, *args, **kwargs):
        self.inhibit_calls += 1
        r_fd, w_fd = os.pipe()
        os.close(w_fd)
        return FakeVariant((0,)), FakeFdList(r_fd)


class TestPowerDaemonV24(unittest.TestCase):
    def setUp(self):
        self.mod = load_powerd()
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def _make_daemon(
        self,
        on_battery=True,
        ac_online=False,
        bt_unblocked=True,
        bt_cfg=True,
        pw_speaker_cfg=False,
        verify_aw_cfg=True,
    ):
        cfg_file = self.root / "tb-powerd.conf"
        cfg_file.write_text(
            "[policy]\n"
            "ac_suspend_sec = 0\n"
            "resume_cooldown_sec = 10\n"
            "[hardware]\n"
            "memory_sleep_mode = s2idle\n"
            "[standby]\n"
            f"bt_power_off_on_battery_suspend = {'true' if bt_cfg else 'false'}\n"
            f"quiesce_pipewire_speaker_on_suspend = {'true' if pw_speaker_cfg else 'false'}\n"
            f"verify_aw882xx_on_resume = {'true' if verify_aw_cfg else 'false'}\n"
            "collapse_soundwire_audio = true\n"
            "mask_mhi0_wakeup = true\n"
            "quiesce_adsp_sensors = true\n"
        )
        bus = FakeBus()
        user_run_root = self.root / "run_user"
        sysfs_root = self.root / "sys"
        pcm0p_path = self.root / "proc/asound/card0/pcm0p/sub0/status"
        d = self.mod.TBPowerDaemon(
            dry_run=False,
            config_path=cfg_file,
            system_bus=bus,
            run_dir=self.root / "run",
            user_run_root=user_run_root,
            sysfs_root=sysfs_root,
            pcm0p_status_path=pcm0p_path,
        )
        d.on_battery = lambda: on_battery
        d.ac_online = lambda: ac_online
        d.dp_connected = lambda: False
        d.keep_awake_active = lambda: False
        state = {"unblocked": bt_unblocked}
        d._bt_is_unblocked = lambda: state["unblocked"]
        return d, bus, state

    def test_ac_resident_preserved(self):
        d, _bus, _st = self._make_daemon(on_battery=False, ac_online=True)
        self.assertTrue(d.ac_resident_active())
        d.schedule_suspend(3, "power_key")
        self.assertIsNone(d.suspend_timer_id)

    def test_battery_prepare_for_sleep_blocks_bt_and_releases_fd(self):
        d, bus, bt_state = self._make_daemon(on_battery=True, ac_online=False, bt_unblocked=True)
        d._acquire_sleep_delay_fd()
        self.assertIsNotNone(d.sleep_delay_fd)
        held_fd = d.sleep_delay_fd

        calls = []

        def fake_run(cmd, **kwargs):
            calls.append(cmd)
            if cmd[:2] == ["/usr/sbin/rfkill", "block"]:
                bt_state["unblocked"] = False
                return mock.Mock(returncode=0, stdout="")
            if "bluetoothctl" in cmd[0]:
                return mock.Mock(
                    returncode=0,
                    stdout="Device AA:BB:CC:DD:EE:01 BT-Keyboard\nDevice INVALID_MAC bad\n",
                )
            return mock.Mock(returncode=0, stdout="")

        with mock.patch.object(self.mod.subprocess, "run", side_effect=fake_run):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))

        self.assertIsNone(d.sleep_delay_fd)
        # Verify the underlying fd was truly closed
        with self.assertRaises(OSError):
            os.fstat(held_fd)
        self.assertEqual(d.state, self.mod.State.SUSPENDED)
        self.assertTrue(any(c == ["/usr/sbin/rfkill", "block", "bluetooth"] for c in calls))
        saved = json.loads(d.bt_resume_state_file.read_text())
        self.assertTrue(saved["unblock"])
        self.assertEqual(saved["macs"], ["AA:BB:CC:DD:EE:01"])

        # Simulate wake -> delay fd re-acquired and async restore spawned safely
        popen_calls = []
        with mock.patch.object(self.mod.GLib, "timeout_add_seconds") as mock_to:
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((False,)))
            self.assertIsNotNone(d.sleep_delay_fd)
            self.assertEqual(bus.inhibit_calls, 2)
            mock_to.assert_called_once()
        with mock.patch.object(self.mod.subprocess, "Popen", side_effect=lambda cmd, **kw: popen_calls.append(cmd) or mock.Mock()):
            d._finish_resume()
        self.assertEqual(len(popen_calls), 1)
        self.assertEqual(popen_calls[0][3:], ["tb-bt-restore", "1", "AA:BB:CC:DD:EE:01"])
        self.assertFalse(d.bt_resume_state_file.exists())
        d._release_sleep_delay_fd()

    def test_ac_prepare_for_sleep_never_touches_bt_and_releases_fd(self):
        d, _bus, _st = self._make_daemon(on_battery=False, ac_online=True, bt_unblocked=True)
        d._acquire_sleep_delay_fd()
        with mock.patch.object(self.mod.subprocess, "run") as mock_run:
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))
            mock_run.assert_not_called()
        self.assertIsNone(d.sleep_delay_fd)
        self.assertFalse(d.bt_resume_state_file.exists())

    def test_already_blocked_bt_not_re_enabled_on_wake(self):
        d, _bus, _st = self._make_daemon(on_battery=True, ac_online=False, bt_unblocked=False)
        d._acquire_sleep_delay_fd()
        with mock.patch.object(self.mod.subprocess, "run") as mock_run:
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))
            mock_run.assert_not_called()
        self.assertFalse(d.bt_resume_state_file.exists())

    def test_exception_still_releases_delay_fd(self):
        d, _bus, _st = self._make_daemon(on_battery=True, ac_online=False, bt_unblocked=True)
        d._acquire_sleep_delay_fd()
        d._quiesce_bt_for_battery_sleep = mock.Mock(side_effect=RuntimeError("boom"))
        with self.assertRaises(RuntimeError):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))
        self.assertIsNone(d.sleep_delay_fd)

    def test_rapid_resleep_preserves_bt_resume_state(self):
        d, _bus, bt_state = self._make_daemon(on_battery=True, ac_online=False, bt_unblocked=True)
        d._acquire_sleep_delay_fd()

        def fake_run(cmd, **kwargs):
            if cmd[:2] == ["/usr/sbin/rfkill", "block"]:
                bt_state["unblocked"] = False
                return mock.Mock(returncode=0, stdout="")
            if "bluetoothctl" in cmd[0]:
                return mock.Mock(returncode=0, stdout="Device AA:BB:CC:DD:EE:01 BT-Keyboard\n")
            return mock.Mock(returncode=0, stdout="")

        # Cycle 1: sleep on battery -> BT blocked and state saved
        with mock.patch.object(self.mod.subprocess, "run", side_effect=fake_run):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))
        self.assertTrue(d.bt_resume_state_file.is_file())
        self.assertFalse(bt_state["unblocked"])

        # Brief wake (<2s): resume timer scheduled, BT not yet restored
        with mock.patch.object(self.mod.GLib, "timeout_add_seconds", return_value=42):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((False,)))
        self.assertEqual(d.resume_timer_id, 42)

        # Immediate re-sleep before 2s timer fires: must cancel resume timer AND keep bt-resume-state.json
        with mock.patch.object(self.mod.GLib, "source_remove") as mock_rm:
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))
            mock_rm.assert_called_once_with(42)
        self.assertIsNone(d.resume_timer_id)
        self.assertTrue(d.bt_resume_state_file.is_file())
        saved = json.loads(d.bt_resume_state_file.read_text())
        self.assertEqual(saved["macs"], ["AA:BB:CC:DD:EE:01"])

        # Final wake: BT restores and reconnects saved MAC
        popen_calls = []
        with mock.patch.object(self.mod.GLib, "timeout_add_seconds", return_value=43):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((False,)))
        with mock.patch.object(self.mod.subprocess, "Popen", side_effect=lambda cmd, **kw: popen_calls.append(cmd) or mock.Mock()):
            d._finish_resume()
        self.assertEqual(len(popen_calls), 1)
        self.assertEqual(popen_calls[0][3:], ["tb-bt-restore", "1", "AA:BB:CC:DD:EE:01"])
        d._release_sleep_delay_fd()

    def _write_mock_aw882xx(self, sysfs_root: Path, reg_map: dict):
        for addr, (r01, r04) in reg_map.items():
            p = sysfs_root / "bus/i2c/devices" / addr / "reg"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(f"reg:0x00=0x2308\nreg:0x01=0x{r01:04x}\nreg:0x04=0x{r04:04x}\n")

    def test_v25_speaker_quiesce_and_rapid_resleep_preserves_audio_state(self):
        d, _bus, _st = self._make_daemon(
            on_battery=True, ac_online=False, bt_unblocked=False, pw_speaker_cfg=True
        )
        d._acquire_sleep_delay_fd()
        # Mock user 1000 pulse socket, running pcm0p, and 4 active AW882xx amps
        sock = d.user_run_root / "1000/pulse/native"
        sock.parent.mkdir(parents=True, exist_ok=True)
        sock.write_text("")
        d.pcm0p_status_path.parent.mkdir(parents=True, exist_ok=True)
        d.pcm0p_status_path.write_text("state: RUNNING\n")
        self._write_mock_aw882xx(
            d.sysfs_root,
            {a: (0x0211, 0x7250) for a in ("0-0034", "0-0035", "0-0036", "0-0037")},
        )
        sink_state = {"val": "IDLE"}
        calls = []

        def fake_run(cmd, **kwargs):
            calls.append(cmd)
            if len(cmd) >= 4 and cmd[1:4] == ["list", "short", "sinks"]:
                return mock.Mock(
                    returncode=0,
                    stdout=f"68\t{self.mod.SPEAKER_SINK_NAME}\tPipeWire\ts16le 2ch 48000Hz\t{sink_state['val']}\n",
                )
            if len(cmd) >= 4 and cmd[1] == "suspend-sink" and cmd[3] == "1":
                sink_state["val"] = "SUSPENDED"
                d.pcm0p_status_path.write_text("closed\n")
                self._write_mock_aw882xx(
                    d.sysfs_root,
                    {a: (0x0000, 0xD353) for a in ("0-0034", "0-0035", "0-0036", "0-0037")},
                )
                return mock.Mock(returncode=0, stdout="")
            return mock.Mock(returncode=0, stdout="")

        with mock.patch.object(self.mod.subprocess, "run", side_effect=fake_run):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))

        self.assertIsNone(d.sleep_delay_fd)
        self.assertEqual(sink_state["val"], "SUSPENDED")
        self.assertEqual(d.pcm0p_status_path.read_text().strip(), "closed")
        self.assertTrue(d.audio_resume_state_file.is_file())
        saved = json.loads(d.audio_resume_state_file.read_text())
        self.assertEqual(saved["uids"], [1000])
        self.assertEqual(saved["sink"], self.mod.SPEAKER_SINK_NAME)

        # Brief wake (<2s) then immediate re-sleep: must preserve audio-resume-state.json
        with mock.patch.object(self.mod.GLib, "timeout_add_seconds", return_value=77):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((False,)))
        with mock.patch.object(self.mod.GLib, "source_remove") as mock_rm, \
             mock.patch.object(self.mod.subprocess, "run", side_effect=fake_run):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((True,)))
            mock_rm.assert_called_once_with(77)
        self.assertTrue(d.audio_resume_state_file.is_file())

        # Final wake launches --restore-speaker asynchronously without removing state file early
        popen_calls = []
        with mock.patch.object(self.mod.GLib, "timeout_add_seconds", return_value=78):
            d.on_prepare_for_sleep(None, None, None, None, None, FakeVariant((False,)))
        with mock.patch.object(self.mod.subprocess, "Popen", side_effect=lambda cmd, **kw: popen_calls.append(cmd) or mock.Mock()):
            d._finish_resume()
        self.assertEqual(len(popen_calls), 1)
        self.assertIn("--restore-speaker", popen_calls[0])
        self.assertIn(str(d.audio_resume_state_file), popen_calls[0])
        d._release_sleep_delay_fd()

    def test_v25_restore_speaker_primes_and_heals_unlocked_aw882xx(self):
        user_run = self.root / "run_user"
        sock = user_run / "1000/pulse/native"
        sock.parent.mkdir(parents=True, exist_ok=True)
        sock.write_text("")
        pcm_path = self.root / "proc/asound/card0/pcm0p/sub0/status"
        pcm_path.parent.mkdir(parents=True, exist_ok=True)
        pcm_path.write_text("closed\n")
        sysfs = self.root / "sys"
        self._write_mock_aw882xx(
            sysfs,
            {a: (0x0000, 0xD353) for a in ("0-0034", "0-0035", "0-0036", "0-0037")},
        )
        state_file = self.root / "run/audio-resume-state.json"
        state_file.parent.mkdir(parents=True, exist_ok=True)
        state_file.write_text(json.dumps({"uids": [1000], "sink": self.mod.SPEAKER_SINK_NAME, "ts": 1.0}))

        cmds = []

        def fake_run(cmd, **kwargs):
            cmds.append(cmd)
            if "pacat" in cmd[0]:
                # Simulate pcm0p opening, but amp 1 (0-0035) intermittently fails PLL lock!
                pcm_path.write_text("state: RUNNING\n")
                self._write_mock_aw882xx(
                    sysfs,
                    {
                        "0-0034": (0x0211, 0x7250),
                        "0-0035": (0x0000, 0xD353),
                        "0-0036": (0x0211, 0x7250),
                        "0-0037": (0x0211, 0x7250),
                    },
                )
                return mock.Mock(returncode=0, stdout=b"")
            if "amixer" in cmd[0] and "name=aw_dev_1_switch" in cmd and cmd[-1] == "1":
                # Self-heal locks 0-0035!
                self._write_mock_aw882xx(sysfs, {"0-0035": (0x0211, 0x7250)})
                return mock.Mock(returncode=0, stdout="")
            return mock.Mock(returncode=0, stdout="")

        summary = self.mod.restore_speaker_from_state(
            state_file=state_file,
            pcm0p_status_path=pcm_path,
            sysfs_root=sysfs,
            user_run_root=user_run,
            verify_aw882xx=True,
            pactl_bin="/usr/bin/pactl",
            pacat_bin="/usr/bin/pacat",
            amixer_bin="/usr/bin/amixer",
            sleep_fn=lambda _s: None,
            run_fn=fake_run,
        )
        self.assertTrue(summary["restored"])
        self.assertEqual(summary["pcm0p"], "RUNNING")
        self.assertEqual(summary["aw882xx_locked"], 4)
        self.assertEqual(summary["aw882xx_total"], 4)
        self.assertEqual(summary["healed"], 1)
        self.assertFalse(state_file.exists())
        self.assertTrue(any("name=aw_dev_1_switch" in c and c[-1] == "0" for c in cmds))
        self.assertTrue(any("name=aw_dev_1_switch" in c and c[-1] == "1" for c in cmds))


class TestSleepHookV24(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.sysfs = self.root / "sys"
        self.proc = self.root / "proc"
        self.run = self.root / "run"
        self.log = self.root / "log"
        self.debugfs = self.root / "debug"
        self.conf = self.root / "tb-powerd.conf"
        self._build_mock_tree()

    def tearDown(self):
        self.tmp.cleanup()

    def _w(self, path: Path, content: str):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)

    def _build_mock_tree(self):
        # GPU/GMU
        for d in ("3d00000.gpu", "3d6a000.gmu"):
            self._w(self.sysfs / f"bus/platform/devices/{d}/power/control", "on\n")
        # USB/PHY (must keep autosuspend_delay_ms=5000 untouched)
        self._w(self.sysfs / "bus/platform/devices/a600000.usb/power/control", "on\n")
        self._w(self.sysfs / "bus/platform/devices/a600000.usb/power/autosuspend_delay_ms", "5000\n")
        self._w(self.sysfs / "bus/platform/devices/a600000.usb/power/runtime_status", "active\n")
        self._w(self.sysfs / "bus/platform/devices/88e8000.phy/power/control", "on\n")
        self._w(self.sysfs / "bus/platform/devices/88e3000.phy/power/control", "auto\n")
        # SoundWire + LPASS cascade
        for sdw in ("sdw:2:0:0217:010e:00:4", "sdw:3:0:0217:010e:00:3"):
            self._w(self.sysfs / f"bus/soundwire/devices/{sdw}/power/control", "on\n")
            self._w(self.sysfs / f"bus/soundwire/devices/{sdw}/power/autosuspend_delay_ms", "3000\n")
            self._w(self.sysfs / f"bus/soundwire/devices/{sdw}/power/runtime_status", "active\n")
        for m in ("sdw-master-2-0", "sdw-master-3-0"):
            self._w(self.sysfs / f"bus/soundwire/devices/{m}/power/autosuspend_delay_ms", "3000\n")
        for dev, delay in (
            ("6ad0000.soundwire", "3000"),
            ("6d30000.soundwire", "3000"),
            ("6ac0000.codec", "3000"),
            ("6ae0000.codec", "3000"),
            ("6d44000.codec", "3000"),
            ("6e80000.pinctrl", "100"),
        ):
            self._w(self.sysfs / f"bus/platform/devices/{dev}/power/autosuspend_delay_ms", delay + "\n")
            self._w(self.sysfs / f"bus/platform/devices/{dev}/power/runtime_status", "active\n")
        # Wakeup sources
        self._w(self.sysfs / "bus/platform/devices/6800000.remoteproc/power/wakeup", "enabled\n")
        self._w(self.sysfs / "bus/platform/devices/6800000.remoteproc/power/runtime_usage", "4\n")
        self._w(self.sysfs / "bus/platform/devices/32300000.remoteproc/power/wakeup", "enabled\n")
        self._w(self.sysfs / "bus/spi/devices/spi0.0/power/wakeup", "enabled\n")
        self._w(self.sysfs / "bus/platform/devices/pogo-keyboard/power/wakeup", "disabled\n")
        self._w(self.sysfs / "bus/platform/devices/pogo-keyboard/kb_connect_status", "0\n")
        self._w(self.sysfs / "bus/mhi/devices/mhi0/power/wakeup", "enabled\n")
        # RFKILL bluetooth (simulated soft-blocked by tb-powerd)
        self._w(self.sysfs / "class/rfkill/rfkill0/type", "bluetooth\n")
        self._w(self.sysfs / "class/rfkill/rfkill0/soft", "1\n")
        # Battery & suspend_stats & proc
        self._w(self.sysfs / "class/power_supply/battery/capacity", "80\n")
        self._w(self.sysfs / "class/power_supply/battery/charge_now", "7088000\n")
        self._w(self.sysfs / "class/power_supply/battery/voltage_now", "4000000\n")
        self._w(self.sysfs / "class/power_supply/battery/status", "Discharging\n")
        self._w(self.sysfs / "power/suspend_stats/success", "1\n")
        self._w(self.sysfs / "power/suspend_stats/fail", "0\n")
        self._w(self.proc / "sys/kernel/random/boot_id", "test-boot-id\n")
        self._w(self.proc / "asound/card0/pcm0p/sub0/status", "closed\n")
        self._w(self.proc / "asound/card0/pcm1p/sub0/status", "closed\n")
        self._w(self.proc / "asound/card0/pcm2c/sub0/status", "closed\n")
        # 4x AW882xx amps (simulated powered down after tb-powerd pre-sleep speaker quiesce)
        for addr in ("0-0034", "0-0035", "0-0036", "0-0037"):
            self._w(self.sysfs / f"bus/i2c/devices/{addr}/reg", "reg:0x00=0x2308\nreg:0x01=0x0000\nreg:0x04=0xd353\n")
        # Mainline qcom_stats debugfs files (per-domain format verified in qcom_stats.ko)
        self._w(self.debugfs / "qcom_stats/aosd", "Count: 10\nAccumulated Duration: 192000000\nClient Votes: 0x0\n")
        self._w(self.debugfs / "qcom_stats/cxsd", "Count: 12\nAccumulated Duration: 288000000\nClient Votes: 0x0\n")
        self._w(self.debugfs / "qcom_stats/adsp", "Count: 50\nAccumulated Duration: 384000000\n")
        # Config
        self._w(
            self.conf,
            "[standby]\ncollapse_soundwire_audio = true\nmask_mhi0_wakeup = true\n",
        )

    def _env(self):
        env = os.environ.copy()
        env.update({
            "TB_POWER_SYSFS_ROOT": str(self.sysfs),
            "TB_POWER_PROC_ROOT": str(self.proc),
            "TB_POWER_RUN_ROOT": str(self.run),
            "TB_POWER_LOG_ROOT": str(self.log),
            "TB_POWER_DEBUGFS_ROOT": str(self.debugfs),
            "TB_POWER_CONF_FILE": str(self.conf),
            "TB_POWER_POGO_SCRIPT": "/nonexistent/pogo",
        })
        return env

    def test_pre_collapse_and_post_full_restore_with_qcom_stats(self):
        # Simulate kernel runtime PM cascading once sdw:* control becomes 'auto'
        stop_ev = threading.Event()

        def kernel_sim():
            sdw2 = self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control"
            sdw3 = self.sysfs / "bus/soundwire/devices/sdw:3:0:0217:010e:00:3/power/control"
            while not stop_ev.is_set():
                if sdw2.read_text().strip() == "auto" and sdw3.read_text().strip() == "auto":
                    time.sleep(0.08)
                    for dev in (
                        "6ad0000.soundwire", "6d30000.soundwire",
                        "6ac0000.codec", "6ae0000.codec",
                        "6d44000.codec", "6e80000.pinctrl",
                    ):
                        (self.sysfs / f"bus/platform/devices/{dev}/power/runtime_status").write_text("suspended\n")
                    (self.sysfs / "bus/platform/devices/6800000.remoteproc/power/runtime_usage").write_text("0\n")
                    return
                time.sleep(0.02)

        t = threading.Thread(target=kernel_sim, daemon=True)
        t.start()
        try:
            r_pre = subprocess.run([str(SLEEP_HOOK_PATH), "pre", "suspend"], env=self._env(), capture_output=True, text=True, check=True)
        finally:
            stop_ev.set()
            t.join(timeout=2)

        # Verify pre state
        self.assertIn("all_susp=1", r_pre.stdout)
        self.assertEqual((self.sysfs / "bus/platform/devices/3d00000.gpu/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/platform/devices/3d6a000.gmu/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/platform/devices/a600000.usb/power/autosuspend_delay_ms").read_text().strip(), "5000")
        self.assertEqual((self.sysfs / "bus/mhi/devices/mhi0/power/wakeup").read_text().strip(), "disabled")
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control").read_text().strip(), "auto")
        self.assertEqual((self.sysfs / "bus/platform/devices/6d44000.codec/power/autosuspend_delay_ms").read_text().strip(), "50")

        # Simulate battery drain & qcom_stats increment across sleep
        self._w(self.sysfs / "class/power_supply/battery/capacity", "79\n")
        self._w(self.sysfs / "class/power_supply/battery/charge_now", "6999400\n")
        self._w(self.sysfs / "power/suspend_stats/success", "2\n")
        self._w(self.debugfs / "qcom_stats/aosd", "Count: 11\nAccumulated Duration: 576000000\nClient Votes: 0x0\n")
        self._w(self.debugfs / "qcom_stats/adsp", "Count: 55\nAccumulated Duration: 768000000\n")

        subprocess.run([str(SLEEP_HOOK_PATH), "post", "suspend"], env=self._env(), capture_output=True, text=True, check=True)

        # Verify EXACT post restoration
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:3:0:0217:010e:00:3/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/autosuspend_delay_ms").read_text().strip(), "3000")
        self.assertEqual((self.sysfs / "bus/platform/devices/6d44000.codec/power/autosuspend_delay_ms").read_text().strip(), "3000")
        self.assertEqual((self.sysfs / "bus/platform/devices/6e80000.pinctrl/power/autosuspend_delay_ms").read_text().strip(), "100")
        self.assertEqual((self.sysfs / "bus/platform/devices/a600000.usb/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/platform/devices/88e8000.phy/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/mhi/devices/mhi0/power/wakeup").read_text().strip(), "enabled")

        # Verify cycles.jsonl telemetry & qcom_stats delta
        rec = json.loads((self.log / "tb-power-v2-cycles.jsonl").read_text().strip())
        self.assertEqual(rec["pre"]["lpass_all_suspended"], "1")
        self.assertEqual(rec["pre"]["lpass_collapse_mode"], "collapsed")
        self.assertEqual(rec["pre"]["pcm0p_state"], "closed")
        self.assertEqual(rec["pre"]["aw882xx_stopped"], 4)
        self.assertEqual(rec["pre"]["aw882xx_total"], 4)
        self.assertTrue(rec["pre"]["bt_soft_blocked"])
        self.assertEqual(rec["metrics"]["qcom_stats_delta"]["aosd"]["count_delta"], 1)
        self.assertEqual(rec["metrics"]["qcom_stats_delta"]["aosd"]["dur_sec"], 20.0)
        self.assertEqual(rec["metrics"]["qcom_stats_delta"]["adsp"]["count_delta"], 5)
        self.assertEqual(rec["metrics"]["qcom_stats_delta"]["adsp"]["dur_sec"], 20.0)

    def test_pcm0p_running_does_not_skip_soundwire_collapse(self):
        # V2.5: card0/pcm0p is SECONDARY_TDM (independent of SoundWire/WCD9390),
        # so even if pcm0p stays RUNNING, SoundWire collapse must still proceed.
        self._w(self.proc / "asound/card0/pcm0p/sub0/status", "state: RUNNING\n")
        r = subprocess.run([str(SLEEP_HOOK_PATH), "pre", "suspend"], env=self._env(), capture_output=True, text=True, check=True)
        self.assertNotIn("skipped", r.stdout)
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control").read_text().strip(), "auto")
        subprocess.run([str(SLEEP_HOOK_PATH), "post", "suspend"], env=self._env(), capture_output=True, text=True, check=True)
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control").read_text().strip(), "on")

    def test_soundwire_pcm_running_skips_soundwire_collapse(self):
        # pcm1p (RX_CODEC_DMA / DP) or pcm2c (TX_CODEC_DMA mic) still gates SoundWire collapse.
        self._w(self.proc / "asound/card0/pcm1p/sub0/status", "state: RUNNING\n")
        r = subprocess.run([str(SLEEP_HOOK_PATH), "pre", "suspend"], env=self._env(), capture_output=True, text=True, check=True)
        self.assertIn("skipped (SoundWire/codec ALSA PCM active)", r.stdout)
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control").read_text().strip(), "on")
        subprocess.run([str(SLEEP_HOOK_PATH), "post", "suspend"], env=self._env(), capture_output=True, text=True, check=True)

    def test_config_flags_disable_optimizations(self):
        self._w(self.conf, "[standby]\ncollapse_soundwire_audio = false\nmask_mhi0_wakeup = false\n")
        subprocess.run([str(SLEEP_HOOK_PATH), "pre", "suspend"], env=self._env(), capture_output=True, text=True, check=True)
        self.assertEqual((self.sysfs / "bus/soundwire/devices/sdw:2:0:0217:010e:00:4/power/control").read_text().strip(), "on")
        self.assertEqual((self.sysfs / "bus/mhi/devices/mhi0/power/wakeup").read_text().strip(), "enabled")
        subprocess.run([str(SLEEP_HOOK_PATH), "post", "suspend"], env=self._env(), capture_output=True, text=True, check=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
