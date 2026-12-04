# FocusIn `FOCUSIN_ALPHA` Opaque-Box E2E Test Suite

This directory implements the requirement-driven, opaque-box End-to-End (E2E) test suite (Tiers 1–4) for FocusIn `FOCUSIN_ALPHA` (`1 -> 2 Relays -> Downstream`, `>= 1080p` low-latency video, continuous `48 kHz` stereo `FZS2` audio, Tier-2 congestion isolation, and Alpha `.app`/`.dmg` packaging).

## Architecture
- **Zero Source Coupling**: Does not modify or import any source files from `source/app/`. Compiles standalone using Apple SDK frameworks (`Foundation`, `Network`, `VideoToolbox`, `CoreVideo`, `CoreMedia`, `AVFAudio`).
- **Real Execution**: Uses real `VTCompressionSession`/`VTDecompressionSession` hardware H.264 encode/decode, real `ws://` WebSocket servers/clients, real Darwin BSD UDP multicast (`239.255.42.99`), real `StudentAppAlpha` / `TeacherAppAlpha` subprocesses verified via `~/Library/Logs/FocusIn-diag.log`, and real `codesign` / `plutil` / `hdiutil` verification.
- **Parallel M1–M4 Gating**:
  - Default (`auto`) mode reports pending parallel implementation milestones as `SKIP (pending M2|M3|M4)` and exits `0` if all active tests pass.
  - `--strict` mode fails on any pending milestone skip.

## Usage
```bash
# Run all Tiers (builds Alpha first)
bash source/tools/tests/e2e/run_e2e.sh

# Run all Tiers against existing release/alpha/ artifacts
bash source/tools/tests/e2e/run_e2e.sh --tier all --skip-build

# Run a single tier with JSON report
bash source/tools/tests/e2e/run_e2e.sh --tier 1 --skip-build --report /tmp/focusin_t1.json

# Strict mode (requires M1-M4 deliverables to be landed)
bash source/tools/tests/e2e/run_e2e.sh --tier all --skip-build --strict
```

## Coverage Matrix (`N = 6` Features E1–E6)
| Tier | Scope | Test Count | Target Minimum |
|---|---|---:|---:|
| Tier 1 | Feature Coverage (E1–E6, 6 each) | 36 | >= 30 (>= 5/feature) |
| Tier 2 | Boundary & Corner Cases (E1–E6) | 32 | >= 30 (>= 5/feature) |
| Tier 3 | Cross-Feature Pairwise Combinations | 7 | >= 6 |
| Tier 4 | Real-World Classroom Workloads | 5 | >= 5 |
| **Total** | **All Tiers** | **80** | **>= 71** |

## Cleanup Guarantees
- Spawned `.app` processes are terminated via `SIGTERM`/`SIGKILL` (never AppleEvents, bypassing `QuitGuard` modal dialogs).
- Temporary DMG mounts created during `hdiutil attach` are detached via `hdiutil detach -force` in `defer`, `atexit`, signal handlers, and `run_e2e.sh`'s `trap ... EXIT`.
