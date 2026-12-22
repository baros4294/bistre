# Bistre Terminal Design System Specification

Canonical language-neutral visual specification for all Bistre CLI tools (`bistre_guard`, `bistre_i18n`, `just` task wrappers, and the native Rust `bistre-lint-ast` guard). All colors, glyphs, layout caps, and environment variables live in `tools/cli_ui/tokens.json` and are mirrored 1:1 in `tools/bistre_i18n/lib/cli_ui.dart` and `tools/bistre-lint-ast/src/guard/terminal_tokens.rs`.

## 1. Warm Editorial Bistre Palette

| Token | Role | Truecolor Hex | RGB | ANSI-16 SGR |
|---|---|---|---|---|
| `accent` | Warm Amber / Bistre Ink brand chrome | `#D4945A` | `212, 148, 90` | `33` |
| `accentSoft` | Parchment / Sepia secondary highlight | `#E6C39A` | `230, 195, 154` | `93` |
| `success` | Sage Green pass glyphs and borders | `#7EB88A` | `126, 184, 138` | `32` |
| `error` | Terracotta Red failure pills, carets, borders | `#D96B52` | `217, 107, 82` | `31` |
| `warning` | Ochre Gold warnings and slow-outlier timings | `#E0B054` | `224, 176, 84` | `33` |
| `muted` | Warm Slate timings, gutters, secondary notes | `#8C857B` | `140, 133, 123` | `90` |
| `border` | Muted Walnut box frames and dividers | `#5C5349` | `92, 83, 73` | `90` |
| `text` | Warm Ivory primary message and code text | `#EAE3D9` | `234, 227, 217` | `37` |

## 2. Capability Detection & Graceful Degradation

Every terminal surface resolves capabilities deterministically from process environment and TTY state:

1. **Color mode (`ColorMode`):**
   - `NO_COLOR` present and non-empty ALWAYS forces `ColorMode.none` (takes precedence over `FORCE_COLOR` and `CLICOLOR_FORCE`).
   - `TERM=dumb` forces `ColorMode.none`.
   - Non-TTY stdout defaults to `ColorMode.none` unless `FORCE_COLOR` or `CLICOLOR_FORCE` is set (and not `0`) with `NO_COLOR` absent.
   - Truecolor (`ColorMode.truecolor`) activates when `COLORTERM` contains `truecolor` or `24bit`, `WT_SESSION` is non-empty, or `TERM_PROGRAM` matches `WezTerm`, `iTerm.app`, `vscode`, `ghostty`, `kitty`, or `alacritty`.
   - Interactive ANSI TTYs without truecolor signaling degrade to `ColorMode.ansi16`.
2. **Glyph mode (`GlyphMode`):**
   - `GlyphMode.unicode` uses rounded box drawing (`U+256D..U+2570`, `U+2500`, `U+2502`, `U+251C`, `U+2524`), pass/fail/warn/skip/pointer marks (`U+2713`, `U+2717`, `U+25B2`, `U+25CB`, `U+25B8`), progress blocks (`U+2588`, `U+2591`), and geometric spinner frames (`U+25D0..U+25D3`).
   - `GlyphMode.ascii` activates whenever `ColorMode.none`, `TERM=dumb`, `BISTRE_ASCII=1`, or a non-UTF-8 POSIX locale is detected. It renders `[ok]`, `[fail]`, `[warn]`, `[skip]`, `>`, `+`, `-`, `|`, `#`, `-`, and ASCII spinner frames `-\|/`.
   - Source files store Unicode glyphs as `\uXXXX` escapes so tracked files contain zero literal dingbat or emoji runes.
3. **Hyperlink mode (OSC-8):**
   - Emits `ESC ] 8 ; ; file:///<abs-path> ESC \ <label> ESC ] 8 ; ; ESC \` only when stdout is a TTY, `ColorMode != none`, `NO_COLOR` is absent, `TERM != dumb`, and `CI` is not `true`/`1`.
   - Otherwise emits plain `path:line:col`.
4. **Visible width discipline:**
   - All box borders and right-aligned timings compute column width after stripping CSI (`ESC [ ... m`) and OSC-8 (`ESC ] 8 ;; ...`) sequences so alignment never drifts across color modes.

## 3. Diagnostic Cards

Failures render as framed diagnostic cards with:

```text
+- [rule] path/to/file.dart:42:5 --------------------------------------------+
|  Plain-English diagnosis explaining what failed.
|
|   41 | context_before();
|   42 | offending_call();
|      | ^^^^^^^^^^^^^^
|   43 | context_after();
|
|  fix: Concrete remediation instruction.
|  run: just guard
+----------------------------------------------------------------------------+
```

- Code frames read 1 line before and 1 line after the target line (`2..3` lines total) when the file exists on disk or source lines are supplied.
- Long source lines truncate with `...` to stay inside the active card width (`52..96` columns).
- Carets align to `column - 1` when column > 0, or to the first non-whitespace token on the offending line when column is absent.
- Violations default to a 25-card display cap in human mode with a pointer to `BISTRE_VERBOSE=1` or `--format jsonl`.

## 4. Banners, Check Rows, Bars, Outliers, and Verdicts

- **Quiet-on-green contract:** Wrapped commands stay quiet on pass (showing a single-line TTY spinner only on interactive terminals, cleared cleanly on exit) and print one aligned check row with right-aligned duration (`42ms`, `1.24s`, `1m 14s`).
- **Slow-outlier highlight:** Durations `>= 3000ms` render in `warning` ochre; test runners print a compact top-N slowest-suites mini-table.
- **Verbose escape hatch:** `BISTRE_VERBOSE=1` (or `--verbose`) streams raw child output directly while still printing the final styled verdict.
- **Machine outputs:**
  - `--format jsonl` preserves line-delimited JSON (`file`, `line`, `rule`, `severity`, `message`, `fix_hint`).
  - `--json` emits a single structured JSON document.
  - `--github-annotations` emits `::error file=<f>,line=<l>,title=<rule>::<escaped-message>` with `%`, `\r`, and `\n` percent-escaped.
  - `--summary-file <path>` writes a clean ASCII Markdown summary table for CI step summaries.
