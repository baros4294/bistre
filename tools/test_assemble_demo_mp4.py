#!/usr/bin/env python3
"""Unit tests for tools/assemble_demo_mp4.py."""

from __future__ import annotations

import json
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


def _valid_stream() -> dict[str, object]:
    return {
        "codec_type": "video",
        "codec_name": "h264",
        "profile": "High",
        "level": 42,
        "pix_fmt": "yuv420p",
        "avg_frame_rate": "60/1",
        "r_frame_rate": "60/1",
        "color_space": "bt709",
        "color_primaries": "bt709",
        "color_transfer": "bt709",
        "color_range": "pc",
        "nb_frames": "12",
    }


def _write_synthetic_png(path: Path, *, blank: bool, width: int = 32, height: int = 32) -> None:
    if mod.Image is None:
        raise unittest.SkipTest("Pillow is required to generate synthetic PNG fixtures")
    img = mod.Image.new("RGB", (width, height), (245, 240, 232))
    if not blank:
        pixels = img.load()
        assert pixels is not None
        for y in range(height):
            for x in range(width):
                if (x // 4 + y // 4) % 2 == 0:
                    pixels[x, y] = (32, 28, 24)
                else:
                    pixels[x, y] = (235, 224, 206)
    img.save(path, format="PNG")


class CommandConstructionTests(unittest.TestCase):
    def test_build_encode_command_modern_fps_mode_and_high_l42_full_range_flags(self) -> None:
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
            ("-preset", "slow"),
            ("-crf", "1"),
            ("-maxrate", "25M"),
            ("-bufsize", "50M"),
            ("-movflags", "+faststart"),
        ]
        for flag, value in expected_pairs:
            idx = cmd.index(flag)
            self.assertEqual(cmd[idx + 1], value, f"mismatch for {flag}")
        self.assertIn("-an", cmd)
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


