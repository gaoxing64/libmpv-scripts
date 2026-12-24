#!/usr/bin/env python3
"""Collect third-party license texts into a deterministic licenses-<target>.zip."""
import argparse
import pathlib
import shutil
import sys
import zipfile


LICENSE_CANDIDATES = (
    "LICENSE", "LICENSE.txt", "LICENSE.TXT", "LICENSE.md", "LICENSE.GPL", "LICENSE.LGPL",
    "LICENCE", "LICENCE.txt", "LICENCE.TXT",
    "COPYING", "COPYING.txt", "COPYING.GPLv3", "COPYING.LGPLv3", "COPYING.LIB", "COPYING.LESSER",
    "Copyright", "COPYRIGHT", "NOTICE", "NOTICE.txt",
)


def find_tree(src: pathlib.Path, pattern: str) -> pathlib.Path | None:
    p = src / pattern
    if p.is_dir():
        return p
    matches = sorted(m for m in src.glob(pattern) if m.is_dir())
    return matches[-1] if matches else None


def read_license_files(tree: pathlib.Path, explicit: list[str] | None = None) -> list[tuple[str, str]]:
    found: list[tuple[str, str]] = []
    if explicit:
        for rel in explicit:
            fp = tree / rel
            if fp.is_file():
                found.append((rel, fp.read_bytes().decode("utf-8", errors="replace")))
        if found:
            return found
    for name in LICENSE_CANDIDATES:
        fp = tree / name
        if fp.is_file():
            found.append((name, fp.read_bytes().decode("utf-8", errors="replace")))
    if not found:
        for fp in sorted(tree.iterdir()):
            if fp.is_file() and any(k in fp.name.upper() for k in ("LICEN", "COPYING", "COPYRIGHT")):
                found.append((fp.name, fp.read_bytes().decode("utf-8", errors="replace")))
    return found


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True)
    ap.add_argument("--src", required=True)
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--zip", required=True)
    ap.add_argument("--target", required=True)
    ap.add_argument("--variant", required=True)
    ap.add_argument("--commit", required=True)
    ap.add_argument("--license", required=True)
    ap.add_argument("--lua-version", default="5.2.4")
    ap.add_argument("--component", action="append", default=[],
                    help="name|version|spdx|src_glob[|file1,file2]")
    ap.add_argument("--no-x264-check", action="store_true")
    args = ap.parse_args()

    root = pathlib.Path(args.root)
    src = pathlib.Path(args.src)
    out = pathlib.Path(args.out_dir)
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True, exist_ok=True)

    sections: list[tuple[str, str, str, list[tuple[str, str]]]] = []

    def add_section(name: str, ver: str, spdx: str, files: list[tuple[str, str]]) -> None:
        comp_dir = out / name
        comp_dir.mkdir(parents=True, exist_ok=True)
        for rel, text in files:
            dst = comp_dir / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            dst.write_text(text, encoding="utf-8")
        sections.append((name, ver, spdx, files))

    # Repository itself
    repo_files = read_license_files(root, ["LICENSE", "LICENSE.LGPL-2.1", "NOTICE"])
    if repo_files:
        add_section("libmpv-scripts", f"commit {args.commit}",
                    "BSD-3-Clause (with LGPL-2.1/MIT/MPL-2.0 files, see NOTICE)", repo_files)

    # Embedded Mozilla CA notice
    add_section("mozilla-ca", "embedded", "MPL-2.0",
                [("NOTICE.txt", "Embedded Mozilla CA bundle (MPL-2.0) from patches/ffmpeg/embed_cacert/cacert.pem.\n")])

    missing_required: list[str] = []
    for spec in args.component:
        parts = spec.split("|")
        name, ver, spdx, glob_pat = parts[0], parts[1], parts[2], parts[3]
        explicit = parts[4].split(",") if len(parts) > 4 and parts[4] else None

        if name == "lua":
            tree = find_tree(src, glob_pat)
            lua_h = (tree / "src/lua.h") if tree else None
            if lua_h and lua_h.is_file():
                raw = lua_h.read_text(encoding="utf-8", errors="replace")
                s_idx = raw.find("Copyright (C)")
                e_idx = raw.find("*/", s_idx if s_idx >= 0 else 0)
                notice = raw[s_idx:e_idx].strip() if s_idx >= 0 and e_idx > s_idx else "Lua MIT License"
                body = (
                    f"Lua {args.lua_version} (MIT License)\n\n{notice}\n\n"
                    "Permission is hereby granted, free of charge, to any person obtaining a copy of\n"
                    "this software and associated documentation files (the \"Software\"), to deal in\n"
                    "the Software without restriction, including without limitation the rights to\n"
                    "use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of\n"
                    "the Software, and to permit persons to whom the Software is furnished to do so.\n"
                )
                add_section(name, ver, spdx, [("LICENSE.txt", body)])
                continue
            missing_required.append(name)
            continue

        tree = find_tree(src, glob_pat)
        files = read_license_files(tree, explicit) if tree else []
        if not files:
            missing_required.append(f"{name} ({glob_pat})")
            continue
        add_section(name, ver, spdx, files)

    if missing_required:
        raise SystemExit(f"write_video_licenses: missing license files for: {', '.join(missing_required)}")

    if args.no_x264_check and any(n == "x264" for n, _, _, _ in sections):
        raise SystemExit("write_video_licenses: unexpected x264 section in LGPL nox264 build")

    summary_lines = [f"  {n:<26} {v:<42} {s}" for n, v, s, _ in sections]
    (out / "README.txt").write_text(
        f"libmpv Video ({args.variant}) for {args.target}: {args.license}\n"
        f"Source commit: {args.commit}\n\nComponents ({len(sections)}):\n"
        + "\n".join(summary_lines) + "\n",
        encoding="utf-8",
    )
    rule = "=" * 78
    parts_txt = [f"Third-Party Licenses — libmpv Video ({args.variant}) for {args.target}: {args.license}\n"]
    for n, v, s, files in sections:
        parts_txt.append(f"{rule}\n{n} ({v})\nLicense: {s}\n{rule}\n")
        for fn, body in files:
            parts_txt.append(f"--- {fn} ---\n\n{body.rstrip()}\n")
    (out / "THIRD_PARTY_LICENSES.txt").write_text("\n".join(parts_txt), encoding="utf-8")

    zip_path = pathlib.Path(args.zip)
    zip_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for fp in sorted(p for p in out.rglob("*") if p.is_file()):
            rel = fp.relative_to(out).as_posix()
            zi = zipfile.ZipInfo(rel, (2025, 1, 1, 0, 0, 0))
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = 0o644 << 16
            z.writestr(zi, fp.read_bytes())

    print(f"Wrote {zip_path} ({len(sections)} components, {zip_path.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
