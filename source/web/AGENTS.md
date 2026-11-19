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
- **Asset Optimization**: Optimize all static assets manually (images, icons) before adding them. No image processing build pipeline is currently configured.
- **Consistency**: Maintain visual consistency across variants (`public` vs `site-apple`) by adhering to `FocusInTheme` tokens defined in the main application codebase.
- **Deployment**: Manual deployment using `wrangler pages deploy` is currently used. Ensure GitHub Actions integration is planned for CI/CD.

**Anti-Patterns**
- Avoid heavy framework dependencies; stick to vanilla JS to maintain zero-dependency footprint.
- Do not store sensitive data in frontend site files.
- Avoid dynamic server-side rendering for static marketing content.
