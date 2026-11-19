# BACKEND KNOWLEDGE BASE

**Overview**
Cloudflare Workers licensing service providing Ed25519-signed license keys.

**Where to Look**
| Task | Location | Notes |
|---|---|---|
| License Worker | `license-worker/` | ES Module worker implementing the licensing logic |
| Docs | `docs/architecture.html` | Architectural documentation |

**Commands**
```bash
# Deploy worker
npx wrangler deploy
```

**Notes**
- Uses Cloudflare Workers for edge-based license issuance.
- Ed25519 signature verification matches the offline logic in `source/app/Shared/Utility/LicenseManager.swift`.
- Ensure environment variables for Ed25519 keys are configured in Cloudflare Dashboard.
- Worker uses ES Module syntax.

**Anti-Patterns**
- Do not store plain text private keys; use Cloudflare Secret management.
- Avoid large dependencies in worker; stay lightweight for performance.
