# Study 94 — DuoView Optimization Pack 1 Pre-Registration

**Date:** 2026-12-13  
**Base commit:** `44f909a13274612a271bc3c9f1ccce78582344d1` (`experiment/duoview-goalD-raster-20261119`, Build `#385`)  
**Branch:** `experiment/duoview-opt-pack1-20261213`  
**Target hardware:** STALKER 2 (UE 5.5), PSVR2 (`4060×3228`/eye), RTX 5070

## Purpose
Deliver a single clean Optimization Pack 1 on top of `#385` covering:
1. **Raster FPS (`Fill=Off`):** Dedicated lean `m4g_raster_off` PSO (stripping Fill=4, Switch 3, Switch 4, M3FillHole, Catmull-Rom, debug overlays), fused Glamarye inner+wide sharpening (eliminating redundant encode/decode round-trips and 72 scalar divides), hoisted-bracket `M1PullUvOff`, F2/F8 bracket-overlap step-selection fix, skipped discarded periphery tap at `weight == 1.0`, and signed VRS warp expansion.
2. **VRAM & Leak Cleanup:** `m4_depth_hi` 3→1 slice when `Fill=Off` (−78 MiB), lazy `m4_depth` 1024 fallback (−24 MiB), `GDHistory` `R8_UINT[2]` age + 256 B stats buffer + 2/6-slice depth/MV (−32.5 MiB cold, −52 MiB MV leak, no 65 MiB stats copy barrier), and debounced release of `m4g_pp` (−49.94 MiB) & `mv_texture` (−62.49 MiB).
3. **CPU / Sync / Bug Fixes:** 2s-gated `m21_stats()` + `last_used_age_us()`, 32-slot `goald_ts_index` bitmask recycling, deduplicated `inspect()`, lock-free `install_reset` fast-path, reduced `install()` loader-lock retries, cached Head-pose null SRV, cached `ID3D12GraphicsCommandList5`, and persistently mapped `m1_.constants`.
4. **Stereo Quality & History GPU:** XYZ head-scaling camera alignment (`3x/1x/1.5x`) for `fine_depth_camera`, analytical `d_curr = h * (R*r)_z / (1 - h * t_z)` reprojection, `CSGoalDHistory` window deduplication + zero-atomic TGSM reduction + branch fixes, `GDHorizontal` `float4` register packing, and 4 `Fill=4` correctness fixes (odd-size push-pull, `>8m` wire preservation, history mode-switch reset, `localSrc` & distance-gated 2-row cliff solver).

## Pre-Registered GO / NO-GO Thresholds
- **Raster GPU (RTX 5070, `Fill=Off`, same-spot ABBA, matched search steps `8/2` or `6/2`):**
  - **GO:** `>= 0.35 ms` AND `>= 9%` faster than `#380` (`3.733 ms` median) / `#385`, with unchanged `Fill=Off` visual quality.
- **History GPU (RTX 5070, Head pose, Confirm 8, limit 31.31):**
  - **GO:** median `<= 0.25 ms` AND p90 `<= 0.45 ms` (vs `#380` `0.529 / 1.124 ms`).
- **Cold VRAM (`Fill=Off`, Head pose, 3 XR slots):**
  - **GO:** `>= 120 MiB` lower UEVR-owned cold allocation (modelled **−134.5 MiB**) AND post-toggle leaks (`m4g_pp`, `mv_texture`, MV history slices) released after debounce.
- **Correctness & CI WARP:**
  - 100% green blocking CI (`duo_b40_tests`, `quad_tests`, `duo_pinned_tests`, `duo_tests`, `backend`, `portable-sanitizers`), 0 D3D12 debug-layer errors.
  - `m1_raster` DXBC SHA-256 (`4c0a2b75bbf2...`), all 1,527 `edge-baseline/` files, and all 40 `recon_v3` captures byte-identical to `#385`.
  - All new textured `Fill=4`, odd-size pyramid, `>8m` wire, history mode-switch, `d_curr` reprojection, XYZ `3x/1x/1.5x` head-scaling, F2/F8 fovea-border parity, signed VRS, and `m4g_raster_off` parity tests pass.
- **NO-GO:** Any visual regression in `Fill=Off`, any D3D12 debug-layer error, or failure to meet the above thresholds.
