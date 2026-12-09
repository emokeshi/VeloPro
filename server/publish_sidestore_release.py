#!/usr/bin/env python3
"""Publish a VeloPro .ipa release to the private SideStore / AltStore source directory.

Zero third-party dependencies (Python standard library only).
Never reads or modifies remote .env, Nginx, or any directory outside --remote-dir.
"""
from __future__ import annotations

import argparse
import hashlib
import hmac
import http.client
import json
import os
import plistlib
import re
import shlex
import struct
import subprocess
import sys
import tempfile
import time
import urllib.parse
import zipfile
from collections.abc import Mapping
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_IPA_PATH = REPO_ROOT / "build" / "VeloPro.ipa"
DEFAULT_APPICONSET_DIR = REPO_ROOT / "VeloPro" / "Assets.xcassets" / "AppIcon.appiconset"
DEFAULT_HOST = "user@YOUR_SERVER_IP"
DEFAULT_KEY = "~/.ssh/YOUR_SSH_KEY.pem"
DEFAULT_REMOTE_DIR = "/opt/velopro-server/data/sidestore"
DEFAULT_KEEP = 5
DEFAULT_RELEASE_NOTES = "常规体验优化与问题修复。"
DEFAULT_COS_ENV = "~/.config/velopro/cos.env"
DEFAULT_COS_PREFIX = "velopro-releases"
DEFAULT_COS_OBJECT_SUFFIX = ".ipa"
ALLOWED_COS_OBJECT_SUFFIXES = (".ipa", ".zip")
COS_IMMUTABLE_CACHE_CONTROL = "public, max-age=31536000, immutable"
COS_UPLOAD_CHUNK_SIZE = 1024 * 1024

IPA_INFO_PLIST_MEMBER = "Payload/VeloPro.app/Info.plist"
IPA_EXECUTABLE_MEMBER = "Payload/VeloPro.app/VeloPro"
REQUIRED_HEALTHKIT_ENTITLEMENT = "com.apple.developer.healthkit"
SAFE_IPA_FILENAME_RE = re.compile(r"^[A-Za-z0-9._-]+\.ipa$")
SAFE_COS_OBJECT_FILENAME_RE = re.compile(r"^[A-Za-z0-9._-]+\.(?:ipa|zip)$")


@dataclass(frozen=True)
class CosConfig:
    secret_id: str = field(repr=False)
    secret_key: str = field(repr=False)
    bucket: str
    region: str
    prefix: str = DEFAULT_COS_PREFIX
    public_base_url: str | None = None
    object_suffix: str = DEFAULT_COS_OBJECT_SUFFIX

    def __post_init__(self) -> None:
        if self.object_suffix not in ALLOWED_COS_OBJECT_SUFFIXES:
            raise ValueError(
                f"Invalid COS_OBJECT_SUFFIX {self.object_suffix!r}; "
                f"allowed values: {', '.join(ALLOWED_COS_OBJECT_SUFFIXES)}"
            )

    @property
    def endpoint_host(self) -> str:
        return f"{self.bucket}.cos.{self.region}.myqcloud.com"

    def object_filename_for(self, filename: str) -> str:
        if not SAFE_IPA_FILENAME_RE.fullmatch(filename) or ".." in filename:
            raise ValueError(f"Unsafe release filename for COS object key: {filename!r}")
        if self.object_suffix == ".ipa":
            return filename
        return f"{filename[:-4]}{self.object_suffix}"

    def object_key_for(self, filename: str) -> str:
        object_name = self.object_filename_for(filename)
        return f"{self.prefix}/{object_name}" if self.prefix else object_name

    def public_url_for(self, filename: str) -> str:
        object_key = self.object_key_for(filename)
        quoted_key = "/".join(urllib.parse.quote(seg, safe=".-_") for seg in object_key.split("/"))
        if self.public_base_url:
            return f"{self.public_base_url}/{quoted_key}"
        return f"https://{self.endpoint_host}/{quoted_key}"


