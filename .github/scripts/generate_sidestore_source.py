import argparse
import datetime
import json
import os
import subprocess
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
    if not path or not os.path.isfile(path):
        return []
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        apps = data.get("apps")
        if not isinstance(apps, list) or not apps:
            return []
        versions = apps[0].get("versions")
        if not isinstance(versions, list):
            return []
        return [v for v in versions if isinstance(v, dict) and v.get("version")]
    except (OSError, ValueError, TypeError):
        return []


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
    version = f"1.0.{run_num}"
    clean_server = server_url.rstrip("/")
    base = f"{clean_server}/{repo}/releases/download/latest"
    ipa_url = f"{base}/{ipa_filename}"
    icon_url = f"{base}/icon.png"
    desc = f"{commit_msg} ({short_sha})"

    current_entry: dict[str, Any] = {
        "version": version,
        "buildVersion": run_num,
        "date": build_date,
        "localizedDescription": desc,
        "downloadURL": ipa_url,
        "size": ipa_size,
        "minOSVersion": "26.0",
    }

    retained: list[dict[str, Any]] = [current_entry]
    seen_keys = {(version, run_num)}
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
                    "本地游戏数值分析（鸣潮 / 绝区零）与隐私聚合搜索。"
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

    os.makedirs(os.path.dirname(args.output) or ".", exist_ok=True)
    with open(args.output, "w", encoding="utf-8") as f:
        json.dump(source, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print(
        f"Generated {args.output}: version=1.0.{run_num} build={run_num} "
        f"size={ipa_size} retained_versions={len(source['apps'][0]['versions'])}"
    )


if __name__ == "__main__":
    main()
