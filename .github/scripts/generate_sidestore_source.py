import argparse
import datetime
import json
import os
import subprocess
import tempfile
import urllib.parse
from typing import Any


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate SideStore / AltStore source.json with rolling version history."
    )
    parser.add_argument(
        "--ipa",
        default=None,
        help="Path to the packaged unsigned .ipa file.",
    )
    parser.add_argument(
        "--ipa-filename",
        default=os.environ.get("IPA_FILENAME", "Relay-unsigned.ipa"),
        help="Asset filename used in the release download URL.",
    )
    parser.add_argument(
        "--previous-source",
        default=None,
        help="Optional path to previous source.json whose versions list will be preserved.",
    )
    parser.add_argument(
        "--max-versions",
        type=int,
        default=10,
        help="Maximum number of recent versions to retain in source.json (default: 10).",
    )
    parser.add_argument(
        "--output",
        default="ios/build/source.json",
        help="Output path for generated source.json.",
    )
    return parser.parse_args()


def load_previous_versions(path: str | None) -> list[dict[str, Any]]:
    if not path:
        return []
    if not os.path.isfile(path):
        raise FileNotFoundError(f"Previous source file not found: {path}")
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise ValueError(f"Invalid previous source JSON in {path}: top-level must be an object")
    apps = data.get("apps")
    if not isinstance(apps, list) or not apps or not isinstance(apps[0], dict):
        raise ValueError(f"Invalid previous source JSON in {path}: missing non-empty 'apps' list")
    versions = apps[0].get("versions")
    if not isinstance(versions, list):
        raise ValueError(f"Invalid previous source JSON in {path}: 'apps[0].versions' must be a list")
    parsed: list[dict[str, Any]] = []
    for idx, entry in enumerate(versions):
        if not isinstance(entry, dict) or not entry.get("version"):
            raise ValueError(f"Invalid version entry at index {idx} in {path}")
        parsed.append(entry)
    return parsed


def _parse_build_number(entry: dict[str, Any]) -> int | None:
    raw_build = entry.get("buildVersion")
    if raw_build is not None and str(raw_build).strip().isdigit():
        return int(str(raw_build).strip())
    raw_ver = str(entry.get("version", "")).strip()
    parts = raw_ver.split(".")
    if len(parts) == 3 and parts[2].isdigit():
        return int(parts[2])
    return None


def resolve_commit_message() -> str:
    try:
        return subprocess.check_output(
            ["git", "log", "-1", "--pretty=%s"], text=True
        ).strip()
    except Exception:
        return "Automated build"


