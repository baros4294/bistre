"""Unit tests verifying subsetted Inter and JetBrains Mono font assets."""

from __future__ import annotations

import unittest
from pathlib import Path

from subset_fonts import FONTS_DIR, sha256_file


class SubsetFontsTest(unittest.TestCase):
    def test_sha256sums_match_bundled_fonts(self) -> None:
        sums_path = FONTS_DIR / "sha256sums.txt"
        self.assertTrue(sums_path.is_file(), "sha256sums.txt must exist")
        entries = [
            line.strip().split()
            for line in sums_path.read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        self.assertGreaterEqual(len(entries), 6)
        for expected_hash, filename in entries:
            font_path = FONTS_DIR / filename
            self.assertTrue(font_path.is_file(), f"missing font {filename}")
            self.assertEqual(sha256_file(font_path), expected_hash, filename)

    def test_subsetted_font_size_budgets(self) -> None:
        self.assertLessEqual(
            (FONTS_DIR / "inter-variable.ttf").stat().st_size,
            100 * 1024,
            "inter-variable.ttf should stay subsetted below 100 KiB",
        )
        self.assertLessEqual(
            (FONTS_DIR / "newsreader-variable.ttf").stat().st_size,
            300 * 1024,
            "newsreader-variable.ttf should stay subsetted below 300 KiB",
        )
        for name in ("jetbrains-mono-regular.ttf", "jetbrains-mono-medium.ttf"):
            self.assertLessEqual(
                (FONTS_DIR / name).stat().st_size,
                80 * 1024,
                f"{name} should stay subsetted below 80 KiB",
            )


if __name__ == "__main__":
    unittest.main()
