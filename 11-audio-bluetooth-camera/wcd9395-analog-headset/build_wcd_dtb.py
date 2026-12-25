#!/usr/bin/env python3
"""Generate tb710fu-qmp-wcd.dtb from live /boot/tb710fu-qmp.dtb by adding WCD9395 RX playback DAI link."""
import re
import subprocess
import sys
from pathlib import Path

BASE = Path(__file__).resolve().parent
ORIG_DTS = BASE / "tb710fu-qmp.orig.dts"
OUT_DTS = BASE / "tb710fu-qmp-wcd.dts"
OUT_DTB = BASE / "tb710fu-qmp-wcd.dtb"

s = ORIG_DTS.read_text()

# 1. Verify no phandle 0x1f1 collision
phs = {int(x, 16) for x in re.findall(r"phandle = <(0x[0-9a-fA-F]+)>", s)}
assert 0x1f1 not in phs, "phandle 0x1f1 already in use!"
assert 0x15c in phs and 0xc9 in phs and 0x156 in phs and 0x15b in phs, "expected audio phandles missing!"

# 2. Add phandle = <0x1f1>; to soundwire@6ad0000 (RX SoundWire master)
swr1_pat = r'(soundwire@6ad0000 \{\n\t\t\tcompatible = "qcom,soundwire-v2\.0\.0";)'
m = re.search(swr1_pat, s)
assert m, "soundwire@6ad0000 node not found"
if "phandle =" not in s[m.start():m.start()+250]:
    s = s[:m.start()] + 'soundwire@6ad0000 {\n\t\t\tphandle = <0x1f1>;\n\t\t\tcompatible = "qcom,soundwire-v2.0.0";' + s[m.end():]

# 3. Prepend WCD9395 headphone routing to sound { audio-routing = ...; }
route_target = 'audio-routing = "AMIC1", "MIC BIAS1",'
route_replace = 'audio-routing = "IN1_HPHL", "HPHL_OUT", "IN2_HPHR", "HPHR_OUT", "AMIC1", "MIC BIAS1",'
assert route_target in s, "sound audio-routing not found"
s = s.replace(route_target, route_replace, 1)

# 4. Add wcd-playback-dai-link inside sound { ... } (keeping aw-spk, dp0, wcd-capture untouched!)
wcd_pb_block = """
\t\twcd-playback-dai-link {
\t\t\tlink-name = "WCD Playback";

\t\t\tcpu {
\t\t\t\tsound-dai = <0x156 0x71>;
\t\t\t};

\t\t\tcodec {
\t\t\t\tsound-dai = <0x15c 0x00 0x1f1 0x00 0xc9 0x00>;
\t\t\t};

\t\t\tplatform {
\t\t\t\tsound-dai = <0x15b>;
\t\t\t};
\t\t};
"""
anchor = "\t\twcd-capture-dai-link {"
assert anchor in s, "wcd-capture-dai-link anchor not found"
assert "wcd-playback-dai-link {" not in s, "wcd-playback-dai-link already exists"
s = s.replace(anchor, wcd_pb_block.lstrip("\n") + "\n" + anchor, 1)

OUT_DTS.write_text(s)
subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(OUT_DTB), str(OUT_DTS)], check=True)

# 5. Verify compiled DTB nodes via fdtget
for path, prop in [
    ("/sound/aw-spk-dai-link", "link-name"),
    ("/sound/dp0-dai-link", "link-name"),
    ("/sound/wcd-capture-dai-link", "link-name"),
    ("/sound/wcd-playback-dai-link", "link-name"),
    ("/sound/wcd-playback-dai-link/cpu", "sound-dai"),
    ("/sound/wcd-playback-dai-link/codec", "sound-dai"),
    ("/soc@0/soundwire@6ad0000", "phandle"),
]:
    val = subprocess.check_output(["fdtget", str(OUT_DTB), path, prop], text=True).strip()
    print(f"  [VERIFIED] {path} {prop} = {val}")
print(f"OK: built {OUT_DTB} ({OUT_DTB.stat().st_size} bytes)")
