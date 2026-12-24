#!/usr/bin/env python3
"""Write and validate a unified Golive Video libmpv candidate/release manifest.

Schema covers Section 7.1 of golive-libmpv-video-plan.md:
- Identity: schema_version, release_id, fork_commit, upstream_commit, run_id
- Build inputs: per-target mpv/ffmpeg/sdk/compiler/config/patch digest
- Artifacts: profile, platform, abi, filename, format, size, sha256, layout, source_release
- Capabilities: playback, transcode, stream_record separately (never auto-claimed!)
- Release materials: license, notices, patch list, reports, known_limits, rollback_target
"""
from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import sys
from typing import Any

REQUIRED_TOP = {
    "schema_version",
    "release_id",
    "upstream_commit",
    "fork_commit",
    "artifacts",
    "capabilities",
    "rollback",
}
REQUIRED_ARTIFACT_KEYS = {
    "id",
    "profile",
    "platform",
    "abi",
    "filename",
    "size",
    "sha256",
    "url",
    "source_release",
    "rebuilt_this_run",
}


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def validate_manifest(manifest: dict[str, Any]) -> list[str]:
    errors: list[str] = []
    if manifest.get("schema_version") != 1:
        errors.append(f"Unsupported schema_version: {manifest.get('schema_version')!r}")
    missing_top = REQUIRED_TOP - set(manifest.keys())
    if missing_top:
        errors.append(f"Missing top-level fields: {sorted(missing_top)}")

    artifacts = manifest.get("artifacts")
    if not isinstance(artifacts, list) or not artifacts:
        errors.append("artifacts must be a non-empty list")
        return errors

    seen_ids: set[str] = set()
    seen_targets: set[tuple[str, str, str]] = set()
    for i, art in enumerate(artifacts):
        if not isinstance(art, dict):
            errors.append(f"artifacts[{i}] is not an object")
            continue
        miss = REQUIRED_ARTIFACT_KEYS - set(art.keys())
        if miss:
            errors.append(f"artifacts[{i}] missing keys: {sorted(miss)}")
            continue
        aid = art["id"]
        if aid in seen_ids:
            errors.append(f"Duplicate artifact id: {aid}")
        seen_ids.add(aid)

        tkey = (art["profile"], art["platform"], art["abi"])
        if tkey in seen_targets:
            errors.append(f"Duplicate target tuple (profile, platform, abi): {tkey}")
        seen_targets.add(tkey)

        sha = art["sha256"]
        if not (isinstance(sha, str) and len(sha) == 64 and all(c in "0123456789abcdef" for c in sha)):
            errors.append(f"Invalid sha256 for {aid}: {sha!r}")
        if not isinstance(art["size"], int) or art["size"] <= 0:
            errors.append(f"Invalid size for {aid}: {art['size']!r}")
        if art.get("rebuilt_this_run") and art.get("claimed_from_new_source"):
            if art.get("baseline_sha256") and art["sha256"] == art["baseline_sha256"]:
                errors.append(
                    f"Artifact {aid} claims rebuilt from new source but has identical SHA-256 to baseline"
                )
        if art["profile"] not in ("audio", "video"):
            errors.append(f"Invalid profile for {aid}: {art['profile']!r}")

    # Cross-check capabilities against artifacts
    caps = manifest.get("capabilities", {})
    for target_id, cap in caps.items():
        if target_id not in seen_ids:
            errors.append(f"capabilities references unknown artifact id: {target_id}")
            continue
        art = next(a for a in artifacts if a["id"] == target_id)
        for kind in ("transcode", "playback", "stream_record"):
            entry = cap.get(kind, {})
            if entry.get("device_verified") is True:
                ev_sha = entry.get("verified_artifact_sha256")
                if ev_sha != art["sha256"]:
                    errors.append(
                        f"Capability {target_id}.{kind} marked device_verified=true "
                        f"with mismatched sha256 ({ev_sha} != {art['sha256']})"
                    )
    return errors


