#!/usr/bin/env python3
"""Unit tests for tools/assemble_demo_mp4.py and tools/_demo_mp4_audit.py."""

from __future__ import annotations

import contextlib
import io
import json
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


class CliAndCaptionTests(unittest.TestCase):
    def test_presets_target_build_demo_mp4(self) -> None:
        self.assertEqual(mod.DESKTOP_PRESET.direct_dir, Path("apps/bistre_app/build/demo_mp4/desktop"))
        self.assertEqual(mod.DESKTOP_PRESET.output_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-60fps.mp4"))
        self.assertEqual(mod.DESKTOP_PRESET.hero_png_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-desktop.png"))
        self.assertEqual(mod.MOBILE_PRESET.direct_dir, Path("apps/bistre_app/build/demo_mp4/mobile"))
        self.assertEqual(mod.MOBILE_PRESET.output_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile-60fps.mp4"))
        self.assertEqual(mod.MOBILE_PRESET.hero_png_path, Path("apps/bistre_app/build/demo_mp4/bistre-demo-mobile.png"))

    def test_cli_flags_desktop_mobile_audit_only(self) -> None:
        parsed_desktop = mod.parse_args(["--desktop", "--audit-only"])
        self.assertTrue(parsed_desktop.desktop)
        self.assertEqual(parsed_desktop.audit_only, mod.AUDIT_PRESET_SENTINEL)
        self.assertEqual(mod._selected_presets(parsed_desktop), [mod.DESKTOP_PRESET])

        parsed_mobile = mod.parse_args(["--mobile", "--audit-only"])
        self.assertTrue(parsed_mobile.mobile)
        self.assertEqual(mod._selected_presets(parsed_mobile), [mod.MOBILE_PRESET])

        parsed_explicit = mod.parse_args(["--audit-only", "custom.mp4"])
        self.assertEqual(parsed_explicit.audit_only, "custom.mp4")

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf), self.assertRaises(SystemExit) as ctx:
            mod.parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("--audit-only", buf.getvalue())

    def test_detect_fps_mode_support_caches_result(self) -> None:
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

    def test_validate_caption_manifest_monotonic_spans(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            manifest = Path(tmp) / "captions.json"
            manifest.write_text(
                json.dumps({
                    "total_frames": 300,
                    "mid_frame_index": 150,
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
                    "mid_frame_index": 300,
                    "captions": [
                        {"scene_id": "a", "text": "Bad", "start_frame": 0, "end_frame": 20},
                        {"scene_id": "b", "text": "Overlap", "start_frame": 15, "end_frame": 300},
                    ],
                }),
                encoding="utf-8",
            )
            violations = audit.validate_caption_manifest(manifest, expected_frame_count=300)
            self.assertTrue(any("mid_frame_index" in v for v in violations))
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

    def test_signalstats_flash_and_luminance_dip_audit(self) -> None:
        raw = "\n".join([
            "frame:0    pts:0       pts_time:0",
            "lavfi.signalstats.YMIN=28",
            "lavfi.signalstats.YAVG=236.5",
            "frame:1    pts:1       pts_time:0.0166667",
            "lavfi.signalstats.YMIN=0",
            "lavfi.signalstats.YAVG=4.2",
            "frame:2    pts:2       pts_time:0.0333333",
            "lavfi.signalstats.YMIN=28",
            "lavfi.signalstats.YAVG=236.1",
        ])
        parsed = audit.parse_signalstats_metadata(raw)
        self.assertEqual(parsed, [(0, 28.0, 236.5), (1, 0.0, 4.2), (2, 28.0, 236.1)])
        black_hits = audit.find_luminance_flash_violations(parsed)
        self.assertTrue(any("black flash" in v for v in black_hits))
        self.assertTrue(any("sudden luminance dip" in v for v in black_hits))

        # Sustained light -> dark theme switch and sustained scrim (>8 frames) pass cleanly.
        steady = (
            [(i, 30.0, 235.0) for i in range(12)]
            + [(12 + i, 20.0, 175.0) for i in range(14)]
            + [(26 + i, 24.0, 34.0) for i in range(12)]
        )
        self.assertEqual(audit.find_luminance_flash_violations(steady), [])

        # Short 2-frame transient luminance dip fails closed.
        dip = [(0, 30.0, 235.0), (1, 20.0, 120.0), (2, 20.0, 125.0), (3, 30.0, 234.0)]
        dip_hits = audit.find_luminance_flash_violations(dip)
        self.assertTrue(any("sudden luminance dip" in v for v in dip_hits))


@unittest.skipUnless(
    shutil.which("ffmpeg") and shutil.which("ffprobe"),
    "ffmpeg and ffprobe are required for end-to-end direct raw-RGBA audit test",
)
class EndToEndFfmpegTests(unittest.TestCase):
    def test_end_to_end_direct_rgba_pipe_audit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            direct_dir = root / "desktop"
            direct_dir.mkdir()
            w, h, total_frames = 64, 64, 80
            rgba_a, rgba_b = bytearray(), bytearray()
            for y in range(h):
                for x in range(w):
                    rgba_a.extend((32, 28, 24, 255) if ((x // 4 + y // 4) % 2 == 0) else (235, 224, 206, 255))
                    rgba_b.extend((32, 28, 24, 255) if (((x + 4) // 4 + y // 4) % 2 == 0) else (235, 224, 206, 255))

            raw_stream = bytes(rgba_a) * 30 + bytes(rgba_b) * 20 + bytes(rgba_a) * 30
            direct_mp4 = direct_dir / "bistre-demo-60fps.mp4"
            supports_fps = mod.detect_fps_mode_support("ffmpeg")
            cmd = [
                "ffmpeg", "-hide_banner", "-y",
                "-f", "rawvideo", "-pix_fmt", "rgba", "-s", f"{w}x{h}", "-r", "60", "-i", "pipe:0",
                "-c:v", "libx264", "-profile:v", "high", "-level:v", "4.2", "-pix_fmt", "yuv420p",
                "-vf", mod.FULL_RANGE_SCALE_VF,
                "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "pc",
                *mod.cfr_flags(supports_fps), "-r", "60",
                "-preset", "veryfast", "-crf", "1", "-maxrate", "25M", "-bufsize", "50M",
                "-movflags", "+faststart", str(direct_mp4),
            ]
            proc = subprocess.run(cmd, input=raw_stream, capture_output=True, check=False)
            self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", errors="replace"))

            _write_synthetic_png(direct_dir / "frame_first.png", blank=False, width=w, height=h, shift=0)
            _write_synthetic_png(direct_dir / "frame_mid.png", blank=False, width=w, height=h, shift=4)
            _write_synthetic_png(direct_dir / "frame_last.png", blank=False, width=w, height=h, shift=0)
            (direct_dir / "captions.json").write_text(
                json.dumps({
                    "preset": "desktop",
                    "total_frames": total_frames,
                    "mid_frame_index": 40,
                    "captions": [
                        {"scene_id": "welcome", "text": "Start local-first chats", "start_frame": 10, "end_frame": 60},
                    ],
                }),
                encoding="utf-8",
            )

            staged_mp4 = root / "bistre-demo-60fps.mp4"
            staged_hero = root / "bistre-demo-desktop.png"
            preset = mod.DemoPreset(
                name="desktop", direct_dir=direct_dir, output_path=staged_mp4,
                hero_png_path=staged_hero, exact_width=w, exact_height=h,
            )
            report = mod.audit_direct_preset(
                preset, keyframes_root=root / "keyframes", check_loop_wrap=True,
                max_loop_diff=audit.LOOP_WRAP_DIFF_MAX, ffmpeg_bin="ffmpeg", ffprobe_bin="ffprobe",
            )
            self.assertTrue(staged_mp4.is_file())
            self.assertTrue(staged_hero.is_file())
            self.assertLess(report["loop_wrap_diff_mean"], audit.LOOP_WRAP_DIFF_MAX)
            self.assertEqual(report["luminance_scan"]["frames"], total_frames)

            # Fail closed on a single-frame full-black flash inside the timeline.
            flash_mp4 = root / "flash.mp4"
            rgba_black = bytes((0, 0, 0, 255)) * (w * h)
            flash_stream = bytes(rgba_a) * 10 + rgba_black + bytes(rgba_a) * 10
            flash_cmd = [*cmd[:-1], str(flash_mp4)]
            flash_proc = subprocess.run(flash_cmd, input=flash_stream, capture_output=True, check=False)
            self.assertEqual(flash_proc.returncode, 0, flash_proc.stderr.decode("utf-8", errors="replace"))
            with self.assertRaises(mod.DemoMp4Error) as flash_ctx:
                mod.audit_mp4(flash_mp4, check_loop_wrap=False, ffmpeg_bin="ffmpeg", ffprobe_bin="ffprobe")
            self.assertIn("luminance flash audit failed", str(flash_ctx.exception))

            # Fail closed when captions.json total_frames disagrees with MP4 nb_frames.
            (direct_dir / "captions.json").write_text(
                json.dumps({
                    "total_frames": total_frames + 5,
                    "mid_frame_index": 40,
                    "captions": [
                        {"scene_id": "welcome", "text": "Start local-first chats", "start_frame": 10, "end_frame": 60},
                    ],
                }),
                encoding="utf-8",
            )
            with self.assertRaises(mod.DemoMp4Error) as ctx:
                mod.audit_direct_preset(
                    preset, keyframes_root=root / "keyframes_bad", check_loop_wrap=True,
                    max_loop_diff=audit.LOOP_WRAP_DIFF_MAX, ffmpeg_bin="ffmpeg", ffprobe_bin="ffprobe",
                )
            self.assertIn("total_frames", str(ctx.exception))


if __name__ == "__main__":
    unittest.main()
