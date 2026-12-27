## Summary
- What changed and why.

## Verification
- [ ] `just check-all` passes locally (formatting, `bistre-tool`, Clippy, i18n, Flutter/Dart analysis with `bistre_lints`, Rust & Dart tests).
- [ ] Minimal diff: reused or deleted existing code before adding new abstractions; every regression test failed before its fix.
- [ ] For UI/UX, layout, or motion changes: `just test-goldens` run, static screenshots and Linux gallery golden PNGs inspected, and full 60 fps animated WebP walkthrough (`docs/assets/bistre-demo-60fps.webp`, regenerated at `16 ms` VSYNC steps via `cd apps/bistre_app && BISTRE_CAPTURE_DEMO=1 flutter test --no-pub test/demo_capture.dart` and `python3 tools/assemble_demo_webp.py`) audited for motion smoothness, easing/spring settlement, frame-to-frame continuity, zero layout jank/glitches/overflows/clipping, zero blank or flash frames, and clean state transitions.
- [ ] Affected docs (`docs/ARCHITECTURE.md`, `docs/PROVIDERS_AND_AGENT.md`, `docs/UI_DESIGN.md`, `docs/CI_AND_RELEASE.md`, `README.md`, `CONTRIBUTING.md`) updated in the same PR.
- [ ] No API keys, credentials, or user data included.
