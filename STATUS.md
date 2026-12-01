# UEVR Quad Views Mono — Status
Updated: 2026-12-01

## Daily drivers
- DuoView / UEVR: B318-333 Playable — `Tri-view B1 (Build51 base, 3 renders) Windows DLL #333` (`5e89842f`, run `43661391816`), pre-release `duoview-b318-333-daily`.
- Cheeky: `Cheeky 0.6.3 NR Batch 2 #10` (`2015a325`, run `43582307090`), pre-release `cheeky-0.6.3-batch2-r10-daily`.

## Active candidate (headset queue: 1 build)
- Branch `experiment/duoview-goalD-raster-20261119` (`44f909a1`): Build `#385` (run `45054964166`, CI WARP + D3D12 debug green, reviewed APPROVE) — carries FOV recovery, faster history confirm, and Goal D `Fill=4` hybrid. Ready for STALKER 2 / PSVR2 headset A/B test.
- Rollback: Build `#380` or daily driver `#333`.

## Active PRs
- No active Goal D PR yet (historical Draft PRs #1–#19 remain untouched; open 1 Draft PR for any new feature branch).

## Next
1. Run headset A/B test on Build `#385` (`44f909a1`) — reset `Background fill` to `Off` before quitting and capture log before relaunch.
2. Check FOV recovery, history median/p90 ms (goal <= 0.30 / 0.50 ms), and `Fill=4` GPU delta (gate <= +0.8 ms).
3. If `Fill=4` is GO, add textured-fovea + far-edge WARP tests before any default/daily-driver promotion.
