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
# Build all variants
bash source/tools/build.sh all
# Build specific variant
bash source/tools/build.sh stable
```

**Notes**
- Requires `swiftc` installed (Xcode Command Line Tools).
- Ed25519 keys generated here must be synchronized with `backend/`.
- **Build Variants**: Manage stable and alpha via `build.sh` conditional compilation flags (Delta/Beta channels are retired).
- **Signing & Notarization**: Use `sign-focusin.sh` to sign binaries. Ensure valid Developer ID Application certificate in keychain. Notarization requires `xcrun notarytool` submission after signing.
- **Diagnostics**: `multicast_probe.py` is essential for diagnosing local network mDNS/multicast issues. When adding new tools, follow the existing pattern of simple, dependency-free shell/Python scripts.

**Anti-Patterns**
- Do not check-in `private.pem` to version control; use local key generation.
- Do not run build scripts with elevated privileges unless required.
- Do not hardcode paths in scripts; use relative paths from the tool's directory.

