## Summary
- What changed and why.

## Verification
- [ ] `just check-all` passes locally (formatting, `bistre-tool`, Clippy, i18n, Flutter/Dart analysis with `bistre_lints`, Rust & Dart tests).
- [ ] Minimal diff: reused or deleted existing code before adding new abstractions; every regression test failed before its fix.
- [ ] For UI changes: `just test-goldens` run and golden PNGs inspected.
- [ ] Affected docs (`docs/specs/*`, `docs/DESIGN.md`, `docs/adr/*`, `README.md`, `CONTRIBUTING.md`) updated in the same PR.
- [ ] No API keys, credentials, or user data included.
