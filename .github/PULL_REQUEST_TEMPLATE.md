## Summary
- What changed and why.

## Verification
- [ ] `just check-all` passes locally (formatting, `bistre_guard`, Clippy, `cargo deny`, i18n, Flutter/Dart analysis with all 6 `bistre_lints` rules, Rust & Dart tests).
- [ ] Zero dead code or half-wired exports introduced (`just dead-code` reviewed; unused helpers, keys, and FFI wrappers deleted).
- [ ] Minimal diff: reused or deleted existing code before adding new abstractions; every regression test failed before its fix.
- [ ] For UI changes: `just ui-gallery` run and PNGs inspected across desktop, phone, 200% text, and RTL (`ar`).
- [ ] Affected docs (`docs/specs/*`, `docs/design/design.md`, `docs/adr/*`, `README.md`, `CONTRIBUTING.md`) updated in the same PR.
- [ ] No API keys, credentials, or user data included.
