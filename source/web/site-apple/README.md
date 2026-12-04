# FocusIn — Official Landing Page (`site-apple`)

Clean, modern Apple-style landing page and interactive live classroom simulator for FocusIn.

Built with **vanilla HTML, CSS, and JavaScript** — zero external dependencies, ultra-low GPU footprint, and compiled into `source/web/public/` via `source/tools/build-site-apple.py`.

---

## Highlights

1. **Apple Product Aesthetic**
   - Clean SF Pro / system typography hierarchy with tight display tracking.
   - Glassmorphic translucent navigation bar with backdrop blur and scroll state.
   - Pure radial gradient ambient glows (zero heavy Gaussian blur shaders) and off-screen animation pausing.
   - Interactive bento grid with mouse-following spotlight gradients.
   - High-contrast Focus Lock showcase.

2. **Interactive Live Demo (Trilingual: EN / 繁 / 简)**
   - **Broadcast Source Mac**: Live macOS studio preview with quality modes, Focus Lock, and 48 kHz SoundCast v2 audio toggle.
   - **6 Student iMac Receivers**: Interactive grid of connected iMacs (`iMac 01` – `iMac 06`) with per-Mac selection, live latency sparkline, and Kiosk lock overlay.
   - **Full Trilingual Sync**: Switching between `EN`, `繁`, and `简` updates both static copy and live demo / download channel controls without losing state.

3. **Direct Downloads (Stable + Alpha Audio)**
   - Release channel switcher + direct one-click DMG links for both:
     - **Stable (`v1.5.12` — Video & Classroom Control)**: `FocusIn-Teacher.dmg` and `FocusIn-Student.dmg`
     - **Alpha (`v1.5.12-alpha` — Video + 48 kHz System Audio)**: `FocusIn-Alpha-Teacher.dmg` and `FocusIn-Alpha-Student.dmg`
   - Verified Homebrew tap command (`brew tap marco-crypto-debug/focusin && brew install --cask focusin-teacher focusin-student`).

---

## Directory Structure

```
source/web/
├── site-apple/                 # Single source of truth for the website
│   ├── index.html              # Semantic, accessible HTML structure
│   ├── styles.css              # Design system, bento grid, animations
│   ├── app.js                  # Live demo, download channel switcher, i18n
│   ├── README.md               # Documentation
│   └── assets/
│       └── focusin-icon.svg    # Scalable macOS squircle app icon
├── public/                     # Generated Cloudflare Pages output (do not edit manually)
│   ├── index.html
│   ├── _headers
│   └── assets/focusin-icon.svg
└── wrangler.toml               # Cloudflare Pages configuration
```

---

## Build & Local Preview

Compile `site-apple` into `public/`:

```bash
python3 source/tools/build-site-apple.py
```

Preview locally:

```bash
python3 -m http.server 8080 --directory source/web/site-apple
```

---

## Deployment (Cloudflare Pages)

```bash
python3 source/tools/build-site-apple.py
bunx wrangler pages deploy source/web/public --project-name focusin
```
