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
# Develop locally
npx wrangler dev
# Deploy worker
npx wrangler deploy
# View live logs
npx wrangler tail
```

**Notes**
- Uses Cloudflare Workers for edge-based license issuance.
- Ed25519 signature verification matches the offline logic in `source/app/Shared/Utility/LicenseManager.swift`.
- Ensure environment variables for Ed25519 keys are configured in Cloudflare Dashboard.
- Worker uses ES Module syntax.
- **Key Rotation**: Implement key rotation by maintaining a versioned map of public keys if necessary.
- **Deployment**: Use `wrangler.toml` for environment-specific configurations (staging vs production).

**Anti-Patterns**
- Do not store plain text private keys; use Cloudflare Secret management (`wrangler secret put`).
- Avoid large dependencies in worker; stay lightweight for performance.
- Avoid excessive logging in production as it increases Cloudflare Workers CPU time usage.
