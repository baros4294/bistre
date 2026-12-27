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
   - Full regression suite (`just check-all`) plus `just test-goldens`, PNG review, inline Before/After PNG tables (which render inline on GitHub), updated Linux gallery goldens, and an explicit universally decodable full-range 60 fps CFR H.264 High@L4.2 MP4 walkthrough audit on every UI/UX, layout, or motion PR: deterministic `16 ms` VSYNC capture at comfortable medium pacing (Desktop `1920x1080` at 60 fps CFR with a crisp white (`#FFFFFF`) modern vector pointer featuring a high-contrast `~1.5 px` solid near-black (`#0D0D0D`) outline, soft drop shadow underneath, natural eased motion trajectories, subtle press-down scale, and crisp hairline click ring with zero generic glowing blobs or dated shapes; Mobile Full HD portrait `1080x2340` (`devicePixelRatio: 3.0` on `360x780`) or `1080x1920` (`3.0` on `360x640`) at 60 fps CFR, never 1x logical pixels like `390x844`, with a modern iOS/Android-grade white-theme touch indicator at 3x Retina using a crisp white translucent (`#FFFFFF`) disc, high-contrast `~1.5 px` dark (`#0D0D0D`) outer ring, soft drop shadow underneath, tactile press-down state, high-contrast expanding release ripple, and smooth swipe/scroll tracking with zero clunky circles), encoded via `ffmpeg` as universally decodable full-range H.264 High@L4.2 MP4 (`-c:v libx264 -profile:v high -level:v 4.2 -pix_fmt yuv420p -vf "scale=in_range=full:out_color_matrix=bt709:out_range=full" -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range pc -fps_mode cfr -r 60 -preset slow -crf 1 -maxrate 25M -bufsize 50M -movflags +faststart`, stepping CRF up slightly via `tools/assemble_demo_mp4.py` if needed to stay `<= 10 MiB`, never `-color_range tv`, `-crf 0`, `-profile:v high444`, or `yuv444p` which break browser and hardware decoding, never animated WebP or GIF89a, preserving crisp 1 px hairlines, typography, full-range color, and 60 fps motion), uploaded to `stitch/pr-assets` with no local `/tmp/` paths and presented without `<video>` HTML tags (GitHub's Markdown sanitizer strips `<video>` and does not auto-embed repo-hosted `.mp4` URLs) using clean Markdown links `[Watch Desktop 1080p 60fps MP4](https://...)` and `[Watch Mobile 1080p 60fps MP4](https://...)` alongside the inline Before/After PNG tables, and audited via `ffprobe` (`h264`, `High`, `level <= 42`, `yuv420p`/`yuvj420p`, `color_range=pc`, `bt709`, strict CFR `60/1`, `faststart` with `moov` before `mdat`, `<= 10 MiB` target) plus extracted start, mid-transition, and settled keyframes for end-to-end motion smoothness, easing and spring settlement, frame-to-frame continuity, zero layout jank/glitches/overflows/clipping, zero blank or flash frames, and clean state transitions.
4. For `R2`/`R3` changes, audit the final `git diff` against `AGENTS.md`.
5. Report exact commands run, pass/fail outcomes, test-strength proof, and any `NOT RUN` gaps.

## Guardrails

- Never claim a check passed without observing its verbatim exit code and output after the final edit.
- Never weaken assertions, relax lints, or bypass guard ratchets to force a green run; follow `SOUL.md` and `AGENTS.md` invariant 6.
- Mark unavailable runners (Android device, Linux host) explicitly as `NOT RUN` with the reason.

## Exit Check

- End with the `AGENTS.md` invariant 10 receipt: commands passed, `NOT RUN` gates, and residual risks or `shortcut:` markers.