def build_source_payload(
    *,
    ipa_size: int,
    run_num: str,
    short_sha: str,
    repo: str,
    server_url: str,
    ipa_filename: str,
    commit_msg: str,
    build_date: str,
    previous_versions: list[dict[str, Any]],
    max_versions: int,
) -> dict[str, Any]:
    run_num_str = str(run_num).strip()
    if not run_num_str.isdigit():
        raise ValueError(f"Invalid GITHUB_RUN_NUMBER: {run_num!r}")
    current_build = int(run_num_str)
    prev_builds = [b for b in (_parse_build_number(v) for v in previous_versions) if b is not None]
    if prev_builds:
        max_prev_build = max(prev_builds)
        if current_build < max_prev_build:
            raise ValueError(
                f"Refusing to downgrade SideStore source from build {max_prev_build} to {current_build}"
            )

    version = f"1.0.{run_num_str}"
    clean_server = server_url.rstrip("/")
    base = f"{clean_server}/{repo}/releases/download/latest"
    quoted_ipa_filename = urllib.parse.quote(ipa_filename, safe="")
    ipa_url = f"{base}/{quoted_ipa_filename}"
    icon_url = f"{base}/icon.png"
    desc = f"{commit_msg} ({short_sha})"

    current_entry: dict[str, Any] = {
        "version": version,
        "buildVersion": run_num_str,
        "date": build_date,
        "localizedDescription": desc,
        "downloadURL": ipa_url,
        "size": ipa_size,
        "minOSVersion": "26.0",
    }

    retained: list[dict[str, Any]] = [current_entry]
    seen_keys = {(version, run_num_str)}
    limit = max(1, max_versions)
    for prev in previous_versions:
        key = (str(prev.get("version", "")), str(prev.get("buildVersion", "")))
        if key in seen_keys:
            continue
        seen_keys.add(key)
        entry = dict(prev)
        entry.setdefault("minOSVersion", "26.0")
        retained.append(entry)
        if len(retained) >= limit:
            break

    return {
        "name": "Relay",
        "identifier": "com.makima.relay.source",
        "subtitle": "Self-hosted multi-agent ACP & personal super-app",
        "description": "Auto-updated unsigned iOS 26+ builds from GitHub Actions for SideStore / AltStore / Feather.",
        "iconURL": icon_url,
        "website": f"{clean_server}/{repo}",
        "tintColor": "#6366F1",
        "featuredApps": ["com.makima.relay"],
        "apps": [
            {
                "name": "Relay",
                "bundleIdentifier": "com.makima.relay",
                "developerName": repo.split("/", 1)[0],
                "subtitle": "多 Agent ACP 控制台与个人效率超级 App",
                "localizedDescription": (
                    "自托管个人超级 App（iOS 26.0+）：集成多 Agent ACP 控制面与蜂群协作、"
                    "沙箱化 SillyTavern 酒馆桥接、Telegram 媒体流加速、以及可离线独立使用的"
                    "本地游戏数值分析（鸣潮 / 绝区零 / 白银之城）与隐私聚合搜索。"
                ),
                "iconURL": icon_url,
                "tintColor": "#6366F1",
                "version": version,
                "versionDate": build_date,
                "versionDescription": desc,
                "downloadURL": ipa_url,
                "size": ipa_size,
                "versions": retained,
                "appPermissions": {
                    "entitlements": [],
                    "privacy": {
                        "NSLocalNetworkUsageDescription": "Relay 需要访问本地网络，以连接你自托管的 Relay 服务端。",
                        "NSPhotoLibraryUsageDescription": "Relay 需要访问你的照片，以便把图片作为附件发送给 Agent 或用于以图反搜。",
                        "NSPhotoLibraryAddUsageDescription": "Relay 需要将图片与视频保存到你的相册。",
                        "NSFaceIDUsageDescription": "Relay 使用面容 ID 保护你的隐私搜索与收藏内容。",
                    },
                },
            }
        ],
        "news": [],
    }


def main() -> None:
    args = parse_args()
    ipa_filename = args.ipa_filename
    ipa_path = args.ipa or os.path.join("ios", "build", ipa_filename)
    ipa_size = os.path.getsize(ipa_path)

    run_num = os.environ["GITHUB_RUN_NUMBER"]
    short_sha = os.environ["GITHUB_SHA"][:7]
    repo = os.environ["GITHUB_REPOSITORY"]
    server_url = os.environ.get("GITHUB_SERVER_URL", "https://github.com")
    commit_msg = resolve_commit_message()
    build_date = (
        datetime.datetime.now(datetime.timezone.utc)
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )
    previous_versions = load_previous_versions(args.previous_source)

    source = build_source_payload(
        ipa_size=ipa_size,
        run_num=run_num,
        short_sha=short_sha,
        repo=repo,
        server_url=server_url,
        ipa_filename=ipa_filename,
        commit_msg=commit_msg,
        build_date=build_date,
        previous_versions=previous_versions,
        max_versions=args.max_versions,
    )

    out_dir = os.path.dirname(os.path.abspath(args.output)) or "."
    os.makedirs(out_dir, exist_ok=True)
    tmp_path: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=out_dir,
            prefix=".source.",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp_path = tmp.name
            json.dump(source, tmp, ensure_ascii=False, indent=2)
            tmp.write("\n")
            tmp.flush()
            os.fsync(tmp.fileno())
        os.replace(tmp_path, args.output)
        tmp_path = None
    finally:
        if tmp_path and os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

    print(
        f"Generated {args.output}: version=1.0.{run_num} build={run_num} "
        f"size={ipa_size} retained_versions={len(source['apps'][0]['versions'])}"
    )


if __name__ == "__main__":
    main()
