import argparse
import json
import posixpath
import subprocess
import sys
import urllib.parse
from typing import Any

PROTECTED_ASSET_NAMES = frozenset({"source.json", "icon.png"})


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Prune obsolete .ipa assets from a GitHub Release that are no longer "
            "referenced by a SideStore / AltStore source.json."
        )
    )
    parser.add_argument(
        "--source",
        default="ios/build/source.json",
        help="Path to the generated SideStore source.json (default: ios/build/source.json).",
    )
    parser.add_argument(
        "--tag",
        default="latest",
        help="GitHub Release tag to prune assets from (default: latest).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print assets that would be deleted without invoking gh release delete-asset.",
    )
    return parser.parse_args(argv)


def extract_asset_names_from_url(url: Any) -> set[str]:
    if not isinstance(url, str):
        return set()
    cleaned = url.strip()
    if not cleaned:
        return set()
    path = urllib.parse.urlsplit(cleaned).path
    raw_name = posixpath.basename(path)
    if not raw_name:
        return set()
    names = {raw_name}
    unquoted = urllib.parse.unquote(raw_name)
    if unquoted:
        names.add(unquoted)
    return names


def collect_keep_names(source: dict[str, Any]) -> set[str]:
    keep_names = set(PROTECTED_ASSET_NAMES)
    apps = source.get("apps", [])
    if not isinstance(apps, list):
        return keep_names

    for app in apps:
        if not isinstance(app, dict):
            continue
        keep_names.update(extract_asset_names_from_url(app.get("downloadURL")))
        versions = app.get("versions", [])
        if not isinstance(versions, list):
            continue
        for version in versions:
            if not isinstance(version, dict):
                continue
            keep_names.update(extract_asset_names_from_url(version.get("downloadURL")))
    return keep_names


def load_source(path: str) -> dict[str, Any]:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError(f"Expected JSON object in {path}, got {type(data).__name__}")
    return data


def fetch_release_asset_names(tag: str) -> list[str]:
    output = subprocess.check_output(
        ["gh", "release", "view", tag, "--json", "assets"],
        text=True,
    )
    rel = json.loads(output)
    assets = rel.get("assets", [])
    if not isinstance(assets, list):
        return []
    names: list[str] = []
    for asset in assets:
        if isinstance(asset, dict):
            name = asset.get("name")
            if isinstance(name, str) and name:
                names.append(name)
    return names


def find_obsolete_ipa_assets(
    asset_names: list[str],
    keep_names: set[str],
) -> list[str]:
    return [
        name
        for name in asset_names
        if name.endswith(".ipa") and name not in keep_names
    ]


def delete_release_asset(tag: str, asset_name: str) -> bool:
    result = subprocess.run(
        ["gh", "release", "delete-asset", tag, asset_name, "--yes"],
        check=False,
    )
    if result.returncode != 0:
        print(
            f"Warning: failed to delete asset '{asset_name}' from release '{tag}' "
            f"(exit code {result.returncode})",
            file=sys.stderr,
        )
        return False
    return True


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    source = load_source(args.source)
    keep_names = collect_keep_names(source)
    keep_ipa_names = sorted(name for name in keep_names if name.endswith(".ipa"))

    if not keep_ipa_names:
        print(
            f"Warning: no .ipa downloadURL entries found in {args.source}; "
            f"skipping pruning for release '{args.tag}' to avoid deleting all IPAs.",
            file=sys.stderr,
        )
        return 0

    asset_names = fetch_release_asset_names(args.tag)
    obsolete = find_obsolete_ipa_assets(asset_names, keep_names)

    if not obsolete:
        print(
            f"No obsolete .ipa assets to prune for release '{args.tag}' "
            f"(keeping {len(keep_ipa_names)} referenced IPA(s))."
        )
        return 0

    deleted = 0
    for name in obsolete:
        if args.dry_run:
            print(f"[dry-run] Would delete obsolete release asset: {name}")
            continue
        print(f"Deleting obsolete release asset: {name}")
        if delete_release_asset(args.tag, name):
            deleted += 1

    if not args.dry_run:
        print(
            f"Pruned {deleted}/{len(obsolete)} obsolete .ipa asset(s) from release "
            f"'{args.tag}' (kept {len(keep_ipa_names)} referenced IPA(s))."
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