class FrameDiscoveryAndSizeCapTests(unittest.TestCase):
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

    def test_encode_mp4_uses_crf_1_by_default_and_steps_up_on_size_cap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            frames.mkdir()
            (frames / "frame_0000.png").write_bytes(b"png")
            out_mp4 = root / "walkthrough.mp4"
            seen_crfs: list[str] = []

            def fake_run(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[str]:
                if "-h" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout="  -fps_mode cfr\n", stderr="")
                crf_str = cmd[cmd.index("-crf") + 1]
                seen_crfs.append(crf_str)
                size = 2048 if crf_str in ("1", "4") else 512
                out_mp4.write_bytes(b"\x00" * size)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_run):
                final_crf, size_bytes = mod.encode_mp4(frames, out_mp4, max_bytes=1024)
            self.assertEqual(seen_crfs, ["1", "4", "8"])
            self.assertEqual(final_crf, 8)
            self.assertEqual(size_bytes, 512)

    def test_encode_mp4_fails_hard_when_crf_ladder_exhausted(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            frames.mkdir()
            (frames / "frame_0000.png").write_bytes(b"png")
            out_mp4 = root / "walkthrough.mp4"
            seen_crfs: list[str] = []

            def fake_run(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[str]:
                if "-h" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout="  -vsync cfr\n", stderr="")
                seen_crfs.append(cmd[cmd.index("-crf") + 1])
                out_mp4.write_bytes(b"\x00" * 4096)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_run):
                with self.assertRaises(mod.DemoMp4Error) as ctx:
                    mod.encode_mp4(frames, out_mp4, max_bytes=1024)
            self.assertEqual(seen_crfs, ["1", "4", "8", "10"])
            self.assertIn("CRF 10", str(ctx.exception))
            self.assertIn("exceeding cap", str(ctx.exception))

    def test_encode_mp4_steps_crf_by_one_until_under_cap(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            frames.mkdir()
            (frames / "frame_0000.png").write_bytes(b"png")
            out_mp4 = root / "walkthrough.mp4"
            seen_crfs: list[str] = []

            def fake_run(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[str]:
                if "-h" in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout="  -fps_mode cfr\n", stderr="")
                crf = cmd[cmd.index("-crf") + 1]
                seen_crfs.append(crf)
                payload_size = 2048 if int(crf) < 16 else 768
                out_mp4.write_bytes(b"\x00" * payload_size)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_run):
                final_crf, size_bytes = mod.encode_mp4(
                    frames, out_mp4, max_bytes=1024, start_crf=14, max_crf=18
                )
            self.assertEqual(seen_crfs, ["14", "15", "16"])
            self.assertEqual(final_crf, 16)
            self.assertEqual(size_bytes, 768)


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
    def test_validate_ffprobe_metadata_passes_valid_stream(self) -> None:
        for pix_fmt in ("yuv420p", "yuvj420p"):
            for level in (40, 41, 42):
                stream = _valid_stream()
                stream["pix_fmt"] = pix_fmt
                stream["level"] = level
                violations = mod.validate_ffprobe_metadata(stream, size_bytes=1024 * 1024)
                self.assertEqual(
                    violations, [], f"unexpected violations for {pix_fmt} L{level}"
                )

    def test_validate_ffprobe_metadata_flags_each_contract_violation(self) -> None:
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

        over_cap = mod.validate_ffprobe_metadata(
            _valid_stream(), size_bytes=mod.MAX_FILE_SIZE_BYTES + 1
        )
        self.assertTrue(any("exceeds cap" in v for v in over_cap))

    def test_validate_ffprobe_metadata_enforces_desktop_and_mobile_resolution_guards(self) -> None:
        # Exact desktop 1920x1080 and exact mobile presets
        for preset_name, (width, height) in (
            ("desktop-1080p", (1920, 1080)),
            ("mobile-1080x2340", (1080, 2340)),
            ("mobile-1080x1920", (1080, 1920)),
        ):
            stream = _valid_stream()
            stream["width"] = width
            stream["height"] = height
            self.assertEqual(
                mod.validate_ffprobe_metadata(
                    stream,
                    size_bytes=1024,
                    expected_resolution=mod.RESOLUTION_PRESETS[preset_name],
                ),
                [],
                f"preset {preset_name} should pass for {width}x{height}",
            )

        # Desktop preset rejects non-1920x1080
        wrong_desktop = _valid_stream()
        wrong_desktop["width"] = 1280
        wrong_desktop["height"] = 720
        mismatch = mod.validate_ffprobe_metadata(
            wrong_desktop,
            size_bytes=1024,
            expected_resolution=mod.DESKTOP_PRESET.expected_resolution,
        )
        self.assertTrue(any("resolution=1280x720 (expected 1920x1080)" in v for v in mismatch))

        # Mobile min_resolution (>= 1080x1920) passes 1080x2340 and 1080x1920
        for valid_w, valid_h in ((1080, 2340), (1080, 1920)):
            stream = _valid_stream()
            stream["width"] = valid_w
            stream["height"] = valid_h
            self.assertEqual(
                mod.validate_ffprobe_metadata(
                    stream,
                    size_bytes=1024,
                    min_resolution=mod.MOBILE_PRESET.min_resolution,
                ),
                [],
            )

        # Mobile min_resolution rejects sub-Full-HD captures (780x1688, 720x1560, 390x844)
        for bad_w, bad_h in ((780, 1688), (720, 1560), (390, 844), (1080, 1919)):
            stream = _valid_stream()
            stream["width"] = bad_w
            stream["height"] = bad_h
            violations = mod.validate_ffprobe_metadata(
                stream,
                size_bytes=1024,
                min_resolution=mod.MOBILE_PRESET.min_resolution,
            )
            self.assertTrue(
                any(f"resolution={bad_w}x{bad_h} (expected >= 1080x1920)" in v for v in violations),
                f"expected mobile min-resolution violation for {bad_w}x{bad_h}, got {violations}",
            )

    def test_audit_only_cli_passes_with_mocked_ffprobe(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            mp4 = Path(tmp) / "demo.mp4"
            mp4.write_bytes(
                _make_box(b"ftyp", b"isom")
                + _make_box(b"moov", b"header")
                + _make_box(b"mdat", b"video")
            )
            stream = _valid_stream()
            stream["width"] = 1080
            stream["height"] = 2340
            payload = json.dumps({"streams": [stream], "format": {"duration": "0.2"}})
            proc = subprocess.CompletedProcess(["ffprobe"], 0, stdout=payload, stderr="")
            with mock.patch.object(mod, "_run_tool", return_value=proc):
                rc = mod.main(
                    [
                        "--audit-only",
                        str(mp4),
                        "--preset",
                        "mobile-1080x2340",
                        "--min-width",
                        "1080",
                        "--min-height",
                        "1920",
                    ]
                )
            self.assertEqual(rc, 0)
            with mock.patch.object(mod, "_run_tool", return_value=proc):
                rc_bad = mod.main(["--audit-only", str(mp4), "--preset", "desktop-1080p"])
            self.assertEqual(rc_bad, 1)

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

    def test_extract_and_audit_keyframes_fails_closed_on_blank_frame(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mp4 = root / "demo.mp4"
            mp4.write_bytes(b"mp4")
            kf_dir = root / "keyframes"

            def fake_extract(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[str]:
                out_path = Path(cmd[-1])
                is_blank = out_path.name == "keyframe_mid.png"
                _write_synthetic_png(out_path, blank=is_blank)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with mock.patch.object(mod, "_run_tool", side_effect=fake_extract):
                with self.assertRaises(mod.DemoMp4Error) as ctx:
                    mod.extract_and_audit_keyframes(
                        mp4, kf_dir, total_frames=12, supports_fps_mode=True
                    )
            self.assertIn("blank keyframe", str(ctx.exception))
            self.assertIn("keyframe_mid.png", str(ctx.exception))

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
    def test_end_to_end_encode_audit_and_keyframes_on_synthetic_frames(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            keyframes = root / "keyframes"
            frames.mkdir()
            for idx in range(6):
                _write_synthetic_png(frames / f"frame_{idx:04d}.png", blank=False, width=64, height=64)

            out_mp4 = root / "walkthrough.mp4"
            rc = mod.main(
                [
                    "--frames-dir",
                    str(frames),
                    "--output",
                    str(out_mp4),
                    "--keyframes-dir",
                    str(keyframes),
                ]
            )
            self.assertEqual(rc, 0)
            self.assertTrue(out_mp4.is_file())
            for label in ("start", "mid", "settled"):
                self.assertTrue((keyframes / f"keyframe_{label}.png").is_file())

    def test_end_to_end_audit_rejects_blank_frame_and_loop_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames = root / "frames"
            frames.mkdir()
            for idx in range(6):
                _write_synthetic_png(
                    frames / f"frame_{idx:04d}.png", blank=(idx == 3), width=64, height=64
                )
            out_mp4 = root / "with_blank.mp4"
            mod.encode_mp4(frames, out_mp4)
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.audit_mp4(out_mp4, verify_frames=True, check_loop_wrap=True)
            self.assertIn("blank frame", str(ctx.exception))

            frames2 = root / "frames_mismatch"
            frames2.mkdir()
            for idx in range(6):
                img = mod.Image.new("RGB", (64, 64), (20, 20, 20) if idx < 5 else (235, 235, 235))
                pixels = img.load()
                assert pixels is not None
                for y in range(0, 64, 4):
                    for x in range(0, 64, 4):
                        pixels[x, y] = (200, 120, 60) if idx < 5 else (40, 30, 20)
                img.save(frames2 / f"frame_{idx:04d}.png", format="PNG")
            out_mp4_2 = root / "mismatch.mp4"
            mod.encode_mp4(frames2, out_mp4_2)
            with self.assertRaises(mod.DemoMp4Error) as ctx2:
                mod.audit_mp4(out_mp4_2, verify_frames=True, check_loop_wrap=True)
            self.assertIn("loop_wrap_diff_mean", str(ctx2.exception))


if __name__ == "__main__":
    unittest.main()
