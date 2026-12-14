#!/usr/bin/env python3
"""Assemble the public source release from the current files, without Git history."""

import hashlib
import os
import plistlib
import re
from pathlib import Path
import tempfile
from zipfile import ZipFile, ZipInfo, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
# Include only the shipping icon, source, tests and public developer tools. Never
# recursively copy a checkout, benchmark cache, signing directory or local projects.
PUBLIC = """
.github/workflows/macos.yml
.github/ISSUE_TEMPLATE/bug.yml
.gitignore
CHANGELOG.md
CONTRIBUTING.md
LICENSE
NOTICE
Package.swift
Package.resolved
README.md
SECURITY.md
docs/color.md
docs/images/color-dark.png
docs/images/color-light.png
Resources/Info.plist
Design/AppIcon/final/Kinema.icon/icon.json
Design/AppIcon/final/Kinema.icon/Assets/cinema-camera.png
Benchmarks/README.md
Benchmarks/budgets.json
scripts/bench.sh
scripts/bench-report.py
scripts/bundle.sh
scripts/release.sh
scripts/verify-release.sh
scripts/source-release.py
""".split()


def sources():
    for folder in ("Sources", "Tests"):
        paths = sorted((ROOT / folder).rglob("*.swift"))
        if not paths:
            raise SystemExit(f"Missing {folder}")
        for path in paths:
            yield path.relative_to(ROOT).as_posix()


def main():
    with (ROOT / "Resources/Info.plist").open("rb") as stream:
        version = plistlib.load(stream)["CFBundleShortVersionString"]
    if not all(part.isdecimal() for part in version.split(".")):
        raise SystemExit("Invalid bundle version")
    name = f"Kinema-{version}"
    output = ROOT / "build" / f"{name}-source.zip"
    output.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as work:
        staged = Path(work) / output.name
        with ZipFile(staged, "w") as archive:
            for relative in sorted(PUBLIC + list(sources())):
                path = ROOT / relative
                if path.resolve() != path or not path.is_file():
                    raise SystemExit(f"Missing or symlinked source: {relative}")
                entry = ZipInfo(f"{name}/{relative}")
                entry.create_system = 3
                entry.external_attr = (0o100755 if os.access(path, os.X_OK) else 0o100644) << 16
                data = path.read_bytes()
                if path.suffix != ".png" and re.search(
                    rb"/Users/[a-zA-Z0-9_.-]+/|-----BEGIN [A-Z ]*PRIVATE KEY-----", data
                ):
                    raise SystemExit(f"Review private data in {relative}")
                archive.writestr(entry, data, compress_type=ZIP_DEFLATED)
        with ZipFile(staged) as archive:
            if archive.testzip():
                raise SystemExit("Source archive failed verification")
        digest = hashlib.sha256(staged.read_bytes()).hexdigest()
        checksum = staged.with_suffix(".zip.sha256")
        checksum.write_text(f"{digest}  {output.name}\n", encoding="ascii")
        staged.replace(output)
        checksum.replace(output.parent / checksum.name)
    print(f"Built {output.relative_to(ROOT)}")


if __name__ == "__main__":
    main()
