#!/usr/bin/env python3
"""Preview or atomically update media-kit Android Gradle dependencies from a manifest.

Implements Section 7.2 & T09:
- Validates the entire manifest BEFORE modifying any file.
- Refuses missing targets, bad SHA-256, duplicate names, or partial failures.
- Supports --dry-run (default) showing exact diff preview table.
- Supports --apply writing atomically only for explicitly selected targets.
- Idempotent: re-running with the same manifest produces zero diff.
"""
from __future__ import annotations

import argparse
import difflib
import json
import pathlib
import re
import sys

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / "scripts" / "video"))
from write_video_manifest import validate_manifest  # noqa: E402

ANDROID_ENTRY_RE = re.compile(
    r'(\["url":\s*")([^"]+)("\s*,\s*"sha256":\s*")([0-9a-f]{64})("\s*,\s*"destination":\s*file\("\$buildDir/[^/]+/([^"]+)"\)\])'
)


def update_android_gradle(
    gradle_text: str,
    manifest: dict,
    selected_abis: set[str],
    require_verified: bool = False,
) -> tuple[str, list[dict]]:
    errs = validate_manifest(manifest)
    if errs:
        raise ValueError("Manifest invalid:\n" + "\n".join(f"  - {e}" for e in errs))

    by_filename: dict[str, dict] = {}
    for art in manifest["artifacts"]:
        if art["profile"] == "video" and art["platform"] == "android":
            if art["filename"] in by_filename:
                raise ValueError(f"Duplicate Android artifact filename: {art['filename']}")
            by_filename[art["filename"]] = art

    if not by_filename:
        raise ValueError("Manifest contains no video/android artifacts")

    # Verify every selected ABI exists in manifest before editing anything
    for abi in sorted(selected_abis):
        fn = f"default-{abi}.jar"
        if fn not in by_filename:
            raise ValueError(f"Selected ABI {abi} ({fn}) missing from manifest")
        art = by_filename[fn]
        if require_verified:
            cap = manifest.get("capabilities", {}).get(art["id"], {})
            pb_ok = cap.get("playback", {}).get("device_verified") is True
            tc_ok = cap.get("transcode", {}).get("device_verified") is True
            if not (pb_ok and tc_ok):
                raise ValueError(
                    f"Target {art['id']} lacks both playback and transcode device verification"
                )

    rows: list[dict] = []
    seen_files: set[str] = set()

    def repl(match: re.Match[str]) -> str:
        prefix, old_url, mid, old_sha, tail, filename = match.groups()
        seen_files.add(filename)
        abi = filename.removeprefix("default-").removesuffix(".jar")
        if abi not in selected_abis:
            rows.append(
                {
                    "target": f"android-{abi}",
                    "action": "keep",
                    "old_sha256": old_sha,
                    "new_sha256": old_sha,
                    "source": "unchanged",
                }
            )
            return match.group(0)
        art = by_filename[filename]
        action = "unchanged" if (old_url == art["url"] and old_sha == art["sha256"]) else "update"
        rows.append(
            {
                "target": f"android-{abi}",
                "action": action,
                "old_sha256": old_sha,
                "new_sha256": art["sha256"],
                "old_url": old_url,
                "new_url": art["url"],
                "source": art["source_release"],
            }
        )
        return f"{prefix}{art['url']}{mid}{art['sha256']}{tail}"

    new_text = ANDROID_ENTRY_RE.sub(repl, gradle_text)
    for abi in sorted(selected_abis):
        fn = f"default-{abi}.jar"
        if fn not in seen_files:
            raise ValueError(f"build.gradle has no entry for {fn}")
    return new_text, rows


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", required=True)
    ap.add_argument("--android-gradle", required=True)
    ap.add_argument("--select-abi", action="append", default=["arm64-v8a"])
    ap.add_argument("--require-verified", action="store_true")
    ap.add_argument("--apply", action="store_true")
    args = ap.parse_args()

    manifest = json.loads(pathlib.Path(args.manifest).read_text(encoding="utf-8"))
    gradle_path = pathlib.Path(args.android_gradle)
    old_text = gradle_path.read_text(encoding="utf-8")

    try:
        new_text, rows = update_android_gradle(
            old_text,
            manifest,
            set(args.select_abi),
            require_verified=args.require_verified,
        )
    except ValueError as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        return 1

    print("Target               Action     Old SHA (12)  New SHA (12)  Source")
    for r in rows:
        print(
            f"{r['target']:<20} {r['action']:<10} {r['old_sha256'][:12]}  "
            f"{r['new_sha256'][:12]}  {r['source']}"
        )

    diff = list(
        difflib.unified_diff(
            old_text.splitlines(True),
            new_text.splitlines(True),
            fromfile=str(gradle_path),
            tofile=str(gradle_path),
        )
    )
    if diff:
        print("\n".join(l.rstrip("\n") for l in diff))
    else:
        print("(no diff)")

    if args.apply and new_text != old_text:
        tmp = gradle_path.with_suffix(gradle_path.suffix + ".tmp")
        tmp.write_text(new_text, encoding="utf-8")
        tmp.replace(gradle_path)
        print(f"APPLIED: {gradle_path}")
    elif args.apply:
        print("NO-OP: already up to date")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
