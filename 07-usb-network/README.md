# 07 — USB-C Multi-Mode Network, Portable Display, AV Dock, HID/Macro Pad & USB/IP

Turns the TB710FU single USB-C port (`a600000.usb`) into a full bidirectional peripheral & networking hub with **4-way USB Gadget mutex** (prevents `g1`/`g_mass`/`g_acm`/`g_display`/`g_av`/`g_pro` conflicts) and a native **GNOME Shell 50 Quick Settings toggle (`tb-usb-net@local`, zero idle fork)**:

| Component | Tools | Capabilities |
| :--- | :--- | :--- |
| **USB Network & Multi-Mode Gadget** | `tb-usb-net.sh`, `tb-usb-net@local`, `install-prebuilt-modules.sh`, `build-usb-net-modules.sh` | USB Share NAT (`10.42.43.1/24` + `nftables` masquerade + host TUN/VPN policy bypass), Host Client (Android `rndis_host.ko`, iPhone `ipheth.ko` + `usbmuxd`, USB NICs), MTP, Virtual ISO Boot Drive, Virtual Mass Storage, USB Serial ACM. |
| **USB-C 3.2K Portable Display** | `usb-display/{tb-usb-display,tb-usb-display-gui,tb-hdmi-in,drive-files/}` | Single-cable 5 Gbps gateway-less USB-C NCM (`10.42.44.1/24`, never hijacks host PC internet) + auto-mounting virtual driver disk (`TB710FU_DSP`), Moonlight **Iris VA-API** 3.2K 120 Hz reception, macOS zero-app AirPlay wired monitor, and USB HDMI capture card fullscreen viewer. *(Note: Download Windows Apollo installer separately from [ClassicOldSong/Apollo](https://github.com/ClassicOldSong/Apollo/releases) if desired.)* |
| **Driverless USB-C AV Dock** | `usb-av-dock/{tb-usb-av-gadget,tb-usb-av,tb-usb-av-gui}` | Zero-driver modes for Windows/macOS/Linux/iOS/Switch/PS5: **UAC2 48 kHz 4-speaker USB DAC**, **13MP UVC 1080p/720p webcam**, or **composite UVC + UAC2 + WebRTC AEC mic conference dock**. |
| **Driverless USB-C Touchpad & BIOS Macro Pad** | `tb-usb-gadget-pro`, `tb-usb-hid-gui` | Zero-driver USB HID keyboard+mouse + 20-key BIOS/UEFI/StreamDeck macro pad (works even inside PC BIOS/UEFI!) + USB MIDI controller. |
| **USB/IP Network Passthrough** | `usbip/{tb-usbip,tb-usbip-gui}` | Share or attach real USB devices (serial programmers, dongles, card readers, gamepads) over LAN or Tailscale with pure `nftables` TCP/3240 private-LAN isolation and Wave 18 dual-module `bind`/`attach` fix. |

## Install & Rollback

```bash
# 1. Android RNDIS & iPhone USB tethering kernel modules (prebuilt for 7.2.6-tb710fu-20261124, or compile from source)
sudo bash install-prebuilt-modules.sh   # or: sudo bash build-usb-net-modules.sh

# 2. Install full USB-C gadget ecosystem & GNOME 50 extension (requires 09-kernel-modules for HID/UVC/UAC2/MIDI/USB-IP)
sudo bash setup-usb-network-switcher.sh

# Rollback
sudo bash setup-usb-network-switcher.sh --rollback
```
