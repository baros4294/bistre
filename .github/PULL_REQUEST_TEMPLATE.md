## Summary
- What changed and why.

## Verification
- [ ] `just check-all` passes locally (formatting, `bistre-tool`, Clippy, i18n, Flutter/Dart analysis with `bistre_lints`, Rust & Dart tests).
- [ ] Minimal diff: reused or deleted existing code before adding new abstractions; every regression test failed before its fix.
- [ ] For UI/UX, layout, or motion changes: `just test-goldens` run, static Before/After screenshots and Linux gallery golden PNGs inspected, and a high-bitrate 60 fps H.264 MP4 walkthrough (`yuv420p`, `-movflags +faststart`, captured at `16 ms` VSYNC steps for `1920x1080` desktop with pointer cursor + click feedback and `390x844` mobile with thumb/touch tracking, encoded via `ffmpeg` instead of animated WebP or GIF89a, uploaded to `stitch/pr-assets`, and embedded natively with no local `/tmp/` paths) explicitly audited via `ffprobe` (`h264`, `yuv420p`, `60 fps`, `faststart`) and extracted start, mid-transition, and settled keyframes for motion smoothness, easing/spring settlement, frame-to-frame continuity, zero layout jank/glitches/overflows/clipping, zero blank or flash frames, and clean state transitions.
- [ ] Affected docs (`docs/ARCHITECTURE.md`, `docs/PROVIDERS_AND_AGENT.md`, `docs/UI_DESIGN.md`, `docs/CI_AND_RELEASE.md`, `README.md`, `CONTRIBUTING.md`) updated in the same PR.
- [ ] No API keys, credentials, or user data included.
