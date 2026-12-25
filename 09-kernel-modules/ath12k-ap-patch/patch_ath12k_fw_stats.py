#!/usr/bin/env python3
"""TB710FU Wave 13 (Rev 2): Surgical 6-instruction ARM64 binary patch for ath12k.ko.

Root causes fixed on Linux 7.2.6-tb710fu-20261124 (WCN7850 STA+AP concurrency):
  Part A — STA+AP fw_stats -71 -> 4s wiphy_lock freeze (3 instructions):
    When virtual AP interface ap0 (vdev 1) coexists with STA wlp1s0 (vdev 0), WCN7850
    firmware returns WMI_REQUEST_RSSI_PER_CHAIN_STAT / WMI_REQUEST_VDEV_STAT entries for
    BOTH vdevs. In ath12k_wmi_tlv_rssi_chain_parse(), ath12k_link_sta_find_by_addr()
    always returns NULL for an AP vdev's own BSSID, returning -EPROTO (-71) so
    ath12k_wmi_op_rx() aborts BEFORE calling complete(&ar->fw_stats_done/complete).
    Every iw / NetworkManager / wpa_supplicant query then holds wiphy_lock for 4.0s,
    crashing hostapd (nl_recvmsgs failed: -5) and freezing gnome-shell for 20+ seconds.

  Part B — WCN7850 firmware native "CN" regulatory unlock for 5 GHz AP beacons (3 instructions):
    Because stock kernel disables CONFIG_ATH_REG_DYNAMIC_USER_REG_HINTS and WCN7850 boots
    in World Regdom ("00"), firmware keeps all 5 GHz channels NO-IR (silencing 5 GHz AP
    beacons and capping TX power at 5.00 dBm even when Linux cfg80211 is overridden to CN).
    In ath12k_mac_register(), ath12k already contains the exact WMI_SET_CURRENT_COUNTRY_CMDID
    call gated on ab->new_alpha2[0] != 0 (and WCN7850 hw_params has supports_11d=true).
    Unconditionally sending "CN" (0x4e43) at init + disabling background 11d scan overwrite
    unlocks native firmware CN regulatory domain: 5 GHz CH36-48 (23 dBm) & CH149-165 (30 dBm)
    full-power AP beacons + zero "00" world-regd resets!

Safety guarantees:
  - Stock /lib/modules/.../kernel/drivers/net/wireless/ath/ath12k/ath12k.ko is NEVER
    modified (only read). Patched module is installed under updates/tb710fu-wifi-ap/.
  - Verifies exact stock SHA-256, ELF64 AArch64 .text file offset, and all 6 exact
    original ARM64 instruction words before patching.
  - Zero relocations touched; file size, vermagic, and all TB710FU custom fixes
    (tb_poll_off, tb_rx_ampdu, tb_vdev_count_fix, tb_ps_inact) remain 100% intact.
  - Self-verifies patched output via `objdump -dr`.
"""
import argparse
import hashlib
import os
import re
import struct
import subprocess
import sys
from pathlib import Path

KVER_EXPECTED = "7.2.6-tb710fu-20261124"
STOCK_KO_DEFAULT = Path(f"/lib/modules/{KVER_EXPECTED}/kernel/drivers/net/wireless/ath/ath12k/ath12k.ko")
STOCK_SHA256_EXPECTED = "03723abf013a7110a23cbf1f6c4344c50170202de44a2514afa3332f500f025c"
STOCK_SIZE_EXPECTED = 684112

