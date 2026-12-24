# 07 — USB Dual-Mode Network Switcher & Tethering Modules

Provides full bidirectional USB networking on the TB710FU Type-C port (`a600000.usb`) plus a native **GNOME Shell 50 Quick Settings toggle** (`tb-usb-net@local`):

1. **USB Share Mode (Gadget CDC NCM + NAT)**: Shares the tablet's Wi-Fi internet over USB-C to a laptop or another device (`usb0` on `10.42.43.1/24`, `systemd-run` managed `dnsmasq` DHCP, `nftables` masquerade + MSS clamping, and policy-routing bypass so NAT works cleanly alongside VPN/TUN clients).
2. **USB Client / Host Mode**: Switches the Type-C controller to `host` role, auto-loads USB NIC / phone tethering drivers (`cdc_ncm`, `cdc_ether`, `r8152`, `ax88179_178a`, `rndis_host`, `ipheth`), starts `usbmuxd` for iPhone Personal Hotspot, and auto-connects via NetworkManager + udev.
3. **Off Mode**: Cleanly tears down DHCP/NAT rules, unbinds USB Gadget, and disconnects external USB NICs.

## Kernel Modules (`rndis_host.ko` & `ipheth.ko`)

The stock `7.2.6-tb710fu-20261124` kernel omits Android RNDIS (`rndis_host`) and iPhone USB tethering (`ipheth`). Choose one:

- **Fast path (kernel `7.2.6-tb710fu-20261124`)**: Install verified prebuilt modules (`SHA256SUMS` + `vermagic` checked automatically):
  ```bash
  sudo bash install-prebuilt-modules.sh
  ```
- **Compile from mainline source (any kernel version)**: Downloads matching `linux-<ver>.tar.xz`, imports `/proc/config.gz`, builds only `rndis_host.ko` & `ipheth.ko`, checks `vermagic`, and installs them:
  ```bash
  sudo bash build-usb-net-modules.sh
  ```

## Install Switcher & GNOME Quick Settings Extension

```bash
sudo bash setup-usb-network-switcher.sh

# CLI status & control
/usr/local/sbin/tb-usb-net.sh status
sudo /usr/local/sbin/tb-usb-net.sh set share
sudo /usr/local/sbin/tb-usb-net.sh set client
sudo /usr/local/sbin/tb-usb-net.sh set off
```
