# SUBTREE DIGEST: release

## LOCATIONS WRITTEN
- `release/AGENTS.md` (score: 10, distinct domain) — Manages distribution artifacts, DMG bundles, and code-signing staging pipelines.

## SKIPPED LOCATIONS (Parent Covers)
- `release/stable` (score: 0) — Binary DMG output directory (`FocusIn-Teacher.dmg`, `FocusIn-Student.dmg`, Delta editions).
- `release/alpha` (score: 0) — Binary preview DMG output directory with experimental audio broadcast support (`FocusIn-Alpha-*.dmg`).
- `release/staging-rel` (score: 1) — Intermediate uncompressed `.app` staging, `focusin-signing.cer`, and `install-cert.sh`.
- `release/staging-alpha` (score: 1) — Intermediate uncompressed `.app` staging for alpha channel.

## CROSS-SUBTREE FACTS FOR ROOT
- **Artifact Generation**: Managed strictly by `source/tools/build.sh` (builds `stable`, `alpha`, `delta` variants via swiftc directly without Xcode).
- **Git Ignore**: Entire `release/` directory is excluded from version control via `.gitignore`, containing only transient build outputs and documentation (`release/README.md`, `release/AGENTS.md`).
- **Signing & Trust**: Uses ad-hoc or self-signed certificates packaged alongside `install-cert.sh` inside staging directories to enable Gatekeeper bypassing during testing on student iMac labs.
- **Variant Matrix**:
  - `stable`: Video-only screen broadcast, full kiosk lock, zero audio render pipeline overhead.
  - `alpha`: Video + 48kHz stereo system audio broadcasting via SoundCast v2 / AVAudioEngine.
  - `delta`: Multi-display support, dynamic Wi-Fi SSID tracking, and modern Apple Pro Studio dark theme.
