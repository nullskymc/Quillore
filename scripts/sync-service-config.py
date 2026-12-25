#!/usr/bin/env python3
"""Generate cross-platform service endpoint defaults from config/services.json.

Usage:
  python3 scripts/sync-service-config.py [--env-overrides]
  python3 scripts/sync-service-config.py --check
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import urlparse

REPO_ROOT = Path(__file__).resolve().parent.parent
CONFIG_PATH = REPO_ROOT / "config" / "services.json"

SWIFT_OUT = REPO_ROOT / "src/core/Sources/QuilloreCore/Sync/ServiceDefaults.generated.swift"
CS_OUT = REPO_ROOT / "src/windows/Quillore.Core/Core/ServiceDefaults.generated.cs"
TS_OUT = REPO_ROOT / "src/web/src/service-defaults.generated.ts"

ENV_MAP = {
    "QUILLORE_BUILD_GDRIVE_CLIENT_ID": ("googleDrive", "builtInClientId"),
    "QUILLORE_BUILD_OAUTH_BROKER_URL": ("googleDrive", "brokerTokenEndpoint"),
    "QUILLORE_BUILD_RELAY_HOST": ("googleDrive", "relayHost"),
    "QUILLORE_BUILD_PRIVACY_URL": ("googleDrive", "privacyUrl"),
    "QUILLORE_BUILD_GDRIVE_ROOT_FOLDER": ("googleDrive", "rootFolderName"),
    "QUILLORE_BUILD_PG_SYNC_URL": ("postgresSync", "defaultEndpoint"),
}

SCAN_DIRS = [
    REPO_ROOT / "src/core/Sources",
    REPO_ROOT / "src/macos",
    REPO_ROOT / "src/ios",
    REPO_ROOT / "src/windows/Quillore.Core",
    REPO_ROOT / "src/windows/Quillore.Cli",
    REPO_ROOT / "src/web/src",
]

SCAN_EXCLUDES = {
    SWIFT_OUT.resolve(),
    CS_OUT.resolve(),
    TS_OUT.resolve(),
}

IGNORED_DIR_NAMES = {"node_modules", "dist", ".build", "bin", "obj", "DerivedData"}
TEXT_SUFFIXES = {".swift", ".cs", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".json", ".plist"}
FORBIDDEN_PATTERN = re.compile(r"nullskymc\.site|337142059975-")


def validate_url(name: str, value: str) -> str:
    parsed = urlparse(value)
    if parsed.scheme.lower() not in {"http", "https"} or not parsed.netloc:
        raise ValueError(f"{name} must be an absolute http(s) URL, got: {value!r}")
    return value


def validate_non_empty(name: str, value: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"{name} must be a non-empty string")
    return value.strip()


def load_config(apply_env_overrides: bool) -> dict[str, dict[str, str]]:
    raw = json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    cfg: dict[str, dict[str, str]] = {
        "googleDrive": dict(raw["googleDrive"]),
        "postgresSync": dict(raw["postgresSync"]),
    }

    if apply_env_overrides:
        for env_key, (section, field) in ENV_MAP.items():
            val = os.environ.get(env_key, "").strip()
            if val:
                cfg[section][field] = val

    gd = cfg["googleDrive"]
    pg = cfg["postgresSync"]
    gd["builtInClientId"] = validate_non_empty("googleDrive.builtInClientId", gd["builtInClientId"])
    gd["brokerTokenEndpoint"] = validate_url("googleDrive.brokerTokenEndpoint", gd["brokerTokenEndpoint"].strip())
    gd["relayHost"] = validate_non_empty("googleDrive.relayHost", gd["relayHost"])
    gd["privacyUrl"] = validate_url("googleDrive.privacyUrl", gd["privacyUrl"].strip())
    gd["rootFolderName"] = validate_non_empty("googleDrive.rootFolderName", gd["rootFolderName"])
    pg["defaultEndpoint"] = validate_url("postgresSync.defaultEndpoint", pg["defaultEndpoint"].strip().rstrip("/"))
    return cfg


def escape_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def render_swift(cfg: dict[str, dict[str, str]]) -> str:
    gd = cfg["googleDrive"]
    pg = cfg["postgresSync"]
    return (
        "// Generated from config/services.json by scripts/sync-service-config.py.\n"
        "// Do not edit directly.\n"
        "\n"
        "import Foundation\n"
        "\n"
        "public enum QuilloreServiceDefaults {\n"
        f"    public static let googleDriveBuiltInClientId = {escape_string(gd['builtInClientId'])}\n"
        f"    public static let googleDriveBrokerTokenEndpoint = URL(string: {escape_string(gd['brokerTokenEndpoint'])})!\n"
        f"    public static let googleDriveRelayHost = {escape_string(gd['relayHost'])}\n"
        f"    public static let googleDrivePrivacyURL = URL(string: {escape_string(gd['privacyUrl'])})!\n"
        f"    public static let googleDriveRootFolderName = {escape_string(gd['rootFolderName'])}\n"
        f"    public static let postgresSyncDefaultEndpoint = {escape_string(pg['defaultEndpoint'])}\n"
        "}\n"
    )


def render_cs(cfg: dict[str, dict[str, str]]) -> str:
    gd = cfg["googleDrive"]
    pg = cfg["postgresSync"]
    return (
        "// Generated from config/services.json by scripts/sync-service-config.py.\n"
        "// Do not edit directly.\n"
        "\n"
        "namespace Quillore.Windows.Core;\n"
        "\n"
        "public static class ServiceDefaults\n"
        "{\n"
        f"    public const string GoogleDriveBuiltInClientId = {escape_string(gd['builtInClientId'])};\n"
        f"    public const string GoogleDriveBrokerTokenEndpoint = {escape_string(gd['brokerTokenEndpoint'])};\n"
        f"    public const string GoogleDriveRelayHost = {escape_string(gd['relayHost'])};\n"
        f"    public const string GoogleDrivePrivacyUrl = {escape_string(gd['privacyUrl'])};\n"
        f"    public const string GoogleDriveRootFolderName = {escape_string(gd['rootFolderName'])};\n"
        f"    public const string PostgresSyncDefaultEndpoint = {escape_string(pg['defaultEndpoint'])};\n"
        "}\n"
    )


def render_ts(cfg: dict[str, dict[str, str]]) -> str:
    gd = cfg["googleDrive"]
    pg = cfg["postgresSync"]
    return (
        "// Generated from config/services.json by scripts/sync-service-config.py.\n"
        "// Do not edit directly.\n"
        "\n"
        "export const SERVICE_DEFAULTS = {\n"
        "  googleDrive: {\n"
        f"    builtInClientId: {escape_string(gd['builtInClientId'])},\n"
        f"    brokerTokenEndpoint: {escape_string(gd['brokerTokenEndpoint'])},\n"
        f"    relayHost: {escape_string(gd['relayHost'])},\n"
        f"    privacyUrl: {escape_string(gd['privacyUrl'])},\n"
        f"    rootFolderName: {escape_string(gd['rootFolderName'])},\n"
        "  },\n"
        "  postgresSync: {\n"
        f"    defaultEndpoint: {escape_string(pg['defaultEndpoint'])},\n"
        "  },\n"
        "} as const\n"
    )


def scan_hardcoded_literals() -> list[str]:
    hits: list[str] = []
    for base in SCAN_DIRS:
        if not base.exists():
            continue
        for root, dirs, files in os.walk(base):
            dirs[:] = [d for d in sorted(dirs) if d not in IGNORED_DIR_NAMES]
            for name in sorted(files):
                path = (Path(root) / name).resolve()
                if path in SCAN_EXCLUDES:
                    continue
                if path.suffix.lower() not in TEXT_SUFFIXES:
                    continue
                try:
                    text = path.read_text(encoding="utf-8")
                except UnicodeDecodeError:
                    continue
                for line_no, line in enumerate(text.splitlines(), start=1):
                    if FORBIDDEN_PATTERN.search(line):
                        rel = path.relative_to(REPO_ROOT)
                        hits.append(f"{rel}:{line_no}: {line.strip()}")
    return hits


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify generated files match config/services.json and no hardcoded literals remain.",
    )
    parser.add_argument(
        "--env-overrides",
        action="store_true",
        help="Apply QUILLORE_BUILD_* environment variable overrides when generating.",
    )
    args = parser.parse_args()

    if args.check and args.env_overrides:
        print("error: --check cannot be combined with --env-overrides", file=sys.stderr)
        return 2

    cfg = load_config(apply_env_overrides=args.env_overrides)
    outputs = [
        (SWIFT_OUT, render_swift(cfg)),
        (CS_OUT, render_cs(cfg)),
        (TS_OUT, render_ts(cfg)),
    ]

    if args.check:
        errors: list[str] = []
        for path, expected in outputs:
            if not path.exists():
                errors.append(f"Missing generated file: {path.relative_to(REPO_ROOT)}")
                continue
            actual = path.read_text(encoding="utf-8")
            if actual != expected:
                errors.append(
                    f"Out-of-date generated file: {path.relative_to(REPO_ROOT)} "
                    "(run `python3 scripts/sync-service-config.py`)"
                )
        stray = scan_hardcoded_literals()
        if stray:
            errors.append("Hardcoded service endpoint/client literals found outside generated defaults:")
            errors.extend(f"  {hit}" for hit in stray)
        if errors:
            print("\n".join(errors), file=sys.stderr)
            return 1
        print("service config check ok: generated files in sync and no stray hardcoded literals")
        return 0

    for path, content in outputs:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8", newline="\n")
        print(f"wrote {path.relative_to(REPO_ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