def parse_env_file(env_path: Path) -> dict[str, str]:
    """Parse a simple KEY=VALUE .env file without shell execution."""
    parsed: dict[str, str] = {}
    if not env_path.exists() or not env_path.is_file():
        return parsed
    for raw_line in env_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not key:
            continue
        if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
            value = value[1:-1]
        parsed[key] = value
    return parsed


def load_cos_config(
    cos_env_path: Path | str | None = DEFAULT_COS_ENV,
    env: Mapping[str, str] | None = None,
) -> CosConfig | None:
    """Load COS config from process env (highest priority) and optional local .env file.

    Returns None when no COS credentials/bucket/region are configured (falls back to SCP).
    Raises ValueError if partially configured (without ever echoing secret values).
    """
    file_values: dict[str, str] = {}
    if cos_env_path is not None and str(cos_env_path).strip():
        resolved_env = Path(cos_env_path).expanduser()
        file_values = parse_env_file(resolved_env)

    env_source = os.environ if env is None else env

    def _get(name: str) -> str:
        raw = env_source.get(name)
        if raw is not None and raw.strip():
            return raw.strip()
        return file_values.get(name, "").strip()

    secret_id = _get("COS_SECRET_ID")
    secret_key = _get("COS_SECRET_KEY")
    bucket = _get("COS_BUCKET")
    region = _get("COS_REGION")
    raw_prefix = _get("COS_PREFIX")
    raw_public_base = _get("COS_PUBLIC_BASE_URL")
    raw_object_suffix = _get("COS_OBJECT_SUFFIX")

    required_fields = {
        "COS_SECRET_ID": secret_id,
        "COS_SECRET_KEY": secret_key,
        "COS_BUCKET": bucket,
        "COS_REGION": region,
    }
    if not any(required_fields.values()):
        return None

    missing = [name for name, val in required_fields.items() if not val]
    if missing:
        raise ValueError(f"Incomplete COS configuration; missing: {', '.join(missing)}")

    prefix = raw_prefix.strip("/") if raw_prefix else DEFAULT_COS_PREFIX
    if ".." in prefix.split("/"):
        raise ValueError("Invalid COS_PREFIX: path traversal segment '..' is not allowed")

    object_suffix = raw_object_suffix.lower() if raw_object_suffix else DEFAULT_COS_OBJECT_SUFFIX
    if object_suffix not in ALLOWED_COS_OBJECT_SUFFIXES:
        raise ValueError(
            f"Invalid COS_OBJECT_SUFFIX {raw_object_suffix!r}; "
            f"allowed values: {', '.join(ALLOWED_COS_OBJECT_SUFFIXES)}"
        )

    public_base_url: str | None = None
    if raw_public_base:
        candidate = raw_public_base.rstrip("/")
        parsed = urllib.parse.urlsplit(candidate)
        if not candidate.startswith("https://") or parsed.scheme != "https" or not parsed.netloc:
            raise ValueError("COS_PUBLIC_BASE_URL must be a valid https:// URL")
        public_base_url = candidate

    return CosConfig(
        secret_id=secret_id,
        secret_key=secret_key,
        bucket=bucket,
        region=region,
        prefix=prefix,
        public_base_url=public_base_url,
        object_suffix=object_suffix,
    )


