#!/usr/bin/python3
"""Root-owned PM8550 torch broker; only active local desktop sessions may write (Stage 7 on-demand timer)."""
import math
from pathlib import Path
import signal
import time

BUS = 'org.tb710fu.Torch1'
OBJECT = '/org/tb710fu/Torch1'
INTERFACE = BUS
LED = Path('/sys/class/leds/tb710fu:flash:rear')
# Keep the highest step at the existing continuous torch limit (~100 mA total).
LEVEL_VALUES = (0, 32, 64, 96, 128)
HIGHEST_LEVEL = len(LEVEL_VALUES) - 1
WATCHDOG_INTERVAL_MS = 250
XML = '''<node><interface name="org.tb710fu.Torch1">
<method name="SetEnabled"><arg type="b" direction="in"/></method>
<method name="GetState"><arg type="b" direction="out"/><arg type="u" direction="out"/></method>
<method name="GetBrightness">
  <arg name="level" type="u" direction="out"/>
  <arg name="remaining" type="u" direction="out"/>
</method>
<method name="SetBrightness">
  <arg name="level" type="u" direction="in"/>
  <arg name="start_if_off" type="b" direction="in"/>
  <arg name="level" type="u" direction="out"/>
  <arg name="remaining" type="u" direction="out"/>
</method>
<method name="SetIntensity"><arg type="u" direction="in"/><arg type="b" direction="in"/><arg type="u" direction="out"/><arg type="u" direction="out"/></method>
<method name="GetIntensity"><arg type="u" direction="out"/><arg type="u" direction="out"/></method>
<signal name="Changed"><arg type="b"/><arg type="u"/></signal>
</interface></node>'''


class Torch:
    def __init__(self, root=LED, timeout=60, clock=time.monotonic):
        self.root, self.timeout, self.clock = Path(root), timeout, clock
        self.off()

    def off(self):
        (self.root / 'brightness').write_text('0')
        self.level = 0
        self.deadline = None

    def set(self, enabled):
        if not enabled:
            self.off()
        elif not self.level_state()[0]:
            self.set_level(HIGHEST_LEVEL, True)

    def set_level(self, level, start_if_off):
        if not 0 <= level < len(LEVEL_VALUES):
            raise ValueError('亮度档位须在 0 至 4 之间')
        self.set_intensity(LEVEL_VALUES[level], start_if_off)

    def set_intensity(self, level, start_if_off):
        if not 0 <= level <= LEVEL_VALUES[-1]:
            raise ValueError('亮度超出持续照明范围')
        if not level:
            self.off()
            return
        current, _ = self.intensity_state()
        if level == current or not (current or start_if_off):
            return
        if (self.root / 'flash_fault').read_text().strip():
            self.off()
            raise RuntimeError('闪光灯硬件报告故障，已保持关闭')
        (self.root / 'brightness').write_text(str(level))
        self.level = level
        if level > LEVEL_VALUES[-2]:
            if self.deadline is None:
                self.deadline = self.clock() + self.timeout
        else:
            self.deadline = None

    def level_state(self):
        raw, remaining = self.intensity_state()
        return next(i for i, v in enumerate(LEVEL_VALUES) if v >= raw), remaining

    def intensity_state(self):
        if self.deadline is not None and self.clock() >= self.deadline:
            self.off()
            return 0, 0
        value = int((self.root / 'brightness').read_text())
        if value != self.level or (self.level and (self.root / 'flash_fault').read_text().strip()):
            self.off()
            return 0, 0
        remaining = math.ceil(max(0, self.deadline - self.clock())) if self.deadline is not None else 0
        return self.level, remaining

    def state(self):
        level, remaining = self.level_state()
        return bool(level), remaining

    @property
    def is_active(self):
        return self.level > 0


