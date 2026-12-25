# 10 — Wireless, Concurrent Wi-Fi 6/7 Hotspot, Hardened SMB3, BBR+FQ, RDP & iPhone Ecosystem

## Components

| Directory | Tools & Configs | Highlights |
| :--- | :--- | :--- |
| `wifi-compat/` | `tb-wifi-compat.py`, `wifi-vht-blacklist.conf` | Switches legacy VHT disable from global to opt-in SSID blacklist, restoring full WCN7850 Wi-Fi 5/6/7 (VHT/HE/EHT 80/160/320 MHz) negotiation. |
| `concurrent-hotspot/` | `tb-wifi-ap`, `tb-wifi-ap-gui`, GNOME 50 extension `tb-wifi-ap@local` | WCN7850 dual-channel STA+AP concurrent repeater hotspot (Wi-Fi 6 5 GHz 80 MHz / 2.4 GHz DBS / Wi-Fi 7 WPA3-SAE), QR code sharing, **Wi-Fi 7 channel congestion scanner**, live client speed/kick, and `inherit` (follow host TUN/VPN) vs `direct` routing. Pair with `09-kernel-modules/ath12k-ap-patch/` for freeze-free 5 GHz AP concurrency. |
| `lan-share-ksmbd/` | `tb-lan-share` | On-demand Linux in-kernel **SMB3 (`ksmbd.ko`)** LAN share. Masks `ksmbd.service` on boot, stores credentials `0600`, isolates TCP/445 to private LAN/Tailscale via pure `nftables` `table inet tb_lan_share`, and unloads `ksmbd.ko` when off. |
| `network-stack/` | `95-tb710fu-net-bbr-fq.conf`, `tb-net-qdisc.sh`, `tb-wowlan`, `tb-rdp` | TCP **BBR + FQ**, multi-queue `mq 1:` + per-queue `sch_fq` helper (eliminating `pfifo_fast`), on-demand WCN7850 Magic Packet **WoWLAN** CLI, and **on-demand GNOME RDP** (`tb-rdp`, disables autostart & frees TCP/3389 + 63 MB RAM when off). |
| `iphone-ecosystem/` | `tb-iphone-hub`, `tb-iphone-drop`, `tb-iphone-usb` | Native GTK4/libadwaita iPhone Interop Center: zero-app QR AirDrop web portal & bidirectional clipboard + iOS Back-Tap Shortcuts API, AirPlay 2 / BT speaker / SMB3 / GSConnect shortcuts, and wired USB-C pairing + `ifuse` photo/file mount. |

## Install & Rollback

```bash
sudo bash install-wireless-suite.sh

# Rollback
sudo bash install-wireless-suite.sh --rollback
```
