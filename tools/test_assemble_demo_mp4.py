#!/usr/bin/env python3
"""Unit tests for tools/assemble_demo_mp4.py and tools/_demo_mp4_audit.py."""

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
import zlib
from pathlib import Path
from unittest import mock

TOOLS_DIR = Path(__file__).resolve().parent
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import _demo_mp4_audit as audit  # noqa: E402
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


def _png_chunk(chunk_type: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(chunk_type + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + chunk_type + data + struct.pack(">I", crc)


def _write_synthetic_png(
    path: Path, *, blank: bool, width: int = 32, height: int = 32, shift: int = 0
) -> None:
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        if blank:
            rows.extend(bytes((245, 240, 232)) * width)
        else:
            for x in range(width):
                rows.extend((32, 28, 24) if ((x + shift) // 4 + y // 4) % 2 == 0 else (235, 224, 206))
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    payload = (
        b"\x89PNG\r\n\x1a\n"
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", zlib.compress(bytes(rows)))
        + _png_chunk(b"IEND", b"")
    )
    path.write_bytes(payload)


def _decode_synthetic_rgb24(path: Path) -> bytes:
    data = path.read_bytes()
    pos, width, height, idat = 8, 0, 0, bytearray()
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos : pos + 8])
        chunk = data[pos + 8 : pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height = struct.unpack(">II", chunk[:8])
        elif ctype == b"IDAT":
            idat.extend(chunk)
    raw = zlib.decompress(bytes(idat))
    stride = 1 + width * 3
    return b"".join(raw[row * stride + 1 : (row + 1) * stride] for row in range(height))


def _fake_decode_tool(
    cmd: list[str], *, binary_stdout: bool = False
) -> subprocess.CompletedProcess[object]:
    if binary_stdout and "-i" in cmd:
        img_path = Path(cmd[cmd.index("-i") + 1])
        return subprocess.CompletedProcess(cmd, 0, stdout=_decode_synthetic_rgb24(img_path), stderr=b"")
    return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")


class CommandConstructionTests(unittest.TestCase):
    def test_presets_target_build_demo_mp4(self) -> None:
        self.assertEqual(mod.DESKTOP_PRESET.output_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-60fps.mp4"))
        self.assertEqual(mod.DESKTOP_PRESET.hero_png_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-desktop.png"))
        self.assertEqual(mod.MOBILE_PRESET.output_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile-60fps.mp4"))
        self.assertEqual(mod.MOBILE_PRESET.hero_png_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile.png"))

    def test_build_encode_command_flags_crf_validation(self) -> None:
        cmd = mod.build_encode_command(
            Path("/tmp/frames"), Path("/tmp/out.mp4"),
            supports_fps_mode=True, start_number=1, ffmpeg_bin="/usr/bin/ffmpeg",
        )
        self.assertEqual(cmd[0], "/usr/bin/ffmpeg")
        self.assertEqual(cmd[cmd.index("-fps_mode") + 1], "cfr")
        self.assertEqual(cmd[cmd.index("-vf") + 1], mod.FULL_RANGE_SCALE_VF)
        self.assertEqual(cmd[cmd.index("-crf") + 1], "1")
        self.assertEqual(cmd[cmd.index("-color_range") + 1], "pc")
        self.assertEqual(cmd[cmd.index("-movflags") + 1], "+faststart")
        self.assertEqual(cmd[-1], str(Path("/tmp/out.mp4")))

        legacy = mod.build_encode_command(Path("/tmp/frames"), Path("/tmp/out.mp4"), supports_fps_mode=False)
        self.assertEqual(legacy[legacy.index("-vsync") + 1], "cfr")
        self.assertNotIn("-fps_mode", legacy)

        with self.assertRaises(mod.DemoMp4Error):
            mod.build_encode_command(Path("/tmp/frames"), Path("/tmp/out.mp4"), crf=0, supports_fps_mode=True)

    def test_detect_fps_mode_parse_args_help(self) -> None:
        modern = subprocess.CompletedProcess(["ffmpeg"], 0, stdout="  -fps_mode[:spec] mode\n", stderr="")
        legacy = subprocess.CompletedProcess(["ffmpeg"], 0, stdout="  -vsync mode\n", stderr="")
        mod.detect_fps_mode_support.cache_clear()
        with mock.patch.object(mod, "_run_tool", return_value=modern) as mocked:
            self.assertTrue(mod.detect_fps_mode_support("ffmpeg"))
            self.assertTrue(mod.detect_fps_mode_support("ffmpeg"))
            self.assertEqual(mocked.call_count, 1)
        mod.detect_fps_mode_support.cache_clear()
        with mock.patch.object(mod, "_run_tool", return_value=legacy):
            self.assertFalse(mod.detect_fps_mode_support("ffmpeg"))
        mod.detect_fps_mode_support.cache_clear()

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf), self.assertRaises(SystemExit) as ctx:
            mod.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("frame_%04d.png", buf.getvalue())


class SourceAuditTests(unittest.TestCase):
    def test_discover_frame_sequence_contiguous_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for idx in (1, 2, 3):
                (root / f"frame_{idx:04d}.png").write_bytes(b"png")
            self.assertEqual(mod.discover_frame_sequence(root), (1, 3))
            (root / "frame_0005.png").write_bytes(b"png")
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.discover_frame_sequence(root)
            self.assertIn("Non-contiguous", str(ctx.exception))

    def test_audit_source_frames_rejects_blank_or_loop_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _write_synthetic_png(root / "frame_0000.png", blank=False)
            _write_synthetic_png(root / "frame_0001.png", blank=True)
            _write_synthetic_png(root / "frame_0002.png", blank=False)
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                audit.audit_source_frames(root, start_number=0, frame_count=3, run_tool=_fake_decode_tool)
            self.assertIn("blank source frame", str(ctx.exception))

            _write_synthetic_png(root / "frame_0001.png", blank=False)
            _write_synthetic_png(root / "frame_0002.png", blank=False, shift=4)
            with self.assertRaises(mod.DemoMp4Error) as ctx2:
                audit.audit_source_frames(root, start_number=0, frame_count=3, run_tool=_fake_decode_tool)
            self.assertIn("loop_wrap_diff_mean", str(ctx2.exception))

    def test_audit_source_frames_deduplicates_hardlinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frame0 = root / "frame_0000.png"
            _write_synthetic_png(frame0, blank=False, shift=0)
            os.link(frame0, root / "frame_0001.png")
            frame2 = root / "frame_0002.png"
            _write_synthetic_png(frame2, blank=False, shift=4)
            shutil.copyfile(frame2, root / "frame_0003.png")
            os.link(frame0, root / "frame_0004.png")

            orig = audit.compute_image_max_stddev
            calls: list[str] = []

            def spy(image_path: Path, ffmpeg_bin: str = "ffmpeg", *, run_tool: object = audit.default_run_tool, raw_bytes: bytes | None = None) -> float:
                calls.append(image_path.name)
                return orig(image_path, ffmpeg_bin=ffmpeg_bin, run_tool=run_tool, raw_bytes=raw_bytes)  # type: ignore[arg-type]

            with mock.patch.object(audit, "compute_image_max_stddev", side_effect=spy):
                result = audit.audit_source_frames(root, start_number=0, frame_count=5, run_tool=_fake_decode_tool)
            self.assertEqual(result["frame_count"], 5)
            self.assertEqual(len(calls), 2)

    def test_validate_caption_manifest_monotonic_spans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / "captions.json"
            manifest.write_text(
                json.dumps({
                    "total_frames": 300,
                    "captions": [
                        {"scene_id": "a", "text": "Open settings", "start_frame": 48, "end_frame": 120},
                        {"scene_id": "b", "text": "Switch theme", "start_frame": 120, "end_frame": 200},
                    ],
                }),
                encoding="utf-8",
            )
            self.assertEqual(audit.validate_caption_manifest(manifest, expected_frame_count=300), [])

            manifest.write_text(
                json.dumps({
                    "total_frames": 300,
                    "captions": [
                        {"scene_id": "a", "text": "Bad", "start_frame": 0, "end_frame": 20},
                        {"scene_id": "b", "text": "Overlap", "start_frame": 15, "end_frame": 300},
                    ],
                }),
                encoding="utf-8",
            )
            violations = audit.validate_caption_manifest(manifest, expected_frame_count=300)
            self.assertTrue(any("start_frame=0" in v for v in violations))
            self.assertTrue(any("dwell" in v for v in violations))
            self.assertTrue(any("overlapping span" in v for v in violations))
            self.assertTrue(any("end_frame=300" in v for v in violations))


class AtomAndMetadataAuditTests(unittest.TestCase):
    def test_faststart_moov_order_largesize_boxes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ok = Path(tmp) / "ok.mp4"
            ok.write_bytes(_make_largesize_box(b"ftyp", b"isom") + _make_box(b"moov", b"meta") + _make_eof_box(b"mdat", b"data"))
            self.assertEqual(audit.verify_faststart(ok), (20, 32))

            slow = Path(tmp) / "slow.mp4"
            slow.write_bytes(_make_box(b"ftyp", b"isom") + _make_box(b"mdat", b"data") + _make_box(b"moov", b"meta"))
            with self.assertRaises(mod.DemoMp4Error):
                audit.verify_faststart(slow)

            corrupt = Path(tmp) / "corrupt.mp4"
            corrupt.write_bytes(struct.pack(">I4s", 100, b"ftyp") + b"short")
            with self.assertRaises(mod.DemoMp4Error):
                audit.parse_mp4_top_level_atoms(corrupt)

    def test_validate_ffprobe_metadata_contract(self) -> None:
        self.assertEqual(
            audit.validate_ffprobe_metadata(_valid_stream(width=1920, height=1080), 1024, exact_width=1920, exact_height=1080),
            [],
        )
        for field, bad_val in (("codec_name", "hevc"), ("level", 51), ("pix_fmt", "yuv444p"), ("color_range", "tv")):
            stream = _valid_stream()
            stream[field] = bad_val
            violations = audit.validate_ffprobe_metadata(stream, 1024)
            self.assertTrue(any(field in v for v in violations), f"missed {field}={bad_val!r}")
        self.assertEqual(audit.estimate_frame_count({"nb_frames": "N/A"}, {"duration": "2.5"}), 150)
        self.assertEqual(audit.rgb24_max_stddev(bytes([200, 190, 180] * 16)), 0.0)

    def test_extract_audit_keyframes_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            mp4 = root / "demo.mp4"
            mp4.write_bytes(b"mp4")
            kf_dir = root / "kf"

            seen_cmds: list[list[str]] = []

            def fake_ok(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[object]:
                if binary_stdout:
                    return _fake_decode_tool(cmd, binary_stdout=True)
                seen_cmds.append(list(cmd))
                for arg in cmd:
                    if arg.endswith(".png"):
                        _write_synthetic_png(Path(arg), blank=False)
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            results, loop_diff = audit.extract_and_audit_keyframes(mp4, kf_dir, total_frames=12, run_tool=fake_ok)
            self.assertEqual([lbl for lbl, _, _ in results], ["start", "mid", "settled"])
            self.assertEqual(loop_diff, 0.0)
            self.assertEqual(len(seen_cmds), 1)
            self.assertEqual(seen_cmds[0].count("-ss"), 3)
            self.assertNotIn("-vf", seen_cmds[0])

            def fake_blank(cmd: list[str], *, binary_stdout: bool = False) -> subprocess.CompletedProcess[object]:
                if binary_stdout:
                    return _fake_decode_tool(cmd, binary_stdout=True)
                for arg in cmd:
                    if arg.endswith(".png"):
                        _write_synthetic_png(Path(arg), blank=(Path(arg).name == "keyframe_mid.png"))
                return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

            with self.assertRaises(mod.DemoMp4Error) as ctx:
                audit.extract_and_audit_keyframes(mp4, kf_dir, total_frames=12, run_tool=fake_blank)
            self.assertIn("blank keyframe", str(ctx.exception))


@unittest.skipUnless(
    shutil.which("ffmpeg") and shutil.which("ffprobe"),
    "ffmpeg and ffprobe are required for end-to-end encode and audit test",
)
class EndToEndFfmpegTests(unittest.TestCase):
    def test_end_to_end_encode_audit_keyframes_hero_png(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            frames, keyframes = root / "frames", root / "keyframes"
            frames.mkdir()
            for idx in range(6):
                _write_synthetic_png(frames / f"frame_{idx:04d}.png", blank=False, width=64, height=64)
            out_mp4, hero_png = root / "walkthrough.mp4", root / "hero.png"
            rc = mod.main([
                "--frames-dir", str(frames), "--output", str(out_mp4),
                "--hero-png", str(hero_png), "--keyframes-dir", str(keyframes),
                "--exact-width", "64", "--exact-height", "64",
            ])
            self.assertEqual(rc, 0)
            self.assertTrue(out_mp4.is_file())
            self.assertTrue(hero_png.is_file())
            for label in ("start", "mid", "settled"):
                self.assertTrue((keyframes / f"keyframe_{label}.png").is_file())


if __name__ == "__main__":
    unittest.main()