def main():
    import gi
    gi.require_version('Gio', '2.0')
    from gi.repository import Gio, GLib
    torch = Torch()
    loop = GLib.MainLoop()
    connection = None
    last = False
    owner_session = None
    watchdog_id = 0

    def call(bus, path, interface, method, args, result):
        return connection.call_sync(
            bus, path, interface, method, args, GLib.VariantType.new(result),
            Gio.DBusCallFlags.NONE, 1200, None
        ).unpack()

    def authorize(sender):
        uid = call(
            'org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus',
            'GetConnectionUnixUser', GLib.Variant('(s)', (sender,)), '(u)'
        )[0]
        if uid == 0:
            return None
        pid = call(
            'org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus',
            'GetConnectionUnixProcessID', GLib.Variant('(s)', (sender,)), '(u)'
        )[0]
        try:
            session = call(
                'org.freedesktop.login1', '/org/freedesktop/login1', 'org.freedesktop.login1.Manager',
                'GetSessionByPID', GLib.Variant('(u)', (pid,)), '(o)'
            )[0]
        except GLib.Error:
            # GNOME Shell may run in user@UID.service, outside the login scope.
            user = call(
                'org.freedesktop.login1', '/org/freedesktop/login1', 'org.freedesktop.login1.Manager',
                'GetUser', GLib.Variant('(u)', (uid,)), '(o)'
            )[0]
            display = call(
                'org.freedesktop.login1', user, 'org.freedesktop.DBus.Properties', 'Get',
                GLib.Variant('(ss)', ('org.freedesktop.login1.User', 'Display')), '(v)'
            )[0]
            session = display[1]

        def prop(name):
            return call(
                'org.freedesktop.login1', session, 'org.freedesktop.DBus.Properties', 'Get',
                GLib.Variant('(ss)', ('org.freedesktop.login1.Session', name)), '(v)'
            )[0]

        if not (prop('Active') and not prop('Remote') and not prop('LockedHint') and prop('Class') == 'user'
                and prop('Type') in ('x11', 'wayland') and prop('User')[0] == uid):
            raise PermissionError('仅活动的本机桌面会话可操作手电筒')
        return session

    def stop_watchdog():
        nonlocal watchdog_id
        if watchdog_id:
            GLib.source_remove(watchdog_id)
            watchdog_id = 0

    def changed():
        nonlocal last
        enabled, remaining = torch.state()
        if connection is not None and enabled != last:
            connection.emit_signal(None, OBJECT, INTERFACE, 'Changed', GLib.Variant('(bu)', (enabled, remaining)))
        last = enabled
        return enabled

    def tick():
        nonlocal watchdog_id
        try:
            enabled = changed()
        except OSError:
            try:
                torch.off()
            except OSError:
                pass
            enabled = False
        if not enabled:
            watchdog_id = 0
            return False
        return True

    def sync_watchdog():
        nonlocal watchdog_id
        if torch.is_active:
            if not watchdog_id:
                watchdog_id = GLib.timeout_add(WATCHDOG_INTERVAL_MS, tick)
        else:
            stop_watchdog()

    def method(conn, sender, path, interface, name, parameters, invocation):
        nonlocal owner_session
        try:
            if name == 'SetEnabled':
                owner = authorize(sender)
                enabled = parameters.unpack()[0]
                torch.set(enabled)
                owner_session = owner if enabled else None
                changed()
                sync_watchdog()
                invocation.return_value(None)
            elif name == 'GetState':
                invocation.return_value(GLib.Variant('(bu)', torch.state()))
            elif name == 'GetBrightness':
                invocation.return_value(GLib.Variant('(uu)', torch.level_state()))
            elif name == 'GetIntensity':
                invocation.return_value(GLib.Variant('(uu)', torch.intensity_state()))
            elif name in ('SetBrightness', 'SetIntensity'):
                owner = authorize(sender)
                level, start_if_off = parameters.unpack()
                if name == 'SetIntensity':
                    torch.set_intensity(level, start_if_off)
                    level, remaining = torch.intensity_state()
                else:
                    torch.set_level(level, start_if_off)
                    level, remaining = torch.level_state()
                owner_session = owner if level else None
                changed()
                sync_watchdog()
                invocation.return_value(GLib.Variant('(uu)', (level, remaining)))
            else:
                invocation.return_dbus_error(INTERFACE + '.UnknownMethod', 'Unknown method')
        except (GLib.Error, PermissionError):
            invocation.return_dbus_error(INTERFACE + '.NotAuthorized', '仅解锁且活动的本机桌面会话或管理员可操作')
        except ValueError as exc:
            invocation.return_dbus_error(INTERFACE + '.InvalidBrightness', str(exc))
        except (OSError, RuntimeError) as exc:
            try:
                torch.off()
            except OSError:
                pass
            sync_watchdog()
            invocation.return_dbus_error(INTERFACE + '.HardwareError', str(exc))

    def acquired(conn, name):
        nonlocal connection
        connection = conn
        info = Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0]
        conn.register_object(OBJECT, info, method, None, None)

        def sleeping(conn, sender, path, iface, name, parameters, *unused):
            if parameters.unpack()[0]:
                torch.off()
                changed()
                sync_watchdog()

        conn.signal_subscribe(
            'org.freedesktop.login1', 'org.freedesktop.login1.Manager', 'PrepareForSleep',
            '/org/freedesktop/login1', None, Gio.DBusSignalFlags.NONE, sleeping
        )

        def session_changed(conn, sender, path, iface, name, parameters, *unused):
            if path != owner_session:
                return
            _, props, _ = parameters.unpack()
            if props.get('LockedHint') or props.get('Active') is False:
                torch.off()
                changed()
                sync_watchdog()

        conn.signal_subscribe(
            'org.freedesktop.login1', 'org.freedesktop.DBus.Properties', 'PropertiesChanged',
            None, None, Gio.DBusSignalFlags.NONE, session_changed
        )

    def stop(*unused):
        stop_watchdog()
        torch.off()
        loop.quit()
        return False

    try:
        gi.require_version('GLibUnix', '2.0')
        from gi.repository import GLibUnix
    except (ValueError, ImportError):
        GLibUnix = None
    add_signal = GLibUnix.signal_add if GLibUnix is not None else GLib.unix_signal_add
    for sig in (signal.SIGTERM, signal.SIGINT):
        add_signal(GLib.PRIORITY_DEFAULT, sig, stop)

    # Stage 7: Zero idle timers when torch is OFF; 250ms watchdog runs ONLY while torch is ON.
    name_id = Gio.bus_own_name(
        Gio.BusType.SYSTEM, BUS, Gio.BusNameOwnerFlags.NONE, acquired, None, lambda *args: stop()
    )
    try:
        loop.run()
    finally:
        stop_watchdog()
        torch.off()
        Gio.bus_unown_name(name_id)


if __name__ == '__main__':
    main()