def build_cos_v5_authorization(
    secret_id: str,
    secret_key: str,
    method: str,
    uri_path: str,
    headers: Mapping[str, str],
    query_params: Mapping[str, str] | None = None,
    *,
    now: int | None = None,
    expire_seconds: int = 600,
) -> str:
    """Build a Tencent Cloud COS XML API V5 Authorization header (q-sign-algorithm=sha1)."""
    ts_now = int(time.time()) if now is None else int(now)
    start_ts = ts_now - 60
    end_ts = ts_now + max(60, int(expire_seconds))
    key_time = f"{start_ts};{end_ts}"

    sign_key = hmac.new(
        secret_key.encode("utf-8"),
        key_time.encode("utf-8"),
        hashlib.sha1,
    ).hexdigest()

    norm_params = sorted(
        (
            urllib.parse.quote(str(k).lower(), safe=""),
            urllib.parse.quote(str(v), safe=""),
        )
        for k, v in (query_params or {}).items()
    )
    url_param_list = ";".join(k for k, _ in norm_params)
    http_parameters = "&".join(f"{k}={v}" for k, v in norm_params)

    norm_headers = sorted(
        (
            urllib.parse.quote(str(k).lower(), safe=""),
            urllib.parse.quote(str(v).strip(), safe=""),
        )
        for k, v in headers.items()
    )
    header_list = ";".join(k for k, _ in norm_headers)
    http_headers = "&".join(f"{k}={v}" for k, v in norm_headers)

    decoded_path = urllib.parse.unquote(uri_path)
    if not decoded_path.startswith("/"):
        decoded_path = f"/{decoded_path}"

    http_string = f"{method.lower()}\n{decoded_path}\n{http_parameters}\n{http_headers}\n"
    sha1_http_string = hashlib.sha1(http_string.encode("utf-8")).hexdigest()
    string_to_sign = f"sha1\n{key_time}\n{sha1_http_string}\n"
    signature = hmac.new(
        sign_key.encode("utf-8"),
        string_to_sign.encode("utf-8"),
        hashlib.sha1,
    ).hexdigest()

    return (
        "q-sign-algorithm=sha1"
        f"&q-ak={secret_id}"
        f"&q-sign-time={key_time}"
        f"&q-key-time={key_time}"
        f"&q-header-list={header_list}"
        f"&q-url-param-list={url_param_list}"
        f"&q-signature={signature}"
    )


def cos_object_key_from_download_url(config: CosConfig, download_url: str | None) -> str | None:
    """Return the exact COS object key if download_url belongs to this config's bucket & prefix."""
    if not download_url or not isinstance(download_url, str):
        return None
    candidate = download_url.strip()
    if not candidate.startswith("https://"):
        return None

    allowed_bases = [f"https://{config.endpoint_host}"]
    if config.public_base_url:
        allowed_bases.append(config.public_base_url.rstrip("/"))

    for base in allowed_bases:
        expected_prefix = f"{base}/{config.prefix}/" if config.prefix else f"{base}/"
        if not candidate.startswith(expected_prefix):
            continue
        remainder = urllib.parse.unquote(candidate[len(expected_prefix):])
        if "/" in remainder or not SAFE_COS_OBJECT_FILENAME_RE.fullmatch(remainder) or ".." in remainder:
            return None
        return f"{config.prefix}/{remainder}" if config.prefix else remainder
    return None


def collect_prunable_cos_object_keys(
    config: CosConfig,
    existing_releases: list[dict[str, Any]],
    kept_releases: list[dict[str, Any]],
) -> list[str]:
    """Collect COS object keys under config's prefix that are no longer referenced by kept_releases.

    Covers both releases pruned beyond --keep and stale same-version objects left behind when
    switching COS_OBJECT_SUFFIX (e.g. .ipa -> .zip).
    """
    kept_keys: set[str] = set()
    for item in kept_releases:
        if not isinstance(item, dict):
            continue
        key = cos_object_key_from_download_url(config, item.get("downloadURL"))
        if key is not None:
            kept_keys.add(key)

    prunable: list[str] = []
    seen: set[str] = set()
    for item in existing_releases:
        if not isinstance(item, dict):
            continue
        old_key = cos_object_key_from_download_url(config, item.get("downloadURL"))
        if old_key is not None and old_key not in kept_keys and old_key not in seen:
            seen.add(old_key)
            prunable.append(old_key)
    return prunable


def build_cos_put_headers(
    config: CosConfig,
    filename: str,
    file_size: int,
) -> dict[str, str]:
    """Build signed PUT headers for uploading a release archive to COS."""
    if not SAFE_IPA_FILENAME_RE.fullmatch(filename) or ".." in filename:
        raise ValueError(f"Unsafe release filename for COS upload: {filename!r}")
    return {
        "Host": config.endpoint_host,
        "Content-Length": str(file_size),
        "Content-Type": "application/octet-stream",
        "Content-Disposition": f'attachment; filename="{filename}"',
        "Cache-Control": COS_IMMUTABLE_CACHE_CONTROL,
    }


