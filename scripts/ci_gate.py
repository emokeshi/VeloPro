#!/usr/bin/env python3
"""Zero-dependency repository hygiene and static gate for VeloPro CI."""

from __future__ import annotations

import json
import py_compile
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent

MAX_IOS_TEST_FILES = 11

FORBIDDEN_EXACT_TRACKED = {
    "AGENTS.md",
    "HANDOFF.md",
    "Config/Secrets.xcconfig",
}

FORBIDDEN_SUFFIXES = (
    ".ipa",
    ".mobileprovision",
    ".pem",
    ".p12",
    ".key",
    ".cer",
)

ALLOWED_VENDOR_AMAP_TRACKED = {
    "Vendor/AMap/README.md",
}

UI_SOURCE_PREFIXES = (
    "VeloPro/",
    "VeloProWidget/",
    "Shared/",
    "server/admin/",
)

CODE_SCAN_SUFFIXES = (
    ".swift",
    ".py",
    ".js",
    ".html",
    ".css",
    ".plist",
    ".xcconfig",
    ".json",
    ".yml",
    ".yaml",
    ".sh",
)

LEGACY_HEX_RE = re.compile(r"#(?:F4F3EE|FC4C02)\b", re.IGNORECASE)
AIRPODS_RE = re.compile(r"\bAirPods\b", re.IGNORECASE)
SPARKLES_RE = re.compile(r"""["']sparkles(?:\.[a-z0-9.]+)?["']""")
EMOJI_RE = re.compile(
    r"[\U0001F300-\U0001FAFF\U0001F1E6-\U0001F1FF\u2600-\u26FF\u2700-\u27BF\uFE0F]"
)

