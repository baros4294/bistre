#!/usr/bin/env python3
"""Unit tests for tools/assemble_demo_mp4.py."""

from __future__ import annotations

import contextlib
import io
import json
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import assemble_demo_mp4 as mod  # noqa: E402


def _make_box(box_type: bytes, payload: bytes) -> bytes:
    return struct.pack(">I4s", 8 + len(payload), box_type) + payload


def _make_largesize_box(box_type: bytes, payload: bytes) -> bytes:
    return struct.pack(">I4sQ", 1, box_type, 16 + len(payload)) + payload


def _make_eof_box(box_type: bytes, payload: bytes) -> bytes:
    return struct.pack(">I4s", 0, box_type) + payload


def _valid_stream(*, width: int = 1920, height: int = 1080) -> dict[str, object]:
    return {
        "codec_type": "video",
        "codec_name": "h264",
        "profile": "High",
        "level": 42,
        "pix_fmt": "yuv420p",
        "width": width,
        "height": height,
        "avg_frame_rate": "60/1",
        "r_frame_rate": "60/1",
        "color_space": "bt709",
        "color_primaries": "bt709",
        "color_transfer": "bt709",
        "color_range": "pc",
        "nb_frames": "12",
    }


def _write_synthetic_png(
    path: Path,
    *,
    blank: bool,
    width: int = 32,
    height: int = 32,
    shift: int = 0,
) -> None:
    if mod.Image is None:
        raise unittest.SkipTest("Pillow is required to generate synthetic PNG fixtures")
    img = mod.Image.new("RGB", (width, height), (245, 240, 232))
    if not blank:
        pixels = img.load()
        assert pixels is not None
        for y in range(height):
            for x in range(width):
                if ((x + shift) // 4 + y // 4) % 2 == 0:
                    pixels[x, y] = (32, 28, 24)
                else:
                    pixels[x, y] = (235, 224, 206)
    img.save(path, format="PNG")


class CommandConstructionTests(unittest.TestCase):
    def test_presets_write_mp4s_and_hero_pngs_under_build_demo_mp4(self) -> None:
        self.assertEqual(
            mod.DESKTOP_PRESET.output_path,
            Path("apps/bistre_app/build/demo_mp4/bistre-demo-60fps.mp4"),
        )
        self.assertEqual(
            mod.DESKTOP_PRESET.hero_png_path,
            Path("apps/bistre_app/build/demo_mp4/bistre-demo-desktop.png"),
        )
        self.assertEqual(
            mod.MOBILE_PRESET.output_path,
            Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile-60fps.mp4"),
        )
        self.assertEqual(
            mod.MOBILE_PRESET.hero_png_path,
            Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile.png"),
        )
        for preset in (mod.DESKTOP_PRESET, mod.MOBILE_PRESET):
            self.assertNotIn("docs", preset.hero_png_path.parts)

    def test_build_encode_command_high_l42_full_range_flags(self) -> None:
        cmd = mod.build_encode_command(
            Path("/tmp/frames"),
            Path("/tmp/out.mp4"),
            supports_fps_mode=True,
            start_number=1,
            ffmpeg_bin="/usr/bin/ffmpeg",
        )
        self.assertEqual(cmd[0], "/usr/bin/ffmpeg")
        self.assertIn("-fps_mode", cmd)
        self.assertEqual(cmd[cmd.index("-fps_mode") + 1], "cfr")
        self.assertNotIn("-vsync", cmd)
        self.assertNotIn("high444", cmd)
        self.assertNotIn("yuv444p", cmd)
        expected_pairs = [
            ("-framerate", "60"),
            ("-start_number", "1"),
            ("-i", str(Path("/tmp/frames") / "frame_%04d.png")),
            ("-c:v", "libx264"),
            ("-profile:v", "high"),
            ("-level:v", "4.2"),
            ("-pix_fmt", "yuv420p"),
            ("-vf", "scale=in_range=full:out_color_matrix=bt709:out_range=full"),
            ("-colorspace", "bt709"),
            ("-color_primaries", "bt709"),
            ("-color_trc", "bt709"),
            ("-color_range", "pc"),
            ("-r", "60"),
            ("-preset", "medium"),
            ("-crf", "1"),
            ("-maxrate", "25M"),
            ("-bufsize", "50M"),
            ("-movflags", "+faststart"),
        ]
        for flag, value in expected_pairs:
            idx = cmd.index(flag)
            self.assertEqual(cmd[idx + 1], value, f"mismatch for {flag}")
        self.assertEqual(cmd[-1], str(Path("/tmp/out.mp4")))

    def test_build_encode_command_rejects_crf_zero(self) -> None:
        with self.assertRaises(mod.DemoMp4Error):
            mod.build_encode_command(
                Path("/tmp/frames"),
                Path("/tmp/out.mp4"),
                crf=0,
                supports_fps_mode=True,
            )

    def test_build_encode_command_legacy_vsync_fallback(self) -> None:
        cmd = mod.build_encode_command(
            Path("/tmp/frames"),
            Path("/tmp/out.mp4"),
            supports_fps_mode=False,
        )
        self.assertIn("-vsync", cmd)
        self.assertEqual(cmd[cmd.index("-vsync") + 1], "cfr")
        self.assertNotIn("-fps_mode", cmd)
        self.assertEqual(cmd[cmd.index("-crf") + 1], "1")

    def test_detect_fps_mode_support_parses_ffmpeg_help(self) -> None:
        modern = subprocess.CompletedProcess(
            ["ffmpeg"], 0, stdout="  -fps_mode[:stream_specifier]  set framerate mode\n", stderr=""
        )
        legacy = subprocess.CompletedProcess(
            ["ffmpeg"], 0, stdout="  -vsync            video sync method\n", stderr=""
        )
        with mock.patch.object(mod, "_run_tool", return_value=modern):
            self.assertTrue(mod.detect_fps_mode_support("ffmpeg"))
        with mock.patch.object(mod, "_run_tool", return_value=legacy):
            self.assertFalse(mod.detect_fps_mode_support("ffmpeg"))

    def test_parse_args_help_exits_zero_and_renders_frame_pattern(self) -> None:
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            with self.assertRaises(SystemExit) as ctx:
                mod.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        usage_text = buf.getvalue()
        self.assertTrue(usage_text.strip())
        self.assertIn("frame_%04d.png", usage_text)


class FrameDiscoveryAndSourceAuditTests(unittest.TestCase):
    def test_discover_frame_sequence_contiguous_and_gap_rejection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for idx in (1, 2, 3):
                (root / f"frame_{idx:04d}.png").write_bytes(b"png")
            self.assertEqual(mod.discover_frame_sequence(root), (1, 3))

            (root / "frame_0005.png").write_bytes(b"png")
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.discover_frame_sequence(root)
            self.assertIn("Non-contiguous", str(ctx.exception))

    def test_audit_source_frames_fails_closed_on_blank_or_loop_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_synthetic_png(root / "frame_0000.png", blank=False)
            _write_synthetic_png(root / "frame_0001.png", blank=True)
            _write_synthetic_png(root / "frame_0002.png", blank=False)
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.audit_source_frames(root, start_number=0, frame_count=3)
            self.assertIn("blank source frame", str(ctx.exception))

            _write_synthetic_png(root / "frame_0001.png", blank=False)
            _write_synthetic_png(root / "frame_0002.png", blank=False, shift=4)
            with self.assertRaises(mod.DemoMp4Error) as ctx2:
                mod.audit_source_frames(root, start_number=0, frame_count=3)
            self.assertIn("loop_wrap_diff_mean", str(ctx2.exception))

    def test_audit_source_frames_deduplicates_hardlinks_and_identical_frames(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frame0 = root / "frame_0000.png"
            _write_synthetic_png(frame0, blank=False, shift=0)
            os.link(frame0, root / "frame_0001.png")
            os.link(frame0, root / "frame_0002.png")
            frame3 = root / "frame_0003.png"
            _write_synthetic_png(frame3, blank=False, shift=4)
            shutil.copyfile(frame3, root / "frame_0004.png")
            os.link(frame0, root / "frame_0005.png")

            orig_stddev = mod._audit.compute_image_max_stddev
            calls: list[tuple[str, bool]] = []

            def spy_stddev(
                image_path: Path,
                ffmpeg_bin: str = "ffmpeg",
                *,
                run_tool: object = mod._audit._default_run_tool,
                raw_bytes: bytes | None = None,
            ) -> float:
                calls.append((image_path.name, raw_bytes is not None))
                return orig_stddev(
                    image_path,
                    ffmpeg_bin=ffmpeg_bin,
                    run_tool=run_tool,  # type: ignore[arg-type]
                    raw_bytes=raw_bytes,
                )

            with mock.patch.object(mod._audit, "compute_image_max_stddev", side_effect=spy_stddev):
                result = mod.audit_source_frames(root, start_number=0, frame_count=6)

            self.assertEqual(result["frame_count"], 6)
            self.assertEqual(result["blank_frames"], 0)
            self.assertEqual(result["loop_wrap_diff_mean"], 0.0)
            self.assertEqual(len(calls), 2)
            self.assertTrue(all(used_bytes for _, used_bytes in calls))

            blank0 = root / "frame_0010.png"
            _write_synthetic_png(blank0, blank=True)
            os.link(blank0, root / "frame_0011.png")
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.audit_source_frames(
                    root, start_number=10, frame_count=2, check_loop_wrap=False
                )
            self.assertIn("detected 2 blank source frame(s)", str(ctx.exception))

    def test_encode_mp4_always_encodes_at_crf_1_without_size_cap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            frames.mkdir()
            _write_synthetic_png(frames / "frame_0000.png", blank=False)
            out_mp4 = root / "walkthrough.mp4"
            hero_png = root / "hero.png"
            seen_crfs: list[str] = []

            def fake_run(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[str]:
                if "-h" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout="  -fps_mode cfr\n", stderr="")
                seen_crfs.append(cmd[cmd.index("-crf") + 1])
                out_mp4.write_bytes(b"\x00" * (12 * 1024 * 1024))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_run):
                final_crf, size_bytes = mod.encode_mp4(frames, out_mp4, hero_png_path=hero_png)
            self.assertEqual(seen_crfs, ["1"])
            self.assertEqual(final_crf, 1)
            self.assertEqual(size_bytes, 12 * 1024 * 1024)
            self.assertTrue(hero_png.is_file())
            self.assertFalse(hasattr(mod, "MAX_FILE_SIZE_BYTES"))
            self.assertFalse(hasattr(mod, "CRF_LADDER"))


class Mp4AtomAndFaststartTests(unittest.TestCase):
    def test_faststart_passes_when_moov_precedes_mdat(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "faststart.mp4"
            mp4.write_bytes(
                _make_box(b"ftyp", b"isom\x00\x00\x02\x00")
                + _make_box(b"moov", b"header")
                + _make_box(b"mdat", b"video-data")
            )
            moov_off, mdat_off = mod.verify_faststart(mp4)
            self.assertEqual(moov_off, 16)
            self.assertEqual(mdat_off, 30)

    def test_faststart_handles_64bit_largesize_and_eof_boxes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "extended.mp4"
            mp4.write_bytes(
                _make_largesize_box(b"ftyp", b"isom")
                + _make_box(b"moov", b"meta")
                + _make_eof_box(b"mdat", b"stream-bytes")
            )
            moov_off, mdat_off = mod.verify_faststart(mp4)
            self.assertEqual(moov_off, 20)
            self.assertEqual(mdat_off, 32)

    def test_faststart_fails_when_mdat_precedes_moov(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "slowstart.mp4"
            mp4.write_bytes(
                _make_box(b"ftyp", b"isom")
                + _make_box(b"mdat", b"video-data")
                + _make_box(b"moov", b"header")
            )
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.verify_faststart(mp4)
            self.assertIn("does not precede 'mdat'", str(ctx.exception))

    def test_faststart_fails_on_missing_moov_or_truncated_box(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            missing_moov = Path(tmp) / "no_moov.mp4"
            missing_moov.write_bytes(_make_box(b"ftyp", b"isom") + _make_box(b"mdat", b"data"))
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.verify_faststart(missing_moov)
            self.assertIn("missing top-level 'moov'", str(ctx.exception))

            corrupt = Path(tmp) / "corrupt.mp4"
            corrupt.write_bytes(struct.pack(">I4s", 100, b"ftyp") + b"short")
            with self.assertRaises(mod.DemoMp4Error) as ctx2:
                mod.parse_mp4_top_level_atoms(corrupt)
            self.assertIn("Invalid MP4 box", str(ctx2.exception))


class FfprobeAndKeyframeAuditTests(unittest.TestCase):
    def test_validate_ffprobe_metadata_passes_valid_desktop_and_mobile_streams(self) -> None:
        desktop_violations = mod.validate_ffprobe_metadata(
            _valid_stream(width=1920, height=1080),
            size_bytes=1024 * 1024,
            exact_width=1920,
            exact_height=1080,
        )
        self.assertEqual(desktop_violations, [])

        mobile_violations = mod.validate_ffprobe_metadata(
            _valid_stream(width=1080, height=2340),
            size_bytes=1024 * 1024,
            min_width=1080,
            min_height=1920,
        )
        self.assertEqual(mobile_violations, [])

    def test_validate_ffprobe_metadata_flags_each_contract_and_resolution_violation(self) -> None:
        bad_cases = [
            ("codec_name", "hevc"),
            ("profile", "High 4:4:4 Predictive"),
            ("profile", "Main"),
            ("level", 50),
            ("level", 51),
            ("level", 0),
            ("level", None),
            ("pix_fmt", "yuv444p"),
            ("pix_fmt", "yuvj444p"),
            ("avg_frame_rate", "30/1"),
            ("r_frame_rate", "120/1"),
            ("color_space", "unknown"),
            ("color_primaries", "bt470bg"),
            ("color_transfer", "iec61966-2-1"),
            ("color_range", "tv"),
        ]
        for field, bad_value in bad_cases:
            stream = _valid_stream()
            stream[field] = bad_value
            violations = mod.validate_ffprobe_metadata(stream, size_bytes=1024)
            self.assertTrue(
                any(field in v for v in violations),
                f"expected violation for {field}={bad_value!r}, got {violations}",
            )

        bad_desktop = mod.validate_ffprobe_metadata(
            _valid_stream(width=1280, height=720),
            size_bytes=1024,
            exact_width=1920,
            exact_height=1080,
        )
        self.assertEqual(len(bad_desktop), 2)

        bad_mobile = mod.validate_ffprobe_metadata(
            _valid_stream(width=720, height=1560),
            size_bytes=1024,
            min_width=1080,
            min_height=1920,
        )
        self.assertEqual(len(bad_mobile), 2)

        large_file_violations = mod.validate_ffprobe_metadata(
            _valid_stream(), size_bytes=25 * 1024 * 1024
        )
        self.assertEqual(large_file_violations, [])

        empty_file_violations = mod.validate_ffprobe_metadata(_valid_stream(), size_bytes=0)
        self.assertTrue(any("must be > 0" in v for v in empty_file_violations))

    def test_audit_only_cli_passes_with_mocked_ffprobe(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "demo.mp4"
            mp4.write_bytes(
                _make_box(b"ftyp", b"isom")
                + _make_box(b"moov", b"header")
                + _make_box(b"mdat", b"video")
            )
            payload = json.dumps({"streams": [_valid_stream()], "format": {"duration": "0.2"}})
            proc = subprocess.CompletedProcess(["ffprobe"], 0, stdout=payload, stderr="")
            with mock.patch.object(mod, "_run_tool", return_value=proc):
                rc = mod.main(["--audit-only", str(mp4), "--preset", "desktop"])
            self.assertEqual(rc, 0)

    def test_keyframe_indices_and_blank_frame_stddev_detection(self) -> None:
        self.assertEqual(
            mod.keyframe_indices(10),
            [("start", 0), ("mid", 5), ("settled", 9)],
        )
        with tempfile.TemporaryDirectory() as tmp:
            blank_png = Path(tmp) / "blank.png"
            rich_png = Path(tmp) / "rich.png"
            _write_synthetic_png(blank_png, blank=True)
            _write_synthetic_png(rich_png, blank=False)
            self.assertLess(mod.compute_image_max_stddev(blank_png), mod.BLANK_STDDEV_THRESHOLD)
            self.assertGreaterEqual(
                mod.compute_image_max_stddev(rich_png), mod.BLANK_STDDEV_THRESHOLD
            )

    def test_extract_and_audit_keyframes_single_pass_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mp4 = root / "demo.mp4"
            mp4.write_bytes(b"mp4")
            kf_dir = root / "keyframes"

            def _output_paths(cmd: list[str]) -> list[Path]:
                return [Path(arg) for arg in cmd if arg.endswith(".png")]

            happy_cmds: list[list[str]] = []

            def fake_extract_ok(
                cmd: list[str], *, binary_stdout: bool = False
            ) -> subprocess.CompletedProcess[str]:
                happy_cmds.append(cmd)
                for out_path in _output_paths(cmd):
                    _write_synthetic_png(out_path, blank=False)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_extract_ok):
                results, loop_diff = mod.extract_and_audit_keyframes(
                    mp4, kf_dir, total_frames=12, supports_fps_mode=True
                )
            self.assertEqual(len(happy_cmds), 1)
            self.assertEqual(happy_cmds[0].count("-i"), 1)
            self.assertIn("select=eq(n\\,0)", happy_cmds[0])
            self.assertIn("select=eq(n\\,6)", happy_cmds[0])
            self.assertIn("select=eq(n\\,11)", happy_cmds[0])
            self.assertEqual([label for label, _, _ in results], ["start", "mid", "settled"])
            self.assertEqual(loop_diff, 0.0)

            blank_calls = 0

            def fake_extract_blank(
                cmd: list[str], *, binary_stdout: bool = False
            ) -> subprocess.CompletedProcess[str]:
                nonlocal blank_calls
                blank_calls += 1
                for out_path in _output_paths(cmd):
                    _write_synthetic_png(
                        out_path, blank=(out_path.name == "keyframe_mid.png")
                    )
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_extract_blank):
                with self.assertRaises(mod.DemoMp4Error) as ctx:
                    mod.extract_and_audit_keyframes(
                        mp4, kf_dir, total_frames=12, supports_fps_mode=True
                    )
            self.assertEqual(blank_calls, 1)
            self.assertIn("blank keyframe", str(ctx.exception))
            self.assertIn("keyframe_mid.png", str(ctx.exception))

            mismatch_calls = 0

            def fake_extract_mismatch(
                cmd: list[str], *, binary_stdout: bool = False
            ) -> subprocess.CompletedProcess[str]:
                nonlocal mismatch_calls
                mismatch_calls += 1
                for out_path in _output_paths(cmd):
                    shift = 4 if out_path.name == "keyframe_settled.png" else 0
                    _write_synthetic_png(out_path, blank=False, shift=shift)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_extract_mismatch):
                with self.assertRaises(mod.DemoMp4Error) as ctx2:
                    mod.extract_and_audit_keyframes(
                        mp4, kf_dir, total_frames=12, supports_fps_mode=True
                    )
            self.assertEqual(mismatch_calls, 1)
            self.assertIn("decoded loop_wrap_diff_mean", str(ctx2.exception))

    def test_rgb24_stddev_fallback_and_duration_frame_count_estimation(self) -> None:
        blank_raw = bytes([200, 190, 180] * 16)
        rich_raw = bytes(([10, 10, 10] + [240, 240, 240]) * 8)
        self.assertEqual(mod._rgb24_max_stddev(blank_raw), 0.0)
        self.assertGreater(mod._rgb24_max_stddev(rich_raw), mod.BLANK_STDDEV_THRESHOLD)

        self.assertEqual(
            mod.estimate_frame_count({"nb_frames": "N/A"}, {"duration": "2.5"}),
            150,
        )


@unittest.skipUnless(
    shutil.which("ffmpeg") and shutil.which("ffprobe"),
    "ffmpeg and ffprobe are required for end-to-end encode and audit test",
)
class EndToEndFfmpegTests(unittest.TestCase):
    def test_end_to_end_lossless_encode_audit_keyframes_and_hero_png(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            keyframes = root / "keyframes"
            frames.mkdir()
            for idx in range(6):
                _write_synthetic_png(
                    frames / f"frame_{idx:04d}.png",
                    blank=False,
                    width=64,
                    height=64,
                )

            out_mp4 = root / "walkthrough.mp4"
            hero_png = root / "hero.png"
            rc = mod.main(
                [
                    "--frames-dir",
                    str(frames),
                    "--output",
                    str(out_mp4),
                    "--hero-png",
                    str(hero_png),
                    "--keyframes-dir",
                    str(keyframes),
                    "--exact-width",
                    "64",
                    "--exact-height",
                    "64",
                ]
            )
            self.assertEqual(rc, 0)
            self.assertTrue(out_mp4.is_file())
            self.assertTrue(hero_png.is_file())
            for label in ("start", "mid", "settled"):
                self.assertTrue((keyframes / f"keyframe_{label}.png").is_file())


class DemoCaptionAuditTests(unittest.TestCase):
    def test_repo_demo_capture_captions_and_safe_bar_pass_audit(self) -> None:
        repo_root = TOOLS_DIR.parent
        capture_dart = (
            repo_root / "apps" / "bistre_app" / "test" / "demo_capture.dart"
        ).read_text(encoding="utf-8")
        overlay_dart = (
            repo_root
            / "apps"
            / "bistre_app"
            / "test"
            / "support"
            / "demo_caption_overlay.dart"
        ).read_text(encoding="utf-8")
        en_catalog = repo_root / "l10n" / "catalog" / "en.bistre-l10n.json"

        violations = mod.validate_demo_captions(
            capture_dart, overlay_dart, l10n_catalog=en_catalog
        )
        self.assertEqual(violations, [], "\n".join(violations))

        # Also prove upcoming Light Bistre / Dark Bistre theme rename resolves
        # cleanly within the 54-char single-line bar budget with zero drift.
        upcoming_violations = mod.validate_demo_captions(
            capture_dart,
            overlay_dart,
            theme_labels={
                "dayTheme": "Light Bistre",
                "nightTheme": "Dark Bistre",
            },
        )
        self.assertEqual(
            upcoming_violations, [], "\n".join(upcoming_violations)
        )

        declared, _ = mod.extract_demo_captions(capture_dart)
        self.assertGreaterEqual(len(declared["kDesktopDemoCaptions"]), 10)
        self.assertGreaterEqual(len(declared["kMobileDemoCaptions"]), 10)

    def test_validate_caption_text_rejects_em_dash_buzzwords_and_outdated_ui(
        self,
    ) -> None:
        em = chr(0x2014)
        self.assertTrue(
            any(
                "U+2014" in v
                for v in mod.validate_caption_text(f"Inspect runs {em} fast")
            )
        )
        self.assertTrue(
            any(
                "U+2014" in v
                for v in mod.validate_caption_text("Inspect runs \\" + "u2014 fast")
            )
        )

        for buzzword in mod.BANNED_CAPTION_BUZZWORDS:
            violations = mod.validate_caption_text(
                f"Start {buzzword} chats now", label=buzzword
            )
            self.assertTrue(
                any("banned buzzword" in v for v in violations),
                f"expected buzzword violation for {buzzword!r}, got {violations}",
            )

        for outdated in (
            "Switch between Warm Sepia and Warm Dark",
            "Switch between Warm Paper and Warm Charcoal",
            "Switch between Warm Paper and Night",
            "Read code in Warm Charcoal theme",
            "Inspect runs, tools, prompts, and files",
        ):
            violations = mod.validate_caption_text(outdated)
            self.assertTrue(
                any("outdated UI term" in v for v in violations),
                f"expected outdated UI violation for {outdated!r}, got {violations}",
            )

        self.assertTrue(
            any(
                "active verb" in v
                for v in mod.validate_caption_text("Calm local-first workspace")
            )
        )
        self.assertTrue(
            any(
                "exceeds" in v
                for v in mod.validate_caption_text(
                    "Start local-first chats with an excessively verbose caption line"
                )
            )
        )

    def test_validate_demo_captions_rejects_hardcoded_theme_names_and_order_mismatch(
        self,
    ) -> None:
        synthetic_dart = """
const List<DemoCaptionCue> kDesktopDemoCaptions = <DemoCaptionCue>[
  DemoCaptionCue('welcome', 'Start local-first chats from starter prompts'),
  DemoCaptionCue('settings_appearance', 'Switch between Light and Dark themes'),
  DemoCaptionCue('dark_chat', 'Read code and conversations in Dark theme'),
];
const List<DemoCaptionCue> kMobileDemoCaptions = <DemoCaptionCue>[
  DemoCaptionCue('welcome', 'Start local-first chats from starter prompts'),
];
Future<void> _recordDesktopShowcase() async {
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'dark_chat');
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'settings_appearance');
  await _showCaptionCue(rec, cap, kDesktopDemoCaptions, 'welcome');
}
Future<void> _recordMobileShowcase() async {
  await _showCaptionCue(rec, cap, kMobileDemoCaptions, 'welcome');
}
"""
        bad_overlay = "const double kDemoCaptionBarHeight = 48.0;\n"
        violations = mod.validate_demo_captions(
            synthetic_dart,
            bad_overlay,
            theme_labels={"dayTheme": "Light Bistre", "nightTheme": "Dark Bistre"},
        )
        self.assertTrue(any("{dayTheme}" in v for v in violations))
        self.assertTrue(any("{nightTheme}" in v for v in violations))
        self.assertTrue(any("invoked scene order" in v for v in violations))
        self.assertTrue(any("kDemoCaptionBarHeight" in v for v in violations))

    def test_validate_caption_manifest_enforces_monotonic_timestamps_and_theme_sync(
        self,
    ) -> None:
        theme_labels = {"dayTheme": "Light Bistre", "nightTheme": "Dark Bistre"}
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / "captions.json"
            manifest.write_text(
                json.dumps(
                    {
                        "total_frames": 300,
                        "captions": [
                            {
                                "scene_id": "welcome",
                                "text": "Start local-first chats from starter prompts",
                                "start_frame": 48,
                                "end_frame": 120,
                            },
                            {
                                "scene_id": "settings_appearance",
                                "text": "Switch between Light Bistre and Dark Bistre themes",
                                "start_frame": 120,
                                "end_frame": 200,
                            },
                            {
                                "scene_id": "dark_chat",
                                "text": "Read code and conversations in Dark Bistre theme",
                                "start_frame": 200,
                                "end_frame": 260,
                            },
                        ],
                    }
                ),
                encoding="utf-8",
            )
            self.assertEqual(
                mod.validate_caption_manifest(
                    manifest,
                    expected_frame_count=300,
                    theme_labels=theme_labels,
                ),
                [],
            )

            manifest.write_text(
                json.dumps(
                    {
                        "total_frames": 300,
                        "captions": [
                            {
                                "scene_id": "settings_appearance",
                                "text": "Switch between Light and Dark themes",
                                "start_frame": 0,
                                "end_frame": 20,
                            },
                            {
                                "scene_id": "dark_chat",
                                "text": "Read code and conversations in Dark theme",
                                "start_frame": 15,
                                "end_frame": 300,
                            },
                        ],
                    }
                ),
                encoding="utf-8",
            )
            violations = mod.validate_caption_manifest(
                manifest,
                expected_frame_count=300,
                theme_labels=theme_labels,
            )
            self.assertTrue(any("theme label drift" in v for v in violations))
            self.assertTrue(any("start_frame=0" in v for v in violations))
            self.assertTrue(any("dwell" in v for v in violations))
            self.assertTrue(any("overlapping span" in v for v in violations))
            self.assertTrue(any("end_frame=300" in v for v in violations))


if __name__ == "__main__":
    unittest.main()
