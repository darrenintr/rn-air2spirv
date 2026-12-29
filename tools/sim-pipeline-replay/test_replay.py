# SPDX-License-Identifier: LGPL-3.0-or-later
"""Host-only checks. No Vulkan device or compiler is opened."""
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import replay


class ReplayTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_environment_does_not_reuse_caches_or_mutate_parent(self):
        with patch.dict(os.environ, {"MESA_SHADER_CACHE_DISABLE": "true",
                                     "RADV_PERFTEST": "other", "VK_ICD_FILENAMES": "x"}):
            base = replay.environment(self.root / "base", "base")
            nir = replay.environment(self.root / "nir", "nir")
            self.assertNotIn("MESA_SHADER_CACHE_DISABLE", base)
            self.assertNotIn("VK_ICD_FILENAMES", nir)
            self.assertNotIn("RADV_PERFTEST", base)
            self.assertEqual(nir["RADV_PERFTEST"], "nircache")
            self.assertNotEqual(base["MESA_SHADER_CACHE_DIR"], nir["MESA_SHADER_CACHE_DIR"])
            self.assertEqual(os.environ["RADV_PERFTEST"], "other")

    def test_native_pair_required_even_with_extra_intermediate(self):
        cache = self.root / "cache"
        folder = cache / "aa"
        folder.mkdir(parents=True)
        refs = [self.root / name for name in ("first", "second")]
        for n, p in enumerate(refs):
            p.write_bytes(bytes([n]))
            (folder / p.name).write_bytes(p.read_bytes())
        (folder / "additional").write_bytes(b"x")
        self.assertEqual(len(replay.validate_cache(cache, refs)), 2)
        (folder / "first").write_bytes(b"z")
        with self.assertRaises(ValueError):
            replay.validate_cache(cache, refs)
        with self.assertRaises(ValueError):
            replay.validate_cache(cache, refs[1:] * 2)

    def test_rejects_ambiguous_deps_in_both_layouts(self):
        for name in ("deps", "build"):
            deps = self.root / name
            dest = deps if name == "deps" else deps / "crate" / "hash" / "out"
            dest.mkdir(parents=True)
            for lib in ("ash", "libloading", "metal2vulkan", "metal2vulkan_runtime", "libc"):
                (dest / f"lib{lib}-one.rlib").touch()
            self.assertEqual(replay.compile_command(deps, self.root / "bin").count("--extern"), 5)
            (dest / "libash-extra.rlib").touch()
            with self.assertRaises(ValueError):
                replay.compile_command(deps, self.root / "bin")


if __name__ == "__main__":
    unittest.main()
