"""Unit tests for tools/sync_brand_icons.py."""

from __future__ import annotations

import json
import struct
import tempfile
import unittest
import zlib
from pathlib import Path

import sync_brand_icons as sbi


def _minimal_png(width: int, height: int) -> bytes:
    def chunk(tag: bytes, payload: bytes) -> bytes:
        crc = zlib.crc32(tag + payload) & 0xFFFFFFFF
        return struct.pack(">I", len(payload)) + tag + payload + struct.pack(">I", crc)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\x78\x50\x28\xff" * width for _ in range(height))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", zlib.compress(raw, level=1))
        + chunk(b"IEND", b"")
    )


SAMPLE_SVG = """\
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">
  <defs>
    <linearGradient id="g1" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="512" y2="512">
      <stop offset="0%" stop-color="#FFE0B0" />
      <stop offset="100%" stop-color="#4A2B18" stop-opacity="0.5" />
    </linearGradient>
    <radialGradient id="g2" gradientUnits="userSpaceOnUse" cx="256" cy="256" r="40">
      <stop offset="0%" stop-color="#1E0D05" />
      <stop offset="100%" stop-color="#5B331D" />
    </radialGradient>
  </defs>
  <path fill="url(#g1)" stroke="#8C5D3B" stroke-width="4" stroke-linejoin="round" d="M10,10 H500 V500 Z" />
  <path fill="url(#g2)" d="M256,216 A40,40 0 1,0 256,296 Z" />
  <path fill="none" stroke="#F4CFA0" stroke-opacity="0.5" stroke-width="3" stroke-linecap="round" d="M100,100 L200,200" />
</svg>
"""


class SyncBrandIconsTest(unittest.TestCase):
    def test_svg_color_to_android_hex(self) -> None:
        self.assertEqual(sbi.svg_color_to_android("#fff"), "#FFFFFFFF")
        self.assertEqual(sbi.svg_color_to_android("#3a1d0d", "0.5"), "#803A1D0D")
        self.assertEqual(sbi.svg_color_to_android("none"), "#00000000")

    def test_android_fg_xml_gradients(self) -> None:
        xml = sbi.svg_to_android_foreground_xml(SAMPLE_SVG)
        self.assertIn('android:width="108dp"', xml)
        self.assertIn('android:scaleX="0.62"', xml)
        self.assertIn('android:type="linear"', xml)
        self.assertIn('android:type="radial"', xml)
        self.assertIn('android:color="#804A2B18"', xml)
        self.assertIn('android:strokeColor="#80F4CFA0"', xml)
        self.assertIn('android:strokeLineCap="round"', xml)
        self.assertIn('android:strokeLineJoin="round"', xml)

    def test_rejects_object_bbox_grad(self) -> None:
        bad_svg = """\
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">
  <defs>
    <linearGradient id="bad" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0%" stop-color="#FFFFFF" />
    </linearGradient>
  </defs>
  <path fill="url(#bad)" d="M0,0 H10 V10 Z" />
</svg>
"""
        with self.assertRaises(ValueError):
            sbi.svg_to_android_foreground_xml(bad_svg)

    def test_pack_png_ico_nine_sizes(self) -> None:
        frames = [(dim, _minimal_png(dim, dim)) for dim in sbi.ICO_SIZES]
        ico = sbi.pack_png_ico(frames)
        reserved, icon_type, count = struct.unpack_from("<HHH", ico, 0)
        self.assertEqual((reserved, icon_type, count), (0, 1, 9))
        widths = []
        for idx in range(count):
            w, h, _, _, planes, bpp, size, off = struct.unpack_from(
                "<BBBBHHII", ico, 6 + idx * 16
            )
            widths.append(w or 256)
            self.assertEqual((w, planes, bpp), (h, 1, 32))
            self.assertTrue(ico[off : off + size].startswith(b"\x89PNG"))
        self.assertEqual(tuple(widths), sbi.ICO_SIZES)

    def test_verify_manifest_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for rel in sbi.TRACKED_FILES:
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(rel.encode("utf-8"))
            manifest = sbi.compute_manifest(root)
            manifest_path = root / sbi.HASH_MANIFEST_REL
            manifest_path.parent.mkdir(parents=True, exist_ok=True)
            manifest_path.write_text(json.dumps(manifest), encoding="utf-8")
            self.assertEqual(sbi.verify_manifest(root), [])

            (root / sbi.SVG_REL).write_bytes(b"mutated")
            errors = sbi.verify_manifest(root)
            self.assertEqual(len(errors), 1)
            self.assertIn(sbi.SVG_REL, errors[0])


if __name__ == "__main__":
    unittest.main()
