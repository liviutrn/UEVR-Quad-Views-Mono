# UEVR Quad Views Mono — Working Rules

Experimental eye-tracked foveated rendering (DuoView) for Unreal Engine VR (DX12 / OpenXR, tested on PSVR2 / STALKER 2).

## Workflow rules (all coding agents)
- First read `STATUS.md` and say `STATUS read: <its Updated date>`.
- One feature = one Draft PR = one builder. Keep working on this feature's existing Draft PR; if you cannot push to its branch, say so instead of opening a new PR.
- `Save` = commit, push, and update the PR description (`Done` / `Next` / `How to test`).
- Update `STATUS.md` (max 20 lines: repo-wide state + active PR links only) as the last step before merging or when active PRs change.
- Ask before merging, force-pushing, deleting branches/files, or changing CI/secrets. Keep paid GitHub Actions spend at $0 and trigger Windows builds only on PRs/manual dispatch.
- The owner is not a programmer and tests on a Windows VR PC using GitHub Actions zips: end every task with exact test steps in plain English.

## Project engineering rules
- **State evidence level on every claim:** `compiled` / `CI WARP` / `simulation` / `headset` / `hypothesis`. WARP and CPU simulations do not prove real visual quality or RTX GPU milliseconds.
- **Identify builds fully:** `<workflow> #<run_number> (<commit 8>)` plus run ID.
- **Branching & builds:** Build Windows DLLs only via GitHub Actions on `experiment/<component>-<topic>-<YYYYMMDD>` branches (never on `main`), with a clear written purpose and pre-registered absolute + relative GO/NO-GO thresholds. No-Go is a valid outcome.
- **Headset test gate:** Before recommending a headset test, confirm CI is green, relevant simulations pass, and the Draft PR includes plain-English test steps + rollback instructions.
- **Preservation:** Daily-driver builds are preserved as GitHub pre-releases (`<component>-<id>-daily`). Never delete branches, tags, or releases without explicit approval.