SECRET_PATTERNS: list[tuple[str, re.Pattern[str]]] = [
    ("private key block", re.compile(r"-----BEGIN (?:RSA |EC |DSA |OPENSSH )?PRIVATE KEY-----")),
    ("API secret token (sk-...)", re.compile(r"\bsk-[A-Za-z0-9_-]{20,}\b")),
    ("AWS access key", re.compile(r"\bAKIA[0-9A-Z]{16}\b")),
    ("GitHub token", re.compile(r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b")),
]


def git_tracked_files() -> list[str]:
    out = subprocess.check_output(
        ["git", "ls-files"],
        cwd=REPO_ROOT,
        text=True,
    )
    return [line.strip() for line in out.splitlines() if line.strip()]


def _strip_json_trailing_commas(text: str) -> str:
    """Strip trailing commas from Xcode's project.xcproj JSON format without touching string literals."""
    out: list[str] = []
    in_string = False
    escaped = False
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == ",":
            j = i + 1
            while j < n and text[j] in " \t\r\n":
                j += 1
            if j < n and text[j] in "}]":
                i += 1
                continue
        out.append(ch)
        i += 1
    return "".join(out)


def check_forbidden_tracked_files(tracked: list[str]) -> list[str]:
    errors: list[str] = []
    for rel in tracked:
        name = Path(rel).name
        if rel in FORBIDDEN_EXACT_TRACKED or name in {"AGENTS.md", "HANDOFF.md"}:
            errors.append(f"forbidden private doc/config tracked: {rel}")
            continue
        if rel.startswith("Vendor/AMap/") and rel not in ALLOWED_VENDOR_AMAP_TRACKED:
            errors.append(f"forbidden vendor SDK artifact tracked: {rel}")
            continue
        if (name == ".env" or name.endswith(".env")) and not name.endswith(".env.example"):
            errors.append(f"forbidden env file tracked: {rel}")
            continue
        if rel.lower().endswith(FORBIDDEN_SUFFIXES):
            errors.append(f"forbidden build/credential artifact tracked: {rel}")
    return errors


def check_ios_test_suite_cap() -> list[str]:
    tests_dir = REPO_ROOT / "VeloProTests"
    swift_files = sorted(p.name for p in tests_dir.glob("*.swift"))
    if len(swift_files) > MAX_IOS_TEST_FILES:
        return [
            f"VeloProTests has {len(swift_files)} .swift files (cap is <= {MAX_IOS_TEST_FILES}): {swift_files}"
        ]
    return []


def _resolve_target_setting(settings: dict[str, object], key: str, config: str) -> str:
    scoped_key = f"{key}[config={config}]"
    raw = settings.get(scoped_key, settings.get(key))
    return str(raw).strip() if raw is not None else ""


def check_version_parity_and_widget_fonts() -> list[str]:
    errors: list[str] = []
    proj_path = REPO_ROOT / "VeloPro.xcodeproj" / "project.xcproj"
    raw_text = proj_path.read_text(encoding="utf-8")
    data = json.loads(_strip_json_trailing_commas(raw_text))

    targets_by_name = {t["name"]: t for t in data.get("targets", []) if isinstance(t, dict) and "name" in t}
    for required in ("VeloPro", "VeloProWidgetExtension"):
        if required not in targets_by_name:
            errors.append(f"missing target '{required}' in project.xcproj")
    if errors:
        return errors

    app_settings = targets_by_name["VeloPro"].get("build-settings", {})
    widget_settings = targets_by_name["VeloProWidgetExtension"].get("build-settings", {})

    for cfg in ("Debug", "Release"):
        for key in ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"):
            app_val = _resolve_target_setting(app_settings, key, cfg)
            widget_val = _resolve_target_setting(widget_settings, key, cfg)
            if not app_val or not widget_val:
                errors.append(
                    f"empty {key} for {cfg}: VeloPro={app_val!r}, VeloProWidgetExtension={widget_val!r}"
                )
            elif app_val != widget_val:
                errors.append(
                    f"{key} mismatch ({cfg}): VeloPro={app_val!r} != VeloProWidgetExtension={widget_val!r}"
                )

    # Guard against re-bundling unused Figtree fonts into VeloProWidgetExtension.
    widget_plist = (REPO_ROOT / "VeloProWidget" / "Info.plist").read_text(encoding="utf-8")
    if "Figtree" in widget_plist:
        errors.append("VeloProWidget/Info.plist still references Figtree fonts")

    def _walk_files(nodes: list[object]) -> None:
        for node in nodes:
            if not isinstance(node, dict):
                continue
            path_val = str(node.get("path", ""))
            membership = node.get("target-membership", [])
            if "Figtree" in path_val and isinstance(membership, list):
                for entry in membership:
                    if isinstance(entry, str) and entry.startswith("VeloProWidgetExtension"):
                        errors.append(f"project.xcproj bundles {path_val} into {entry}")
            children = node.get("children")
            if isinstance(children, list):
                _walk_files(children)

    _walk_files(data.get("files", []))
    return errors


def check_secrets_and_ui_tokens(tracked: list[str]) -> list[str]:
    errors: list[str] = []
    for rel in tracked:
        if rel == "scripts/ci_gate.py":
            continue
        full_path = REPO_ROOT / rel
        if not full_path.is_file():
            continue
        try:
            text = full_path.read_text(encoding="utf-8")
        except (UnicodeDecodeError, OSError):
            continue

        for label, pattern in SECRET_PATTERNS:
            for m in pattern.finditer(text):
                ln = text.count("\n", 0, m.start()) + 1
                errors.append(f"potential {label} in {rel}:{ln}")

        if rel.endswith(CODE_SCAN_SUFFIXES):
            for m in LEGACY_HEX_RE.finditer(text):
                ln = text.count("\n", 0, m.start()) + 1
                errors.append(f"forbidden legacy palette token {m.group(0)} in {rel}:{ln}")

        if rel.startswith(UI_SOURCE_PREFIXES) and rel.endswith(CODE_SCAN_SUFFIXES):
            for m in AIRPODS_RE.finditer(text):
                ln = text.count("\n", 0, m.start()) + 1
                errors.append(f"forbidden device name 'AirPods' in {rel}:{ln}")
            for m in SPARKLES_RE.finditer(text):
                ln = text.count("\n", 0, m.start()) + 1
                errors.append(f"forbidden SF Symbol {m.group(0)} in {rel}:{ln}")
            for m in EMOJI_RE.finditer(text):
                ln = text.count("\n", 0, m.start()) + 1
                errors.append(f"forbidden emoji U+{ord(m.group(0)):04X} in {rel}:{ln}")

    return errors


def check_admin_js_syntax() -> list[str]:
    node_bin = shutil.which("node")
    if not node_bin:
        return ["node executable not found on PATH (required for server/admin JS syntax check)"]
    js_files = sorted((REPO_ROOT / "server" / "admin").rglob("*.js"))
    if not js_files:
        return ["no .js files found under server/admin/"]
    errors: list[str] = []
    for js_file in js_files:
        proc = subprocess.run(
            [node_bin, "--check", str(js_file)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            rel = js_file.relative_to(REPO_ROOT)
            detail = (proc.stderr or proc.stdout).strip()
            errors.append(f"JS syntax error in {rel}: {detail}")
    return errors


def check_backend_py_compile() -> list[str]:
    errors: list[str] = []
    for rel in ("server/main.py", "server/test_backend_isolation.py"):
        try:
            py_compile.compile(str(REPO_ROOT / rel), doraise=True)
        except py_compile.PyCompileError as exc:
            errors.append(f"Python syntax error in {rel}: {exc}")
    return errors


def main() -> int:
    start = time.monotonic()
    tracked = git_tracked_files()

    checks: list[tuple[str, list[str]]] = [
        ("forbidden_tracked_files", check_forbidden_tracked_files(tracked)),
        ("ios_test_suite_cap", check_ios_test_suite_cap()),
        ("version_parity_and_widget_fonts", check_version_parity_and_widget_fonts()),
        ("secrets_and_ui_tokens", check_secrets_and_ui_tokens(tracked)),
        ("admin_js_syntax", check_admin_js_syntax()),
        ("backend_py_compile", check_backend_py_compile()),
    ]

    failed = False
    for name, errs in checks:
        if errs:
            failed = True
            print(f"[FAIL] {name} ({len(errs)} issue(s))")
            for err in errs:
                print(f"  - {err}")
        else:
            print(f"[PASS] {name}")

    elapsed = time.monotonic() - start
    print(f"CI gate finished in {elapsed:.2f}s ({len(checks)} checks, {len(tracked)} tracked files)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
