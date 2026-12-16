#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify an updates.json entry against a GitHub Release API response.

This guards the release/Pages boundary: an updates.json must never point at an
asset from a different build or at an unpublished release.  The GitHub Release
API exposes a SHA-256 digest for uploaded assets; when a legacy asset has no
digest, only the size can be compared and a warning is printed.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--updates", required=True, help="updates.json path")
    parser.add_argument("--release", required=True, help="Release API JSON path")
    parser.add_argument("--tag", help="Expected release tag (optional)")
    args = parser.parse_args()

    updates = json.loads(Path(args.updates).read_text(encoding="utf-8"))
    release = json.loads(Path(args.release).read_text(encoding="utf-8"))

    errors: list[str] = []
    if release.get("draft") is not False:
        errors.append("release is not published (draft/unknown)")
    if args.tag and release.get("tag_name") != args.tag:
        errors.append(
            f"release tag_name={release.get('tag_name')!r}, expected {args.tag!r}"
        )
    if not isinstance(updates, list) or not updates:
        errors.append("updates.json is not a non-empty array")
        updates = []

    assets = {a.get("name"): a for a in release.get("assets", [])}
    for index, update in enumerate(updates):
        if args.tag and update.get("version") != args.tag:
            errors.append(
                f"updates[{index}].version={update.get('version')!r}, "
                f"expected {args.tag!r}"
            )
        files = update.get("files") or []
        if not files:
            errors.append(f"updates[{index}] has no files")
        for file_entry in files:
            name = file_entry.get("filename")
            asset = assets.get(name)
            if asset is None:
                errors.append(f"release has no asset named {name!r}")
                continue

            expected_size = file_entry.get("size")
            actual_size = asset.get("size")
            if expected_size != actual_size:
                errors.append(
                    f"{name}: size in updates.json={expected_size}, "
                    f"release={actual_size}"
                )

            expected_sha = (file_entry.get("sha256") or "").lower()
            digest = (asset.get("digest") or "").lower()
            if digest.startswith("sha256:"):
                if digest.removeprefix("sha256:") != expected_sha:
                    errors.append(
                        f"{name}: sha256 in updates.json differs from release digest"
                    )
            elif expected_sha:
                print(
                    f"WARN: {name}: release asset has no sha256 digest; "
                    "only size was compared",
                    file=sys.stderr,
                )
            else:
                errors.append(f"{name}: updates.json has no sha256")

    if errors:
        for error in errors:
            print(f"ERROR: {error}", file=sys.stderr)
        sys.exit(1)
    print(
        f"OK: {len(updates)} update(s) match release "
        f"{release.get('tag_name')} assets"
    )


if __name__ == "__main__":
    main()
