
On branch feat/airplay-engine:
1. Preserve existing code without regression; introduce additive AirPlay 2 architecture.
2. Redo sound casting function using AirPlay 2 reverse-engineered technology:
   - Nanosecond host time anchoring (mach_absolute_time / CMClockGetHostTimeClock) and PTS presentation timestamps.
   - RTP-style packet framing (sequence numbers, timestamp anchor, SSRC/clock ID, audio format header).
   - Adaptive jitter buffer with time-synchronous playback on student receiver (multi-room style phase alignment).
3. Implement multi-screen sharing:
   - Discover and enumerate all displays via ScreenCaptureKit (content.displays).
   - Support multi-display selection and streaming (display ID tagging in stream packets).
   - Student receiver support for multi-display rendering or display switching.
4. Git commit each verified increment and push to origin/feat/airplay-engine.
