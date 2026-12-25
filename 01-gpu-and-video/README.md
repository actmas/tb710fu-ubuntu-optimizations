# 01 — Adreno 750 GPU Driver Optimization, Chrome White-Block Fix & 4K VA-API

## Root Cause Analysis (Adreno 750 / Ubuntu 26.04 Mesa `26.2.4`)

1. **Kernel `drm/msm` & UBWC are healthy**: `/dev/dri/renderD128` (`CHIP_ID=0xffff43051401`, `GMEM_SIZE=3 MiB`, `HIGHEST_BANK_BIT=16`, `UBWC_SWIZZLE=6`, `MACROTILE_MODE=1`) passes cross-process UBWC/TILED3/LINEAR DMA-BUF verification with `bad_px=0` and `MSM_PARAM_FAULTS=0`.
2. **Chrome partial white-block corruption (`Mesa #16656`)**: Stock Ubuntu 26.04 Mesa `26.2.4` Freedreno `FD750` suffers 100% reproducible pixel corruption on `GL_EXT_shader_framebuffer_fetch` + `GL_EXT_multisampled_render_to_texture` (1,021 corrupted pixels even with `FD_MESA_DEBUG=noubwc,nolrz,nolrzfc,notile,noblit,noscis`).
3. **Missing Mesa `26.3.3` A750 fixes**: `0b6d4318` (`fbfetch + msrtt`), `b8acd368` (GMEM blit sync before `fbfetch`), `be7b8f8a` (VSC prim stream overflow), `3eabb8d1` (`TPL1_A2D_WINDOW_OFFSET` on A7XX), `c98528e8` (A7xx autotune fences), YUV/NV12 DMA-BUF alignment, and LRZ/icache errata.
4. **Freedreno explicit-sync heuristic bug (`Mesa #16387`)**: Disabling implicit sync on Wayland causes partial-damage flicker/white frames; fixed via `disable_explicit_sync_heuristic=true` in `configs/.drirc` and `mesa-patches/05-tb710fu-driconf-explicit-sync-16387.patch`.

## Measured Impact

- **`glmark2` offscreen**: `986` (legacy Mutter cap) / `1053` (legacy Chrome `noubwc`) → **`1742` (+76.7% / +65.4%)**
- **`glmark2` shading**: `1064 FPS` → **`2551 FPS` (2.4×)**
- **Chrome 4K H.264/HEVC/VP9**: Native Freedreno `FD750` (full UBWC/LRZ/Tile/Blit/Scissor) + Zero-Copy VA-API (`qcom_drv_video.so`), **-22% CPU** compared to Zink.

## Building User-Space Mesa `26.3.3+` (Recommended)

Build Mesa `26.3.3` into `~/.local/opt/mesa-26.3.3-tb710fu` without touching system `/usr/lib`:

```bash
git clone --branch mesa-26.3.3 --depth 1 https://gitlab.freedesktop.org/mesa/mesa.git /tmp/mesa-26.3.3
cd /tmp/mesa-26.3.3
for p in /path/to/01-gpu-and-video/mesa-patches/*.patch; do git apply "$p"; done

meson setup build \
  --prefix="$HOME/.local/opt/mesa-26.3.3-tb710fu" \
  --buildtype=release \
  -Dplatforms=wayland,x11 \
  -Dgallium-drivers=freedreno,zink,llvmpipe \
  -Dvulkan-drivers=freedreno \
  -Dfreedreno-kmds=msm \
  -Dglx=dri -Degl=enabled -Dgbm=enabled -Dglvnd=enabled \
  -Dc_link_args='-Wl,-rpath,$ORIGIN' -Dcpp_link_args='-Wl,-rpath,$ORIGIN'
ninja -C build install
```

## Install & Rollback

```bash
# 1. Install Qualcomm Iris VA-API 4K driver (verifies SHA-256)
sudo bash vaapi/install-vaapi.sh

# 2. Apply user-space GPU configs, Chrome wrapper & login self-heal guard (~57ms oneshot, 0 resident RAM)
bash apply.sh

# 3. Optional: sync /etc/environment.d/80-tb710fu-gpu.conf (removes legacy system-wide noubwc cap)
sudo bash sync-system-env.sh

# 4. Optional: Adreno 750 OpenCL 3.0 (Rusticl), Hexagon 45 TOPS CDSP NPU, Iris HW Encoder/Recorder & GPU Monitor
sudo bash opencl-and-compute/install-compute-media.sh

# 5. Optional: 4K streaming TCP sysctl tuning & load streaming/youtube-fullscreen-fix/ as unpacked Chromium extension
sudo bash streaming/optimize-youtube-4k.sh

# Verify anytime
~/.local/bin/tb710fu-gpu-guard --check
tb-hw-encode test

# Rollback
bash rollback.sh
sudo bash vaapi/install-vaapi.sh --rollback
sudo bash opencl-and-compute/install-compute-media.sh --rollback
```
