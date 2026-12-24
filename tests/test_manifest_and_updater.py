#!/usr/bin/env python3
"""T09 tests for write_video_manifest.py and update_media_kit_deps.py."""
from __future__ import annotations

import copy
import json
import pathlib
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "video"))
sys.path.insert(0, str(ROOT / "packaging" / "media_kit"))

from update_media_kit_deps import update_android_gradle  # noqa: E402
from write_video_manifest import validate_manifest  # noqa: E402

SAMPLE_GRADLE = '''def filesToDownload = [
    ["url": "https://example.com/vnext/default-arm64-v8a.jar", "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "destination": file("$buildDir/vnext/default-arm64-v8a.jar")],
    ["url": "https://example.com/vnext/default-armeabi-v7a.jar", "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "destination": file("$buildDir/vnext/default-armeabi-v7a.jar")],
    ["url": "https://example.com/vnext/default-x86_64.jar", "sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc", "destination": file("$buildDir/vnext/default-x86_64.jar")],
    ["url": "https://example.com/vnext/default-x86.jar", "sha256": "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd", "destination": file("$buildDir/vnext/default-x86.jar")]
]
'''


def valid_manifest() -> dict:
    return {
        "schema_version": 1,
        "release_id": "golive-video-pilot-1",
        "upstream_commit": "feaed7fee51c86633ac7377b1cb1a7e723ef3f64",
        "fork_commit": "1111111111111111111111111111111111111111",
        "artifacts": [
            {
                "id": "video-android-arm64-v8a",
                "profile": "video",
                "platform": "android",
                "abi": "arm64-v8a",
                "filename": "default-arm64-v8a.jar",
                "size": 1000,
                "sha256": "1" * 64,
                "url": "https://example.com/cand/default-arm64-v8a.jar",
                "source_release": "r31-video",
                "baseline_release": "vnext",
                "baseline_sha256": "a" * 64,
                "rebuilt_this_run": True,
                "claimed_from_new_source": True,
            },
            {
                "id": "video-android-armeabi-v7a",
                "profile": "video",
                "platform": "android",
                "abi": "armeabi-v7a",
                "filename": "default-armeabi-v7a.jar",
                "size": 900,
                "sha256": "b" * 64,
                "url": "https://example.com/vnext/default-armeabi-v7a.jar",
                "source_release": "vnext (reused)",
                "rebuilt_this_run": False,
            },
        ],
        "capabilities": {
            "video-android-arm64-v8a": {
                "playback": {"device_verified": True, "verified_artifact_sha256": "1" * 64},
                "transcode": {"device_verified": True, "verified_artifact_sha256": "1" * 64},
            }
        },
        "rollback": {"android_baseline_tag": "vnext"},
    }


class TestManifestAndUpdater(unittest.TestCase):
    def test_valid_and_idempotent_update(self):
        m = valid_manifest()
        out1, rows1 = update_android_gradle(SAMPLE_GRADLE, m, {"arm64-v8a"}, require_verified=True)
        self.assertIn("1" * 64, out1)
        self.assertIn("b" * 64, out1)
        self.assertIn("c" * 64, out1)
        self.assertIn("d" * 64, out1)
        self.assertEqual([r["action"] for r in rows1], ["update", "keep", "keep", "keep"])

        # Idempotent second run produces identical output and no updates
        out2, rows2 = update_android_gradle(out1, m, {"arm64-v8a"}, require_verified=True)
        self.assertEqual(out1, out2)
        self.assertEqual([r["action"] for r in rows2], ["unchanged", "keep", "keep", "keep"])

    def test_missing_selected_abi_leaves_file_untouched(self):
        m = valid_manifest()
        with self.assertRaisesRegex(ValueError, "x86_64"):
            update_android_gradle(SAMPLE_GRADLE, m, {"arm64-v8a", "x86_64"})

    def test_bad_sha_rejected(self):
        m = valid_manifest()
        m["artifacts"][0]["sha256"] = "not-a-sha"
        self.assertTrue(any("Invalid sha256" in e for e in validate_manifest(m)))
        with self.assertRaises(ValueError):
            update_android_gradle(SAMPLE_GRADLE, m, {"arm64-v8a"})

    def test_duplicate_filename_rejected(self):
        m = valid_manifest()
        dup = copy.deepcopy(m["artifacts"][0])
        dup["id"] = "video-android-arm64-dup"
        dup["abi"] = "arm64-dup"
        m["artifacts"].append(dup)
        with self.assertRaisesRegex(ValueError, "Duplicate"):
            update_android_gradle(SAMPLE_GRADLE, m, {"arm64-v8a"})

    def test_reused_old_binary_claimed_new_rejected(self):
        m = valid_manifest()
        m["artifacts"][0]["sha256"] = "a" * 64
        m["capabilities"]["video-android-arm64-v8a"]["playback"]["verified_artifact_sha256"] = "a" * 64
        m["capabilities"]["video-android-arm64-v8a"]["transcode"]["verified_artifact_sha256"] = "a" * 64
        errs = validate_manifest(m)
        self.assertTrue(any("identical SHA-256 to baseline" in e for e in errs))

    def test_unverified_transcode_blocked_when_required(self):
        m = valid_manifest()
        m["capabilities"]["video-android-arm64-v8a"]["transcode"]["device_verified"] = False
        with self.assertRaisesRegex(ValueError, "lacks both playback and transcode"):
            update_android_gradle(SAMPLE_GRADLE, m, {"arm64-v8a"}, require_verified=True)

    def test_mismatched_verification_sha_rejected(self):
        m = valid_manifest()
        m["capabilities"]["video-android-arm64-v8a"]["transcode"]["verified_artifact_sha256"] = "9" * 64
        errs = validate_manifest(m)
        self.assertTrue(any("mismatched sha256" in e for e in errs))


if __name__ == "__main__":
    unittest.main(verbosity=2)
