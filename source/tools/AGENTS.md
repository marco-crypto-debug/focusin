# TOOLS KNOWLEDGE BASE

**Overview**
Build, code-signing, diagnostic, and licensing utility tools.

**Where to Look**
| Task | Location | Notes |
|---|---|---|
| Build | `build.sh` | Main swiftc build script |
| Signing | `sign-focusin.sh` | Gatekeeper management |
| Licensing | `gen-license-key.js` | Ed25519 license key generator |

**Commands**
```bash
# Build all
bash source/tools/build.sh all
```

**Notes**
- Requires `swiftc` installed.
- Ed25519 keys generated here must be synchronized with `backend/`.
- `fix-gatekeeper.sh` is essential for debugging notarization issues on test devices.
- `multicast_probe.py` is useful for diagnosing mDNS/multicast issues in classrooms.

**Anti-Patterns**
- Do not check-in `private.pem` to version control; use local key generation.
- Do not run build scripts with elevated privileges unless required.