def upload_file_to_cos(
    config: CosConfig,
    local_path: Path,
    filename: str,
    *,
    timeout: int = 120,
) -> str:
    """Stream-upload a local .ipa file to Tencent Cloud COS via V5 signed PUT."""
    resolved = local_path.expanduser().resolve()
    file_size = resolved.stat().st_size
    object_key = config.object_key_for(filename)
    request_path = "/" + "/".join(urllib.parse.quote(seg, safe=".-_") for seg in object_key.split("/"))

    signed_headers = build_cos_put_headers(config, filename, file_size)
    auth_header = build_cos_v5_authorization(
        config.secret_id,
        config.secret_key,
        "PUT",
        request_path,
        signed_headers,
    )

    conn = http.client.HTTPSConnection(config.endpoint_host, timeout=timeout)
    try:
        conn.putrequest("PUT", request_path, skip_host=True)
        for header_name, header_val in signed_headers.items():
            conn.putheader(header_name, header_val)
        conn.putheader("Authorization", auth_header)
        conn.endheaders()

        with resolved.open("rb") as fh:
            while True:
                chunk = fh.read(COS_UPLOAD_CHUNK_SIZE)
                if not chunk:
                    break
                conn.send(chunk)

        resp = conn.getresponse()
        body = resp.read().decode("utf-8", errors="replace").strip()
        if resp.status not in (200, 201, 204):
            snippet = body[:240].replace("\n", " ")
            raise RuntimeError(f"COS PUT failed for {object_key} (HTTP {resp.status}): {snippet}")
    finally:
        conn.close()

    return config.public_url_for(filename)


def delete_object_from_cos(
    config: CosConfig,
    object_key: str,
    *,
    timeout: int = 30,
) -> bool:
    """Delete an old object from Tencent Cloud COS via V5 signed DELETE."""
    request_path = "/" + "/".join(urllib.parse.quote(seg, safe=".-_") for seg in object_key.strip("/").split("/"))
    signed_headers = {"Host": config.endpoint_host}
    auth_header = build_cos_v5_authorization(
        config.secret_id,
        config.secret_key,
        "DELETE",
        request_path,
        signed_headers,
    )

    conn = http.client.HTTPSConnection(config.endpoint_host, timeout=timeout)
    try:
        conn.request(
            "DELETE",
            request_path,
            headers={**signed_headers, "Authorization": auth_header},
        )
        resp = conn.getresponse()
        body = resp.read().decode("utf-8", errors="replace").strip()
        if resp.status in (200, 204, 404):
            return True
        snippet = body[:240].replace("\n", " ")
        raise RuntimeError(f"COS DELETE failed for {object_key} (HTTP {resp.status}): {snippet}")
    finally:
        conn.close()


