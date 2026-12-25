#!/usr/bin/python3
"""TB710FU Wi-Fi VHT/HE/EHT negotiation manager (blacklist mode).

Unlocks full WCN7850 Wi-Fi 5/6/7 (VHT/HE/EHT 80/160/320 MHz) negotiation on all
networks by default, while allowing specific legacy/quirky AP SSIDs to be added
to /etc/tb710fu/wifi-vht-blacklist.conf (one SSID per line) to apply disable_vht=1.
"""
import logging
import os
from pathlib import Path
import socket

import dbus
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

SERVICE = 'fi.w1.wpa_supplicant1'
BASE = '/fi/w1/wpa_supplicant1'
INTERFACE = SERVICE + '.Interface'
NETWORK = SERVICE + '.Network'
PROPERTIES = 'org.freedesktop.DBus.Properties'
BLACKLIST_FILE = Path('/etc/tb710fu/wifi-vht-blacklist.conf')

logging.basicConfig(level=logging.INFO, format='%(message)s')
DBusGMainLoop(set_as_default=True)
bus = dbus.SystemBus()


def properties(path):
    return dbus.Interface(bus.get_object(SERVICE, path), PROPERTIES)


def load_blacklist():
    entries = set()
    try:
        for raw in BLACKLIST_FILE.read_text(encoding='utf-8').splitlines():
            line = raw.strip()
            if not line or line.startswith('#'):
                continue
            entries.add(line)
    except OSError:
        pass
    return entries


def get_network_ssid(network):
    network_id = str(network).rsplit('/', 1)[-1]
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as control:
            control.settimeout(1)
            control.bind(f'\0tb-wifi-compat-{os.getpid()}')
            control.connect('/run/wpa_supplicant/wlp1s0')
            control.send(f'GET_NETWORK {network_id} ssid'.encode('ascii'))
            raw = control.recv(256).rstrip(b'\r\n').decode('utf-8', errors='ignore')
            if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
                return raw[1:-1]
            return raw
    except OSError:
        return ''


def apply(network, _values=None, path=None):
    try:
        interface = path or str(network).rsplit('/Networks/', 1)[0]
        if str(properties(interface).Get(INTERFACE, 'Ifname')) != 'wlp1s0':
            return
        if not Path('/sys/module/ath12k/parameters/tb_poll_off').exists():
            return
        ssid = get_network_ssid(network)
        blacklist = load_blacklist()
        disable_vht = 1 if (ssid and ssid in blacklist) else 0
        properties(network).Set(
            NETWORK, 'Properties',
            dbus.Dictionary({'disable_vht': dbus.Int32(disable_vht)}, signature='sv'))
        if disable_vht:
            logging.info('Applied VHT compatibility workaround for blacklisted SSID')
        else:
            logging.info('Enabled full VHT/HE/EHT negotiation (disable_vht=0)')
    except dbus.DBusException as error:
        logging.warning('Compatibility setting failed: %s', error.get_dbus_name())


def existing():
    try:
        for interface in properties(BASE).Get(SERVICE, 'Interfaces'):
            for network in properties(interface).Get(INTERFACE, 'Networks'):
                apply(network, path=interface)
    except dbus.DBusException:
        pass
    return False


def owner_changed(_name, _old, new):
    if new:
        GLib.idle_add(existing)


bus.add_signal_receiver(
    apply, signal_name='NetworkAdded', dbus_interface=INTERFACE,
    bus_name=SERVICE, path_keyword='path')
bus.add_signal_receiver(
    owner_changed, signal_name='NameOwnerChanged',
    dbus_interface='org.freedesktop.DBus', arg0=SERVICE)
existing()
notify = os.environ.get('NOTIFY_SOCKET')
if notify:
    address = '\0' + notify[1:] if notify.startswith('@') else notify
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as ready:
        ready.connect(address)
        ready.sendall(b'READY=1')
logging.info('Wi-Fi compatibility listener ready (blacklist mode: VHT/HE/EHT unlocked)')
GLib.MainLoop().run()
