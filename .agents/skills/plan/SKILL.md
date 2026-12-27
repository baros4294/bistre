---
name: plan
description: Verify open scope, clarify ambiguities, audit callers and blast radius, assign risk tier, and write a minimal execution brief before editing code.
non_triggers:
  - Single-file trivial edits with clear scope
  - Pure bug reproduction without architectural ambiguity
reads:
  - docs/ARCHITECTURE.md
writes:
  - Execution brief in conversation before editing code
---

# Skill: Plan

## Procedure

1. Verify the requirement is genuinely open: inspect targeted files, callers, tests, fixtures, config, and exports. Act only on real, evidence-backed friction or flaws; if current code already satisfies every acceptance criterion under a verified check, report `NO-OP` and stop with zero diff.
2. Clarify early and challenge flawed premises plainly: when requirements conflict, logic is flawed, or a product, schema, or trust-boundary choice is ambiguous, push back directly without softening and batch blocking questions before writing code. Flag risky product or surface removals (such as removing the context ring or assistant tab) or preference-sensitive changes for user approval before opening a PR.
3. Assign a risk tier:
   - `R1 (Low)`: isolated local change with no schema, API, security, or data-loss impact.
   - `R2 (Production)`: multi-file change, public interface edit, state migration, or shared utility edit.
   - `R3 (High Assurance)`: auth/permissions, cryptography, Wallet Shield, concurrency, or process/safety paths.
4. Follow `SOUL.md` masterpiece mandate (go all out for extraordinary, masterpiece-level craft across UI/UX, motion, architecture, and performance; reject timid, safe, or lazy incremental tweaks; replace weak layers from scratch over patching; ground truth over heuristics): when available, use Context7 MCP (for up-to-date Flutter, Dart, Rust, and package docs) and Mobbin MCP (for real-world UI/UX and interaction flow patterns) strictly as inspiration and ground-truth reference, never copy-paste, to drive original, bespoke, breakthrough UI/UX and code craft; delete unused paths before adding, enforce show-don't-tell UI/UX (communicate state, hierarchy, and actions visually; strip redundant prose repeating visible UI) and unlimited-item scaling (design extensible selectors, pickers, and collections as clean vertical lists or compact vertical fuzzy-searchable dropdowns rather than horizontal item lists or chip rows), and keep only changes that beat baseline metrics or remove net complexity while preserving layer boundaries.
5. Decompose into an ordered sequence of atomic edits. List exact file paths, symbols to touch, what to delete or reuse, the owning doc update explaining the invariant and why it exists, the high-signal structural test or guard (with clear doc pointers, not brittle one-off regexes) that locks it permanently, and the verification command for each step.
6. Summarize scope, file map, abstention/repro status, decisions, rejected alternatives, and risk tier before editing.

## Guardrails

- Do not edit production code, tests, or dependencies while executing this skill.
- Do not invent unrequested requirements, flags, polish, or speculative layers.
- Flag any irreversible operation (destructive migration, external API write, credential change) and any risky product/surface removal (such as removing the context ring or assistant tab) or preference-sensitive change for explicit user approval before opening a PR.

## Exit Check

- Every file in the plan has an evidence-backed reason to change and every caller of modified signatures is listed.
- An executable verification command (`just check-all`, plus `just test-goldens`, inline Before/After PNG tables, and an explicit universally decodable full-range 60 fps CFR H.264 High@L4.2 MP4 walkthrough audit via `16 ms` VSYNC capture using `apps/bistre_app/test/support/demo_pointer_overlay.dart` at Desktop `1920x1080` with a crisp white (`#FFFFFF`) modern vector pointer (high-contrast `~1.5 px` solid near-black `#0D0D0D` outline, soft drop shadow underneath, eased trajectories, press-down scale, crisp hairline click ring; zero glowing blobs or dated shapes) and Mobile Full HD portrait `1080x2340` (`devicePixelRatio: 3.0` on `360x780`) or `1080x1920` (`3.0` on `360x640`) with a modern iOS/Android-grade 3x Retina white-theme touch indicator (crisp white translucent `#FFFFFF` disc + high-contrast `~1.5 px` dark `#0D0D0D` outer ring + soft drop shadow underneath + high-contrast expanding release ripple for tap-down/hold/release and smooth swipe/scroll tracking; zero clunky circles), encoded via `tools/assemble_demo_mp4.py` (`--preset desktop-1080p` / `--preset mobile-1080x2340`) with `ffmpeg` `-c:v libx264 -profile:v high -level:v 4.2 -pix_fmt yuv420p -vf "scale=in_range=full:out_color_matrix=bt709:out_range=full" -colorspace bt709 -color_primaries bt709 -color_trc bt709 -color_range pc -fps_mode cfr -r 60 -preset slow -crf 1 -maxrate 25M -bufsize 50M -movflags +faststart`, never `-color_range tv`, `-crf 0`, `-profile:v high444`, or `yuv444p`, linked on `stitch/pr-assets` via `[Watch Desktop 1080p 60fps MP4](https://...)` / `[Watch Mobile 1080p 60fps MP4](https://...)` without `<video>` tags, and verified with `ffprobe` (`h264`, `High`, `level <= 42`, `yuv420p`/`yuvj420p`, `color_range=pc`, `bt709`, strict CFR `60/1`, `faststart` with `moov` before `mdat`, `<= 10 MiB` target) and start/mid-transition/settled keyframes for UI/UX, layout, or motion edits) is named before implementation starts.