def _utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def _compute_sha256(file_path: Path) -> str:
    digest = hashlib.sha256()
    with file_path.open("rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def _version_sort_key(raw: str) -> tuple[tuple[int, int, str], ...]:
    parts: list[tuple[int, int, str]] = []
    for token in re.split(r"[.\-_+]", raw.strip()):
        if not token:
            continue
        if token.isdigit():
            parts.append((1, int(token), ""))
        else:
            parts.append((0, 0, token))
    return tuple(parts)


def extract_ipa_metadata(
    ipa_path: Path,
    *,
    notes: str = DEFAULT_RELEASE_NOTES,
    release_date: str | None = None,
) -> dict[str, Any]:
    """Read Info.plist, byte size, and SHA-256 directly from the .ipa archive."""
    resolved = ipa_path.expanduser().resolve()
    if not resolved.exists() or not resolved.is_file():
        raise FileNotFoundError(f"IPA file not found: {resolved}")

    with zipfile.ZipFile(resolved, "r") as zf:
        try:
            plist_bytes = zf.read(IPA_INFO_PLIST_MEMBER)
        except KeyError as exc:
            raise ValueError(f"Missing {IPA_INFO_PLIST_MEMBER} inside {resolved}") from exc

    info = plistlib.loads(plist_bytes)
    if not isinstance(info, dict):
        raise ValueError(f"Invalid Info.plist structure inside {resolved}")

    version = str(info.get("CFBundleShortVersionString", "")).strip()
    build_version = str(info.get("CFBundleVersion", "")).strip()
    min_os_version = str(info.get("MinimumOSVersion", "")).strip() or "26.0"

    if not version or not build_version:
        raise ValueError(
            f"Info.plist missing CFBundleShortVersionString ({version!r}) or CFBundleVersion ({build_version!r})"
        )

    filename = f"VeloPro-{version}-b{build_version}.ipa"
    if not SAFE_IPA_FILENAME_RE.fullmatch(filename) or ".." in filename:
        raise ValueError(f"Derived unsafe release filename: {filename!r}")

    cleaned_notes = notes.strip() or DEFAULT_RELEASE_NOTES

    return {
        "version": version,
        "buildVersion": build_version,
        "date": release_date or _utc_now_iso(),
        "localizedDescription": cleaned_notes,
        "filename": filename,
        "size": resolved.stat().st_size,
        "minOSVersion": min_os_version,
        "sha256": _compute_sha256(resolved),
    }


def verify_ipa_healthkit_entitlement(ipa_path: Path) -> dict[str, Any]:
    """Verify Payload/VeloPro.app/VeloPro embeds com.apple.developer.healthkit via codesign."""
    resolved = ipa_path.expanduser().resolve()
    if not resolved.exists() or not resolved.is_file():
        raise FileNotFoundError(f"IPA file not found: {resolved}")

    with tempfile.TemporaryDirectory(prefix="velopro_entitlement_check_") as tmpdir:
        tmp_path = Path(tmpdir)
        with zipfile.ZipFile(resolved, "r") as zf:
            try:
                binary_bytes = zf.read(IPA_EXECUTABLE_MEMBER)
            except KeyError as exc:
                raise ValueError(f"Missing {IPA_EXECUTABLE_MEMBER} inside {resolved}") from exc

        binary_path = tmp_path / "VeloPro"
        binary_path.write_bytes(binary_bytes)
        os.chmod(binary_path, 0o755)

        proc = subprocess.run(
            ["codesign", "-d", "--entitlements", ":-", str(binary_path)],
            capture_output=True,
            check=False,
        )
        if proc.returncode != 0:
            stderr_text = proc.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(f"codesign entitlement check failed (exit {proc.returncode}): {stderr_text}")

        stdout_bytes = proc.stdout
        xml_start = stdout_bytes.find(b"<?xml")
        if xml_start < 0:
            raise RuntimeError(
                f"No XML entitlements plist found in {IPA_EXECUTABLE_MEMBER}; "
                "ensure offline builds re-sign with VeloPro/VeloPro.entitlements."
            )

        entitlements = plistlib.loads(stdout_bytes[xml_start:])
        if not isinstance(entitlements, dict) or entitlements.get(REQUIRED_HEALTHKIT_ENTITLEMENT) is not True:
            raise RuntimeError(
                f"Entitlement {REQUIRED_HEALTHKIT_ENTITLEMENT} is missing or not true in {IPA_EXECUTABLE_MEMBER}"
            )
        return entitlements


def _png_dimensions(png_path: Path) -> tuple[int, int]:
    try:
        header = png_path.read_bytes()[:24]
    except OSError:
        return (0, 0)
    if len(header) < 24 or header[:8] != b"\x89PNG\r\n\x1a\n":
        return (0, 0)
    width, height = struct.unpack(">II", header[16:24])
    return (width, height)


def find_largest_app_icon(appiconset_dir: Path = DEFAULT_APPICONSET_DIR) -> Path | None:
    """Return the largest PNG in AppIcon.appiconset by pixel area (size tie-breaker)."""
    if not appiconset_dir.exists() or not appiconset_dir.is_dir():
        return None
    candidates: list[tuple[int, int, Path]] = []
    for png_file in sorted(appiconset_dir.glob("*.png")):
        if not png_file.is_file():
            continue
        w, h = _png_dimensions(png_file)
        candidates.append((w * h, png_file.stat().st_size, png_file))
    if not candidates:
        return None
    candidates.sort(key=lambda item: (item[0], item[1]), reverse=True)
    return candidates[0][2]


def merge_release_manifest(
    existing: list[dict[str, Any]],
    new_entry: dict[str, Any],
    *,
    keep: int = DEFAULT_KEEP,
) -> tuple[list[dict[str, Any]], list[str]]:
    """Deduplicate by (version, buildVersion), sort newest-first, prune beyond keep.

    Returns (kept_releases, pruned_ipa_filenames).
    """
    if keep < 1:
        raise ValueError("keep must be >= 1")

    by_key: dict[tuple[str, str], dict[str, Any]] = {}
    previous_filenames: set[str] = set()

    for item in existing:
        if not isinstance(item, dict):
            continue
        ver = str(item.get("version", "")).strip()
        bld = str(item.get("buildVersion", "")).strip()
        fname = str(item.get("filename", "")).strip()
        if not ver or not bld or not SAFE_IPA_FILENAME_RE.fullmatch(fname) or ".." in fname:
            continue
        previous_filenames.add(fname)
        by_key[(ver, bld)] = dict(item)

    new_ver = str(new_entry.get("version", "")).strip()
    new_bld = str(new_entry.get("buildVersion", "")).strip()
    new_fname = str(new_entry.get("filename", "")).strip()
    if not new_ver or not new_bld or not SAFE_IPA_FILENAME_RE.fullmatch(new_fname) or ".." in new_fname:
        raise ValueError("Invalid new release entry")

    by_key[(new_ver, new_bld)] = dict(new_entry)

    sorted_releases = sorted(
        by_key.values(),
        key=lambda item: (
            _version_sort_key(str(item.get("version", ""))),
            _version_sort_key(str(item.get("buildVersion", ""))),
            str(item.get("date", "")),
        ),
        reverse=True,
    )

    kept = sorted_releases[:keep]
    kept_filenames = {str(item["filename"]) for item in kept}
    pruned = sorted(fname for fname in previous_filenames if fname not in kept_filenames)
    return kept, pruned


def _run_ssh(host: str, key_path: Path, remote_cmd: str) -> subprocess.CompletedProcess[str]:
    cmd = [
        "ssh",
        "-i",
        str(key_path),
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        host,
        remote_cmd,
    ]
    return subprocess.run(cmd, capture_output=True, text=True, check=False)


def _run_scp(local_path: Path, host: str, key_path: Path, remote_path: str) -> None:
    cmd = [
        "scp",
        "-i",
        str(key_path),
        "-o",
        "BatchMode=yes",
        "-o",
        "StrictHostKeyChecking=accept-new",
        str(local_path),
        f"{host}:{remote_path}",
    ]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"scp failed ({proc.returncode}): {proc.stderr.strip()}")


