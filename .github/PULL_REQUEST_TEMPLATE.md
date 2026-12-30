## Summary
- What changed and why.

## Verification
- [ ] `just check-all` passes locally (formatting, `bistre-tool`, Clippy, i18n, Flutter/Dart analysis with `bistre_lints`, Rust & Dart tests).
- [ ] Minimal diff: reused or deleted existing code before adding new abstractions; every regression test failed before its fix.
- [ ] For UI/UX, layout, or motion changes: `just test-goldens` run, inline Before/After PNG tables and Linux gallery golden PNGs inspected, and a full-range 60 fps CFR H.264 High@L4.2 MP4 walkthrough (16 ms VSYNC steps, Desktop `1920x1080` + Mobile `1080x2340` or `1080x1920` at `3.0` DPR, uploaded under `temp/` on the single-commit orphan `pr-previews` branch without cloning `main`, linked without `<video>` tags, and audited via `ffprobe` + start/mid/settled keyframes) verified per `docs/UI_DESIGN.md` (`MP4 Walkthrough Verification`).
- [ ] Affected docs (`docs/ARCHITECTURE.md`, `docs/PROVIDERS_AGENT.md`, `docs/UI_DESIGN.md`, `docs/CI_RELEASE.md`, `README.md`, `CONTRIBUTING.md`) updated in the same PR.
- [ ] No API keys, credentials, or user data included.
