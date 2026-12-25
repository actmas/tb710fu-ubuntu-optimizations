# 09 — Out-of-Tree Kernel Modules, BLE 5.4, Wi-Fi 7 Regdom & `ath12k` STA+AP Fix

All kernel enhancements follow the TB710FU zero-intrusion principle: **never overwrite `/boot/Image` or stock `/lib/modules/<kver>/kernel/*.ko`**. Modules install cleanly into `extra/` or `updates/` with strict `vermagic` and `struct net` ABI checks.

## Components

| Component | Script / Source | What It Unlocks |
| :--- | :--- | :--- |
| **35+ Missing Kernel Modules + ZRAM ZSTD + ADSP IRQ Fix** | `build-extra-modules.sh` | Downloads matching mainline `linux-<ver>.tar.xz` (`cdn.kernel.org`) and builds against live `/proc/config.gz`: `tcp_bbr`, `sch_fq`, `sch_fq_codel`, `sch_cake`, `wireguard` (ABI-safe CLI build preserving `struct net`), `nft_tproxy`/`nft_socket`, **ZRAM ZSTD**, `cifs`, `ksmbd`, `f2fs`, `dm-crypt`, `usbip-{core,host}`/`vhci-hcd`, `usb_f_{hid,uvc,uac2,midi}`, gamepads (`hid-playstation`, `hid-nintendo`, `xpad`, Logitech/Apple/Wacom), USB serial (`ch341`, `pl2303`), 5GbE/WWAN (`aqc111`, `cdc_mbim`, `qmi_wwan`), plus patched **`qcom_q6v5.ko`** stopping the 5 Hz ADSP handover IRQ storm. |
| **Bluetooth 5.4 BLE + LE Audio (ISO)** | `build-bluetooth-ble.sh` | Rebuilds `net/bluetooth` + `drivers/bluetooth` with `CONFIG_BT_LE=y`, `BT_LE_L2CAP_ECRED`, `BT_AOSPEXT`, `BT_MSFTEXT`, and patches `btqca.c` to derive each tablet's unique `BD_ADDR` dynamically from `qcom_serial_number` (`00:03:7F:<serial6>`). |
| **Persistent CN + 6 GHz Regdom Guard** | `wifi-regdom/tb_wifi_regdom_sync.c` (`install-wifi-regdom.sh`) | Lightweight cfg80211 module (`11 KB`) wrapping `wiphy->reg_notifier` so `ath12k` cannot reset `phy#0` back to world `country 00`. Keeps 5 GHz CH36 (`23 dBm`) / CH149 (`30 dBm`, non-NO-IR) + 6 GHz `320 MHz`. |
| **`ath12k` STA+AP Freeze & 5 GHz AP Patch** | `ath12k-ap-patch/patch_ath12k_fw_stats.py` (`apply-ath12k-patch.sh`) | Surgical 6-instruction ARM64 patch (SHA-256 + `objdump` verified, installed into `updates/tb710fu-wifi-ap/ath12k.ko`) fixing Linux 7.2 `ath12k_wmi_tlv_rssi_chain_parse()` `-71` → 4s `wiphy_lock` freeze during STA+AP concurrency and pushing native WCN7850 firmware `CN` regulatory domain for full-power 5 GHz AP beacons. |

## Usage

```bash
# Build & install 35+ extra modules + ZRAM ZSTD + qcom_q6v5 IRQ fix
sudo bash build-extra-modules.sh --install

# Build & install Bluetooth 5.4 BLE + LE Audio (ISO)
sudo bash build-bluetooth-ble.sh --install

# Install persistent CN + 6 GHz regdom guard
sudo bash wifi-regdom/install-wifi-regdom.sh

# Apply surgical ath12k STA+AP concurrency fix (verifies exact stock SHA-256)
sudo bash ath12k-ap-patch/apply-ath12k-patch.sh
```

Every script supports `--rollback` to cleanly remove `updates/`/`extra/` modules and run `depmod -a`.