def publish_release(args: argparse.Namespace) -> int:
    ipa_path = Path(args.ipa).expanduser().resolve()
    metadata = extract_ipa_metadata(ipa_path, notes=args.notes)
    entitlements = verify_ipa_healthkit_entitlement(ipa_path)
    icon_path = find_largest_app_icon(DEFAULT_APPICONSET_DIR)

    if args.keep < 1:
        raise ValueError("--keep must be >= 1")

    cos_config = load_cos_config(getattr(args, "cos_env", DEFAULT_COS_ENV))

    if args.dry_run:
        if cos_config is not None:
            target_download_url: str | None = cos_config.public_url_for(metadata["filename"])
            metadata["downloadURL"] = target_download_url
            distribution_mode = "cos"
            remote_target = f"https://{cos_config.endpoint_host}/{cos_config.object_key_for(metadata['filename'])}"
        else:
            target_download_url = None
            distribution_mode = "scp"
            remote_target = f"{args.host}:{args.remote_dir.rstrip('/')}/releases/{metadata['filename']}"

        preview_manifest, _ = merge_release_manifest([], metadata, keep=args.keep)
        summary = {
            "mode": "dry-run",
            "distributionMode": distribution_mode,
            "cosEnabled": cos_config is not None,
            "downloadURL": target_download_url,
            "ipa": str(ipa_path),
            "release": metadata,
            "healthkitEntitlement": bool(entitlements.get(REQUIRED_HEALTHKIT_ENTITLEMENT)),
            "iconPath": str(icon_path) if icon_path else None,
            "remoteTarget": remote_target,
            "keep": args.keep,
            "manifestPreview": preview_manifest,
        }
        print(json.dumps(summary, ensure_ascii=False, indent=2))
        return 0

    key_path = Path(args.key).expanduser().resolve()
    if not key_path.exists():
        raise FileNotFoundError(f"SSH key not found: {key_path}")

    remote_dir = args.remote_dir.rstrip("/")
    remote_releases_dir = f"{remote_dir}/releases"
    remote_manifest_path = f"{remote_dir}/releases.json"
    remote_icon_path = f"{remote_dir}/icon.png"

    # 1. Ensure remote directories exist (strictly inside --remote-dir)
    mk_proc = _run_ssh(
        args.host,
        key_path,
        f"mkdir -p {shlex.quote(remote_releases_dir)}",
    )
    if mk_proc.returncode != 0:
        raise RuntimeError(f"Failed to prepare remote directory: {mk_proc.stderr.strip()}")

    # 2. Upload IPA: COS V5 streaming PUT when configured, otherwise atomic SCP to lightweight server
    release_filename = metadata["filename"]
    if cos_config is not None:
        metadata["downloadURL"] = upload_file_to_cos(cos_config, ipa_path, release_filename)
    else:
        remote_ipa_final = f"{remote_releases_dir}/{release_filename}"
        remote_ipa_tmp = f"{remote_ipa_final}.tmp.{os.getpid()}"
        _run_scp(ipa_path, args.host, key_path, remote_ipa_tmp)
        mv_ipa = _run_ssh(
            args.host,
            key_path,
            f"mv -f {shlex.quote(remote_ipa_tmp)} {shlex.quote(remote_ipa_final)}",
        )
        if mv_ipa.returncode != 0:
            raise RuntimeError(f"Failed to finalize remote IPA: {mv_ipa.stderr.strip()}")

    # 3. Upload icon.png if missing remotely or --update-icon requested
    icon_uploaded = False
    if icon_path is not None:
        need_icon = bool(args.update_icon)
        if not need_icon:
            chk_icon = _run_ssh(args.host, key_path, f"test -f {shlex.quote(remote_icon_path)}")
            need_icon = chk_icon.returncode != 0
        if need_icon:
            remote_icon_tmp = f"{remote_icon_path}.tmp.{os.getpid()}"
            _run_scp(icon_path, args.host, key_path, remote_icon_tmp)
            mv_icon = _run_ssh(
                args.host,
                key_path,
                f"mv -f {shlex.quote(remote_icon_tmp)} {shlex.quote(remote_icon_path)}",
            )
            if mv_icon.returncode != 0:
                raise RuntimeError(f"Failed to finalize remote icon: {mv_icon.stderr.strip()}")
            icon_uploaded = True

    # 4. Fetch existing releases.json if present
    existing_releases: list[dict[str, Any]] = []
    fetch_proc = _run_ssh(
        args.host,
        key_path,
        f"if [ -f {shlex.quote(remote_manifest_path)} ]; then cat {shlex.quote(remote_manifest_path)}; fi",
    )
    if fetch_proc.returncode != 0:
        raise RuntimeError(f"Failed to read remote releases.json: {fetch_proc.stderr.strip()}")
    raw_manifest = fetch_proc.stdout.strip()
    if raw_manifest:
        parsed = json.loads(raw_manifest)
        if isinstance(parsed, list):
            existing_releases = parsed
        elif isinstance(parsed, dict) and isinstance(parsed.get("versions"), list):
            existing_releases = parsed["versions"]

    # 5. Merge, sort, prune and upload releases.json atomically
    kept_releases, pruned_filenames = merge_release_manifest(
        existing_releases,
        metadata,
        keep=args.keep,
    )

    with tempfile.TemporaryDirectory(prefix="velopro_manifest_") as tmpdir:
        local_manifest = Path(tmpdir) / "releases.json"
        local_manifest.write_text(
            json.dumps(kept_releases, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        remote_manifest_tmp = f"{remote_manifest_path}.tmp.{os.getpid()}"
        _run_scp(local_manifest, args.host, key_path, remote_manifest_tmp)
        mv_manifest = _run_ssh(
            args.host,
            key_path,
            f"mv -f {shlex.quote(remote_manifest_tmp)} {shlex.quote(remote_manifest_path)}",
        )
        if mv_manifest.returncode != 0:
            raise RuntimeError(f"Failed to finalize remote releases.json: {mv_manifest.stderr.strip()}")

    # 6. Prune old COS objects (both beyond --keep and stale same-version suffix leftovers) & legacy local files
    pruned_cos_objects: list[str] = []
    if cos_config is not None:
        for cos_key in collect_prunable_cos_object_keys(cos_config, existing_releases, kept_releases):
            try:
                delete_object_from_cos(cos_config, cos_key)
                pruned_cos_objects.append(cos_key)
            except Exception as exc:
                print(f"Warning: failed to remove old COS object {cos_key}: {exc}", file=sys.stderr)

    for old_name in pruned_filenames:
        if not SAFE_IPA_FILENAME_RE.fullmatch(old_name) or ".." in old_name:
            continue
        rm_proc = _run_ssh(
            args.host,
            key_path,
            f"rm -f {shlex.quote(f'{remote_releases_dir}/{old_name}')}",
        )
        if rm_proc.returncode != 0:
            print(f"Warning: failed to remove old release {old_name}: {rm_proc.stderr.strip()}", file=sys.stderr)

    print(
        json.dumps(
            {
                "mode": "published",
                "distributionMode": "cos" if cos_config is not None else "scp",
                "cosEnabled": cos_config is not None,
                "release": metadata,
                "iconUploaded": icon_uploaded,
                "keptCount": len(kept_releases),
                "prunedFiles": pruned_filenames,
                "prunedCosObjects": pruned_cos_objects,
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Publish a VeloPro .ipa build to the private SideStore / AltStore source.",
    )
    parser.add_argument(
        "--ipa",
        default=str(DEFAULT_IPA_PATH),
        help="Path to the .ipa archive (default: build/VeloPro.ipa)",
    )
    parser.add_argument(
        "--notes",
        default=DEFAULT_RELEASE_NOTES,
        help="Release notes written to localizedDescription",
    )
    parser.add_argument(
        "--keep",
        type=int,
        default=DEFAULT_KEEP,
        help="Number of recent releases to retain (default: 5)",
    )
    parser.add_argument(
        "--host",
        default=DEFAULT_HOST,
        help="SSH target host (default: user@YOUR_SERVER_IP)",
    )
    parser.add_argument(
        "--key",
        default=DEFAULT_KEY,
        help="SSH private key path (default: ~/.ssh/YOUR_SSH_KEY.pem)",
    )
    parser.add_argument(
        "--remote-dir",
        default=DEFAULT_REMOTE_DIR,
        help="Remote SideStore data directory (default: /opt/velopro-server/data/sidestore)",
    )
    parser.add_argument(
        "--cos-env",
        default=DEFAULT_COS_ENV,
        help="Optional local COS .env file path (default: ~/.config/velopro/cos.env)",
    )
    parser.add_argument(
        "--update-icon",
        action="store_true",
        help="Force re-uploading icon.png even if it already exists remotely",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Validate IPA metadata and entitlements locally without uploading",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    try:
        return publish_release(args)
    except Exception as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