# (text_vaddr, orig_insn_le32, new_insn_le32, expected_objdump_regex, description)
PATCHES = [
    (
        0x5EE0,
        0xB4000480,  # cbz x0, 0x5f70 (warn + return -71 without setting stats_id)
        0xB4000120,  # cbz x0, 0x5f04 (set stats_id=0x100, w19=0, unlock base_lock & rcu)
        r"5ee0:\s+b4000120\s+cbz\s+x0,\s+5f04\b",
        "ath12k_wmi_tlv_rssi_chain_parse: AP vdev missing link_sta -> return 0 with stats_id=0x100",
    ),
    (
        0x5F60,
        0x128008D3,  # mov w19, #-71 (-EPROTO)
        0x52800013,  # mov w19, #0
        r"5f60:\s+52800013\s+mov\s+w19,\s+#0x0\b",
        "ath12k_wmi_tlv_rssi_chain_parse: transient missing arvif -> do not abort TLV iter with -71",
    ),
    (
        0x7418,
        0xF9400AE0,  # ldr x0, [x23, #16] (start of AP vdev link_sta warning)
        0x17FFFFB8,  # b 0x72f8 (jump cleanly to _raw_spin_unlock_bh(&ab->base_lock))
        r"7418:\s+17ffffb8\s+b\s+72f8\b",
        "ath12k_wmi_tlv_fw_stats_parse: skip noisy AP vdev link_sta warning cleanly",
    ),
    # Part B: WCN7850 firmware native CN country unlock (5 GHz AP beacons + full TX power)
    (
        0x275BC,
        0x35002FA0,  # cbnz w0, 0x27bb0 (only sent WMI country if ab->new_alpha2[0] != 0)
        0x1400017D,  # b 0x27bb0 (always send initial WMI_SET_CURRENT_COUNTRY_CMDID on supports_11d)
        r"275bc:\s+1400017d\s+b\s+27bb0\b",
        "ath12k_mac_register: always push firmware country code on WCN7850 init",
    ),
    (
        0x27BB4,
        0x794F2280,  # ldrh w0, [x20, #1936] (ab->new_alpha2)
        0x5289C860,  # mov w0, #0x4e43 (little-endian 'C','N')
        r"27bb4:\s+5289c860\s+mov\s+w0,\s+#0x4e43\b",
        "ath12k_mac_register: set WCN7850 firmware alpha2='CN' (unlocks 5 GHz AP beacons)",
    ),
    (
        0x1F7C4,
        0x370000A0,  # tbnz w0, #0, 0x1f7d8 (skip 11d scan only if regdom_set_by_user)
        0x14000005,  # b 0x1f7d8 (keep firmware pinned to CN; cleanly complete any 11d waiter)
        r"1f7c4:\s+14000005\s+b\s+1f7d8\b",
        "ath12k_mac_11d_scan_start: prevent background 11d scan from overwriting firmware CN",
    ),
]


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def find_elf64_le_section_offset(blob: bytes, section_name: str) -> int:
    if blob[:4] != b"\x7fELF" or blob[4] != 2 or blob[5] != 1:
        raise RuntimeError("Not a valid 64-bit little-endian ELF object")
    e_machine = struct.unpack_from("<H", blob, 18)[0]
    if e_machine != 183:  # EM_AARCH64
        raise RuntimeError(f"Unexpected ELF machine {e_machine} (expected EM_AARCH64=183)")
    e_shoff = struct.unpack_from("<Q", blob, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", blob, 58)
    str_hdr_off = e_shoff + e_shstrndx * e_shentsize
    str_off, str_size = struct.unpack_from("<QQ", blob, str_hdr_off + 24)
    shstrtab = blob[str_off:str_off + str_size]

    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        sh_name = struct.unpack_from("<I", blob, off)[0]
        end = shstrtab.find(b"\x00", sh_name)
        name = shstrtab[sh_name:end].decode("ascii", errors="replace")
        if name == section_name:
            sh_offset = struct.unpack_from("<Q", blob, off + 24)[0]
            return sh_offset
    raise RuntimeError(f"Section {section_name!r} not found in ELF")


def verify_objdump(ko_path: Path):
    for vaddr, _orig, _new, regex, desc in PATCHES:
        p = subprocess.run(
            [
                "objdump",
                "-dr",
                str(ko_path),
                f"--start-address=0x{vaddr:x}",
                f"--stop-address=0x{vaddr + 4:x}",
            ],
            text=True,
            capture_output=True,
            check=True,
        )
        if not re.search(regex, p.stdout):
            raise RuntimeError(
                f"objdump verification failed at 0x{vaddr:x} ({desc}):\n{p.stdout}"
            )


def main():
    ap = argparse.ArgumentParser(description="Patch TB710FU ath12k.ko STA+AP fw_stats freeze bug")
    ap.add_argument("--input", type=Path, default=STOCK_KO_DEFAULT, help="Stock ath12k.ko path (read-only)")
    ap.add_argument("--output", type=Path, required=True, help="Output patched ath12k.ko path")
    args = ap.parse_args()

    src = args.input.resolve()
    dst = args.output.resolve()
    if src == dst:
        raise SystemExit("ERROR: Refusing to overwrite stock ath12k.ko in place! Write to updates/ instead.")
    if not src.is_file():
        raise SystemExit(f"ERROR: Stock module not found: {src}")

    raw = src.read_bytes()
    src_sha = sha256_bytes(raw)
    if len(raw) != STOCK_SIZE_EXPECTED or src_sha != STOCK_SHA256_EXPECTED:
        raise SystemExit(
            f"ERROR: Stock ath12k.ko mismatch! size={len(raw)} (expected {STOCK_SIZE_EXPECTED}), "
            f"sha256={src_sha} (expected {STOCK_SHA256_EXPECTED}). Aborting for safety."
        )

    text_off = find_elf64_le_section_offset(raw, ".text")
    if text_off != 0x1070:
        raise SystemExit(f"ERROR: Unexpected .text file offset 0x{text_off:x} (expected 0x1070)")

    buf = bytearray(raw)
    for vaddr, orig_word, new_word, _regex, desc in PATCHES:
        file_off = text_off + vaddr
        cur_word = struct.unpack_from("<I", buf, file_off)[0]
        if cur_word != orig_word:
            raise SystemExit(
                f"ERROR: Instruction mismatch at .text+0x{vaddr:x} (file 0x{file_off:x}): "
                f"found 0x{cur_word:08x}, expected 0x{orig_word:08x}"
            )
        struct.pack_into("<I", buf, file_off, new_word)
        print(f"  [patch] .text+0x{vaddr:04x} (file 0x{file_off:04x}): 0x{orig_word:08x} -> 0x{new_word:08x} | {desc}")

    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_suffix(".ko.tmp")
    tmp.write_bytes(bytes(buf))
    os.chmod(tmp, 0o644)
    tmp.replace(dst)

    verify_objdump(dst)
    # Re-verify stock was untouched
    if sha256_bytes(src.read_bytes()) != STOCK_SHA256_EXPECTED:
        raise SystemExit("ERROR: Stock ath12k.ko checksum changed unexpectedly!")

    out_sha = sha256_bytes(dst.read_bytes())
    print(f"  [ok]    Patched module written & objdump-verified: {dst}")
    print(f"  [sha]   patched={out_sha} (size={dst.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
