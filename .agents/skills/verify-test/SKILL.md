---
name: verify-test
description: Author high-signal tests resistant to weak assertions, audit diffs for regressions or test-harness tampering, and assemble deterministic acceptance evidence before completion or merge.
non_triggers:
  - Initial architecture scoping before implementation exists
reads:
  - docs/ARCHITECTURE.md
writes:
  - Test files
---

# Skill: Verify

## Procedure

1. Audit `git diff` against task scope and `SOUL.md` mandates: verify every edit upholds the masterpiece mandate (bold, from-scratch craft across UI/UX, motion, architecture, and performance; no timid, safe, or lazy incremental patches over weak layers), show-don't-tell UI/UX (visual state/hierarchy over redundant explanatory prose), unlimited-item scaling (clean vertical lists or compact vertical fuzzy-searchable dropdowns over horizontal extensible item/chip rows), anti-AI-slop hygiene (zero decorative emoji, gratuitous gradients, heavy/raw glow shadows, nested bordered boxes, marketing buzzwords, instructional filler, LLM narration comments, parrot docstrings, or dead compat shims), zero U+2014 em dashes, clean minimal markdown, and keeps only what beats the baseline on ground-truth metrics or deletes complexity. Check all modified callers, error paths, and reversibility, confirm risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes were flagged for user approval before opening a PR, and flag unnecessary churn or weak logic plainly without softening.
2. Lock invariants permanently and reject weak tests:
   - Assert observable outputs, state transitions, and boundary/failure cases (empty, bounds, invalid input, permission/concurrency checks), never "runs without throwing".
   - Prefer high-signal structural tests and guards with actionable error messages pointing back to the owning doc over brittle one-off regex checks, and prove every new or modified check locks its invariant by confirming it fails without the fix, on a negative case, or under targeted mutation so the same defect is never solved twice.
3. Run deterministic gates in order via `just check` / `just check-all`:
   - Static checks (format, `bistre-tool` (`check`, `i18n-check`, `ffi-isolation`), `cargo clippy -D warnings`, `dart analyze` + `bistre_lints`, `cargo-deny`).
   - Targeted unit and integration tests for modified modules.
   - Full regression suite (`just check-all`) plus `just test-goldens`, PNG review, inline Before/After PNG tables (which render inline on GitHub), updated Linux gallery goldens, and an explicit 60 fps H.264 MP4 walkthrough audit on every UI/UX, layout, or motion PR: deterministic `16 ms` VSYNC capture (Full HD `1920x1080` desktop with pointer cursor + click feedback and true Full HD portrait mobile at `1080x2340` physical pixels via `devicePixelRatio: 3.0` on a `360x780` logical viewport, or `1080x1920` via `devicePixelRatio: 3.0` on `360x640` logical, never 1x logical pixels like `390x844`, with crisp 3x Retina rendering and smooth 60 fps thumb/touch tracking at comfortable medium pacing), encoded via `ffmpeg` as H.264 MP4 (`libx264 -profile:v high -level 4.2`, `-pix_fmt yuv420p`, strict CFR 60 fps `-fps_mode cfr -r 60` or `-vsync cfr -r 60`, BT.709 color tags `-colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range tv`, `-preset slow -crf 14` or `-crf 15` if needed to stay `<= 10 MiB` per file for GitHub attachments, `-maxrate 20M -bufsize 40M`, `-movflags +faststart`, never animated WebP or GIF89a, keeping crisp 1 px hairlines, typography, and 60 fps motion clean on GitHub and social platforms), uploaded to `stitch/pr-assets` with no local `/tmp/` paths and presented without `<video>` HTML tags (GitHub's Markdown sanitizer strips `<video>` and does not auto-embed repo-hosted `.mp4` URLs) using clean Markdown links `[Watch Desktop 1080p 60fps MP4](https://...)` and `[Watch Mobile 1080p 60fps MP4](https://...)` alongside the inline Before/After PNG tables, and audited via `ffprobe` (`h264` High@L4.2, `yuv420p`, CFR `60 fps`, BT.709 `bt709`/`tv`, `faststart`, `<= 10 MiB`) plus extracted start, mid-transition, and settled keyframes for end-to-end motion smoothness, easing and spring settlement, frame-to-frame continuity, zero layout jank/glitches/overflows/clipping, zero blank or flash frames, and clean state transitions.
4. For `R2`/`R3` changes, audit the final `git diff` against `AGENTS.md`.
5. Report exact commands run, pass/fail outcomes, test-strength proof, and any `NOT RUN` gaps.

## Guardrails

- Never claim a check passed without observing its verbatim exit code and output after the final edit.
- Never weaken assertions, relax lints, or bypass guard ratchets to force a green run; follow `SOUL.md` and `AGENTS.md` invariant 6.
- Mark unavailable runners (Android device, Linux host) explicitly as `NOT RUN` with the reason.

## Exit Check

- End with the `AGENTS.md` invariant 10 receipt: commands passed, `NOT RUN` gates, and residual risks or `shortcut:` markers.
