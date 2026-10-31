# Product

<!-- impeccable:product-schema 1 -->

## Platform

web

## Users
Primary users are instructors, teachers, and computer lab supervisors managing Mac classrooms (K-12 schools, universities, professional training centers, creative media and coding workshops). Secondary users are students receiving live instruction and broadcasts on their assigned Macs.

## Product Purpose
FocusIn is a zero-dependency, local-network classroom management and screen broadcasting system for macOS. It enables instructors to broadcast their screen and system audio to all student Macs simultaneously with near-zero latency, lock screens and input for student focus, and coordinate classroom devices without requiring cloud accounts, external hardware transmitters, or internet connectivity.

## Positioning
Unlike cloud-dependent conference software (Zoom, Teams, Google Meet) or heavyweight enterprise MDM suites that consume external bandwidth and require user accounts, FocusIn operates 100% locally over LAN/Wi-Fi using native Apple frameworks (ScreenCaptureKit, VideoToolbox hardware H.264 encoding/decoding, Bonjour mDNS discovery, and UDP multicast). It requires zero dongles, zero cloud services, and zero account sign-ups.

## Operating Context
- Mac computer classrooms, school labs, university computer centers, and corporate training labs.
- Local Area Network (LAN) / Wi-Fi subnet with Bonjour auto-discovery and optional IGMP snooping.
- Distribution via standalone macOS DMG packages (TeacherApp controller and StudentApp kiosk receiver) targeting macOS 13+.
- Public web presence hosted on Cloudflare Pages.

## Capabilities and Constraints
- High-performance screen and system audio broadcast to 1-50+ student Macs.
- Ultra-low latency (~12-30ms) via native hardware-accelerated H.264 streams and UDP multicast / WebSocket fallback.
- Full-screen Focus Lock at `.screenSaver` level with CGEventTap input interception and a 60-second emergency unlock window (⌘⇧U).
- Remote file cleanup and display brightness controls.
- Marketing website deployed via Cloudflare Pages (`source/web/public/`).
- Native apps run unsandboxed for system-level screen capture and accessibility input interception.

## Brand Commitments
- Apple-native aesthetics: clean SF Pro display typography, refined glassmorphic surfaces, precise status telemetry, and restrained macOS accent styling.
- Absolute local privacy: strictly offline-first, zero telemetry, zero tracking, and no external data egress.

## Evidence on Hand
- Production macOS builds and release DMGs in `release/` and GitHub Releases (`FocusIn-Delta-Teacher.dmg`, `FocusIn-Delta-Student.dmg`).
- Existing landing page implementations in `source/web/site/FocusIn官網.html`, `source/web/public/index.html`, and `source/web/site-apple/`.
- Native Swift multi-target architecture in `source/app/`.

## Product Principles
1. Absolute Local Sovereignty: Classroom instruction must never depend on internet connectivity or external cloud availability.
2. Hardware-First Performance: Utilize Apple Silicon hardware encoders and ScreenCaptureKit for smooth, low-overhead streaming.
3. Decisive Classroom Control: Screen locks and broadcasts engage instantly and reliably, balanced by transparent emergency unlock escapes.
4. Honest Engineering: Zero bloat, zero unnecessary dependencies, and no artificial feature gating behind cloud subscriptions.

## Accessibility & Inclusion
- High-contrast visual focus states and legible typographic hierarchies.
- Full respect for `prefers-reduced-motion` across animated web elements and live interactive demonstrations.
- Accessible semantic HTML structure, keyboard navigation, and ARIA labels.
