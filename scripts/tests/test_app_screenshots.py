"""The screenshot manifest and the post-capture check of scripts/app_screenshots.sh (no simulator needed)."""
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib

SCRIPT = Path(__file__).resolve().parents[1] / "app_screenshots.sh"
BASH = shutil.which("bash")
# Real window sizes in pixels: iPad mini 744x1133 pt @2x, iPhone 17 402x874 pt @3x.
SIZES = {"ipad-mini": (1488, 2266), "iphone": (1206, 2622)}


def png(width, height):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(b"")) + chunk(b"IEND", b"")


def run(*args):
    env = dict(os.environ, PYTHON=sys.executable)
    env.pop("GITHUB_ACTIONS", None)
    return subprocess.run([BASH, str(SCRIPT), *args], capture_output=True, text=True, env=env, timeout=60)


def names(screenshot_set):
    result = run("--manifest", screenshot_set)
    assert result.returncode == 0, result.stdout + result.stderr
    return result.stdout.split()


def write_set(folder, screenshot_set):
    for name in names(screenshot_set):
        label = "ipad-mini" if name.startswith("ipad-mini-") else "iphone"
        short, long = SIZES[label]
        size = (long, short) if "-landscape" in name else (short, long)
        (folder / (name + ".png")).write_bytes(png(*size))


@unittest.skipUnless(BASH, "bash not available")
class ManifestTests(unittest.TestCase):
    def test_all_set_lists_every_device_and_page(self):
        shots = names("all")
        self.assertEqual(len(shots), len(set(shots)))
        self.assertEqual(len(shots), 61)
        self.assertEqual(sum(n.startswith("ipad-mini-") for n in shots), 39)
        self.assertEqual(sum(n.startswith("iphone-") for n in shots), 22)
        for expected in ("ipad-mini-portrait", "ipad-mini-landscape", "iphone-landscape", "iphone-portrait-leak-sample",
                         "ipad-mini-landscape-gif-dark", "iphone-portrait-settings-provider-xxxl"):
            self.assertIn(expected, shots)
        # The iPhone is checked in portrait only, apart from the home page.
        self.assertEqual([n for n in shots if n.startswith("iphone-landscape")], ["iphone-landscape"])

    def test_new_set_is_the_newest_pages_on_both_devices(self):
        new = names("new")
        self.assertEqual(len(new), 12)
        self.assertTrue(set(new) <= set(names("all")))
        self.assertIn("iphone-portrait-screenshot-region", new)
        self.assertIn("ipad-mini-landscape-settings-cards", new)

    def test_unknown_set_is_rejected(self):
        self.assertEqual(run("--manifest", "some").returncode, 2)
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(run("--verify", folder, "some").returncode, 2)


@unittest.skipUnless(BASH, "bash not available")
class VerifyTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.folder)

    def verify(self, screenshot_set="all"):
        return run("--verify", str(self.folder), screenshot_set)

    def test_complete_set_passes(self):
        write_set(self.folder, "all")
        result = self.verify()
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("all 61 expected screenshots present and valid", result.stdout)
        self.assertIn("problems=0 of 61", (self.folder / "verify.txt").read_text())

    def test_new_set_needs_only_its_pages(self):
        write_set(self.folder, "new")
        self.assertEqual(self.verify("new").returncode, 0)
        self.assertEqual(self.verify("all").returncode, 1)

    def test_empty_folder_lists_everything_missing(self):
        result = self.verify()
        self.assertEqual(result.returncode, 1)
        self.assertIn("61 of 61 expected screenshots missing or invalid", result.stdout)

    def test_missing_image_fails_and_is_named(self):
        write_set(self.folder, "all")
        (self.folder / "iphone-portrait-gif-dark.png").unlink()
        (self.folder / "iphone-portrait-gif-dark-raw.png").write_bytes(png(1206, 2622))
        result = self.verify()
        self.assertEqual(result.returncode, 1)
        self.assertIn("1 of 61 expected screenshots missing or invalid", result.stdout)
        self.assertIn("iphone-portrait-gif-dark: missing (only the raw simctl framebuffer", result.stdout)

    def test_wrong_orientation_fails(self):
        write_set(self.folder, "new")
        (self.folder / "ipad-mini-landscape-settings-cards.png").write_bytes(png(1488, 2266))
        result = self.verify("new")
        self.assertEqual(result.returncode, 1)
        self.assertIn("ipad-mini-landscape-settings-cards: expected landscape", result.stdout)

    def test_empty_truncated_tiny_and_odd_ratio_images_fail(self):
        write_set(self.folder, "new")
        cases = {
            "iphone-portrait-settings-translation": png(0, 0),
            "iphone-portrait-settings-provider": png(1206, 2622)[:-12],
            "iphone-portrait-settings-cards": png(100, 200),
            "ipad-mini-portrait-screenshot-region": png(1206, 2622),
        }
        for name, data in cases.items():
            (self.folder / (name + ".png")).write_bytes(data)
        (self.folder / "ipad-mini-portrait-settings-cards.png").write_bytes(b"")
        result = self.verify("new")
        self.assertEqual(result.returncode, 1)
        for name in list(cases) + ["ipad-mini-portrait-settings-cards"]:
            self.assertIn(name + ":", result.stdout)
        self.assertIn("5 of 12 expected screenshots", result.stdout)

    def test_missing_folder_fails(self):
        self.assertEqual(run("--verify", str(self.folder / "absent"), "all").returncode, 1)


if __name__ == "__main__":
    unittest.main()
