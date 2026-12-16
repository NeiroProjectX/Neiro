#!/usr/bin/env python3
"""Generate an AltStore / SideStore / Feather compatible source JSON from GitHub Releases."""

from __future__ import annotations

import argparse
import copy
import datetime as dt
import json
import re
from pathlib import Path
from typing import Any

_BOILERPLATE_HEADING_RE = re.compile(r"(?m)^###\s+(?:安装与许可|构建与校验信息)\b.*$")
_TAG_VERSION_RE = re.compile(r"^v([0-9]+(?:\.[0-9]+){0,2}(?:-[A-Za-z0-9.]+)?)(?:-([1-9][0-9]*))?$")


def clean_release_notes(raw: str | None) -> str:
    """Strip automated CI installation/checksum footers from release descriptions."""
    if not raw:
        return ""
    text = raw.replace("\r\n", "\n")
    match = _BOILERPLATE_HEADING_RE.search(text)
    if match:
        text = text[: match.start()]
    return text.strip()


def parse_tag_version(tag: str) -> tuple[str, str] | None:
    """Extract (marketing_version, build_number) from tags like v0.8.9 or v0.8.9-2."""
    match = _TAG_VERSION_RE.fullmatch(tag.strip())
    if not match:
        return None
    version = match.group(1)
    build = match.group(2) or "1"
    return version, build


def build_version_entry(
    *,
    version: str,
    build_version: str,
    date_iso: str,
    size: int,
    download_url: str,
    localized_description: str,
    sha256: str = "",
    min_os_version: str = "17.0",
) -> dict[str, Any]:
    entry: dict[str, Any] = {
        "version": version,
        "buildVersion": str(build_version),
        "date": date_iso,
        "size": int(size),
        "downloadURL": download_url,
        "localizedDescription": localized_description,
        "minOSVersion": min_os_version,
    }
    if sha256:
        entry["sha256"] = sha256.lower()
    return entry


def entries_from_releases(releases: list[dict[str, Any]], repo_slug: str) -> list[dict[str, Any]]:
    """Build version entries from existing published GitHub Releases."""
    items: list[dict[str, Any]] = []
    for rel in releases:
        if rel.get("draft"):
            continue
        tag = (rel.get("tag_name") or "").strip()
        parsed = parse_tag_version(tag)
        if not parsed:
            continue
        version, build_number = parsed
        expected_names = {f"Neiro-v{version}-{build_number}.ipa", f"Neiro-{tag}.ipa"}
        ipa_asset = next(
            (
                asset
                for asset in rel.get("assets", [])
                if asset.get("name") in expected_names
                and asset.get("state") == "uploaded"
                and (asset.get("size") or 0) > 0
            ),
            None,
        )
        if not ipa_asset:
            continue

        published_at = (rel.get("published_at") or rel.get("created_at") or "")[:10]
        if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", published_at):
            published_at = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")

        download_url = (
            ipa_asset.get("browser_download_url")
            or f"https://github.com/{repo_slug}/releases/download/{tag}/{ipa_asset['name']}"
        )
        items.append(
            build_version_entry(
                version=version,
                build_version=build_number,
                date_iso=published_at,
                size=int(ipa_asset["size"]),
                download_url=download_url,
                localized_description=clean_release_notes(rel.get("body")),
            )
        )
    return items


def generate_source(
    *,
    template: dict[str, Any],
    repo_slug: str,
    current_entry: dict[str, Any] | None = None,
    historical_releases: list[dict[str, Any]] | None = None,
    max_versions: int = 30,
) -> dict[str, Any]:
    doc = copy.deepcopy(template)
    doc["website"] = f"https://github.com/{repo_slug}"
    doc["sourceURL"] = f"https://github.com/{repo_slug}/releases/latest/download/altstore-source.json"
    doc["iconURL"] = (
        f"https://raw.githubusercontent.com/{repo_slug}/main/"
        "NeiroApp/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon-Default.png"
    )

    apps = doc.setdefault("apps", [])
    if not apps:
        raise ValueError("altstore-source template missing 'apps' entry")
    app = apps[0]
    app["iconURL"] = doc["iconURL"]

    merged: list[dict[str, Any]] = []
    seen_keys: set[tuple[str, str]] = set()

    def append_unique(entry: dict[str, Any]) -> None:
        key = (str(entry.get("version", "")), str(entry.get("buildVersion", "")))
        if key in seen_keys:
            return
        seen_keys.add(key)
        merged.append(entry)

    if current_entry is not None:
        append_unique(current_entry)

    for entry in entries_from_releases(historical_releases or [], repo_slug):
        append_unique(entry)

    for existing in app.get("versions", []):
        append_unique(existing)

    app["versions"] = merged[:max_versions]
    return doc


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--template", default="altstore-source.json")
    parser.add_argument("--output", required=True)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build-version", required=True)
    parser.add_argument("--ipa-name", required=True)
    parser.add_argument("--ipa-size", type=int, required=True)
    parser.add_argument("--sha256", default="")
    parser.add_argument("--date", default="")
    parser.add_argument("--notes-file", default="")
    parser.add_argument("--releases-json", default="")
    args = parser.parse_args()

    template_data = json.loads(Path(args.template).read_text(encoding="utf-8"))

    notes = ""
    if args.notes_file and Path(args.notes_file).is_file():
        notes = clean_release_notes(Path(args.notes_file).read_text(encoding="utf-8"))

    date_iso = args.date.strip() or dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
    download_url = f"https://github.com/{args.repo}/releases/download/{args.tag}/{args.ipa_name}"
    current = build_version_entry(
        version=args.version,
        build_version=args.build_version,
        date_iso=date_iso,
        size=args.ipa_size,
        download_url=download_url,
        localized_description=notes,
        sha256=args.sha256,
    )

    historical: list[dict[str, Any]] = []
    if args.releases_json and Path(args.releases_json).is_file():
        loaded = json.loads(Path(args.releases_json).read_text(encoding="utf-8"))
        if isinstance(loaded, list):
            historical = loaded

    updated = generate_source(
        template=template_data,
        repo_slug=args.repo,
        current_entry=current,
        historical_releases=historical,
    )
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(updated, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