def build_manifest(args: argparse.Namespace) -> dict[str, Any]:
    baseline = json.loads(pathlib.Path(args.baseline).read_text(encoding="utf-8-sig"))
    rec = json.loads(pathlib.Path(args.android_arm64_record).read_text(encoding="utf-8-sig"))
    jar_path = pathlib.Path(args.android_arm64_jar)
    if not jar_path.is_file():
        raise SystemExit(f"Missing candidate jar: {jar_path}")
    actual_sha = sha256_file(jar_path)
    actual_size = jar_path.stat().st_size
    if actual_sha != rec["artifacts"]["jar"]["sha256"]:
        raise SystemExit(
            f"Candidate jar SHA-256 mismatch vs record: {actual_sha} != {rec['artifacts']['jar']['sha256']}"
        )

    base_arm64 = next(j for j in baseline["android_baseline"]["jars"] if j["name"] == "default-arm64-v8a.jar")
    artifacts: list[dict[str, Any]] = [
        {
            "id": "video-android-arm64-v8a",
            "profile": "video",
            "platform": "android",
            "abi": "arm64-v8a",
            "filename": "default-arm64-v8a.jar",
            "format": "jar",
            "layout": ["lib/arm64-v8a/libmpv.so", "lib/arm64-v8a/libmediakitandroidhelper.so"],
            "size": actual_size,
            "sha256": actual_sha,
            "url": args.android_arm64_url,
            "source_release": f"{rec['release']}-{rec['variant']}",
            "baseline_release": baseline["android_baseline"]["release_tag"],
            "baseline_sha256": base_arm64["sha256"],
            "rebuilt_this_run": True,
            "claimed_from_new_source": True,
            "license": rec["license"],
            "versions": rec["versions"],
            "libmpv_build_id": rec.get("libmpv_build_id"),
        }
    ]
    # Preserve the other 3 Android ABIs honestly as reused baseline packages
    base_url_prefix = (
        f"https://github.com/{baseline['android_baseline']['repo']}/releases/download/"
        f"{baseline['android_baseline']['release_tag']}"
    )
    for j in baseline["android_baseline"]["jars"]:
        if j["name"] == "default-arm64-v8a.jar":
            continue
        abi = j["name"].removeprefix("default-").removesuffix(".jar")
        artifacts.append(
            {
                "id": f"video-android-{abi}",
                "profile": "video",
                "platform": "android",
                "abi": abi,
                "filename": j["name"],
                "format": "jar",
                "layout": [f"lib/{abi}/libmpv.so", f"lib/{abi}/libmediakitandroidhelper.so"],
                "size": j["size"],
                "sha256": j["sha256"],
                "url": f"{base_url_prefix}/{j['name']}",
                "source_release": f"{baseline['android_baseline']['release_tag']} (reused baseline)",
                "baseline_release": baseline["android_baseline"]["release_tag"],
                "baseline_sha256": j["sha256"],
                "rebuilt_this_run": False,
                "license": "LGPL-3.0-or-later (baseline)",
            }
        )

    evidence = {}
    if args.evidence and pathlib.Path(args.evidence).is_file():
        evidence = json.loads(pathlib.Path(args.evidence).read_text(encoding="utf-8"))

    capabilities = {
        "video-android-arm64-v8a": evidence.get(
            "video-android-arm64-v8a",
            {
                "playback": {"compiled": True, "device_verified": False, "status": "unverified"},
                "transcode": {
                    "compiled": rec["capabilities_compiled"]["has_h264_sw_encoder"]
                    and rec["capabilities_compiled"]["has_aac_encoder"]
                    and rec["capabilities_compiled"]["has_mp4_muxer"],
                    "encoder_video": "libx264 (sw)" if rec["flags"]["x264"] else None,
                    "encoder_audio": "aac (native)",
                    "container": "mp4",
                    "device_verified": False,
                    "status": "unverified",
                },
                "stream_record": {
                    "compiled": rec["capabilities_compiled"]["has_flv_muxer"]
                    and rec["capabilities_compiled"]["has_mkv_muxer"]
                    and rec["capabilities_compiled"]["has_mpegts_muxer"],
                    "muxers": rec["capabilities_compiled"]["muxers"],
                    "device_verified": False,
                    "status": "unverified",
                },
            },
        )
    }

    manifest = {
        "schema_version": 1,
        "release_id": args.release_id,
        "upstream_repo": baseline["libmpv_scripts_upstream"],
        "upstream_commit": baseline["libmpv_scripts_commit"],
        "fork_commit": rec["source_commit"],
        "run_id": args.run_id or None,
        "artifacts": artifacts,
        "capabilities": capabilities,
        "rollback": {
            "media_kit_ref": baseline["media_kit_ref"],
            "android_baseline_tag": baseline["android_baseline"]["release_tag"],
            "android_baseline_provenance_note": baseline["android_baseline"]["provenance_note"],
            "android_baseline_jars": baseline["android_baseline"]["jars"],
        },
        "known_limits": [
            "Only Android arm64-v8a is rebuilt in pilot round; other ABIs and desktop/Apple platforms reuse baseline.",
            "Device verification covers only the explicitly tested device/OS/codecs recorded in capabilities.",
        ],
    }
    errs = validate_manifest(manifest)
    if errs:
        raise SystemExit("Manifest validation failed:\n" + "\n".join(f"  - {e}" for e in errs))
    return manifest


def main() -> int:
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)

    bw = sub.add_parser("write")
    bw.add_argument("--baseline", required=True)
    bw.add_argument("--android-arm64-record", required=True)
    bw.add_argument("--android-arm64-jar", required=True)
    bw.add_argument("--android-arm64-url", required=True)
    bw.add_argument("--release-id", required=True)
    bw.add_argument("--run-id", default="")
    bw.add_argument("--evidence", default="")
    bw.add_argument("--out", required=True)

    bv = sub.add_parser("validate")
    bv.add_argument("manifest")

    args = ap.parse_args()
    if args.cmd == "write":
        m = build_manifest(args)
        out = pathlib.Path(args.out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(m, indent=2, sort_keys=False) + "\n", encoding="utf-8")
        print(f"Wrote validated manifest: {out} ({len(m['artifacts'])} artifacts)")
        return 0
    if args.cmd == "validate":
        m = json.loads(pathlib.Path(args.manifest).read_text(encoding="utf-8"))
        errs = validate_manifest(m)
        if errs:
            for e in errs:
                print(f"ERROR: {e}", file=sys.stderr)
            return 1
        print(f"VALID: {args.manifest} ({len(m['artifacts'])} artifacts)")
        return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
