# WEB KNOWLEDGE BASE

**Overview**
Marketing and landing pages for FocusIn.

**Where to Look**
| Task | Location | Notes |
|---|---|---|
| Public site | `public/` | Standard marketing pages |
| Apple site | `site-apple/` | Apple-focused landing pages |

**Commands**
```bash
# Develop
wrangler dev
# Deploy
wrangler deploy
```

**Notes**
- Vanilla JavaScript, zero external dependencies.
- Hosted on Cloudflare Pages.
- Subdirectory-based site variants (`public`, `site-apple`).
- Content is largely static.

**Anti-Patterns**
- Avoid heavy framework dependencies; stick to vanilla JS to maintain zero-dependency footprint.
- Do not store sensitive data in frontend site files.
