# PROJECT SOURCE ROOT

**Generated:** 2026-11-19
**Commit:** b86c43f
**Branch:** main

## OVERVIEW
Root container for FocusIn macOS application development.

## STRUCTURE
```
source/
├── app/      # Teacher and Student macOS applications
├── backend/  # Cloudflare Workers licensing service
├── tools/    # Build, signing, and diagnostics CLI
└── web/      # Landing page for Cloudflare Pages
```

## WHERE TO LOOK
| Task | Location | Notes |
|---|---|---|
| macOS apps | `source/app/` | Core SwiftUI application logic |
| License Worker | `source/backend/` | Cloudflare Workers backend |
| CLI Tools | `source/tools/` | Build and signing scripts |
| Marketing | `source/web/` | Static site content |

## COMMANDS
```bash
# Build DMGs
bash source/tools/build.sh all
# Generate Xcode projects
cd source/app && xcodegen generate
```
