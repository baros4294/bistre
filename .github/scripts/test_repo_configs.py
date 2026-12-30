#!/usr/bin/env python3
"""Unit tests for repository config files, build scripts, and install-rust.sh."""

from __future__ import annotations

import json
import os
import pathlib
import re
import stat
import subprocess
import sys
import tempfile
import textwrap
import tomllib
import unittest

from _ci_test_helpers import NO_FLAGS, REPO_ROOT, SCRIPTS_DIR, default_linux_workspace_deps
import ci_planner


class SqliteFlagsConfigTests(unittest.TestCase):
    def test_cargo_config_libsqlite3_flags_uses_portable_dash_syntax(self) -> None:
        config_path = REPO_ROOT / ".cargo/config.toml"
        config = tomllib.loads(config_path.read_text(encoding="utf-8"))
        flags = config.get("env", {}).get("LIBSQLITE3_FLAGS")
        self.assertIsInstance(flags, str)
        tokens = flags.split()
        self.assertTrue(tokens, "LIBSQLITE3_FLAGS in .cargo/config.toml must not be empty")
        bad_tokens = [
            tok for tok in tokens
            if not re.fullmatch(r"-[DU][A-Za-z0-9_]+(?:=[A-Za-z0-9_]+)?", tok)
        ]
        self.assertEqual(
            bad_tokens,
            [],
            f"LIBSQLITE3_FLAGS must only use -D/-U tokens (no MSVC /D or /U): {bad_tokens}",
        )

    def test_workflows_do_not_override_libsqlite3_flags(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")
        forbidden_re = re.compile(r"\b(LIBSQLITE3_FLAGS|sqlite_omit_flags|sqlite_undef_flags)\b")
        violations: list[str] = []
        for wf in workflow_files:
            for lineno, line in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = line.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                if forbidden_re.search(stripped):
                    violations.append(f"{wf.name}:{lineno}: {stripped}")
        self.assertEqual(
            violations,
            [],
            "Workflows must inherit LIBSQLITE3_FLAGS from .cargo/config.toml without overrides:\n"
            + "\n".join(violations),
        )

    def test_ci_sqlite_fts5_check_compatible_with_omit_compileoption_diags(self) -> None:
        config_path = REPO_ROOT / ".cargo/config.toml"
        config = tomllib.loads(config_path.read_text(encoding="utf-8"))
        flags = config.get("env", {}).get("LIBSQLITE3_FLAGS", "")
        tokens = set(flags.split())
        if "-DSQLITE_OMIT_COMPILEOPTION_DIAGS" not in tokens:
            return
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        self.assertNotIn(
            "grep -Fc 'ENABLE_FTS5'",
            desktop_job,
            "SQLITE_OMIT_COMPILEOPTION_DIAGS strips azCompileOpt[] (ENABLE_FTS5); check a runtime FTS5 marker instead",
        )
        self.assertIn(
            "fts5_source_id",
            desktop_job,
            "flutter-desktop must verify FTS5 via the compiled SQLite fts5_source_id runtime marker",
        )

    def test_flutter_desktop_runs_on_prs_and_main_with_self_test_smoke_gate(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        desktop_if = next(
            line.split("if:", 1)[1].strip()
            for line in desktop_job.splitlines()
            if line.strip().startswith("if:")
        )
        gate_job = ci_text.split("  ci-gate:\n", 1)[1]
        plan_desktop_expr = next(
            line.split("PLAN_DESKTOP:", 1)[1].strip()
            for line in gate_job.splitlines()
            if "PLAN_DESKTOP:" in line
        )
        self.assertEqual(plan_desktop_expr, f"${{{{ {desktop_if} }}}}")
        self.assertIn("github.event_name == 'pull_request'", desktop_if)
        self.assertIn("(github.event_name == 'push' && github.ref == 'refs/heads/main')", desktop_if)
        self.assertIn(
            "xvfb-run -a timeout 60 ./apps/bistre_app/build/linux/x64/release/bundle/bistre_app --self-test",
            desktop_job,
        )
        self.assertIn('bistre_app.exe --self-test', desktop_job)
        self.assertNotIn('run_gate "Windows Rust Audio Tests"', desktop_job)
        self.assertNotIn("cargo test --locked -p bistre-core --lib audio", desktop_job)
        self.assertIn('run_gate "Windows Dart Voice Contract Tests"', desktop_job)
        self.assertIn("test/chat/voice_playback_dictation_test.dart", desktop_job)
        self.assertIn("test/platform/windows_audio_contract_test.dart", desktop_job)

    def test_release_packaging_smoke_uses_self_test_without_blind_sleep(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        smoke_linux = release_text.split("  packaging-smoke-linux:\n", 1)[1].split(
            "  packaging-smoke-windows:\n", 1
        )[0]
        smoke_windows = release_text.split("  packaging-smoke-windows:\n", 1)[1].split(
            "  sbom-cyclonedx:\n", 1
        )[0]
        self.assertIn("xvfb-run -a timeout 60 /usr/bin/bistre --self-test", smoke_linux)
        self.assertIn('APPIMAGE_EXTRACT_AND_RUN=1 xvfb-run -a timeout 60 "$appimage" --self-test', smoke_linux)
        self.assertNotIn("timeout 8", smoke_linux)
        self.assertIn("ArgumentList '--self-test'", smoke_windows)
        self.assertNotIn("Start-Sleep -Seconds 8", smoke_windows)


def _parse_dart_test_yaml(text: str) -> tuple[set[str], set[str]]:
    """Parse top-level `tags` and `presets` names from `dart_test.yaml`."""
    sections: dict[str, set[str]] = {"tags": set(), "presets": set()}
    current: str | None = None
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        if not line.startswith(" "):
            key = line.split(":", 1)[0].strip()
            current = key if key in sections else None
            continue
        if current is None:
            continue
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", line)
        if match:
            sections[current].add(match.group(1))
    return sections["tags"], sections["presets"]


def _parse_justfile_recipes(text: str) -> set[str]:
    """Parse recipe names and aliases defined in root `justfile`."""
    recipes: set[str] = set()
    ident_re = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*$")
    for line in text.splitlines():
        if not line or line[0] in (" ", "\t", "#", "["):
            continue
        if line.startswith("alias "):
            parts = line[len("alias ") :].split()
            if parts and ident_re.fullmatch(parts[0]):
                recipes.add(parts[0])
            continue
        if line.startswith(("set ", "export ", "import ", "mod ")):
            continue
        header = line[1:] if line.startswith("@") else line
        if ":" not in header:
            continue
        lhs, rhs = header.split(":", 1)
        if rhs.startswith("="):
            continue
        parts = lhs.split()
        if parts and ident_re.fullmatch(parts[0]):
            recipes.add(parts[0])
    return recipes


class JustfileAndDartTestConfigTests(unittest.TestCase):
    def test_flutter_test_tags_and_presets_exist_in_dart_test_yaml(self) -> None:
        dart_test_yaml = REPO_ROOT / "apps/bistre_app/dart_test.yaml"
        declared_tags, declared_presets = _parse_dart_test_yaml(
            dart_test_yaml.read_text(encoding="utf-8")
        )
        self.assertTrue(declared_tags, "Expected declared tags in dart_test.yaml")
        self.assertTrue(declared_presets, "Expected declared presets in dart_test.yaml")

        files_to_scan = [REPO_ROOT / "justfile"] + sorted(
            p for p in (REPO_ROOT / ".github/workflows").iterdir() if p.suffix in {".yml", ".yaml"}
        )
        flag_re = re.compile(
            r"(?:^|\s)(--tags|--exclude-tags|-P|--preset)(?:=|\s+)([^\s\"'`]+|\"[^\"]+\"|'[^']+')"
        )
        violations: list[str] = []
        for path in files_to_scan:
            rel = path.relative_to(REPO_ROOT).as_posix()
            for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
                stripped = line.strip()
                if not stripped or stripped.startswith("#") or "flutter test" not in stripped:
                    continue
                for match in flag_re.finditer(stripped):
                    flag, raw_val = match.group(1), match.group(2).strip("\"'")
                    if flag in ("-P", "--preset"):
                        if raw_val not in declared_presets:
                            violations.append(f"{rel}:{lineno}: unknown preset {raw_val!r} ({flag})")
                    else:
                        for token in re.findall(r"[A-Za-z0-9_-]+", raw_val):
                            if token in ("and", "or", "not"):
                                continue
                            if token not in declared_tags:
                                violations.append(f"{rel}:{lineno}: unknown tag {token!r} ({flag})")
        self.assertEqual(
            violations,
            [],
            "Found flutter test tag/preset flags not declared in apps/bistre_app/dart_test.yaml:\n"
            + "\n".join(violations),
        )

    def test_workflow_just_references_exist_in_justfile(self) -> None:
        justfile_text = (REPO_ROOT / "justfile").read_text(encoding="utf-8")
        recipes = _parse_justfile_recipes(justfile_text)
        self.assertTrue(recipes, "Expected recipes in root justfile")
        self.assertNotIn("\u2014", justfile_text)

        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )
        self.assertTrue(workflow_files, "Expected workflow files under .github/workflows/")
        just_ref_re = re.compile(r"(?:(?<![A-Za-z0-9_-])|\\t)just\s+([A-Za-z_][A-Za-z0-9_-]*)")
        violations: list[str] = []
        for wf in workflow_files:
            for lineno, line in enumerate(wf.read_text(encoding="utf-8").splitlines(), start=1):
                for match in just_ref_re.finditer(line):
                    recipe = match.group(1)
                    if recipe not in recipes:
                        violations.append(
                            f"{wf.name}:{lineno}: unknown `just {recipe}` -> {line.strip()}"
                        )
        self.assertEqual(
            violations,
            [],
            "Found `just <recipe>` references in .github/workflows/ not defined in justfile:\n"
            + "\n".join(violations),
        )

    def test_desktop_perf_workflow_stages_daemon_and_enforces_memory_gates(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        for wf in sorted(p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}):
            self.assertNotIn(
                "--rss-report-only",
                wf.read_text(encoding="utf-8"),
                f"{wf.name} must not pass --rss-report-only",
            )

        ci_text = (workflows_dir / "ci.yml").read_text(encoding="utf-8")
        self.assertIn(
            "cp -f target/release/bistre-daemon apps/bistre_app/build/linux/x64/release/bundle/bistre-daemon",
            ci_text,
        )
        self.assertIn(
            "cp -f target/release/bistre-daemon.exe apps/bistre_app/build/windows/x64/runner/Release/bistre-daemon.exe",
            ci_text,
        )
        self.assertIn(
            "cp -f ../../target/release/bistre-daemon build/linux/x64/profile/bundle/bistre-daemon",
            ci_text,
        )
        self.assertIn(
            "cp -f ../../target/release/bistre-daemon.exe build/windows/x64/runner/Profile/bistre-daemon.exe",
            ci_text,
        )
        self.assertIn('xvfb-run -a "$tool_bin" perf --mode release\n', ci_text)
        self.assertIn('"$tool_bin" perf --mode release\n', ci_text)
        self.assertIn("integration_test/ui_frame_jank_trace_test.dart", ci_text)
        self.assertIn("--dart-define=BISTRE_PERF_TIMING_MODE=build", ci_text)
        self.assertNotIn("integration_test/streaming_perf_test.dart", ci_text)

    def test_desktop_release_builds_strip_debug_info_and_non_runtime_artifacts(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        for wf_name in ("ci.yml", "release.yml"):
            wf_text = (workflows_dir / wf_name).read_text(encoding="utf-8")
            self.assertIn(
                "flutter build linux --release --no-pub --obfuscate --split-debug-info=build/debug-info",
                wf_text,
                f"{wf_name} must pass --obfuscate and --split-debug-info for Linux desktop release builds",
            )
            self.assertIn(
                "flutter build windows --release --no-pub --obfuscate --split-debug-info=build/debug-info",
                wf_text,
                f"{wf_name} must pass --obfuscate and --split-debug-info for Windows desktop release builds",
            )
            self.assertIn(
                'CFLAGS_x86_64_pc_windows_msvc="/O1 /Os /DSQLITE_OMIT_EXPLAIN /Gy /Gw"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_pc_windows_msvc for Windows release daemon C objects",
            )
            self.assertIn(
                'CFLAGS_x86_64_pc_windows_msvc="/O1 /Os /Gy /Gw"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_pc_windows_msvc for Windows release FFI C objects",
            )
            self.assertIn(
                'CFLAGS_x86_64_unknown_linux_gnu="-Oz -DSQLITE_OMIT_EXPLAIN -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_unknown_linux_gnu for Linux release daemon C objects",
            )
            self.assertIn(
                'CFLAGS_x86_64_unknown_linux_gnu="-Oz -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables"',
                wf_text,
                f"{wf_name} must set target-prefixed CFLAGS_x86_64_unknown_linux_gnu for Linux release FFI C objects",
            )
            self.assertNotRegex(
                wf_text,
                r'(?m)^\s*CFLAGS="',
                f"{wf_name} must not set bare CFLAGS= because .cargo/config.toml target-prefixed CFLAGS_<target> takes precedence in cc-rs",
            )
            self.assertIn(
                "-C link-arg=/OPT:REF -C link-arg=/OPT:ICF -C link-arg=/DEBUG:NONE",
                wf_text,
                f"{wf_name} must enable MSVC /OPT:REF /OPT:ICF /DEBUG:NONE for Windows release Rust links",
            )

        cargo_cfg = (REPO_ROOT / ".cargo/config.toml").read_text(encoding="utf-8")
        self.assertIn('CFLAGS_x86_64_pc_windows_msvc = "/Gy /Gw"', cargo_cfg)

        win_cmake = (REPO_ROOT / "apps/bistre_app/windows/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn("$<$<CONFIG:Release>:/Gy;/Gw>", win_cmake)
        for ext in ("*.pdb", "*.lib", "*.exp"):
            self.assertIn(ext, win_cmake)

        runner_cmake = (REPO_ROOT / "apps/bistre_app/windows/runner/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn("$<$<CONFIG:Release>:/GL>", runner_cmake)
        self.assertIn("$<$<CONFIG:Release>:/OPT:REF;/OPT:ICF;/LTCG;/DEBUG:NONE>", runner_cmake)

        linux_cmake = (REPO_ROOT / "apps/bistre_app/linux/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            "target_compile_options(${TARGET} PRIVATE -std=gnu++14 -Wall -Werror)",
            linux_cmake,
        )
        self.assertIn(
            "$<$<NOT:$<CONFIG:Debug>>:-O3;-ffunction-sections;-fdata-sections>",
            linux_cmake,
        )
        self.assertIn(
            "$<$<NOT:$<CONFIG:Debug>>:-Wl,--gc-sections;-Wl,--strip-all>",
            linux_cmake,
        )

    def test_plan_single_pr_selects_workflow_security_for_ci_test_asserted_files(self) -> None:
        size_check_plan = ci_planner.plan_single_pr(
            ["tools/bistre-tool/src/size_check.rs"], NO_FLAGS
        )
        self.assertIn("workflow-security", size_check_plan["selected_jobs"])
        self.assertIn("rust-linux", size_check_plan["selected_jobs"])
        self.assertEqual(ci_planner.format_outputs(size_check_plan)["security"], "true")

        for trigger_path in sorted(ci_planner.WORKFLOW_SECURITY_TRIGGER_FILES):
            plan = ci_planner.plan_single_pr([trigger_path], NO_FLAGS)
            self.assertIn(
                "workflow-security",
                plan["selected_jobs"],
                f"Expected workflow-security for {trigger_path}",
            )
            self.assertEqual(ci_planner.format_outputs(plan)["security"], "true")

        member_cargo_plan = ci_planner.plan_single_pr(["crates/bistre-ffi/Cargo.toml"], NO_FLAGS)
        self.assertIn("workflow-security", member_cargo_plan["selected_jobs"])

        referenced_files = sorted(
            {
                rel
                for test_file in sorted(SCRIPTS_DIR.glob("*.py"))
                if test_file.name.startswith(("test_", "_"))
                for rel in re.findall(
                    r'REPO_ROOT\s*/\s*"([^"]+)"',
                    test_file.read_text(encoding="utf-8"),
                )
                if not rel.startswith(".github/") and (REPO_ROOT / rel).is_file()
            }
        )
        self.assertIn("tools/bistre-tool/src/size_check.rs", referenced_files)
        for rel in referenced_files:
            plan = ci_planner.plan_single_pr([rel], NO_FLAGS)
            self.assertIn(
                "workflow-security",
                plan["selected_jobs"],
                f"Non-.github/ file {rel} asserted by .github/scripts/ tests must trigger workflow-security",
            )

    def test_desktop_release_linux_uses_lld_and_calibrated_daemon_ratchets(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        size_check_path = REPO_ROOT / "tools/bistre-tool/src/size_check.rs"
        size_check_text = size_check_path.read_text(encoding="utf-8")
        desktop_job = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]

        self.assertIn("xvfb lld", desktop_job)
        self.assertNotIn("-fuse-ld=mold", desktop_job)
        self.assertIn("-C link-arg=-Wl,-z,pack-relative-relocs", desktop_job)
        for wf_name, wf_block in (("ci.yml", desktop_job), ("release.yml", release_text)):
            self.assertIn("-C link-arg=-fuse-ld=lld", wf_block, f"{wf_name} must link Linux desktop release binaries with lld")
            for flag in (
                "-Z build-std-features=optimize_for_size",
                "-Z location-detail=none",
                "-Z fmt-debug=none",
                "-Oz -ffunction-sections -fdata-sections -fno-unwind-tables -fno-asynchronous-unwind-tables",
                "-C link-arg=-Wl,--gc-sections",
                "-C link-arg=-Wl,--as-needed",
                "-C link-arg=-Wl,--icf=all",
                "-C link-arg=-Wl,--exclude-libs,ALL",
                "-C link-arg=-Wl,-O2",
            ):
                self.assertIn(flag, wf_block, f"{wf_name} must preserve {flag}")
            self.assertNotIn("-Wl,--icf=safe", wf_block, f"{wf_name} should use --icf=all for desktop release binaries")

        daemon_match = re.search(
            r"DESKTOP_DAEMON_HARD_FAIL_BYTES:\s*u64\s*=\s*([0-9_]+)\s*\*\s*1024",
            size_check_text,
        )
        self.assertIsNotNone(daemon_match, "Expected DESKTOP_DAEMON_HARD_FAIL_BYTES in size_check.rs")
        ffi_match = re.search(
            r"DESKTOP_FFI_HARD_FAIL_BYTES:\s*u64\s*=\s*([0-9_]+)\s*\*\s*1024",
            size_check_text,
        )
        self.assertIsNotNone(ffi_match, "Expected DESKTOP_FFI_HARD_FAIL_BYTES in size_check.rs")
        self.assertNotIn(
            "max_daemon_bytes",
            desktop_job,
            "flutter-desktop must delegate daemon size enforcement to bistre-tool size-check",
        )
        self.assertNotIn(
            "max_ffi_bytes",
            desktop_job,
            "flutter-desktop must delegate FFI size enforcement to bistre-tool size-check",
        )
        self.assertIn('"$tool_bin" size-check', desktop_job)
        self.assertIn("./target/release/bistre-tool size-check", release_text)
        self.assertIn("./target/release/bistre-tool.exe size-check", release_text)
        self.assertIn("Binary ELF & SQLite Guard", desktop_job)
        self.assertNotIn("\u2014", desktop_job)
        self.assertNotIn("\u2014", release_text)

    def test_desktop_release_linux_omits_dt_relr_and_guards_staged_elfs(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        desktop_linux = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-desktop-windows:\n", 1
        )[0]

        self.assertNotIn("-z,pack-relative-relocs", desktop_linux)
        self.assertNotIn("--pack-dyn-relocs=relr", desktop_linux)

        build_step = desktop_linux.split(
            "- name: Build Rust daemon, FFI, bistre-tool, and Flutter Linux release bundle in parallel (locked)\n",
            1,
        )[1].split("- name: ", 1)[0]
        self.assertIn("CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER: clang", build_step)
        self.assertIn("-C link-arg=-fuse-ld=lld", build_step)

        size_step = desktop_linux.split(
            "- name: Enforce Linux desktop binary and bundle size ratchet\n", 1
        )[1].split("- name: ", 1)[0]
        self.assertIn("./target/release/bistre-tool size-check", size_step)

        stage_step = desktop_linux.split(
            "- name: Stage and package Linux release installers and archives with SHA-256 checksums\n", 1
        )[1].split("- name: ", 1)[0]
        self.assertIn('readelf -d "$1"', stage_step)
        regex_match = re.search(r'readelf -d "\$1" \| grep -Eq "([^"]+)"', stage_step)
        self.assertIsNotNone(regex_match, "Expected readelf -d dynamic tag grep in release.yml")
        relr_regex = regex_match.group(1)
        for tag in ("RELR", "RELRSZ", "RELRENT"):
            self.assertIn(tag, relr_regex)
            hit = subprocess.run(
                ["grep", "-Eq", relr_regex],
                input=f" 0x0000000000000024 ({tag})               0x1000\n",
                text=True,
                check=False,
            )
            self.assertEqual(hit.returncode, 0, f"readelf -d regex must match ({tag})")
        for benign in (
            " 0x000000000000000e (SONAME)             Library soname: [libRELR.so]\n",
            " 0x0000000000000007 (RELA)               0x1808\n",
        ):
            miss = subprocess.run(
                ["grep", "-Eq", relr_regex],
                input=benign,
                text=True,
                check=False,
            )
            self.assertNotEqual(miss.returncode, 0, f"readelf -d regex must not match {benign!r}")


class DenyTomlGuardTests(unittest.TestCase):
    def test_deny_toml_bans_frb_without_wrappers(self) -> None:
        deny_text = (REPO_ROOT / "deny.toml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", deny_text)
        config = tomllib.loads(deny_text)
        deny_entries = config.get("bans", {}).get("deny", [])
        self.assertIsInstance(deny_entries, list)

        frb_entries = [
            entry
            for entry in deny_entries
            if entry == "flutter_rust_bridge"
            or (isinstance(entry, dict) and entry.get("crate") == "flutter_rust_bridge")
        ]
        self.assertTrue(
            frb_entries,
            "Expected deny.toml [bans].deny to ban flutter_rust_bridge workspace-wide",
        )
        for entry in frb_entries:
            if isinstance(entry, dict):
                self.assertFalse(
                    entry.get("wrappers"),
                    f"flutter_rust_bridge ban in deny.toml must not allow wrappers: {entry!r}",
                )


class NextestConfigTests(unittest.TestCase):
    def test_nextest_fast_profiles_do_not_exclude_sandbox_confinement_redteam(self) -> None:
        nextest_text = (REPO_ROOT / ".config/nextest.toml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", nextest_text)
        config = tomllib.loads(nextest_text)
        profiles = config.get("profile", {})
        self.assertIsInstance(profiles, dict)

        for profile_name in ("fast", "ci-fast"):
            profile = profiles.get(profile_name)
            self.assertIsInstance(
                profile,
                dict,
                f"Expected [profile.{profile_name}] in .config/nextest.toml",
            )
            default_filter = profile.get("default-filter", "")
            self.assertIsInstance(default_filter, str)
            self.assertNotIn(
                "sandbox_confinement_redteam",
                default_filter,
                f"[profile.{profile_name}].default-filter must not exclude sandbox_confinement_redteam",
            )

        core_cargo = tomllib.loads(
            (REPO_ROOT / "crates/bistre-core/Cargo.toml").read_text(encoding="utf-8")
        )
        for test_entry in core_cargo.get("test", []):
            if (
                isinstance(test_entry, dict)
                and test_entry.get("name") == "sandbox_confinement_redteam"
            ):
                required_features = test_entry.get("required-features", [])
                self.assertNotIn(
                    "heavy-tests",
                    required_features,
                    "sandbox_confinement_redteam must not require heavy-tests in crates/bistre-core/Cargo.toml",
                )


class InstallRustScriptTests(unittest.TestCase):
    def _run_install_rust(
        self,
        root: pathlib.Path,
        *,
        rust_version: str | None = None,
        extra_args: tuple[str, ...] = (),
        github_env: pathlib.Path | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        bin_dir = root / "bin"
        bin_dir.mkdir(exist_ok=True)
        calls_log = root / "rustup_calls.jsonl"
        stub_rustup = bin_dir / "rustup"
        stub_rustup.write_text(
            "#!/usr/bin/env python3\n"
            "import json, pathlib, sys\n"
            f"with pathlib.Path({str(calls_log)!r}).open('a', encoding='utf-8') as f:\n"
            "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
            encoding="utf-8",
        )
        os.chmod(stub_rustup, stat.S_IRWXU)

        env = os.environ.copy()
        env["PATH"] = f"{bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env.pop("RUST_VERSION", None)
        env.pop("RUST_TOOLCHAIN_FILE", None)
        env.pop("RUSTUP_TOOLCHAIN", None)
        env.pop("GITHUB_ENV", None)
        env.pop("GITHUB_PATH", None)
        if rust_version is not None:
            env["RUST_VERSION"] = rust_version
        if github_env is not None:
            env["GITHUB_ENV"] = str(github_env)

        proc = subprocess.run(
            ["bash", str(SCRIPTS_DIR / "install-rust.sh"), *extra_args],
            cwd=root,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        calls: list[list[str]] = []
        if calls_log.is_file():
            calls = [
                json.loads(line)
                for line in calls_log.read_text(encoding="utf-8").splitlines()
                if line.strip()
            ]
        return proc, calls

    def test_install_rust_exports_rustup_toolchain_to_github_env(self) -> None:
        for label, env_val, content, expected_version in (
            ("toolchain file", None, '[toolchain]\nchannel = "1.99.3"\n', "1.99.3"),
            ("explicit override", "1.98.7", '[toolchain]\nchannel = "1.99.3"\n', "1.98.7"),
        ):
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                (root / "rust-toolchain.toml").write_text(content, encoding="utf-8")
                github_env = root / "github_env"
                github_env.write_text("", encoding="utf-8")
                proc, _calls = self._run_install_rust(
                    root,
                    rust_version=env_val,
                    github_env=github_env,
                )
                self.assertEqual(proc.returncode, 0, f"{label} stderr: {proc.stderr}")
                env_lines = github_env.read_text(encoding="utf-8").splitlines()
                self.assertIn(
                    f"RUSTUP_TOOLCHAIN={expected_version}",
                    env_lines,
                    f"install-rust.sh must export RUSTUP_TOOLCHAIN to GITHUB_ENV ({label})",
                )

        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            github_env = root / "github_env"
            github_env.write_text("", encoding="utf-8")
            proc, calls = self._run_install_rust(root, rust_version=None, github_env=github_env)
            self.assertNotEqual(proc.returncode, 0)
            self.assertEqual(calls, [])
            self.assertEqual(github_env.read_text(encoding="utf-8"), "")

    def test_workflows_prevent_lazy_rustup_downloads_and_declare_needed_components(self) -> None:
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )

        parallel_cargo_jobs: set[tuple[str, str]] = set()
        violations: list[str] = []
        target_re = re.compile(
            r"cargo\s+(?:build|check|clippy|test|nextest)\b[^\n]*?--target(?:=|\s+)([A-Za-z0-9_.-]+)"
        )
        host_targets = {"x86_64-unknown-linux-gnu", "x86_64-pc-windows-msvc"}

        for wf in workflow_files:
            lines = wf.read_text(encoding="utf-8").splitlines()
            jobs: dict[str, list[str]] = {}
            section = ""
            current_job: str | None = None
            for raw in lines:
                stripped = raw.strip()
                if not stripped:
                    if current_job is not None:
                        jobs[current_job].append(raw)
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if indent == 0 and not stripped.startswith("#"):
                    section = stripped.split(":", 1)[0]
                    current_job = None
                    continue
                if section == "jobs" and indent == 2 and not stripped.startswith("#") and stripped.endswith(":"):
                    current_job = stripped[:-1]
                    jobs[current_job] = []
                    continue
                if current_job is not None:
                    jobs[current_job].append(raw)

            for job_name, job_lines in jobs.items():
                steps: list[list[str]] = []
                in_steps = False
                for raw in job_lines:
                    stripped = raw.strip()
                    indent = len(raw) - len(raw.lstrip(" "))
                    if indent == 4 and not stripped.startswith("#"):
                        in_steps = stripped == "steps:" or stripped.startswith("steps: #")
                        continue
                    if not in_steps:
                        continue
                    if indent == 6 and stripped.startswith("- "):
                        steps.append([raw])
                    elif steps:
                        steps[-1].append(raw)

                setup_step_idx: int | None = None
                declared_components: set[str] = set()
                declared_targets: set[str] = set()
                for idx, step_lines in enumerate(steps):
                    step_text = "\n".join(step_lines)
                    is_setup = (
                        "install-rust.sh" in step_text
                        or "./.github/actions/setup-rust" in step_text
                    )
                    if is_setup:
                        if setup_step_idx is None:
                            setup_step_idx = idx
                        for m in re.finditer(r"--component(?:=|\s+)([A-Za-z0-9_,.-]+)", step_text):
                            declared_components.update(
                                c.strip() for c in m.group(1).split(",") if c.strip()
                            )
                        for m in re.finditer(r"^\s+components:\s*([A-Za-z0-9_,.-]+)", step_text, re.M):
                            declared_components.update(
                                c.strip() for c in m.group(1).split(",") if c.strip()
                            )
                        for m in re.finditer(r"--target(?:=|\s+)([A-Za-z0-9_.-]+)", step_text):
                            declared_targets.add(m.group(1))
                        for m in re.finditer(r"^\s+target:\s*([A-Za-z0-9_.-]+)", step_text, re.M):
                            declared_targets.add(m.group(1))

                    code_lines = [
                        ln for ln in step_lines if not ln.lstrip().startswith("#")
                    ]
                    code_text = "\n".join(code_lines)
                    has_cargo = bool(re.search(r"(^|[^\w-])cargo\s+", code_text))
                    has_bg_wait = bool(re.search(r"&\s*$", code_text, re.M)) and "wait " in code_text

                    if "install-rust.sh" in code_text and has_cargo:
                        if "RUSTUP_TOOLCHAIN" not in code_text:
                            violations.append(
                                f"{wf.name}:{job_name}: step runs install-rust.sh and cargo together without setting RUSTUP_TOOLCHAIN"
                            )

                    if has_cargo and has_bg_wait:
                        parallel_cargo_jobs.add((wf.name, job_name))
                        has_prior_setup = setup_step_idx is not None and setup_step_idx < idx
                        if not (has_prior_setup or "RUSTUP_TOOLCHAIN" in code_text):
                            violations.append(
                                f"{wf.name}:{job_name}: parallel cargo step lacks prior Rust setup or explicit RUSTUP_TOOLCHAIN"
                            )

                    if setup_step_idx is not None:
                        if re.search(r"\bcargo\s+fmt\b", code_text) and "rustfmt" not in declared_components:
                            violations.append(
                                f"{wf.name}:{job_name}: invokes `cargo fmt` without installing component `rustfmt`"
                            )
                        if re.search(r"\bcargo\s+clippy\b", code_text) and "clippy" not in declared_components:
                            violations.append(
                                f"{wf.name}:{job_name}: invokes `cargo clippy` without installing component `clippy`"
                            )
                        if (
                            "-Z build-std" in code_text or "build-android-ffi.sh" in code_text
                        ) and "rust-src" not in declared_components:
                            violations.append(
                                f"{wf.name}:{job_name}: uses `-Z build-std` or build-android-ffi.sh without installing component `rust-src`"
                            )
                        for m in target_re.finditer(code_text):
                            triple = m.group(1)
                            if triple not in host_targets and triple not in declared_targets:
                                violations.append(
                                    f"{wf.name}:{job_name}: compiles for target `{triple}` without installing it in Rust setup"
                                )
                        if "build-android-ffi.sh arm64-v8a" in code_text and "aarch64-linux-android" not in declared_targets:
                            violations.append(
                                f"{wf.name}:{job_name}: runs build-android-ffi.sh arm64-v8a without installing target `aarch64-linux-android`"
                            )
                        if "build-android-ffi.sh x86_64" in code_text and "x86_64-linux-android" not in declared_targets:
                            violations.append(
                                f"{wf.name}:{job_name}: runs build-android-ffi.sh x86_64 without installing target `x86_64-linux-android`"
                            )

        for expected_job in (
            ("release.yml", "build-release-tools"),
            ("release.yml", "build-desktop-linux"),
            ("release.yml", "build-desktop-windows"),
            ("ci.yml", "rust-lint-linux"),
            ("ci.yml", "flutter-desktop"),
        ):
            self.assertIn(
                expected_job,
                parallel_cargo_jobs,
                f"Expected parallel cargo job {expected_job} to be audited",
            )
        self.assertEqual(violations, [], "\n".join(violations))

    def test_install_rust_resolves_channel_from_toolchain_toml_when_unset(self) -> None:
        for env_val, content in (
            (None, '[toolchain]\nchannel = "1.99.3" # pinned\n'),
            ("", '[toolchain]\r\nchannel = "1.99.3"\r\n'),
        ):
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                (root / "rust-toolchain.toml").write_bytes(content.encode("utf-8"))
                proc, calls = self._run_install_rust(
                    root,
                    rust_version=env_val,
                    extra_args=("--component", "clippy"),
                )
                self.assertEqual(proc.returncode, 0, f"stderr: {proc.stderr}")
                self.assertEqual(
                    calls,
                    [
                        [
                            "toolchain",
                            "install",
                            "1.99.3",
                            "--profile",
                            "minimal",
                            "--no-self-update",
                            "--component",
                            "clippy",
                        ],
                        ["default", "1.99.3"],
                    ],
                )

    def test_install_rust_honors_explicit_env_override(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            (root / "rust-toolchain.toml").write_text(
                '[toolchain]\nchannel = "1.99.3"\n', encoding="utf-8"
            )
            proc, calls = self._run_install_rust(root, rust_version="1.98.7")
            self.assertEqual(proc.returncode, 0, f"stderr: {proc.stderr}")
            self.assertEqual(
                calls,
                [
                    ["toolchain", "install", "1.98.7", "--profile", "minimal", "--no-self-update"],
                    ["default", "1.98.7"],
                ],
            )

    def test_install_rust_fails_fast_when_toolchain_missing_or_malformed(self) -> None:
        cases = (
            ("missing file", None, "was not found"),
            ("non-semver channel", '[toolchain]\nchannel = "nightly"\n', "nightly"),
            ("missing channel key", '[toolchain]\ncomponents = ["clippy"]\n', "rust-toolchain.toml"),
        )
        for label, content, expected_diag in cases:
            with tempfile.TemporaryDirectory() as td:
                root = pathlib.Path(td)
                if content is not None:
                    (root / "rust-toolchain.toml").write_text(content, encoding="utf-8")
                proc, calls = self._run_install_rust(root, rust_version=None)
                self.assertNotEqual(proc.returncode, 0, f"Expected non-zero exit for {label}")
                self.assertIn(expected_diag, proc.stderr, f"Unexpected stderr for {label}: {proc.stderr}")
                self.assertEqual(calls, [], f"rustup should not be invoked for {label}")

    def test_workflows_wire_rust_version_for_install_rust_invocations(self) -> None:
        script_text = (SCRIPTS_DIR / "install-rust.sh").read_text(encoding="utf-8")
        train_text = (REPO_ROOT / ".github/workflows/release-train.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", script_text)
        self.assertNotIn("\u2014", train_text)

        pinned_channel = tomllib.loads(
            (REPO_ROOT / "rust-toolchain.toml").read_text(encoding="utf-8")
        )["toolchain"]["channel"]
        workflows_dir = REPO_ROOT / ".github/workflows"
        workflow_files = sorted(
            p for p in workflows_dir.iterdir() if p.suffix in {".yml", ".yaml"}
        )

        audited_workflows: set[str] = set()
        violations: list[str] = []
        for wf in workflow_files:
            lines = wf.read_text(encoding="utf-8").splitlines()
            section = ""
            wf_has_rv = False
            job_has_rv = False
            in_job_env = False
            in_step_env = False
            step_has_rv = False
            step_invocations: list[tuple[int, bool]] = []

            def flush_step() -> None:
                for inv_line, inline_rv in step_invocations:
                    audited_workflows.add(wf.name)
                    if not (wf_has_rv or job_has_rv or step_has_rv or inline_rv):
                        violations.append(
                            f"{wf.name}:{inv_line}: invokes install-rust.sh without wiring RUST_VERSION"
                        )

            for lineno, raw in enumerate(lines, start=1):
                stripped = raw.strip()
                if not stripped or stripped.startswith("#"):
                    continue
                indent = len(raw) - len(raw.lstrip(" "))
                if indent == 0:
                    flush_step()
                    step_invocations = []
                    step_has_rv = False
                    job_has_rv = False
                    in_job_env = False
                    in_step_env = False
                    section = stripped.split(":", 1)[0]
                    continue
                if section == "env" and indent == 2 and stripped.startswith("RUST_VERSION:"):
                    wf_has_rv = True
                    val = stripped.split(":", 1)[1].strip().strip("\"'")
                    if re.fullmatch(r"\d+\.\d+\.\d+", val):
                        self.assertEqual(
                            val,
                            pinned_channel,
                            f"{wf.name}:{lineno}: RUST_VERSION {val!r} drifts from rust-toolchain.toml {pinned_channel!r}",
                        )
                    continue
                if section != "jobs":
                    continue
                if indent == 2 and stripped.endswith(":"):
                    flush_step()
                    step_invocations = []
                    step_has_rv = False
                    job_has_rv = False
                    in_job_env = False
                    in_step_env = False
                    continue
                if indent == 4:
                    in_job_env = stripped == "env:" or stripped.startswith("env: #")
                    if not in_job_env:
                        in_step_env = False
                    continue
                if in_job_env and indent == 6 and stripped.startswith("RUST_VERSION:"):
                    job_has_rv = True
                    continue
                if indent == 6 and stripped.startswith("- "):
                    flush_step()
                    step_invocations = []
                    step_has_rv = False
                    in_step_env = False
                    continue
                if indent == 8:
                    in_step_env = stripped == "env:" or stripped.startswith("env: #")
                elif in_step_env and indent == 10 and stripped.startswith("RUST_VERSION:"):
                    step_has_rv = True
                if "install-rust.sh" in stripped:
                    inline_rv = "RUST_VERSION=" in stripped
                    step_invocations.append((lineno, inline_rv))
            flush_step()

        self.assertIn("release-train.yml", audited_workflows)
        self.assertIn("release.yml", audited_workflows)
        self.assertEqual(violations, [], "\n".join(violations))

    def _assert_ffi_and_flutter_cache_invariants(
        self,
        workflow_name: str,
        wf_text: str,
        *,
        allow_ffi_cache_save: bool = False,
    ) -> None:
        expected_hash_inputs = default_linux_workspace_deps(
            "bistre-ffi"
        ) | {"Cargo.toml", "Cargo.lock"}
        self.assertIn(
            "./.github/actions/setup-flutter",
            wf_text,
            f"{workflow_name} must use ./.github/actions/setup-flutter for SDK and pub caching",
        )
        self.assertNotIn(
            "subosito/flutter-action@",
            wf_text,
            f"{workflow_name} must not bypass ./.github/actions/setup-flutter",
        )
        self.assertNotIn(
            "flutter pub get --enforce-lockfile",
            wf_text,
            f"{workflow_name} must rely on ./.github/actions/setup-flutter for pub get",
        )
        self.assertIn("printf 'rust_version=%s\\n' \"$rust_version\" >> \"$GITHUB_OUTPUT\"", wf_text)
        self.assertIn("path: target/debug/libbistre_ffi.so", wf_text)
        key_pattern = (
            r"key:\s*bistre-ffi-debug-v2-\$\{\{\s*runner\.os\s*\}\}-\$\{\{\s*steps\.toolchain\.outputs\.rust_version\s*\}\}-\$\{\{\s*hashFiles\(([^)]+)\)\s*\}\}"
        )
        key_matches = re.findall(key_pattern, wf_text)
        expected_key_count = 2 if allow_ffi_cache_save else 1
        self.assertEqual(
            len(key_matches),
            expected_key_count,
            f"{workflow_name} must reference bistre-ffi-debug-v2 {expected_key_count} time(s) with steps.toolchain.outputs.rust_version",
        )
        for match in key_matches:
            parsed_args = set(re.findall(r"'([^']+)'", match))
            self.assertEqual(
                parsed_args,
                expected_hash_inputs,
                f"{workflow_name} bistre-ffi-debug-v2 hashFiles must match bistre-ffi default Linux workspace deps",
            )
        self.assertIn("steps.ffi-lib-cache.outputs.cache-hit != 'true'", wf_text)
        self.assertIn("./.github/actions/setup-rust", wf_text)
        self.assertIn("RUST_VERSION: ${{ steps.toolchain.outputs.rust_version }}", wf_text)
        self.assertIn("cache-shared-key: rust-fortress-v5-ubuntu-24.04", wf_text)
        self.assertIn('cache-workspace-crates: "false"', wf_text)
        self.assertIn('cache-save-if: "false"', wf_text)
        self.assertIn("cargo build --locked -p bistre-ffi", wf_text)
        if allow_ffi_cache_save:
            self.assertEqual(
                wf_text.count("actions/cache/save@"),
                1,
                f"{workflow_name} must save bistre-ffi-debug-v2 once in prepare-ffi",
            )
        else:
            self.assertNotIn(
                "actions/cache/save@",
                wf_text,
                f"{workflow_name} must remain read-only on bistre-ffi-debug-v2",
            )

    def test_publish_demo_assets_workflow_enforces_rebuild_only_invariants(self) -> None:
        wf_text = (REPO_ROOT / ".github/workflows/publish-demo-assets.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", wf_text)
        self.assertIn("permissions: {}", wf_text)
        self.assertIn('if [ "$CURRENT_REF" != "refs/heads/main" ]', wf_text)
        self.assertIn(
            'BISTRE_CAPTURE_DEMO=1 flutter test --no-pub --timeout=none --plain-name "$DEMO_TEST_NAME" test/demo_capture.dart',
            wf_text,
        )
        self.assertIn('python3 tools/assemble_demo_mp4.py --preset "$DEMO_PRESET"', wf_text)
        prepare_job = wf_text.split("  prepare-ffi:\n", 1)[1].split("  capture-and-encode:\n", 1)[0]
        capture_job = wf_text.split("  capture-and-encode:\n", 1)[1].split("  publish:\n", 1)[0]
        publish_job = wf_text.split("  publish:\n", 1)[1]
        self.assertIn("should_run: ${{ steps.filter.outputs.should_run }}\n", prepare_job)
        self.assertIn("name: bistre-ffi-debug-linux\n", prepare_job)
        self.assertIn("retention-days: 1\n", prepare_job)
        self.assertIn("cargo build --locked -p bistre-ffi", prepare_job)
        self.assertIn("    name: Capture Demo\n", capture_job)
        self.assertIn("    needs: [prepare-ffi]\n", capture_job)
        self.assertIn("    if: needs.prepare-ffi.outputs.should_run == 'true'\n", capture_job)
        self.assertIn("        preset: [desktop, mobile]\n", capture_job)
        self.assertNotIn("        include:\n", capture_job)
        self.assertNotIn("test_name:", capture_job)
        self.assertNotIn("cargo build", capture_job)
        self.assertIn("name: bistre-ffi-debug-linux\n", capture_job)
        self.assertIn("    needs: [prepare-ffi, capture-and-encode]\n", publish_job)
        self.assertIn("    if: needs.prepare-ffi.outputs.should_run == 'true'\n", publish_job)
        self.assertIn("bistre-demo-desktop.png", wf_text)
        self.assertIn("bistre-demo-mobile.png", wf_text)
        self.assertIn("bistre-demo-60fps.mp4", wf_text)
        self.assertIn("bistre-demo-mobile-60fps.mp4", wf_text)
        self.assertIn('git -C "$tmp_repo" push --force "$origin_url" "HEAD:refs/heads/assets"', wf_text)
        self._assert_ffi_and_flutter_cache_invariants(
            "publish-demo-assets.yml", wf_text, allow_ffi_cache_save=True
        )
        # Verify the embedded prepare-ffi diff-filter script on synthetic git commits.
        filter_match = re.search(
            r"python3 - <<'PY'\n(.*?)\n\s+PY\n", prepare_job, flags=re.DOTALL
        )
        self.assertIsNotNone(filter_match, "prepare-ffi must embed the Python diff filter")
        filter_script = textwrap.dedent(filter_match.group(1))
        with tempfile.TemporaryDirectory() as tmp_dir:
            repo = pathlib.Path(tmp_dir)
            subprocess.run(["git", "init", "-b", "main"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, check=True, capture_output=True)
            pubspec = repo / "apps" / "bistre_app" / "pubspec.yaml"
            pubspec.parent.mkdir(parents=True, exist_ok=True)
            pubspec.write_text("name: bistre_app\nversion: 3.0.2+35\ndependencies:\n  flutter:\n    sdk: flutter\n", encoding="utf-8")
            (repo / "CHANGELOG.md").write_text("# Changelog\n", encoding="utf-8")
            subprocess.run(["git", "add", "."], cwd=repo, check=True, capture_output=True)
            subprocess.run(["git", "commit", "-m", "base"], cwd=repo, check=True, capture_output=True)
            sha_base = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()

            # Commit 1: version-only pubspec.yaml + unrelated CHANGELOG.md (release bump) -> should_run=false.
            pubspec.write_text("name: bistre_app\nversion: 3.1.0+36\ndependencies:\n  flutter:\n    sdk: flutter\n", encoding="utf-8")
            (repo / "CHANGELOG.md").write_text("# Changelog\n- v3.1.0\n", encoding="utf-8")
            subprocess.run(["git", "commit", "-am", "chore(release): prepare v3.1.0"], cwd=repo, check=True, capture_output=True)
            sha_release = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()

            # Commit 2: dependency edit in pubspec.yaml -> should_run=true.
            pubspec.write_text("name: bistre_app\nversion: 3.1.0+36\ndependencies:\n  flutter:\n    sdk: flutter\n  vector_graphics: ^1.3.1\n", encoding="utf-8")
            subprocess.run(["git", "commit", "-am", "feat: add dep"], cwd=repo, check=True, capture_output=True)
            sha_dep = subprocess.run(["git", "rev-parse", "HEAD"], cwd=repo, check=True, capture_output=True, text=True).stdout.strip()

            def run_filter(event_name: str, before: str, head: str) -> str:
                out_file = repo / "github_output.txt"
                out_file.write_text("", encoding="utf-8")
                env = dict(os.environ)
                env.update(
                    {
                        "EVENT_NAME": event_name,
                        "BEFORE_SHA": before,
                        "HEAD_SHA": head,
                        "GITHUB_OUTPUT": str(out_file),
                    }
                )
                subprocess.run(
                    [sys.executable, "-c", filter_script],
                    cwd=repo,
                    env=env,
                    check=True,
                    capture_output=True,
                    text=True,
                )
                return out_file.read_text(encoding="utf-8").strip()

            self.assertEqual(run_filter("push", sha_base, sha_release), "should_run=false")
            self.assertEqual(run_filter("push", sha_release, sha_dep), "should_run=true")
            self.assertEqual(run_filter("workflow_dispatch", sha_base, sha_release), "should_run=true")
        for retired in (
            "steps.mode",
            "mode=bootstrap",
            "mode=rebuild",
            "--audit-only",
            "docs/assets/bistre-demo-60fps.mp4",
            "docs/assets/bistre-demo-mobile-60fps.mp4",
            "docs/assets/bistre-demo-desktop.png",
            "docs/assets/bistre-demo-mobile.png",
        ):
            self.assertNotIn(retired, wf_text, f"Retired bootstrap token `{retired}` must not remain")

        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        flutter_goldens_job = ci_text.split("  flutter-goldens:\n", 1)[1].split("  flutter-desktop:\n", 1)[0]
        self.assertIn(
            "env BISTRE_CAPTURE_GALLERY=1 BISTRE_GOLDENS=compare flutter test --no-pub --run-skipped -j 2 test/gallery_test.dart test/demo_capture.dart",
            flutter_goldens_job,
        )
        self.assertEqual(
            flutter_goldens_job.count("flutter test "),
            1,
            "flutter-goldens must run gallery_test.dart and demo_capture.dart in a single flutter test process to avoid impellerc shader-compilation races",
        )
        self.assertNotIn("flutter test --no-pub -P gallery test/gallery_test.dart", flutter_goldens_job)
        self.assertNotIn("flutter test --no-pub test/demo_capture.dart", flutter_goldens_job)
        self.assertNotIn("pid_gallery", flutter_goldens_job)
        self.assertNotIn("pid_demo", flutter_goldens_job)
        self.assertNotIn("wait ", flutter_goldens_job)
        self.assertNotIn("BISTRE_CAPTURE_DEMO", flutter_goldens_job)

    def test_sync_goldens_workflow_enforces_ffi_and_cache_invariants(self) -> None:
        wf_text = (REPO_ROOT / ".github/workflows/sync-goldens.yml").read_text(encoding="utf-8")
        self.assertNotIn("\u2014", wf_text)
        self.assertIn("permissions: {}", wf_text)
        self.assertIn('if [ "$CURRENT_REF" != "refs/heads/main" ]', wf_text)
        self.assertIn("env BISTRE_GOLDENS=write flutter test --no-pub -P gallery test/gallery_test.dart", wf_text)
        self.assertIn("env BISTRE_GOLDENS=compare flutter test --no-pub -P gallery test/gallery_test.dart", wf_text)
        self._assert_ffi_and_flutter_cache_invariants("sync-goldens.yml", wf_text)

    def test_linux_runner_enforces_cpp14_for_ubuntu_2004_compat(self) -> None:
        linux_cmake = (REPO_ROOT / "apps/bistre_app/linux/CMakeLists.txt").read_text(
            encoding="utf-8"
        )
        self.assertIn(
            "target_compile_options(${TARGET} PRIVATE -std=gnu++14 -Wall -Werror)",
            linux_cmake,
            "Linux runner CMakeLists.txt must enforce -std=gnu++14 -Wall -Werror to match ubuntu:20.04 clang-10",
        )
        runner_dir = REPO_ROOT / "apps/bistre_app/linux/runner"
        runner_sources = sorted(
            path for path in runner_dir.iterdir() if path.suffix in {".cc", ".h"}
        )
        self.assertTrue(
            runner_sources,
            "Expected .cc/.h files under apps/bistre_app/linux/runner/",
        )
        cpp17_init_stmt = re.compile(r"\b(?:if|switch)\s*\([^;()\n]*;[^()\n]*\)")
        for path in runner_sources:
            src = path.read_text(encoding="utf-8")
            stripped = re.sub(r"//.*", "", src)
            stripped = re.sub(r"/\*.*?\*/", "", stripped, flags=re.S)
            self.assertIsNone(
                cpp17_init_stmt.search(stripped),
                f"{path.relative_to(REPO_ROOT)} uses a C++17 if/switch init-statement incompatible with ubuntu:20.04 clang-10",
            )

    def test_linux_runner_sources_trigger_workflow_security(self) -> None:
        runner_dir = REPO_ROOT / "apps/bistre_app/linux/runner"
        runner_sources = sorted(
            path for path in runner_dir.iterdir() if path.suffix in {".cc", ".h"}
        )
        self.assertTrue(
            runner_sources,
            "Expected .cc/.h files under apps/bistre_app/linux/runner/",
        )
        for path in runner_sources:
            rel = path.relative_to(REPO_ROOT).as_posix()
            plan = ci_planner.plan_single_pr([rel], NO_FLAGS)
            self.assertIn(
                "workflow-security",
                plan["selected_jobs"],
                f"Linux runner source {rel} must trigger workflow-security",
            )
            self.assertIn(
                "guard-and-lint",
                plan["selected_jobs"],
                f"Linux runner source {rel} must trigger guard-and-lint",
            )
            self.assertEqual(
                ci_planner.format_outputs(plan)["security"],
                "true",
                f"Expected security=true output for {rel}",
            )

    def test_discard_eh_frame_linker_script_lld10_compat(self) -> None:
        linker_rs = (REPO_ROOT / "crates/bistre-ffi/build_linker.rs").read_text(encoding="utf-8")
        daemon_build_rs = (REPO_ROOT / "crates/bistre-daemon/build.rs").read_text(encoding="utf-8")
        ffi_build_rs = (REPO_ROOT / "crates/bistre-ffi/build.rs").read_text(encoding="utf-8")

        self.assertIn("LinkerKind::LldLegacy", linker_rs)
        self.assertIn("LinkerKind::Lld", linker_rs)
        self.assertIn("pub(crate) const fn discard_eh_frame_script", linker_rs)
        self.assertIn("LinkerKind::Mold | LinkerKind::LldLegacy => None,", linker_rs)
        self.assertIn("LinkerKind::Lld | LinkerKind::Other => Some(DISCARD_EH_FRAME_LD),", linker_rs)
        script_const = linker_rs.split("const DISCARD_EH_FRAME_LD: &str =", 1)[1].split("\n", 1)[0]
        self.assertIn("/DISCARD/", script_const)
        self.assertIn("INSERT AFTER .text;", script_const)

        for name, src in (
            ("crates/bistre-daemon/build.rs", daemon_build_rs),
            ("crates/bistre-ffi/build.rs", ffi_build_rs),
        ):
            self.assertIn("build_linker::detect_linker_kind", src, f"{name} must detect linker kind")
            self.assertIn(
                "build_linker::discard_eh_frame_script",
                src,
                f"{name} must select linker script via build_linker::discard_eh_frame_script",
            )
            self.assertNotIn("INSERT AFTER", src, f"{name} must not hardcode INSERT AFTER")
            self.assertNotIn("INSERT BEFORE", src, f"{name} must not hardcode INSERT BEFORE")

    def test_release_and_ci_desktop_build_flags_stay_in_sync(self) -> None:
        ci_text = (REPO_ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8")
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")

        ci_gen_opts = re.findall(r"--extra-gen-snapshot-options=(\S+)", ci_text)
        rel_gen_opts = re.findall(r"--extra-gen-snapshot-options=(\S+)", release_text)
        self.assertTrue(ci_gen_opts, "Expected --extra-gen-snapshot-options in ci.yml")
        self.assertTrue(rel_gen_opts, "Expected --extra-gen-snapshot-options in release.yml")
        self.assertEqual(
            set(ci_gen_opts),
            set(rel_gen_opts),
            "ci.yml and release.yml must pass identical --extra-gen-snapshot-options",
        )
        self.assertEqual(len(set(ci_gen_opts)), 1, "All --extra-gen-snapshot-options flags must match")
        self.assertIn("--no-inline-alloc", next(iter(set(ci_gen_opts))))

        desktop_ci = ci_text.split("  flutter-desktop:\n", 1)[1].split("  android-apk-verify:\n", 1)[0]
        desktop_rel = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-android:\n", 1
        )[0]

        for env_var in ("CFLAGS_x86_64_unknown_linux_gnu", "CFLAGS_x86_64_pc_windows_msvc"):
            ci_vals = re.findall(rf'{env_var}="([^"]+)"', desktop_ci)
            rel_vals = re.findall(rf'{env_var}="([^"]+)"', desktop_rel)
            self.assertEqual(
                ci_vals,
                rel_vals,
                f"ci.yml flutter-desktop and release.yml desktop jobs drifted on {env_var}",
            )
            self.assertEqual(len(ci_vals), 2, f"Expected daemon and FFI {env_var} entries")

        ci_rustflags = [
            f.replace(" -C link-arg=-Wl,-z,pack-relative-relocs", "")
            for f in re.findall(r'RUSTFLAGS="(\$\{RUSTFLAGS\} [^"]+)"', desktop_ci)
        ]
        rel_rustflags = re.findall(r'RUSTFLAGS="(\$\{RUSTFLAGS\} [^"]+)"', desktop_rel)
        self.assertEqual(
            set(ci_rustflags),
            set(rel_rustflags),
            "ci.yml flutter-desktop and release.yml desktop jobs drifted on RUSTFLAGS",
        )
        self.assertEqual(
            len(ci_rustflags),
            len(rel_rustflags),
            "Expected matching count of RUSTFLAGS definitions across ci.yml and release.yml desktop jobs",
        )

    def test_release_desktop_job_title_excludes_container_digest(self) -> None:
        release_text = (REPO_ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        desktop_linux = release_text.split("  build-desktop-linux:\n", 1)[1].split(
            "  build-desktop-windows:\n", 1
        )[0]
        desktop_windows = release_text.split("  build-desktop-windows:\n", 1)[1].split(
            "  build-android:\n", 1
        )[0]
        pinned_image = "ubuntu:20.04@sha256:8feb4d8ca5354def3d8fce243717141ce31e2c428701f6682bd2fafe15388214"
        self.assertIn("    name: Build & Attest Desktop (linux-x64)\n", desktop_linux)
        self.assertIn("    name: Build & Attest Desktop (windows-x64)\n", desktop_windows)
        self.assertIn(
            f"    container: {pinned_image}\n",
            desktop_linux,
            "build-desktop-linux must preserve the SHA-256 pinned ubuntu:20.04 container for linux-x64",
        )
        self.assertNotIn(pinned_image, desktop_windows)


if __name__ == "__main__":
    unittest.main()
