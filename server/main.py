from __future__ import annotations

import asyncio
import base64
import bisect
import gzip
import hashlib
import hmac
import json
import logging
import math
import os
import re
import secrets
import shutil
import sqlite3
import threading
import time
import unicodedata
import urllib.parse
import uuid
import xml.etree.ElementTree as ET
from collections import OrderedDict, deque
from concurrent.futures import Future, ThreadPoolExecutor
from contextlib import asynccontextmanager, closing, contextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Annotated, Any, Iterator, Literal
from xml.sax.saxutils import escape as xml_escape

import httpx
from fastapi import Cookie, Depends, FastAPI, Header, HTTPException, Query, Request, Response, status
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import FileResponse, JSONResponse
from pydantic import BaseModel, ConfigDict, Field, field_validator

try:
    import dashscope
    from dashscope.audio.tts_v2 import AudioFormat as DashScopeAudioFormat
    from dashscope.audio.tts_v2 import SpeechSynthesizer as DashScopeSpeechSynthesizer
except ImportError:  # pragma: no cover
    dashscope = None  # type: ignore[assignment]
    DashScopeAudioFormat = None  # type: ignore[assignment]
    DashScopeSpeechSynthesizer = None  # type: ignore[assignment]

logger = logging.getLogger("velopro.server")
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)

BASE_DIR = Path(__file__).resolve().parent
DATA_DIR = Path(os.environ.get("VELOPRO_DATA_DIR", str(BASE_DIR / "data")))
DEFAULT_USER_ID = "default"
USER_ID_PATTERN = re.compile(r"^u_[a-z0-9]{8,24}$")

BACKUP_INTERVAL_SECONDS = 24 * 60 * 60
BACKUP_RETENTION_DAYS = 7
DEFAULT_MAX_REQUEST_BODY_BYTES = 64 * 1024 * 1024
MAX_TRACK_POINTS_PER_RIDE = 250_000
DEFAULT_MAX_TRACK_DECOMPRESSED_BYTES = 128 * 1024 * 1024
MAX_DELETED_RIDE_IDS_HEADER_BYTES = 4096

DEFAULT_LLM_API_BASE = "https://open.bigmodel.cn/api/paas/v4"
DEFAULT_LLM_MODEL = "glm-4.7-flash"
DEFAULT_LLM_FALLBACK_MODEL = "glm-4-flash-250414"
LLM_REQUEST_TIMEOUT_SECONDS = 45.0
DEFAULT_LLM_FALLBACK_TIMEOUT_SECONDS = 30.0
DEFAULT_LLM_MAX_TOKENS = 2048
LLM_RETRY_BACKOFF_SECONDS = 1.5
RULE_FALLBACK_MODEL_NAME = "rule-fallback"
REPORT_SCHEMA_VERSION = 5
OPEN_METEO_FORECAST_URL = "https://api.open-meteo.com/v1/forecast"
OPEN_METEO_ARCHIVE_URL = "https://archive-api.open-meteo.com/v1/archive"
OPEN_METEO_TIMEOUT_SECONDS = 3.0
OPEN_METEO_RECENT_FORECAST_CUTOFF_DAYS = 6
CALM_WIND_THRESHOLD_KMH = 8.0
WIND_DOMINANT_THRESHOLD_PCT = 55.0
WEATHER_WIND_GRID_DEGREES = 0.05
WEATHER_WIND_CACHE_TTL_SECONDS = 15 * 60
WEATHER_WIND_CACHE_MAX_SIZE = 512
HISTORICAL_WIND_CACHE_TTL_SECONDS = 6 * 3600
HISTORICAL_WIND_CACHE_MAX_SIZE = 256
# MARK: - Dual-End Physiology & Telemetry SSOT Bounds (Aligned 100% with iOS PhysiologyBounds / RideMotionThresholds)
MIN_VALID_HR_BPM = 30
MAX_VALID_HR_BPM = 240
MIN_VALID_MAX_HR_BPM = 100
MAX_VALID_MAX_HR_BPM = 230
DEFAULT_MAX_HR = 190
MIN_VALID_REST_HR = 38
MAX_VALID_REST_HR = 85
DEFAULT_REST_HR = 60
FALLBACK_REST_HR = 65
MIN_HR_RESERVE_SPREAD_BPM = 15
MAX_VALID_RECOVERY_DROP_BPM = 180
MAX_VALID_SPEED_MPS = 35.0
MAX_VALID_POWER_WATTS = 2000.0
MAX_VALID_CADENCE_RPM = 220
LIVE_STATIONARY_SPEED_MPS = 0.5
OFFLINE_MOVING_SPEED_MPS = 0.7
OFFLINE_PAUSE_GAP_SECONDS = 10.0
OFFLINE_SERIES_DESPIKE_GAP_SECONDS = 15.0
OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS = 60.0
OFFLINE_HR_MAX_ACCUMULATION_GAP_SECONDS = 45.0
HR_ISOLATED_SPIKE_JUMP_BPM = 40.0
HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS = 30.0
HR_ISOLATED_ENDPOINT_SPIKE_BPM = 45.0
VALID_BIKE_TYPES = {"road", "gravel", "mountain", "commuter"}
BIKE_TYPE_CN_MAP = {
    "road": "公路车",
    "gravel": "砾石车",
    "mountain": "山地车",
    "commuter": "通勤车",
}
MAX_BG_PREGEN_QUEUE_PER_USER = 5
DEFAULT_LLM_MAX_CONCURRENCY = 2
POST_WORKOUT_RECOVERY_GRACE_SECONDS = 210.0
DEFAULT_RIDER_WEIGHT_KG = 70.0
DEFAULT_BIKE_WEIGHT_KG = 9.0
DEFAULT_RIDER_TOTAL_MASS_KG = 79.0

TTS_DEFAULT_PROVIDER = "dashscope"
DASHSCOPE_DEFAULT_WS_URL = "wss://dashscope.aliyuncs.com/api-ws/v1/inference"
COSYVOICE_DEFAULT_MODEL = "cosyvoice-v3-flash"
COSYVOICE_DEFAULT_VOICE_FEMALE = "longanhuan_v3"
COSYVOICE_DEFAULT_VOICE_MALE = "longanyang"
COSYVOICE_DEFAULT_AUDIO_FORMAT = "MP3_16000HZ_MONO_128KBPS"
COSYVOICE_DEFAULT_VOLUME = 100
COSYVOICE_DEFAULT_SPEECH_RATE = 1.12
TTS_MAX_TEXT_LENGTH = 160
TTS_UPSTREAM_TIMEOUT_SECONDS = 6.0
TTS_CACHE_MAX_ENTRIES = 300
TTS_CACHE_MAX_TEXT_LENGTH = 80
_TTS_COORD_LIKE_RE = re.compile(r"(?:纬度|经度|-?\d{1,3}\.\d{4,}|https?://)", re.IGNORECASE)
_TTS_EMOJI_RE = re.compile(
    "["
    "\U0001F1E0-\U0001F1FF"
    "\U0001F300-\U0001F5FF"
    "\U0001F600-\U0001F64F"
    "\U0001F680-\U0001F6FF"
    "\U0001F700-\U0001F77F"
    "\U0001F780-\U0001F7FF"
    "\U0001F800-\U0001F8FF"
    "\U0001F900-\U0001F9FF"
    "\U0001FA00-\U0001FA6F"
    "\U0001FA70-\U0001FAFF"
    "\U00002600-\U000027BF"
    "\U00002300-\U000023FF"
    "\U00002B50\U00002B55\U0000200D\U0000FE0E\U0000FE0F"
    "]+",
    flags=re.UNICODE,
)

_backup_lock = threading.Lock()
_backup_user_locks: dict[str, threading.Lock] = {}
_backup_executor = ThreadPoolExecutor(max_workers=2, thread_name_prefix="velopro-backup")
_pending_backup_futures: dict[str, Future[Path | None]] = {}
_user_lifecycle_lock = threading.Lock()
_last_backup_at_by_user: dict[str, datetime] = {}
_tts_cache_lock = threading.Lock()
_tts_cache_entry_count: int | None = None
_tts_cache_tracked_dir: Path | None = None

_storage_ready_lock = threading.Lock()
_storage_ready_cache: dict[str, tuple[int, int]] = {}
_STORAGE_READY_CACHE_MAX_SIZE = 4096

_gear_token_cache_lock = threading.Lock()
_gear_token_cache: OrderedDict[tuple[str, str, int, int, str], str | None] = OrderedDict()
_GEAR_TOKEN_CACHE_MAX_SIZE = 512

_live_wind_cache_lock = threading.Lock()
_live_wind_cache: OrderedDict[tuple[int, int], tuple[float, dict[str, Any]]] = OrderedDict()
_historical_wind_cache_lock = threading.Lock()
_historical_wind_cache: OrderedDict[tuple[int, int, str, str, str], tuple[float, list[dict[str, Any]]]] = OrderedDict()

_shared_llm_http_client: httpx.AsyncClient | None = None
_shared_llm_http_client_loop: asyncio.AbstractEventLoop | None = None

_UNSET: Any = object()


@dataclass(frozen=True)
class UserStoragePaths:
    user_id: str
    root_dir: Path
    db_path: Path
    tracks_dir: Path
    backups_dir: Path


def get_data_dir() -> Path:
    return Path(os.environ.get("VELOPRO_DATA_DIR", str(DATA_DIR)))


def get_users_dir() -> Path:
    return get_data_dir() / "users"


def get_tts_cache_dir() -> Path:
    return get_data_dir() / "tts_cache"


def validate_user_id(raw_user_id: str | None) -> str:
    """Validate X-User-Id header against ^u_[a-z0-9]{8,24}$; fallback to 'default' when omitted."""
    if raw_user_id is None:
        return DEFAULT_USER_ID
    cleaned = raw_user_id.strip()
    if not cleaned:
        return DEFAULT_USER_ID
    if not USER_ID_PATTERN.fullmatch(cleaned):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid X-User-Id format",
        )
    return cleaned


def get_user_storage_paths(user_id: str) -> UserStoragePaths:
    if user_id != DEFAULT_USER_ID and not USER_ID_PATTERN.fullmatch(user_id):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid X-User-Id format",
        )
    users_root = get_users_dir().resolve()
    root_dir = (users_root / user_id).resolve()
    if root_dir.parent != users_root:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid X-User-Id path",
        )
    return UserStoragePaths(
        user_id=user_id,
        root_dir=root_dir,
        db_path=root_dir / "velopro.db",
        tracks_dir=root_dir / "tracks",
        backups_dir=root_dir / "backups",
    )


def resolve_user_id(
    x_user_id: Annotated[str | None, Header(alias="X-User-Id")] = None,
) -> str:
    return validate_user_id(x_user_id)


def format_iso8601_utc(dt: datetime) -> str:
    """Format a datetime as UTC ISO-8601 without fractional seconds (Swift .iso8601 compatible)."""
    if dt.tzinfo is None:
        utc_dt = dt.replace(tzinfo=timezone.utc)
    else:
        utc_dt = dt.astimezone(timezone.utc)
    return utc_dt.replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def format_iso8601_utc_millis(dt: datetime) -> str:
    """Format a datetime as UTC ISO-8601 preserving millisecond precision when non-zero."""
    if dt.tzinfo is None:
        utc_dt = dt.replace(tzinfo=timezone.utc)
    else:
        utc_dt = dt.astimezone(timezone.utc)
    ms = utc_dt.microsecond // 1000
    if ms > 0:
        return utc_dt.strftime("%Y-%m-%dT%H:%M:%S") + f".{ms:03d}Z"
    return utc_dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso8601_utc(raw: str) -> str:
    """Parse an ISO-8601 timestamp string and normalize to UTC ISO-8601 without fractional seconds."""
    cleaned = raw.strip()
    if not cleaned:
        raise ValueError("Empty timestamp")
    if cleaned.endswith("Z") or cleaned.endswith("z"):
        cleaned = cleaned[:-1] + "+00:00"
    parsed = datetime.fromisoformat(cleaned)
    return format_iso8601_utc(parsed)


def utc_now_iso() -> str:
    return format_iso8601_utc(datetime.now(timezone.utc))


def configure_sqlite_connection(conn: sqlite3.Connection, *, enable_wal: bool = False) -> None:
    if enable_wal:
        conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA synchronous=NORMAL;")
    conn.execute("PRAGMA busy_timeout=5000;")
    conn.execute("PRAGMA foreign_keys=ON;")


def invalidate_user_storage_ready_cache(paths: UserStoragePaths | None = None) -> None:
    with _storage_ready_lock:
        if paths is None:
            _storage_ready_cache.clear()
        else:
            _storage_ready_cache.pop(str(paths.db_path.resolve()), None)


def _invalidate_gear_token_cache_for_user(user_id: str | None = None) -> None:
    with _gear_token_cache_lock:
        if user_id is None:
            _gear_token_cache.clear()
            return
        stale_keys = [k for k in _gear_token_cache if k[0] == user_id]
        for k in stale_keys:
            _gear_token_cache.pop(k, None)


def normalize_ride_id(raw_id: str | uuid.UUID) -> str:
    try:
        parsed = raw_id if isinstance(raw_id, uuid.UUID) else uuid.UUID(str(raw_id))
    except ValueError as exc:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid ride_id UUID format",
        ) from exc
    return str(parsed).upper()


def ensure_user_storage_ready(user_id: str) -> UserStoragePaths:
    paths = get_user_storage_paths(user_id)
    cache_key = str(paths.db_path.resolve())
    try:
        st = paths.db_path.stat()
    except OSError:
        st = None

    if st is not None and st.st_size > 0:
        with _storage_ready_lock:
            cached_identity = _storage_ready_cache.get(cache_key)
        if (
            cached_identity == (st.st_dev, st.st_ino)
            and paths.tracks_dir.is_dir()
            and paths.backups_dir.is_dir()
        ):
            return paths
    elif st is None:
        with _storage_ready_lock:
            _storage_ready_cache.pop(cache_key, None)

    paths.root_dir.mkdir(parents=True, exist_ok=True)
    paths.tracks_dir.mkdir(parents=True, exist_ok=True)
    paths.backups_dir.mkdir(parents=True, exist_ok=True)

    with closing(sqlite3.connect(paths.db_path)) as conn:
        configure_sqlite_connection(conn, enable_wal=True)
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS rides (
                id TEXT PRIMARY KEY,
                title TEXT NOT NULL,
                start_date TEXT NOT NULL,
                end_date TEXT NOT NULL,
                total_distance REAL NOT NULL,
                moving_time REAL NOT NULL,
                elapsed_time REAL NOT NULL,
                total_elevation_gain REAL NOT NULL,
                total_elevation_loss REAL NOT NULL,
                average_moving_speed REAL NOT NULL,
                max_speed REAL NOT NULL,
                average_heart_rate INTEGER,
                max_heart_rate INTEGER,
                average_power REAL,
                max_power REAL,
                active_calories REAL NOT NULL,
                heart_rate_zone_seconds TEXT NOT NULL,
                track_point_count INTEGER NOT NULL DEFAULT 0,
                updated_at TEXT NOT NULL,
                synced_at TEXT NOT NULL
            );
            """
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_rides_start_date ON rides (start_date DESC);"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_rides_updated_at ON rides (updated_at);"
        )

        # 幂等表迁移：平滑补充新增字段，绝不破坏已有数据库
        existing_columns = {
            row[1] for row in conn.execute("PRAGMA table_info(rides);").fetchall()
        }
        if "normalized_power_watts" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN normalized_power_watts REAL;")
        if "healthkit_workout_uuid" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN healthkit_workout_uuid TEXT;")
        if "location_name" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN location_name TEXT;")
        if "average_cadence" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN average_cadence INTEGER;")
        if "max_cadence" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN max_cadence INTEGER;")
        if "import_algorithm_version" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN import_algorithm_version INTEGER;")
        if "synced_at" not in existing_columns:
            conn.execute("ALTER TABLE rides ADD COLUMN synced_at TEXT;")
            conn.execute(
                "UPDATE rides SET synced_at = COALESCE(NULLIF(updated_at, ''), ?) WHERE synced_at IS NULL OR synced_at = '';",
                (utc_now_iso(),),
            )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_rides_synced_at ON rides (synced_at);"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_rides_hk_uuid ON rides (healthkit_workout_uuid);"
        )

        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS ignored_healthkit_uuids (
                uuid TEXT PRIMARY KEY,
                created_at TEXT NOT NULL
            );
            """
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS deleted_rides (
                ride_id TEXT PRIMARY KEY,
                deleted_at TEXT NOT NULL
            );
            """
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_deleted_rides_deleted_at ON deleted_rides (deleted_at);"
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS ride_ai_reports (
                ride_id TEXT PRIMARY KEY,
                ride_updated_at TEXT NOT NULL,
                model TEXT NOT NULL,
                report_json TEXT NOT NULL,
                generated_at TEXT NOT NULL,
                schema_version INTEGER NOT NULL DEFAULT 1,
                context_fingerprint TEXT NOT NULL DEFAULT ''
            );
            """
        )
        report_columns = {
            row[1] for row in conn.execute("PRAGMA table_info(ride_ai_reports);").fetchall()
        }
        if "schema_version" not in report_columns:
            conn.execute(
                "ALTER TABLE ride_ai_reports ADD COLUMN schema_version INTEGER NOT NULL DEFAULT 1;"
            )
        if "context_fingerprint" not in report_columns:
            conn.execute(
                "ALTER TABLE ride_ai_reports ADD COLUMN context_fingerprint TEXT NOT NULL DEFAULT '';"
            )

        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS user_profile (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                max_hr INTEGER,
                rest_hr INTEGER,
                max_hr_locked INTEGER NOT NULL DEFAULT 0,
                rest_hr_locked INTEGER NOT NULL DEFAULT 0,
                bike_type TEXT,
                rider_weight_kg REAL,
                bike_weight_kg REAL,
                cadence_sensor_name TEXT,
                cadence_sensor_battery INTEGER,
                cadence_sensor_battery_updated_at TEXT,
                di2_device_name TEXT,
                di2_battery INTEGER,
                di2_battery_updated_at TEXT,
                di2_drivetrain_json TEXT,
                updated_at TEXT NOT NULL
            );
            """
        )
        profile_columns = {
            row[1] for row in conn.execute("PRAGMA table_info(user_profile);").fetchall()
        }
        if "bike_type" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN bike_type TEXT;")
        if "rider_weight_kg" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN rider_weight_kg REAL;")
        if "bike_weight_kg" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN bike_weight_kg REAL;")
        if "max_hr_locked" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN max_hr_locked INTEGER NOT NULL DEFAULT 0;")
        if "rest_hr_locked" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN rest_hr_locked INTEGER NOT NULL DEFAULT 0;")
        if "cadence_sensor_name" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN cadence_sensor_name TEXT;")
        if "cadence_sensor_battery" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN cadence_sensor_battery INTEGER;")
        if "cadence_sensor_battery_updated_at" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN cadence_sensor_battery_updated_at TEXT;")
        if "di2_device_name" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN di2_device_name TEXT;")
        if "di2_battery" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN di2_battery INTEGER;")
        if "di2_battery_updated_at" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN di2_battery_updated_at TEXT;")
        if "di2_drivetrain_json" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN di2_drivetrain_json TEXT;")
        if "updated_at" not in profile_columns:
            conn.execute("ALTER TABLE user_profile ADD COLUMN updated_at TEXT;")
            conn.execute(
                "UPDATE user_profile SET updated_at = ? WHERE updated_at IS NULL OR updated_at = '';",
                (utc_now_iso(),),
            )
        conn.commit()
    try:
        st_after = paths.db_path.stat()
        if st_after.st_size > 0:
            with _storage_ready_lock:
                if len(_storage_ready_cache) >= _STORAGE_READY_CACHE_MAX_SIZE:
                    _storage_ready_cache.clear()
                _storage_ready_cache[cache_key] = (st_after.st_dev, st_after.st_ino)
    except OSError:
        pass
    return paths


def get_existing_user_storage_ready(user_id: str) -> UserStoragePaths | None:
    """Return initialized storage paths ONLY if the user's SQLite DB already exists on disk."""
    paths = get_user_storage_paths(user_id)
    if not paths.db_path.exists():
        return None
    return ensure_user_storage_ready(user_id)


@contextmanager
def get_user_db(paths: UserStoragePaths) -> Iterator[sqlite3.Connection]:
    conn = sqlite3.connect(paths.db_path, check_same_thread=False)
    conn.row_factory = sqlite3.Row
    configure_sqlite_connection(conn)
    try:
        yield conn
    finally:
        conn.close()


@contextmanager
def _write_transaction(paths: UserStoragePaths) -> Iterator[sqlite3.Connection]:
    """Open a SQLite connection inside an explicit BEGIN IMMEDIATE write transaction."""
    conn = sqlite3.connect(paths.db_path, check_same_thread=False, isolation_level=None)
    conn.row_factory = sqlite3.Row
    configure_sqlite_connection(conn)
    conn.execute("BEGIN IMMEDIATE;")
    try:
        yield conn
        if conn.in_transaction:
            conn.execute("COMMIT;")
    except BaseException:
        if conn.in_transaction:
            try:
                conn.execute("ROLLBACK;")
            except sqlite3.Error:
                pass
        raise
    finally:
        conn.close()


@contextmanager
def _read_snapshot_db(paths: UserStoragePaths) -> Iterator[sqlite3.Connection]:
    """Open a consistent SQLite WAL read transaction so multi-table reads share one snapshot."""
    conn = sqlite3.connect(paths.db_path, check_same_thread=False, isolation_level=None)
    conn.row_factory = sqlite3.Row
    configure_sqlite_connection(conn)
    conn.execute("BEGIN;")
    try:
        yield conn
    finally:
        if conn.in_transaction:
            try:
                conn.execute("ROLLBACK;")
            except sqlite3.Error:
                pass
        conn.close()


def _next_tx_sync_timestamp(conn: sqlite3.Connection) -> str:
    """Assign a monotonic UTC sync cursor timestamp inside an active BEGIN IMMEDIATE transaction."""
    now_iso = utc_now_iso()
    row = conn.execute(
        """
        SELECT MAX(ts) AS max_ts FROM (
            SELECT MAX(synced_at) AS ts FROM rides
            UNION ALL
            SELECT MAX(deleted_at) AS ts FROM deleted_rides
        );
        """
    ).fetchone()
    prev_max = str(row["max_ts"]) if (row is not None and row["max_ts"]) else ""
    if prev_max and prev_max > now_iso:
        return prev_max
    return now_iso


def cleanup_orphan_track_files(paths: UserStoragePaths) -> int:
    """清理单用户 tracks/ 中无主孤儿 .json.gz 文件。"""
    if not paths.tracks_dir.exists() or not paths.db_path.exists():
        return 0
    with get_user_db(paths) as conn:
        rows = conn.execute("SELECT id FROM rides;").fetchall()
    valid_ids = {row["id"] for row in rows}

    removed_count = 0
    suffix = ".json.gz"
    for file_path in paths.tracks_dir.glob(f"*{suffix}"):
        ride_id_stem = file_path.name[: -len(suffix)]
        if ride_id_stem not in valid_ids:
            file_path.unlink(missing_ok=True)
            removed_count += 1

    if removed_count > 0:
        logger.info(
            "Cleaned up %d orphan track file(s) for user %s",
            removed_count,
            paths.user_id,
        )
    return removed_count


def _cleanup_old_backups(backups_dir: Path, now_utc: datetime) -> None:
    if not backups_dir.exists():
        return
    cutoff_date = (now_utc - timedelta(days=BACKUP_RETENTION_DAYS)).date()
    for backup_file in backups_dir.glob("velopro_*.db"):
        stem = backup_file.stem
        date_part = stem.removeprefix("velopro_")
        try:
            file_date = datetime.strptime(date_part, "%Y%m%d").date()
        except ValueError:
            file_date = datetime.fromtimestamp(backup_file.stat().st_mtime, tz=timezone.utc).date()
        if file_date < cutoff_date:
            backup_file.unlink(missing_ok=True)
            logger.info("Removed expired backup file: %s", backup_file)


def _get_user_backup_lock(user_id: str) -> threading.Lock:
    with _backup_lock:
        lock = _backup_user_locks.get(user_id)
        if lock is None:
            lock = threading.Lock()
            _backup_user_locks[user_id] = lock
        return lock


def run_rolling_backup_if_needed(paths: UserStoragePaths, force: bool = False) -> Path | None:
    """使用 sqlite3.Connection.backup() 对单用户库执行在线热备份，并清理超过 7 天的旧备份。"""
    if not paths.db_path.exists():
        return None

    user_lock = _get_user_backup_lock(paths.user_id)
    with user_lock:
        if not paths.db_path.exists():
            return None

        now_utc = datetime.now(timezone.utc)
        with _backup_lock:
            last_backup_at = _last_backup_at_by_user.get(paths.user_id)
        if (
            not force
            and last_backup_at is not None
            and (now_utc - last_backup_at).total_seconds() < BACKUP_INTERVAL_SECONDS
        ):
            return None

        paths.backups_dir.mkdir(parents=True, exist_ok=True)
        date_str = now_utc.strftime("%Y%m%d")
        target_path = paths.backups_dir / f"velopro_{date_str}.db"
        tmp_path = paths.backups_dir / f".velopro_{date_str}.{uuid.uuid4().hex}.tmp"

        try:
            with closing(sqlite3.connect(paths.db_path, check_same_thread=False)) as src_conn:
                src_conn.execute("PRAGMA busy_timeout=5000;")
                with closing(sqlite3.connect(tmp_path, check_same_thread=False)) as dst_conn:
                    src_conn.backup(dst_conn)
            os.replace(tmp_path, target_path)
            with _backup_lock:
                _last_backup_at_by_user[paths.user_id] = now_utc
            _cleanup_old_backups(paths.backups_dir, now_utc)
            logger.info(
                "Completed online SQLite hot backup for user %s: %s",
                paths.user_id,
                target_path.name,
            )
            return target_path
        except Exception:
            logger.exception("Failed to run online SQLite hot backup for user %s", paths.user_id)
            return None
        finally:
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)


def schedule_rolling_backup_if_needed(paths: UserStoragePaths, force: bool = False) -> None:
    """非阻塞调度单用户 SQLite 在线热备份到后台线程池，避免阻塞在线请求热路径或 asyncio 事件循环。"""
    if not paths.db_path.exists():
        return
    now_utc = datetime.now(timezone.utc)
    with _backup_lock:
        if not force:
            last_backup_at = _last_backup_at_by_user.get(paths.user_id)
            if (
                last_backup_at is not None
                and (now_utc - last_backup_at).total_seconds() < BACKUP_INTERVAL_SECONDS
            ):
                return
        existing = _pending_backup_futures.get(paths.user_id)
        if existing is not None and not existing.done():
            return

        def _run_and_clear() -> Path | None:
            try:
                return run_rolling_backup_if_needed(paths, force=force)
            finally:
                with _backup_lock:
                    cur = _pending_backup_futures.get(paths.user_id)
                    if cur is fut:
                        _pending_backup_futures.pop(paths.user_id, None)

        fut: Future[Path | None] = _backup_executor.submit(_run_and_clear)
        _pending_backup_futures[paths.user_id] = fut


def wait_pending_backups(user_id: str | None = None, timeout: float = 5.0) -> None:
    """等待已调度的后台热备任务收敛（用于用户清空/删除防竞态或系统状态检查）。"""
    with _backup_lock:
        if user_id is not None:
            fut = _pending_backup_futures.get(user_id)
            targets = [fut] if fut is not None else []
        else:
            targets = list(_pending_backup_futures.values())
    for fut in targets:
        try:
            fut.result(timeout=timeout)
        except Exception:
            pass


def verify_api_key(
    x_api_key: Annotated[str | None, Header(alias="X-API-Key")] = None,
) -> None:
    expected_key = os.environ.get("VELOPRO_API_KEY", "").strip()
    if not expected_key or not x_api_key:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or missing API key",
        )
    if not hmac.compare_digest(x_api_key.strip(), expected_key):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or missing API key",
        )


def list_existing_user_ids() -> list[str]:
    users_root = get_users_dir()
    if not users_root.exists():
        return []
    user_ids: list[str] = []
    for entry in sorted(users_root.iterdir(), key=lambda item: item.name):
        if not entry.is_dir():
            continue
        if entry.name == DEFAULT_USER_ID or USER_ID_PATTERN.fullmatch(entry.name):
            user_ids.append(entry.name)
    return user_ids


def _get_max_request_body_bytes() -> int:
    return _env_int(
        "MAX_REQUEST_BODY_BYTES",
        default=DEFAULT_MAX_REQUEST_BODY_BYTES,
        lower=256,
        upper=512 * 1024 * 1024,
        require_positive=True,
    )


def _get_max_track_decompressed_bytes() -> int:
    return _env_int(
        "MAX_TRACK_DECOMPRESSED_BYTES",
        default=DEFAULT_MAX_TRACK_DECOMPRESSED_BYTES,
        lower=256,
        upper=512 * 1024 * 1024,
        require_positive=True,
    )


class _GzipDecompressionLimitError(ValueError):
    """Raised when a gzip stream exceeds the configured decompressed byte cap."""


def decompress_gzip_file_bounded(path: Path, max_bytes: int | None = None) -> bytes:
    """Stream-decompress a gzip file with a hard upper bound on decompressed bytes."""
    limit = max_bytes if max_bytes is not None else _get_max_track_decompressed_bytes()
    buf = bytearray()
    chunk_size = 65536
    with gzip.open(path, "rb") as gz:
        while True:
            remaining = limit - len(buf)
            chunk = gz.read(min(chunk_size, remaining + 1))
            if not chunk:
                break
            if len(buf) + len(chunk) > limit:
                raise _GzipDecompressionLimitError(
                    f"Decompressed payload exceeds limit of {limit} bytes"
                )
            buf.extend(chunk)
    return bytes(buf)


def _assert_finite_nested(value: Any) -> Any:
    """Recursively reject NaN / Infinity floats in untyped JSON containers."""
    if isinstance(value, float):
        if not math.isfinite(value):
            raise ValueError("Non-finite float values (NaN/Infinity) are not allowed")
        return value
    if isinstance(value, dict):
        for k, v in value.items():
            _assert_finite_nested(k)
            _assert_finite_nested(v)
    elif isinstance(value, (list, tuple)):
        for item in value:
            _assert_finite_nested(item)
    return value


def _finite_float_or_default(value: Any, default: float = 0.0) -> float:
    parsed = _safe_float(value)
    return parsed if parsed is not None else default


def _startup_bootstrap_dirs_sync() -> None:
    get_data_dir().mkdir(parents=True, exist_ok=True)
    get_users_dir().mkdir(parents=True, exist_ok=True)
    get_tts_cache_dir().mkdir(parents=True, exist_ok=True)
    ensure_admin_meta_db()


def _maintain_single_user_sync(user_id: str) -> None:
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        return
    cleanup_orphan_track_files(paths)
    run_rolling_backup_if_needed(paths, force=False)


async def _startup_maintenance_background(stop_event: asyncio.Event) -> None:
    """Run non-blocking, cancellable, rate-limited startup maintenance after server readiness."""
    try:
        # Yield immediately so ASGI lifespan reaches `yield` before any heavy disk I/O runs.
        await asyncio.sleep(0)
        if stop_event.is_set():
            return
        await asyncio.to_thread(_cleanup_stale_tts_cache_threadsafe)
        user_ids = await asyncio.to_thread(list_existing_user_ids)
        for user_id in user_ids:
            if stop_event.is_set():
                return
            try:
                await asyncio.to_thread(_maintain_single_user_sync, user_id)
            except asyncio.CancelledError:
                raise
            except Exception:
                logger.exception("Failed background startup maintenance for user %s", user_id)
            if stop_event.is_set():
                return
            await asyncio.sleep(0.05)
    except asyncio.CancelledError:
        return


def _cleanup_stale_tts_cache_threadsafe() -> None:
    with _tts_cache_lock:
        _cleanup_stale_tts_cache_locked()


class _RequestBodyTooLargeError(BaseException):
    pass


class RequestBodyLimitMiddleware:
    """Pure ASGI middleware enforcing a streaming request body byte cap (including chunked requests)."""

    def __init__(self, app_asgi: Any) -> None:
        self.app = app_asgi

    async def __call__(self, scope: dict[str, Any], receive: Any, send: Any) -> None:
        if scope.get("type") != "http":
            await self.app(scope, receive, send)
            return

        limit = _get_max_request_body_bytes()
        for raw_key, raw_val in scope.get("headers") or ():
            if raw_key.lower() == b"content-length":
                val_str = raw_val.decode("latin-1", errors="ignore").strip()
                if val_str.isdigit() and int(val_str) > limit:
                    resp = JSONResponse(
                        status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                        content={"detail": f"Request body exceeds limit of {limit} bytes"},
                    )
                    await resp(scope, receive, send)
                    return
                break

        received_bytes = 0
        response_started = False

        async def limited_receive() -> dict[str, Any]:
            nonlocal received_bytes
            message = await receive()
            if message.get("type") == "http.request":
                chunk = message.get("body") or b""
                received_bytes += len(chunk)
                if received_bytes > limit:
                    raise _RequestBodyTooLargeError()
            return message

        async def tracking_send(message: dict[str, Any]) -> None:
            nonlocal response_started
            if message.get("type") == "http.response.start":
                response_started = True
            await send(message)

        try:
            await self.app(scope, limited_receive, tracking_send)
        except _RequestBodyTooLargeError:
            if not response_started:
                resp = JSONResponse(
                    status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                    content={"detail": f"Request body exceeds limit of {limit} bytes"},
                )
                await resp(scope, receive, send)


@asynccontextmanager
async def lifespan(_app: FastAPI):
    global _shared_llm_http_client, _shared_llm_http_client_loop
    await asyncio.to_thread(_startup_bootstrap_dirs_sync)

    api_key = os.environ.get("VELOPRO_API_KEY", "").strip()
    if not api_key:
        logger.warning(
            "VELOPRO_API_KEY is NOT set! All /api/* endpoints will reject requests with 401 until VELOPRO_API_KEY is configured."
        )
    else:
        logger.info("VeloPro multi-user sync server initialized. Users directory: %s", get_users_dir())

    if not get_admin_password():
        logger.warning(
            "ADMIN_PASSWORD is NOT set! All /api/admin/* endpoints will fail closed with 503 until ADMIN_PASSWORD is configured."
        )

    running_loop = asyncio.get_running_loop()
    _shared_llm_http_client = httpx.AsyncClient(
        limits=httpx.Limits(
            max_connections=16,
            max_keepalive_connections=8,
            keepalive_expiry=60.0,
        )
    )
    _shared_llm_http_client_loop = running_loop

    await _analysis_scheduler.start(running_loop)
    maintenance_stop_event = asyncio.Event()
    maintenance_task = asyncio.create_task(_startup_maintenance_background(maintenance_stop_event))
    try:
        yield
    finally:
        maintenance_stop_event.set()
        if not maintenance_task.done():
            maintenance_task.cancel()
        try:
            await maintenance_task
        except asyncio.CancelledError:
            pass
        await _batch_regen_manager.stop()
        await _analysis_scheduler.stop()
        client_to_close = _shared_llm_http_client
        _shared_llm_http_client = None
        _shared_llm_http_client_loop = None
        if client_to_close is not None:
            try:
                await client_to_close.aclose()
            except Exception:
                pass
        await asyncio.to_thread(wait_pending_backups, None, 5.0)


app = FastAPI(
    title="VeloPro Sync Server",
    version="3.0.0",
    lifespan=lifespan,
)
app.add_middleware(GZipMiddleware, minimum_size=1024)
app.add_middleware(RequestBodyLimitMiddleware)


def _sanitize_validation_json(value: Any) -> Any:
    if isinstance(value, float):
        if math.isnan(value):
            return "NaN"
        if math.isinf(value):
            return "Infinity" if value > 0 else "-Infinity"
        return value
    if isinstance(value, dict):
        return {str(k): _sanitize_validation_json(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_sanitize_validation_json(item) for item in value]
    return value


@app.exception_handler(RequestValidationError)
async def _velo_request_validation_exception_handler(
    _request: Request,
    exc: RequestValidationError,
) -> JSONResponse:
    safe_errors = _sanitize_validation_json(exc.errors())
    return JSONResponse(
        status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
        content={"detail": jsonable_encoder(safe_errors)},
    )


# MARK: - Pydantic Schemas (Aligned with iOS RideUploadPayload & TrackPoint)


class TrackPointModel(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    timestamp: datetime
    latitude: float
    longitude: float
    altitude: float
    horizontalAccuracy: float
    speed: float
    heartRate: int | None = None
    estimatedPower: float = 0.0
    powerSource: str | None = None
    grade: float = 0.0
    distanceFromStart: float = 0.0
    cadence: int | None = None
    frontGearIndex: int | None = None
    rearGearIndex: int | None = None
    frontGearTeeth: int | None = None
    rearGearTeeth: int | None = None


def _is_short_excluded_ride(
    total_distance: float,
    moving_time: float,
    track_point_count: int = 1,
) -> bool:
    """与 iOS `RideRecord.shouldExcludeFromCloudSync` 唯一对齐的短测试记录过滤判定。"""
    safe_dist = float(total_distance or 0.0)
    safe_move = float(moving_time or 0.0)
    safe_pts = int(track_point_count or 0)
    return (safe_dist < 50.0 and safe_move < 15.0) or (safe_dist < 50.0 and safe_pts <= 0)


RIDES_INSERT_COLUMNS: tuple[str, ...] = (
    "id",
    "title",
    "start_date",
    "end_date",
    "total_distance",
    "moving_time",
    "elapsed_time",
    "total_elevation_gain",
    "total_elevation_loss",
    "average_moving_speed",
    "max_speed",
    "average_heart_rate",
    "max_heart_rate",
    "average_power",
    "max_power",
    "normalized_power_watts",
    "active_calories",
    "heart_rate_zone_seconds",
    "average_cadence",
    "max_cadence",
    "track_point_count",
    "healthkit_workout_uuid",
    "location_name",
    "import_algorithm_version",
    "updated_at",
    "synced_at",
)

USER_PROFILE_COLUMNS: tuple[str, ...] = (
    "max_hr",
    "rest_hr",
    "max_hr_locked",
    "rest_hr_locked",
    "bike_type",
    "rider_weight_kg",
    "bike_weight_kg",
    "cadence_sensor_name",
    "cadence_sensor_battery",
    "cadence_sensor_battery_updated_at",
    "di2_device_name",
    "di2_battery",
    "di2_battery_updated_at",
    "di2_drivetrain_json",
    "updated_at",
)


def _insert_ride_row(
    conn: sqlite3.Connection,
    row_values: dict[str, Any],
    *,
    upsert_on_conflict: bool = False,
) -> None:
    """统一收口 `rides` 表 25 列插入/更新映射（唯一 SQL 列映射源，杜绝新增列漏改）。"""
    cols_sql = ", ".join(RIDES_INSERT_COLUMNS)
    placeholders = ", ".join("?" for _ in RIDES_INSERT_COLUMNS)
    params = tuple(row_values.get(col) for col in RIDES_INSERT_COLUMNS)
    if upsert_on_conflict:
        update_clauses: list[str] = []
        for col in RIDES_INSERT_COLUMNS:
            if col == "id":
                continue
            if col == "track_point_count":
                update_clauses.append(
                    "track_point_count = CASE WHEN excluded.track_point_count > 0 THEN excluded.track_point_count ELSE rides.track_point_count END"
                )
            elif col in ("healthkit_workout_uuid", "location_name", "import_algorithm_version"):
                update_clauses.append(f"{col} = COALESCE(excluded.{col}, rides.{col})")
            else:
                update_clauses.append(f"{col} = excluded.{col}")
        sql = f"INSERT INTO rides ({cols_sql}) VALUES ({placeholders}) ON CONFLICT(id) DO UPDATE SET {', '.join(update_clauses)};"
    else:
        sql = f"INSERT INTO rides ({cols_sql}) VALUES ({placeholders});"
    conn.execute(sql, params)


def _env_str(*names: str, default: str = "") -> str:
    for name in names:
        val = os.environ.get(name, "").strip()
        if val:
            return val
    return default


def _env_int(
    *names: str,
    default: int,
    lower: int | None = None,
    upper: int | None = None,
    require_positive: bool = False,
) -> int:
    raw = _env_str(*names)
    if not raw:
        return default
    try:
        parsed = int(raw)
    except ValueError:
        return default
    if require_positive and parsed <= 0:
        return default
    if lower is not None:
        parsed = max(lower, parsed)
    if upper is not None:
        parsed = min(upper, parsed)
    return parsed


def _env_float(
    *names: str,
    default: float,
    lower: float | None = None,
    upper: float | None = None,
    require_positive: bool = False,
    strict_bounds: bool = False,
) -> float:
    raw = _env_str(*names)
    if not raw:
        return default
    try:
        parsed = float(raw)
    except ValueError:
        return default
    if not math.isfinite(parsed) or (require_positive and parsed <= 0.0):
        return default
    if strict_bounds:
        if (lower is not None and parsed < lower) or (upper is not None and parsed > upper):
            return default
        return parsed
    if lower is not None:
        parsed = max(lower, parsed)
    if upper is not None:
        parsed = min(upper, parsed)
    return parsed


def _sanitize_power_source(raw: Any) -> str | None:
    return raw if raw in ("estimated", "meter") else None


def _build_ride_row_from_metrics(
    *,
    ride_id: str,
    title: str,
    metrics: dict[str, Any],
    track_point_count: int,
    location_name: str | None = None,
    healthkit_workout_uuid: str | None = None,
    import_algorithm_version: int | None = None,
    updated_at: str,
    synced_at: str,
) -> dict[str, Any]:
    zones_val = metrics.get("heart_rate_zone_seconds")
    zones_json = (
        zones_val
        if isinstance(zones_val, str)
        else json.dumps(zones_val or {}, ensure_ascii=False)
    )
    return {
        "id": ride_id,
        "title": title,
        "start_date": metrics["start_date"],
        "end_date": metrics["end_date"],
        "total_distance": metrics["total_distance"],
        "moving_time": metrics["moving_time"],
        "elapsed_time": metrics["elapsed_time"],
        "total_elevation_gain": metrics["total_elevation_gain"],
        "total_elevation_loss": metrics["total_elevation_loss"],
        "average_moving_speed": metrics["average_moving_speed"],
        "max_speed": metrics["max_speed"],
        "average_heart_rate": metrics["average_heart_rate"],
        "max_heart_rate": metrics["max_heart_rate"],
        "average_power": metrics["average_power"],
        "max_power": metrics["max_power"],
        "normalized_power_watts": metrics["normalized_power_watts"],
        "active_calories": metrics["active_calories"],
        "heart_rate_zone_seconds": zones_json,
        "average_cadence": metrics["average_cadence"],
        "max_cadence": metrics["max_cadence"],
        "track_point_count": track_point_count,
        "healthkit_workout_uuid": healthkit_workout_uuid,
        "location_name": location_name,
        "import_algorithm_version": import_algorithm_version,
        "updated_at": updated_at,
        "synced_at": synced_at,
    }


def _update_ride_row_columns(
    conn: sqlite3.Connection,
    ride_id: str,
    updates: dict[str, Any],
) -> sqlite3.Cursor:
    """统一收口 `rides` 表按列局部更新（基于 `RIDES_INSERT_COLUMNS` 白名单拼接）。"""
    valid_cols = set(RIDES_INSERT_COLUMNS) - {"id"}
    invalid = [col for col in updates if col not in valid_cols]
    if invalid:
        raise ValueError(f"Unsupported rides update columns: {invalid}")
    set_sql = ", ".join(f"{col} = ?" for col in updates.keys())
    return conn.execute(
        f"UPDATE rides SET {set_sql} WHERE id = ?;",
        (*updates.values(), ride_id),
    )


def _enqueue_bg_analysis_if_eligible(
    user_id: str,
    ride_id: str,
    total_distance: float,
    moving_time: float,
    track_point_count: int,
) -> None:
    if not _is_short_excluded_ride(total_distance, moving_time, track_point_count) and get_llm_api_key():
        _analysis_scheduler.enqueue_background_threadsafe(user_id, ride_id)


def _upsert_user_profile_row(conn: sqlite3.Connection, row_values: dict[str, Any]) -> None:
    """统一收口 `user_profile` 单行档案 UPSERT 映射（唯一 SQL 列映射源）。"""
    cols_sql = ", ".join(("id", *USER_PROFILE_COLUMNS))
    placeholders = ", ".join(("1", *("?" for _ in USER_PROFILE_COLUMNS)))
    update_sql = ", ".join(f"{col} = excluded.{col}" for col in USER_PROFILE_COLUMNS)
    params = tuple(row_values.get(col) for col in USER_PROFILE_COLUMNS)
    conn.execute(
        f"INSERT INTO user_profile ({cols_sql}) VALUES ({placeholders}) ON CONFLICT(id) DO UPDATE SET {update_sql};",
        params,
    )


def normalize_hr_zone_seconds(raw: Any) -> dict[str, float]:
    """Normalize heart rate zone durations into canonical Z1..Z5 dict."""
    canonical = {f"Z{i}": 0.0 for i in range(1, 6)}
    key_map = {
        "Z1": "Z1", "1": "Z1",
        "Z2": "Z2", "2": "Z2",
        "Z3": "Z3", "3": "Z3",
        "Z4": "Z4", "4": "Z4",
        "Z5": "Z5", "5": "Z5",
    }

    def add_entry(k: Any, v: Any) -> None:
        mapped = key_map.get(str(k).strip().upper())
        if mapped is None:
            return
        try:
            num = float(v)
        except (TypeError, ValueError):
            return
        if math.isfinite(num) and num > 0:
            canonical[mapped] += num

    if isinstance(raw, dict):
        for k, v in raw.items():
            add_entry(k, v)
    elif isinstance(raw, list):
        for idx in range(0, len(raw) - 1, 2):
            add_entry(raw[idx], raw[idx + 1])

    return canonical


class RideUploadPayloadModel(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    id: uuid.UUID
    title: str
    startDate: datetime
    endDate: datetime
    totalDistance: float
    movingTime: float
    elapsedTime: float
    totalElevationGain: float
    totalElevationLoss: float = 0.0
    averageMovingSpeed: float
    maxSpeed: float
    averageHeartRate: int | None = None
    maxHeartRate: int | None = None
    averagePower: float | None = None
    maxPower: float | None = None
    normalizedPowerWatts: float | None = None
    activeCalories: float = 0.0
    heartRateZoneSeconds: dict[str, float] | list[Any] | None = Field(default_factory=dict)
    healthKitWorkoutUUID: uuid.UUID | None = None
    importAlgorithmVersion: int | None = Field(default=None, ge=0)
    updatedAt: datetime
    trackPoints: list[TrackPointModel] = Field(
        default_factory=list,
        max_length=MAX_TRACK_POINTS_PER_RIDE,
    )
    locationName: str | None = None
    averageCadence: int | None = None
    maxCadence: int | None = None

    @field_validator("heartRateZoneSeconds")
    @classmethod
    def _validate_hr_zones_finite(cls, value: Any) -> Any:
        return _assert_finite_nested(value)


class RideUploadResponse(BaseModel):
    serverId: str
    syncedAt: str


class RideSummaryResponse(BaseModel):
    id: str
    serverId: str
    title: str
    startDate: str
    endDate: str
    totalDistance: float
    movingTime: float
    elapsedTime: float
    totalElevationGain: float
    totalElevationLoss: float
    averageMovingSpeed: float
    maxSpeed: float
    averageHeartRate: int | None = None
    maxHeartRate: int | None = None
    averagePower: float | None = None
    maxPower: float | None = None
    normalizedPowerWatts: float | None = None
    activeCalories: float
    heartRateZoneSeconds: dict[str, float]
    trackPointCount: int
    healthKitWorkoutUUID: str | None = None
    importAlgorithmVersion: int | None = None
    updatedAt: str
    syncedAt: str
    serverCursor: str | None = None
    locationName: str | None = None
    averageCadence: int | None = None
    maxCadence: int | None = None


class RideListEnvelopeResponse(BaseModel):
    rides: list[RideSummaryResponse]
    serverCursor: str
    deletedRideIds: list[str] = Field(default_factory=list)


class RideTitleUpdateRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    title: str | None = None
    locationName: str | None = None
    updatedAt: datetime | None = None


class IgnoredHealthKitRequest(BaseModel):
    uuids: list[str] = Field(default_factory=list)
    uuid: str | None = None


class IgnoredHealthKitListResponse(BaseModel):
    uuids: list[str]


class IntensityBreakdownModel(BaseModel):
    recovery: int
    aerobic: int
    tempo: int
    anaerobic: int
    recovery_minutes: float | None = None
    aerobic_minutes: float | None = None
    tempo_minutes: float | None = None
    anaerobic_minutes: float | None = None


class PaceComparisonModel(BaseModel):
    first_half_kmh: float
    second_half_kmh: float
    label: str
    first_half_hr_bpm: float | None = None
    second_half_hr_bpm: float | None = None
    speed_diff_pct: float | None = None


class QuickStatModel(BaseModel):
    label: str
    value: str
    tone: str


class BaselineDeltaModel(BaseModel):
    label: str
    value_text: str
    delta_pct: float
    direction: str
    tone: str


class CadenceVisualModel(BaseModel):
    avg_rpm: int | None = None
    max_rpm: int | None = None
    coasting_pct: float | None = None
    low_heavy_pct: float | None = None
    efficient_pct: float | None = None
    high_pct: float | None = None


class WeatherWindVisualModel(BaseModel):
    display_line: str
    is_calm: bool = False
    wind_speed_kmh: float | None = None
    cardinal_zh: str | None = None
    temperature_c: float | None = None


class RideAnalysisVisualModel(BaseModel):
    intensity_breakdown: IntensityBreakdownModel | None = None
    pace_comparison: PaceComparisonModel | None = None
    quick_stats: list[QuickStatModel]
    baseline_deltas: list[BaselineDeltaModel] = Field(default_factory=list)
    cadence_visual: CadenceVisualModel | None = None
    weather_wind: WeatherWindVisualModel | None = None


class RideAnalysisInsightModel(BaseModel):
    category: str
    headline: str
    metric: str
    metricLabel: str
    detail: str
    tone: str


class RideAnalysisNextTargetModel(BaseModel):
    title: str
    target: str
    tone: str


class RideAnalysisReportResponse(BaseModel):
    rideId: str
    userId: str
    schemaVersion: int = REPORT_SCHEMA_VERSION
    tag: str
    tagTone: str
    summary: str
    insights: list[RideAnalysisInsightModel]
    highlights: list[str]
    nextRideTarget: RideAnalysisNextTargetModel
    advice: str
    visual: RideAnalysisVisualModel
    rideUpdatedAt: str
    generatedAt: str
    model: str
    cached: bool = False
    contextFingerprint: str | None = None


def _sanitize_cadence_value(raw: Any, *, allow_zero: bool = True) -> int | None:
    if raw is None or isinstance(raw, bool):
        return None
    try:
        num = float(raw)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(num):
        return None
    val = int(round(num))
    lower = 0 if allow_zero else 1
    if lower <= val <= MAX_VALID_CADENCE_RPM:
        return val
    return None


def _sanitize_gear_int(raw: Any, *, lower: int, upper: int) -> int | None:
    if raw is None or isinstance(raw, bool):
        return None
    try:
        num = float(raw)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(num):
        return None
    val = int(round(num))
    if lower <= val <= upper:
        return val
    return None


def _sanitize_gear_fields(source: Any) -> dict[str, int | None]:
    if isinstance(source, dict):
        raw_front_idx = source.get("frontGearIndex")
        raw_rear_idx = source.get("rearGearIndex")
        raw_front_teeth = source.get("frontGearTeeth")
        raw_rear_teeth = source.get("rearGearTeeth")
    else:
        raw_front_idx = getattr(source, "frontGearIndex", None)
        raw_rear_idx = getattr(source, "rearGearIndex", None)
        raw_front_teeth = getattr(source, "frontGearTeeth", None)
        raw_rear_teeth = getattr(source, "rearGearTeeth", None)
    return {
        "frontGearIndex": _sanitize_gear_int(raw_front_idx, lower=1, upper=3),
        "rearGearIndex": _sanitize_gear_int(raw_rear_idx, lower=1, upper=13),
        "frontGearTeeth": _sanitize_gear_int(raw_front_teeth, lower=20, upper=70),
        "rearGearTeeth": _sanitize_gear_int(raw_rear_teeth, lower=9, upper=60),
    }


def _summarize_cadence_from_points(
    points: list[dict[str, Any]],
    *,
    segment_breaks: set[int] | None = None,
) -> tuple[int | None, int | None]:
    """Mirror iOS CadenceMetricsProcessor.summarize: non-zero pedaling time-weighted avg & max RPM."""
    breaks = segment_breaks or set()
    weighted_sum = 0.0
    active_seconds = 0.0
    max_rpm: int | None = None
    prev_ts: datetime | None = None

    for idx, pt in enumerate(points):
        ts = pt.get("ts")
        if idx in breaks or prev_ts is None or not isinstance(ts, datetime):
            dt = 1.0
        else:
            raw_delta = (ts - prev_ts).total_seconds()
            dt = raw_delta if (0.0 < raw_delta <= 5.0) else 1.0
        if isinstance(ts, datetime):
            prev_ts = ts

        rpm = _sanitize_cadence_value(pt.get("cadence"), allow_zero=False)
        if rpm is None:
            continue

        weighted_sum += float(rpm) * dt
        active_seconds += dt
        if max_rpm is None or rpm > max_rpm:
            max_rpm = rpm

    if active_seconds <= 0.0:
        return None, None
    avg_rpm = int(round(weighted_sum / active_seconds))
    if avg_rpm <= 0:
        return None, None
    return avg_rpm, max(max_rpm, avg_rpm) if max_rpm is not None else avg_rpm


def row_to_summary(row: sqlite3.Row, *, server_cursor: str | None = None) -> RideSummaryResponse:
    zone_raw = row["heart_rate_zone_seconds"]
    try:
        parsed_zone = json.loads(zone_raw) if zone_raw else {}
    except json.JSONDecodeError:
        parsed_zone = {}
    zone_dict = normalize_hr_zone_seconds(parsed_zone)

    ride_id = row["id"]
    row_keys = row.keys()
    location_name = row["location_name"] if "location_name" in row_keys else None
    average_cadence = (
        _sanitize_cadence_value(row["average_cadence"], allow_zero=False)
        if "average_cadence" in row_keys
        else None
    )
    max_cadence = (
        _sanitize_cadence_value(row["max_cadence"], allow_zero=False)
        if "max_cadence" in row_keys
        else None
    )
    raw_import_ver = row["import_algorithm_version"] if "import_algorithm_version" in row_keys else None
    import_algorithm_version: int | None = None
    if raw_import_ver is not None:
        try:
            parsed_ver = int(raw_import_ver)
            if parsed_ver >= 0:
                import_algorithm_version = parsed_ver
        except (TypeError, ValueError):
            import_algorithm_version = None
    return RideSummaryResponse(
        id=ride_id,
        serverId=ride_id,
        title=row["title"],
        startDate=row["start_date"],
        endDate=row["end_date"],
        totalDistance=_finite_float_or_default(row["total_distance"], 0.0),
        movingTime=_finite_float_or_default(row["moving_time"], 0.0),
        elapsedTime=_finite_float_or_default(row["elapsed_time"], 0.0),
        totalElevationGain=_finite_float_or_default(row["total_elevation_gain"], 0.0),
        totalElevationLoss=_finite_float_or_default(row["total_elevation_loss"], 0.0),
        averageMovingSpeed=_finite_float_or_default(row["average_moving_speed"], 0.0),
        maxSpeed=_finite_float_or_default(row["max_speed"], 0.0),
        averageHeartRate=row["average_heart_rate"],
        maxHeartRate=row["max_heart_rate"],
        averagePower=_safe_float(row["average_power"]),
        maxPower=_safe_float(row["max_power"]),
        normalizedPowerWatts=_safe_float(row["normalized_power_watts"]),
        activeCalories=_finite_float_or_default(row["active_calories"], 0.0),
        heartRateZoneSeconds=zone_dict,
        trackPointCount=int(row["track_point_count"] or 0),
        healthKitWorkoutUUID=row["healthkit_workout_uuid"],
        importAlgorithmVersion=import_algorithm_version,
        updatedAt=row["updated_at"],
        syncedAt=row["synced_at"],
        serverCursor=server_cursor,
        locationName=location_name,
        averageCadence=average_cadence,
        maxCadence=max_cadence,
    )


def track_file_path(paths: UserStoragePaths, ride_id: str) -> Path:
    return paths.tracks_dir / f"{ride_id}.json.gz"


def _serialize_tracks_gzip_bytes(points: list[TrackPointModel]) -> bytes:
    serialized_points: list[dict[str, Any]] = []
    for pt in points:
        item: dict[str, Any] = {
            "timestamp": format_iso8601_utc_millis(pt.timestamp),
            "latitude": round(pt.latitude, 6),
            "longitude": round(pt.longitude, 6),
            "altitude": round(pt.altitude, 1),
            "horizontalAccuracy": round(pt.horizontalAccuracy, 1),
            "speed": round(pt.speed, 2),
            "heartRate": pt.heartRate,
            "estimatedPower": round(pt.estimatedPower, 2),
            "grade": round(pt.grade, 2),
            "distanceFromStart": round(pt.distanceFromStart, 1),
        }
        if pt.powerSource in ("estimated", "meter") and pt.powerSource != "estimated":
            item["powerSource"] = pt.powerSource
        safe_cadence = _sanitize_cadence_value(pt.cadence, allow_zero=True)
        if safe_cadence is not None:
            item["cadence"] = safe_cadence
        gear_fields = _sanitize_gear_fields(pt)
        for gear_key, gear_val in gear_fields.items():
            if gear_val is not None:
                item[gear_key] = gear_val
        serialized_points.append(item)

    raw_bytes = json.dumps(serialized_points, separators=(",", ":")).encode("utf-8")
    return gzip.compress(raw_bytes, compresslevel=6)


def stage_tracks_gzip_temp(
    paths: UserStoragePaths,
    ride_id_hint: str,
    points: list[TrackPointModel],
) -> Path:
    """Serialize and write track points to a request-unique temp file prior to entering a write transaction."""
    paths.tracks_dir.mkdir(parents=True, exist_ok=True)
    compressed = _serialize_tracks_gzip_bytes(points)
    tmp_path = paths.tracks_dir / f".{ride_id_hint}.{uuid.uuid4().hex}.tmp"
    try:
        tmp_path.write_bytes(compressed)
        return tmp_path
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


# MARK: - API Routes


@app.get("/api/health", dependencies=[Depends(verify_api_key)])
def health_check(
    x_user_id: Annotated[str | None, Header(alias="X-User-Id")] = None,
) -> dict[str, str]:
    if x_user_id is not None and x_user_id.strip():
        validate_user_id(x_user_id)
    return {"status": "ok"}


# MARK: - Zero-Schema Open-Meteo Wind Proxy (/api/weather/wind)


class WeatherWindResponse(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    wind_speed_kmh: float
    wind_direction_from_deg: float
    cardinal_zh: str
    temperature_c: float | None = None
    fetched_at: str


@app.get(
    "/api/weather/wind",
    response_model=WeatherWindResponse,
    dependencies=[Depends(verify_api_key)],
)
async def get_live_weather_wind(
    lat: Annotated[float, Query(ge=-90.0, le=90.0, description="Latitude in WGS-84 degrees")],
    lon: Annotated[float, Query(ge=-180.0, le=180.0, description="Longitude in WGS-84 degrees")],
) -> WeatherWindResponse:
    if not (math.isfinite(lat) and math.isfinite(lon)):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid coordinates",
        )
    wind_payload = await _fetch_open_meteo_live_wind(lat, lon)
    if wind_payload is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Live wind data temporarily unavailable",
        )
    return WeatherWindResponse(**wind_payload)


# MARK: - Neural TTS Synthesis Endpoint (/api/tts)


class TTSSynthesizeRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    text: str = Field(..., max_length=512)
    voice: Literal["female", "male"] = "female"


def _get_dashscope_api_key() -> str:
    return _env_str("DASHSCOPE_API_KEY")


def _get_dashscope_workspace_id() -> str | None:
    return _env_str("DASHSCOPE_WORKSPACE_ID") or None


def _get_tts_provider_name() -> str:
    explicit = _env_str("TTS_PROVIDER", "VELOPRO_TTS_PROVIDER").lower()
    if explicit:
        return explicit
    return "dashscope" if _get_dashscope_api_key() else TTS_DEFAULT_PROVIDER


def _get_cosyvoice_model() -> str:
    return _env_str("COSYVOICE_MODEL", default=COSYVOICE_DEFAULT_MODEL)


def _get_cosyvoice_audio_format_name() -> str:
    raw = _env_str("COSYVOICE_AUDIO_FORMAT").upper()
    if raw and DashScopeAudioFormat is not None and hasattr(DashScopeAudioFormat, raw):
        return raw
    return COSYVOICE_DEFAULT_AUDIO_FORMAT


def _get_cosyvoice_volume() -> int:
    return _env_int("COSYVOICE_VOLUME", default=COSYVOICE_DEFAULT_VOLUME, lower=0, upper=100)


def _get_cosyvoice_speech_rate() -> float:
    return _env_float("COSYVOICE_SPEECH_RATE", default=COSYVOICE_DEFAULT_SPEECH_RATE, lower=0.5, upper=2.0)


def _get_tts_timeout_seconds() -> float:
    return _env_float(
        "TTS_TIMEOUT_SECONDS",
        "VELOPRO_TTS_TIMEOUT_SECONDS",
        default=TTS_UPSTREAM_TIMEOUT_SECONDS,
        lower=0.2,
        upper=15.0,
    )


def _sanitize_tts_text(raw_text: str) -> str:
    if raw_text is None:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="TTS text must not be empty",
        )
    no_emoji = _TTS_EMOJI_RE.sub("", raw_text)
    filtered_chars: list[str] = []
    for ch in no_emoji:
        if ch in ("\r", "\n", "\t"):
            filtered_chars.append(" ")
            continue
        category = unicodedata.category(ch)
        if category in ("Cc", "Cf", "Cs"):
            continue
        filtered_chars.append(ch)
    cleaned = re.sub(r"\s+", " ", "".join(filtered_chars)).strip()
    if not cleaned:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="TTS text must not be empty",
        )
    if len(cleaned) > TTS_MAX_TEXT_LENGTH:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"TTS text exceeds maximum length of {TTS_MAX_TEXT_LENGTH} characters",
        )
    return cleaned


def _resolve_tts_voice(raw_voice: str) -> tuple[str, str]:
    voice_key = (raw_voice or "female").strip().lower()
    if voice_key == "female":
        voice_id = (
            os.environ.get("COSYVOICE_VOICE_FEMALE", COSYVOICE_DEFAULT_VOICE_FEMALE).strip()
            or COSYVOICE_DEFAULT_VOICE_FEMALE
        )
        return voice_key, voice_id
    if voice_key == "male":
        voice_id = (
            os.environ.get("COSYVOICE_VOICE_MALE", COSYVOICE_DEFAULT_VOICE_MALE).strip()
            or COSYVOICE_DEFAULT_VOICE_MALE
        )
        return voice_key, voice_id
    raise HTTPException(
        status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
        detail="Unsupported TTS voice; expected 'female' or 'male'",
    )


def _is_tts_text_cacheable(cleaned_text: str) -> bool:
    if not cleaned_text or len(cleaned_text) > TTS_CACHE_MAX_TEXT_LENGTH:
        return False
    return _TTS_COORD_LIKE_RE.search(cleaned_text) is None


def _sanitize_tts_cache_token(raw: str, fallback: str) -> str:
    return re.sub(r"[^a-z0-9_-]", "", (raw or "").strip().lower()) or fallback


def _tts_cache_file_path(
    *,
    voice_key: str,
    provider: str,
    model: str,
    voice_id: str,
    audio_format: str = COSYVOICE_DEFAULT_AUDIO_FORMAT,
    volume: int,
    speech_rate: float,
    cleaned_text: str,
) -> Path:
    safe_provider = _sanitize_tts_cache_token(provider, "tts")
    safe_format = _sanitize_tts_cache_token(audio_format, "mp3")
    digest = hashlib.sha256(
        f"{provider}|{model}|{voice_id}|{audio_format}|{volume}|{speech_rate:.2f}|{cleaned_text}".encode("utf-8")
    ).hexdigest()
    return get_tts_cache_dir() / f"{safe_provider}_{voice_key}" / f"{safe_format}_{digest}.mp3"


def _cleanup_stale_tts_cache_locked(
    *,
    active_provider: str | None = None,
    active_audio_format: str | None = None,
) -> int:
    """无条件清扫不属于当前活跃 TTS provider 与音频格式命名空间的历史旧缓存目录/文件（含所有旧 edge_* 目录与过期格式文件）。"""
    cache_root = get_tts_cache_dir()
    if not cache_root.exists():
        return 0
    resolved_provider = active_provider if active_provider is not None else _get_tts_provider_name()
    resolved_format = active_audio_format if active_audio_format is not None else _get_cosyvoice_audio_format_name()
    safe_provider = _sanitize_tts_cache_token(resolved_provider, "tts")
    safe_format = _sanitize_tts_cache_token(resolved_format, "mp3")
    active_dirs = {f"{safe_provider}_female", f"{safe_provider}_male"}
    expected_prefix = f"{safe_format}_"
    removed_count = 0

    try:
        top_entries = list(cache_root.iterdir())
    except OSError:
        return 0

    for entry in top_entries:
        is_legacy_edge_dir = entry.is_dir() and entry.name.lower().startswith("edge_")
        if is_legacy_edge_dir or not entry.is_dir() or entry.name not in active_dirs:
            try:
                if entry.is_dir():
                    shutil.rmtree(entry, ignore_errors=True)
                else:
                    entry.unlink(missing_ok=True)
                removed_count += 1
            except OSError:
                pass
            continue

        try:
            sub_entries = list(entry.iterdir())
        except OSError:
            continue
        for child in sub_entries:
            if child.name.startswith("."):
                continue
            if not child.is_file() or child.suffix.lower() != ".mp3" or not child.name.startswith(expected_prefix):
                try:
                    if child.is_dir():
                        shutil.rmtree(child, ignore_errors=True)
                    else:
                        child.unlink(missing_ok=True)
                    removed_count += 1
                except OSError:
                    pass

    if removed_count > 0:
        logger.info(
            "Cleaned up %d stale TTS cache entry(s) outside active %s/%s namespace",
            removed_count,
            safe_provider,
            safe_format,
        )
    return removed_count


def _read_tts_cache_sync(path: Path) -> bytes | None:
    with _tts_cache_lock:
        if not path.is_file():
            return None
        try:
            data = path.read_bytes()
            if not data:
                path.unlink(missing_ok=True)
                return None
            try:
                os.utime(path, None)
            except OSError:
                pass
            return data
        except OSError:
            return None


def _count_tts_cache_entries_locked(cache_root: Path) -> int:
    if not cache_root.exists():
        return 0
    return sum(1 for _ in cache_root.glob("*/*.mp3"))


def _evict_tts_cache_lru_locked(max_entries: int = TTS_CACHE_MAX_ENTRIES) -> None:
    global _tts_cache_entry_count, _tts_cache_tracked_dir
    cache_root = get_tts_cache_dir()
    if not cache_root.exists():
        _tts_cache_entry_count = 0
        _tts_cache_tracked_dir = cache_root
        return
    _cleanup_stale_tts_cache_locked()
    entries: list[tuple[float, Path]] = []
    for mp3_path in cache_root.glob("*/*.mp3"):
        try:
            entries.append((mp3_path.stat().st_mtime, mp3_path))
        except OSError:
            continue
    overflow = len(entries) - max_entries
    if overflow <= 0:
        _tts_cache_entry_count = len(entries)
        _tts_cache_tracked_dir = cache_root
        return
    entries.sort(key=lambda item: item[0])
    removed = 0
    for _, old_path in entries[:overflow]:
        try:
            old_path.unlink(missing_ok=True)
            removed += 1
        except OSError:
            pass
    _tts_cache_entry_count = max(0, len(entries) - removed)
    _tts_cache_tracked_dir = cache_root


def _write_tts_cache_sync(path: Path, audio_bytes: bytes) -> None:
    global _tts_cache_entry_count, _tts_cache_tracked_dir
    if not audio_bytes:
        return
    with _tts_cache_lock:
        cache_root = get_tts_cache_dir()
        if _tts_cache_entry_count is None or _tts_cache_tracked_dir != cache_root:
            _tts_cache_entry_count = _count_tts_cache_entries_locked(cache_root)
            _tts_cache_tracked_dir = cache_root
        path.parent.mkdir(parents=True, exist_ok=True)
        existed = path.is_file()
        tmp_path = path.parent / f".{path.name}.{uuid.uuid4().hex}.tmp"
        try:
            tmp_path.write_bytes(audio_bytes)
            os.replace(tmp_path, path)
            if not existed:
                _tts_cache_entry_count += 1
            if _tts_cache_entry_count > TTS_CACHE_MAX_ENTRIES:
                _evict_tts_cache_lru_locked(TTS_CACHE_MAX_ENTRIES)
        finally:
            if tmp_path.exists():
                tmp_path.unlink(missing_ok=True)


_dashscope_config_lock = threading.Lock()


def _synthesize_dashscope_tts_sync(
    *,
    text: str,
    model: str,
    voice_id: str,
    audio_format: str = COSYVOICE_DEFAULT_AUDIO_FORMAT,
    volume: int,
    speech_rate: float,
    api_key: str,
    workspace_id: str | None,
    timeout_seconds: float,
) -> bytes:
    if dashscope is None or DashScopeSpeechSynthesizer is None or DashScopeAudioFormat is None:
        raise RuntimeError("dashscope package is not installed")

    audio_format_value = getattr(DashScopeAudioFormat, audio_format, None)
    if audio_format_value is None:
        raise RuntimeError(f"Unsupported DashScope audio format: {audio_format}")

    custom_ws_url = os.environ.get("DASHSCOPE_BASE_WEBSOCKET_URL", "").strip()
    synth_kwargs: dict[str, Any] = {
        "model": model,
        "voice": voice_id,
        "format": audio_format_value,
        "volume": volume,
        "speech_rate": speech_rate,
    }
    if workspace_id:
        synth_kwargs["workspace"] = workspace_id

    # 线程安全：集中加锁初始化/校验全局 dashscope 配置，杜绝并发工作线程无锁覆写全局 api_key/ws_url
    with _dashscope_config_lock:
        if getattr(dashscope, "api_key", None) != api_key:
            dashscope.api_key = api_key
        if custom_ws_url:
            if getattr(dashscope, "base_websocket_api_url", None) != custom_ws_url:
                dashscope.base_websocket_api_url = custom_ws_url
        elif workspace_id and not getattr(dashscope, "base_websocket_api_url", None):
            dashscope.base_websocket_api_url = DASHSCOPE_DEFAULT_WS_URL
        synthesizer = DashScopeSpeechSynthesizer(**synth_kwargs)

    timeout_millis = max(200, int(round(timeout_seconds * 1000)))
    audio_bytes = synthesizer.call(text, timeout_millis=timeout_millis)
    if not isinstance(audio_bytes, (bytes, bytearray)) or not audio_bytes:
        raise RuntimeError("TTS provider returned empty audio stream")
    return bytes(audio_bytes)


async def synthesize_tts_with_provider(
    *,
    text: str,
    model: str,
    voice_id: str,
    audio_format: str = COSYVOICE_DEFAULT_AUDIO_FORMAT,
    volume: int,
    speech_rate: float,
    provider: str,
    api_key: str,
    workspace_id: str | None,
    timeout_seconds: float,
) -> bytes:
    """Extensible TTS provider dispatcher (defaults to Alibaba Bailian CosyVoice via dashscope)."""
    if provider == "dashscope":
        return await asyncio.to_thread(
            _synthesize_dashscope_tts_sync,
            text=text,
            model=model,
            voice_id=voice_id,
            audio_format=audio_format,
            volume=volume,
            speech_rate=speech_rate,
            api_key=api_key,
            workspace_id=workspace_id,
            timeout_seconds=timeout_seconds,
        )
    raise RuntimeError(f"Unsupported TTS provider: {provider}")


@app.post(
    "/api/tts",
    dependencies=[Depends(verify_api_key)],
)
async def synthesize_tts(
    body: TTSSynthesizeRequest,
    _user_id: Annotated[str, Depends(resolve_user_id)],
) -> Response:
    """Synthesize CosyVoice Chinese speech MP3 with isolated shared disk cache and strict upstream timeout."""
    cleaned_text = _sanitize_tts_text(body.text)
    voice_key, voice_id = _resolve_tts_voice(body.voice)
    provider = _get_tts_provider_name()
    model = _get_cosyvoice_model()
    audio_format = _get_cosyvoice_audio_format_name()
    volume = _get_cosyvoice_volume()
    speech_rate = _get_cosyvoice_speech_rate()
    timeout_seconds = _get_tts_timeout_seconds()
    api_key = _get_dashscope_api_key()
    workspace_id = _get_dashscope_workspace_id()

    if provider == "dashscope" and not api_key:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="TTS service is not configured",
        )

    cacheable = _is_tts_text_cacheable(cleaned_text)
    cache_path = (
        _tts_cache_file_path(
            voice_key=voice_key,
            provider=provider,
            model=model,
            voice_id=voice_id,
            audio_format=audio_format,
            volume=volume,
            speech_rate=speech_rate,
            cleaned_text=cleaned_text,
        )
        if cacheable
        else None
    )

    if cache_path is not None:
        cached_audio = await asyncio.to_thread(_read_tts_cache_sync, cache_path)
        if cached_audio:
            return Response(
                content=cached_audio,
                media_type="audio/mpeg",
                headers={
                    "Cache-Control": "private, max-age=86400",
                    "X-TTS-Cache": "HIT",
                },
            )

    try:
        audio_bytes = await asyncio.wait_for(
            synthesize_tts_with_provider(
                text=cleaned_text,
                model=model,
                voice_id=voice_id,
                audio_format=audio_format,
                volume=volume,
                speech_rate=speech_rate,
                provider=provider,
                api_key=api_key,
                workspace_id=workspace_id,
                timeout_seconds=timeout_seconds,
            ),
            timeout=timeout_seconds,
        )
    except asyncio.TimeoutError as exc:
        logger.warning(
            "TTS upstream synthesis timed out: provider=%s model=%s voice=%s text_len=%d timeout=%.2fs",
            provider,
            model,
            voice_key,
            len(cleaned_text),
            timeout_seconds,
        )
        raise HTTPException(
            status_code=status.HTTP_504_GATEWAY_TIMEOUT,
            detail="TTS upstream timeout",
        ) from exc
    except HTTPException:
        raise
    except Exception as exc:
        logger.warning(
            "TTS upstream synthesis failed: provider=%s model=%s voice=%s text_len=%d error=%s",
            provider,
            model,
            voice_key,
            len(cleaned_text),
            type(exc).__name__,
        )
        raise HTTPException(
            status_code=status.HTTP_502_BAD_GATEWAY,
            detail="TTS upstream synthesis failed",
        ) from exc

    if cache_path is not None and audio_bytes:
        try:
            await asyncio.to_thread(_write_tts_cache_sync, cache_path, audio_bytes)
        except Exception as exc:
            logger.warning(
                "TTS cache write skipped: voice=%s error=%s",
                voice_key,
                type(exc).__name__,
            )

    return Response(
        content=audio_bytes,
        media_type="audio/mpeg",
        headers={
            "Cache-Control": "private, max-age=86400",
            "X-TTS-Cache": "MISS",
        },
    )


def _evaluate_upsert_guard(
    conn: sqlite3.Connection,
    *,
    user_id: str,
    requested_ride_id: str,
    hk_uuid_str: str | None,
    payload_import_algorithm_version: int | None,
    incoming_updated_dt: datetime | None,
    updated_at_str: str,
    log_dedup: bool,
) -> tuple[str, sqlite3.Row | None, RideUploadResponse | None]:
    """Resolve canonical ride ID and evaluate native-protection / LWW / tombstone / ignored-HK guards."""
    ride_id = requested_ride_id
    existing_row = conn.execute(
        """
        SELECT id, start_date, end_date, total_distance, moving_time, elapsed_time,
               track_point_count, average_cadence, max_cadence,
               import_algorithm_version, updated_at, synced_at
        FROM rides WHERE id = ?;
        """,
        (ride_id,),
    ).fetchone()
    if existing_row is None and hk_uuid_str is not None:
        existing_hk_row = conn.execute(
            """
            SELECT id, start_date, end_date, total_distance, moving_time, elapsed_time,
                   track_point_count, average_cadence, max_cadence,
                   import_algorithm_version, updated_at, synced_at
            FROM rides WHERE healthkit_workout_uuid = ? ORDER BY start_date ASC LIMIT 1;
            """,
            (hk_uuid_str,),
        ).fetchone()
        if existing_hk_row is not None:
            ride_id = str(existing_hk_row["id"])
            existing_row = existing_hk_row

    if log_dedup and ride_id != requested_ride_id:
        logger.info(
            "Deduplicated upload for user=%s by healthkit_workout_uuid=%s -> canonical ride=%s",
            user_id,
            hk_uuid_str,
            ride_id,
        )

    if existing_row is not None:
        existing_import_ver = existing_row["import_algorithm_version"]
        existing_db_track_count = int(existing_row["track_point_count"] or 0)
        if (
            existing_import_ver is None
            and existing_db_track_count > 0
            and payload_import_algorithm_version is not None
        ):
            logger.warning(
                "Blocked HealthKit overwrite (importAlgorithmVersion=%s) of native ride user=%s ride=%s (track_point_count=%d)",
                payload_import_algorithm_version,
                user_id,
                ride_id,
                existing_db_track_count,
            )
            return (
                ride_id,
                existing_row,
                RideUploadResponse(
                    serverId=ride_id,
                    syncedAt=str(existing_row["synced_at"]),
                ),
            )

        existing_updated_dt = _parse_utc_datetime(existing_row["updated_at"])
        if (
            incoming_updated_dt is not None
            and existing_updated_dt is not None
            and incoming_updated_dt < existing_updated_dt
        ):
            logger.info(
                "Ignored stale upsert for user=%s ride=%s (incoming=%s < existing=%s)",
                user_id,
                ride_id,
                updated_at_str,
                existing_row["updated_at"],
            )
            return (
                ride_id,
                existing_row,
                RideUploadResponse(
                    serverId=ride_id,
                    syncedAt=str(existing_row["synced_at"]),
                ),
            )
    else:
        tombstone_row = conn.execute(
            "SELECT deleted_at FROM deleted_rides WHERE ride_id = ?;",
            (ride_id,),
        ).fetchone()
        if tombstone_row is not None:
            tombstone_dt = _parse_utc_datetime(tombstone_row["deleted_at"])
            if (
                incoming_updated_dt is not None
                and tombstone_dt is not None
                and incoming_updated_dt <= tombstone_dt
            ):
                logger.info(
                    "Blocked stale tombstone resurrection for user=%s ride=%s (incoming=%s <= deleted_at=%s)",
                    user_id,
                    ride_id,
                    updated_at_str,
                    tombstone_row["deleted_at"],
                )
                return (
                    ride_id,
                    None,
                    RideUploadResponse(
                        serverId=ride_id,
                        syncedAt=str(tombstone_row["deleted_at"]),
                    ),
                )

        if hk_uuid_str is not None:
            ignored_row = conn.execute(
                "SELECT created_at FROM ignored_healthkit_uuids WHERE uuid = ?;",
                (hk_uuid_str,),
            ).fetchone()
            if ignored_row is not None:
                logger.info(
                    "Blocked ignored HealthKit resurrection for user=%s ride=%s hk_uuid=%s",
                    user_id,
                    ride_id,
                    hk_uuid_str,
                )
                return (
                    ride_id,
                    None,
                    RideUploadResponse(
                        serverId=ride_id,
                        syncedAt=str(ignored_row["created_at"] or utc_now_iso()),
                    ),
                )

    return ride_id, existing_row, None


@app.post(
    "/api/rides",
    response_model=RideUploadResponse,
    dependencies=[Depends(verify_api_key)],
)
def upsert_ride(
    payload: RideUploadPayloadModel,
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> RideUploadResponse:
    paths = ensure_user_storage_ready(user_id)
    requested_ride_id = normalize_ride_id(payload.id)
    start_date_str = format_iso8601_utc(payload.startDate)
    end_date_str = format_iso8601_utc(payload.endDate)
    updated_at_str = format_iso8601_utc(payload.updatedAt)
    zones_json = json.dumps(normalize_hr_zone_seconds(payload.heartRateZoneSeconds), ensure_ascii=False)
    incoming_track_count = len(payload.trackPoints)
    hk_uuid_str = (
        normalize_ride_id(payload.healthKitWorkoutUUID)
        if payload.healthKitWorkoutUUID is not None
        else None
    )
    incoming_import_algo_ver = (
        int(payload.importAlgorithmVersion)
        if payload.importAlgorithmVersion is not None and payload.importAlgorithmVersion >= 0
        else None
    )

    effective_avg_cadence = _sanitize_cadence_value(payload.averageCadence, allow_zero=False)
    effective_max_cadence = _sanitize_cadence_value(payload.maxCadence, allow_zero=False)
    if effective_avg_cadence is not None and effective_max_cadence is not None:
        effective_max_cadence = max(effective_max_cadence, effective_avg_cadence)

    incoming_updated_dt = _parse_utc_datetime(updated_at_str)

    # Phase 0: pre-flight guard evaluation under a WAL read snapshot BEFORE staging any .json.gz temp file
    with _read_snapshot_db(paths) as conn:
        preflight_ride_id, preflight_row, preflight_early = _evaluate_upsert_guard(
            conn,
            user_id=user_id,
            requested_ride_id=requested_ride_id,
            hk_uuid_str=hk_uuid_str,
            payload_import_algorithm_version=payload.importAlgorithmVersion,
            incoming_updated_dt=incoming_updated_dt,
            updated_at_str=updated_at_str,
            log_dedup=False,
        )
        preflight_existing_db_count = (
            int(preflight_row["track_point_count"] or 0)
            if preflight_row is not None
            else 0
        )
    if preflight_early is not None:
        return preflight_early

    # Phase 1: serialize and stage gzip track file to a request-unique temp file OUTSIDE SQLite write lock
    needs_staged_track = incoming_track_count > 0 or preflight_existing_db_count == 0
    staged_tmp: Path | None = (
        stage_tracks_gzip_temp(paths, preflight_ride_id, payload.trackPoints)
        if needs_staged_track
        else None
    )
    ride_id = preflight_ride_id
    effective_track_count = incoming_track_count
    cached_report_row = None

    try:
        # Phase 2: re-evaluate guards, write DB row, and atomically os.replace inside BEGIN IMMEDIATE
        # so concurrent mutations cannot cause disk & SQLite divergence (and with zero .json.gz decompression under lock).
        with _write_transaction(paths) as conn:
            ride_id, existing_row, early_response = _evaluate_upsert_guard(
                conn,
                user_id=user_id,
                requested_ride_id=requested_ride_id,
                hk_uuid_str=hk_uuid_str,
                payload_import_algorithm_version=payload.importAlgorithmVersion,
                incoming_updated_dt=incoming_updated_dt,
                updated_at_str=updated_at_str,
                log_dedup=True,
            )
            if early_response is not None:
                return early_response

            existing_db_count = int(existing_row["track_point_count"] or 0) if existing_row is not None else 0
            should_replace_track = True
            if incoming_track_count > 0:
                effective_track_count = incoming_track_count
            elif existing_db_count > 0:
                should_replace_track = False
                effective_track_count = existing_db_count
                if existing_row is not None:
                    if effective_avg_cadence is None:
                        effective_avg_cadence = existing_row["average_cadence"]
                    if effective_max_cadence is None:
                        effective_max_cadence = existing_row["max_cadence"]
                logger.warning(
                    "Preserved existing %d track point(s) for user=%s ride=%s; ignored empty trackPoints overwrite",
                    existing_db_count,
                    user_id,
                    ride_id,
                )
            else:
                effective_track_count = 0
                if staged_tmp is None:
                    staged_tmp = stage_tracks_gzip_temp(paths, ride_id, [])

            did_track_or_time_change = False
            if existing_row is not None:
                prev_start = str(existing_row["start_date"] or "")
                prev_end = str(existing_row["end_date"] or "")
                prev_dist = _finite_float_or_default(existing_row["total_distance"], 0.0)
                prev_moving = _finite_float_or_default(existing_row["moving_time"], 0.0)
                prev_elapsed = _finite_float_or_default(existing_row["elapsed_time"], 0.0)
                if (
                    prev_start != start_date_str
                    or prev_end != end_date_str
                    or abs(prev_dist - float(payload.totalDistance)) > 0.5
                    or abs(prev_moving - float(payload.movingTime)) > 0.5
                    or abs(prev_elapsed - float(payload.elapsedTime)) > 0.5
                    or (incoming_track_count > 0 and incoming_track_count != existing_db_count)
                ):
                    did_track_or_time_change = True

            if did_track_or_time_change:
                _analysis_scheduler.cancel_ride_threadsafe(user_id, ride_id)

            synced_at = _next_tx_sync_timestamp(conn)
            _insert_ride_row(
                conn,
                {
                    "id": ride_id,
                    "title": payload.title,
                    "start_date": start_date_str,
                    "end_date": end_date_str,
                    "total_distance": payload.totalDistance,
                    "moving_time": payload.movingTime,
                    "elapsed_time": payload.elapsedTime,
                    "total_elevation_gain": payload.totalElevationGain,
                    "total_elevation_loss": payload.totalElevationLoss,
                    "average_moving_speed": payload.averageMovingSpeed,
                    "max_speed": payload.maxSpeed,
                    "average_heart_rate": payload.averageHeartRate,
                    "max_heart_rate": payload.maxHeartRate,
                    "average_power": payload.averagePower,
                    "max_power": payload.maxPower,
                    "normalized_power_watts": payload.normalizedPowerWatts,
                    "active_calories": payload.activeCalories,
                    "heart_rate_zone_seconds": zones_json,
                    "average_cadence": effective_avg_cadence,
                    "max_cadence": effective_max_cadence,
                    "track_point_count": effective_track_count,
                    "healthkit_workout_uuid": hk_uuid_str,
                    "location_name": payload.locationName,
                    "import_algorithm_version": incoming_import_algo_ver,
                    "updated_at": updated_at_str,
                    "synced_at": synced_at,
                },
                upsert_on_conflict=True,
            )
            conn.execute("DELETE FROM deleted_rides WHERE ride_id = ?;", (ride_id,))
            if did_track_or_time_change:
                conn.execute("DELETE FROM ride_ai_reports WHERE ride_id = ?;", (ride_id,))
            cached_report_row = conn.execute(
                """
                SELECT ride_updated_at, schema_version
                FROM ride_ai_reports
                WHERE ride_id = ?;
                """,
                (ride_id,),
            ).fetchone()
            if should_replace_track and staged_tmp is not None:
                os.replace(staged_tmp, track_file_path(paths, ride_id))
    finally:
        if staged_tmp is not None and staged_tmp.exists():
            staged_tmp.unlink(missing_ok=True)

    schedule_rolling_backup_if_needed(paths)

    is_short_test_ride = _is_short_excluded_ride(
        payload.totalDistance,
        payload.movingTime,
        effective_track_count,
    )
    has_fresh_v2_report = (
        cached_report_row is not None
        and int(cached_report_row["schema_version"] or 1) == REPORT_SCHEMA_VERSION
        and str(cached_report_row["ride_updated_at"]) == updated_at_str
    )
    if not is_short_test_ride and not has_fresh_v2_report and get_llm_api_key():
        delay_seconds = _background_pregen_delay_seconds(end_date_str)
        _analysis_scheduler.enqueue_background_threadsafe(
            user_id,
            ride_id,
            delay_seconds=delay_seconds,
        )

    return RideUploadResponse(serverId=ride_id, syncedAt=synced_at)


def _record_deleted_ride_tombstone(
    conn: sqlite3.Connection,
    ride_id: str,
    deleted_at: str | None = None,
) -> str:
    stamp = deleted_at or utc_now_iso()
    conn.execute(
        """
        INSERT INTO deleted_rides (ride_id, deleted_at)
        VALUES (?, ?)
        ON CONFLICT(ride_id) DO UPDATE SET deleted_at = excluded.deleted_at;
        """,
        (ride_id, stamp),
    )
    return stamp


def _build_bounded_deleted_ids_header(
    deleted_ids: list[str],
    max_bytes: int = MAX_DELETED_RIDE_IDS_HEADER_BYTES,
) -> tuple[str, bool]:
    """Pack whole UUIDs into <= max_bytes without splitting mid-UUID."""
    if not deleted_ids:
        return "", False
    kept: list[str] = []
    used_bytes = 0
    truncated = False
    for rid in deleted_ids:
        rid_bytes = len(rid.encode("ascii", errors="ignore"))
        sep_bytes = 1 if kept else 0
        if used_bytes + sep_bytes + rid_bytes > max_bytes:
            truncated = True
            break
        kept.append(rid)
        used_bytes += sep_bytes + rid_bytes
    return ",".join(kept), truncated


@app.get(
    "/api/rides",
    response_model=list[RideSummaryResponse] | RideListEnvelopeResponse,
    dependencies=[Depends(verify_api_key)],
)
def list_rides(
    response: Response,
    user_id: Annotated[str, Depends(resolve_user_id)],
    since: Annotated[str | None, Query(description="ISO-8601 UTC timestamp for incremental sync")] = None,
    response_format: Annotated[str | None, Query(alias="format", description="Optional response format ('envelope')")] = None,
) -> list[RideSummaryResponse] | RideListEnvelopeResponse:
    since_iso: str | None = None
    if since is not None and since.strip():
        try:
            since_iso = parse_iso8601_utc(since)
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Invalid since ISO-8601 timestamp",
            ) from exc

    want_envelope = (response_format or "").strip().lower() == "envelope"
    empty_cursor = since_iso or "1970-01-01T00:00:00Z"
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        response.headers["X-Server-Cursor"] = empty_cursor
        if want_envelope:
            return RideListEnvelopeResponse(
                rides=[],
                serverCursor=empty_cursor,
                deletedRideIds=[],
            )
        return []

    with _read_snapshot_db(paths) as conn:
        max_row = conn.execute(
            """
            SELECT MAX(ts) AS max_ts FROM (
                SELECT MAX(synced_at) AS ts FROM rides
                UNION ALL
                SELECT MAX(deleted_at) AS ts FROM deleted_rides
            );
            """
        ).fetchone()
        snapshot_max_ts = str(max_row["max_ts"]) if (max_row is not None and max_row["max_ts"]) else None

        if since_iso is not None:
            rows = conn.execute(
                "SELECT * FROM rides WHERE synced_at >= ? ORDER BY start_date DESC;",
                (since_iso,),
            ).fetchall()
            deleted_rows = conn.execute(
                """
                SELECT d.ride_id, d.deleted_at
                FROM deleted_rides d
                LEFT JOIN rides r ON r.id = d.ride_id
                WHERE r.id IS NULL AND d.deleted_at >= ?
                ORDER BY d.deleted_at ASC, d.ride_id ASC;
                """,
                (since_iso,),
            ).fetchall()
        else:
            rows = conn.execute(
                "SELECT * FROM rides ORDER BY start_date DESC;"
            ).fetchall()
            deleted_rows = conn.execute(
                """
                SELECT d.ride_id, d.deleted_at
                FROM deleted_rides d
                LEFT JOIN rides r ON r.id = d.ride_id
                WHERE r.id IS NULL
                ORDER BY d.deleted_at DESC, d.ride_id ASC
                LIMIT 2000;
                """
            ).fetchall()

    cursor_candidates: list[tuple[datetime, str]] = []
    for raw_ts in (snapshot_max_ts, since_iso):
        if raw_ts:
            parsed_ts = _parse_utc_datetime(raw_ts)
            if parsed_ts is not None:
                cursor_candidates.append((parsed_ts, raw_ts))
    if cursor_candidates:
        server_cursor = max(cursor_candidates, key=lambda item: item[0])[1]
    else:
        server_cursor = empty_cursor

    deleted_ids: list[str] = []
    header_truncated = False
    if deleted_rows:
        deleted_ids = [str(r["ride_id"]).upper() for r in deleted_rows if r["ride_id"]]
        if deleted_ids:
            header_val, header_truncated = _build_bounded_deleted_ids_header(deleted_ids)
            if header_val:
                response.headers["X-Deleted-Ride-Ids"] = header_val
            if header_truncated:
                response.headers["X-Deleted-Ride-Ids-Truncated"] = "true"
    response.headers["X-Server-Cursor"] = server_cursor
    summaries = [row_to_summary(row, server_cursor=server_cursor) for row in rows]
    if want_envelope or header_truncated:
        return RideListEnvelopeResponse(
            rides=summaries,
            serverCursor=server_cursor,
            deletedRideIds=deleted_ids,
        )
    return summaries


def _client_accepts_gzip(accept_encoding: str | None) -> bool:
    if not accept_encoding:
        return False
    for part in accept_encoding.split(","):
        tokens = [t.strip().lower() for t in part.split(";") if t.strip()]
        if not tokens or tokens[0] != "gzip":
            continue
        q_val = 1.0
        for param in tokens[1:]:
            if param.startswith("q="):
                try:
                    q_val = float(param[2:])
                except ValueError:
                    q_val = 0.0
        if q_val > 0.0:
            return True
    return False


@app.get(
    "/api/rides/{ride_id}/tracks",
    dependencies=[Depends(verify_api_key)],
)
def get_ride_tracks(
    ride_id: str,
    request: Request,
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> Response:
    normalized_id = normalize_ride_id(ride_id)
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Ride not found",
        )
    target = track_file_path(paths, normalized_id)

    if not target.exists():
        with get_user_db(paths) as conn:
            row = conn.execute(
                "SELECT track_point_count FROM rides WHERE id = ?;",
                (normalized_id,),
            ).fetchone()
        if row is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Ride not found",
            )
        if row["track_point_count"] == 0:
            return Response(
                content=b"[]",
                media_type="application/json",
                headers={"Vary": "Accept-Encoding"},
            )
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Track file not found",
        )

    if _client_accepts_gzip(request.headers.get("accept-encoding")):
        return FileResponse(
            path=target,
            media_type="application/json",
            headers={
                "Content-Encoding": "gzip",
                "Vary": "Accept-Encoding",
            },
        )

    try:
        raw_json = decompress_gzip_file_bounded(target)
    except _GzipDecompressionLimitError as exc:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Track payload exceeds decompression limit",
        ) from exc
    return Response(
        content=raw_json,
        media_type="application/json",
        headers={"Vary": "Accept-Encoding"},
    )


@app.patch(
    "/api/rides/{ride_id}",
    response_model=RideSummaryResponse,
    dependencies=[Depends(verify_api_key)],
)
def update_ride_title(
    ride_id: str,
    body: RideTitleUpdateRequest,
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> RideSummaryResponse:
    normalized_id = normalize_ride_id(ride_id)
    fields = body.model_fields_set
    updates: dict[str, Any] = {}

    if "title" in fields:
        cleaned_title = (body.title or "").strip()
        if not cleaned_title:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Title cannot be empty",
            )
        updates["title"] = cleaned_title

    if "locationName" in fields:
        cleaned_location = body.locationName.strip() if isinstance(body.locationName, str) else ""
        updates["location_name"] = cleaned_location or None

    if not updates:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Either title or locationName must be provided",
        )

    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Ride not found",
        )

    with _write_transaction(paths) as conn:
        existing = conn.execute(
            "SELECT * FROM rides WHERE id = ?;",
            (normalized_id,),
        ).fetchone()
        if existing is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Ride not found",
            )

        existing_updated_dt = _parse_utc_datetime(existing["updated_at"])
        if body.updatedAt is not None:
            updated_at_str = format_iso8601_utc(body.updatedAt)
            incoming_updated_dt = _parse_utc_datetime(updated_at_str)
            if (
                incoming_updated_dt is not None
                and existing_updated_dt is not None
                and incoming_updated_dt < existing_updated_dt
            ):
                logger.info(
                    "Ignored stale PATCH for user=%s ride=%s (incoming=%s < existing=%s)",
                    user_id,
                    normalized_id,
                    updated_at_str,
                    existing["updated_at"],
                )
                return row_to_summary(existing)
        else:
            updated_at_str = _bump_updated_at_iso(str(existing["updated_at"]))

        updates["updated_at"] = updated_at_str
        updates["synced_at"] = _next_tx_sync_timestamp(conn)
        _update_ride_row_columns(conn, normalized_id, updates)
        # 仅更新标题或逆地理编码地名时同步推进 AI 缓存的 ride_updated_at，绝不无谓销毁已有报告
        conn.execute(
            "UPDATE ride_ai_reports SET ride_updated_at = ? WHERE ride_id = ?;",
            (updated_at_str, normalized_id),
        )
        row = conn.execute(
            "SELECT * FROM rides WHERE id = ?;",
            (normalized_id,),
        ).fetchone()

    schedule_rolling_backup_if_needed(paths)
    return row_to_summary(row)


def _delete_ride_storage(
    paths: UserStoragePaths,
    ride_id: str,
    *,
    record_healthkit_tombstone: bool = True,
) -> tuple[str, bool]:
    """统一收口移动端与管理端的单条骑行删除、墓碑写入、磁盘清理与定时备份。"""
    normalized_id = normalize_ride_id(ride_id)
    target = track_file_path(paths, normalized_id)
    _analysis_scheduler.cancel_ride_threadsafe(paths.user_id, normalized_id)

    tombstone_recorded = False
    with _write_transaction(paths) as conn:
        deleted_at_iso = _next_tx_sync_timestamp(conn)
        existing_row = conn.execute(
            "SELECT healthkit_workout_uuid FROM rides WHERE id = ?;",
            (normalized_id,),
        ).fetchone()
        cursor = conn.execute("DELETE FROM rides WHERE id = ?;", (normalized_id,))
        deleted_db = cursor.rowcount > 0
        conn.execute("DELETE FROM ride_ai_reports WHERE ride_id = ?;", (normalized_id,))
        deleted_file = target.exists()
        if deleted_db or deleted_file:
            _record_deleted_ride_tombstone(conn, normalized_id, deleted_at_iso)
        if record_healthkit_tombstone and existing_row and existing_row["healthkit_workout_uuid"]:
            hk_uuid = normalize_ride_id(existing_row["healthkit_workout_uuid"])
            conn.execute(
                "INSERT OR IGNORE INTO ignored_healthkit_uuids (uuid, created_at) VALUES (?, ?);",
                (hk_uuid, deleted_at_iso),
            )
            tombstone_recorded = True
        if deleted_file:
            target.unlink(missing_ok=True)
        if not deleted_db and not deleted_file:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Ride not found",
            )

    schedule_rolling_backup_if_needed(paths)
    return normalized_id, tombstone_recorded


def _purge_user_storage(paths: UserStoragePaths, *, delete_meta: bool = False) -> None:
    """统一收口移动端与管理端的用户全量存储清除、调度取消、备份等待与缓存/锁失效。"""
    _analysis_scheduler.cancel_user_threadsafe(paths.user_id)
    wait_pending_backups(user_id=paths.user_id, timeout=5.0)
    with _user_lifecycle_lock:
        with _backup_lock:
            _last_backup_at_by_user.pop(paths.user_id, None)
            _backup_user_locks.pop(paths.user_id, None)
            if paths.root_dir.exists():
                shutil.rmtree(paths.root_dir)
            invalidate_user_storage_ready_cache(paths)
            _invalidate_gear_token_cache_for_user(paths.user_id)
    if delete_meta:
        delete_user_meta(paths.user_id)


@app.delete(
    "/api/rides/{ride_id}",
    dependencies=[Depends(verify_api_key)],
)
def delete_ride(
    ride_id: str,
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> dict[str, Any]:
    normalized_id = normalize_ride_id(ride_id)
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Ride not found",
        )
    normalized_id, _ = _delete_ride_storage(paths, normalized_id, record_healthkit_tombstone=True)
    return {"status": "deleted", "id": normalized_id}


@app.get(
    "/api/ignored-healthkit",
    response_model=IgnoredHealthKitListResponse,
    dependencies=[Depends(verify_api_key)],
)
def list_ignored_healthkit_uuids(
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> IgnoredHealthKitListResponse:
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        return IgnoredHealthKitListResponse(uuids=[])
    with get_user_db(paths) as conn:
        rows = conn.execute(
            "SELECT uuid FROM ignored_healthkit_uuids ORDER BY uuid ASC;"
        ).fetchall()
    return IgnoredHealthKitListResponse(uuids=[row["uuid"] for row in rows])


@app.post(
    "/api/ignored-healthkit",
    response_model=IgnoredHealthKitListResponse,
    dependencies=[Depends(verify_api_key)],
)
def add_ignored_healthkit_uuids(
    body: IgnoredHealthKitRequest,
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> IgnoredHealthKitListResponse:
    paths = ensure_user_storage_ready(user_id)
    candidates = list(body.uuids)
    if body.uuid:
        candidates.append(body.uuid)

    normalized_uuids = [normalize_ride_id(item) for item in candidates if item and item.strip()]
    now_iso = utc_now_iso()

    with get_user_db(paths) as conn:
        for hk_uuid in normalized_uuids:
            conn.execute(
                "INSERT OR IGNORE INTO ignored_healthkit_uuids (uuid, created_at) VALUES (?, ?);",
                (hk_uuid, now_iso),
            )
        conn.commit()
        rows = conn.execute(
            "SELECT uuid FROM ignored_healthkit_uuids ORDER BY uuid ASC;"
        ).fetchall()

    schedule_rolling_backup_if_needed(paths)
    return IgnoredHealthKitListResponse(uuids=[row["uuid"] for row in rows])


@app.delete(
    "/api/ignored-healthkit",
    dependencies=[Depends(verify_api_key)],
)
def clear_ignored_healthkit_uuids(
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> dict[str, str]:
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        return {"status": "cleared"}
    with get_user_db(paths) as conn:
        conn.execute("DELETE FROM ignored_healthkit_uuids;")
        conn.commit()
    schedule_rolling_backup_if_needed(paths)
    return {"status": "cleared"}


class UserProfileSyncRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    maxHr: int | None = None
    restHr: int | None = None
    maxHrLocked: bool | None = None
    restHrLocked: bool | None = None
    bikeType: str | None = None
    riderWeightKg: float | None = None
    bikeWeightKg: float | None = None
    cadenceSensorName: str | None = None
    cadenceSensorBattery: int | None = None
    cadenceSensorBatteryUpdatedAt: datetime | None = None
    di2DeviceName: str | None = None
    di2Battery: int | None = None
    di2BatteryUpdatedAt: datetime | None = None
    di2Drivetrain: dict[str, Any] | None = None
    updatedAt: datetime | None = None

    @field_validator("di2Drivetrain")
    @classmethod
    def _validate_drivetrain_finite(cls, value: Any) -> Any:
        return _assert_finite_nested(value)


def _profile_api_dict(profile: dict[str, Any], *, include_status: bool = False) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "maxHr": profile["max_hr"],
        "restHr": profile["rest_hr"],
        "maxHrLocked": bool(profile.get("max_hr_locked", False)),
        "restHrLocked": bool(profile.get("rest_hr_locked", False)),
        "bikeType": profile["bike_type"],
        "riderWeightKg": _safe_float(profile.get("rider_weight_kg")),
        "bikeWeightKg": _safe_float(profile.get("bike_weight_kg")),
        "cadenceSensorName": profile.get("cadence_sensor_name"),
        "cadenceSensorBattery": profile.get("cadence_sensor_battery"),
        "cadenceSensorBatteryUpdatedAt": profile.get("cadence_sensor_battery_updated_at"),
        "di2DeviceName": profile.get("di2_device_name"),
        "di2Battery": profile.get("di2_battery"),
        "di2BatteryUpdatedAt": profile.get("di2_battery_updated_at"),
        "di2Drivetrain": profile.get("di2_drivetrain"),
        "hasCustomHr": profile["has_custom_hr"],
        "updatedAt": profile.get("updated_at"),
    }
    if include_status:
        payload["status"] = "ok"
    return payload


@app.get(
    "/api/user/profile",
    dependencies=[Depends(verify_api_key)],
)
def get_user_profile(
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> dict[str, Any]:
    """读取当前用户的生理心率（含锁定态）、车型、人车重量与踏频传感器只读状态摘要档案。"""
    paths = get_existing_user_storage_ready(user_id)
    if paths is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="User profile not found",
        )
    with get_user_db(paths) as conn:
        profile = _load_user_profile(conn)
    return _profile_api_dict(profile)


@app.put(
    "/api/user/profile",
    dependencies=[Depends(verify_api_key)],
)
def sync_user_profile(
    body: UserProfileSyncRequest,
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> dict[str, Any]:
    """同步客户端自适应校准或手动设置后的完整 UserProfile 档案（100% 向后兼容旧版缺省字段载荷）。"""
    paths = ensure_user_storage_ready(user_id)
    fields = body.model_fields_set
    updated_at_iso = (
        format_iso8601_utc(body.updatedAt)
        if body.updatedAt is not None
        else None
    )
    sensor_bat_updated_iso = (
        format_iso8601_utc(body.cadenceSensorBatteryUpdatedAt)
        if body.cadenceSensorBatteryUpdatedAt is not None
        else None
    )
    di2_bat_updated_iso = (
        format_iso8601_utc(body.di2BatteryUpdatedAt)
        if body.di2BatteryUpdatedAt is not None
        else None
    )
    with _write_transaction(paths) as conn:
        profile = _upsert_user_profile(
            conn,
            max_hr=body.maxHr,
            rest_hr=body.restHr,
            max_hr_locked=body.maxHrLocked,
            rest_hr_locked=body.restHrLocked,
            bike_type=body.bikeType,
            rider_weight_kg=body.riderWeightKg,
            bike_weight_kg=body.bikeWeightKg,
            cadence_sensor_name=body.cadenceSensorName,
            cadence_sensor_battery=body.cadenceSensorBattery,
            cadence_sensor_battery_updated_at=sensor_bat_updated_iso,
            di2_device_name=body.di2DeviceName,
            di2_battery=body.di2Battery,
            di2_battery_updated_at=di2_bat_updated_iso,
            di2_drivetrain=body.di2Drivetrain,
            updated_at=updated_at_iso,
            fields_set=fields,
        )
    schedule_rolling_backup_if_needed(paths)
    return _profile_api_dict(profile, include_status=True)


@app.delete(
    "/api/user/data",
    dependencies=[Depends(verify_api_key)],
)
def clear_user_data(
    user_id: Annotated[str, Depends(resolve_user_id)],
) -> dict[str, str]:
    """彻底清空当前用户在独立目录下的 SQLite 数据库、轨迹切片与备份，不影响其他任何用户。"""
    paths = get_user_storage_paths(user_id)
    _purge_user_storage(paths, delete_meta=False)
    logger.info("Cleared all remote storage for user %s", user_id)
    return {"status": "cleared", "userId": user_id}


# MARK: - Sports-Science Telemetry Pre-Calculator & Multi-Provider LLM Analysis Engine


CYCLING_COACH_SYSTEM_PROMPT = """你是一位直率、懂行、讲干货的实用派骑行教练，像跟熟识车友复盘一样说人话。
卡片上方已展示总距离、总耗时、均速等总览数据，严禁复读流水账；只在能证明具体成因或洞察时引用数字（例如心率稳但后程掉速的原因、爬坡齿比/踏频失配、后程心率漂移）。

硬性禁令：
- 禁空话套话：严禁“非常出色”“继续保持”“值得肯定”“太棒了”“加油”“可圈可点”“令人印象深刻”“注意补水拉伸”“保持规律训练”及生硬免责声明。
- 禁黑话与杂项：严禁“VI”“EF”“效率因子”“有氧脱钩”“神经系统”“乳酸阈”“最大摄氧”“糖原”、具体消费设备型号名、Emoji、Markdown 符号及英文下划线字段名。
- 禁脑补外部事实：严禁编造 JSON 中未出现的红绿灯、路口、路面状况或天气。

事实绑定规则：
1. 数值与单位：所有数字与 `insights[].metric` 必须原样取自输入 JSON，绝不心算；优先直接用预计算差值（`half_splits.speed_diff_kmh`、`history_baseline.vs_30d_*`、`heart_rate.zones_5`）。单位统一写 `km/h`、`公里`、`bpm`、`RPM`、`W`、`W/kg`、`kJ`、`m/km`、`分钟`。
2. 风况：仅当存在 `weather_wind` 且 `is_calm` 为 false 时，结合真实风速/风向/顺逆风占比及前后半程风况解读配速或功率；`is_calm` 为 true 或无 `weather_wind` 时，绝不提及风况。
3. 地形：`elevation_gain_m >= 80` 时绝不称作“纯平路”，按 `terrain_type` 与 `elev_gain_per_km` 定性。
4. 估算功率：`power_source` 为 `"estimated"` 时自然称“估算功率/估算功重比”，不做说教式免责声明；`rider_weight_is_default` 或 `bike_weight_is_default` 为 true 时，不把 `W/kg` 当作已校准的个人能力标尺。
5. 踏频与传动：有 `cadence` 时，`summary` 带出均踏频并在 `insights` 分析 `climb_avg_cadence_rpm` 与 `coasting_zero_cadence_pct`；无则不提踏频数值。有 `drivetrain` 时引用真实齿比、换挡次数与 `heavy_gear_low_cadence_pct`；若 `is_single_chainring` 为 true，严禁出现“小盘”“大盘”“前拨”；无 `drivetrain` 时，严禁编造任何具体牙盘齿数、飞轮齿数、齿比组合或换挡次数。
6. 心率、恢复与基线：`has_heart_rate` 为 false 时不提心率；区分 `Z1` 恢复区与 `Z2` 有氧区。仅当 `has_one_minute_drop` 为 true 时引用 1 分钟心率变化（`drop_1m_bpm < 0` 须如实写未回落或反升）；无恢复数据时静默省略，绝不写“缺少恢复心率数据”。`has_sufficient_baseline` 为 false 时不编造近 30 天对比。
7. 落地建议：`nextRideTarget` 与 `advice` 给出 1 到 2 条锚定本场数据的具体做法（如 `zones_5` 精确心率区间、爬坡踏频/后飞轮选择、去程逆风配速控制）；轻松低强度骑行不建议“完全休息 1 到 2 天”，改为务实提效目标。

严格按 v5 规格仅输出单个合法 JSON（禁代码块与多余文字）：
- `tag`：4 到 6 个连续汉字定性标签，禁标点空格。
- `summary`：75 到 105 字，固定 2 句，直接点出本场定性与最核心的 1 到 2 个成因或短板，不与 `insights` 重复。
- `insights`：固定 3 条不同维度对象（`category` 2–5 字、`headline` 6–14 字、`metric` 取自 JSON 且带单位、`metricLabel` 2–6 字、`detail` 42–70 字直指成因与体感、`tone` 限 `"orange"|"green"|"blue"|"red"|"neutral"`）。
- `nextRideTarget`：`title` 4–6 字（默认 `"下次骑行目标"`）、`target` 8–18 字含本场数据锚点、`tone` 限 `"orange"|"green"|"blue"|"neutral"`。
- `advice`：45 到 70 字，1 到 2 句具体做法与原因，呼应目标不套话。

{
  "tag": "4到6字标签",
  "summary": "2句核心定性与成因洞察，75到105字。",
  "insights": [
    {"category": "配速效率", "headline": "6到14字结论", "metric": "<JSON真实数值与单位>", "metricLabel": "2到6字说明", "detail": "42到70字成因与体感解读。", "tone": "green"},
    {"category": "心肺恢复", "headline": "6到14字结论", "metric": "<JSON真实数值与单位>", "metricLabel": "2到6字说明", "detail": "42到70字成因与体感解读。", "tone": "blue"},
    {"category": "功率输出", "headline": "6到14字结论", "metric": "<JSON真实数值与单位>", "metricLabel": "2到6字说明", "detail": "42到70字成因与体感解读。", "tone": "orange"}
  ],
  "nextRideTarget": {"title": "下次骑行目标", "target": "8到18字量化目标", "tone": "orange"},
  "advice": "45到70字具体落地做法与原因。"
}"""

_EMOJI_PATTERN = re.compile(
    "["
    "\U0001F300-\U0001F6FF"
    "\U0001F700-\U0001F77F"
    "\U0001F780-\U0001F7FF"
    "\U0001F800-\U0001F8FF"
    "\U0001F900-\U0001F9FF"
    "\U0001FA00-\U0001FAFF"
    "\U00002600-\U000027BF"
    "\U0000FE0F"
    "]+",
    flags=re.UNICODE,
)


def get_llm_api_base() -> str:
    return _env_str("LLM_API_BASE", default=DEFAULT_LLM_API_BASE).rstrip("/")


def get_llm_api_key() -> str:
    return _env_str("LLM_API_KEY")


def get_llm_model() -> str:
    return _env_str("LLM_MODEL", default=DEFAULT_LLM_MODEL)


def get_llm_fallback_model() -> str:
    return _env_str("LLM_FALLBACK_MODEL", default=DEFAULT_LLM_FALLBACK_MODEL)


def get_llm_request_timeout_seconds() -> float:
    return _env_float(
        "LLM_REQUEST_TIMEOUT_SECONDS",
        default=LLM_REQUEST_TIMEOUT_SECONDS,
        lower=1.0,
        upper=300.0,
        require_positive=True,
    )


def get_llm_max_tokens() -> int:
    return _env_int(
        "LLM_MAX_TOKENS",
        default=DEFAULT_LLM_MAX_TOKENS,
        lower=256,
        upper=16384,
        require_positive=True,
    )


def get_llm_thinking_mode() -> str:
    raw = _env_str("LLM_THINKING_MODE").lower()
    return raw if raw in {"disabled", "enabled", "omit"} else ""


def _safe_float(value: Any) -> float | None:
    if value is None or isinstance(value, bool):
        return None
    try:
        num = float(value)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(num):
        return None
    return num


def _parse_utc_datetime(raw: Any) -> datetime | None:
    if isinstance(raw, datetime):
        return raw.astimezone(timezone.utc) if raw.tzinfo else raw.replace(tzinfo=timezone.utc)
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    if not cleaned:
        return None
    if cleaned.endswith("Z") or cleaned.endswith("z"):
        cleaned = cleaned[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(cleaned)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc)


def _haversine_meters(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    radius = 6_371_000.0
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    dphi = math.radians(lat2 - lat1)
    dlambda = math.radians(lon2 - lon1)
    a = math.sin(dphi / 2.0) ** 2 + math.cos(phi1) * math.cos(phi2) * math.sin(dlambda / 2.0) ** 2
    return 2.0 * radius * math.atan2(math.sqrt(a), math.sqrt(max(0.0, 1.0 - a)))


def _format_duration_cn(seconds: float) -> str:
    total = max(0, int(round(seconds)))
    hours = total // 3600
    minutes = (total % 3600) // 60
    secs = total % 60
    if hours > 0:
        if secs > 0:
            return f"{hours}小时{minutes}分{secs}秒"
        return f"{hours}小时{minutes}分"
    if minutes > 0:
        if secs > 0:
            return f"{minutes}分{secs}秒"
        return f"{minutes}分钟"
    return f"{secs}秒"


def _infer_local_timezone(points: list[dict[str, Any]]) -> timezone:
    for pt in points:
        lat = _safe_float(pt.get("latitude"))
        lon = _safe_float(pt.get("longitude"))
        if lat is not None and lon is not None and abs(lat) <= 90.0 and abs(lon) <= 180.0:
            if 73.0 <= lon <= 136.0 and 15.0 <= lat <= 55.0:
                return timezone(timedelta(hours=8))
            offset_hours = max(-12, min(14, int(round(lon / 15.0))))
            return timezone(timedelta(hours=offset_hours))
    return timezone(timedelta(hours=8))


def _time_of_day_cn(hour: int) -> str:
    if 5 <= hour < 9:
        return "清晨"
    if 9 <= hour < 12:
        return "上午"
    if 12 <= hour < 14:
        return "中午"
    if 14 <= hour < 18:
        return "下午"
    if 18 <= hour < 21:
        return "傍晚"
    return "夜间"


def _normalize_raw_track_points_core(
    raw_points: list[dict[str, Any]],
    *,
    clamp_grade: bool = False,
    include_accuracy: bool = False,
) -> tuple[list[dict[str, Any]], bool]:
    """统一收口原始轨迹 JSON 点位清洗（严格透传 `powerSource` 与 0 RPM 功率门控）。"""
    cleaned: list[dict[str, Any]] = []
    last_altitude = 0.0
    has_invalid_distance = False

    for idx, pt in enumerate(raw_points):
        if not isinstance(pt, dict):
            continue
        ts = _parse_utc_datetime(pt.get("timestamp"))
        lat = _safe_float(pt.get("latitude"))
        lon = _safe_float(pt.get("longitude"))
        if ts is None or lat is None or lon is None or abs(lat) > 90.0 or abs(lon) > 180.0:
            continue

        alt = _safe_float(pt.get("altitude"))
        if alt is not None:
            last_altitude = alt
        else:
            alt = last_altitude

        speed = _safe_float(pt.get("speed"))
        safe_speed = max(0.0, min(MAX_VALID_SPEED_MPS, speed)) if speed is not None else 0.0

        raw_hr = _safe_float(pt.get("heartRate"))
        safe_hr = (
            int(round(raw_hr))
            if (raw_hr is not None and float(MIN_VALID_HR_BPM) <= raw_hr <= float(MAX_VALID_HR_BPM))
            else None
        )

        safe_cadence = _sanitize_cadence_value(pt.get("cadence"), allow_zero=True)
        power = _safe_float(pt.get("estimatedPower"))
        safe_power = (
            0.0
            if safe_cadence == 0
            else (max(0.0, min(MAX_VALID_POWER_WATTS, power)) if power is not None else 0.0)
        )
        safe_power_source = _sanitize_power_source(pt.get("powerSource"))

        grade = _safe_float(pt.get("grade"))
        if grade is None:
            safe_grade = 0.0
        elif clamp_grade:
            safe_grade = max(-30.0, min(30.0, grade))
        else:
            safe_grade = grade

        dist = _safe_float(pt.get("distanceFromStart"))
        if dist is not None and dist >= 0.0:
            safe_dist = dist
        else:
            safe_dist = 0.0
            has_invalid_distance = True

        gear_fields = _sanitize_gear_fields(pt)
        item: dict[str, Any] = {
            "orig_idx": idx,
            "ts": ts,
            "lat": lat,
            "lon": lon,
            "altitude": alt,
            "speed": safe_speed,
            "heartRate": safe_hr,
            "power": safe_power,
            "powerSource": safe_power_source,
            "grade": safe_grade,
            "distance": safe_dist,
            "cadence": safe_cadence,
            "frontGearIndex": gear_fields["frontGearIndex"],
            "rearGearIndex": gear_fields["rearGearIndex"],
            "frontGearTeeth": gear_fields["frontGearTeeth"],
            "rearGearTeeth": gear_fields["rearGearTeeth"],
        }
        if include_accuracy:
            acc = _safe_float(pt.get("horizontalAccuracy"))
            item["horizontalAccuracy"] = max(0.0, acc) if acc is not None else 5.0
        cleaned.append(item)

    return cleaned, has_invalid_distance


def _sanitize_track_points(raw_points: list[dict[str, Any]]) -> list[dict[str, Any]]:
    cleaned, has_invalid_distance = _normalize_raw_track_points_core(
        raw_points,
        clamp_grade=False,
        include_accuracy=False,
    )
    if len(cleaned) < 2:
        return cleaned

    cleaned.sort(key=lambda item: (item["ts"], item["orig_idx"]))

    is_non_monotonic = False
    coord_cum_dists = [0.0] * len(cleaned)
    total_coord_dist = 0.0
    for i in range(1, len(cleaned)):
        if cleaned[i]["distance"] + 1e-3 < cleaned[i - 1]["distance"]:
            is_non_monotonic = True
        step = _haversine_meters(
            cleaned[i - 1]["lat"],
            cleaned[i - 1]["lon"],
            cleaned[i]["lat"],
            cleaned[i]["lon"],
        )
        if math.isfinite(step) and step > 0:
            total_coord_dist += step
        coord_cum_dists[i] = total_coord_dist

    recorded_span = cleaned[-1]["distance"] - cleaned[0]["distance"]
    is_collapsed = recorded_span <= 1.0 and total_coord_dist > 10.0

    if has_invalid_distance or is_non_monotonic or is_collapsed:
        for i in range(len(cleaned)):
            cleaned[i]["distance"] = coord_cum_dists[i]

    final_span = cleaned[-1]["distance"] - cleaned[0]["distance"]
    if final_span > 10.0 and all(pt["speed"] <= 0.05 for pt in cleaned):
        for i in range(1, len(cleaned)):
            dt = (cleaned[i]["ts"] - cleaned[i - 1]["ts"]).total_seconds()
            ds = max(0.0, cleaned[i]["distance"] - cleaned[i - 1]["distance"])
            if dt > 0:
                cleaned[i]["speed"] = min(MAX_VALID_SPEED_MPS, max(0.0, ds / dt))
        if cleaned[0]["speed"] <= 0.05 and cleaned[1]["speed"] > 0.05:
            cleaned[0]["speed"] = cleaned[1]["speed"]

    return cleaned


def _compute_normalized_power(
    power_samples: list[float],
    durations: list[float] | None = None,
) -> float | None:
    """True time-weighted (`dt`) 30-second rolling window Coggan Normalized Power.

    When `durations` is omitted, each sample represents 1.0s (backward-compatible 1 Hz mode).
    When `durations` is supplied, integrates exact piecewise-constant power over sliding
    30-second time windows at 1-second steps so non-1Hz tracks (e.g. 0.2 Hz or 2 Hz) produce
    accurate 30s rolling averages instead of 30-sample averages.
    """
    if durations is None:
        segments: list[tuple[float, float]] = [
            (max(0.0, p), 1.0) for p in power_samples if math.isfinite(p)
        ]
    else:
        segments = [
            (max(0.0, p), dt)
            for p, dt in zip(power_samples, durations)
            if math.isfinite(p) and math.isfinite(dt) and dt > 0.0
        ]

    if not segments:
        return None
    total_time = sum(dt for _, dt in segments)
    if total_time <= 0.0:
        return None
    total_energy = sum(p * dt for p, dt in segments)
    if total_energy <= 0.0:
        return None

    window_seconds = 30.0
    if total_time < window_seconds:
        mean_val = total_energy / total_time
        return mean_val if math.isfinite(mean_val) and mean_val > 0.0 else None

    # Build cumulative time and cumulative energy arrays for O(N + T) exact window queries
    n_seg = len(segments)
    cum_t: list[float] = [0.0] * (n_seg + 1)
    cum_e: list[float] = [0.0] * (n_seg + 1)
    for idx, (p, dt) in enumerate(segments):
        cum_t[idx + 1] = cum_t[idx] + dt
        cum_e[idx + 1] = cum_e[idx] + p * dt

    def _energy_at(target_t: float, ptr: int) -> tuple[float, int]:
        while ptr < n_seg and cum_t[ptr + 1] < target_t:
            ptr += 1
        if ptr >= n_seg:
            return cum_e[n_seg], n_seg
        seg_dt = cum_t[ptr + 1] - cum_t[ptr]
        if seg_dt <= 1e-12:
            return cum_e[ptr], ptr
        frac = max(0.0, min(1.0, (target_t - cum_t[ptr]) / seg_dt))
        return cum_e[ptr] + frac * (cum_e[ptr + 1] - cum_e[ptr]), ptr

    max_tick = int(math.floor(total_time + 1e-9))
    start_tick = int(window_seconds)
    left_ptr = 0
    right_ptr = 0
    fourth_sum = 0.0
    window_count = 0

    for tick in range(start_tick, max_tick + 1):
        t_end = float(tick)
        t_start = t_end - window_seconds
        e_start, left_ptr = _energy_at(t_start, left_ptr)
        e_end, right_ptr = _energy_at(t_end, right_ptr)
        rolling_avg = max(0.0, (e_end - e_start) / window_seconds)
        fourth_sum += rolling_avg ** 4
        window_count += 1

    if window_count <= 0:
        return None
    np_val = (fourth_sum / window_count) ** 0.25
    return np_val if math.isfinite(np_val) and np_val > 0.0 else None


def _compute_despiked_3s_peak_speed_mps(
    points: list[dict[str, Any]],
    *,
    gap_threshold_seconds: float = OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
    segment_breaks: set[int] | None = None,
) -> float:
    """Single canonical despiked 3-second sustained peak speed engine (m/s) shared by AI analysis and offline recompute."""
    if not points:
        return 0.0
    timestamps = [pt["ts"] for pt in points]
    despiked_speeds = _despike_series(
        [pt["speed"] for pt in points],
        timestamps,
        max_reasonable=MAX_VALID_SPEED_MPS,
        gap_threshold_seconds=gap_threshold_seconds,
        segment_breaks=segment_breaks,
    )
    peak_mps = _compute_3s_sustained_peak(
        despiked_speeds,
        timestamps,
        gap_threshold_seconds=gap_threshold_seconds,
        window_duration=3.0,
        segment_breaks=segment_breaks,
    )
    return max(0.0, min(MAX_VALID_SPEED_MPS, peak_mps))


def _compute_chart_peak_speed_mps(
    points: list[dict[str, Any]],
    *,
    gap_threshold_seconds: float = OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
    segment_breaks: set[int] | None = None,
) -> float:
    """Mirror iOS RideDetailView chartPeakSpeed: despiked speed with 3s sliding window (preserving sparse points)."""
    if not points:
        return 0.0
    timestamps = [pt["ts"] for pt in points]
    despiked_speeds = _despike_series(
        [pt["speed"] for pt in points],
        timestamps,
        max_reasonable=MAX_VALID_SPEED_MPS,
        gap_threshold_seconds=gap_threshold_seconds,
        segment_breaks=segment_breaks,
    )
    if len(despiked_speeds) < 3:
        best = max((v for v in despiked_speeds if math.isfinite(v) and v >= 0.0), default=0.0)
        return max(0.0, min(MAX_VALID_SPEED_MPS, best))

    breaks = segment_breaks or set()
    window_start = 0
    best_peak = 0.0
    for idx, val in enumerate(despiked_speeds):
        if idx > 0:
            step_dt = (timestamps[idx] - timestamps[idx - 1]).total_seconds()
            if idx in breaks or not math.isfinite(step_dt) or step_dt < 0.0 or step_dt > gap_threshold_seconds:
                window_start = idx
        curr_ts = timestamps[idx]
        while window_start < idx and (curr_ts - timestamps[window_start]).total_seconds() >= 3.0 - 1e-9:
            window_start += 1
        win_count = idx - window_start + 1
        if win_count >= 2:
            win_avg = sum(despiked_speeds[window_start : idx + 1]) / win_count
            if win_avg > best_peak:
                best_peak = win_avg
        elif math.isfinite(val) and val > best_peak:
            best_peak = val
    return max(0.0, min(MAX_VALID_SPEED_MPS, best_peak))


def _compute_3s_peak_speed_kmh(
    points: list[dict[str, Any]],
    fallback_max_speed_mps: float,
    avg_moving_speed_mps: float = 0.0,
) -> float | None:
    sustained_mps = _compute_despiked_3s_peak_speed_mps(points)
    chart_mps = _compute_chart_peak_speed_mps(points)
    best_mps = max(sustained_mps, chart_mps)
    if best_mps > 0.0:
        resolved_mps = min(MAX_VALID_SPEED_MPS, max(best_mps, max(0.0, avg_moving_speed_mps)))
        return round(resolved_mps * 3.6, 2)
    if fallback_max_speed_mps > 0.0:
        resolved_mps = min(MAX_VALID_SPEED_MPS, max(fallback_max_speed_mps, max(0.0, avg_moving_speed_mps)))
        return round(resolved_mps * 3.6, 2)
    return None


def _extract_moving_intervals(points: list[dict[str, Any]]) -> list[dict[str, Any]]:
    intervals: list[dict[str, Any]] = []
    stationary_threshold = OFFLINE_MOVING_SPEED_MPS

    for i in range(1, len(points)):
        prev = points[i - 1]
        curr = points[i]
        dt = (curr["ts"] - prev["ts"]).total_seconds()
        if dt <= 0:
            continue

        ds = max(0.0, curr["distance"] - prev["distance"])
        seg_speed = ds / dt

        if not math.isfinite(seg_speed) or seg_speed > MAX_VALID_SPEED_MPS:
            continue
        if dt > OFFLINE_PAUSE_GAP_SECONDS and (
            dt > OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS
            or seg_speed < stationary_threshold
        ):
            continue

        has_movement_speed = (
            curr["speed"] >= stationary_threshold
            or prev["speed"] >= stationary_threshold
            or seg_speed >= stationary_threshold
        )
        has_meaningful_movement = (
            ds > 0.2
            or curr["speed"] >= stationary_threshold
            or prev["speed"] >= stationary_threshold
        )
        if not (has_movement_speed and has_meaningful_movement):
            continue

        hr_a = prev["heartRate"]
        hr_b = curr["heartRate"]
        if hr_a is not None and hr_b is not None:
            interval_hr: float | None = (hr_a + hr_b) * 0.5
        elif hr_a is not None:
            interval_hr = float(hr_a)
        elif hr_b is not None:
            interval_hr = float(hr_b)
        else:
            interval_hr = None

        avg_power = (prev["power"] + curr["power"]) * 0.5
        intervals.append(
            {
                "ds": ds,
                "dt": dt,
                "start_alt": prev["altitude"],
                "end_alt": curr["altitude"],
                "hr": interval_hr,
                "power": avg_power,
                "has_power": (prev["power"] > 0.0 or curr["power"] > 0.0),
            }
        )

    return intervals


def _summarize_half_bucket(bucket: list[dict[str, Any]]) -> dict[str, Any]:
    dist_m = sum(item["ds"] for item in bucket)
    time_s = sum(item["dt"] for item in bucket)
    avg_speed_kmh = round((dist_m / time_s) * 3.6, 2) if time_s > 0 else 0.0

    hr_weighted = 0.0
    hr_time = 0.0
    power_weighted = 0.0
    power_time = 0.0
    has_any_power = False
    power_vals: list[float] = []
    power_dts: list[float] = []

    for item in bucket:
        dt = item["dt"]
        if item["hr"] is not None:
            hr_weighted += item["hr"] * dt
            hr_time += dt
        if item["has_power"]:
            has_any_power = True
        power_weighted += item["power"] * dt
        power_time += dt
        if dt > 0.0:
            power_vals.append(item["power"])
            power_dts.append(dt)

    avg_hr_bpm: float | None = None
    if hr_time >= max(30.0, time_s * 0.30):
        avg_hr_bpm = round(hr_weighted / hr_time, 1)

    avg_power_w: float | None = None
    np_w: float | None = None
    if has_any_power and power_time > 0 and power_weighted > 0:
        avg_power_w = round(power_weighted / power_time, 1)
        computed_np = _compute_normalized_power(power_vals, durations=power_dts)
        if computed_np is not None:
            np_w = round(max(computed_np, avg_power_w), 1)
        else:
            np_w = avg_power_w

    return {
        "distance_km": round(dist_m / 1000.0, 2),
        "moving_time_sec": round(time_s, 1),
        "avg_speed_kmh": avg_speed_kmh,
        "avg_hr_bpm": avg_hr_bpm,
        "avg_power_w": avg_power_w,
        "normalized_power_w": np_w,
    }


def _compute_half_splits_and_decoupling(
    intervals: list[dict[str, Any]],
) -> dict[str, Any] | None:
    total_dist = sum(iv["ds"] for iv in intervals)
    total_time = sum(iv["dt"] for iv in intervals)
    if total_dist < 1000.0 or total_time < 120.0:
        return None

    half_target = total_dist * 0.5
    first_bucket: list[dict[str, Any]] = []
    second_bucket: list[dict[str, Any]] = []
    cum_dist = 0.0

    for iv in intervals:
        ds = iv["ds"]
        if cum_dist >= half_target:
            second_bucket.append(iv)
        elif cum_dist + ds <= half_target or ds <= 1e-6:
            first_bucket.append(iv)
        else:
            needed = half_target - cum_dist
            frac = max(0.0, min(1.0, needed / ds))
            mid_alt = iv["start_alt"] + (iv["end_alt"] - iv["start_alt"]) * frac
            first_bucket.append(
                {
                    **iv,
                    "ds": needed,
                    "dt": iv["dt"] * frac,
                    "end_alt": mid_alt,
                }
            )
            second_bucket.append(
                {
                    **iv,
                    "ds": ds - needed,
                    "dt": iv["dt"] * (1.0 - frac),
                    "start_alt": mid_alt,
                }
            )
        cum_dist += ds

    if not first_bucket or not second_bucket:
        return None

    first = _summarize_half_bucket(first_bucket)
    second = _summarize_half_bucket(second_bucket)

    speed_diff_kmh: float | None = None
    speed_diff_pct: float | None = None
    if first["avg_speed_kmh"] > 0:
        speed_diff_kmh = round(second["avg_speed_kmh"] - first["avg_speed_kmh"], 2)
        speed_diff_pct = round(
            (second["avg_speed_kmh"] - first["avg_speed_kmh"]) / first["avg_speed_kmh"] * 100.0,
            1,
        )

    hr_diff_bpm: float | None = None
    if first["avg_hr_bpm"] is not None and second["avg_hr_bpm"] is not None:
        hr_diff_bpm = round(second["avg_hr_bpm"] - first["avg_hr_bpm"], 1)

    power_diff_pct: float | None = None
    if (
        first["avg_power_w"] is not None
        and second["avg_power_w"] is not None
        and first["avg_power_w"] > 0
    ):
        power_diff_pct = round(
            (second["avg_power_w"] - first["avg_power_w"]) / first["avg_power_w"] * 100.0,
            1,
        )

    decoupling_pct: float | None = None

    first_p = first["normalized_power_w"] or first["avg_power_w"]
    second_p = second["normalized_power_w"] or second["avg_power_w"]

    if (
        first["avg_hr_bpm"]
        and second["avg_hr_bpm"]
        and first_p
        and second_p
    ):
        raw_ef1 = first_p / first["avg_hr_bpm"]
        raw_ef2 = second_p / second["avg_hr_bpm"]
        if raw_ef1 > 0:
            decoupling_pct = round((raw_ef1 - raw_ef2) / raw_ef1 * 100.0, 1)
    elif (
        first["avg_hr_bpm"]
        and second["avg_hr_bpm"]
        and first["avg_speed_kmh"] > 0
        and second["avg_speed_kmh"] > 0
    ):
        raw_ef1 = first["avg_speed_kmh"] / first["avg_hr_bpm"]
        raw_ef2 = second["avg_speed_kmh"] / second["avg_hr_bpm"]
        if raw_ef1 > 0:
            decoupling_pct = round((raw_ef1 - raw_ef2) / raw_ef1 * 100.0, 1)

    is_short_for_decoupling = total_time < 1800.0

    return {
        "first_half": first,
        "second_half": second,
        "speed_diff_kmh": speed_diff_kmh,
        "speed_diff_pct": speed_diff_pct,
        "hr_diff_bpm": hr_diff_bpm,
        "power_diff_pct": power_diff_pct,
        "decoupling_pct": decoupling_pct,
        "is_short_for_decoupling": is_short_for_decoupling,
    }


def _compute_km_split_highlights(
    intervals: list[dict[str, Any]],
) -> dict[str, Any] | None:
    if not intervals:
        return None

    split_len = 1000.0
    splits: list[dict[str, Any]] = []

    km_index = 1
    acc_dist = 0.0
    acc_time = 0.0
    acc_start_alt: float | None = None
    acc_end_alt: float | None = None
    acc_hr_weighted = 0.0
    acc_hr_time = 0.0

    def flush_split() -> None:
        nonlocal km_index, acc_dist, acc_time, acc_start_alt, acc_end_alt, acc_hr_weighted, acc_hr_time
        if acc_dist >= 1.0 and acc_time > 0.0:
            net_elev = (acc_end_alt - acc_start_alt) if (acc_start_alt is not None and acc_end_alt is not None) else 0.0
            avg_hr = round(acc_hr_weighted / acc_hr_time, 1) if acc_hr_time >= acc_time * 0.3 else None
            splits.append(
                {
                    "km": km_index,
                    "distance_m": round(acc_dist, 1),
                    "avg_speed_kmh": round((acc_dist / acc_time) * 3.6, 2),
                    "net_elevation_m": round(net_elev, 1),
                    "avg_hr_bpm": avg_hr,
                }
            )
            km_index += 1
        acc_dist = 0.0
        acc_time = 0.0
        acc_start_alt = None
        acc_end_alt = None
        acc_hr_weighted = 0.0
        acc_hr_time = 0.0

    for iv in intervals:
        rem_ds = iv["ds"]
        rem_dt = iv["dt"]
        cur_start_alt = iv["start_alt"]
        end_alt = iv["end_alt"]
        hr = iv["hr"]

        while rem_ds > 1e-6 and acc_dist + rem_ds >= split_len:
            needed = split_len - acc_dist
            frac = max(0.0, min(1.0, needed / rem_ds))
            sub_dt = rem_dt * frac
            mid_alt = cur_start_alt + (end_alt - cur_start_alt) * frac

            if acc_start_alt is None:
                acc_start_alt = cur_start_alt
            acc_end_alt = mid_alt
            acc_dist += needed
            acc_time += sub_dt
            if hr is not None:
                acc_hr_weighted += hr * sub_dt
                acc_hr_time += sub_dt

            flush_split()

            rem_ds -= needed
            rem_dt -= sub_dt
            cur_start_alt = mid_alt

        if rem_ds > 1e-6 or rem_dt > 1e-6:
            if acc_start_alt is None:
                acc_start_alt = cur_start_alt
            acc_end_alt = end_alt
            acc_dist += rem_ds
            acc_time += rem_dt
            if hr is not None:
                acc_hr_weighted += hr * rem_dt
                acc_hr_time += rem_dt

    flush_split()

    full_splits = [s for s in splits if s["distance_m"] >= 950.0]
    qualifying = full_splits if len(full_splits) >= 2 else [s for s in splits if s["distance_m"] >= 500.0]
    if len(qualifying) < 2:
        return None

    fastest = max(qualifying, key=lambda s: s["avg_speed_kmh"])
    slowest = min(qualifying, key=lambda s: s["avg_speed_kmh"])
    steepest = max(qualifying, key=lambda s: s["net_elevation_m"])
    max_climb = (
        {
            "km": steepest["km"],
            "net_elevation_m": steepest["net_elevation_m"],
            "avg_speed_kmh": steepest["avg_speed_kmh"],
            "avg_hr_bpm": steepest["avg_hr_bpm"],
        }
        if steepest["net_elevation_m"] >= 15.0
        else None
    )

    return {
        "total_full_km_splits": len(full_splits),
        "fastest_km": {
            "km": fastest["km"],
            "avg_speed_kmh": fastest["avg_speed_kmh"],
            "net_elevation_m": fastest["net_elevation_m"],
            "avg_hr_bpm": fastest["avg_hr_bpm"],
        },
        "slowest_km": {
            "km": slowest["km"],
            "avg_speed_kmh": slowest["avg_speed_kmh"],
            "net_elevation_m": slowest["net_elevation_m"],
            "avg_hr_bpm": slowest["avg_hr_bpm"],
        },
        "max_climb_km": max_climb,
    }


def _compute_historical_baseline(
    conn: sqlite3.Connection,
    ride_row: sqlite3.Row | dict[str, Any],
    this_distance_km: float,
    this_speed_kmh: float,
    this_avg_hr: int | None,
    this_np_w: float | None,
) -> dict[str, Any]:
    current_start_dt = _parse_utc_datetime(ride_row["start_date"])
    if current_start_dt is None:
        return {
            "has_sufficient_baseline": False,
            "ride_count_30d": 0,
            "total_distance_30d_km": 0.0,
            "ride_count_7d": 0,
            "total_distance_7d_km": 0.0,
        }

    current_start_iso = format_iso8601_utc(current_start_dt)
    window_30d_iso = format_iso8601_utc(current_start_dt - timedelta(days=30))
    window_7d_iso = format_iso8601_utc(current_start_dt - timedelta(days=7))

    rows = conn.execute(
        """
        SELECT id, start_date, total_distance, moving_time, average_moving_speed,
               average_heart_rate, average_power, normalized_power_watts, total_elevation_gain
        FROM rides
        WHERE id != ?
          AND start_date < ?
          AND start_date >= ?
          AND NOT (total_distance < 50.0 AND moving_time < 15.0)
        ORDER BY start_date DESC;
        """,
        (ride_row["id"], current_start_iso, window_30d_iso),
    ).fetchall()

    rows_7d = [r for r in rows if str(r["start_date"]) >= window_7d_iso]
    ride_count_30d = len(rows)
    total_distance_30d_km = round(sum(max(0.0, float(r["total_distance"])) for r in rows) / 1000.0, 2)
    ride_count_7d = len(rows_7d)
    total_distance_7d_km = round(sum(max(0.0, float(r["total_distance"])) for r in rows_7d) / 1000.0, 2)
    total_moving_7d_hours = round(sum(max(0.0, float(r["moving_time"])) for r in rows_7d) / 3600.0, 2)

    days_since_last_ride: float | None = None
    if rows:
        last_dt = _parse_utc_datetime(rows[0]["start_date"])
        if last_dt is not None:
            days_since_last_ride = round(max(0.0, (current_start_dt - last_dt).total_seconds() / 86400.0), 1)

    has_sufficient_baseline = ride_count_30d >= 2
    if not has_sufficient_baseline:
        return {
            "has_sufficient_baseline": False,
            "ride_count_30d": ride_count_30d,
            "total_distance_30d_km": total_distance_30d_km,
            "avg_distance_30d_km": None,
            "avg_speed_30d_kmh": None,
            "avg_hr_30d_bpm": None,
            "avg_np_30d_w": None,
            "vs_30d_distance_pct": None,
            "vs_30d_speed_pct": None,
            "vs_30d_speed_diff_kmh": None,
            "vs_30d_hr_pct": None,
            "vs_30d_hr_diff_bpm": None,
            "vs_30d_np_pct": None,
            "ride_count_7d": ride_count_7d,
            "total_distance_7d_km": total_distance_7d_km,
            "total_moving_time_7d_hours": total_moving_7d_hours,
            "rest_days_since_last_ride": days_since_last_ride,
        }

    avg_distance_30d_km = round(total_distance_30d_km / ride_count_30d, 2)

    speeds_kmh = [
        float(r["average_moving_speed"]) * 3.6
        for r in rows
        if r["average_moving_speed"] is not None and float(r["average_moving_speed"]) > 0
    ]
    avg_speed_30d_kmh = round(sum(speeds_kmh) / len(speeds_kmh), 2) if speeds_kmh else None

    hrs = [
        int(r["average_heart_rate"])
        for r in rows
        if r["average_heart_rate"] is not None and int(r["average_heart_rate"]) > 0
    ]
    avg_hr_30d_bpm = round(sum(hrs) / len(hrs), 1) if len(hrs) >= 2 else None

    nps = [
        float(r["normalized_power_watts"])
        for r in rows
        if r["normalized_power_watts"] is not None and float(r["normalized_power_watts"]) > 0
    ]
    avg_np_30d_w = round(sum(nps) / len(nps), 1) if len(nps) >= 2 else None

    vs_30d_distance_pct = (
        round((this_distance_km - avg_distance_30d_km) / avg_distance_30d_km * 100.0, 1)
        if avg_distance_30d_km > 0
        else None
    )
    vs_30d_speed_pct = (
        round((this_speed_kmh - avg_speed_30d_kmh) / avg_speed_30d_kmh * 100.0, 1)
        if avg_speed_30d_kmh and avg_speed_30d_kmh > 0 and this_speed_kmh > 0
        else None
    )
    vs_30d_speed_diff_kmh = (
        round(this_speed_kmh - avg_speed_30d_kmh, 2)
        if avg_speed_30d_kmh and avg_speed_30d_kmh > 0 and this_speed_kmh > 0
        else None
    )
    vs_30d_hr_pct = (
        round((this_avg_hr - avg_hr_30d_bpm) / avg_hr_30d_bpm * 100.0, 1)
        if avg_hr_30d_bpm and avg_hr_30d_bpm > 0 and this_avg_hr and this_avg_hr > 0
        else None
    )
    vs_30d_hr_diff_bpm = (
        round(this_avg_hr - avg_hr_30d_bpm, 1)
        if avg_hr_30d_bpm and avg_hr_30d_bpm > 0 and this_avg_hr and this_avg_hr > 0
        else None
    )
    vs_30d_np_pct = (
        round((this_np_w - avg_np_30d_w) / avg_np_30d_w * 100.0, 1)
        if avg_np_30d_w and avg_np_30d_w > 0 and this_np_w and this_np_w > 0
        else None
    )

    return {
        "has_sufficient_baseline": True,
        "ride_count_30d": ride_count_30d,
        "total_distance_30d_km": total_distance_30d_km,
        "avg_distance_30d_km": avg_distance_30d_km,
        "avg_speed_30d_kmh": avg_speed_30d_kmh,
        "avg_hr_30d_bpm": avg_hr_30d_bpm,
        "avg_np_30d_w": avg_np_30d_w,
        "vs_30d_distance_pct": vs_30d_distance_pct,
        "vs_30d_speed_pct": vs_30d_speed_pct,
        "vs_30d_speed_diff_kmh": vs_30d_speed_diff_kmh,
        "vs_30d_hr_pct": vs_30d_hr_pct,
        "vs_30d_hr_diff_bpm": vs_30d_hr_diff_bpm,
        "vs_30d_np_pct": vs_30d_np_pct,
        "ride_count_7d": ride_count_7d,
        "total_distance_7d_km": total_distance_7d_km,
        "total_moving_time_7d_hours": total_moving_7d_hours,
        "rest_days_since_last_ride": days_since_last_ride,
    }


def _sanitize_weight_value(raw: Any, *, lower: float, upper: float) -> float | None:
    if raw is None or isinstance(raw, bool):
        return None
    try:
        num = float(raw)
    except (TypeError, ValueError):
        return None
    if not math.isfinite(num) or not (lower <= num <= upper):
        return None
    return round(num, 1)


def _clamp_resting_hr_to_reserve_spread(max_hr: int, rest_hr: int) -> int:
    if rest_hr > max_hr - MIN_HR_RESERVE_SPREAD_BPM:
        return max(MIN_VALID_REST_HR, min(FALLBACK_REST_HR, max_hr - MIN_HR_RESERVE_SPREAD_BPM))
    return rest_hr


def _sanitize_profile_inputs(
    max_hr: int | None = None,
    rest_hr: int | None = None,
    bike_type: str | None = None,
) -> tuple[int | None, int | None, str | None]:
    clean_max_hr: int | None = None
    if max_hr is not None and MIN_VALID_MAX_HR_BPM <= max_hr <= MAX_VALID_MAX_HR_BPM:
        clean_max_hr = int(max_hr)

    clean_rest_hr: int | None = None
    if rest_hr is not None:
        if MIN_VALID_REST_HR <= rest_hr <= MAX_VALID_REST_HR:
            clean_rest_hr = int(rest_hr)
        else:
            # 生理静息心率护栏：越界脏数据（如 103 bpm）自动修正为安全基准 65 bpm
            clean_rest_hr = FALLBACK_REST_HR

    if clean_max_hr is not None and clean_rest_hr is not None:
        clean_rest_hr = _clamp_resting_hr_to_reserve_spread(clean_max_hr, clean_rest_hr)

    clean_bike_type: str | None = None
    if isinstance(bike_type, str):
        candidate = bike_type.strip().lower()
        if candidate in VALID_BIKE_TYPES:
            clean_bike_type = candidate

    return clean_max_hr, clean_rest_hr, clean_bike_type


def _sanitize_cadence_sensor_name(raw: Any) -> str | None:
    if not isinstance(raw, str):
        return None
    cleaned = raw.strip()
    if not cleaned:
        return None
    return cleaned[:80]


def _sanitize_cadence_sensor_battery(raw: Any) -> int | None:
    if raw is None or isinstance(raw, bool):
        return None
    try:
        num = int(round(float(raw)))
    except (TypeError, ValueError):
        return None
    if 0 <= num <= 100:
        return num
    return None


def _sanitize_iso_timestamp(raw: Any) -> str | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    try:
        return parse_iso8601_utc(raw)
    except ValueError:
        return None


def _sanitize_di2_drivetrain(raw: Any) -> dict[str, Any] | None:
    """Validate & normalize Di2DrivetrainConfig JSON matching iOS Codable wire format."""
    if raw is None:
        return None
    obj: Any = raw
    if isinstance(raw, str):
        stripped = raw.strip()
        if not stripped:
            return None
        try:
            obj = json.loads(stripped)
        except Exception:
            return None
    if not isinstance(obj, dict):
        return None

    chainring_raw = obj.get("chainring")
    if not isinstance(chainring_raw, dict):
        return None
    kind = str(chainring_raw.get("kind") or "").strip()
    if kind == "single1x":
        raw_teeth = chainring_raw.get("teeth")
        if raw_teeth is None or isinstance(raw_teeth, bool):
            return None
        try:
            teeth_f = float(raw_teeth)
        except (TypeError, ValueError):
            return None
        if not math.isfinite(teeth_f):
            return None
        teeth_val = int(round(teeth_f))
        teeth_val = max(24, min(62, teeth_val))
        clean_chainring: dict[str, Any] = {"kind": "single1x", "teeth": teeth_val}
    elif kind == "double2x":
        raw_small = chainring_raw.get("smallTeeth")
        raw_large = chainring_raw.get("largeTeeth")
        if raw_small is None or raw_large is None or isinstance(raw_small, bool) or isinstance(raw_large, bool):
            return None
        try:
            small_f = float(raw_small)
            large_f = float(raw_large)
        except (TypeError, ValueError):
            return None
        if not (math.isfinite(small_f) and math.isfinite(large_f)):
            return None
        small_val = int(round(small_f))
        large_val = int(round(large_f))
        resolved_small = max(20, min(65, min(small_val, large_val)))
        resolved_large = max(resolved_small, min(65, max(small_val, large_val)))
        clean_chainring = {
            "kind": "double2x",
            "smallTeeth": resolved_small,
            "largeTeeth": resolved_large,
        }
    else:
        return None

    raw_custom_cogs = obj.get("customCassetteCogs")
    clean_custom_cogs: list[int] | None = None
    if raw_custom_cogs is not None:
        if not isinstance(raw_custom_cogs, list) or not (8 <= len(raw_custom_cogs) <= 13):
            return None
        parsed_cogs: list[int] = []
        for item in raw_custom_cogs:
            if isinstance(item, bool):
                return None
            try:
                cog_f = float(item)
            except (TypeError, ValueError):
                return None
            if not math.isfinite(cog_f):
                return None
            cog_val = int(round(cog_f))
            if not (9 <= cog_val <= 60):
                return None
            parsed_cogs.append(cog_val)
        unique_desc = sorted(set(parsed_cogs), reverse=True)
        if len(unique_desc) != len(parsed_cogs):
            return None
        clean_custom_cogs = unique_desc

    cassette_preset = str(obj.get("cassettePreset") or "").strip()
    if cassette_preset not in DI2_CASSETTE_PRESETS_BY_ID:
        if clean_custom_cogs is not None:
            cassette_preset = "shimano12s11to34"
        else:
            return None

    result: dict[str, Any] = {
        "chainring": clean_chainring,
        "cassettePreset": cassette_preset,
    }
    if clean_custom_cogs is not None:
        result["customCassetteCogs"] = clean_custom_cogs
    return result


def _drivetrain_effective_cassette_cogs(drivetrain_config: dict[str, Any] | None) -> tuple[int, ...] | None:
    clean = _sanitize_di2_drivetrain(drivetrain_config)
    if clean is None:
        return None
    custom = clean.get("customCassetteCogs")
    if isinstance(custom, list) and 8 <= len(custom) <= 13:
        return tuple(int(c) for c in custom)
    return DI2_CASSETTE_PRESETS_BY_ID.get(clean["cassettePreset"])


def _drivetrain_config_fingerprint_token(drivetrain_config: dict[str, Any] | None) -> str | None:
    """与 iOS `Di2DrivetrainConfig.fingerprintToken` 100% 字节对齐的传动配置指纹。"""
    clean = _sanitize_di2_drivetrain(drivetrain_config)
    if clean is None:
        return None
    cr = clean["chainring"]
    if cr["kind"] == "single1x":
        cr_token = f"1x{int(cr['teeth'])}"
    else:
        cr_token = f"2x{int(cr['smallTeeth'])}-{int(cr['largeTeeth'])}"
    cogs = _drivetrain_effective_cassette_cogs(clean)
    if not cogs:
        return None
    return f"{cr_token}@{','.join(str(c) for c in cogs)}"


def _serialize_di2_drivetrain(config: dict[str, Any] | None) -> str | None:
    if config is None:
        return None
    return json.dumps(config, ensure_ascii=False, separators=(",", ":"), sort_keys=True)


def _read_user_profile_row_fields(row: sqlite3.Row | None) -> dict[str, Any]:
    """统一收口 `user_profile` SQL 行读取与字段清洗。"""
    row_keys = row.keys() if row is not None else ()
    return {
        "max_hr": int(row["max_hr"]) if row is not None and row["max_hr"] is not None else None,
        "rest_hr": int(row["rest_hr"]) if row is not None and row["rest_hr"] is not None else None,
        "max_hr_locked": bool(row["max_hr_locked"]) if row is not None and "max_hr_locked" in row_keys and row["max_hr_locked"] is not None else False,
        "rest_hr_locked": bool(row["rest_hr_locked"]) if row is not None and "rest_hr_locked" in row_keys and row["rest_hr_locked"] is not None else False,
        "bike_type": str(row["bike_type"]) if row is not None and "bike_type" in row_keys and row["bike_type"] else None,
        "rider_weight_kg": (
            _sanitize_weight_value(row["rider_weight_kg"], lower=30.0, upper=200.0)
            if row is not None and "rider_weight_kg" in row_keys
            else None
        ),
        "bike_weight_kg": (
            _sanitize_weight_value(row["bike_weight_kg"], lower=3.0, upper=50.0)
            if row is not None and "bike_weight_kg" in row_keys
            else None
        ),
        "cadence_sensor_name": (
            _sanitize_cadence_sensor_name(row["cadence_sensor_name"])
            if row is not None and "cadence_sensor_name" in row_keys
            else None
        ),
        "cadence_sensor_battery": (
            _sanitize_cadence_sensor_battery(row["cadence_sensor_battery"])
            if row is not None and "cadence_sensor_battery" in row_keys
            else None
        ),
        "cadence_sensor_battery_updated_at": (
            _sanitize_iso_timestamp(row["cadence_sensor_battery_updated_at"])
            if row is not None and "cadence_sensor_battery_updated_at" in row_keys
            else None
        ),
        "di2_device_name": (
            _sanitize_cadence_sensor_name(row["di2_device_name"])
            if row is not None and "di2_device_name" in row_keys
            else None
        ),
        "di2_battery": (
            _sanitize_cadence_sensor_battery(row["di2_battery"])
            if row is not None and "di2_battery" in row_keys
            else None
        ),
        "di2_battery_updated_at": (
            _sanitize_iso_timestamp(row["di2_battery_updated_at"])
            if row is not None and "di2_battery_updated_at" in row_keys
            else None
        ),
        "di2_drivetrain": (
            _sanitize_di2_drivetrain(row["di2_drivetrain_json"])
            if row is not None and "di2_drivetrain_json" in row_keys
            else None
        ),
        "updated_at": (
            _sanitize_iso_timestamp(row["updated_at"])
            if row is not None and "updated_at" in row_keys
            else None
        ),
    }


def _load_user_profile(conn: sqlite3.Connection) -> dict[str, Any]:
    row = conn.execute(
        "SELECT * FROM user_profile WHERE id = 1;"
    ).fetchone()
    raw = _read_user_profile_row_fields(row)
    clean_max, clean_rest, clean_bike = _sanitize_profile_inputs(
        raw["max_hr"], raw["rest_hr"], raw["bike_type"]
    )
    effective_max = clean_max if clean_max is not None else DEFAULT_MAX_HR
    effective_rest = clean_rest if clean_rest is not None else DEFAULT_REST_HR
    effective_rest = _clamp_resting_hr_to_reserve_spread(effective_max, effective_rest)

    eff_rider_wt = raw["rider_weight_kg"] if raw["rider_weight_kg"] is not None else DEFAULT_RIDER_WEIGHT_KG
    eff_bike_wt = raw["bike_weight_kg"] if raw["bike_weight_kg"] is not None else DEFAULT_BIKE_WEIGHT_KG

    return {
        "max_hr": effective_max,
        "rest_hr": effective_rest,
        "max_hr_locked": raw["max_hr_locked"],
        "rest_hr_locked": raw["rest_hr_locked"],
        "bike_type": clean_bike,
        "rider_weight_kg": raw["rider_weight_kg"],
        "bike_weight_kg": raw["bike_weight_kg"],
        "total_mass_kg": round(eff_rider_wt + eff_bike_wt, 1),
        "cadence_sensor_name": raw["cadence_sensor_name"],
        "cadence_sensor_battery": raw["cadence_sensor_battery"],
        "cadence_sensor_battery_updated_at": raw["cadence_sensor_battery_updated_at"],
        "di2_device_name": raw["di2_device_name"],
        "di2_battery": raw["di2_battery"],
        "di2_battery_updated_at": raw["di2_battery_updated_at"],
        "di2_drivetrain": raw["di2_drivetrain"],
        "has_custom_hr": (clean_max is not None or clean_rest is not None),
        "updated_at": raw["updated_at"],
    }


def _resolve_effective_analysis_profile(
    conn: sqlite3.Connection,
    *,
    max_hr: int | None = None,
    rest_hr: int | None = None,
    bike_type: str | None = None,
    rider_weight_kg: float | None = None,
    bike_weight_kg: float | None = None,
    di2_drivetrain: dict[str, Any] | str | None = None,
) -> dict[str, Any]:
    """只读合成用于 AI 分析的生效用户档案（绝不写入 SQLite 或推进 `user_profile.updated_at`）。"""
    base = _load_user_profile(conn)
    clean_max, clean_rest, clean_bike = _sanitize_profile_inputs(max_hr, rest_hr, bike_type)
    clean_rider_wt = _sanitize_weight_value(rider_weight_kg, lower=30.0, upper=200.0)
    clean_bike_wt = _sanitize_weight_value(bike_weight_kg, lower=3.0, upper=50.0)
    clean_drivetrain = _sanitize_di2_drivetrain(di2_drivetrain)

    eff_max = clean_max if clean_max is not None else int(base["max_hr"])
    eff_rest = clean_rest if clean_rest is not None else int(base["rest_hr"])
    eff_rest = _clamp_resting_hr_to_reserve_spread(eff_max, eff_rest)
    eff_bike = clean_bike if clean_bike is not None else base.get("bike_type")
    eff_rider_wt = clean_rider_wt if clean_rider_wt is not None else base.get("rider_weight_kg")
    eff_bike_wt = clean_bike_wt if clean_bike_wt is not None else base.get("bike_weight_kg")
    eff_drivetrain = clean_drivetrain if clean_drivetrain is not None else base.get("di2_drivetrain")

    total_mass = round(
        (eff_rider_wt if eff_rider_wt is not None else DEFAULT_RIDER_WEIGHT_KG)
        + (eff_bike_wt if eff_bike_wt is not None else DEFAULT_BIKE_WEIGHT_KG),
        1,
    )
    return {
        **base,
        "max_hr": eff_max,
        "rest_hr": eff_rest,
        "has_custom_hr": bool(base["has_custom_hr"] or clean_max is not None or clean_rest is not None),
        "bike_type": eff_bike,
        "rider_weight_kg": eff_rider_wt,
        "bike_weight_kg": eff_bike_wt,
        "total_mass_kg": total_mass,
        "di2_drivetrain": eff_drivetrain,
    }


def _upsert_user_profile(
    conn: sqlite3.Connection,
    max_hr: int | None = None,
    rest_hr: int | None = None,
    max_hr_locked: bool | None = None,
    rest_hr_locked: bool | None = None,
    bike_type: str | None = None,
    rider_weight_kg: float | None = None,
    bike_weight_kg: float | None = None,
    cadence_sensor_name: str | None = None,
    cadence_sensor_battery: int | None = None,
    cadence_sensor_battery_updated_at: str | None = None,
    di2_device_name: str | None = None,
    di2_battery: int | None = None,
    di2_battery_updated_at: str | None = None,
    di2_drivetrain: dict[str, Any] | None = None,
    updated_at: str | None = None,
    fields_set: set[str] | None = None,
) -> dict[str, Any]:
    clean_max, clean_rest, clean_bike = _sanitize_profile_inputs(max_hr, rest_hr, bike_type)
    clean_rider_wt = _sanitize_weight_value(rider_weight_kg, lower=30.0, upper=200.0)
    clean_bike_wt = _sanitize_weight_value(bike_weight_kg, lower=3.0, upper=50.0)
    clean_sensor_name = _sanitize_cadence_sensor_name(cadence_sensor_name)
    clean_sensor_bat = _sanitize_cadence_sensor_battery(cadence_sensor_battery)
    clean_sensor_bat_at = _sanitize_iso_timestamp(cadence_sensor_battery_updated_at)
    clean_di2_name = _sanitize_cadence_sensor_name(di2_device_name)
    clean_di2_bat = _sanitize_cadence_sensor_battery(di2_battery)
    clean_di2_bat_at = _sanitize_iso_timestamp(di2_battery_updated_at)
    clean_di2_drivetrain = _sanitize_di2_drivetrain(di2_drivetrain)
    clean_updated_at = _sanitize_iso_timestamp(updated_at)

    existing = conn.execute(
        "SELECT * FROM user_profile WHERE id = 1;"
    ).fetchone()
    cur = _read_user_profile_row_fields(existing)
    existing_max = cur["max_hr"]
    existing_rest_raw = cur["rest_hr"]
    _, existing_rest_clean, _ = _sanitize_profile_inputs(None, existing_rest_raw, None)
    existing_max_locked = cur["max_hr_locked"]
    existing_rest_locked = cur["rest_hr_locked"]
    existing_bike = cur["bike_type"]
    existing_rider_wt = cur["rider_weight_kg"]
    existing_bike_wt = cur["bike_weight_kg"]
    existing_sensor_name = cur["cadence_sensor_name"]
    existing_sensor_bat = cur["cadence_sensor_battery"]
    existing_sensor_bat_at = cur["cadence_sensor_battery_updated_at"]
    existing_di2_name = cur["di2_device_name"]
    existing_di2_bat = cur["di2_battery"]
    existing_di2_bat_at = cur["di2_battery_updated_at"]
    existing_di2_drivetrain = cur["di2_drivetrain"]
    existing_updated_at = cur["updated_at"]

    def _merge_explicit(field_name: str, clean_val: Any, existing_val: Any) -> Any:
        if fields_set is not None and field_name in fields_set:
            return clean_val
        return clean_val if clean_val is not None else existing_val

    merged_max = clean_max if clean_max is not None else existing_max
    merged_rest = clean_rest if clean_rest is not None else existing_rest_clean
    merged_max_locked = bool(max_hr_locked) if max_hr_locked is not None else existing_max_locked
    merged_rest_locked = bool(rest_hr_locked) if rest_hr_locked is not None else existing_rest_locked
    merged_bike = clean_bike if clean_bike is not None else existing_bike
    merged_rider_wt = clean_rider_wt if clean_rider_wt is not None else existing_rider_wt
    merged_bike_wt = clean_bike_wt if clean_bike_wt is not None else existing_bike_wt

    merged_sensor_name = _merge_explicit("cadenceSensorName", clean_sensor_name, existing_sensor_name)
    merged_sensor_bat = _merge_explicit("cadenceSensorBattery", clean_sensor_bat, existing_sensor_bat)
    merged_sensor_bat_at = _merge_explicit("cadenceSensorBatteryUpdatedAt", clean_sensor_bat_at, existing_sensor_bat_at)
    if merged_sensor_name is None and fields_set is not None and "cadenceSensorName" in fields_set:
        merged_sensor_bat = None
        merged_sensor_bat_at = None

    merged_di2_name = _merge_explicit("di2DeviceName", clean_di2_name, existing_di2_name)
    merged_di2_bat = _merge_explicit("di2Battery", clean_di2_bat, existing_di2_bat)
    merged_di2_bat_at = _merge_explicit("di2BatteryUpdatedAt", clean_di2_bat_at, existing_di2_bat_at)
    if merged_di2_name is None and fields_set is not None and "di2DeviceName" in fields_set:
        merged_di2_bat = None
        merged_di2_bat_at = None

    if fields_set is not None and "di2Drivetrain" in fields_set:
        if di2_drivetrain is None:
            merged_di2_drivetrain = None
        else:
            merged_di2_drivetrain = (
                clean_di2_drivetrain if clean_di2_drivetrain is not None else existing_di2_drivetrain
            )
    else:
        merged_di2_drivetrain = (
            clean_di2_drivetrain if clean_di2_drivetrain is not None else existing_di2_drivetrain
        )

    if merged_max is not None and merged_rest is not None:
        merged_rest = _clamp_resting_hr_to_reserve_spread(merged_max, merged_rest)

    has_incoming_input = any(
        val is not None
        for val in (
            clean_max,
            clean_rest,
            max_hr_locked,
            rest_hr_locked,
            clean_bike,
            clean_rider_wt,
            clean_bike_wt,
            clean_sensor_name,
            clean_sensor_bat,
            clean_sensor_bat_at,
            clean_di2_name,
            clean_di2_bat,
            clean_di2_bat_at,
            clean_di2_drivetrain,
        )
    ) or bool(
        fields_set
        and fields_set.intersection(
            {
                "cadenceSensorName",
                "cadenceSensorBattery",
                "cadenceSensorBatteryUpdatedAt",
                "di2DeviceName",
                "di2Battery",
                "di2BatteryUpdatedAt",
                "di2Drivetrain",
            }
        )
    )

    did_values_change = (
        existing is None
        or merged_max != existing_max
        or merged_rest != existing_rest_raw
        or merged_max_locked != existing_max_locked
        or merged_rest_locked != existing_rest_locked
        or merged_bike != existing_bike
        or merged_rider_wt != existing_rider_wt
        or merged_bike_wt != existing_bike_wt
        or merged_sensor_name != existing_sensor_name
        or merged_sensor_bat != existing_sensor_bat
        or merged_sensor_bat_at != existing_sensor_bat_at
        or merged_di2_name != existing_di2_name
        or merged_di2_bat != existing_di2_bat
        or merged_di2_bat_at != existing_di2_bat_at
        or merged_di2_drivetrain != existing_di2_drivetrain
    )
    incoming_updated_dt = _parse_utc_datetime(clean_updated_at) if clean_updated_at else None
    existing_updated_dt = _parse_utc_datetime(existing_updated_at) if existing_updated_at else None

    # Strict LWW guardrail: never allow an older incoming updatedAt to overwrite a newer stored profile
    # or artificially advance updated_at to utc_now_iso().
    if (
        existing is not None
        and incoming_updated_dt is not None
        and existing_updated_dt is not None
        and incoming_updated_dt < existing_updated_dt
    ):
        return _load_user_profile(conn)

    has_newer_explicit_stamp = (
        incoming_updated_dt is not None
        and (existing_updated_dt is None or incoming_updated_dt > existing_updated_dt)
    )

    if (has_incoming_input and (did_values_change or has_newer_explicit_stamp)) or (
        existing_rest_raw is not None and existing_rest_raw != existing_rest_clean
    ):
        if clean_updated_at is not None:
            final_updated_at = clean_updated_at
        else:
            now_iso = utc_now_iso()
            final_updated_at = (
                existing_updated_at
                if (existing_updated_at and existing_updated_at > now_iso)
                else now_iso
            )
        _upsert_user_profile_row(
            conn,
            {
                "max_hr": merged_max,
                "rest_hr": merged_rest,
                "max_hr_locked": 1 if merged_max_locked else 0,
                "rest_hr_locked": 1 if merged_rest_locked else 0,
                "bike_type": merged_bike,
                "rider_weight_kg": merged_rider_wt,
                "bike_weight_kg": merged_bike_wt,
                "cadence_sensor_name": merged_sensor_name,
                "cadence_sensor_battery": merged_sensor_bat,
                "cadence_sensor_battery_updated_at": merged_sensor_bat_at,
                "di2_device_name": merged_di2_name,
                "di2_battery": merged_di2_bat,
                "di2_battery_updated_at": merged_di2_bat_at,
                "di2_drivetrain_json": _serialize_di2_drivetrain(merged_di2_drivetrain),
                "updated_at": final_updated_at,
            },
        )
        if conn.isolation_level is not None:
            conn.commit()

    return _load_user_profile(conn)


def _karvonen_zone_boundaries(max_hr: int, rest_hr: int) -> tuple[int, int, int, int]:
    """与 iOS `RideSettings.heartRateZoneBoundaries()` 100% 对齐的四舍五入整点 Karvonen HRR 边界。"""
    clean_max = max_hr if (MIN_VALID_MAX_HR_BPM <= max_hr <= MAX_VALID_MAX_HR_BPM) else DEFAULT_MAX_HR
    clean_rest = rest_hr if (MIN_VALID_REST_HR <= rest_hr <= MAX_VALID_REST_HR) else FALLBACK_REST_HR
    clean_rest = _clamp_resting_hr_to_reserve_spread(clean_max, clean_rest)
    hrr = float(max(1, clean_max - clean_rest))
    rest_f = float(clean_rest)

    def _round_half_away(x: float) -> int:
        return int(math.floor(x + 0.5))

    z2_lower = _round_half_away(rest_f + 0.60 * hrr)
    z3_lower = max(z2_lower + 1, _round_half_away(rest_f + 0.70 * hrr))
    z4_lower = max(z3_lower + 1, _round_half_away(rest_f + 0.80 * hrr))
    z5_lower = max(z4_lower + 1, _round_half_away(rest_f + 0.90 * hrr))
    return z2_lower, z3_lower, z4_lower, z5_lower


def _karvonen_zone_for_boundaries(
    hr_bpm: float,
    boundaries: tuple[int, int, int, int],
) -> str:
    z2_lower, z3_lower, z4_lower, z5_lower = boundaries
    hr_int = int(math.floor(hr_bpm + 0.5))
    if hr_int < z2_lower:
        return "Z1"
    if hr_int < z3_lower:
        return "Z2"
    if hr_int < z4_lower:
        return "Z3"
    if hr_int < z5_lower:
        return "Z4"
    return "Z5"


def _karvonen_zone(hr_bpm: float, max_hr: int, rest_hr: int) -> str:
    return _karvonen_zone_for_boundaries(hr_bpm, _karvonen_zone_boundaries(max_hr, rest_hr))


def _is_isolated_hr_spike(
    prev_bpm: float,
    curr_bpm: float,
    next_bpm: float,
    dt_left: float,
    dt_right: float,
) -> bool:
    """Mirror iOS HeartRateMetricsProcessor.isIsolatedSpike (>= 40 bpm dual-sided jump within <= 30s)."""
    if (
        not (math.isfinite(prev_bpm) and math.isfinite(curr_bpm) and math.isfinite(next_bpm))
        or not (math.isfinite(dt_left) and math.isfinite(dt_right))
        or dt_left <= 0.0
        or dt_left > HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS
        or dt_right <= 0.0
        or dt_right > HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS
    ):
        return False
    upward = (curr_bpm - prev_bpm) >= HR_ISOLATED_SPIKE_JUMP_BPM and (curr_bpm - next_bpm) >= HR_ISOLATED_SPIKE_JUMP_BPM
    downward = (prev_bpm - curr_bpm) >= HR_ISOLATED_SPIKE_JUMP_BPM and (next_bpm - curr_bpm) >= HR_ISOLATED_SPIKE_JUMP_BPM
    return upward or downward


def _despike_heart_rate_samples(
    samples: list[tuple[datetime, float]],
) -> list[tuple[datetime, float]]:
    """Mirror iOS HeartRateMetricsProcessor.despikeSamples for optical single-point HR spikes."""
    if len(samples) < 3:
        return list(samples)
    result = list(samples)

    # 1. Internal isolated single-point spike -> time-linear interpolation
    for idx in range(1, len(samples) - 1):
        left_ts, left_bpm = result[idx - 1]
        curr_ts, curr_bpm = samples[idx]
        right_ts, right_bpm = samples[idx + 1]
        dt_left = (curr_ts - left_ts).total_seconds()
        dt_right = (right_ts - curr_ts).total_seconds()
        if _is_isolated_hr_spike(left_bpm, curr_bpm, right_bpm, dt_left, dt_right):
            total_dt = dt_left + dt_right
            interpolated = (
                left_bpm + (right_bpm - left_bpm) * (dt_left / total_dt)
                if total_dt > 1e-6
                else (left_bpm + right_bpm) * 0.5
            )
            result[idx] = (curr_ts, interpolated)

    # 2. Endpoint isolated optical spike protection
    dt01 = (result[1][0] - result[0][0]).total_seconds()
    dt12 = (result[2][0] - result[1][0]).total_seconds()
    if (
        0.0 < dt01 <= HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS
        and 0.0 < dt12 <= HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS
        and abs(result[1][1] - result[2][1]) <= 15.0
        and abs(result[0][1] - result[1][1]) >= HR_ISOLATED_ENDPOINT_SPIKE_BPM
    ):
        result[0] = (result[0][0], result[1][1])

    last_idx = len(result) - 1
    dt_last = (result[last_idx][0] - result[last_idx - 1][0]).total_seconds()
    dt_prev = (result[last_idx - 1][0] - result[last_idx - 2][0]).total_seconds()
    if (
        0.0 < dt_last <= HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS
        and 0.0 < dt_prev <= HR_ISOLATED_SPIKE_MAX_SIDE_GAP_SECONDS
        and abs(result[last_idx - 1][1] - result[last_idx - 2][1]) <= 15.0
        and abs(result[last_idx][1] - result[last_idx - 1][1]) >= HR_ISOLATED_ENDPOINT_SPIKE_BPM
    ):
        result[last_idx] = (result[last_idx][0], result[last_idx - 1][1])

    return result


def _is_hr_pause_span(
    points: list[dict[str, Any]],
    prev_idx: int,
    curr_idx: int,
    dt: float,
) -> bool:
    """Return True if the span between two HR track points is a pause gap (>45s, >10s slow, or stationary pause)."""
    prev_pt = points[prev_idx]
    curr_pt = points[curr_idx]
    if _is_offline_pause_gap(
        prev_pt,
        curr_pt,
        dt,
        max_gap_seconds=OFFLINE_HR_MAX_ACCUMULATION_GAP_SECONDS,
    ):
        return True

    # Check intermediate steps for pause gaps hidden between sparse HR samples
    for k in range(prev_idx + 1, curr_idx + 1):
        step_dt = (points[k]["ts"] - points[k - 1]["ts"]).total_seconds()
        if _is_offline_pause_gap(
            points[k - 1],
            points[k],
            step_dt,
            max_gap_seconds=OFFLINE_HR_MAX_ACCUMULATION_GAP_SECONDS,
        ):
            return True

    # Exclude stationary pauses where both endpoints and average segment displacement are below moving speed
    prev_spd = _finite_float_or_default(prev_pt.get("speed"), 0.0)
    curr_spd = _finite_float_or_default(curr_pt.get("speed"), 0.0)
    if prev_spd < OFFLINE_MOVING_SPEED_MPS and curr_spd < OFFLINE_MOVING_SPEED_MPS:
        prev_dist = prev_pt.get("distance")
        curr_dist = curr_pt.get("distance")
        if prev_dist is not None and curr_dist is not None:
            ds = max(0.0, _finite_float_or_default(curr_dist, 0.0) - _finite_float_or_default(prev_dist, 0.0))
        else:
            ds = max(
                0.0,
                _haversine_meters(
                    _finite_float_or_default(prev_pt.get("lat", prev_pt.get("latitude", 0.0)), 0.0),
                    _finite_float_or_default(prev_pt.get("lon", prev_pt.get("longitude", 0.0)), 0.0),
                    _finite_float_or_default(curr_pt.get("lat", curr_pt.get("latitude", 0.0)), 0.0),
                    _finite_float_or_default(curr_pt.get("lon", curr_pt.get("longitude", 0.0)), 0.0),
                ),
            )
        seg_speed = ds / dt if dt > 0.0 else 0.0
        if not math.isfinite(seg_speed) or seg_speed < OFFLINE_MOVING_SPEED_MPS:
            return True

    return False


def _recompute_hr_zones_from_track(
    sanitized_points: list[dict[str, Any]],
    max_hr: int,
    rest_hr: int,
) -> dict[str, float]:
    zones = {f"Z{i}": 0.0 for i in range(1, 6)}
    hr_indices = [
        idx
        for idx, pt in enumerate(sanitized_points)
        if pt["heartRate"] is not None
    ]
    if not hr_indices:
        return zones

    despiked_samples = _despike_heart_rate_samples(
        [(sanitized_points[idx]["ts"], float(sanitized_points[idx]["heartRate"])) for idx in hr_indices]
    )
    hr_zone_boundaries = _karvonen_zone_boundaries(max_hr, rest_hr)

    accumulated = 0.0
    for j in range(1, len(hr_indices)):
        prev_idx = hr_indices[j - 1]
        curr_idx = hr_indices[j]
        prev_ts, prev_hr = despiked_samples[j - 1]
        curr_ts, _ = despiked_samples[j]
        dt = (curr_ts - prev_ts).total_seconds()
        if _is_hr_pause_span(sanitized_points, prev_idx, curr_idx, dt):
            continue
        zone = _karvonen_zone_for_boundaries(float(prev_hr), hr_zone_boundaries)
        zones[zone] += dt
        accumulated += dt

    if accumulated <= 0.0:
        for _, hr_val in despiked_samples:
            zone = _karvonen_zone_for_boundaries(float(hr_val), hr_zone_boundaries)
            zones[zone] += 1.0

    return zones


def _resolve_effective_hr_zones(
    persisted_zones: dict[str, float],
    sanitized_points: list[dict[str, Any]],
    max_hr: int,
    rest_hr: int,
    has_custom_hr: bool,
) -> dict[str, float]:
    hr_vals = [pt["heartRate"] for pt in sanitized_points if pt["heartRate"] is not None]
    peak_track_hr = max(hr_vals) if hr_vals else 0
    persisted_total = sum(persisted_zones.values())
    persisted_higher = (
        persisted_zones["Z2"]
        + persisted_zones["Z3"]
        + persisted_zones["Z4"]
        + persisted_zones["Z5"]
    )

    if hr_vals:
        missing_persisted = persisted_total <= 0.0
        collapsed_in_z1 = persisted_higher <= 1e-3 and peak_track_hr >= 135
        if missing_persisted or collapsed_in_z1 or has_custom_hr:
            recomputed = _recompute_hr_zones_from_track(sanitized_points, max_hr, rest_hr)
            if sum(recomputed.values()) > 0.0:
                return recomputed

    return persisted_zones


def _compute_intensity_breakdown(zones_sec: dict[str, float]) -> dict[str, Any] | None:
    total = sum(max(0.0, v) for v in zones_sec.values())
    if total <= 0.0:
        return None

    raw_buckets = [
        ("recovery", max(0.0, zones_sec.get("Z1", 0.0))),
        ("aerobic", max(0.0, zones_sec.get("Z2", 0.0))),
        ("tempo", max(0.0, zones_sec.get("Z3", 0.0))),
        ("anaerobic", max(0.0, zones_sec.get("Z4", 0.0)) + max(0.0, zones_sec.get("Z5", 0.0))),
    ]
    exact = [(name, (sec / total) * 100.0) for name, sec in raw_buckets]
    floors = {name: int(math.floor(val)) for name, val in exact}
    remainder = 100 - sum(floors.values())
    if remainder > 0:
        ranked = sorted(exact, key=lambda item: (item[1] - floors[item[0]]), reverse=True)
        for name, _ in ranked[:remainder]:
            floors[name] += 1
    elif remainder < 0:
        ranked = sorted(exact, key=lambda item: (item[1] - floors[item[0]]))
        for name, _ in ranked[: abs(remainder)]:
            if floors[name] > 0:
                floors[name] -= 1

    bucket_sec = dict(raw_buckets)
    return {
        "recovery": floors["recovery"],
        "aerobic": floors["aerobic"],
        "tempo": floors["tempo"],
        "anaerobic": floors["anaerobic"],
        "recovery_minutes": round(bucket_sec["recovery"] / 60.0, 1),
        "aerobic_minutes": round(bucket_sec["aerobic"] / 60.0, 1),
        "tempo_minutes": round(bucket_sec["tempo"] / 60.0, 1),
        "anaerobic_minutes": round(bucket_sec["anaerobic"] / 60.0, 1),
    }


def _compute_despiked_track_hr_stats(
    sanitized_points: list[dict[str, Any]],
) -> tuple[int | None, int | None]:
    """Compute despiked track (avg_hr_bpm, max_hr_bpm) matching iOS RideDetailView despike + avg <= max invariant."""
    hr_indices = [
        idx for idx, pt in enumerate(sanitized_points) if pt.get("heartRate") is not None
    ]
    if not hr_indices:
        return None, None

    despiked = _despike_heart_rate_samples(
        [(sanitized_points[idx]["ts"], float(sanitized_points[idx]["heartRate"])) for idx in hr_indices]
    )
    if not despiked:
        return None, None

    weighted_hr = 0.0
    weighted_dt = 0.0
    for j in range(1, len(hr_indices)):
        prev_idx = hr_indices[j - 1]
        curr_idx = hr_indices[j]
        prev_ts, prev_hr = despiked[j - 1]
        curr_ts, curr_hr = despiked[j]
        dt = (curr_ts - prev_ts).total_seconds()
        if dt <= 0.0 or _is_hr_pause_span(sanitized_points, prev_idx, curr_idx, dt):
            continue
        weighted_hr += ((prev_hr + curr_hr) * 0.5) * dt
        weighted_dt += dt

    if weighted_dt > 0.0:
        avg_val = weighted_hr / weighted_dt
    else:
        avg_val = sum(bpm for _, bpm in despiked) / len(despiked)
    max_val = max(bpm for _, bpm in despiked)

    avg_bpm = max(MIN_VALID_HR_BPM, min(MAX_VALID_HR_BPM, int(round(avg_val))))
    max_bpm = max(MIN_VALID_HR_BPM, min(MAX_VALID_HR_BPM, int(round(max_val))))
    if avg_bpm > max_bpm:
        max_bpm = avg_bpm
    return avg_bpm, max_bpm


def _compute_karvonen_5_zones(
    zones_sec: dict[str, float],
    max_hr: int,
    rest_hr: int,
) -> dict[str, dict[str, Any]] | None:
    """Build full 5-zone Karvonen breakdown (Z1–Z5) with exact pre-computed BPM ranges, pct & minutes."""
    total = sum(max(0.0, float(zones_sec.get(f"Z{i}", 0.0))) for i in range(1, 6))
    if total <= 0.0:
        return None

    clean_max = max_hr if (MIN_VALID_MAX_HR_BPM <= max_hr <= MAX_VALID_MAX_HR_BPM) else DEFAULT_MAX_HR
    clean_rest = rest_hr if (MIN_VALID_REST_HR <= rest_hr <= MAX_VALID_REST_HR) else FALLBACK_REST_HR
    clean_rest = _clamp_resting_hr_to_reserve_spread(clean_max, clean_rest)
    z2_lower, z3_lower, z4_lower, z5_lower = _karvonen_zone_boundaries(clean_max, clean_rest)

    zone_keys = ("Z1", "Z2", "Z3", "Z4", "Z5")
    raw_secs = {k: max(0.0, float(zones_sec.get(k, 0.0))) for k in zone_keys}
    exact = [(k, (raw_secs[k] / total) * 100.0) for k in zone_keys]
    floors = {k: int(math.floor(val)) for k, val in exact}
    remainder = 100 - sum(floors.values())
    if remainder > 0:
        ranked = sorted(exact, key=lambda item: (item[1] - floors[item[0]]), reverse=True)
        for k, _ in ranked[:remainder]:
            floors[k] += 1
    elif remainder < 0:
        ranked = sorted(exact, key=lambda item: (item[1] - floors[item[0]]))
        for k, _ in ranked[: abs(remainder)]:
            if floors[k] > 0:
                floors[k] -= 1

    bounds_spec = {
        "Z1": ("恢复区", clean_rest, max(clean_rest, z2_lower - 1)),
        "Z2": ("有氧区", z2_lower, max(z2_lower, z3_lower - 1)),
        "Z3": ("节奏区", z3_lower, max(z3_lower, z4_lower - 1)),
        "Z4": ("阈值区", z4_lower, max(z4_lower, z5_lower - 1)),
        "Z5": ("无氧区", z5_lower, max(clean_max, z5_lower)),
    }

    return {
        k: {
            "label": bounds_spec[k][0],
            "min_bpm": bounds_spec[k][1],
            "max_bpm": bounds_spec[k][2],
            "pct": floors[k],
            "minutes": round(raw_secs[k] / 60.0, 1),
        }
        for k in zone_keys
    }


def _classify_terrain_type(
    elev_gain_m: float,
    elev_gain_per_km: float | None,
) -> str | None:
    """Classify ride terrain using both absolute elevation gain and gain density.

    Guarantees meaningful climbs (e.g. >= 80 m or 150 m) are NEVER mislabeled as flat.
    """
    if elev_gain_per_km is None or not math.isfinite(elev_gain_m) or not math.isfinite(elev_gain_per_km):
        return None
    if elev_gain_m >= 400.0 or (elev_gain_per_km >= 12.0 and elev_gain_m >= 60.0):
        return "爬坡路线"
    if elev_gain_m >= 120.0 or (elev_gain_per_km >= 5.0 and elev_gain_m >= 50.0):
        return "起伏爬坡"
    if elev_gain_m >= 50.0 or elev_gain_per_km >= 3.0:
        return "微起伏"
    return "平路"


def _compute_visual_payload(
    *,
    distance_km: float,
    moving_time_s: float,
    avg_moving_speed_kmh: float,
    elev_gain_m: float,
    pause_ratio_pct: float,
    avg_hr_bpm: int | None,
    intensity_breakdown: dict[str, Any] | None,
    half_splits: dict[str, Any] | None,
    history_baseline: dict[str, Any],
    max_hr: int,
    rest_hr: int,
    power_to_weight_w_per_kg: float | None = None,
    cadence_payload: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], str, str]:
    """确定性计算 v4 视觉数据（quick_stats / baseline_deltas / pace_comparison / intensity_breakdown / cadence_visual）与负荷等级、语义色。"""
    moving_time_min = moving_time_s / 60.0

    # 1. 负荷评估（4 档：轻松 blue / 适中 green / 偏高 orange / 高强度 red）
    if avg_hr_bpm is not None or intensity_breakdown is not None:
        hrr_span = float(max(1, max_hr - rest_hr))
        avg_hrr = ((avg_hr_bpm - rest_hr) / hrr_span) if avg_hr_bpm is not None else 0.0
        aerobic_pct = int(intensity_breakdown["aerobic"]) if intensity_breakdown else 0
        tempo_pct = int(intensity_breakdown["tempo"]) if intensity_breakdown else 0
        anaerobic_pct = int(intensity_breakdown["anaerobic"]) if intensity_breakdown else 0
        mid_high_pct = tempo_pct + anaerobic_pct

        if (
            anaerobic_pct >= 20
            or avg_hrr >= 0.78
            or (mid_high_pct >= 55 and moving_time_min >= 40.0)
        ):
            load_label, load_tone = "高强度", "red"
        elif (
            anaerobic_pct >= 8
            or mid_high_pct >= 30
            or avg_hrr >= 0.68
            or (moving_time_min >= 120.0 and avg_hrr >= 0.55)
            or elev_gain_m >= 850.0
        ):
            load_label, load_tone = "偏高", "orange"
        elif (
            mid_high_pct >= 10
            or (aerobic_pct + mid_high_pct) >= 35
            or avg_hrr >= 0.54
            or (moving_time_min >= 60.0 and avg_moving_speed_kmh >= 20.0)
        ):
            load_label, load_tone = "适中", "green"
        else:
            load_label, load_tone = "轻松", "blue"
    else:
        if (
            elev_gain_m >= 1000.0
            or distance_km >= 80.0
            or (avg_moving_speed_kmh >= 30.0 and moving_time_min >= 45.0)
        ):
            load_label, load_tone = "高强度", "red"
        elif (
            elev_gain_m >= 500.0
            or distance_km >= 45.0
            or (avg_moving_speed_kmh >= 26.0 and moving_time_min >= 40.0)
        ):
            load_label, load_tone = "偏高", "orange"
        elif (
            distance_km >= 18.0
            or moving_time_min >= 45.0
            or avg_moving_speed_kmh >= 20.0
        ):
            load_label, load_tone = "适中", "green"
        else:
            load_label, load_tone = "轻松", "blue"

    # 2. 前后半程配速与心率对比
    pace_comparison: dict[str, Any] | None = None
    pace_label_from_splits: str | None = None
    if half_splits is not None:
        first_kmh = round(float(half_splits["first_half"]["avg_speed_kmh"]), 1)
        second_kmh = round(float(half_splits["second_half"]["avg_speed_kmh"]), 1)
        diff_pct = half_splits.get("speed_diff_pct")
        if diff_pct is not None and diff_pct > 2.0:
            pace_label_from_splits = "后程更快"
        elif diff_pct is not None and diff_pct < -2.0:
            pace_label_from_splits = "后程放缓"
        else:
            pace_label_from_splits = "配速均匀"
        pace_comparison = {
            "first_half_kmh": first_kmh,
            "second_half_kmh": second_kmh,
            "label": pace_label_from_splits,
            "first_half_hr_bpm": half_splits["first_half"].get("avg_hr_bpm"),
            "second_half_hr_bpm": half_splits["second_half"].get("avg_hr_bpm"),
            "speed_diff_pct": diff_pct,
        }

    # 3. 节奏标签（后程更快 / 配速均匀 / 后程放缓 / 启停较多）
    if pause_ratio_pct >= 25.0:
        rhythm_label, rhythm_tone = "启停较多", "orange"
    elif pace_label_from_splits == "后程更快":
        rhythm_label, rhythm_tone = "后程更快", "green"
    elif pace_label_from_splits == "后程放缓":
        rhythm_label, rhythm_tone = "后程放缓", "orange"
    elif pace_label_from_splits == "配速均匀":
        rhythm_label, rhythm_tone = "配速均匀", "blue"
    elif pause_ratio_pct >= 15.0:
        rhythm_label, rhythm_tone = "启停较多", "orange"
    else:
        rhythm_label, rhythm_tone = "配速均匀", "blue"

    # 4. 近 30 天确定性对比数组 baseline_deltas（仅 has_sufficient_baseline == True 时返回 2~3 条）
    baseline_deltas: list[dict[str, Any]] = []
    if history_baseline.get("has_sufficient_baseline"):
        vs_dist = history_baseline.get("vs_30d_distance_pct")
        if vs_dist is not None and math.isfinite(float(vs_dist)):
            delta_pct = round(float(vs_dist), 1)
            rounded_pct = int(round(delta_pct))
            sign = "+" if rounded_pct > 0 else ""
            direction = "positive" if delta_pct > 1.0 else ("negative" if delta_pct < -1.0 else "neutral")
            tone = "green" if direction == "positive" else ("blue" if direction == "negative" else "neutral")
            baseline_deltas.append(
                {
                    "label": "距离",
                    "value_text": f"{sign}{rounded_pct}%",
                    "delta_pct": delta_pct,
                    "direction": direction,
                    "tone": tone,
                }
            )

        vs_speed = history_baseline.get("vs_30d_speed_pct")
        avg_speed_30d = history_baseline.get("avg_speed_30d_kmh")
        if (
            vs_speed is not None
            and math.isfinite(float(vs_speed))
            and avg_speed_30d is not None
            and avg_moving_speed_kmh > 0
        ):
            delta_pct = round(float(vs_speed), 1)
            diff_kmh = round(avg_moving_speed_kmh - float(avg_speed_30d), 1)
            sign = "+" if diff_kmh > 0 else ""
            direction = "positive" if delta_pct > 1.0 else ("negative" if delta_pct < -1.0 else "neutral")
            tone = "green" if direction == "positive" else ("blue" if direction == "negative" else "neutral")
            baseline_deltas.append(
                {
                    "label": "均速",
                    "value_text": f"{sign}{diff_kmh:.1f} km/h",
                    "delta_pct": delta_pct,
                    "direction": direction,
                    "tone": tone,
                }
            )

        vs_hr = history_baseline.get("vs_30d_hr_pct")
        avg_hr_30d = history_baseline.get("avg_hr_30d_bpm")
        if (
            vs_hr is not None
            and math.isfinite(float(vs_hr))
            and avg_hr_30d is not None
            and avg_hr_bpm is not None
        ):
            delta_pct = round(float(vs_hr), 1)
            diff_bpm = int(round(avg_hr_bpm - float(avg_hr_30d)))
            sign = "+" if diff_bpm > 0 else ""
            direction = "positive" if delta_pct > 1.0 else ("negative" if delta_pct < -1.0 else "neutral")
            tone = "orange" if delta_pct >= 5.0 else ("blue" if delta_pct <= -5.0 else "neutral")
            baseline_deltas.append(
                {
                    "label": "心率",
                    "value_text": f"{sign}{diff_bpm} bpm",
                    "delta_pct": delta_pct,
                    "direction": direction,
                    "tone": tone,
                }
            )

    # 5. 踏频可视化载荷（条件字段：有踏频时返回，否则 None）
    cadence_visual: dict[str, Any] | None = None
    if isinstance(cadence_payload, dict) and cadence_payload.get("has_cadence"):
        zones = cadence_payload.get("cadence_zones_pct") or {}
        cadence_visual = {
            "avg_rpm": cadence_payload.get("avg_cadence_rpm"),
            "max_rpm": cadence_payload.get("max_cadence_rpm"),
            "coasting_pct": cadence_payload.get("coasting_zero_cadence_pct"),
            "low_heavy_pct": zones.get("low_heavy_lt70"),
            "efficient_pct": zones.get("efficient_70_95"),
            "high_pct": zones.get("high_gt95"),
        }

    # 6. 顶栏 3 枚速览 quick_stats（负荷定级 + 较30天变化或节奏 + 均踏频/功重比/停顿占比）
    slot_2_label = "节奏"
    slot_2_value = rhythm_label
    slot_2_tone = rhythm_tone
    if history_baseline.get("has_sufficient_baseline"):
        compare_candidates: list[tuple[str, float]] = []
        for label_name, key in (
            ("较30天均速", "vs_30d_speed_pct"),
            ("较30天距离", "vs_30d_distance_pct"),
        ):
            val = history_baseline.get(key)
            if val is not None and math.isfinite(float(val)):
                compare_candidates.append((label_name, float(val)))
        if compare_candidates:
            top_label, top_pct = max(compare_candidates, key=lambda item: abs(item[1]))
            rounded_pct = int(round(top_pct))
            sign = "+" if rounded_pct > 0 else ""
            slot_2_label = top_label
            slot_2_value = f"{sign}{rounded_pct}%"
            slot_2_tone = "green" if rounded_pct >= 0 else "blue"

    if cadence_visual is not None and cadence_visual.get("avg_rpm") is not None:
        avg_rpm = int(cadence_visual["avg_rpm"])
        slot_3_label = "均踏频"
        slot_3_value = f"{avg_rpm} RPM"
        slot_3_tone = "orange" if avg_rpm < 70 else ("green" if avg_rpm <= 95 else "blue")
    elif power_to_weight_w_per_kg is not None:
        slot_3_label = "功重比"
        slot_3_value = f"{power_to_weight_w_per_kg:.2f} W/kg"
        slot_3_tone = "orange" if power_to_weight_w_per_kg >= 2.8 else ("green" if power_to_weight_w_per_kg >= 1.8 else "blue")
    else:
        slot_3_label = "停顿占比"
        slot_3_value = f"{int(round(pause_ratio_pct))}%"
        slot_3_tone = "orange" if pause_ratio_pct >= 25.0 else "blue"

    visual = {
        "intensity_breakdown": intensity_breakdown,
        "pace_comparison": pace_comparison,
        "quick_stats": [
            {"label": "负荷", "value": load_label, "tone": load_tone},
            {"label": slot_2_label, "value": slot_2_value, "tone": slot_2_tone},
            {"label": slot_3_label, "value": slot_3_value, "tone": slot_3_tone},
        ],
        "baseline_deltas": baseline_deltas,
        "cadence_visual": cadence_visual,
        "weather_wind": None,
    }
    return visual, load_label, load_tone


def _sanitize_post_workout_recovery(
    recovery_drop_1m: int | None = None,
    recovery_start_hr: int | None = None,
    recovery_end_hr: int | None = None,
) -> dict[str, Any] | None:
    clean_drop: int | None = None
    if (
        recovery_drop_1m is not None
        and -MAX_VALID_RECOVERY_DROP_BPM <= recovery_drop_1m <= MAX_VALID_RECOVERY_DROP_BPM
    ):
        clean_drop = int(recovery_drop_1m)

    clean_start: int | None = None
    if recovery_start_hr is not None and MIN_VALID_HR_BPM <= recovery_start_hr <= MAX_VALID_HR_BPM:
        clean_start = int(recovery_start_hr)

    clean_end: int | None = None
    if recovery_end_hr is not None and MIN_VALID_HR_BPM <= recovery_end_hr <= MAX_VALID_HR_BPM:
        clean_end = int(recovery_end_hr)

    if clean_drop is None and clean_start is None and clean_end is None:
        return None

    recovery_status: str | None = None
    if clean_drop is not None:
        if clean_drop < 0:
            recovery_status = "1分钟心率反升"
        elif clean_drop < 12:
            recovery_status = "恢复偏慢"
        elif clean_drop <= 24:
            recovery_status = "恢复正常"
        else:
            recovery_status = "恢复较快"

    return {
        "has_recovery_data": True,
        "has_one_minute_drop": clean_drop is not None,
        "has_recovery_curve": (clean_start is not None and clean_end is not None),
        "drop_1m_bpm": clean_drop,
        "start_hr_bpm": clean_start,
        "end_hr_bpm": clean_end,
        "recovery_status": recovery_status,
    }


DI2_CASSETTE_PRESETS_BY_ID: dict[str, tuple[int, ...]] = {
    "shimano12s11to34": (34, 30, 27, 24, 21, 19, 17, 15, 14, 13, 12, 11),
    "shimano12s11to30": (30, 27, 24, 21, 19, 17, 16, 15, 14, 13, 12, 11),
    "shimano12s11to36": (36, 32, 28, 24, 21, 19, 17, 15, 14, 13, 12, 11),
}
SHIMANO_12S_CASSETTE_PRESETS: tuple[tuple[int, ...], ...] = tuple(DI2_CASSETTE_PRESETS_BY_ID.values())


HEAVY_GEAR_LOW_CADENCE_THRESHOLDS_BY_BIKE_TYPE: dict[str, tuple[float, float]] = {
    "road": (2.8, 2.1),
    "gravel": (2.4, 1.7),
    "mountain": (2.0, 1.3),
    "commuter": (2.5, 1.8),
}


def _infer_cassette_cogs(
    points: list[dict[str, Any]],
    *,
    preferred_cogs: tuple[int, ...] | None = None,
) -> tuple[int, ...] | None:
    observed_pairs: list[tuple[int, int]] = []
    for pt in points:
        r_idx = pt.get("rearGearIndex")
        r_teeth = pt.get("rearGearTeeth")
        if isinstance(r_idx, int) and 1 <= r_idx <= 13 and isinstance(r_teeth, int) and r_teeth > 0:
            observed_pairs.append((r_idx, r_teeth))
    if not observed_pairs:
        return preferred_cogs
    if preferred_cogs is not None and all(
        1 <= idx <= len(preferred_cogs) and preferred_cogs[idx - 1] == teeth
        for idx, teeth in observed_pairs
    ):
        return preferred_cogs
    best_preset = max(
        SHIMANO_12S_CASSETTE_PRESETS,
        key=lambda preset: sum(
            1 for idx, teeth in observed_pairs if 1 <= idx <= len(preset) and preset[idx - 1] == teeth
        ),
    )
    best_score = sum(
        1 for idx, teeth in observed_pairs if 1 <= idx <= len(best_preset) and best_preset[idx - 1] == teeth
    )
    if best_score > 0:
        return best_preset
    return preferred_cogs


def _resolve_drivetrain_fallback_front_teeth(
    front_idx: int | None,
    drivetrain_config: dict[str, Any] | None,
) -> int | None:
    """严格按有效传动配置解析前盘齿数；无配置或双盘缺失前拨时返回 None，绝不硬猜 36T/52T。"""
    if not isinstance(drivetrain_config, dict):
        return None
    chainring = drivetrain_config.get("chainring")
    if not isinstance(chainring, dict):
        return None
    kind = chainring.get("kind")
    if kind == "single1x":
        if front_idx is not None:
            return None
        teeth = chainring.get("teeth")
        return int(teeth) if (isinstance(teeth, int) and teeth > 0) else None
    if kind == "double2x":
        small = chainring.get("smallTeeth")
        large = chainring.get("largeTeeth")
        if front_idx == 1:
            return int(small) if (isinstance(small, int) and small > 0) else None
        if front_idx == 2:
            return int(large) if (isinstance(large, int) and large > 0) else None
        return None
    return None


def _dominant_weighted_int(weighted_pairs: list[tuple[int, float]]) -> int | None:
    if not weighted_pairs:
        return None
    totals: dict[int, float] = {}
    for val, weight in weighted_pairs:
        totals[val] = totals.get(val, 0.0) + weight
    return max(totals.items(), key=lambda kv: (kv[1], kv[0]))[0]


def _compute_drivetrain_usage(
    track_points: list[dict[str, Any]],
    *,
    drivetrain_config: dict[str, Any] | None = None,
    bike_type: str | None = None,
) -> dict[str, Any] | None:
    """与 iOS RideGearAnalyticsProcessor 同口径的档位与齿比分析引擎（未知齿数时如实按档位索引统计，绝不臆造齿数）。"""
    if not track_points:
        return None
    has_any_gear = False
    for pt in track_points:
        if isinstance(pt, dict) and (
            pt.get("rearGearIndex") is not None or pt.get("rearGearTeeth") is not None
        ):
            has_any_gear = True
            break
    if not has_any_gear:
        return None

    clean_drivetrain = _sanitize_di2_drivetrain(drivetrain_config)
    preferred_cassette = _drivetrain_effective_cassette_cogs(clean_drivetrain)

    # 规范化时间、速度、坡度、踏频与 4 个档位字段（同时兼容原始 JSON dict 与内部 sanitized dict）
    normalized: list[dict[str, Any]] = []
    for idx, pt in enumerate(track_points):
        if not isinstance(pt, dict):
            continue
        ts = pt.get("ts") if isinstance(pt.get("ts"), datetime) else _parse_utc_datetime(pt.get("timestamp"))
        if ts is None:
            continue
        spd = _safe_float(pt.get("speed"))
        if spd is None:
            continue
        grade = _safe_float(pt.get("grade"))
        gear = _sanitize_gear_fields(pt)
        normalized.append(
            {
                "orig_idx": idx,
                "ts": ts,
                "speed": max(0.0, spd),
                "grade": grade if grade is not None else 0.0,
                "cadence": _sanitize_cadence_value(pt.get("cadence"), allow_zero=False),
                **gear,
            }
        )

    if not normalized:
        return None

    # 保持时间非递减有序
    is_ordered = all(
        normalized[i]["ts"] >= normalized[i - 1]["ts"]
        for i in range(1, len(normalized))
    )
    ordered = normalized if is_ordered else sorted(normalized, key=lambda item: (item["ts"], item["orig_idx"]))
    inferred_cassette = _infer_cassette_cogs(ordered, preferred_cogs=preferred_cassette)

    moving_samples: list[dict[str, Any]] = []
    n_ordered = len(ordered)

    for idx, pt in enumerate(ordered):
        if pt["speed"] < OFFLINE_MOVING_SPEED_MPS or pt["speed"] > MAX_VALID_SPEED_MPS:
            continue

        raw_rear_idx = pt["rearGearIndex"]
        raw_rear_teeth = pt["rearGearTeeth"]
        if raw_rear_idx is not None and 1 <= raw_rear_idx <= 13:
            rear_idx = raw_rear_idx
        elif raw_rear_teeth is not None and inferred_cassette is not None and raw_rear_teeth in inferred_cassette:
            rear_idx = inferred_cassette.index(raw_rear_teeth) + 1
        else:
            continue

        if raw_rear_teeth is not None and raw_rear_teeth > 0:
            rear_teeth: int | None = raw_rear_teeth
        elif inferred_cassette is not None and 1 <= rear_idx <= len(inferred_cassette):
            rear_teeth = inferred_cassette[rear_idx - 1]
        else:
            rear_teeth = None

        front_idx = pt["frontGearIndex"] if (pt["frontGearIndex"] is not None and 1 <= pt["frontGearIndex"] <= 3) else None
        raw_front_teeth = pt["frontGearTeeth"]
        if raw_front_teeth is not None and raw_front_teeth > 0:
            front_teeth: int | None = raw_front_teeth
        else:
            front_teeth = _resolve_drivetrain_fallback_front_teeth(front_idx, clean_drivetrain)

        # 与 iOS RideGearAnalyticsProcessor.resolvedPointDuration 完全对齐
        dt = 1.0
        if idx > 0:
            prev_dt = (pt["ts"] - ordered[idx - 1]["ts"]).total_seconds()
            if math.isfinite(prev_dt) and 0.0 < prev_dt <= OFFLINE_PAUSE_GAP_SECONDS:
                dt = prev_dt
            elif idx + 1 < n_ordered:
                next_dt = (ordered[idx + 1]["ts"] - pt["ts"]).total_seconds()
                if math.isfinite(next_dt) and 0.0 < next_dt <= OFFLINE_PAUSE_GAP_SECONDS:
                    dt = min(next_dt, 1.0)
        elif idx + 1 < n_ordered:
            next_dt = (ordered[idx + 1]["ts"] - pt["ts"]).total_seconds()
            if math.isfinite(next_dt) and 0.0 < next_dt <= OFFLINE_PAUSE_GAP_SECONDS:
                dt = min(next_dt, 1.0)

        if dt <= 0.0:
            continue

        ratio_val: float | None = (
            float(front_teeth) / float(rear_teeth)
            if (front_teeth is not None and front_teeth > 0 and rear_teeth is not None and rear_teeth > 0)
            else None
        )
        moving_samples.append(
            {
                "ts": pt["ts"],
                "dt": dt,
                "front_idx": front_idx,
                "rear_idx": rear_idx,
                "front_teeth": front_teeth,
                "rear_teeth": rear_teeth,
                "ratio": ratio_val,
                "speed": pt["speed"],
                "grade": pt["grade"],
                "cadence": pt["cadence"],
            }
        )

    if not moving_samples:
        return None

    total_gear_moving_seconds = sum(s["dt"] for s in moving_samples)
    if total_gear_moving_seconds <= 0.0:
        return None

    observed_front_indices = {s["front_idx"] for s in moving_samples if s["front_idx"] is not None}
    observed_front_teeth = {s["front_teeth"] for s in moving_samples if s["front_teeth"] is not None}
    is_single_chainring = (len(observed_front_indices) == 0) and (len(observed_front_teeth) <= 1)

    max_observed_rear_idx = max(s["rear_idx"] for s in moving_samples)
    base_cassette_len = len(inferred_cassette) if inferred_cassette is not None else 0
    slot_count = max(base_cassette_len, min(13, max_observed_rear_idx))

    slot_rear_teeth: dict[int, int] = (
        {i + 1: teeth for i, teeth in enumerate(inferred_cassette)}
        if inferred_cassette is not None
        else {}
    )
    rear_teeth_votes: dict[int, list[tuple[int, float]]] = {}
    for s in moving_samples:
        if s["rear_teeth"] is not None:
            rear_teeth_votes.setdefault(s["rear_idx"], []).append((int(s["rear_teeth"]), s["dt"]))
    for r_idx, votes in rear_teeth_votes.items():
        dom = _dominant_weighted_int(votes)
        if dom is not None:
            slot_rear_teeth[r_idx] = dom

    # 单拍异常跳回防抖换挡计数（与 iOS countDebouncedShifts 完全一致）
    rear_seq = [s["rear_idx"] for s in moving_samples]
    front_seq = [s["front_idx"] for s in moving_samples]
    n_samples = len(moving_samples)
    if n_samples >= 3:
        for i in range(1, n_samples - 1):
            left_gap = (moving_samples[i]["ts"] - moving_samples[i - 1]["ts"]).total_seconds()
            right_gap = (moving_samples[i + 1]["ts"] - moving_samples[i]["ts"]).total_seconds()
            if not (0.0 <= left_gap <= OFFLINE_PAUSE_GAP_SECONDS and 0.0 <= right_gap <= OFFLINE_PAUSE_GAP_SECONDS):
                continue
            if rear_seq[i - 1] == rear_seq[i + 1] and rear_seq[i] != rear_seq[i - 1]:
                rear_seq[i] = rear_seq[i - 1]
            if (
                not is_single_chainring
                and front_seq[i - 1] is not None
                and front_seq[i + 1] is not None
                and front_seq[i - 1] == front_seq[i + 1]
                and front_seq[i] != front_seq[i - 1]
            ):
                front_seq[i] = front_seq[i - 1]

    front_shifts = 0
    rear_shifts = 0
    for i in range(1, n_samples):
        if rear_seq[i] != rear_seq[i - 1]:
            rear_shifts += 1
        if (
            not is_single_chainring
            and front_seq[i] is not None
            and front_seq[i - 1] is not None
            and front_seq[i] != front_seq[i - 1]
        ):
            front_shifts += 1
    total_shifts = front_shifts + rear_shifts

    def _gear_display_label(
        front_gear_index: int | None,
        rear_gear_index: int,
        front_teeth_val: int | None,
        rear_teeth_val: int | None,
    ) -> str:
        if front_teeth_val is not None and front_teeth_val > 0 and rear_teeth_val is not None and rear_teeth_val > 0:
            return f"{front_teeth_val}×{rear_teeth_val}T"
        if front_gear_index is not None:
            return f"{front_gear_index}-{rear_gear_index}档"
        return f"{rear_gear_index}档"

    def _build_cog_stats(
        front_gear_index: int | None,
        front_teeth_val: int | None,
        acc_map: dict[int, dict[str, float]],
    ) -> list[dict[str, Any]]:
        cogs: list[dict[str, Any]] = []
        for r_idx in range(1, slot_count + 1):
            r_teeth = slot_rear_teeth.get(r_idx)
            ratio: float | None = (
                float(front_teeth_val) / float(r_teeth)
                if (front_teeth_val is not None and front_teeth_val > 0 and r_teeth is not None and r_teeth > 0)
                else None
            )
            acc = acc_map.get(r_idx)
            dur = acc["dur"] if acc else 0.0
            pct = (dur / total_gear_moving_seconds) * 100.0 if total_gear_moving_seconds > 0 else 0.0
            avg_spd = round((acc["spd_sum"] / dur) * 3.6, 1) if (acc and dur > 0.0) else None
            avg_cad = (
                int(round(acc["cad_sum"] / acc["cad_dur"]))
                if (acc and acc["cad_dur"] > 0.0)
                else None
            )
            cogs.append(
                {
                    "id": f"{front_gear_index or 0}-{r_idx}",
                    "frontGearIndex": front_gear_index,
                    "rearGearIndex": r_idx,
                    "frontTeeth": front_teeth_val,
                    "rearTeeth": r_teeth,
                    "label": _gear_display_label(front_gear_index, r_idx, front_teeth_val, r_teeth),
                    "ratio": round(ratio, 2) if ratio is not None else None,
                    "rawRatio": ratio,
                    "durationSeconds": round(dur, 1),
                    "rawDurationSeconds": dur,
                    "usagePct": round(pct, 1),
                    "avgSpeedKmh": avg_spd,
                    "avgCadenceRpm": avg_cad,
                }
            )
        return cogs

    def _accumulate(acc_map: dict[int, dict[str, float]], s: dict[str, Any]) -> None:
        entry = acc_map.get(s["rear_idx"])
        if entry is None:
            entry = {"dur": 0.0, "spd_sum": 0.0, "cad_dur": 0.0, "cad_sum": 0.0}
            acc_map[s["rear_idx"]] = entry
        entry["dur"] += s["dt"]
        entry["spd_sum"] += s["speed"] * s["dt"]
        if s["cadence"] is not None:
            entry["cad_dur"] += s["dt"]
            entry["cad_sum"] += float(s["cadence"]) * s["dt"]

    groups: list[dict[str, Any]] = []
    if is_single_chainring:
        dom_front = _dominant_weighted_int(
            [(int(s["front_teeth"]), s["dt"]) for s in moving_samples if s["front_teeth"] is not None]
        )
        acc_single: dict[int, dict[str, float]] = {}
        for s in moving_samples:
            _accumulate(acc_single, s)
        front_teeth_summary = f"{dom_front}T" if dom_front is not None else "单盘"
        groups.append(
            {
                "id": "single",
                "frontGearIndex": None,
                "frontTeeth": dom_front,
                "title": front_teeth_summary,
                "durationSeconds": round(total_gear_moving_seconds, 1),
                "usagePct": 100.0,
                "cogs": _build_cog_stats(None, dom_front, acc_single),
            }
        )
    else:
        small_votes = [
            (int(s["front_teeth"]), s["dt"])
            for s in moving_samples
            if s["front_idx"] == 1 and s["front_teeth"] is not None
        ]
        large_votes = [
            (int(s["front_teeth"]), s["dt"])
            for s in moving_samples
            if s["front_idx"] == 2 and s["front_teeth"] is not None
        ]
        raw_small = _dominant_weighted_int(small_votes)
        raw_large = _dominant_weighted_int(large_votes)
        if (raw_small is None or raw_large is None) and len(observed_front_teeth) >= 2:
            distinct_sorted = sorted(observed_front_teeth)
            raw_small = raw_small or distinct_sorted[0]
            raw_large = raw_large or distinct_sorted[-1]
        if raw_small is not None and raw_large is not None:
            small_teeth: int | None = min(raw_small, raw_large)
            large_teeth: int | None = max(raw_small, raw_large)
        else:
            small_teeth = raw_small
            large_teeth = raw_large

        small_acc: dict[int, dict[str, float]] = {}
        large_acc: dict[int, dict[str, float]] = {}
        small_dur = 0.0
        large_dur = 0.0
        for s in moving_samples:
            if s["front_idx"] == 1:
                is_small = True
            elif s["front_idx"] == 2:
                is_small = False
            elif s["front_teeth"] is not None and small_teeth is not None and large_teeth is not None:
                is_small = abs(int(s["front_teeth"]) - small_teeth) < abs(int(s["front_teeth"]) - large_teeth)
            else:
                continue
            if is_small:
                _accumulate(small_acc, s)
                small_dur += s["dt"]
            else:
                _accumulate(large_acc, s)
                large_dur += s["dt"]

        if large_teeth is not None and small_teeth is not None:
            front_teeth_summary = f"{large_teeth}-{small_teeth}T"
        else:
            front_teeth_summary = "双盘"
        groups.append(
            {
                "id": "front-2",
                "frontGearIndex": 2,
                "frontTeeth": large_teeth,
                "title": f"大盘 {large_teeth}T" if large_teeth is not None else "大盘",
                "durationSeconds": round(large_dur, 1),
                "usagePct": round((large_dur / total_gear_moving_seconds) * 100.0, 1),
                "cogs": _build_cog_stats(2, large_teeth, large_acc),
            }
        )
        groups.append(
            {
                "id": "front-1",
                "frontGearIndex": 1,
                "frontTeeth": small_teeth,
                "title": f"小盘 {small_teeth}T" if small_teeth is not None else "小盘",
                "durationSeconds": round(small_dur, 1),
                "usagePct": round((small_dur / total_gear_moving_seconds) * 100.0, 1),
                "cogs": _build_cog_stats(1, small_teeth, small_acc),
            }
        )

    all_cogs = [c for g in groups for c in g["cogs"]]
    if not all_cogs:
        return None

    most_used_cog = max(all_cogs, key=lambda c: (c["rawDurationSeconds"], c["rearGearIndex"]))
    ratio_dur_sum = sum(c["rawDurationSeconds"] for c in all_cogs if c["rawRatio"] is not None)
    weighted_avg_ratio: float | None = (
        round(
            sum(c["rawRatio"] * c["rawDurationSeconds"] for c in all_cogs if c["rawRatio"] is not None)
            / ratio_dur_sum,
            2,
        )
        if ratio_dur_sum > 0.0
        else None
    )

    known_cassette_teeth = sorted(set(slot_rear_teeth.values()))
    if len(known_cassette_teeth) >= 2:
        drivetrain_label = f"{front_teeth_summary} · {known_cassette_teeth[0]}-{known_cassette_teeth[-1]}T"
    else:
        drivetrain_label = f"{front_teeth_summary} · {slot_count}速飞轮"

    used_cogs_sorted = sorted(
        [c for c in all_cogs if c["rawDurationSeconds"] > 0.0],
        key=lambda c: (-c["rawDurationSeconds"], -c["rearGearIndex"]),
    )
    top_gears = [
        {
            "label": c["label"],
            "ratio": c["ratio"],
            "usage_pct": c["usagePct"],
            "duration_minutes": round(c["rawDurationSeconds"] / 60.0, 1),
            "avg_speed_kmh": c["avgSpeedKmh"],
            "avg_cadence_rpm": c["avgCadenceRpm"],
        }
        for c in used_cogs_sorted[:3]
    ]

    # 爬坡（grade >= 3%）vs 平路（-1.5% <= grade < 3%）平均齿比与爬坡主力档位
    climb_samples = [s for s in moving_samples if s["grade"] >= 3.0]
    climb_avg_ratio: float | None = None
    climb_most_used_gear: dict[str, Any] | None = None
    if len(climb_samples) >= 3:
        climb_dur = sum(s["dt"] for s in climb_samples)
        climb_ratio_dur = sum(s["dt"] for s in climb_samples if s["ratio"] is not None)
        if climb_ratio_dur > 0.0:
            climb_avg_ratio = round(
                sum(s["ratio"] * s["dt"] for s in climb_samples if s["ratio"] is not None) / climb_ratio_dur,
                2,
            )
        if climb_dur > 0.0:
            climb_gear_dur: dict[tuple[int | None, int, int | None, int | None], float] = {}
            for s in climb_samples:
                key = (s["front_idx"], s["rear_idx"], s["front_teeth"], s["rear_teeth"])
                climb_gear_dur[key] = climb_gear_dur.get(key, 0.0) + s["dt"]
            (c_fi, c_ri, c_ft, c_rt), c_top_dur = max(
                climb_gear_dur.items(),
                key=lambda kv: (kv[1], (kv[0][2] / kv[0][3]) if (kv[0][2] and kv[0][3]) else kv[0][1]),
            )
            climb_most_used_gear = {
                "label": _gear_display_label(c_fi, c_ri, c_ft, c_rt),
                "ratio": round(float(c_ft) / float(c_rt), 2) if (c_ft and c_rt) else None,
                "usage_pct": round((c_top_dur / climb_dur) * 100.0, 1),
            }

    flat_samples = [s for s in moving_samples if -1.5 <= s["grade"] < 3.0 and s["ratio"] is not None]
    flat_avg_ratio: float | None = None
    if len(flat_samples) >= 3:
        flat_dur = sum(s["dt"] for s in flat_samples)
        if flat_dur > 0.0:
            flat_avg_ratio = round(sum(s["ratio"] * s["dt"] for s in flat_samples) / flat_dur, 2)

    # 偏重齿比且低踏频（< 70 RPM）硬踩磨膝盖时间占比：按车型策略阈值（无齿比时按飞轮最重 3 档）判定，不再全盘写死公路车 2.8
    eff_bike = (bike_type or "road").strip().lower()
    flat_heavy_ratio, climb_heavy_ratio = HEAVY_GEAR_LOW_CADENCE_THRESHOLDS_BY_BIKE_TYPE.get(
        eff_bike,
        HEAVY_GEAR_LOW_CADENCE_THRESHOLDS_BY_BIKE_TYPE["road"],
    )
    heavy_rear_idx_cutoff = max(1, slot_count - 2)
    cadence_gear_samples = [s for s in moving_samples if s["cadence"] is not None]
    heavy_gear_low_cadence_pct: float | None = None
    if cadence_gear_samples:
        cad_gear_total_dur = sum(s["dt"] for s in cadence_gear_samples)
        if cad_gear_total_dur > 0.0:
            heavy_low_dur = 0.0
            for s in cadence_gear_samples:
                if int(s["cadence"]) >= 70:
                    continue
                if s["ratio"] is not None:
                    is_heavy = s["ratio"] >= flat_heavy_ratio or (
                        s["grade"] >= 3.0 and s["ratio"] >= climb_heavy_ratio
                    )
                else:
                    is_heavy = s["rear_idx"] >= heavy_rear_idx_cutoff
                if is_heavy:
                    heavy_low_dur += s["dt"]
            heavy_gear_low_cadence_pct = round((heavy_low_dur / cad_gear_total_dur) * 100.0, 1)

    # 剥离内部临时原始字段，供管理后台直接序列化
    clean_groups: list[dict[str, Any]] = []
    for g in groups:
        clean_cogs = [
            {k: v for k, v in c.items() if k not in ("rawRatio", "rawDurationSeconds")}
            for c in g["cogs"]
        ]
        clean_groups.append({**g, "cogs": clean_cogs})

    most_used_clean = {
        k: v for k, v in most_used_cog.items() if k not in ("rawRatio", "rawDurationSeconds")
    }

    return {
        "is_single_chainring": is_single_chainring,
        "drivetrain_label": drivetrain_label,
        "total_shifts": total_shifts,
        "front_shifts": front_shifts,
        "rear_shifts": rear_shifts,
        "total_gear_moving_seconds": round(total_gear_moving_seconds, 1),
        "most_used_gear": {
            "label": most_used_clean["label"],
            "ratio": most_used_clean["ratio"],
            "usage_pct": most_used_clean["usagePct"],
        },
        "most_used_cog_detail": most_used_clean,
        "weighted_avg_ratio": weighted_avg_ratio,
        "top_gears": top_gears,
        "climb_avg_ratio": climb_avg_ratio,
        "climb_most_used_gear": climb_most_used_gear,
        "flat_avg_ratio": flat_avg_ratio,
        "heavy_gear_low_cadence_pct": heavy_gear_low_cadence_pct,
        "groups": clean_groups,
    }


def _build_llm_drivetrain_payload(drivetrain: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(drivetrain, dict):
        return None
    payload: dict[str, Any] = {
        "is_single_chainring": bool(drivetrain["is_single_chainring"]),
        "drivetrain_label": drivetrain["drivetrain_label"],
        "total_shifts": int(drivetrain["total_shifts"]),
        "front_shifts": int(drivetrain["front_shifts"]),
        "rear_shifts": int(drivetrain["rear_shifts"]),
        "most_used_gear": drivetrain["most_used_gear"],
        "weighted_avg_ratio": drivetrain["weighted_avg_ratio"],
        "top_gears": drivetrain["top_gears"],
        "climb_avg_ratio": drivetrain.get("climb_avg_ratio"),
        "climb_most_used_gear": drivetrain.get("climb_most_used_gear"),
        "flat_avg_ratio": drivetrain.get("flat_avg_ratio"),
    }
    if drivetrain.get("heavy_gear_low_cadence_pct") is not None:
        payload["heavy_gear_low_cadence_pct"] = drivetrain["heavy_gear_low_cadence_pct"]
    return payload


def _build_admin_gear_usage(
    track_points: list[dict[str, Any]],
    *,
    drivetrain_config: dict[str, Any] | None = None,
) -> dict[str, Any] | None:
    drivetrain = _compute_drivetrain_usage(track_points, drivetrain_config=drivetrain_config)
    if drivetrain is None:
        return None
    raw_weighted_ratio = drivetrain.get("weighted_avg_ratio")
    return {
        "isSingleChainring": bool(drivetrain["is_single_chainring"]),
        "drivetrainLabel": drivetrain["drivetrain_label"],
        "totalShifts": int(drivetrain["total_shifts"]),
        "frontShifts": int(drivetrain["front_shifts"]),
        "rearShifts": int(drivetrain["rear_shifts"]),
        "totalGearMovingSeconds": float(drivetrain["total_gear_moving_seconds"]),
        "weightedAverageRatio": float(raw_weighted_ratio) if raw_weighted_ratio is not None else None,
        "mostUsedGear": drivetrain["most_used_cog_detail"],
        "groups": drivetrain["groups"],
    }


def _drivetrain_fingerprint_token(drivetrain: dict[str, Any] | None) -> str | None:
    if not isinstance(drivetrain, dict):
        return None
    detail = drivetrain.get("most_used_cog_detail")
    if not isinstance(detail, dict):
        return None
    front_teeth = detail.get("frontTeeth")
    rear_teeth = detail.get("rearTeeth")
    total_shifts = drivetrain.get("total_shifts")
    if not isinstance(front_teeth, int) or front_teeth <= 0:
        return None
    if not isinstance(rear_teeth, int) or rear_teeth <= 0:
        return None
    if not isinstance(total_shifts, int) or total_shifts < 0:
        return None
    return f"s{total_shifts}-g{front_teeth}x{rear_teeth}"


def compute_ride_analysis_features(
    conn: sqlite3.Connection,
    ride_row: sqlite3.Row | dict[str, Any],
    raw_track_points: list[dict[str, Any]],
    user_profile: dict[str, Any] | None = None,
    post_workout_recovery: dict[str, Any] | None = None,
    precomputed_drivetrain: Any = _UNSET,
) -> tuple[dict[str, Any], dict[str, Any], str]:
    """纯确定性骑行遥测特征与可视化计算器：返回 (llm_features, visual_payload, tag_tone)。"""
    profile = user_profile or {
        "max_hr": DEFAULT_MAX_HR,
        "rest_hr": DEFAULT_REST_HR,
        "bike_type": None,
        "has_custom_hr": False,
    }
    profile_max_hr = int(profile.get("max_hr") or DEFAULT_MAX_HR)
    profile_rest_hr = int(profile.get("rest_hr") or DEFAULT_REST_HR)
    profile_bike_type = profile.get("bike_type")
    has_custom_hr = bool(profile.get("has_custom_hr", False))

    sanitized_points = _sanitize_track_points(raw_track_points)
    moving_intervals = _extract_moving_intervals(sanitized_points)

    start_dt_utc = _parse_utc_datetime(ride_row["start_date"])
    local_tz = _infer_local_timezone(raw_track_points)
    if start_dt_utc is not None:
        local_dt = start_dt_utc.astimezone(local_tz)
        date_local = local_dt.strftime("%Y-%m-%d %H:%M")
        time_of_day = _time_of_day_cn(local_dt.hour)
    else:
        date_local = None
        time_of_day = None

    location_name = (
        ride_row["location_name"].strip()
        if "location_name" in ride_row.keys() and isinstance(ride_row["location_name"], str) and ride_row["location_name"].strip()
        else None
    )

    total_distance_m = max(0.0, float(ride_row["total_distance"] or 0.0))
    distance_km = round(total_distance_m / 1000.0, 2)
    moving_time_s = max(0.0, float(ride_row["moving_time"] or 0.0))
    elapsed_time_s = max(moving_time_s, float(ride_row["elapsed_time"] or 0.0))
    pause_time_s = max(0.0, elapsed_time_s - moving_time_s)
    pause_ratio_pct = round((pause_time_s / elapsed_time_s) * 100.0, 1) if elapsed_time_s > 0 else 0.0

    raw_avg_speed_mps = float(ride_row["average_moving_speed"] or 0.0)
    if raw_avg_speed_mps <= 0 and moving_time_s > 0:
        raw_avg_speed_mps = total_distance_m / moving_time_s
    avg_moving_speed_kmh = round(max(0.0, raw_avg_speed_mps) * 3.6, 2)

    fallback_max_speed_mps = float(ride_row["max_speed"] or 0.0)
    max_speed_3s_kmh = _compute_3s_peak_speed_kmh(
        sanitized_points,
        fallback_max_speed_mps,
        avg_moving_speed_mps=raw_avg_speed_mps,
    )

    elev_gain_m = round(max(0.0, float(ride_row["total_elevation_gain"] or 0.0)), 1)
    elev_loss_m = round(max(0.0, float(ride_row["total_elevation_loss"] or 0.0)), 1)
    elev_gain_per_km: float | None = None
    terrain_type: str | None = None
    if distance_km >= 0.2:
        elev_gain_per_km = round(elev_gain_m / distance_km, 1)
        terrain_type = _classify_terrain_type(elev_gain_m, elev_gain_per_km)

    raw_calories = float(ride_row["active_calories"] or 0.0)
    active_calories_kcal = int(round(raw_calories)) if raw_calories > 0 else None

    # 心肺结构：有轨迹心率时采用与 iOS RideDetailView 同源的去毛刺统计（绝不轻信未去毛刺的原始 max_heart_rate），严格保证 avg_hr <= max_hr
    track_avg_hr, track_max_hr = _compute_despiked_track_hr_stats(sanitized_points)
    persisted_avg_hr: int | None = (
        int(ride_row["average_heart_rate"])
        if ride_row["average_heart_rate"] is not None
        and MIN_VALID_HR_BPM <= int(ride_row["average_heart_rate"]) <= MAX_VALID_HR_BPM
        else None
    )
    persisted_max_hr: int | None = (
        int(ride_row["max_heart_rate"])
        if ride_row["max_heart_rate"] is not None
        and MIN_VALID_HR_BPM <= int(ride_row["max_heart_rate"]) <= MAX_VALID_HR_BPM
        else None
    )

    if track_max_hr is not None:
        avg_hr_bpm = track_avg_hr if track_avg_hr is not None else persisted_avg_hr
        max_hr_bpm = track_max_hr
        if avg_hr_bpm is not None and avg_hr_bpm > max_hr_bpm:
            avg_hr_bpm = max_hr_bpm
    else:
        avg_hr_bpm = persisted_avg_hr
        max_hr_bpm = persisted_max_hr
        if avg_hr_bpm is not None and max_hr_bpm is not None and avg_hr_bpm > max_hr_bpm:
            max_hr_bpm = avg_hr_bpm
        elif avg_hr_bpm is not None and max_hr_bpm is None:
            max_hr_bpm = avg_hr_bpm

    zone_raw = ride_row["heart_rate_zone_seconds"]
    try:
        parsed_zones = json.loads(zone_raw) if zone_raw else {}
    except json.JSONDecodeError:
        parsed_zones = {}
    persisted_zones = normalize_hr_zone_seconds(parsed_zones)
    effective_zones = _resolve_effective_hr_zones(
        persisted_zones=persisted_zones,
        sanitized_points=sanitized_points,
        max_hr=profile_max_hr,
        rest_hr=profile_rest_hr,
        has_custom_hr=has_custom_hr,
    )
    intensity_breakdown = _compute_intensity_breakdown(effective_zones)
    karvonen_5_zones = _compute_karvonen_5_zones(effective_zones, profile_max_hr, profile_rest_hr)
    has_heart_rate = (avg_hr_bpm is not None) or (max_hr_bpm is not None) or (intensity_breakdown is not None)

    # 功率与输出平稳度：时间加权（dt）30s NP + avg_power_w <= np_w <= max_power_w 不变量 + 功率来源口径
    row_keys_initial = ride_row.keys()
    despiked_track_powers: list[float] = []
    track_active_powers: list[float] = []
    track_active_dts: list[float] = []
    track_max_power_w: float | None = None
    has_meter_power = False

    if sanitized_points:
        timestamps = [pt["ts"] for pt in sanitized_points]
        raw_powers = [0.0 if pt.get("cadence") == 0 else max(0.0, float(pt["power"])) for pt in sanitized_points]
        despiked_track_powers = _despike_series(
            raw_powers,
            timestamps,
            max_reasonable=MAX_VALID_POWER_WATTS,
            gap_threshold_seconds=OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
        )
        for idx, pt in enumerate(sanitized_points):
            if pt.get("cadence") == 0:
                despiked_track_powers[idx] = 0.0
            if pt.get("powerSource") == "meter" and despiked_track_powers[idx] > 0.0:
                has_meter_power = True

        for idx in range(1, len(sanitized_points)):
            prev_pt = sanitized_points[idx - 1]
            curr_pt = sanitized_points[idx]
            dt = (curr_pt["ts"] - prev_pt["ts"]).total_seconds()
            if _is_offline_pause_gap(
                prev_pt,
                curr_pt,
                dt,
                max_gap_seconds=OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS,
            ):
                continue
            p_val = despiked_track_powers[idx]
            is_active = p_val > 0.0 or float(curr_pt.get("speed") or 0.0) >= OFFLINE_MOVING_SPEED_MPS
            if is_active and dt > 0.0:
                track_active_powers.append(p_val)
                track_active_dts.append(dt)

        peak_p = _compute_3s_sustained_peak(
            despiked_track_powers,
            timestamps,
            gap_threshold_seconds=OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
            window_duration=3.0,
        )
        if peak_p > 0.0:
            track_max_power_w = peak_p

    persisted_max_power_w = (
        _safe_float(ride_row["max_power"]) if "max_power" in row_keys_initial else None
    )
    if persisted_max_power_w is not None and persisted_max_power_w <= 0:
        persisted_max_power_w = None

    avg_power_w = _safe_float(ride_row["average_power"])
    if avg_power_w is not None and avg_power_w <= 0:
        avg_power_w = None
    if avg_power_w is None and track_active_dts:
        p_sum = sum(p * dt for p, dt in zip(track_active_powers, track_active_dts))
        p_dur = sum(track_active_dts)
        if p_dur > 0 and p_sum > 0:
            avg_power_w = p_sum / p_dur
    elif avg_power_w is None and moving_intervals:
        p_sum = sum(iv["power"] * iv["dt"] for iv in moving_intervals if iv["has_power"])
        p_dur = sum(iv["dt"] for iv in moving_intervals if iv["has_power"])
        if p_dur > 0 and p_sum > 0:
            avg_power_w = p_sum / p_dur

    np_w = _safe_float(ride_row["normalized_power_watts"])
    if np_w is not None and np_w <= 0:
        np_w = None
    if np_w is None and track_active_powers:
        computed_np = _compute_normalized_power(track_active_powers, durations=track_active_dts)
        if computed_np is not None:
            np_w = computed_np
    elif np_w is None and sanitized_points:
        computed_np = _compute_normalized_power([pt["power"] for pt in sanitized_points])
        if computed_np is not None:
            np_w = computed_np

    effective_max_power_w = track_max_power_w if track_max_power_w is not None else persisted_max_power_w
    if effective_max_power_w is not None and persisted_max_power_w is not None:
        effective_max_power_w = max(effective_max_power_w, persisted_max_power_w)

    avg_power_w, np_w, effective_max_power_w = _enforce_power_invariants(
        avg_power_w,
        np_w,
        effective_max_power_w,
    )
    avg_power_w = round(avg_power_w, 1) if avg_power_w is not None else None
    np_w = round(np_w, 1) if np_w is not None else None
    max_power_w = round(effective_max_power_w, 1) if effective_max_power_w is not None else None

    if has_meter_power:
        power_source: str | None = "meter"
    elif avg_power_w is not None or np_w is not None:
        power_source = "estimated"
    else:
        power_source = None

    pace_stability_note: str | None = None
    if np_w is not None and avg_power_w is not None and avg_power_w > 0:
        ratio = np_w / avg_power_w
        if ratio <= 1.05:
            pace_stability_note = "发力非常均匀连贯"
        elif ratio <= 1.12:
            pace_stability_note = "发力整体平稳，带有轻度节奏起伏"
        else:
            pace_stability_note = "起步加减速或启停起伏较明显"

    # 前后半程配速、功率与心率漂移
    half_splits = _compute_half_splits_and_decoupling(moving_intervals)
    half_splits_summary: dict[str, Any] | None = None
    if half_splits is not None:
        hr_drift_note: str | None = None
        decoupling_pct = half_splits.get("decoupling_pct") if has_heart_rate else None
        if has_heart_rate and decoupling_pct is not None and not half_splits.get("is_short_for_decoupling"):
            if decoupling_pct < 0.0:
                hr_drift_note = "后半程速度略提但心率几乎没飘，体能留有余量"
            elif decoupling_pct < 5.0:
                hr_drift_note = "后半程心率很稳，基本没掉速"
            elif decoupling_pct <= 10.0:
                hr_drift_note = "后半程心率比前半程略微走高"
            else:
                hr_drift_note = "后半程心率爬升较明显，略感吃力"
        half_splits_summary = {
            "first_half_speed_kmh": half_splits["first_half"]["avg_speed_kmh"],
            "second_half_speed_kmh": half_splits["second_half"]["avg_speed_kmh"],
            "speed_diff_kmh": half_splits["speed_diff_kmh"],
            "speed_diff_pct": half_splits["speed_diff_pct"],
            "first_half_hr_bpm": half_splits["first_half"]["avg_hr_bpm"],
            "second_half_hr_bpm": half_splits["second_half"]["avg_hr_bpm"],
            "hr_diff_bpm": half_splits["hr_diff_bpm"],
            "first_half_avg_power_w": half_splits["first_half"]["avg_power_w"],
            "second_half_avg_power_w": half_splits["second_half"]["avg_power_w"],
            "power_diff_pct": half_splits["power_diff_pct"],
            "decoupling_pct": decoupling_pct,
            "hr_drift_note": hr_drift_note,
        }

    # 分段极值亮点（每 1 km，含各段均心率）
    km_highlights = _compute_km_split_highlights(moving_intervals)

    # 个人近 30 天与 7 天历史纵向基线（严格限定于当前用户独立 DB）
    history_baseline = _compute_historical_baseline(
        conn=conn,
        ride_row=ride_row,
        this_distance_km=distance_km,
        this_speed_kmh=avg_moving_speed_kmh,
        this_avg_hr=avg_hr_bpm,
        this_np_w=np_w,
    )

    bike_type_cn = BIKE_TYPE_CN_MAP.get(profile_bike_type) if profile_bike_type else None
    raw_profile_rider_wt = profile.get("rider_weight_kg")
    raw_profile_bike_wt = profile.get("bike_weight_kg")
    eff_rider_weight_kg = (
        float(raw_profile_rider_wt)
        if raw_profile_rider_wt is not None
        else DEFAULT_RIDER_WEIGHT_KG
    )
    eff_bike_weight_kg = (
        float(raw_profile_bike_wt)
        if raw_profile_bike_wt is not None
        else DEFAULT_BIKE_WEIGHT_KG
    )
    rider_weight_is_default = (
        raw_profile_rider_wt is None
        or abs(eff_rider_weight_kg - DEFAULT_RIDER_WEIGHT_KG) < 1e-6
    )
    bike_weight_is_default = (
        raw_profile_bike_wt is None
        or abs(eff_bike_weight_kg - DEFAULT_BIKE_WEIGHT_KG) < 1e-6
    )
    eff_total_mass_kg = float(profile.get("total_mass_kg") or round(eff_rider_weight_kg + eff_bike_weight_kg, 1))

    # 功重比、总机械功与最大心率占比
    power_to_weight_w_per_kg: float | None = (
        round(avg_power_w / eff_rider_weight_kg, 2)
        if avg_power_w is not None and avg_power_w > 0 and eff_rider_weight_kg > 0
        else None
    )
    mechanical_work_kj: float | None = (
        round((avg_power_w * moving_time_s) / 1000.0, 1)
        if avg_power_w is not None and avg_power_w > 0 and moving_time_s > 0
        else None
    )
    avg_hr_pct_of_max: float | None = (
        round((avg_hr_bpm / profile_max_hr) * 100.0, 1)
        if avg_hr_bpm is not None and profile_max_hr > 0
        else None
    )
    max_hr_pct_of_max: float | None = (
        round((max_hr_bpm / profile_max_hr) * 100.0, 1)
        if max_hr_bpm is not None and profile_max_hr > 0
        else None
    )

    # 仅在骑行包含有效踏频数据时才构造 cadence 上下文与 cadence_visual；无踏频数据时保持 None
    row_keys = ride_row.keys()
    avg_cadence_rpm = (
        _sanitize_cadence_value(ride_row["average_cadence"], allow_zero=False)
        if "average_cadence" in row_keys
        else None
    )
    max_cadence_rpm = (
        _sanitize_cadence_value(ride_row["max_cadence"], allow_zero=False)
        if "max_cadence" in row_keys
        else None
    )
    if (avg_cadence_rpm is None or max_cadence_rpm is None) and sanitized_points:
        track_avg_cad, track_max_cad = _summarize_cadence_from_points(sanitized_points)
        if avg_cadence_rpm is None:
            avg_cadence_rpm = track_avg_cad
        if max_cadence_rpm is None:
            max_cadence_rpm = track_max_cad

    cadence_payload: dict[str, Any] | None = None
    if avg_cadence_rpm is not None or max_cadence_rpm is not None:
        if avg_cadence_rpm is not None and max_cadence_rpm is not None:
            max_cadence_rpm = max(max_cadence_rpm, avg_cadence_rpm)

        cadence_payload = {
            "has_cadence": True,
            "avg_cadence_rpm": avg_cadence_rpm,
            "max_cadence_rpm": max_cadence_rpm,
        }

        # 时间加权（dt）踏频特征：有效踩踏 vs 0 RPM 滑行、爬坡/平路踏频对比、三档区间分布
        cadence_weighted_moving: list[tuple[dict[str, Any], float]] = []
        cadence_weighted_all: list[tuple[dict[str, Any], float]] = []
        n_san = len(sanitized_points)
        for idx, pt in enumerate(sanitized_points):
            ts = pt.get("ts")
            if idx == 0:
                if n_san >= 2 and isinstance(ts, datetime) and isinstance(sanitized_points[1].get("ts"), datetime):
                    first_delta = (sanitized_points[1]["ts"] - ts).total_seconds()
                    dt = first_delta if (0.0 < first_delta <= OFFLINE_PAUSE_GAP_SECONDS) else 1.0
                else:
                    dt = 1.0
            else:
                prev_ts = sanitized_points[idx - 1].get("ts")
                if isinstance(ts, datetime) and isinstance(prev_ts, datetime):
                    raw_delta = (ts - prev_ts).total_seconds()
                    dt = raw_delta if (0.0 < raw_delta <= OFFLINE_PAUSE_GAP_SECONDS) else 1.0
                else:
                    dt = 1.0
            if pt.get("cadence") is None:
                continue
            cadence_weighted_all.append((pt, dt))
            if float(pt.get("speed") or 0.0) >= OFFLINE_MOVING_SPEED_MPS:
                cadence_weighted_moving.append((pt, dt))

        cadence_weighted_pts = cadence_weighted_moving if cadence_weighted_moving else cadence_weighted_all

        coasting_pct: float | None = None
        climb_avg_cadence_rpm: int | None = None
        flat_avg_cadence_rpm: int | None = None
        low_heavy_pct: float | None = None

        if cadence_weighted_pts:
            total_cad_dt = sum(dt for _, dt in cadence_weighted_pts)
            active_weighted = [(pt, dt) for pt, dt in cadence_weighted_pts if int(pt["cadence"]) > 0]
            active_cad_dt = sum(dt for _, dt in active_weighted)
            if total_cad_dt > 0.0:
                active_pedaling_pct = round(100.0 * active_cad_dt / total_cad_dt, 1)
                coasting_pct = round(max(0.0, 100.0 - active_pedaling_pct), 1)
                cadence_payload["active_pedaling_pct"] = active_pedaling_pct
                cadence_payload["coasting_zero_cadence_pct"] = coasting_pct

            if active_weighted and active_cad_dt > 0.0:
                low_heavy_dt = sum(dt for pt, dt in active_weighted if int(pt["cadence"]) < 70)
                efficient_dt = sum(dt for pt, dt in active_weighted if 70 <= int(pt["cadence"]) <= 95)
                low_heavy_pct = round(100.0 * low_heavy_dt / active_cad_dt, 1)
                efficient_pct = round(100.0 * efficient_dt / active_cad_dt, 1)
                high_pct = round(max(0.0, 100.0 - low_heavy_pct - efficient_pct), 1)
                cadence_payload["cadence_zones_pct"] = {
                    "low_heavy_lt70": low_heavy_pct,
                    "efficient_70_95": efficient_pct,
                    "high_gt95": high_pct,
                }

                climb_weighted = [
                    (int(pt["cadence"]), dt)
                    for pt, dt in active_weighted
                    if float(pt.get("grade") or 0.0) >= 3.0
                ]
                flat_weighted = [
                    (int(pt["cadence"]), dt)
                    for pt, dt in active_weighted
                    if -1.5 <= float(pt.get("grade") or 0.0) < 3.0
                ]
                if len(climb_weighted) >= 3:
                    climb_dt = sum(dt for _, dt in climb_weighted)
                    if climb_dt > 0.0:
                        climb_avg_cadence_rpm = int(
                            round(sum(rpm * dt for rpm, dt in climb_weighted) / climb_dt)
                        )
                        cadence_payload["climb_avg_cadence_rpm"] = climb_avg_cadence_rpm
                if len(flat_weighted) >= 3:
                    flat_dt = sum(dt for _, dt in flat_weighted)
                    if flat_dt > 0.0:
                        flat_avg_cadence_rpm = int(
                            round(sum(rpm * dt for rpm, dt in flat_weighted) / flat_dt)
                        )
                        cadence_payload["flat_avg_cadence_rpm"] = flat_avg_cadence_rpm

        note_parts: list[str] = []
        if avg_cadence_rpm is not None:
            if avg_cadence_rpm < 70:
                note_parts.append("偏重齿比低踏频发力，腿部肌群与膝关节负荷相对偏大")
            elif avg_cadence_rpm <= 85:
                note_parts.append("中等稳健踏频，兼顾巡航耐力与踩踏控制")
            elif avg_cadence_rpm <= 95:
                note_parts.append("轻快高效踏频，有氧踩踏效率较好")
            else:
                note_parts.append("高转速轻齿比踩踏，输出节奏偏轻快")
        if climb_avg_cadence_rpm is not None and flat_avg_cadence_rpm is not None and flat_avg_cadence_rpm - climb_avg_cadence_rpm >= 8:
            note_parts.append(f"爬坡踏频降至 {climb_avg_cadence_rpm} RPM（低于平路 {flat_avg_cadence_rpm} RPM），上坡偏重齿比")
        if coasting_pct is not None and coasting_pct >= 25.0:
            note_parts.append(f"滑行（0 RPM）占比 {coasting_pct:.1f}% 偏高，非踩踏时间占比较大")
        elif low_heavy_pct is not None and low_heavy_pct >= 35.0 and (avg_cadence_rpm is None or avg_cadence_rpm >= 70):
            note_parts.append(f"低于 70 RPM 的重齿比踩踏占比 {low_heavy_pct:.1f}%，可适当切轻齿比护膝")

        cadence_payload["cadence_efficiency_note"] = "；".join(note_parts) if note_parts else None

    visual_payload, load_label, tag_tone = _compute_visual_payload(
        distance_km=distance_km,
        moving_time_s=moving_time_s,
        avg_moving_speed_kmh=avg_moving_speed_kmh,
        elev_gain_m=elev_gain_m,
        pause_ratio_pct=pause_ratio_pct,
        avg_hr_bpm=avg_hr_bpm,
        intensity_breakdown=intensity_breakdown,
        half_splits=half_splits,
        history_baseline=history_baseline,
        max_hr=profile_max_hr,
        rest_hr=profile_rest_hr,
        power_to_weight_w_per_kg=power_to_weight_w_per_kg,
        cadence_payload=cadence_payload,
    )

    intensity_pct_payload = (
        {
            "recovery": intensity_breakdown["recovery"],
            "aerobic": intensity_breakdown["aerobic"],
            "tempo": intensity_breakdown["tempo"],
            "anaerobic": intensity_breakdown["anaerobic"],
        }
        if intensity_breakdown is not None
        else None
    )
    intensity_minutes_payload = (
        {
            "recovery_minutes": intensity_breakdown["recovery_minutes"],
            "aerobic_minutes": intensity_breakdown["aerobic_minutes"],
            "tempo_minutes": intensity_breakdown["tempo_minutes"],
            "anaerobic_minutes": intensity_breakdown["anaerobic_minutes"],
        }
        if intensity_breakdown is not None
        else None
    )

    llm_features: dict[str, Any] = {
        "rider_profile": {
            "bike_type": profile_bike_type or "unknown",
            "bike_type_cn": bike_type_cn or "未指定车型",
            "rider_weight_kg": round(eff_rider_weight_kg, 1),
            "rider_weight_is_default": rider_weight_is_default,
            "bike_weight_kg": round(eff_bike_weight_kg, 1),
            "bike_weight_is_default": bike_weight_is_default,
            "total_mass_kg": round(eff_total_mass_kg, 1),
            "max_hr_setting": profile_max_hr,
            "rest_hr_setting": profile_rest_hr,
            "max_hr_locked": bool(profile.get("max_hr_locked", False)),
            "rest_hr_locked": bool(profile.get("rest_hr_locked", False)),
        },
        "load_level": load_label,
        "ride": {
            "title": ride_row["title"],
            "date_local": date_local,
            "time_of_day": time_of_day,
            "location": location_name,
            "distance_km": distance_km,
            "moving_time_display": _format_duration_cn(moving_time_s),
            "elapsed_time_display": _format_duration_cn(elapsed_time_s),
            "pause_time_display": _format_duration_cn(pause_time_s),
            "pause_ratio_pct": pause_ratio_pct,
            "avg_moving_speed_kmh": avg_moving_speed_kmh,
            "max_speed_3s_kmh": max_speed_3s_kmh,
            "elevation_gain_m": elev_gain_m,
            "elevation_loss_m": elev_loss_m,
            "elev_gain_per_km": elev_gain_per_km,
            "terrain_type": terrain_type,
            "active_calories_kcal": active_calories_kcal,
            "power_source": power_source,
            "avg_power_w": avg_power_w,
            "np_w": np_w,
            "max_power_w": max_power_w,
            "power_to_weight_w_per_kg": power_to_weight_w_per_kg,
            "mechanical_work_kj": mechanical_work_kj,
            "pace_stability_note": pace_stability_note,
        },
        "heart_rate": {
            "has_heart_rate": has_heart_rate,
            "avg_hr_bpm": avg_hr_bpm,
            "max_hr_bpm": max_hr_bpm,
            "avg_hr_pct_of_max": avg_hr_pct_of_max,
            "max_hr_pct_of_max": max_hr_pct_of_max,
            "zones_5": karvonen_5_zones,
            "intensity_breakdown_pct": intensity_pct_payload,
            "intensity_breakdown_minutes": intensity_minutes_payload,
        },
        "post_workout_recovery": post_workout_recovery
        or {
            "has_recovery_data": False,
            "has_one_minute_drop": False,
            "has_recovery_curve": False,
            "drop_1m_bpm": None,
            "start_hr_bpm": None,
            "end_hr_bpm": None,
            "recovery_status": None,
        },
        "half_splits": half_splits_summary,
        "km_highlights": km_highlights,
        "history_baseline": {
            "has_sufficient_baseline": history_baseline["has_sufficient_baseline"],
            "ride_count_30d": history_baseline["ride_count_30d"],
            "avg_distance_30d_km": history_baseline.get("avg_distance_30d_km"),
            "avg_speed_30d_kmh": history_baseline.get("avg_speed_30d_kmh"),
            "avg_hr_30d_bpm": history_baseline.get("avg_hr_30d_bpm"),
            "avg_np_30d_w": history_baseline.get("avg_np_30d_w"),
            "vs_30d_distance_pct": history_baseline.get("vs_30d_distance_pct"),
            "vs_30d_speed_pct": history_baseline.get("vs_30d_speed_pct"),
            "vs_30d_speed_diff_kmh": history_baseline.get("vs_30d_speed_diff_kmh"),
            "vs_30d_hr_pct": history_baseline.get("vs_30d_hr_pct"),
            "vs_30d_hr_diff_bpm": history_baseline.get("vs_30d_hr_diff_bpm"),
            "vs_30d_np_pct": history_baseline.get("vs_30d_np_pct"),
            "ride_count_7d": history_baseline["ride_count_7d"],
            "total_distance_7d_km": history_baseline["total_distance_7d_km"],
            "total_moving_time_7d_hours": history_baseline.get("total_moving_time_7d_hours"),
            "rest_days_since_last_ride": history_baseline.get("rest_days_since_last_ride"),
        },
    }

    if cadence_payload is not None:
        llm_features["cadence"] = cadence_payload

    if precomputed_drivetrain is _UNSET:
        drivetrain_usage = _compute_drivetrain_usage(
            sanitized_points,
            drivetrain_config=profile.get("di2_drivetrain"),
            bike_type=profile_bike_type,
        )
    else:
        drivetrain_usage = precomputed_drivetrain
    llm_drivetrain = _build_llm_drivetrain_payload(drivetrain_usage)
    if llm_drivetrain is not None:
        llm_features["drivetrain"] = llm_drivetrain

    return llm_features, visual_payload, tag_tone


def _sanitize_plain_chinese_text(text: Any) -> str:
    if not isinstance(text, str):
        return ""
    cleaned = _EMOJI_PATTERN.sub("", text)
    cleaned = cleaned.replace("**", "").replace("__", "").replace("`", "")
    cleaned = re.sub(r"(?m)^\s*[#>\-\*•]+\s+", "", cleaned)
    cleaned = re.sub(r"\s*(?:公里每小时|公里/小时|公里/时|公里时速)", " km/h", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    return cleaned


def _sanitize_report_tag(raw_tag: Any) -> str:
    cleaned = _sanitize_plain_chinese_text(raw_tag)
    if not cleaned:
        return ""
    # 剔除模型偶尔输出的顿号/逗号/斜杠多词拼接，仅保留首个干净短语并去除标点与空格
    first_clause = re.split(r"[、，,/|；;]+", cleaned)[0]
    compact = re.sub(r"[\s·\-—:：。！!？?\"'“”‘’()（）\[\]【】]+", "", first_clause)
    if not compact:
        compact = re.sub(r"[\s、，,/|；;·\-—:：。！!？?\"'“”‘’()（）\[\]【】]+", "", cleaned)
    return compact[:6]


_VALID_INSIGHT_TONES = {"orange", "green", "blue", "red", "neutral"}
_DEFAULT_INSIGHT_CATEGORIES = ("配速效率", "心肺恢复", "近期趋势")


def _sanitize_insight_tone(raw_tone: Any, *, allow_red: bool = True, default: str = "neutral") -> str:
    if isinstance(raw_tone, str):
        cleaned = raw_tone.strip().lower()
        if cleaned in _VALID_INSIGHT_TONES:
            if not allow_red and cleaned == "red":
                return "orange"
            return cleaned
    return default


def _insights_to_highlights(insights: list[dict[str, Any]]) -> list[str]:
    highlights: list[str] = []
    for item in insights:
        category = _sanitize_plain_chinese_text(item.get("category"))
        headline = _sanitize_plain_chinese_text(item.get("headline")).rstrip("。！？!?；;")
        detail = _sanitize_plain_chinese_text(item.get("detail"))
        if headline and detail:
            body = detail if detail.startswith(headline) else f"{headline}。{detail}"
        else:
            body = detail or headline
        text = f"{category}：{body}" if (category and body) else (body or category)
        if text:
            highlights.append(text)
    return highlights


def _coerce_metric_text(raw_val: Any) -> str:
    if raw_val is None or isinstance(raw_val, bool):
        return ""
    if isinstance(raw_val, int):
        return str(raw_val)
    if isinstance(raw_val, float):
        if not math.isfinite(raw_val):
            return ""
        return f"{raw_val:g}"
    return _sanitize_plain_chinese_text(raw_val)


def _derive_fallback_next_ride_target(advice: str) -> str:
    cleaned = _sanitize_plain_chinese_text(advice)
    if not cleaned:
        return ""
    first_sentence = re.split(r"[。！？!?；;]+", cleaned)[0].strip("，,、:： ")
    candidate = first_sentence or cleaned
    if len(candidate) > 36:
        candidate = candidate[:36].rstrip("，,、:： ")
    return candidate


def _parse_and_validate_llm_report_v4(raw_content: str) -> dict[str, Any]:
    cleaned = raw_content.strip()
    if cleaned.startswith("```"):
        cleaned = re.sub(r"^```(?:json)?\s*", "", cleaned, flags=re.IGNORECASE)
        cleaned = re.sub(r"\s*```$", "", cleaned).strip()

    if not cleaned.startswith("{"):
        start_idx = cleaned.find("{")
        end_idx = cleaned.rfind("}")
        if start_idx != -1 and end_idx != -1 and end_idx > start_idx:
            cleaned = cleaned[start_idx : end_idx + 1]

    parsed = json.loads(cleaned)
    if not isinstance(parsed, dict):
        raise ValueError("LLM output root must be a JSON object")

    tag = _sanitize_report_tag(parsed.get("tag"))
    summary = _sanitize_plain_chinese_text(parsed.get("summary"))
    advice = _sanitize_plain_chinese_text(parsed.get("advice"))

    if not tag or not summary or not advice:
        raise ValueError("LLM output missing required string fields (tag/summary/advice)")

    raw_insights = parsed.get("insights")
    if not isinstance(raw_insights, list):
        raise ValueError("LLM output missing insights list for v4")

    insights: list[dict[str, Any]] = []
    for idx, item in enumerate(raw_insights):
        if not isinstance(item, dict):
            continue
        fallback_cat = _DEFAULT_INSIGHT_CATEGORIES[min(idx, len(_DEFAULT_INSIGHT_CATEGORIES) - 1)]
        raw_cat = _sanitize_plain_chinese_text(item.get("category") or item.get("title"))
        category = re.sub(r"[\s:：。！!？?]+", "", raw_cat)[:6] or fallback_cat
        headline = _sanitize_plain_chinese_text(item.get("headline") or item.get("heading")).rstrip("。！？!?")
        detail = _sanitize_plain_chinese_text(
            item.get("detail") or item.get("content") or item.get("body") or item.get("text")
        )
        if not headline or not detail:
            continue
        raw_metric = item.get("metric") if item.get("metric") is not None else item.get("value")
        metric = _coerce_metric_text(raw_metric) or "--"
        metric_label = (
            _sanitize_plain_chinese_text(item.get("metricLabel") or item.get("metric_label"))
            or "关键指标"
        )
        tone = _sanitize_insight_tone(item.get("tone"), allow_red=True, default="neutral")
        insights.append(
            {
                "category": category,
                "headline": headline,
                "metric": metric,
                "metricLabel": metric_label,
                "detail": detail,
                "tone": tone,
            }
        )

    if len(insights) < 3:
        raise ValueError("LLM output insights list requires 3 valid structured items for v4")
    insights = insights[:3]

    raw_target = (
        parsed.get("nextRideTarget")
        or parsed.get("next_ride_target")
        or parsed.get("nextTarget")
        or parsed.get("next_target")
    )
    if isinstance(raw_target, str):
        target_text = _sanitize_plain_chinese_text(raw_target)
        next_ride_target = {
            "title": "下次骑行目标",
            "target": target_text,
            "tone": "orange",
        }
    elif isinstance(raw_target, dict):
        target_title = _sanitize_plain_chinese_text(
            raw_target.get("title") or raw_target.get("heading")
        ) or "下次骑行目标"
        target_title = re.sub(r"[\s:：。！!？?]+", "", target_title)[:8] or "下次骑行目标"
        target_text = _sanitize_plain_chinese_text(
            raw_target.get("target")
            or raw_target.get("text")
            or raw_target.get("content")
            or raw_target.get("goal")
        )
        target_tone = _sanitize_insight_tone(raw_target.get("tone"), allow_red=False, default="orange")
        next_ride_target = {
            "title": target_title,
            "target": target_text,
            "tone": target_tone,
        }
    else:
        next_ride_target = {
            "title": "下次骑行目标",
            "target": "",
            "tone": "orange",
        }

    if not next_ride_target["target"]:
        next_ride_target["target"] = _derive_fallback_next_ride_target(advice)

    highlights = _insights_to_highlights(insights)

    return {
        "tag": tag,
        "summary": summary,
        "insights": insights,
        "highlights": highlights,
        "nextRideTarget": next_ride_target,
        "advice": advice,
    }


def _parse_cached_v4_report_json(raw_json: str) -> dict[str, Any]:
    parsed = json.loads(raw_json)
    if not isinstance(parsed, dict):
        raise ValueError("Cached report JSON root must be a dict")
    validated_text = _parse_and_validate_llm_report_v4(raw_json)
    visual = parsed.get("visual")
    tag_tone = parsed.get("tagTone")
    if not isinstance(visual, dict) or not isinstance(visual.get("quick_stats"), list):
        raise ValueError("Cached v4 report missing visual payload")
    normalized_visual = {
        "intensity_breakdown": visual.get("intensity_breakdown"),
        "pace_comparison": visual.get("pace_comparison"),
        "quick_stats": visual.get("quick_stats") or [],
        "baseline_deltas": visual.get("baseline_deltas") if isinstance(visual.get("baseline_deltas"), list) else [],
        "cadence_visual": visual.get("cadence_visual"),
        "weather_wind": visual.get("weather_wind") if isinstance(visual.get("weather_wind"), dict) else None,
    }
    if not isinstance(tag_tone, str) or tag_tone not in _VALID_INSIGHT_TONES:
        tag_tone = "blue"
    return {
        **validated_text,
        "tagTone": tag_tone,
        "visual": normalized_visual,
    }


@dataclass(frozen=True)
class LLMProviderCapabilities:
    """Declarative capability & compatibility profile for OpenAI-compatible LLM providers."""

    provider_id: str
    host_suffixes: tuple[str, ...] = ()
    supports_response_format: bool = True
    supports_explicit_thinking_mode: bool = False
    default_thinking_mode_for_matching_models: str | None = None
    thinking_model_prefixes: tuple[str, ...] = ()
    thinking_model_tokens: tuple[str, ...] = ()
    retryable_error_codes: tuple[str, ...] = ()
    strip_on_400_rules: tuple[tuple[str, tuple[str, ...]], ...] = (
        ("thinking", ("thinking",)),
        ("response_format", ("response_format", "json_object")),
    )

    def matches_host(self, hostname: str) -> bool:
        if not hostname or not self.host_suffixes:
            return False
        lowered = hostname.lower()
        return any(
            lowered == suffix or lowered.endswith(f".{suffix}")
            for suffix in self.host_suffixes
        )

    def model_supports_thinking(self, model_name: str) -> bool:
        lowered = model_name.lower()
        if not self.thinking_model_prefixes:
            return False
        if not any(lowered.startswith(prefix) for prefix in self.thinking_model_prefixes):
            return False
        if not self.thinking_model_tokens:
            return True
        return any(token in lowered for token in self.thinking_model_tokens)

    def resolve_thinking_payload(self, model_name: str, requested_mode: str) -> dict[str, str] | None:
        if requested_mode == "omit":
            return None
        model_matches = self.model_supports_thinking(model_name)
        if requested_mode in {"disabled", "enabled"}:
            if self.supports_explicit_thinking_mode or model_matches:
                return {"type": requested_mode}
            return None
        if model_matches and self.default_thinking_mode_for_matching_models:
            return {"type": self.default_thinking_mode_for_matching_models}
        return None

    def is_retryable_error(self, exc: Exception) -> bool:
        if isinstance(exc, (httpx.TimeoutException, httpx.TransportError, TimeoutError, ConnectionError)):
            return True
        err_text = str(exc)
        if "HTTP 429" in err_text or re.search(r"HTTP 5\d\d", err_text) is not None:
            return True
        return any(code in err_text for code in self.retryable_error_codes)

    def strip_unsupported_params_on_400(self, body: dict[str, Any], error_text: str) -> list[str]:
        err_lower = (error_text or "").lower()
        stripped: list[str] = []
        for param_key, match_tokens in self.strip_on_400_rules:
            if param_key in body and any(tok in err_lower for tok in match_tokens):
                body.pop(param_key, None)
                stripped.append(param_key)
        return stripped


DEFAULT_LLM_PROVIDER_CAPABILITIES = LLMProviderCapabilities(
    provider_id="openai-compatible",
    supports_response_format=True,
    supports_explicit_thinking_mode=False,
)

LLM_PROVIDER_CAPABILITIES_REGISTRY: tuple[LLMProviderCapabilities, ...] = (
    LLMProviderCapabilities(
        provider_id="zhipu",
        host_suffixes=("bigmodel.cn",),
        supports_response_format=True,
        supports_explicit_thinking_mode=True,
        default_thinking_mode_for_matching_models="disabled",
        thinking_model_prefixes=("glm-",),
        thinking_model_tokens=("4.5", "4.6", "4.7", "glm-5", "z1"),
        retryable_error_codes=("1305",),
    ),
    LLMProviderCapabilities(
        provider_id="deepseek",
        host_suffixes=("deepseek.com",),
        supports_response_format=True,
        supports_explicit_thinking_mode=True,
    ),
    LLMProviderCapabilities(
        provider_id="dashscope",
        host_suffixes=("dashscope.aliyuncs.com",),
        supports_response_format=True,
        supports_explicit_thinking_mode=False,
    ),
)


def resolve_llm_provider_capabilities(
    api_base: str,
    model_name: str = "",
) -> LLMProviderCapabilities:
    try:
        hostname = (urllib.parse.urlparse(api_base).hostname or "").lower()
    except Exception:
        hostname = ""
    for capability in LLM_PROVIDER_CAPABILITIES_REGISTRY:
        if capability.matches_host(hostname):
            return capability
    if model_name:
        for capability in LLM_PROVIDER_CAPABILITIES_REGISTRY:
            if capability.model_supports_thinking(model_name):
                return capability
    return DEFAULT_LLM_PROVIDER_CAPABILITIES


def _sanitize_llm_error_text(raw_text: str, max_len: int = 300) -> str:
    cleaned = re.sub(r"(?i)bearer\s+[a-z0-9._\-]+", "Bearer [REDACTED]", raw_text or "")
    cleaned = re.sub(r"\bsk-[a-zA-Z0-9._\-]{8,}", "sk-[REDACTED]", cleaned)
    cleaned = re.sub(r"\s+", " ", cleaned).strip()
    return cleaned[:max_len]


async def _invoke_llm_once(
    client: httpx.AsyncClient,
    api_base: str,
    api_key: str,
    model_name: str,
    features_json_str: str,
    capabilities: LLMProviderCapabilities | None = None,
    thinking_payload: dict[str, str] | None = None,
    max_tokens: int | None = None,
    timeout: float | None = None,
) -> dict[str, Any]:
    """完全无状态单轮请求（仅 [system, user]，严禁跨用户或跨骑行复用对话历史）。"""
    resolved_caps = capabilities or resolve_llm_provider_capabilities(api_base, model_name)
    endpoint = f"{api_base}/chat/completions"
    user_prompt = (
        "请根据下面这次骑行遥测 JSON，严格按 v5 结构化格式返回中文分析（含 tag、summary、3 条 insights、nextRideTarget、advice；仅输出 JSON）：\n"
        f"{features_json_str}"
    )

    body: dict[str, Any] = {
        "model": model_name,
        "messages": [
            {"role": "system", "content": CYCLING_COACH_SYSTEM_PROMPT},
            {"role": "user", "content": user_prompt},
        ],
        "temperature": 0.18,
        "max_tokens": max_tokens if max_tokens is not None else get_llm_max_tokens(),
    }
    if resolved_caps.supports_response_format:
        body["response_format"] = {"type": "json_object"}
    if thinking_payload is not None:
        body["thinking"] = thinking_payload

    headers = {
        "Authorization": f"Bearer {api_key}",
        "Content-Type": "application/json",
    }

    async def _post_once() -> Any:
        if timeout is not None:
            return await client.post(endpoint, headers=headers, json=body, timeout=timeout)
        return await client.post(endpoint, headers=headers, json=body)

    response = await _post_once()
    max_strip_retries = max(1, len(resolved_caps.strip_on_400_rules))
    for _ in range(max_strip_retries):
        if response.status_code != 400:
            break
        stripped_keys = resolved_caps.strip_unsupported_params_on_400(body, response.text)
        if not stripped_keys:
            break
        logger.info(
            "Upstream LLM HTTP 400 on %s (%s); stripped unsupported parameter(s) %s and retrying",
            model_name,
            resolved_caps.provider_id,
            ",".join(stripped_keys),
        )
        response = await _post_once()

    if response.status_code != 200:
        raise RuntimeError(
            f"Upstream LLM HTTP {response.status_code} ({model_name}): {_sanitize_llm_error_text(response.text)}"
        )

    payload = response.json()
    choices = payload.get("choices")
    if not isinstance(choices, list) or not choices:
        raise ValueError(f"Upstream LLM returned empty choices ({model_name})")

    message = choices[0].get("message") or {}
    content = message.get("content")
    if not isinstance(content, str) or not content.strip():
        finish_reason = choices[0].get("finish_reason")
        reasoning_content = message.get("reasoning_content")
        has_reasoning = isinstance(reasoning_content, str) and bool(reasoning_content.strip())
        diag_bits: list[str] = []
        if finish_reason:
            diag_bits.append(f"finish_reason={finish_reason}")
        if has_reasoning:
            diag_bits.append("has_reasoning=True")
        diag_suffix = f", {', '.join(diag_bits)}" if diag_bits else ""
        raise ValueError(f"Upstream LLM returned empty message content ({model_name}{diag_suffix})")

    return _parse_and_validate_llm_report_v4(content)


async def generate_ride_analysis_with_llm(
    features: dict[str, Any],
) -> tuple[dict[str, Any], str]:
    api_key = get_llm_api_key()
    if not api_key:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Ride analysis service is not configured (missing LLM_API_KEY)",
        )

    api_base = get_llm_api_base()
    primary_model = get_llm_model()
    fallback_model = get_llm_fallback_model()
    features_json_str = json.dumps(features, ensure_ascii=False, separators=(",", ":"))

    candidate_models = [primary_model]
    if fallback_model and fallback_model != primary_model:
        candidate_models.append(fallback_model)

    last_error: Exception | None = None
    primary_timeout = get_llm_request_timeout_seconds()
    fallback_timeout = min(primary_timeout, DEFAULT_LLM_FALLBACK_TIMEOUT_SECONDS)
    max_tokens = get_llm_max_tokens()
    requested_thinking_mode = get_llm_thinking_mode()

    running_loop = asyncio.get_running_loop()
    shared_client = (
        _shared_llm_http_client
        if (
            _shared_llm_http_client is not None
            and not _shared_llm_http_client.is_closed
            and _shared_llm_http_client_loop is running_loop
            and type(_shared_llm_http_client) is httpx.AsyncClient
        )
        else None
    )

    for idx, model_name in enumerate(candidate_models):
        capabilities = resolve_llm_provider_capabilities(api_base, model_name)
        thinking_payload = capabilities.resolve_thinking_payload(model_name, requested_thinking_mode)
        model_timeout = primary_timeout if idx == 0 else fallback_timeout
        max_attempts = 2 if idx == 0 else 1

        async def _run_model_attempts(client: httpx.AsyncClient, per_req_timeout: float | None) -> dict[str, Any] | None:
            nonlocal last_error
            for attempt in range(max_attempts):
                try:
                    return await _invoke_llm_once(
                        client=client,
                        api_base=api_base,
                        api_key=api_key,
                        model_name=model_name,
                        features_json_str=features_json_str,
                        capabilities=capabilities,
                        thinking_payload=thinking_payload,
                        max_tokens=max_tokens,
                        timeout=per_req_timeout,
                    )
                except Exception as exc:
                    last_error = exc
                    err_text = _sanitize_llm_error_text(f"{type(exc).__name__}: {exc}")
                    retryable = capabilities.is_retryable_error(exc)
                    logger.warning(
                        "LLM analysis generation failed on model %s (%s, attempt %d/%d, timeout=%.1fs, retryable=%s): %s",
                        model_name,
                        capabilities.provider_id,
                        attempt + 1,
                        max_attempts,
                        model_timeout,
                        retryable,
                        err_text,
                    )
                    if retryable and attempt + 1 < max_attempts:
                        if LLM_RETRY_BACKOFF_SECONDS > 0:
                            await asyncio.sleep(LLM_RETRY_BACKOFF_SECONDS)
                        continue
                    break
            return None

        if shared_client is not None:
            report = await _run_model_attempts(shared_client, model_timeout)
        else:
            async with httpx.AsyncClient(timeout=model_timeout) as client:
                report = await _run_model_attempts(client, None)
        if report is not None:
            return report, model_name

    error_summary = (
        _sanitize_llm_error_text(f"{type(last_error).__name__}: {last_error}", max_len=180)
        if last_error
        else "UnknownError"
    )
    logger.error(
        "All configured LLM models failed (%s); returning 502 so clients will retry and never lock in fallback cache (last_error=%s)",
        ", ".join(candidate_models),
        error_summary,
    )
    raise HTTPException(
        status_code=status.HTTP_502_BAD_GATEWAY,
        detail=f"Upstream LLM analysis failed: {error_summary}",
    )


def _resolve_gear_token_cached(
    paths: UserStoragePaths,
    ride_id: str,
    profile: dict[str, Any],
) -> tuple[str | None, list[dict[str, Any]] | None, Any]:
    """LRU 缓存 (user_id, ride_id, track_st_mtime_ns, track_st_size, dt_token) -> gear_token。
    命中时跳过 gzip 解压与 json.loads；未命中时返回加载的轨迹与齿比结果供下游复用。
    """
    target = track_file_path(paths, ride_id)
    try:
        st = target.stat()
    except OSError:
        return None, [], None

    dt_token = _drivetrain_config_fingerprint_token(profile.get("di2_drivetrain")) or ""
    cache_key = (paths.user_id, ride_id, st.st_mtime_ns, st.st_size, dt_token)

    with _gear_token_cache_lock:
        if cache_key in _gear_token_cache:
            _gear_token_cache.move_to_end(cache_key)
            return _gear_token_cache[cache_key], None, _UNSET

    raw_points = _load_ride_track_points_for_analysis(paths, ride_id)
    drivetrain = _compute_drivetrain_usage(
        raw_points,
        drivetrain_config=profile.get("di2_drivetrain"),
        bike_type=profile.get("bike_type"),
    )
    gear_token = _drivetrain_fingerprint_token(drivetrain)

    with _gear_token_cache_lock:
        _gear_token_cache[cache_key] = gear_token
        _gear_token_cache.move_to_end(cache_key)
        while len(_gear_token_cache) > _GEAR_TOKEN_CACHE_MAX_SIZE:
            _gear_token_cache.popitem(last=False)

    return gear_token, raw_points, drivetrain


def _load_ride_track_points_for_analysis(
    paths: UserStoragePaths,
    ride_id: str,
) -> list[dict[str, Any]]:
    target = track_file_path(paths, ride_id)
    if not target.exists():
        return []
    try:
        raw_bytes = decompress_gzip_file_bounded(target)
        parsed = json.loads(raw_bytes.decode("utf-8"))
        return parsed if isinstance(parsed, list) else []
    except Exception:
        logger.warning("Failed to read track gzip for analysis: user=%s ride=%s", paths.user_id, ride_id)
        return []


def _get_llm_max_concurrency() -> int:
    return _env_int(
        "LLM_MAX_CONCURRENCY",
        default=DEFAULT_LLM_MAX_CONCURRENCY,
        lower=1,
        upper=8,
        require_positive=True,
    )


class _PriorityLLMSlotGate:
    """共享并发槽位但前台实时请求享有绝对优先权的异步闸门。"""

    def __init__(self, max_slots: int) -> None:
        self._max_slots = max(1, max_slots)
        self._active = 0
        self._fg_waiters: deque[asyncio.Future[None]] = deque()
        self._bg_waiters: deque[asyncio.Future[None]] = deque()

    async def acquire(self, is_foreground: bool) -> None:
        if is_foreground:
            if self._active < self._max_slots:
                self._active += 1
                return
            waiter: asyncio.Future[None] = asyncio.get_running_loop().create_future()
            self._fg_waiters.append(waiter)
        else:
            if self._active < self._max_slots and not self._fg_waiters:
                self._active += 1
                return
            waiter = asyncio.get_running_loop().create_future()
            self._bg_waiters.append(waiter)

        try:
            await waiter
        except asyncio.CancelledError:
            if waiter.done() and not waiter.cancelled():
                self.release()
            raise

    def release(self) -> None:
        while self._fg_waiters:
            waiter = self._fg_waiters.popleft()
            if not waiter.done():
                waiter.set_result(None)
                return
        while self._bg_waiters:
            waiter = self._bg_waiters.popleft()
            if not waiter.done():
                waiter.set_result(None)
                return
        self._active = max(0, self._active - 1)

    def get_status(self) -> dict[str, int]:
        return {
            "maxConcurrency": self._max_slots,
            "activeSlots": self._active,
            "foregroundWaiters": sum(1 for w in self._fg_waiters if not w.done()),
            "backgroundWaiters": sum(1 for w in self._bg_waiters if not w.done()),
        }


def _background_pregen_delay_seconds(
    end_date_iso: str,
    now_utc: datetime | None = None,
) -> float:
    """刚结束不足 210 秒（3.5 分钟）的骑行延后后台 AI 预热，等待 Apple 健康 3 分钟恢复心率落位。"""
    ref_now = now_utc or datetime.now(timezone.utc)
    try:
        end_dt = datetime.fromisoformat(end_date_iso.replace("Z", "+00:00"))
        if end_dt.tzinfo is None:
            end_dt = end_dt.replace(tzinfo=timezone.utc)
        age_seconds = (ref_now - end_dt).total_seconds()
        if age_seconds < POST_WORKOUT_RECOVERY_GRACE_SECONDS:
            return min(
                POST_WORKOUT_RECOVERY_GRACE_SECONDS,
                max(0.0, POST_WORKOUT_RECOVERY_GRACE_SECONDS - age_seconds),
            )
    except Exception:
        return 0.0
    return 0.0


def _build_analysis_context_fingerprint(
    profile: dict[str, Any] | None,
    post_workout_recovery: dict[str, Any] | None = None,
    average_cadence: int | None = None,
    max_cadence: int | None = None,
    gear_token: str | None = None,
) -> str:
    """构建与 iOS `RideAnalysisContextFingerprint` 100% 对齐的生理、车型、体重/车重、传动、踏频与电变档位上下文指纹。"""
    prof = profile or {}
    raw_max_hr = prof.get("max_hr")
    raw_rest_hr = prof.get("rest_hr")
    raw_bike_type = prof.get("bike_type")
    clean_max, clean_rest, clean_bike = _sanitize_profile_inputs(
        int(raw_max_hr) if raw_max_hr is not None else None,
        int(raw_rest_hr) if raw_rest_hr is not None else None,
        str(raw_bike_type) if raw_bike_type is not None else None,
    )
    max_hr = clean_max if clean_max is not None else DEFAULT_MAX_HR
    rest_hr = clean_rest if clean_rest is not None else DEFAULT_REST_HR
    rest_hr = _clamp_resting_hr_to_reserve_spread(max_hr, rest_hr)
    bike_type = clean_bike or "road"
    rider_wt = _sanitize_weight_value(prof.get("rider_weight_kg"), lower=30.0, upper=200.0)
    if rider_wt is None:
        rider_wt = DEFAULT_RIDER_WEIGHT_KG
    bike_wt = _sanitize_weight_value(prof.get("bike_weight_kg"), lower=3.0, upper=50.0)
    if bike_wt is None:
        bike_wt = DEFAULT_BIKE_WEIGHT_KG
    dt_token = _drivetrain_config_fingerprint_token(prof.get("di2_drivetrain"))

    sanitized_recovery = (
        _sanitize_post_workout_recovery(
            recovery_drop_1m=post_workout_recovery.get("drop_1m_bpm"),
            recovery_start_hr=post_workout_recovery.get("start_hr_bpm"),
            recovery_end_hr=post_workout_recovery.get("end_hr_bpm"),
        )
        if post_workout_recovery
        else None
    )
    if sanitized_recovery:
        drop_val = sanitized_recovery.get("drop_1m_bpm")
        start_val = sanitized_recovery.get("start_hr_bpm")
        end_val = sanitized_recovery.get("end_hr_bpm")
        drop_part = str(int(drop_val)) if drop_val is not None else "na"
        start_part = str(int(start_val)) if start_val is not None else "na"
        end_part = str(int(end_val)) if end_val is not None else "na"
        rec_token = f"d{drop_part}-s{start_part}-e{end_part}"
    else:
        rec_token = "none"

    parts = [
        f"mhr={max_hr}",
        f"rhr={rest_hr}",
        f"rec={rec_token}",
        f"bike={bike_type}",
        f"rw={rider_wt:.1f}",
        f"bw={bike_wt:.1f}",
    ]
    if dt_token:
        parts.append(f"dt={dt_token}")

    clean_avg_cad = _sanitize_cadence_value(average_cadence, allow_zero=False)
    clean_max_cad = _sanitize_cadence_value(max_cadence, allow_zero=False)
    if clean_avg_cad is not None and clean_max_cad is not None:
        clean_max_cad = max(clean_max_cad, clean_avg_cad)
    if clean_avg_cad is not None or clean_max_cad is not None:
        avg_part = str(clean_avg_cad) if clean_avg_cad is not None else "na"
        max_part = str(clean_max_cad) if clean_max_cad is not None else "na"
        parts.append(f"cad=a{avg_part}-m{max_part}")

    clean_gear = (gear_token or "").strip()
    if clean_gear and clean_gear != "none":
        parts.append(f"gear={clean_gear}")

    return "|".join(parts)


def _parse_analysis_context_fingerprint(
    raw: str | None,
) -> dict[str, Any] | None:
    if not raw:
        return None
    trimmed = raw.strip()
    if not trimmed:
        return None
    parsed: dict[str, str] = {}
    for seg in trimmed.split("|"):
        if "=" not in seg:
            continue
        k, v = seg.split("=", 1)
        parsed[k] = v
    try:
        mhr = int(parsed["mhr"])
        rhr = int(parsed["rhr"])
        rec = parsed["rec"]
        if not rec:
            return None
        if "bike" in parsed:
            bike = parsed["bike"].strip().lower()
            if bike not in VALID_BIKE_TYPES:
                return None
        else:
            bike = "road"
        rw = _sanitize_weight_value(float(parsed["rw"]), lower=30.0, upper=200.0) if "rw" in parsed else None
        bw = _sanitize_weight_value(float(parsed["bw"]), lower=3.0, upper=50.0) if "bw" in parsed else None
        dt = parsed.get("dt") or None
        cad = parsed.get("cad") or "none"
        gear = parsed.get("gear") or "none"
        return {
            "mhr": mhr,
            "rhr": rhr,
            "rec": rec,
            "bike": bike,
            "rw": rw,
            "bw": bw,
            "dt": dt,
            "cad": cad,
            "gear": gear,
        }
    except (KeyError, ValueError):
        return None


def _extract_recovery_from_fingerprint(raw: str | None) -> dict[str, Any] | None:
    """从已缓存报告的 `context_fingerprint` 还原 `post_workout_recovery` 摘要，防止后台重刷丢失恢复心率。"""
    parsed = _parse_analysis_context_fingerprint(raw)
    if not parsed:
        return None
    rec = parsed.get("rec")
    if not rec or rec == "none":
        return None
    m = re.match(r"^d(na|-?\d+)-s(na|\d+)-e(na|\d+)$", rec)
    if not m:
        return None
    drop_val = None if m.group(1) == "na" else int(m.group(1))
    start_val = None if m.group(2) == "na" else int(m.group(2))
    end_val = None if m.group(3) == "na" else int(m.group(3))
    return _sanitize_post_workout_recovery(
        recovery_drop_1m=drop_val,
        recovery_start_hr=start_val,
        recovery_end_hr=end_val,
    )


def _load_cached_recovery_from_db(conn: sqlite3.Connection, ride_id: str) -> dict[str, Any] | None:
    row = conn.execute(
        "SELECT context_fingerprint FROM ride_ai_reports WHERE ride_id = ?;",
        (ride_id,),
    ).fetchone()
    if row is None:
        return None
    return _extract_recovery_from_fingerprint(row["context_fingerprint"])


def _analysis_context_fingerprint_matches(
    cached_fingerprint: str | None,
    expected_fingerprint: str | None,
) -> bool:
    if not expected_fingerprint:
        return True
    exp = _parse_analysis_context_fingerprint(expected_fingerprint)
    if exp is None:
        return True
    exp_has_recovery = exp["rec"] != "none"
    exp_has_cadence = exp["cad"] != "none"
    exp_has_gear = exp["gear"] != "none"

    exp_rw = exp["rw"] if exp["rw"] is not None else DEFAULT_RIDER_WEIGHT_KG
    exp_bw = exp["bw"] if exp["bw"] is not None else DEFAULT_BIKE_WEIGHT_KG

    cached_trimmed = (cached_fingerprint or "").strip()
    if not cached_trimmed:
        return (
            (not exp_has_recovery)
            and (not exp_has_cadence)
            and (not exp_has_gear)
            and (exp["bike"] == "road")
            and (exp_rw == DEFAULT_RIDER_WEIGHT_KG)
            and (exp_bw == DEFAULT_BIKE_WEIGHT_KG)
        )

    cached = _parse_analysis_context_fingerprint(cached_trimmed)
    if cached is None:
        return False
    if cached["mhr"] != exp["mhr"] or cached["rhr"] != exp["rhr"] or cached["bike"] != exp["bike"]:
        return False
    cached_rw = cached["rw"] if cached["rw"] is not None else DEFAULT_RIDER_WEIGHT_KG
    cached_bw = cached["bw"] if cached["bw"] is not None else DEFAULT_BIKE_WEIGHT_KG
    if cached_rw != exp_rw:
        return False
    if cached_bw != exp_bw:
        return False
    has_gear_context = exp_has_gear or (cached["gear"] != "none")
    if has_gear_context and exp["dt"] is not None and cached["dt"] != exp["dt"]:
        return False
    if exp["cad"] != cached["cad"]:
        return False
    if exp_has_recovery and cached["rec"] != exp["rec"]:
        return False
    if exp_has_gear and cached["gear"] != exp["gear"]:
        return False
    # 请求未携带恢复心率或档位时，不降级已含更完整上下文的报告
    return True


def _resolve_cached_response_fingerprint(
    cached_fp: str,
    expected_fp: str | None,
) -> str | None:
    """Return canonical response fingerprint on cache hit without downgrading richer recovery/gear context."""
    if not cached_fp:
        return expected_fp or None
    if not expected_fp:
        return cached_fp
    cached = _parse_analysis_context_fingerprint(cached_fp)
    exp = _parse_analysis_context_fingerprint(expected_fp)
    if cached is None or exp is None:
        return cached_fp
    has_gear_context = (exp["gear"] != "none") or (cached["gear"] != "none")
    # For gearless rides cached without dt (e.g. background pregen), mirror caller's dt so iOS 3.8 local cache hits cleanly.
    if not has_gear_context and exp["dt"] and cached["dt"] != exp["dt"]:
        rw = cached["rw"] if cached["rw"] is not None else DEFAULT_RIDER_WEIGHT_KG
        bw = cached["bw"] if cached["bw"] is not None else DEFAULT_BIKE_WEIGHT_KG
        parts = [
            f"mhr={cached['mhr']}",
            f"rhr={cached['rhr']}",
            f"rec={cached['rec']}",
            f"bike={cached['bike']}",
            f"rw={rw:.1f}",
            f"bw={bw:.1f}",
            f"dt={exp['dt']}",
        ]
        if cached["cad"] != "none":
            parts.append(f"cad={cached['cad']}")
        return "|".join(parts)
    return cached_fp


def _read_cached_v2_analysis(
    conn: sqlite3.Connection,
    user_id: str,
    ride_id: str,
    ride_updated_at: str,
    expected_context_fingerprint: str | None = None,
) -> RideAnalysisReportResponse | None:
    cached_row = conn.execute(
        """
        SELECT ride_updated_at, model, report_json, generated_at, schema_version, context_fingerprint
        FROM ride_ai_reports
        WHERE ride_id = ?;
        """,
        (ride_id,),
    ).fetchone()
    if cached_row is None:
        return None
    if int(cached_row["schema_version"] or 1) != REPORT_SCHEMA_VERSION:
        return None
    if str(cached_row["model"] or "").strip() == RULE_FALLBACK_MODEL_NAME:
        return None
    if str(cached_row["ride_updated_at"]) != ride_updated_at:
        return None
    cached_fp = str(cached_row["context_fingerprint"] or "").strip()
    if not _analysis_context_fingerprint_matches(cached_fp, expected_context_fingerprint):
        return None
    try:
        parsed = _parse_cached_v4_report_json(str(cached_row["report_json"]))
        return RideAnalysisReportResponse(
            rideId=ride_id,
            userId=user_id,
            schemaVersion=REPORT_SCHEMA_VERSION,
            tag=parsed["tag"],
            tagTone=parsed["tagTone"],
            summary=parsed["summary"],
            insights=[RideAnalysisInsightModel(**item) for item in parsed["insights"]],
            highlights=parsed["highlights"],
            nextRideTarget=RideAnalysisNextTargetModel(**parsed["nextRideTarget"]),
            advice=parsed["advice"],
            visual=RideAnalysisVisualModel(**parsed["visual"]),
            rideUpdatedAt=ride_updated_at,
            generatedAt=str(cached_row["generated_at"]),
            model=str(cached_row["model"]),
            cached=True,
            contextFingerprint=_resolve_cached_response_fingerprint(cached_fp, expected_context_fingerprint),
        )
    except Exception:
        logger.warning(
            "Invalid cached v4 report JSON for user=%s ride=%s; regenerating",
            user_id,
            ride_id,
        )
        return None


# MARK: - Zero-Schema Fail-Silent Open-Meteo Wind Helper & Heading Physics

_CARDINAL_8_ZH: tuple[str, ...] = (
    "北风",
    "东北风",
    "东风",
    "东南风",
    "南风",
    "西南风",
    "西风",
    "西北风",
)


def _clear_weather_wind_caches() -> None:
    with _live_wind_cache_lock:
        _live_wind_cache.clear()
    with _historical_wind_cache_lock:
        _historical_wind_cache.clear()


def _wind_direction_cardinal_zh(wind_from_deg: float) -> str:
    if not math.isfinite(wind_from_deg):
        return "北风"
    idx = int(((wind_from_deg % 360.0) + 22.5) // 45.0) % 8
    return _CARDINAL_8_ZH[idx]


def _initial_bearing_deg(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    """Spherical forward azimuth in degrees [0, 360): 0=N, 90=E, 180=S, 270=W."""
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    dlambda = math.radians(lon2 - lon1)
    y = math.sin(dlambda) * math.cos(phi2)
    x = math.cos(phi1) * math.sin(phi2) - math.sin(phi1) * math.cos(phi2) * math.cos(dlambda)
    return (math.degrees(math.atan2(y, x)) + 360.0) % 360.0


def _quantize_weather_grid(lat: float, lon: float) -> tuple[int, int]:
    return (
        int(round(lat / WEATHER_WIND_GRID_DEGREES)),
        int(round(lon / WEATHER_WIND_GRID_DEGREES)),
    )


async def _open_meteo_get_json(
    url: str,
    params: dict[str, Any],
    *,
    timeout: float = OPEN_METEO_TIMEOUT_SECONDS,
) -> dict[str, Any] | None:
    """Mockable fail-silent HTTP GET JSON helper for Open-Meteo (<= 3.0s timeout, zero API key)."""
    eff_timeout = min(OPEN_METEO_TIMEOUT_SECONDS, max(0.2, float(timeout)))
    try:
        async with httpx.AsyncClient(timeout=eff_timeout) as client:
            response = await client.get(url, params=params)
        if response.status_code != 200:
            return None
        payload = response.json()
        return payload if isinstance(payload, dict) else None
    except Exception as exc:
        logger.debug("Open-Meteo request failed silently (%s): %s", url, type(exc).__name__)
        return None


async def _fetch_open_meteo_live_wind(
    lat: float,
    lon: float,
) -> dict[str, Any] | None:
    """Fetch current 10m wind & temperature with 0.05-deg (~5 km) 15-min bounded TTL cache.

    Never writes negative cache on transient failures.
    """
    if not (math.isfinite(lat) and math.isfinite(lon)) or abs(lat) > 90.0 or abs(lon) > 180.0:
        return None

    grid_key = _quantize_weather_grid(lat, lon)
    now_mono = time.monotonic()

    with _live_wind_cache_lock:
        cached = _live_wind_cache.get(grid_key)
        if cached is not None:
            expires_at, cached_payload = cached
            if now_mono < expires_at:
                _live_wind_cache.move_to_end(grid_key)
                return dict(cached_payload)
            _live_wind_cache.pop(grid_key, None)

    params = {
        "latitude": round(lat, 4),
        "longitude": round(lon, 4),
        "current": "temperature_2m,wind_speed_10m,wind_direction_10m",
        "wind_speed_unit": "kmh",
        "timezone": "GMT",
    }
    raw = await _open_meteo_get_json(OPEN_METEO_FORECAST_URL, params, timeout=OPEN_METEO_TIMEOUT_SECONDS)
    if not isinstance(raw, dict):
        return None
    current = raw.get("current")
    if not isinstance(current, dict):
        return None

    wind_speed = _safe_float(current.get("wind_speed_10m"))
    wind_dir = _safe_float(current.get("wind_direction_10m"))
    temp_c = _safe_float(current.get("temperature_2m"))
    if wind_speed is None or wind_speed < 0.0 or wind_dir is None:
        return None

    normalized_dir = round(wind_dir % 360.0, 1)
    result: dict[str, Any] = {
        "wind_speed_kmh": round(wind_speed, 1),
        "wind_direction_from_deg": normalized_dir,
        "cardinal_zh": _wind_direction_cardinal_zh(normalized_dir),
        "temperature_c": round(temp_c, 1) if temp_c is not None else None,
        "fetched_at": utc_now_iso(),
    }

    with _live_wind_cache_lock:
        _live_wind_cache[grid_key] = (time.monotonic() + WEATHER_WIND_CACHE_TTL_SECONDS, dict(result))
        _live_wind_cache.move_to_end(grid_key)
        while len(_live_wind_cache) > WEATHER_WIND_CACHE_MAX_SIZE:
            _live_wind_cache.popitem(last=False)

    return result


def _parse_open_meteo_hourly_utc(
    raw_ts: Any,
    *,
    utc_offset_delta: timedelta,
) -> datetime | None:
    """Parse an Open-Meteo `hourly.time` entry to timezone-aware UTC.

    - Explicit timezone suffixes (`Z` or `±HH:MM`) are converted directly to UTC.
    - Naive timestamps (`YYYY-MM-DDTHH:MM`, returned by Open-Meteo for `timezone=GMT`
      or local timezones) subtract `utc_offset_delta` so an unexpected non-zero
      `utc_offset_seconds` never introduces an 8-hour shift.
    """
    if isinstance(raw_ts, datetime):
        if raw_ts.tzinfo is not None:
            return raw_ts.astimezone(timezone.utc)
        return raw_ts.replace(tzinfo=timezone.utc) - utc_offset_delta
    if not isinstance(raw_ts, str):
        return None
    cleaned = raw_ts.strip()
    if not cleaned:
        return None
    if cleaned.endswith("Z") or cleaned.endswith("z"):
        cleaned = cleaned[:-1] + "+00:00"
    try:
        parsed = datetime.fromisoformat(cleaned)
    except ValueError:
        return None
    if parsed.tzinfo is not None:
        return parsed.astimezone(timezone.utc)
    return parsed.replace(tzinfo=timezone.utc) - utc_offset_delta


def _format_weather_wind_display_line(
    *,
    is_calm: bool,
    wind_speed_kmh: float,
    cardinal_zh: str,
    temperature_c: float | None,
    exposure_summary: str | None = None,
) -> str:
    """Format a compact, honest single-line Chinese weather/wind fact string."""
    parts: list[str] = []
    if temperature_c is not None and math.isfinite(temperature_c):
        temp_int = int(round(temperature_c))
        if temp_int == 0:
            temp_int = 0
        parts.append(f"{temp_int}°C")
    spd_int = max(0, int(round(wind_speed_kmh)))
    if is_calm:
        parts.append(f"微风 {spd_int} km/h")
    else:
        parts.append(f"{cardinal_zh} {spd_int} km/h")
        if exposure_summary:
            parts.append(exposure_summary)
    return " · ".join(parts)


def _build_weather_wind_visual_summary(weather_wind: dict[str, Any] | None) -> dict[str, Any] | None:
    """Extract backwards-compatible compact `visual.weather_wind` summary for v5 responses."""
    if not isinstance(weather_wind, dict):
        return None
    display_line = str(weather_wind.get("display_line") or "").strip()
    if not display_line:
        return None
    cardinal_raw = weather_wind.get("cardinal_zh")
    cardinal_zh = str(cardinal_raw).strip() if isinstance(cardinal_raw, str) and cardinal_raw.strip() else None
    return {
        "display_line": display_line,
        "is_calm": bool(weather_wind.get("is_calm", False)),
        "wind_speed_kmh": _safe_float(weather_wind.get("wind_speed_kmh")),
        "cardinal_zh": cardinal_zh,
        "temperature_c": _safe_float(weather_wind.get("temperature_c")),
    }


async def _fetch_open_meteo_historical_hourly_wind(
    lat: float,
    lon: float,
    start_dt_utc: datetime,
    end_dt_utc: datetime,
    *,
    now_utc: datetime | None = None,
) -> list[dict[str, Any]] | None:
    """Fetch hourly wind/temp covering [start_dt_utc, end_dt_utc] in explicit UTC/GMT (fail-silent)."""
    if not (math.isfinite(lat) and math.isfinite(lon)) or abs(lat) > 90.0 or abs(lon) > 180.0:
        return None

    start_utc = _parse_utc_datetime(start_dt_utc)
    end_utc = _parse_utc_datetime(end_dt_utc)
    ref_now = _parse_utc_datetime(now_utc) if now_utc is not None else datetime.now(timezone.utc)
    if start_utc is None or end_utc is None or ref_now is None:
        return None
    if end_utc < start_utc:
        end_utc = start_utc
    if start_utc > (ref_now + timedelta(hours=1)):
        return None

    use_forecast = (ref_now - start_utc) <= timedelta(days=OPEN_METEO_RECENT_FORECAST_CUTOFF_DAYS)
    source_kind = "forecast" if use_forecast else "archive"
    start_date_str = start_utc.strftime("%Y-%m-%d")
    archive_end_dt = min(end_utc + timedelta(hours=1), ref_now) if not use_forecast else end_utc
    end_date_str = max(end_utc, archive_end_dt).strftime("%Y-%m-%d") if not use_forecast else end_utc.strftime("%Y-%m-%d")
    grid_lat, grid_lon = _quantize_weather_grid(lat, lon)
    cache_key = (grid_lat, grid_lon, start_date_str, end_date_str, source_kind)
    now_mono = time.monotonic()

    with _historical_wind_cache_lock:
        cached = _historical_wind_cache.get(cache_key)
        if cached is not None:
            expires_at, cached_samples = cached
            if now_mono < expires_at:
                _historical_wind_cache.move_to_end(cache_key)
                return list(cached_samples)
            _historical_wind_cache.pop(cache_key, None)

    if use_forecast:
        url = OPEN_METEO_FORECAST_URL
        params: dict[str, Any] = {
            "latitude": round(lat, 4),
            "longitude": round(lon, 4),
            "past_days": 7,
            "forecast_days": 2,
            "hourly": "temperature_2m,wind_speed_10m,wind_direction_10m",
            "wind_speed_unit": "kmh",
            "timezone": "GMT",
        }
    else:
        url = OPEN_METEO_ARCHIVE_URL
        params = {
            "latitude": round(lat, 4),
            "longitude": round(lon, 4),
            "start_date": start_date_str,
            "end_date": end_date_str,
            "hourly": "temperature_2m,wind_speed_10m,wind_direction_10m",
            "wind_speed_unit": "kmh",
            "timezone": "GMT",
        }

    raw = await _open_meteo_get_json(url, params, timeout=OPEN_METEO_TIMEOUT_SECONDS)
    if not isinstance(raw, dict):
        return None
    hourly = raw.get("hourly")
    if not isinstance(hourly, dict):
        return None

    raw_offset_sec = _safe_float(raw.get("utc_offset_seconds"))
    utc_offset_delta = (
        timedelta(seconds=raw_offset_sec)
        if (raw_offset_sec is not None and abs(raw_offset_sec) <= 50_400.0)
        else timedelta(0)
    )

    times = hourly.get("time")
    speeds = hourly.get("wind_speed_10m")
    dirs = hourly.get("wind_direction_10m")
    temps = hourly.get("temperature_2m")
    if not (isinstance(times, list) and isinstance(speeds, list) and isinstance(dirs, list)):
        return None

    samples: list[dict[str, Any]] = []
    n = min(len(times), len(speeds), len(dirs))
    for i in range(n):
        ts = _parse_open_meteo_hourly_utc(times[i], utc_offset_delta=utc_offset_delta)
        spd = _safe_float(speeds[i])
        wdir = _safe_float(dirs[i])
        if ts is None or spd is None or spd < 0.0 or wdir is None:
            continue
        temp_val = _safe_float(temps[i]) if isinstance(temps, list) and i < len(temps) else None
        samples.append(
            {
                "ts": ts,
                "wind_speed_kmh": spd,
                "wind_from_deg": wdir % 360.0,
                "temperature_c": temp_val,
            }
        )

    if not samples:
        return None

    with _historical_wind_cache_lock:
        _historical_wind_cache[cache_key] = (
            time.monotonic() + HISTORICAL_WIND_CACHE_TTL_SECONDS,
            list(samples),
        )
        _historical_wind_cache.move_to_end(cache_key)
        while len(_historical_wind_cache) > HISTORICAL_WIND_CACHE_MAX_SIZE:
            _historical_wind_cache.popitem(last=False)

    return samples


def _compute_ride_weather_wind_context(
    sanitized_points: list[dict[str, Any]],
    hourly_samples: list[dict[str, Any]],
) -> dict[str, Any] | None:
    """Compute per-segment, distance-weighted wind alignment, calm gate & 4-case `display_line`.

    Meteorological `wind_from_deg` is the bearing wind blows FROM (moving toward `(wind_from_deg + 180) % 360`):
    - `cos(heading_deg - wind_from_deg) > 0.5` -> headwind (`逆风`)
    - `cos(heading_deg - wind_from_deg) < -0.5` -> tailwind (`顺风`)
    - otherwise -> crosswind (`侧风`)
    - Average wind speed `< 8.0 km/h` triggers `is_calm = True` and strips exposure claims.
    """
    if len(sanitized_points) < 2 or not hourly_samples:
        return None

    normalized_hourly: list[tuple[float, dict[str, Any]]] = []
    for sample in hourly_samples:
        ts_utc = _parse_utc_datetime(sample.get("ts"))
        spd = _safe_float(sample.get("wind_speed_kmh"))
        wfrom = _safe_float(sample.get("wind_from_deg"))
        if ts_utc is None or spd is None or spd < 0.0 or wfrom is None:
            continue
        normalized_hourly.append(
            (
                ts_utc.timestamp(),
                {
                    "ts": ts_utc,
                    "wind_speed_kmh": spd,
                    "wind_from_deg": wfrom % 360.0,
                    "temperature_c": _safe_float(sample.get("temperature_c")),
                },
            )
        )
    if not normalized_hourly:
        return None

    normalized_hourly.sort(key=lambda item: item[0])
    hourly_epochs = [item[0] for item in normalized_hourly]
    hourly_records = [item[1] for item in normalized_hourly]
    max_match_gap_sec = 5400.0  # <= 90 minutes tolerance

    def _nearest_hourly(target_epoch: float) -> dict[str, Any] | None:
        pos = bisect.bisect_left(hourly_epochs, target_epoch)
        best_idx = -1
        best_diff = max_match_gap_sec + 1.0
        for candidate in (pos - 1, pos):
            if 0 <= candidate < len(hourly_epochs):
                diff = abs(hourly_epochs[candidate] - target_epoch)
                if diff < best_diff:
                    best_diff = diff
                    best_idx = candidate
        return hourly_records[best_idx] if (best_idx >= 0 and best_diff <= max_match_gap_sec) else None

    segments: list[tuple[float, str, float, float, float | None]] = []
    for idx in range(1, len(sanitized_points)):
        prev = sanitized_points[idx - 1]
        curr = sanitized_points[idx]
        prev_ts = _parse_utc_datetime(prev.get("ts"))
        curr_ts = _parse_utc_datetime(curr.get("ts"))
        if prev_ts is None or curr_ts is None:
            continue
        dt = (curr_ts - prev_ts).total_seconds()
        if dt <= 0.0 or dt > OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS:
            continue
        ds = _haversine_meters(prev["lat"], prev["lon"], curr["lat"], curr["lon"])
        if not math.isfinite(ds) or ds < 2.0:
            continue
        seg_speed = ds / dt
        if seg_speed < OFFLINE_MOVING_SPEED_MPS or seg_speed > MAX_VALID_SPEED_MPS:
            continue

        mid_epoch = prev_ts.timestamp() + (dt * 0.5)
        w = _nearest_hourly(mid_epoch)
        if w is None:
            continue

        heading_deg = _initial_bearing_deg(prev["lat"], prev["lon"], curr["lat"], curr["lon"])
        cos_align = math.cos(math.radians(heading_deg - w["wind_from_deg"]))
        if cos_align > 0.5:
            exposure = "逆风"
        elif cos_align < -0.5:
            exposure = "顺风"
        else:
            exposure = "侧风"
        segments.append((ds, exposure, w["wind_speed_kmh"], w["wind_from_deg"], w["temperature_c"]))

    if not segments:
        return None

    total_dist = sum(s[0] for s in segments)
    if total_dist <= 0.0:
        return None

    totals_by_type = {"逆风": 0.0, "顺风": 0.0, "侧风": 0.0}
    first_half_totals = {"逆风": 0.0, "顺风": 0.0, "侧风": 0.0}
    second_half_totals = {"逆风": 0.0, "顺风": 0.0, "侧风": 0.0}
    half_target = total_dist * 0.5
    cum_dist = 0.0

    speed_weighted = 0.0
    vec_sin_sum = 0.0
    vec_cos_sum = 0.0
    unit_sin_sum = 0.0
    unit_cos_sum = 0.0
    temp_weighted = 0.0
    temp_dist = 0.0

    for ds, exposure, wspd, wfrom, temp_c in segments:
        totals_by_type[exposure] += ds
        speed_weighted += wspd * ds
        rad = math.radians(wfrom)
        sin_r = math.sin(rad)
        cos_r = math.cos(rad)
        vec_sin_sum += sin_r * ds * wspd
        vec_cos_sum += cos_r * ds * wspd
        unit_sin_sum += sin_r * ds
        unit_cos_sum += cos_r * ds
        if temp_c is not None:
            temp_weighted += temp_c * ds
            temp_dist += ds

        if cum_dist >= half_target:
            second_half_totals[exposure] += ds
        elif cum_dist + ds <= half_target:
            first_half_totals[exposure] += ds
        else:
            first_part = half_target - cum_dist
            first_half_totals[exposure] += first_part
            second_half_totals[exposure] += max(0.0, ds - first_part)
        cum_dist += ds

    avg_wind_speed = round(speed_weighted / total_dist, 1)
    if abs(vec_sin_sum) > 1e-9 or abs(vec_cos_sum) > 1e-9:
        mean_dir = (math.degrees(math.atan2(vec_sin_sum, vec_cos_sum)) + 360.0) % 360.0
    else:
        mean_dir = (math.degrees(math.atan2(unit_sin_sum, unit_cos_sum)) + 360.0) % 360.0
    mean_dir_rounded = round(mean_dir, 1)
    cardinal_zh = _wind_direction_cardinal_zh(mean_dir_rounded)
    avg_temp_c = round(temp_weighted / temp_dist, 1) if temp_dist > 0.0 else None

    if avg_wind_speed < CALM_WIND_THRESHOLD_KMH:
        display_line = _format_weather_wind_display_line(
            is_calm=True,
            wind_speed_kmh=avg_wind_speed,
            cardinal_zh=cardinal_zh,
            temperature_c=avg_temp_c,
        )
        return {
            "is_calm": True,
            "wind_speed_kmh": avg_wind_speed,
            "wind_direction_from_deg": mean_dir_rounded,
            "cardinal_zh": cardinal_zh,
            "temperature_c": avg_temp_c,
            "display_line": display_line,
        }

    # Largest-remainder integer percentages summing to 100
    exact = [(k, (totals_by_type[k] / total_dist) * 100.0) for k in ("逆风", "顺风", "侧风")]
    floors = {k: int(math.floor(val)) for k, val in exact}
    remainder = 100 - sum(floors.values())
    if remainder > 0:
        ranked = sorted(exact, key=lambda item: (item[1] - floors[item[0]]), reverse=True)
        for k, _ in ranked[:remainder]:
            floors[k] += 1

    def _dominant(bucket: dict[str, float]) -> str:
        return max(("逆风", "顺风", "侧风"), key=lambda k: bucket[k])

    first_half_total = sum(first_half_totals.values())
    second_half_total = sum(second_half_totals.values())
    first_head_pct = (first_half_totals["逆风"] / first_half_total) * 100.0 if first_half_total > 0.0 else 0.0
    first_tail_pct = (first_half_totals["顺风"] / first_half_total) * 100.0 if first_half_total > 0.0 else 0.0
    second_head_pct = (second_half_totals["逆风"] / second_half_total) * 100.0 if second_half_total > 0.0 else 0.0
    second_tail_pct = (second_half_totals["顺风"] / second_half_total) * 100.0 if second_half_total > 0.0 else 0.0

    exposure_summary: str | None = None
    dom_cutoff = WIND_DOMINANT_THRESHOLD_PCT - 1e-6
    if first_head_pct >= dom_cutoff and second_tail_pct >= dom_cutoff:
        exposure_summary = "去程逆风，返程顺风"
    elif first_tail_pct >= dom_cutoff and second_head_pct >= dom_cutoff:
        exposure_summary = "去程顺风，返程逆风"
    elif floors["逆风"] >= int(WIND_DOMINANT_THRESHOLD_PCT):
        exposure_summary = f"逆风为主 {floors['逆风']}%"
    elif floors["顺风"] >= int(WIND_DOMINANT_THRESHOLD_PCT):
        exposure_summary = f"顺风为主 {floors['顺风']}%"

    display_line = _format_weather_wind_display_line(
        is_calm=False,
        wind_speed_kmh=avg_wind_speed,
        cardinal_zh=cardinal_zh,
        temperature_c=avg_temp_c,
        exposure_summary=exposure_summary,
    )

    result: dict[str, Any] = {
        "is_calm": False,
        "wind_speed_kmh": avg_wind_speed,
        "wind_direction_from_deg": mean_dir_rounded,
        "cardinal_zh": cardinal_zh,
        "temperature_c": avg_temp_c,
        "headwind_pct": floors["逆风"],
        "tailwind_pct": floors["顺风"],
        "crosswind_pct": floors["侧风"],
        "first_half_dominant": _dominant(first_half_totals),
        "second_half_dominant": _dominant(second_half_totals),
        "display_line": display_line,
    }
    if exposure_summary is not None:
        result["exposure_summary"] = exposure_summary
    return result


async def _fetch_ride_weather_wind_for_track(
    raw_track_points: list[dict[str, Any]],
) -> dict[str, Any] | None:
    """On-demand fail-silent wind context builder for AI analysis (zero DB schema change)."""
    try:
        sanitized = _sanitize_track_points(raw_track_points)
        if len(sanitized) < 2:
            return None
        mid_pt = sanitized[len(sanitized) // 2]
        start_dt = sanitized[0]["ts"]
        end_dt = sanitized[-1]["ts"]
        hourly = await _fetch_open_meteo_historical_hourly_wind(
            lat=mid_pt["lat"],
            lon=mid_pt["lon"],
            start_dt_utc=start_dt,
            end_dt_utc=end_dt,
        )
        if not hourly:
            return None
        return _compute_ride_weather_wind_context(sanitized, hourly)
    except Exception as exc:
        logger.debug("Fail-silent ride wind context skipped: %s", type(exc).__name__)
        return None


class RideAnalysisScheduler:
    """多用户严格隔离的骑行分析调度器：
    - 全部队列、去重集合、并发锁强制使用 (user_id, ride_id) 复合键
    - 前台详情页请求绝对优先于后台预生成队列
    - 单用户后台队列最多保留最近 5 条有效骑行，跨用户轮询公平调度
    """

    def __init__(self) -> None:
        self._loop: asyncio.AbstractEventLoop | None = None
        self._slot_gate: _PriorityLLMSlotGate | None = None
        self._bg_wakeup: asyncio.Event | None = None
        self._bg_worker_task: asyncio.Task[None] | None = None
        self._bg_queue_by_user: dict[str, deque[str]] = {}
        self._bg_user_ring: deque[str] = deque()
        self._bg_queued_keys: set[tuple[str, str]] = set()
        self._bg_delayed_handles: dict[tuple[str, str], asyncio.TimerHandle] = {}
        self._inflight: dict[tuple[str, str], asyncio.Task[RideAnalysisReportResponse]] = {}
        self._bg_inflight_keys: set[tuple[str, str]] = set()
        self._running: bool = False

    def get_status_snapshot(self) -> dict[str, Any]:
        gate_status = (
            self._slot_gate.get_status()
            if self._slot_gate is not None
            else {
                "maxConcurrency": _get_llm_max_concurrency(),
                "activeSlots": 0,
                "foregroundWaiters": 0,
                "backgroundWaiters": 0,
            }
        )
        queued_by_user = {
            uid: len(q) for uid, q in self._bg_queue_by_user.items() if len(q) > 0
        }
        return {
            **gate_status,
            "inflightCount": len(self._inflight),
            "backgroundInflightCount": len(self._bg_inflight_keys),
            "queuedBackgroundCount": len(self._bg_queued_keys),
            "queuedByUser": queued_by_user,
            "llmConfigured": bool(get_llm_api_key()),
            "primaryModel": get_llm_model(),
            "fallbackModel": get_llm_fallback_model(),
        }

    def _ensure_loop_primitives(self) -> None:
        running = asyncio.get_running_loop()
        if self._loop is not running or self._slot_gate is None or self._bg_wakeup is None:
            self._loop = running
            self._slot_gate = _PriorityLLMSlotGate(_get_llm_max_concurrency())
            self._bg_wakeup = asyncio.Event()

    async def start(self, loop: asyncio.AbstractEventLoop) -> None:
        self._loop = loop
        self._running = True
        self._slot_gate = _PriorityLLMSlotGate(_get_llm_max_concurrency())
        self._bg_wakeup = asyncio.Event()
        if self._bg_worker_task is None or self._bg_worker_task.done():
            self._bg_worker_task = loop.create_task(self._background_worker_loop())

    def _register_inflight(
        self,
        key: tuple[str, str],
        task: asyncio.Task[RideAnalysisReportResponse],
    ) -> None:
        self._inflight[key] = task

        def _on_done(completed: asyncio.Task[RideAnalysisReportResponse]) -> None:
            if self._inflight.get(key) is completed:
                self._inflight.pop(key, None)
            self._bg_inflight_keys.discard(key)
            if not completed.cancelled():
                try:
                    completed.exception()
                except BaseException:
                    pass

        task.add_done_callback(_on_done)

    async def stop(self) -> None:
        self._running = False
        if self._bg_worker_task is not None and not self._bg_worker_task.done():
            self._bg_worker_task.cancel()
            try:
                await self._bg_worker_task
            except asyncio.CancelledError:
                pass
        self._bg_worker_task = None
        self._bg_queue_by_user.clear()
        self._bg_user_ring.clear()
        self._bg_queued_keys.clear()
        for handle in list(self._bg_delayed_handles.values()):
            handle.cancel()
        self._bg_delayed_handles.clear()
        remaining_tasks: list[asyncio.Task[RideAnalysisReportResponse]] = []
        for task in list(self._inflight.values()):
            if not task.done():
                task.cancel()
                remaining_tasks.append(task)
        if remaining_tasks:
            await asyncio.gather(*remaining_tasks, return_exceptions=True)
        self._bg_inflight_keys.clear()

    def _remove_from_bg_queue(self, user_id: str, ride_id: str) -> None:
        key = (user_id, ride_id)
        if key not in self._bg_queued_keys:
            return
        self._bg_queued_keys.discard(key)
        q = self._bg_queue_by_user.get(user_id)
        if q is not None:
            try:
                q.remove(ride_id)
            except ValueError:
                pass
            if not q:
                self._bg_queue_by_user.pop(user_id, None)
                try:
                    self._bg_user_ring.remove(user_id)
                except ValueError:
                    pass

    def _cancel_delayed_handle(self, user_id: str, ride_id: str) -> None:
        handle = self._bg_delayed_handles.pop((user_id, ride_id), None)
        if handle is not None:
            handle.cancel()

    def _enqueue_background_on_loop(self, user_id: str, ride_id: str) -> None:
        key = (user_id, ride_id)
        self._bg_delayed_handles.pop(key, None)
        if key in self._inflight:
            return
        q = self._bg_queue_by_user.get(user_id)
        if q is None:
            q = deque()
            self._bg_queue_by_user[user_id] = q
            self._bg_user_ring.append(user_id)
        if key in self._bg_queued_keys:
            try:
                q.remove(ride_id)
            except ValueError:
                pass
            q.append(ride_id)
        else:
            while len(q) >= MAX_BG_PREGEN_QUEUE_PER_USER:
                evicted = q.popleft()
                self._bg_queued_keys.discard((user_id, evicted))
            q.append(ride_id)
            self._bg_queued_keys.add(key)

        if self._bg_wakeup is not None:
            self._bg_wakeup.set()

    def _schedule_background_on_loop(self, user_id: str, ride_id: str, delay_seconds: float) -> None:
        key = (user_id, ride_id)
        self._cancel_delayed_handle(user_id, ride_id)
        if delay_seconds <= 0.0:
            self._enqueue_background_on_loop(user_id, ride_id)
            return
        loop = self._loop
        if loop is None or loop.is_closed():
            return
        self._bg_delayed_handles[key] = loop.call_later(
            delay_seconds,
            self._enqueue_background_on_loop,
            user_id,
            ride_id,
        )

    def _call_on_loop_threadsafe(self, fn: Any, *args: Any) -> None:
        loop = self._loop
        if loop is None or loop.is_closed():
            return
        try:
            loop.call_soon_threadsafe(fn, *args)
        except RuntimeError:
            pass

    def enqueue_background_threadsafe(
        self,
        user_id: str,
        ride_id: str,
        delay_seconds: float = 0.0,
    ) -> None:
        self._call_on_loop_threadsafe(
            self._schedule_background_on_loop,
            user_id,
            ride_id,
            max(0.0, float(delay_seconds)),
        )

    def _cancel_ride_on_loop(self, user_id: str, ride_id: str) -> None:
        self._cancel_delayed_handle(user_id, ride_id)
        self._remove_from_bg_queue(user_id, ride_id)
        key = (user_id, ride_id)
        if key in self._bg_inflight_keys:
            task = self._inflight.get(key)
            if task is not None and not task.done():
                task.cancel()

    def cancel_ride_threadsafe(self, user_id: str, ride_id: str) -> None:
        self._call_on_loop_threadsafe(self._cancel_ride_on_loop, user_id, ride_id)

    def _cancel_user_on_loop(self, user_id: str) -> None:
        for key in list(self._bg_delayed_handles.keys()):
            if key[0] == user_id:
                handle = self._bg_delayed_handles.pop(key, None)
                if handle is not None:
                    handle.cancel()
        q = self._bg_queue_by_user.pop(user_id, None)
        if q:
            for rid in q:
                self._bg_queued_keys.discard((user_id, rid))
        try:
            self._bg_user_ring.remove(user_id)
        except ValueError:
            pass
        for key in list(self._bg_inflight_keys):
            if key[0] == user_id:
                task = self._inflight.get(key)
                if task is not None and not task.done():
                    task.cancel()

    def cancel_user_threadsafe(self, user_id: str) -> None:
        self._call_on_loop_threadsafe(self._cancel_user_on_loop, user_id)

    def _pop_next_background_item(self) -> tuple[str, str] | None:
        while self._bg_user_ring:
            user_id = self._bg_user_ring.popleft()
            q = self._bg_queue_by_user.get(user_id)
            if not q:
                self._bg_queue_by_user.pop(user_id, None)
                continue
            # 取该用户最新入队的骑行，然后把该用户放回轮询队尾保证多用户公平
            ride_id = q.pop()
            self._bg_queued_keys.discard((user_id, ride_id))
            if q:
                self._bg_user_ring.append(user_id)
            else:
                self._bg_queue_by_user.pop(user_id, None)
            return user_id, ride_id
        return None

    async def _background_worker_loop(self) -> None:
        assert self._bg_wakeup is not None
        while True:
            item = self._pop_next_background_item()
            if item is None:
                self._bg_wakeup.clear()
                await self._bg_wakeup.wait()
                continue

            user_id, ride_id = item
            key = (user_id, ride_id)
            if key in self._inflight:
                continue

            task = asyncio.create_task(
                self._generate_analysis_core(
                    user_id=user_id,
                    ride_id=ride_id,
                    is_foreground=False,
                    force=False,
                    max_hr=None,
                    rest_hr=None,
                    bike_type=None,
                    post_workout_recovery=None,
                )
            )
            self._bg_inflight_keys.add(key)
            self._register_inflight(key, task)
            try:
                await task
            except asyncio.CancelledError:
                current_task = asyncio.current_task()
                worker_cancelling = (
                    current_task is not None
                    and getattr(current_task, "cancelling", lambda: 0)() > 0
                )
                if not self._running or worker_cancelling:
                    raise
                logger.info(
                    "Background pre-generation cancelled for user=%s ride=%s; worker continues",
                    user_id,
                    ride_id,
                )
                continue
            except Exception as exc:
                logger.info(
                    "Background pre-generation skipped/failed for user=%s ride=%s: %s",
                    user_id,
                    ride_id,
                    exc,
                )
            finally:
                self._bg_inflight_keys.discard(key)

    @staticmethod
    def _resolve_analysis_lookup_on_conn(
        conn: sqlite3.Connection,
        *,
        paths: UserStoragePaths,
        user_id: str,
        ride_id: str,
        force: bool,
        max_hr: int | None,
        rest_hr: int | None,
        bike_type: str | None,
        rider_weight_kg: float | None = None,
        bike_weight_kg: float | None = None,
        di2_drivetrain: dict[str, Any] | str | None = None,
        post_workout_recovery: dict[str, Any] | None = None,
        preserve_cached_recovery: bool = False,
    ) -> tuple[
        sqlite3.Row,
        str,
        dict[str, Any],
        dict[str, Any] | None,
        str,
        RideAnalysisReportResponse | None,
        list[dict[str, Any]] | None,
        Any,
    ]:
        ride_row = conn.execute(
            "SELECT * FROM rides WHERE id = ?;",
            (ride_id,),
        ).fetchone()
        if ride_row is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Ride not found",
            )
        ride_updated_at = str(ride_row["updated_at"])
        # 只读接口严禁调用 _upsert_user_profile 推进 user_profile.updated_at
        profile = _resolve_effective_analysis_profile(
            conn,
            max_hr=max_hr,
            rest_hr=rest_hr,
            bike_type=bike_type,
            rider_weight_kg=rider_weight_kg,
            bike_weight_kg=bike_weight_kg,
            di2_drivetrain=di2_drivetrain,
        )
        eff_recovery = post_workout_recovery
        if eff_recovery is None and preserve_cached_recovery:
            eff_recovery = _load_cached_recovery_from_db(conn, ride_id)
        row_keys = ride_row.keys()
        gear_token, raw_track_points, drivetrain_usage = _resolve_gear_token_cached(
            paths,
            ride_id,
            profile,
        )
        expected_fingerprint = _build_analysis_context_fingerprint(
            profile,
            eff_recovery,
            average_cadence=ride_row["average_cadence"] if "average_cadence" in row_keys else None,
            max_cadence=ride_row["max_cadence"] if "max_cadence" in row_keys else None,
            gear_token=gear_token,
        )
        cached: RideAnalysisReportResponse | None = None
        if not force:
            cached = _read_cached_v2_analysis(
                conn,
                user_id,
                ride_id,
                ride_updated_at,
                expected_context_fingerprint=expected_fingerprint,
            )
        return (
            ride_row,
            ride_updated_at,
            profile,
            eff_recovery,
            expected_fingerprint,
            cached,
            raw_track_points,
            drivetrain_usage,
        )

    @staticmethod
    def _lookup_foreground_ride_and_cache_sync(
        *,
        user_id: str,
        ride_id: str,
        force: bool,
        max_hr: int | None,
        rest_hr: int | None,
        bike_type: str | None,
        rider_weight_kg: float | None = None,
        bike_weight_kg: float | None = None,
        di2_drivetrain: dict[str, Any] | str | None = None,
        post_workout_recovery: dict[str, Any] | None = None,
        preserve_cached_recovery: bool = False,
    ) -> tuple[str, str, RideAnalysisReportResponse | None, dict[str, Any] | None]:
        paths = get_existing_user_storage_ready(user_id)
        if paths is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")
        with get_user_db(paths) as conn:
            (
                ride_row,
                ride_updated_at,
                profile,
                eff_recovery,
                expected_fingerprint,
                cached,
                preloaded_raw_points,
                precomputed_drivetrain,
            ) = RideAnalysisScheduler._resolve_analysis_lookup_on_conn(
                conn,
                paths=paths,
                user_id=user_id,
                ride_id=ride_id,
                force=force,
                max_hr=max_hr,
                rest_hr=rest_hr,
                bike_type=bike_type,
                rider_weight_kg=rider_weight_kg,
                bike_weight_kg=bike_weight_kg,
                di2_drivetrain=di2_drivetrain,
                post_workout_recovery=post_workout_recovery,
                preserve_cached_recovery=preserve_cached_recovery,
            )
            if cached is not None:
                return ride_updated_at, expected_fingerprint, cached, None
            preloaded_lookup: dict[str, Any] = {
                "paths": paths,
                "ride_row": dict(ride_row),
                "ride_updated_at": ride_updated_at,
                "profile": profile,
                "eff_recovery": eff_recovery,
                "expected_fingerprint": expected_fingerprint,
                "raw_track_points": preloaded_raw_points,
                "drivetrain_usage": precomputed_drivetrain,
            }
            return ride_updated_at, expected_fingerprint, None, preloaded_lookup

    @staticmethod
    def _prepare_analysis_payload_sync(
        *,
        user_id: str,
        ride_id: str,
        is_foreground: bool,
        force: bool,
        max_hr: int | None,
        rest_hr: int | None,
        bike_type: str | None,
        rider_weight_kg: float | None = None,
        bike_weight_kg: float | None = None,
        di2_drivetrain: dict[str, Any] | str | None = None,
        post_workout_recovery: dict[str, Any] | None = None,
        preserve_cached_recovery: bool = False,
        preloaded_lookup: dict[str, Any] | None = None,
    ) -> tuple[
        UserStoragePaths,
        str,
        str,
        RideAnalysisReportResponse | None,
        dict[str, Any] | None,
        dict[str, Any] | None,
        str | None,
        list[dict[str, Any]] | None,
    ]:
        if preloaded_lookup is not None:
            paths = preloaded_lookup["paths"]
            ride_row = preloaded_lookup["ride_row"]
            ride_updated_at = preloaded_lookup["ride_updated_at"]
            profile = preloaded_lookup["profile"]
            eff_recovery = preloaded_lookup["eff_recovery"]
            expected_fingerprint = preloaded_lookup["expected_fingerprint"]
            raw_track_points = preloaded_lookup["raw_track_points"]
            drivetrain_usage = preloaded_lookup["drivetrain_usage"]
            if raw_track_points is None:
                raw_track_points = _load_ride_track_points_for_analysis(paths, ride_id)
            with get_user_db(paths) as conn:
                llm_features, visual_payload, tag_tone = compute_ride_analysis_features(
                    conn=conn,
                    ride_row=ride_row,
                    raw_track_points=raw_track_points,
                    user_profile=profile,
                    post_workout_recovery=eff_recovery,
                    precomputed_drivetrain=drivetrain_usage,
                )
            return paths, ride_updated_at, expected_fingerprint, None, llm_features, visual_payload, tag_tone, raw_track_points

        paths = get_existing_user_storage_ready(user_id)
        if paths is None:
            detail = "Ride not found" if is_foreground else "User storage removed"
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail=detail)
        with get_user_db(paths) as conn:
            (
                ride_row,
                ride_updated_at,
                profile,
                eff_recovery,
                expected_fingerprint,
                cached,
                raw_track_points,
                drivetrain_usage,
            ) = RideAnalysisScheduler._resolve_analysis_lookup_on_conn(
                conn,
                paths=paths,
                user_id=user_id,
                ride_id=ride_id,
                force=force,
                max_hr=max_hr,
                rest_hr=rest_hr,
                bike_type=bike_type,
                rider_weight_kg=rider_weight_kg,
                bike_weight_kg=bike_weight_kg,
                di2_drivetrain=di2_drivetrain,
                post_workout_recovery=post_workout_recovery,
                preserve_cached_recovery=preserve_cached_recovery,
            )
            if cached is not None:
                return paths, ride_updated_at, expected_fingerprint, cached, None, None, None, None

            if raw_track_points is None:
                raw_track_points = _load_ride_track_points_for_analysis(paths, ride_id)

            llm_features, visual_payload, tag_tone = compute_ride_analysis_features(
                conn=conn,
                ride_row=ride_row,
                raw_track_points=raw_track_points,
                user_profile=profile,
                post_workout_recovery=eff_recovery,
                precomputed_drivetrain=drivetrain_usage,
            )
            return paths, ride_updated_at, expected_fingerprint, None, llm_features, visual_payload, tag_tone, raw_track_points

    @staticmethod
    def _persist_analysis_report_sync(
        *,
        paths: UserStoragePaths,
        ride_id: str,
        ride_updated_at: str,
        used_model: str,
        report_json_str: str,
        generated_at: str,
        expected_fingerprint: str,
    ) -> bool:
        persisted = False
        with _user_lifecycle_lock:
            if paths.db_path.exists():
                with _write_transaction(paths) as conn:
                    still_exists = conn.execute(
                        "SELECT updated_at FROM rides WHERE id = ?;",
                        (ride_id,),
                    ).fetchone()
                    if still_exists is not None and str(still_exists["updated_at"]) == ride_updated_at:
                        cursor = conn.execute(
                            """
                            INSERT INTO ride_ai_reports (
                                ride_id, ride_updated_at, model, report_json, generated_at, schema_version, context_fingerprint
                            )
                            SELECT ?, ?, ?, ?, ?, ?, ?
                            WHERE EXISTS (
                                SELECT 1 FROM rides WHERE id = ? AND updated_at = ?
                            )
                            ON CONFLICT(ride_id) DO UPDATE SET
                                ride_updated_at = excluded.ride_updated_at,
                                model = excluded.model,
                                report_json = excluded.report_json,
                                generated_at = excluded.generated_at,
                                schema_version = excluded.schema_version,
                                context_fingerprint = excluded.context_fingerprint;
                            """,
                            (
                                ride_id,
                                ride_updated_at,
                                used_model,
                                report_json_str,
                                generated_at,
                                REPORT_SCHEMA_VERSION,
                                expected_fingerprint,
                                ride_id,
                                ride_updated_at,
                            ),
                        )
                        persisted = cursor.rowcount > 0
        return persisted

    async def request_foreground(
        self,
        *,
        user_id: str,
        ride_id: str,
        force: bool,
        max_hr: int | None,
        rest_hr: int | None,
        bike_type: str | None,
        rider_weight_kg: float | None = None,
        bike_weight_kg: float | None = None,
        di2_drivetrain: dict[str, Any] | str | None = None,
        post_workout_recovery: dict[str, Any] | None = None,
        preserve_cached_recovery: bool = False,
    ) -> RideAnalysisReportResponse:
        self._ensure_loop_primitives()
        key = (user_id, ride_id)

        # 前台请求到达时，立刻取消同 (user_id, ride_id) 的延后预热计时器并从后台等待队列移除，避免排队等待
        self._cancel_delayed_handle(user_id, ride_id)
        self._remove_from_bg_queue(user_id, ride_id)

        (
            ride_updated_at,
            expected_fingerprint,
            cached,
            preloaded_lookup,
        ) = await asyncio.to_thread(
            self._lookup_foreground_ride_and_cache_sync,
            user_id=user_id,
            ride_id=ride_id,
            force=force,
            max_hr=max_hr,
            rest_hr=rest_hr,
            bike_type=bike_type,
            rider_weight_kg=rider_weight_kg,
            bike_weight_kg=bike_weight_kg,
            di2_drivetrain=di2_drivetrain,
            post_workout_recovery=post_workout_recovery,
            preserve_cached_recovery=preserve_cached_recovery,
        )
        if cached is not None:
            return cached

        if not get_llm_api_key():
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Ride analysis service is not configured (missing LLM_API_KEY)",
            )

        # Coalesce concurrent requests (including force=True) on (user_id, ride_id);
        # shield callers so client disconnects never pop or cancel in-flight LLM spend.
        while True:
            existing_task = self._inflight.get(key)
            if existing_task is not None and not existing_task.done():
                preloaded_lookup = None
                try:
                    result = await asyncio.shield(existing_task)
                    if (
                        result.userId == user_id
                        and result.rideId == ride_id
                        and result.rideUpdatedAt == ride_updated_at
                        and _analysis_context_fingerprint_matches(
                            result.contextFingerprint,
                            expected_fingerprint,
                        )
                        and (not force or not result.cached)
                    ):
                        return result
                except asyncio.CancelledError:
                    raise
                except Exception:
                    pass
                if self._inflight.get(key) is existing_task and not existing_task.done():
                    break
                continue
            break

        task = asyncio.create_task(
            self._generate_analysis_core(
                user_id=user_id,
                ride_id=ride_id,
                is_foreground=True,
                force=force,
                max_hr=max_hr,
                rest_hr=rest_hr,
                bike_type=bike_type,
                rider_weight_kg=rider_weight_kg,
                bike_weight_kg=bike_weight_kg,
                di2_drivetrain=di2_drivetrain,
                post_workout_recovery=post_workout_recovery,
                preserve_cached_recovery=preserve_cached_recovery,
                preloaded_lookup=preloaded_lookup,
            )
        )
        self._register_inflight(key, task)
        return await asyncio.shield(task)

    async def run_batch_item(
        self,
        *,
        user_id: str,
        ride_id: str,
    ) -> RideAnalysisReportResponse:
        """将管理端批量重生成纳入 `_inflight` 并发去重，防止与前台请求对同一骑行重复计费。"""
        self._ensure_loop_primitives()
        key = (user_id, ride_id)
        self._cancel_delayed_handle(user_id, ride_id)
        self._remove_from_bg_queue(user_id, ride_id)

        existing_task = self._inflight.get(key)
        if existing_task is not None and not existing_task.done():
            return await asyncio.shield(existing_task)

        task = asyncio.create_task(
            self._generate_analysis_core(
                user_id=user_id,
                ride_id=ride_id,
                is_foreground=False,
                force=True,
                max_hr=None,
                rest_hr=None,
                bike_type=None,
                post_workout_recovery=None,
                preserve_cached_recovery=True,
            )
        )
        self._register_inflight(key, task)
        return await asyncio.shield(task)

    async def _generate_analysis_core(
        self,
        *,
        user_id: str,
        ride_id: str,
        is_foreground: bool,
        force: bool,
        max_hr: int | None,
        rest_hr: int | None,
        bike_type: str | None,
        rider_weight_kg: float | None = None,
        bike_weight_kg: float | None = None,
        di2_drivetrain: dict[str, Any] | str | None = None,
        post_workout_recovery: dict[str, Any] | None = None,
        preserve_cached_recovery: bool = False,
        preloaded_lookup: dict[str, Any] | None = None,
    ) -> RideAnalysisReportResponse:
        assert self._slot_gate is not None
        (
            paths,
            ride_updated_at,
            expected_fingerprint,
            cached,
            llm_features,
            visual_payload,
            tag_tone,
            raw_track_points,
        ) = await asyncio.to_thread(
            self._prepare_analysis_payload_sync,
            user_id=user_id,
            ride_id=ride_id,
            is_foreground=is_foreground,
            force=force,
            max_hr=max_hr,
            rest_hr=rest_hr,
            bike_type=bike_type,
            rider_weight_kg=rider_weight_kg,
            bike_weight_kg=bike_weight_kg,
            di2_drivetrain=di2_drivetrain,
            post_workout_recovery=post_workout_recovery,
            preserve_cached_recovery=preserve_cached_recovery,
            preloaded_lookup=preloaded_lookup,
        )
        if cached is not None:
            return cached
        assert llm_features is not None and visual_payload is not None and tag_tone is not None

        if raw_track_points:
            weather_wind = await _fetch_ride_weather_wind_for_track(raw_track_points)
            if weather_wind is not None:
                llm_features["weather_wind"] = weather_wind
                weather_wind_visual = _build_weather_wind_visual_summary(weather_wind)
                if weather_wind_visual is not None:
                    visual_payload["weather_wind"] = weather_wind_visual

        await self._slot_gate.acquire(is_foreground=is_foreground)
        try:
            llm_report, used_model = await generate_ride_analysis_with_llm(llm_features)
        finally:
            self._slot_gate.release()

        insights_list = llm_report.get("insights")
        if not isinstance(insights_list, list) or len(insights_list) < 3:
            raise ValueError("Generated LLM report missing 3 structured v4 insights")
        insights_list = insights_list[:3]
        next_target = llm_report.get("nextRideTarget")
        if not isinstance(next_target, dict) or not next_target.get("target"):
            raise ValueError("Generated LLM report missing v4 nextRideTarget")
        highlights_list = llm_report.get("highlights")
        if not isinstance(highlights_list, list) or len(highlights_list) < 3:
            highlights_list = _insights_to_highlights(insights_list)
        highlights_list = highlights_list[:3]

        generated_at = utc_now_iso()
        stored_payload = {
            "tag": llm_report["tag"],
            "tagTone": tag_tone,
            "summary": llm_report["summary"],
            "insights": insights_list,
            "highlights": highlights_list,
            "nextRideTarget": next_target,
            "advice": llm_report["advice"],
            "visual": visual_payload,
        }
        report_json_str = json.dumps(stored_payload, ensure_ascii=False)

        # 写入缓存前检查用户目录与该骑行是否仍存在，防止已清空用户数据被后台任务回写；规则兜底结果不落盘永久缓存
        persisted = False
        if used_model != RULE_FALLBACK_MODEL_NAME:
            persisted = await asyncio.to_thread(
                self._persist_analysis_report_sync,
                paths=paths,
                ride_id=ride_id,
                ride_updated_at=ride_updated_at,
                used_model=used_model,
                report_json_str=report_json_str,
                generated_at=generated_at,
                expected_fingerprint=expected_fingerprint,
            )

        if persisted:
            schedule_rolling_backup_if_needed(paths)

        return RideAnalysisReportResponse(
            rideId=ride_id,
            userId=user_id,
            schemaVersion=REPORT_SCHEMA_VERSION,
            tag=llm_report["tag"],
            tagTone=tag_tone,
            summary=llm_report["summary"],
            insights=[RideAnalysisInsightModel(**item) for item in insights_list],
            highlights=highlights_list,
            nextRideTarget=RideAnalysisNextTargetModel(**next_target),
            advice=llm_report["advice"],
            visual=RideAnalysisVisualModel(**visual_payload),
            rideUpdatedAt=ride_updated_at,
            generatedAt=generated_at,
            model=used_model,
            cached=False,
            contextFingerprint=expected_fingerprint,
        )


_analysis_scheduler = RideAnalysisScheduler()


@app.get(
    "/api/rides/{ride_id}/analysis",
    response_model=RideAnalysisReportResponse,
    dependencies=[Depends(verify_api_key)],
)
async def get_ride_analysis(
    ride_id: str,
    user_id: Annotated[str, Depends(resolve_user_id)],
    force: Annotated[bool, Query(description="Set true to bypass cache and regenerate")] = False,
    max_hr: Annotated[int | None, Query(description="User max heart rate (bpm)")] = None,
    rest_hr: Annotated[int | None, Query(description="User resting heart rate (bpm)")] = None,
    bike_type: Annotated[str | None, Query(description="User bike type (road/gravel/mountain/commuter)")] = None,
    rider_weight_kg: Annotated[float | None, Query(description="Rider weight (kg)")] = None,
    bike_weight_kg: Annotated[float | None, Query(description="Bike weight (kg)")] = None,
    di2_drivetrain: Annotated[str | None, Query(description="JSON-encoded drivetrain specification")] = None,
    recovery_drop_1m: Annotated[int | None, Query(description="Post-workout 1-minute heart rate drop (bpm)")] = None,
    recovery_start_hr: Annotated[int | None, Query(description="Post-workout starting heart rate (bpm)")] = None,
    recovery_end_hr: Annotated[int | None, Query(description="Post-workout 3-minute ending heart rate (bpm)")] = None,
) -> RideAnalysisReportResponse:
    normalized_id = normalize_ride_id(ride_id)
    recovery_payload = _sanitize_post_workout_recovery(
        recovery_drop_1m=recovery_drop_1m,
        recovery_start_hr=recovery_start_hr,
        recovery_end_hr=recovery_end_hr,
    )
    return await _analysis_scheduler.request_foreground(
        user_id=user_id,
        ride_id=normalized_id,
        force=force,
        max_hr=max_hr,
        rest_hr=rest_hr,
        bike_type=bike_type,
        rider_weight_kg=rider_weight_kg,
        bike_weight_kg=bike_weight_kg,
        di2_drivetrain=di2_drivetrain,
        post_workout_recovery=recovery_payload,
    )


# MARK: - Admin Auth, Isolated Metadata, Audit Log & Telemetry Recompute Engine

ADMIN_SESSION_COOKIE_NAME = "velopro_admin_session"
ADMIN_SESSION_TTL_SECONDS = 7 * 24 * 3600
ADMIN_LOGIN_WINDOW_SECONDS = 15 * 60
ADMIN_LOGIN_MAX_FAILURES = 10
ADMIN_CSRF_HEADER_NAME = "X-Requested-With"
ADMIN_CSRF_HEADER_VALUE = "VeloProAdmin"
ADMIN_REVOKED_TOKENS_MAX_SIZE = 4096
ADMIN_DEFAULT_TAG_COLOR = "#007AFF"
ADMIN_AUDIT_MAX_LINES = 2000
ADMIN_AUDIT_KEEP_LINES = 1000
ADMIN_AUDIT_MAX_BYTES = 512 * 1024
MAX_GPX_UPLOAD_BYTES = 50 * 1024 * 1024

BACKUP_FILENAME_PATTERN = re.compile(r"^velopro_\d{8}\.db$")
TAG_COLOR_PATTERN = re.compile(r"^#[0-9A-Fa-f]{6}$")

BIKE_PHYSICS_PRESETS: dict[str, tuple[float, float]] = {
    "road": (0.0060, 0.42),
    "gravel": (0.0085, 0.46),
    "mountain": (0.0125, 0.56),
    "commuter": (0.0090, 0.52),
}
DEFAULT_DRIVETRAIN_EFFICIENCY = 0.95

_admin_login_lock = threading.Lock()
_admin_login_failures: dict[str, deque[float]] = {}
ADMIN_LOGIN_MAX_TRACKED_IPS = 2048
_admin_revoked_tokens_lock = threading.Lock()
_admin_revoked_tokens: dict[str, int] = {}
_admin_audit_lock = threading.Lock()
_admin_audit_line_count: int | None = None
_admin_audit_tracked_path: Path | None = None
_admin_meta_lock = threading.Lock()


def get_admin_password() -> str:
    return os.environ.get("ADMIN_PASSWORD", "").strip()


def is_admin_auth_configured() -> bool:
    return bool(get_admin_password())


def get_admin_session_secret() -> bytes:
    admin_password = get_admin_password()
    if not admin_password:
        return b""
    raw_secret = os.environ.get("ADMIN_SESSION_SECRET", "").strip()
    if raw_secret:
        return raw_secret.encode("utf-8")
    return hashlib.sha256(f"velopro-admin-session-v1:{admin_password}".encode("utf-8")).digest()


def _get_admin_login_fail_delay() -> float:
    return _env_float(
        "ADMIN_LOGIN_FAIL_DELAY",
        default=0.4,
        lower=0.0,
        upper=5.0,
        strict_bounds=True,
    )


def _b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _b64url_decode(encoded: str) -> bytes:
    padding = "=" * (-len(encoded) % 4)
    return base64.urlsafe_b64decode((encoded + padding).encode("ascii"))


def create_admin_session_token(ttl_seconds: int = ADMIN_SESSION_TTL_SECONDS) -> tuple[str, str]:
    secret = get_admin_session_secret()
    if not secret:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Admin authentication is not configured",
        )
    now_ts = int(time.time())
    exp_ts = now_ts + max(60, ttl_seconds)
    payload = {
        "sub": "admin",
        "iat": now_ts,
        "exp": exp_ts,
        "nonce": secrets.token_hex(12),
    }
    payload_b64 = _b64url_encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    sig = hmac.new(secret, payload_b64.encode("ascii"), hashlib.sha256).digest()
    token = f"{payload_b64}.{_b64url_encode(sig)}"
    expires_at_iso = format_iso8601_utc(datetime.fromtimestamp(exp_ts, tz=timezone.utc))
    return token, expires_at_iso


def _token_revocation_digest(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _prune_revoked_tokens_locked(now_ts: int) -> None:
    expired = [k for k, exp in _admin_revoked_tokens.items() if exp <= now_ts]
    for k in expired:
        _admin_revoked_tokens.pop(k, None)
    overflow = len(_admin_revoked_tokens) - ADMIN_REVOKED_TOKENS_MAX_SIZE
    if overflow > 0:
        oldest = sorted(_admin_revoked_tokens.items(), key=lambda kv: kv[1])[:overflow]
        for k, _ in oldest:
            _admin_revoked_tokens.pop(k, None)


def _revoke_admin_session_token(token: str | None) -> None:
    if not token or not isinstance(token, str):
        return
    cleaned = token.strip()
    if not cleaned:
        return
    payload = verify_admin_session_token(cleaned)
    if payload is None:
        return
    exp_ts = int(payload["exp"])
    now_ts = int(time.time())
    if exp_ts <= now_ts:
        return
    digest = _token_revocation_digest(cleaned)
    with get_admin_meta_db(locked=True) as conn:
        conn.execute(
            "DELETE FROM admin_revoked_tokens WHERE expires_at <= ?;",
            (now_ts,),
        )
        conn.execute(
            """
            INSERT INTO admin_revoked_tokens (token_digest, expires_at)
            VALUES (?, ?)
            ON CONFLICT(token_digest) DO UPDATE SET expires_at = excluded.expires_at;
            """,
            (digest, exp_ts),
        )
        count_row = conn.execute("SELECT COUNT(*) FROM admin_revoked_tokens;").fetchone()
        total_revoked = int(count_row[0] or 0) if count_row is not None else 0
        if total_revoked > ADMIN_REVOKED_TOKENS_MAX_SIZE:
            overflow = total_revoked - ADMIN_REVOKED_TOKENS_MAX_SIZE
            conn.execute(
                """
                DELETE FROM admin_revoked_tokens
                WHERE token_digest IN (
                    SELECT token_digest FROM admin_revoked_tokens
                    ORDER BY expires_at ASC
                    LIMIT ?
                );
                """,
                (overflow,),
            )
    with _admin_revoked_tokens_lock:
        _prune_revoked_tokens_locked(now_ts)
        _admin_revoked_tokens[digest] = exp_ts
        if len(_admin_revoked_tokens) > ADMIN_REVOKED_TOKENS_MAX_SIZE:
            _prune_revoked_tokens_locked(now_ts)


def _is_admin_session_token_revoked(token: str) -> bool:
    digest = _token_revocation_digest(token)
    now_ts = int(time.time())
    with _admin_revoked_tokens_lock:
        exp_ts = _admin_revoked_tokens.get(digest)
        if exp_ts is not None:
            if exp_ts <= now_ts:
                _admin_revoked_tokens.pop(digest, None)
            else:
                return True
    db_path = get_admin_meta_db_path()
    if not db_path.exists():
        return False
    try:
        with get_admin_meta_db() as conn:
            row = conn.execute(
                "SELECT expires_at FROM admin_revoked_tokens WHERE token_digest = ?;",
                (digest,),
            ).fetchone()
    except sqlite3.Error:
        return False
    if row is None:
        return False
    persisted_exp = int(row["expires_at"] or 0)
    if persisted_exp <= now_ts:
        return False
    with _admin_revoked_tokens_lock:
        _prune_revoked_tokens_locked(now_ts)
        _admin_revoked_tokens[digest] = persisted_exp
    return True


def verify_admin_session_token(token: str | None) -> dict[str, Any] | None:
    if not token or not isinstance(token, str):
        return None
    cleaned = token.strip()
    if "." not in cleaned or len(cleaned) > 1024:
        return None
    secret = get_admin_session_secret()
    if not secret:
        return None

    parts = cleaned.split(".")
    if len(parts) != 2:
        return None
    payload_b64, sig_b64 = parts
    expected_sig = _b64url_encode(
        hmac.new(secret, payload_b64.encode("ascii"), hashlib.sha256).digest()
    )
    if not hmac.compare_digest(sig_b64, expected_sig):
        return None
    try:
        payload = json.loads(_b64url_decode(payload_b64).decode("utf-8"))
    except Exception:
        return None
    if not isinstance(payload, dict) or payload.get("sub") != "admin":
        return None
    exp = payload.get("exp")
    if not isinstance(exp, int) or exp <= int(time.time()):
        return None
    if _is_admin_session_token_revoked(cleaned):
        return None
    return payload


def _resolve_admin_cookie_secure(request: Request) -> bool:
    raw_flag = os.environ.get("ADMIN_SECURE_COOKIE", "").strip().lower()
    if raw_flag in ("1", "true", "yes", "on"):
        return True
    if raw_flag in ("0", "false", "no", "off"):
        return False
    forwarded_proto = (request.headers.get("x-forwarded-proto") or "").split(",")[0].strip().lower()
    return request.url.scheme == "https" or forwarded_proto == "https"


def _get_trusted_proxy_ips() -> set[str]:
    raw = os.environ.get("TRUSTED_PROXY_IPS", "")
    if not raw.strip():
        return set()
    return {item.strip() for item in raw.split(",") if item.strip()}


def _normalize_host_port(scheme: str, netloc: str) -> str:
    cleaned = netloc.strip().lower()
    if scheme == "http" and cleaned.endswith(":80"):
        return cleaned[:-3]
    if scheme == "https" and cleaned.endswith(":443"):
        return cleaned[:-4]
    return cleaned


def _allowed_request_hosts(request: Request) -> set[str]:
    hosts: set[str] = set()
    scheme = (request.url.scheme or "http").lower()
    forwarded_proto = (request.headers.get("x-forwarded-proto") or "").split(",")[0].strip().lower()
    effective_scheme = forwarded_proto if forwarded_proto in ("http", "https") else scheme
    raw_host = (request.headers.get("host") or "").strip()
    if raw_host:
        hosts.add(_normalize_host_port(scheme, raw_host))
        hosts.add(_normalize_host_port(effective_scheme, raw_host))
    if request.url.netloc:
        hosts.add(_normalize_host_port(scheme, request.url.netloc))
    peer_ip = str(request.client.host).strip() if (request.client and request.client.host) else ""
    if peer_ip and peer_ip in _get_trusted_proxy_ips():
        xfh = (request.headers.get("x-forwarded-host") or "").split(",")[0].strip()
        if xfh:
            hosts.add(_normalize_host_port(effective_scheme, xfh))
    return hosts


def verify_admin_csrf(request: Request) -> None:
    """Enforce custom CSRF header + Origin/Referer host check on all state-changing /api/admin/* calls."""
    if request.method.upper() not in {"POST", "PUT", "PATCH", "DELETE"}:
        return
    csrf_header = (request.headers.get("x-requested-with") or "").strip()
    if not hmac.compare_digest(csrf_header, ADMIN_CSRF_HEADER_VALUE):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Missing or invalid CSRF header",
        )
    allowed_hosts = _allowed_request_hosts(request)
    raw_origin = request.headers.get("origin")
    if raw_origin is not None and raw_origin.strip():
        origin_val = raw_origin.strip()
        parsed = urllib.parse.urlsplit(origin_val)
        origin_scheme = parsed.scheme.lower()
        if origin_scheme not in ("http", "https") or not parsed.netloc:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Invalid Origin header",
            )
        if allowed_hosts and _normalize_host_port(origin_scheme, parsed.netloc) not in allowed_hosts:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Origin host mismatch",
            )
        return

    raw_referer = request.headers.get("referer")
    if raw_referer is not None and raw_referer.strip():
        parsed = urllib.parse.urlsplit(raw_referer.strip())
        ref_scheme = parsed.scheme.lower()
        if ref_scheme not in ("http", "https") or not parsed.netloc:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Invalid Referer header",
            )
        if allowed_hosts and _normalize_host_port(ref_scheme, parsed.netloc) not in allowed_hosts:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Referer host mismatch",
            )


def _resolve_admin_auth_context(
    cookie_token: str | None,
    x_admin_token: str | None,
) -> tuple[bool, str | None, str | None]:
    """Return (authenticated, auth_method, expires_at_iso). Never accepts client VELOPRO_API_KEY."""
    if not is_admin_auth_configured():
        return False, None, None

    if cookie_token:
        payload = verify_admin_session_token(cookie_token)
        if payload is not None:
            exp_iso = format_iso8601_utc(datetime.fromtimestamp(payload["exp"], tz=timezone.utc))
            return True, "cookie", exp_iso

    if x_admin_token:
        payload = verify_admin_session_token(x_admin_token)
        if payload is not None:
            exp_iso = format_iso8601_utc(datetime.fromtimestamp(payload["exp"], tz=timezone.utc))
            return True, "token", exp_iso

    return False, None, None


def verify_admin_auth(
    request: Request,
    admin_session: Annotated[str | None, Cookie(alias=ADMIN_SESSION_COOKIE_NAME)] = None,
    x_admin_token: Annotated[str | None, Header(alias="X-Admin-Token")] = None,
) -> str:
    if not is_admin_auth_configured():
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Admin authentication is not configured",
        )
    authenticated, method, _ = _resolve_admin_auth_context(admin_session, x_admin_token)
    if not authenticated or method is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Admin authentication required",
        )
    verify_admin_csrf(request)
    return method


def _get_client_ip(request: Request) -> str:
    peer_ip = str(request.client.host).strip() if (request.client and request.client.host) else "unknown"
    trusted_proxies = _get_trusted_proxy_ips()
    if trusted_proxies and peer_ip in trusted_proxies:
        xff = (request.headers.get("x-forwarded-for") or "").strip()
        if xff:
            hops = [part.strip() for part in xff.split(",") if part.strip()]
            for hop in reversed(hops):
                if hop not in trusted_proxies:
                    return hop
            if hops:
                return hops[0]
    return peer_ip


def _check_admin_login_rate_limit(client_ip: str) -> None:
    now = time.monotonic()
    with _admin_login_lock:
        bucket = _admin_login_failures.get(client_ip)
        if bucket is None:
            return
        while bucket and (now - bucket[0]) > ADMIN_LOGIN_WINDOW_SECONDS:
            bucket.popleft()
        if not bucket:
            _admin_login_failures.pop(client_ip, None)
            return
        if len(bucket) >= ADMIN_LOGIN_MAX_FAILURES:
            retry_after = max(1, int(math.ceil(ADMIN_LOGIN_WINDOW_SECONDS - (now - bucket[0]))))
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail="Too many failed login attempts. Please try again later.",
                headers={"Retry-After": str(retry_after)},
            )


def _sweep_admin_login_failures_locked(now: float) -> None:
    expired_ips = [
        ip
        for ip, b in _admin_login_failures.items()
        if not b or (now - b[-1]) > ADMIN_LOGIN_WINDOW_SECONDS
    ]
    for ip in expired_ips:
        _admin_login_failures.pop(ip, None)
    overflow = len(_admin_login_failures) - ADMIN_LOGIN_MAX_TRACKED_IPS
    if overflow > 0:
        oldest_ips = sorted(
            _admin_login_failures.items(),
            key=lambda kv: kv[1][-1] if kv[1] else 0.0,
        )[:overflow]
        for ip, _ in oldest_ips:
            _admin_login_failures.pop(ip, None)


def _record_admin_login_failure(client_ip: str) -> None:
    now = time.monotonic()
    with _admin_login_lock:
        if len(_admin_login_failures) >= ADMIN_LOGIN_MAX_TRACKED_IPS:
            _sweep_admin_login_failures_locked(now)
        bucket = _admin_login_failures.get(client_ip)
        if bucket is None:
            bucket = deque()
            _admin_login_failures[client_ip] = bucket
        while bucket and (now - bucket[0]) > ADMIN_LOGIN_WINDOW_SECONDS:
            bucket.popleft()
        bucket.append(now)
        if len(_admin_login_failures) > ADMIN_LOGIN_MAX_TRACKED_IPS:
            _sweep_admin_login_failures_locked(now)


def _clear_admin_login_failures(client_ip: str) -> None:
    with _admin_login_lock:
        _admin_login_failures.pop(client_ip, None)


# MARK: - Isolated Admin Metadata DB & Audit Log


def get_admin_meta_db_path() -> Path:
    return get_data_dir() / "admin_meta.db"


def get_admin_audit_log_path() -> Path:
    return get_data_dir() / "admin_audit.log"


def ensure_admin_meta_db() -> Path:
    db_path = get_admin_meta_db_path()
    cache_key = str(db_path.resolve())
    try:
        st = db_path.stat()
    except OSError:
        st = None

    if st is not None and st.st_size > 0:
        with _storage_ready_lock:
            cached_identity = _storage_ready_cache.get(cache_key)
        if cached_identity == (st.st_dev, st.st_ino):
            return db_path
    elif st is None:
        with _storage_ready_lock:
            _storage_ready_cache.pop(cache_key, None)

    data_dir = get_data_dir()
    data_dir.mkdir(parents=True, exist_ok=True)
    with _admin_meta_lock:
        with closing(sqlite3.connect(db_path, check_same_thread=False)) as conn:
            configure_sqlite_connection(conn, enable_wal=True)
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS user_meta (
                    user_id TEXT PRIMARY KEY,
                    alias TEXT NOT NULL DEFAULT '',
                    tag_color TEXT NOT NULL DEFAULT '#007AFF',
                    updated_at TEXT NOT NULL
                );
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS admin_revoked_tokens (
                    token_digest TEXT PRIMARY KEY,
                    expires_at INTEGER NOT NULL
                );
                """
            )
            conn.execute(
                """
                CREATE INDEX IF NOT EXISTS idx_admin_revoked_tokens_expires_at
                ON admin_revoked_tokens(expires_at);
                """
            )
            conn.commit()
    try:
        st_after = db_path.stat()
        if st_after.st_size > 0:
            with _storage_ready_lock:
                if len(_storage_ready_cache) >= _STORAGE_READY_CACHE_MAX_SIZE:
                    _storage_ready_cache.clear()
                _storage_ready_cache[cache_key] = (st_after.st_dev, st_after.st_ino)
    except OSError:
        pass
    return db_path


@contextmanager
def get_admin_meta_db(*, locked: bool = False) -> Iterator[sqlite3.Connection]:
    db_path = ensure_admin_meta_db()
    if locked:
        with _admin_meta_lock:
            conn = sqlite3.connect(db_path, check_same_thread=False, isolation_level=None)
            conn.row_factory = sqlite3.Row
            configure_sqlite_connection(conn)
            conn.execute("BEGIN IMMEDIATE;")
            try:
                yield conn
                if conn.in_transaction:
                    conn.execute("COMMIT;")
            except BaseException:
                if conn.in_transaction:
                    try:
                        conn.execute("ROLLBACK;")
                    except sqlite3.Error:
                        pass
                raise
            finally:
                conn.close()
    else:
        with closing(sqlite3.connect(db_path, check_same_thread=False)) as conn:
            conn.row_factory = sqlite3.Row
            configure_sqlite_connection(conn)
            yield conn


def get_all_user_meta() -> dict[str, dict[str, str]]:
    with get_admin_meta_db() as conn:
        rows = conn.execute("SELECT user_id, alias, tag_color, updated_at FROM user_meta;").fetchall()
    return {
        str(row["user_id"]): {
            "alias": str(row["alias"] or ""),
            "tagColor": str(row["tag_color"] or ADMIN_DEFAULT_TAG_COLOR),
            "updatedAt": str(row["updated_at"] or ""),
        }
        for row in rows
    }


def get_user_meta(user_id: str) -> dict[str, str]:
    with get_admin_meta_db() as conn:
        row = conn.execute(
            "SELECT alias, tag_color, updated_at FROM user_meta WHERE user_id = ?;",
            (user_id,),
        ).fetchone()
    if row is None:
        return {"alias": "", "tagColor": ADMIN_DEFAULT_TAG_COLOR, "updatedAt": ""}
    return {
        "alias": str(row["alias"] or ""),
        "tagColor": str(row["tag_color"] or ADMIN_DEFAULT_TAG_COLOR),
        "updatedAt": str(row["updated_at"] or ""),
    }


def upsert_user_meta(
    user_id: str,
    *,
    alias: str | None = None,
    tag_color: str | None = None,
) -> dict[str, str]:
    if tag_color is not None and not TAG_COLOR_PATTERN.fullmatch(tag_color.strip()):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid tagColor format (expected #RRGGBB)",
        )
    with get_admin_meta_db(locked=True) as conn:
        row = conn.execute(
            "SELECT alias, tag_color FROM user_meta WHERE user_id = ?;",
            (user_id,),
        ).fetchone()
        existing_alias = str(row["alias"] or "") if row is not None else ""
        existing_color = str(row["tag_color"] or ADMIN_DEFAULT_TAG_COLOR) if row is not None else ADMIN_DEFAULT_TAG_COLOR
        new_alias = existing_alias if alias is None else alias.strip()[:64]
        new_color = existing_color if tag_color is None else tag_color.strip()
        if not TAG_COLOR_PATTERN.fullmatch(new_color):
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Invalid tagColor format (expected #RRGGBB)",
            )
        now_iso = utc_now_iso()
        conn.execute(
            """
            INSERT INTO user_meta (user_id, alias, tag_color, updated_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(user_id) DO UPDATE SET
                alias = excluded.alias,
                tag_color = excluded.tag_color,
                updated_at = excluded.updated_at;
            """,
            (user_id, new_alias, new_color, now_iso),
        )
    return {"alias": new_alias, "tagColor": new_color, "updatedAt": now_iso}


def delete_user_meta(user_id: str) -> None:
    with get_admin_meta_db(locked=True) as conn:
        conn.execute("DELETE FROM user_meta WHERE user_id = ?;", (user_id,))


def append_admin_audit_log(
    action: str,
    *,
    target_user_id: str | None = None,
    target_ride_id: str | None = None,
    detail: str | None = None,
) -> None:
    global _admin_audit_line_count, _admin_audit_tracked_path
    log_path = get_admin_audit_log_path()
    log_path.parent.mkdir(parents=True, exist_ok=True)
    entry = {
        "timestamp": utc_now_iso(),
        "action": action,
        "targetUserId": target_user_id,
        "targetRideId": target_ride_id,
        "detail": (detail or "")[:240],
    }
    line = json.dumps(entry, ensure_ascii=False, separators=(",", ":")) + "\n"
    with _admin_audit_lock:
        try:
            if _admin_audit_line_count is None or _admin_audit_tracked_path != log_path:
                if log_path.exists():
                    with log_path.open("rb") as fh:
                        _admin_audit_line_count = sum(chunk.count(b"\n") for chunk in iter(lambda: fh.read(65536), b""))
                else:
                    _admin_audit_line_count = 0
                _admin_audit_tracked_path = log_path
            with log_path.open("a", encoding="utf-8") as fh:
                fh.write(line)
            _admin_audit_line_count += 1
            if (
                log_path.stat().st_size > ADMIN_AUDIT_MAX_BYTES
                or _admin_audit_line_count > ADMIN_AUDIT_MAX_LINES
            ):
                _admin_audit_line_count = _truncate_admin_audit_log_locked(log_path)
        except Exception:
            logger.exception("Failed writing admin audit log")


def _truncate_admin_audit_log_locked(log_path: Path) -> int:
    with log_path.open("r", encoding="utf-8", errors="replace") as fh:
        lines = fh.readlines()
    kept = lines[-ADMIN_AUDIT_KEEP_LINES:]
    _write_audit_lines_atomic_locked(log_path, kept)
    return len(kept)


def _write_audit_lines_atomic_locked(log_path: Path, lines: list[str]) -> None:
    tmp_path = log_path.parent / f".admin_audit.{uuid.uuid4().hex}.tmp"
    try:
        tmp_path.write_text("".join(lines), encoding="utf-8")
        os.replace(tmp_path, log_path)
    finally:
        if tmp_path.exists():
            tmp_path.unlink(missing_ok=True)


def read_recent_audit_logs(limit: int = 50) -> list[dict[str, Any]]:
    log_path = get_admin_audit_log_path()
    if not log_path.exists():
        return []
    safe_limit = max(1, min(200, limit))
    with _admin_audit_lock:
        try:
            lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
        except Exception:
            return []
    results: list[dict[str, Any]] = []
    for raw_line in reversed(lines[-safe_limit:]):
        raw_line = raw_line.strip()
        if not raw_line:
            continue
        try:
            parsed = json.loads(raw_line)
            if isinstance(parsed, dict):
                results.append(parsed)
        except json.JSONDecodeError:
            continue
    return results


# MARK: - Admin Validation, Path Safety & Telemetry Recompute Helpers


def validate_admin_user_id(user_id: str) -> str:
    cleaned = user_id.strip() if isinstance(user_id, str) else ""
    if not cleaned or (cleaned != DEFAULT_USER_ID and not USER_ID_PATTERN.fullmatch(cleaned)):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid user_id format",
        )
    # Trigger path containment verification
    get_user_storage_paths(cleaned)
    return cleaned


def ensure_existing_user_paths(user_id: str) -> UserStoragePaths:
    valid_id = validate_admin_user_id(user_id)
    paths = get_user_storage_paths(valid_id)
    if not paths.root_dir.exists() or not paths.db_path.exists():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="User not found",
        )
    return ensure_user_storage_ready(valid_id)


def _bump_updated_at_iso(existing_updated_at: str | None) -> str:
    now_dt = datetime.now(timezone.utc).replace(microsecond=0)
    if existing_updated_at:
        prev_dt = _parse_utc_datetime(existing_updated_at)
        if prev_dt is not None and now_dt <= prev_dt:
            now_dt = prev_dt + timedelta(seconds=1)
    return format_iso8601_utc(now_dt)


def _compute_directory_size_bytes(directory: Path) -> int:
    if not directory.exists():
        return 0
    total = 0
    for root, _dirs, files in os.walk(directory):
        for fname in files:
            fpath = Path(root) / fname
            try:
                if fpath.is_file() and not fpath.is_symlink():
                    total += fpath.stat().st_size
            except OSError:
                continue
    return total


def _compute_weekly_km_12w(
    conn: sqlite3.Connection,
    now_utc: datetime | None = None,
) -> list[float]:
    """Compute last 12 Monday-aligned calendar weeks (UTC+8) distance in km, oldest -> newest."""
    tz_cn = timezone(timedelta(hours=8))
    ref_local = (now_utc or datetime.now(timezone.utc)).astimezone(tz_cn)
    today_midnight = ref_local.replace(hour=0, minute=0, second=0, microsecond=0)
    current_monday = today_midnight - timedelta(days=today_midnight.weekday())
    first_monday = current_monday - timedelta(weeks=11)
    cutoff_utc_iso = format_iso8601_utc(first_monday.astimezone(timezone.utc))

    rows = conn.execute(
        "SELECT start_date, total_distance FROM rides WHERE start_date >= ?;",
        (cutoff_utc_iso,),
    ).fetchall()

    buckets = [0.0] * 12
    for row in rows:
        dt_utc = _parse_utc_datetime(row["start_date"])
        if dt_utc is None:
            continue
        dt_local = dt_utc.astimezone(tz_cn)
        week_idx = int((dt_local - first_monday).total_seconds() // (7 * 86400))
        if 0 <= week_idx < 12:
            buckets[week_idx] += max(0.0, _finite_float_or_default(row["total_distance"], 0.0)) / 1000.0
    return [round(val, 2) for val in buckets]


def _despike_altitudes(
    altitudes: list[float],
    distances: list[float],
    timestamps: list[datetime],
    gap_threshold_seconds: float = 30.0,
) -> list[float]:
    if len(altitudes) < 3 or len(altitudes) != len(distances) or len(altitudes) != len(timestamps):
        return list(altitudes)

    safe_gap = max(5.0, gap_threshold_seconds)
    result = list(altitudes)

    for idx in range(1, len(altitudes) - 1):
        prev_alt = result[idx - 1]
        curr_alt = altitudes[idx]
        next_alt = altitudes[idx + 1]
        if not (math.isfinite(prev_alt) and math.isfinite(curr_alt) and math.isfinite(next_alt)):
            continue
        diff_left = curr_alt - prev_alt
        diff_right = curr_alt - next_alt
        if diff_left * diff_right <= 0.0:
            continue
        excursion = min(abs(diff_left), abs(diff_right))
        ds_left = max(0.0, distances[idx] - distances[idx - 1])
        ds_right = max(0.0, distances[idx + 1] - distances[idx])
        max_ds = max(ds_left, ds_right)
        dt_left = max(0.0, (timestamps[idx] - timestamps[idx - 1]).total_seconds())
        dt_right = max(0.0, (timestamps[idx + 1] - timestamps[idx]).total_seconds())

        impossible_grade = excursion > max(8.0, max_ds * 0.35)
        impossible_vspeed = (
            dt_left <= safe_gap
            and dt_right <= safe_gap
            and excursion > max(12.0, max(dt_left, dt_right) * 3.5)
        )
        if impossible_grade or impossible_vspeed:
            total_ds = ds_left + ds_right
            total_dt = dt_left + dt_right
            if total_ds > 1e-3:
                frac = ds_left / total_ds
            elif total_dt > 1e-3:
                frac = dt_left / total_dt
            else:
                frac = 0.5
            result[idx] = prev_alt + (next_alt - prev_alt) * frac

    if math.isfinite(result[0]) and math.isfinite(result[1]) and math.isfinite(result[2]):
        ds01 = max(0.0, distances[1] - distances[0])
        ds12 = max(0.0, distances[2] - distances[1])
        if abs(result[0] - result[1]) > max(12.0, ds01 * 0.40) and abs(result[1] - result[2]) <= max(5.0, ds12 * 0.25):
            result[0] = result[1]

    last = len(result) - 1
    if math.isfinite(result[last]) and math.isfinite(result[last - 1]) and math.isfinite(result[last - 2]):
        ds_last = max(0.0, distances[last] - distances[last - 1])
        ds_prev = max(0.0, distances[last - 1] - distances[last - 2])
        if abs(result[last] - result[last - 1]) > max(12.0, ds_last * 0.40) and abs(result[last - 1] - result[last - 2]) <= max(5.0, ds_prev * 0.25):
            result[last] = result[last - 1]

    return result


def _compute_elevation_gain_loss_hysteresis(
    altitudes: list[float],
    hysteresis_meters: float = 1.8,
) -> tuple[float, float]:
    """Port of iOS ElevationHysteresisTracker (1.8m anti-gust deadband)."""
    threshold = max(0.5, hysteresis_meters)
    total_gain = 0.0
    total_loss = 0.0
    state: str | None = None
    ref_val = 0.0

    for elev in altitudes:
        if not math.isfinite(elev):
            continue
        if state is None:
            state = "undetermined"
            ref_val = elev
            continue
        if state == "undetermined":
            if elev - ref_val >= threshold:
                total_gain += elev - ref_val
                state = "ascending"
                ref_val = elev
            elif ref_val - elev >= threshold:
                total_loss += ref_val - elev
                state = "descending"
                ref_val = elev
        elif state == "ascending":
            if elev > ref_val:
                total_gain += elev - ref_val
                ref_val = elev
            elif ref_val - elev >= threshold:
                total_loss += ref_val - elev
                state = "descending"
                ref_val = elev
        elif state == "descending":
            if elev < ref_val:
                total_loss += ref_val - elev
                ref_val = elev
            elif elev - ref_val >= threshold:
                total_gain += elev - ref_val
                state = "ascending"
                ref_val = elev
    return total_gain, total_loss


def _median_of_three(a: float, b: float, c: float) -> float:
    return max(min(a, b), min(max(a, b), c))


def _despike_series(
    values: list[float],
    timestamps: list[datetime],
    *,
    max_reasonable: float,
    gap_threshold_seconds: float,
    segment_breaks: set[int] | None = None,
) -> list[float]:
    if not values:
        return []
    breaks = segment_breaks or set()
    safe_gap = max(1.0, gap_threshold_seconds)
    sanitized = [
        min(max_reasonable, max(0.0, v)) if math.isfinite(v) else 0.0
        for v in values
    ]
    if len(sanitized) < 3 or len(sanitized) != len(timestamps):
        return sanitized

    result = list(sanitized)
    for idx in range(1, len(sanitized) - 1):
        if idx in breaks or (idx + 1) in breaks:
            continue
        left_dt = (timestamps[idx] - timestamps[idx - 1]).total_seconds()
        right_dt = (timestamps[idx + 1] - timestamps[idx]).total_seconds()
        if 0.0 < left_dt <= safe_gap and 0.0 < right_dt <= safe_gap:
            result[idx] = _median_of_three(sanitized[idx - 1], sanitized[idx], sanitized[idx + 1])
    return result


def _compute_3s_sustained_peak(
    values: list[float],
    timestamps: list[datetime],
    *,
    gap_threshold_seconds: float = OFFLINE_PAUSE_GAP_SECONDS,
    window_duration: float = 3.0,
    segment_breaks: set[int] | None = None,
) -> float:
    """Port of iOS PeakPowerTracker / PeakSpeedTracker 3-second sliding window sustained peak."""
    if not values or len(values) != len(timestamps):
        return 0.0
    breaks = segment_breaks or set()
    safe_gap = max(window_duration, gap_threshold_seconds)
    min_span = max(0.0, window_duration - 1.0)

    peak = 0.0
    max_single = 0.0
    window: deque[tuple[float, float]] = deque()
    origin_ts: datetime | None = None
    prev_idx: int | None = None

    def record_sample(val: float, elapsed: float) -> None:
        nonlocal peak
        if window:
            if elapsed < window[-1][0]:
                return
            if abs(elapsed - window[-1][0]) <= 1e-9:
                window[-1] = (elapsed, val)
            else:
                window.append((elapsed, val))
        else:
            window.append((elapsed, val))
        while window and (elapsed - window[0][0]) >= window_duration - 1e-9:
            window.popleft()
        if len(window) >= 2 and (elapsed - window[0][0]) >= min_span - 1e-9:
            avg_val = sum(item[1] for item in window) / len(window)
            if avg_val > peak:
                peak = avg_val

    for idx, val in enumerate(values):
        if not math.isfinite(val) or val < 0.0:
            continue
        ts = timestamps[idx]
        if val > max_single:
            max_single = val
        if origin_ts is None:
            origin_ts = ts
        elapsed = (ts - origin_ts).total_seconds()

        if idx in breaks:
            window.clear()
        elif prev_idx is not None:
            dt = (ts - timestamps[prev_idx]).total_seconds()
            if dt < 0.0:
                continue
            if dt > safe_gap:
                window.clear()
            elif dt > 1.5:
                steps = max(1, int(round(dt)))
                prev_val = values[prev_idx]
                prev_elapsed = (timestamps[prev_idx] - origin_ts).total_seconds()
                if steps > 1:
                    for step in range(1, steps):
                        frac = step / steps
                        record_sample(
                            max(0.0, prev_val + (val - prev_val) * frac),
                            prev_elapsed + dt * frac,
                        )

        record_sample(val, elapsed)
        prev_idx = idx

    return peak if peak > 0.0 else max_single


def _enforce_power_invariants(
    average_power: float | None,
    normalized_power: float | None,
    max_power: float | None,
) -> tuple[float | None, float | None, float | None]:
    if average_power is None or not math.isfinite(average_power) or average_power < 0.0:
        safe_max = max(0.0, max_power) if (max_power is not None and math.isfinite(max_power)) else None
        if normalized_power is not None and math.isfinite(normalized_power) and normalized_power >= 0.0:
            safe_np = min(normalized_power, safe_max) if safe_max is not None else normalized_power
        else:
            safe_np = None
        return None, safe_np, safe_max

    safe_avg = max(0.0, average_power)
    raw_max = max(0.0, max_power) if (max_power is not None and math.isfinite(max_power)) else safe_avg
    safe_max = max(raw_max, safe_avg)
    if normalized_power is not None and math.isfinite(normalized_power) and normalized_power >= 0.0:
        safe_np = min(max(normalized_power, safe_avg), safe_max)
    else:
        safe_np = None
    return safe_avg, safe_np, safe_max


def _martin_instantaneous_power(
    speed_mps: float,
    grade_pct: float,
    altitude_m: float,
    *,
    crr: float = 0.0060,
    cda: float = 0.42,
    mass_kg: float = DEFAULT_RIDER_TOTAL_MASS_KG,
    eta: float = DEFAULT_DRIVETRAIN_EFFICIENCY,
    accel_mps2: float = 0.0,
    kinetic_ref_speed: float | None = None,
) -> float:
    if not math.isfinite(speed_mps) or speed_mps <= 0.0:
        return 0.0
    g = 9.80665
    safe_grade = max(-30.0, min(30.0, grade_pct)) if math.isfinite(grade_pct) else 0.0
    theta = math.atan(safe_grade / 100.0)
    gravity_p = mass_kg * g * speed_mps * math.sin(theta)
    rolling_p = crr * mass_kg * g * speed_mps * math.cos(theta)
    clamped_alt = max(-500.0, min(12_000.0, altitude_m if math.isfinite(altitude_m) else 0.0))
    rho = 1.225 * math.exp(-clamped_alt / 8500.0)
    aero_p = 0.5 * rho * cda * (speed_mps ** 3)
    clamped_acc = max(-2.0, min(1.5, accel_mps2 if math.isfinite(accel_mps2) else 0.0))
    kin_speed = kinetic_ref_speed if (kinetic_ref_speed is not None and kinetic_ref_speed >= 0.0) else speed_mps
    kinetic_p = (mass_kg + 0.15) * clamped_acc * kin_speed
    pedal_p = (gravity_p + rolling_p + aero_p + kinetic_p) / eta
    return max(0.0, min(MAX_VALID_POWER_WATTS, pedal_p)) if math.isfinite(pedal_p) else 0.0


def _estimate_track_powers_martin1998(
    points: list[dict[str, Any]],
    *,
    bike_type: str | None = None,
    total_mass_kg: float = DEFAULT_RIDER_TOTAL_MASS_KG,
    segment_breaks: set[int] | None = None,
) -> list[float]:
    """Estimate realistic cycling powers per track point using VeloPro Martin (1998) calibrated physics."""
    crr, cda = BIKE_PHYSICS_PRESETS.get((bike_type or "road").lower(), BIKE_PHYSICS_PRESETS["road"])
    safe_mass = total_mass_kg if (math.isfinite(total_mass_kg) and 30.0 <= total_mass_kg <= 250.0) else DEFAULT_RIDER_TOTAL_MASS_KG
    breaks = segment_breaks or set()
    powers: list[float] = []
    smoothed_power: float | None = None
    smoothed_accel = 0.0
    prev_speed: float | None = None

    for idx, pt in enumerate(points):
        speed = max(0.0, float(pt.get("speed") or 0.0))
        if idx in breaks:
            smoothed_power = None
            smoothed_accel = 0.0
            prev_speed = None

        dt = 0.0
        if idx > 0 and idx not in breaks:
            dt = (pt["ts"] - points[idx - 1]["ts"]).total_seconds()
            if dt <= 0.0 or dt > OFFLINE_PAUSE_GAP_SECONDS:
                smoothed_power = None
                smoothed_accel = 0.0
                prev_speed = None
                dt = 0.0

        if speed < LIVE_STATIONARY_SPEED_MPS:
            smoothed_power = None
            smoothed_accel = 0.0
            prev_speed = speed
            powers.append(0.0)
            continue

        if prev_speed is not None and dt > 0.0:
            raw_acc = (speed - prev_speed) / dt
            if abs(raw_acc) < 0.04:
                raw_acc = 0.0
            elif prev_speed < LIVE_STATIONARY_SPEED_MPS and (speed - prev_speed) > 1.0:
                raw_acc *= 0.6
            clamped_acc = max(-2.0, min(1.5, raw_acc))
            alpha_a = 1.0 - math.exp(-dt / 1.0)
            smoothed_accel += alpha_a * (clamped_acc - smoothed_accel)
        else:
            smoothed_accel = 0.0

        mid_speed = 0.5 * (prev_speed + speed) if prev_speed is not None else speed
        cadence_val = _sanitize_cadence_value(pt.get("cadence"), allow_zero=True)
        if cadence_val == 0:
            # 0 RPM 停脚滑行立即门控归零，绝不保留 3 秒 EMA 拖尾
            smoothed_power = 0.0
            prev_speed = speed
            powers.append(0.0)
            continue

        raw_p = _martin_instantaneous_power(
            speed_mps=speed,
            grade_pct=float(pt.get("grade") or 0.0),
            altitude_m=float(pt.get("altitude") or 0.0),
            crr=crr,
            cda=cda,
            mass_kg=safe_mass,
            accel_mps2=smoothed_accel,
            kinetic_ref_speed=mid_speed,
        )
        if smoothed_power is None or dt <= 0.0:
            smoothed_power = raw_p
        else:
            alpha_p = 1.0 - math.exp(-dt / 3.0)
            smoothed_power += alpha_p * (raw_p - smoothed_power)
            if raw_p == 0.0 and smoothed_power < 0.05:
                smoothed_power = 0.0
        smoothed_power = max(0.0, smoothed_power)
        prev_speed = speed
        powers.append(round(smoothed_power, 2))
    return powers


def _is_offline_pause_gap(
    prev_pt: dict[str, Any],
    curr_pt: dict[str, Any],
    dt: float,
    *,
    max_gap_seconds: float = OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS,
) -> bool:
    """Shared offline pause-gap predicate aligned 100% with moving_time (dt > 10s & seg_speed < 0.7 m/s)."""
    if dt <= 0.0 or dt > max_gap_seconds:
        return True
    if dt > OFFLINE_PAUSE_GAP_SECONDS:
        prev_dist = prev_pt.get("distance")
        curr_dist = curr_pt.get("distance")
        if prev_dist is not None and curr_dist is not None:
            ds = max(0.0, _finite_float_or_default(curr_dist, 0.0) - _finite_float_or_default(prev_dist, 0.0))
        else:
            ds = max(
                0.0,
                _haversine_meters(
                    _finite_float_or_default(prev_pt.get("lat", prev_pt.get("latitude", 0.0)), 0.0),
                    _finite_float_or_default(prev_pt.get("lon", prev_pt.get("longitude", 0.0)), 0.0),
                    _finite_float_or_default(curr_pt.get("lat", curr_pt.get("latitude", 0.0)), 0.0),
                    _finite_float_or_default(curr_pt.get("lon", curr_pt.get("longitude", 0.0)), 0.0),
                ),
            )
        seg_speed = ds / dt
        if not math.isfinite(seg_speed) or seg_speed < OFFLINE_MOVING_SPEED_MPS:
            return True
    return False


def _compute_mechanical_work(
    points: list[dict[str, Any]],
    powers: list[float],
    *,
    segment_breaks: set[int] | None = None,
    max_gap_seconds: float = OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS,
) -> tuple[float, float]:
    if len(points) != len(powers) or len(points) < 2:
        return 0.0, 0.0
    breaks = segment_breaks or set()
    joules = 0.0
    active_duration = 0.0
    for idx in range(1, len(points)):
        if idx in breaks:
            continue
        dt = (points[idx]["ts"] - points[idx - 1]["ts"]).total_seconds()
        if _is_offline_pause_gap(points[idx - 1], points[idx], dt, max_gap_seconds=max_gap_seconds):
            continue
        cadence_val = _sanitize_cadence_value(points[idx].get("cadence"), allow_zero=True)
        p = 0.0 if cadence_val == 0 else (max(0.0, powers[idx]) if math.isfinite(powers[idx]) else 0.0)
        joules += p * dt
        if p > 0.0 or float(points[idx].get("speed") or 0.0) >= OFFLINE_MOVING_SPEED_MPS:
            active_duration += dt
    return joules, active_duration


def _expand_moving_powers_per_second(
    points: list[dict[str, Any]],
    powers: list[float],
    *,
    segment_breaks: set[int] | None = None,
    max_gap_seconds: float = OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS,
) -> list[float]:
    if len(points) != len(powers) or len(points) < 2:
        return []
    breaks = segment_breaks or set()
    expanded: list[float] = []
    for idx in range(1, len(points)):
        if idx in breaks:
            continue
        dt = (points[idx]["ts"] - points[idx - 1]["ts"]).total_seconds()
        if _is_offline_pause_gap(points[idx - 1], points[idx], dt, max_gap_seconds=max_gap_seconds):
            continue
        cadence_val = _sanitize_cadence_value(points[idx].get("cadence"), allow_zero=True)
        p = 0.0 if cadence_val == 0 else (max(0.0, powers[idx]) if math.isfinite(powers[idx]) else 0.0)
        if not (p > 0.0 or float(points[idx].get("speed") or 0.0) >= OFFLINE_MOVING_SPEED_MPS):
            continue
        secs = min(60, max(1, int(round(dt))))
        expanded.extend([p] * secs)
    return expanded


def _dict_points_to_track_models(points: list[dict[str, Any]]) -> list[TrackPointModel]:
    models: list[TrackPointModel] = []
    for pt in points:
        ts = pt["ts"] if isinstance(pt.get("ts"), datetime) else _parse_utc_datetime(pt.get("timestamp"))
        if ts is None:
            continue
        gear_fields = _sanitize_gear_fields(pt)
        models.append(
            TrackPointModel(
                timestamp=ts,
                latitude=float(pt.get("lat", pt.get("latitude", 0.0))),
                longitude=float(pt.get("lon", pt.get("longitude", 0.0))),
                altitude=float(pt.get("altitude", 0.0)),
                horizontalAccuracy=float(pt.get("horizontalAccuracy", 5.0)),
                speed=float(pt.get("speed", 0.0)),
                heartRate=pt.get("heartRate"),
                estimatedPower=float(pt.get("power", pt.get("estimatedPower", 0.0))),
                powerSource=_sanitize_power_source(pt.get("powerSource")),
                grade=float(pt.get("grade", 0.0)),
                distanceFromStart=float(pt.get("distance", pt.get("distanceFromStart", 0.0))),
                cadence=_sanitize_cadence_value(pt.get("cadence"), allow_zero=True),
                frontGearIndex=gear_fields["frontGearIndex"],
                rearGearIndex=gear_fields["rearGearIndex"],
                frontGearTeeth=gear_fields["frontGearTeeth"],
                rearGearTeeth=gear_fields["rearGearTeeth"],
            )
        )
    return models


def _normalize_raw_track_for_recompute(raw_points: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Convert raw stored JSON track points into normalized internal dicts preserving horizontalAccuracy."""
    normalized, _ = _normalize_raw_track_points_core(
        raw_points,
        clamp_grade=True,
        include_accuracy=True,
    )
    return normalized


def _rebase_segment_distances(points: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Mirror RideCropProcessor.rebaseDistances: start at 0m and enforce monotonic non-decreasing distance."""
    if not points:
        return []
    has_recorded = any(pt["distance"] > 0.0 for pt in points)
    rebased: list[dict[str, Any]] = []
    if has_recorded:
        base_dist = max(0.0, points[0]["distance"])
        prev_dist = 0.0
        for pt in points:
            new_dist = max(prev_dist, max(0.0, pt["distance"] - base_dist))
            prev_dist = new_dist
            rebased.append({**pt, "distance": new_dist})
    else:
        acc = 0.0
        for idx, pt in enumerate(points):
            if idx > 0:
                step = _haversine_meters(
                    points[idx - 1]["lat"],
                    points[idx - 1]["lon"],
                    pt["lat"],
                    pt["lon"],
                )
                if math.isfinite(step) and step > 0.0:
                    acc += step
            rebased.append({**pt, "distance": acc})
    return rebased


def _recompute_ride_metrics(
    points: list[dict[str, Any]],
    *,
    max_hr: int = DEFAULT_MAX_HR,
    rest_hr: int = DEFAULT_REST_HR,
    bike_type: str | None = None,
    total_mass_kg: float = DEFAULT_RIDER_TOTAL_MASS_KG,
    segment_breaks: set[int] | None = None,
    original_active_calories: float | None = None,
    original_points_for_crop: list[dict[str, Any]] | None = None,
    writeback_estimated_power: bool = False,
) -> dict[str, Any]:
    """Recompute complete ride summary metrics from chronological track points (aligned with iOS RideCropProcessor)."""
    if len(points) < 2:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="At least 2 valid track points are required",
        )
    breaks = segment_breaks or set()
    timestamps = [pt["ts"] for pt in points]
    start_dt = timestamps[0]
    end_dt = max(start_dt, timestamps[-1])
    elapsed_time = max(0.0, (end_dt - start_dt).total_seconds())
    total_distance = max(0.0, float(points[-1]["distance"]))

    # 1. Moving time (excluding stationary intervals, >10s pauses, and merged segment breaks; aligned with RideMotionThresholds)
    stationary_threshold = OFFLINE_MOVING_SPEED_MPS
    pause_gap_threshold = OFFLINE_PAUSE_GAP_SECONDS
    moving_time = 0.0
    for idx in range(1, len(points)):
        if idx in breaks:
            continue
        prev = points[idx - 1]
        curr = points[idx]
        dt = (curr["ts"] - prev["ts"]).total_seconds()
        if dt <= 0.0:
            continue
        ds = max(0.0, curr["distance"] - prev["distance"])
        seg_speed = ds / dt
        if not math.isfinite(seg_speed) or seg_speed > MAX_VALID_SPEED_MPS:
            continue
        if dt > pause_gap_threshold and (
            dt > OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS
            or seg_speed < stationary_threshold
        ):
            continue
        has_move_speed = (
            curr["speed"] >= stationary_threshold
            or prev["speed"] >= stationary_threshold
            or seg_speed >= stationary_threshold
        )
        has_meaningful_move = (
            ds > 0.2
            or curr["speed"] >= stationary_threshold
            or prev["speed"] >= stationary_threshold
        )
        if has_move_speed and has_meaningful_move:
            moving_time += dt

    average_moving_speed = (total_distance / moving_time) if moving_time > 0.0 else 0.0

    # 2. 3s sustained peak speed (despiked; unified 15s gap window matching iOS RideCropProcessor & RideAnalyticsProcessor)
    peak_3s_speed = _compute_despiked_3s_peak_speed_mps(
        points,
        gap_threshold_seconds=OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
        segment_breaks=breaks,
    )
    max_speed = max(peak_3s_speed, average_moving_speed)

    # 3. Elevation gain & loss (despiked + 1.8m hysteresis per continuous segment)
    segment_starts = sorted({0, *(b for b in breaks if 0 < b < len(points))})
    segment_bounds = [
        (segment_starts[i], segment_starts[i + 1] if i + 1 < len(segment_starts) else len(points))
        for i in range(len(segment_starts))
    ]
    total_elev_gain = 0.0
    total_elev_loss = 0.0
    for seg_start, seg_end in segment_bounds:
        seg_slice = points[seg_start:seg_end]
        if len(seg_slice) < 2:
            continue
        despiked_alts = _despike_altitudes(
            [p["altitude"] for p in seg_slice],
            [p["distance"] for p in seg_slice],
            [p["ts"] for p in seg_slice],
        )
        gain, loss = _compute_elevation_gain_loss_hysteresis(despiked_alts, hysteresis_meters=1.8)
        total_elev_gain += gain
        total_elev_loss += loss

    # 4. Heart rate (despiked optical spikes, 45s gap cap, pause exclusion, time-weighted average, max, Karvonen HRR Z1~Z5)
    zones = {f"Z{i}": 0.0 for i in range(1, 6)}
    hr_zone_boundaries = _karvonen_zone_boundaries(max_hr, rest_hr)
    hr_weighted_sum = 0.0
    hr_weighted_time = 0.0
    valid_hrs: list[int] = []

    for seg_start, seg_end in segment_bounds:
        seg_hr_indices = [
            i
            for i in range(seg_start, seg_end)
            if points[i]["heartRate"] is not None
        ]
        if not seg_hr_indices:
            continue
        despiked_seg = _despike_heart_rate_samples(
            [(points[i]["ts"], float(points[i]["heartRate"])) for i in seg_hr_indices]
        )
        for _, hr_bpm in despiked_seg:
            valid_hrs.append(int(round(hr_bpm)))
        for j in range(1, len(seg_hr_indices)):
            prev_idx = seg_hr_indices[j - 1]
            curr_idx = seg_hr_indices[j]
            prev_ts, prev_hr = despiked_seg[j - 1]
            curr_ts, _ = despiked_seg[j]
            dt = (curr_ts - prev_ts).total_seconds()
            if _is_hr_pause_span(points, prev_idx, curr_idx, dt):
                continue
            hr_weighted_sum += float(prev_hr) * dt
            hr_weighted_time += dt
            zones[_karvonen_zone_for_boundaries(float(prev_hr), hr_zone_boundaries)] += dt

    if valid_hrs:
        if hr_weighted_time > 0.0:
            average_heart_rate: int | None = int(round(hr_weighted_sum / hr_weighted_time))
        else:
            average_heart_rate = int(round(sum(valid_hrs) / len(valid_hrs)))
            for hr_val in valid_hrs:
                zones[_karvonen_zone_for_boundaries(float(hr_val), hr_zone_boundaries)] += 1.0
        max_heart_rate: int | None = max(max(valid_hrs), average_heart_rate)
    else:
        average_heart_rate = None
        max_heart_rate = None

    # 5. Power & Calories (despiked + mechanical work + 3s sustained peak + Coggan 30s NP + invariants)
    raw_powers = [
        0.0 if _sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0 else pt["power"]
        for pt in points
    ]
    despiked_powers = _despike_series(
        raw_powers,
        timestamps,
        max_reasonable=MAX_VALID_POWER_WATTS,
        gap_threshold_seconds=OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
        segment_breaks=breaks,
    )
    for idx, pt in enumerate(points):
        if _sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0:
            despiked_powers[idx] = 0.0
    work_joules, active_power_duration = _compute_mechanical_work(
        points,
        despiked_powers,
        segment_breaks=breaks,
    )
    has_power_data = any(p > 0.0 for p in despiked_powers)

    effective_powers = despiked_powers
    if not has_power_data:
        # 轨迹缺少预存功率时，真实采用用户同步的车型（Crr/CdA）与人车总重估算物理功率（同步保持 0 RPM 门控）
        est_powers = _estimate_track_powers_martin1998(
            points,
            bike_type=bike_type,
            total_mass_kg=total_mass_kg,
            segment_breaks=breaks,
        )
        if any(p > 0.0 for p in est_powers):
            effective_powers = est_powers
            if writeback_estimated_power:
                for pt, pwr in zip(points, est_powers):
                    pt["power"] = pwr
                    pt["estimatedPower"] = pwr
                    if pt.get("powerSource") != "meter":
                        pt["powerSource"] = "estimated"
            work_joules, active_power_duration = _compute_mechanical_work(
                points,
                effective_powers,
                segment_breaks=breaks,
            )
            has_power_data = True

    if has_power_data:
        if active_power_duration > 0.0:
            raw_avg_power = work_joules / active_power_duration
        else:
            raw_avg_power = sum(effective_powers) / len(effective_powers)
        sustained_peak_power = _compute_3s_sustained_peak(
            effective_powers,
            timestamps,
            gap_threshold_seconds=OFFLINE_SERIES_DESPIKE_GAP_SECONDS,
            window_duration=3.0,
            segment_breaks=breaks,
        )
        per_second_powers = _expand_moving_powers_per_second(
            points,
            effective_powers,
            segment_breaks=breaks,
        )
        raw_np = (
            _compute_normalized_power(per_second_powers)
            if per_second_powers
            else _compute_normalized_power(effective_powers)
        )
        average_power, normalized_power, max_power = _enforce_power_invariants(
            raw_avg_power,
            raw_np if raw_np is not None else raw_avg_power,
            sustained_peak_power,
        )
    else:
        average_power = None
        normalized_power = None
        max_power = None

    # Calories calculation
    if original_active_calories is not None and math.isfinite(original_active_calories) and original_active_calories > 0.0 and original_points_for_crop:
        orig_ts = [pt["ts"] for pt in original_points_for_crop]
        orig_raw_powers = [
            0.0 if _sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0 else pt["power"]
            for pt in original_points_for_crop
        ]
        orig_despiked = _despike_series(
            orig_raw_powers,
            orig_ts,
            max_reasonable=MAX_VALID_POWER_WATTS,
            gap_threshold_seconds=OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS,
        )
        for idx, pt in enumerate(original_points_for_crop):
            if _sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0:
                orig_despiked[idx] = 0.0
        orig_joules, _ = _compute_mechanical_work(original_points_for_crop, orig_despiked)
        if orig_joules > 0.0:
            ratio = min(1.0, max(0.0, work_joules / orig_joules))
            active_calories = original_active_calories * ratio
        else:
            orig_elapsed = max(0.0, (orig_ts[-1] - orig_ts[0]).total_seconds())
            if orig_elapsed > 0.0:
                ratio = min(1.0, max(0.0, elapsed_time / orig_elapsed))
                active_calories = original_active_calories * ratio
            else:
                active_calories = max(0.0, work_joules / 1000.0)
    elif work_joules > 0.0:
        active_calories = work_joules / 1000.0
    else:
        # Physics fallback when track has no power samples at all
        est_powers = _estimate_track_powers_martin1998(
            points,
            bike_type=bike_type,
            total_mass_kg=total_mass_kg,
            segment_breaks=breaks,
        )
        est_joules, _ = _compute_mechanical_work(points, est_powers, segment_breaks=breaks)
        if est_joules > 0.0:
            active_calories = est_joules / 1000.0
        elif any(_sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0 for pt in points):
            active_calories = 0.0
        else:
            active_calories = max(0.0, (total_distance / 1000.0) * 28.0)

    avg_cadence, max_cadence = _summarize_cadence_from_points(points, segment_breaks=breaks)

    return {
        "start_date": format_iso8601_utc(start_dt),
        "end_date": format_iso8601_utc(end_dt),
        "total_distance": round(total_distance, 2),
        "moving_time": round(moving_time, 2),
        "elapsed_time": round(elapsed_time, 2),
        "total_elevation_gain": round(total_elev_gain, 2),
        "total_elevation_loss": round(total_elev_loss, 2),
        "average_moving_speed": round(average_moving_speed, 4),
        "max_speed": round(max_speed, 4),
        "average_heart_rate": average_heart_rate,
        "max_heart_rate": max_heart_rate,
        "average_power": round(average_power, 2) if average_power is not None else None,
        "max_power": round(max_power, 2) if max_power is not None else None,
        "normalized_power_watts": round(normalized_power, 2) if normalized_power is not None else None,
        "active_calories": round(max(0.0, active_calories), 2),
        "heart_rate_zone_seconds": {k: round(v, 2) for k, v in zones.items()},
        "average_cadence": avg_cadence,
        "max_cadence": max_cadence,
    }


def _downsample_normalized_track_points_for_preview(
    norm_points: list[dict[str, Any]],
    max_points: int = 600,
) -> list[dict[str, Any]]:
    """Downsample normalized track points for admin detail preview using the exact same index space as admin_crop_ride."""
    total = len(norm_points)
    if total == 0:
        return []
    safe_max = max(2, min(5000, max_points))
    if total <= safe_max:
        indices = list(range(total))
    else:
        indices = [0]
        step = (total - 1) / float(safe_max - 1)
        last_added = 0
        for i in range(1, safe_max - 1):
            idx = int(round(i * step))
            if idx > last_added and idx < total - 1:
                indices.append(idx)
                last_added = idx
        indices.append(total - 1)

    preview: list[dict[str, Any]] = []
    for idx in indices:
        pt = norm_points[idx]
        ts = pt.get("ts")
        ts_str = format_iso8601_utc_millis(ts) if isinstance(ts, datetime) else pt.get("timestamp")
        cad_val = _sanitize_cadence_value(pt.get("cadence"), allow_zero=True)
        pwr_val = 0.0 if cad_val == 0 else float(pt.get("power", pt.get("estimatedPower", 0.0)) or 0.0)
        preview_item: dict[str, Any] = {
            "index": idx,
            "timestamp": ts_str,
            "latitude": pt.get("lat", pt.get("latitude")),
            "longitude": pt.get("lon", pt.get("longitude")),
            "altitude": pt.get("altitude", 0.0),
            "speed": pt.get("speed", 0.0),
            "heartRate": pt.get("heartRate"),
            "cadence": cad_val,
            "estimatedPower": pwr_val,
            "grade": pt.get("grade", 0.0),
            "distanceFromStart": pt.get("distance", pt.get("distanceFromStart", 0.0)),
        }
        if pt.get("powerSource") == "meter":
            preview_item["powerSource"] = "meter"
        gear_fields = _sanitize_gear_fields(pt)
        for gear_key, gear_val in gear_fields.items():
            if gear_val is not None:
                preview_item[gear_key] = gear_val
        preview.append(preview_item)
    return preview


def _make_safe_gpx_filename(title: str, start_date_iso: str) -> str:
    dt = _parse_utc_datetime(start_date_iso) or datetime.now(timezone.utc)
    date_part = dt.astimezone(timezone(timedelta(hours=8))).strftime("%Y%m%d")
    cleaned = re.sub(r'[\\/:*?"<>|\x00-\x1f]+', "_", title.strip())
    cleaned = cleaned.replace("..", "_").strip(" ._")
    cleaned = re.sub(r"_{2,}", "_", cleaned)
    if len(cleaned) > 50:
        cleaned = cleaned[:50].strip(" ._")
    if not cleaned:
        cleaned = "ride"
    return f"VeloPro_{date_part}_{cleaned}.gpx"


def _build_gpx_1_1_xml(
    title: str,
    start_date_iso: str,
    raw_points: list[dict[str, Any]],
) -> bytes:
    """Generate standard GPX 1.1 XML matching iOS GPXExporter.swift (<gpxtpx:hr> & <power>)."""
    valid_points: list[dict[str, Any]] = []
    for pt in raw_points:
        if not isinstance(pt, dict):
            continue
        lat = _safe_float(pt.get("latitude"))
        lon = _safe_float(pt.get("longitude"))
        ts = _parse_utc_datetime(pt.get("timestamp"))
        if lat is None or lon is None or ts is None or abs(lat) > 90.0 or abs(lon) > 180.0:
            continue
        valid_points.append({**pt, "_lat": lat, "_lon": lon, "_ts": ts})

    if not valid_points:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Ride has no valid track points for GPX export",
        )

    resolved_title = title.strip() or "骑行"
    escaped_title = xml_escape(resolved_title, {'"': "&quot;", "'": "&apos;"})
    meta_dt = _parse_utc_datetime(start_date_iso) or valid_points[0]["_ts"]
    metadata_time = format_iso8601_utc(meta_dt)

    gpx_ns = "http://www.topografix.com/GPX/1/1"
    xsi_ns = "http://www.w3.org/2001/XMLSchema-instance"
    gpxtpx_ns = "http://www.garmin.com/xmlschemas/TrackPointExtension/v1"

    parts = [
        '<?xml version="1.0" encoding="UTF-8"?>\n',
        f'<gpx version="1.1" creator="VeloPro" '
        f'xmlns="{gpx_ns}" '
        f'xmlns:xsi="{xsi_ns}" '
        f'xmlns:gpxtpx="{gpxtpx_ns}" '
        f'xsi:schemaLocation="{gpx_ns} http://www.topografix.com/GPX/1/1/gpx.xsd '
        f'{gpxtpx_ns} https://www8.garmin.com/xmlschemas/TrackPointExtensionv1.xsd">\n',
        "  <metadata>\n",
        f"    <name>{escaped_title}</name>\n",
        f"    <time>{metadata_time}</time>\n",
        "  </metadata>\n",
        "  <trk>\n",
        f"    <name>{escaped_title}</name>\n",
        "    <type>cycling</type>\n",
        "    <trkseg>\n",
    ]

    for pt in valid_points:
        lat_str = f'{pt["_lat"]:.7f}'
        lon_str = f'{pt["_lon"]:.7f}'
        alt = _safe_float(pt.get("altitude"))
        ele_str = f"{alt if alt is not None else 0.0:.1f}"
        time_str = format_iso8601_utc_millis(pt["_ts"])
        raw_hr = _safe_float(pt.get("heartRate"))
        hr_int = int(round(raw_hr)) if (raw_hr is not None and float(MIN_VALID_HR_BPM) <= raw_hr <= float(MAX_VALID_HR_BPM)) else None
        cad_int = _sanitize_cadence_value(pt.get("cadence"), allow_zero=True)
        raw_pwr = _safe_float(pt.get("estimatedPower"))
        power_watts = 0 if cad_int == 0 else (int(round(max(0.0, raw_pwr))) if raw_pwr is not None else 0)

        parts.append(f'      <trkpt lat="{lat_str}" lon="{lon_str}">\n')
        parts.append(f"        <ele>{ele_str}</ele>\n")
        parts.append(f"        <time>{time_str}</time>\n")
        parts.append("        <extensions>\n")
        if (hr_int is not None and hr_int > 0) or cad_int is not None:
            parts.append("          <gpxtpx:TrackPointExtension>\n")
            if hr_int is not None and hr_int > 0:
                parts.append(f"            <gpxtpx:hr>{hr_int}</gpxtpx:hr>\n")
            if cad_int is not None:
                parts.append(f"            <gpxtpx:cad>{cad_int}</gpxtpx:cad>\n")
            parts.append("          </gpxtpx:TrackPointExtension>\n")
        parts.append(f"          <power>{power_watts}</power>\n")
        parts.append("        </extensions>\n")
        parts.append("      </trkpt>\n")

    parts.extend([
        "    </trkseg>\n",
        "  </trk>\n",
        "</gpx>\n",
    ])
    return "".join(parts).encode("utf-8")


def _xml_local_name(tag: str) -> str:
    if "}" in tag:
        return tag.rsplit("}", 1)[-1].lower()
    if ":" in tag:
        return tag.rsplit(":", 1)[-1].lower()
    return tag.lower()


def _parse_gpx_xml_to_points(
    xml_bytes: bytes,
    *,
    bike_type: str | None = None,
    total_mass_kg: float = DEFAULT_RIDER_TOTAL_MASS_KG,
) -> tuple[str | None, list[dict[str, Any]], set[int]]:
    """Parse GPX 1.1 XML via stdlib ElementTree into normalized track points + segment_breaks."""
    if not xml_bytes or not xml_bytes.strip():
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Empty GPX content")
    if len(xml_bytes) > MAX_GPX_UPLOAD_BYTES:
        raise HTTPException(status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE, detail="GPX file too large")

    # Guard against XML entity expansion / XXE attacks across the full payload and via Expat parser hooks
    if re.search(rb"<!\s*(?:DOCTYPE|ENTITY)\b", xml_bytes, re.IGNORECASE):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="GPX XML containing DOCTYPE or ENTITY declarations is not allowed",
        )

    class _DisallowedXmlDeclError(ValueError):
        pass

    def _reject_xml_decl(*_args: Any, **_kwargs: Any) -> Any:
        raise _DisallowedXmlDeclError("GPX XML containing DOCTYPE or ENTITY declarations is not allowed")

    parser = ET.XMLParser()
    expat_parser = getattr(parser, "parser", None)
    if expat_parser is not None:
        expat_parser.StartDoctypeDeclHandler = _reject_xml_decl
        expat_parser.EntityDeclHandler = _reject_xml_decl
        expat_parser.UnparsedEntityDeclHandler = _reject_xml_decl
        expat_parser.ExternalEntityRefHandler = _reject_xml_decl

    try:
        root = ET.fromstring(xml_bytes, parser=parser)
    except _DisallowedXmlDeclError as exc:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=str(exc),
        ) from exc
    except ET.ParseError as exc:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Invalid GPX XML: {exc}",
        ) from exc

    if _xml_local_name(root.tag) != "gpx":
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Root XML element must be <gpx>",
        )

    detected_title: str | None = None
    for child in root:
        cname = _xml_local_name(child.tag)
        if cname == "metadata" and detected_title is None:
            for mchild in child:
                if _xml_local_name(mchild.tag) == "name" and mchild.text and mchild.text.strip():
                    detected_title = mchild.text.strip()
                    break
        elif cname == "trk":
            for tchild in child:
                if _xml_local_name(tchild.tag) == "name" and tchild.text and tchild.text.strip():
                    detected_title = tchild.text.strip()
                    break

    raw_segments: list[list[dict[str, Any]]] = []
    has_explicit_power = False

    def extract_trkpt(elem: ET.Element, last_alt: float) -> tuple[dict[str, Any] | None, float]:
        nonlocal has_explicit_power
        lat = _safe_float(elem.attrib.get("lat"))
        lon = _safe_float(elem.attrib.get("lon"))
        if lat is None or lon is None or abs(lat) > 90.0 or abs(lon) > 180.0:
            return None, last_alt

        ele_val: float | None = None
        ts_val: datetime | None = None
        hr_val: int | None = None
        cad_val: int | None = None
        pwr_val: float | None = None

        for child in elem:
            tag = _xml_local_name(child.tag)
            if tag == "ele":
                ele_val = _safe_float(child.text)
            elif tag == "time":
                ts_val = _parse_utc_datetime(child.text)
            elif tag == "extensions":
                for ext in child.iter():
                    ext_tag = _xml_local_name(ext.tag)
                    if ext_tag in {"hr", "heartrate"} and ext.text:
                        num = _safe_float(ext.text.strip())
                        if num is not None and float(MIN_VALID_HR_BPM) <= num <= float(MAX_VALID_HR_BPM):
                            hr_val = int(round(num))
                    elif ext_tag in {"cad", "cadence"} and ext.text:
                        cad_parsed = _sanitize_cadence_value(ext.text.strip(), allow_zero=True)
                        if cad_parsed is not None:
                            cad_val = cad_parsed
                    elif ext_tag in {"power", "watts", "powerinwatts"} and ext.text:
                        num = _safe_float(ext.text.strip())
                        if num is not None and 0.0 <= num <= MAX_VALID_POWER_WATTS:
                            pwr_val = num

        if ts_val is None:
            return None, last_alt
        if ele_val is not None:
            last_alt = ele_val
        else:
            ele_val = last_alt

        if cad_val == 0:
            gated_power = 0.0
        else:
            gated_power = pwr_val if pwr_val is not None else 0.0
            if gated_power > 0.0:
                has_explicit_power = True

        return (
            {
                "ts": ts_val,
                "lat": lat,
                "lon": lon,
                "altitude": ele_val,
                "horizontalAccuracy": 5.0,
                "speed": 0.0,
                "heartRate": hr_val,
                "cadence": cad_val,
                "power": gated_power,
                "grade": 0.0,
                "distance": 0.0,
            },
            last_alt,
        )

    last_alt = 0.0
    for trkseg in root.iter():
        if _xml_local_name(trkseg.tag) != "trkseg":
            continue
        seg_pts: list[dict[str, Any]] = []
        for idx, pt_elem in enumerate(trkseg):
            if _xml_local_name(pt_elem.tag) != "trkpt":
                continue
            parsed_pt, last_alt = extract_trkpt(pt_elem, last_alt)
            if parsed_pt is not None:
                parsed_pt["orig_idx"] = idx
                seg_pts.append(parsed_pt)
        if seg_pts:
            seg_pts.sort(key=lambda item: (item["ts"], item["orig_idx"]))
            raw_segments.append(seg_pts)

    if not raw_segments:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="GPX contains no valid track points with timestamps",
        )

    raw_segments.sort(key=lambda seg: seg[0]["ts"])

    merged_points: list[dict[str, Any]] = []
    segment_breaks: set[int] = set()
    cum_dist = 0.0

    for seg_idx, seg_pts in enumerate(raw_segments):
        if seg_idx > 0 and merged_points:
            last_ts = merged_points[-1]["ts"]
            seg_pts = [p for p in seg_pts if p["ts"] >= last_ts]
            if not seg_pts:
                continue
            segment_breaks.add(len(merged_points))

        for pt_idx, pt in enumerate(seg_pts):
            if pt_idx > 0:
                prev_pt = seg_pts[pt_idx - 1]
                step = _haversine_meters(prev_pt["lat"], prev_pt["lon"], pt["lat"], pt["lon"])
                dt = (pt["ts"] - prev_pt["ts"]).total_seconds()
                if math.isfinite(step) and step > 0.0:
                    # Reject extreme single-step GPS teleports (> 45 m/s)
                    if dt > 0.0 and (step / dt) <= 45.0:
                        cum_dist += step
                    elif dt <= 0.0 and step <= 50.0:
                        cum_dist += step
                if dt > 0.0:
                    raw_spd = step / dt if math.isfinite(step) else 0.0
                    pt["speed"] = min(MAX_VALID_SPEED_MPS, max(0.0, raw_spd))
                else:
                    pt["speed"] = prev_pt["speed"]
            pt["distance"] = cum_dist
            merged_points.append(pt)

    if len(merged_points) < 2:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="GPX must contain at least 2 valid track points",
        )

    # Backfill first point speed in each segment
    seg_starts = sorted({0, *segment_breaks})
    for s_idx in seg_starts:
        if s_idx + 1 < len(merged_points) and (s_idx + 1) not in segment_breaks:
            if merged_points[s_idx]["speed"] <= 0.05 and merged_points[s_idx + 1]["speed"] > 0.05:
                merged_points[s_idx]["speed"] = merged_points[s_idx + 1]["speed"]

    # Compute 30m sliding-window grade per segment
    for i in range(len(seg_starts)):
        s_start = seg_starts[i]
        s_end = seg_starts[i + 1] if i + 1 < len(seg_starts) else len(merged_points)
        left = s_start
        for right in range(s_start, s_end):
            while left < right and (merged_points[right]["distance"] - merged_points[left]["distance"]) > 30.0:
                left += 1
            ds = merged_points[right]["distance"] - merged_points[left]["distance"]
            if ds >= 15.0 and merged_points[right]["speed"] >= OFFLINE_MOVING_SPEED_MPS:
                de = merged_points[right]["altitude"] - merged_points[left]["altitude"]
                merged_points[right]["grade"] = round(max(-30.0, min(30.0, (de / ds) * 100.0)), 2)
            else:
                merged_points[right]["grade"] = 0.0

    # If GPX had no explicit <power>, estimate realistic power via Martin (1998)
    if not has_explicit_power:
        est_powers = _estimate_track_powers_martin1998(
            merged_points,
            bike_type=bike_type,
            total_mass_kg=total_mass_kg,
            segment_breaks=segment_breaks,
        )
        for pt, pwr in zip(merged_points, est_powers):
            pt["power"] = pwr

    return detected_title, merged_points, segment_breaks


# MARK: - Admin Pydantic Models


class AdminLoginRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    password: str


class AdminLoginResponse(BaseModel):
    authenticated: bool
    expiresAt: str


class AdminSessionResponse(BaseModel):
    authenticated: bool
    expiresAt: str | None = None
    authMethod: str | None = None


class AdminUserProfileModel(BaseModel):
    maxHr: int
    restHr: int
    maxHrLocked: bool = False
    restHrLocked: bool = False
    bikeType: str | None = None
    riderWeightKg: float | None = None
    bikeWeightKg: float | None = None
    cadenceSensorName: str | None = None
    cadenceSensorBattery: int | None = None
    cadenceSensorBatteryUpdatedAt: str | None = None
    di2DeviceName: str | None = None
    di2Battery: int | None = None
    di2BatteryUpdatedAt: str | None = None
    di2Drivetrain: dict[str, Any] | None = None
    hasCustomHr: bool = False
    updatedAt: str | None = None


class AdminUserDetail(BaseModel):
    userId: str
    alias: str = ""
    tagColor: str = ADMIN_DEFAULT_TAG_COLOR
    rideCount: int = 0
    totalDistanceKm: float = 0.0
    totalElevationGainM: float = 0.0
    weeklyKm: list[float] = Field(default_factory=lambda: [0.0] * 12)
    lastRideAt: str | None = None
    diskUsageMb: float = 0.0
    diskUsageBytes: int = 0
    userProfile: AdminUserProfileModel
    ignoredHealthKitCount: int = 0
    aiReportCount: int = 0


class AdminUsersListResponse(BaseModel):
    users: list[AdminUserDetail]


class AdminUserPatchRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    alias: str | None = None
    tagColor: str | None = None
    maxHr: int | None = None
    restHr: int | None = None
    maxHrLocked: bool | None = None
    restHrLocked: bool | None = None
    bikeType: str | None = None
    riderWeightKg: float | None = None
    bikeWeightKg: float | None = None
    di2Drivetrain: dict[str, Any] | None = None

    @field_validator("di2Drivetrain")
    @classmethod
    def _validate_admin_drivetrain_finite(cls, value: Any) -> Any:
        return _assert_finite_nested(value)


class AdminRideSummaryItem(RideSummaryResponse):
    hasAiReport: bool = False


class AdminRideListResponse(BaseModel):
    userId: str
    total: int
    rides: list[AdminRideSummaryItem]


class AdminRideDetailResponse(BaseModel):
    ride: RideSummaryResponse
    totalTrackPointCount: int
    previewTrackPoints: list[dict[str, Any]]
    aiReport: RideAnalysisReportResponse | None = None
    gearUsage: dict[str, Any] | None = None


class AdminRidePatchRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    title: str | None = None
    locationName: str | None = None
    startDate: datetime | None = None
    endDate: datetime | None = None
    totalDistance: float | None = None
    movingTime: float | None = None
    elapsedTime: float | None = None
    totalElevationGain: float | None = None
    totalElevationLoss: float | None = None
    averageMovingSpeed: float | None = None
    maxSpeed: float | None = None
    averageHeartRate: int | None = None
    maxHeartRate: int | None = None
    averagePower: float | None = None
    maxPower: float | None = None
    normalizedPowerWatts: float | None = None
    activeCalories: float | None = None
    averageCadence: int | None = None
    maxCadence: int | None = None


class AdminRideCopyRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    sourceUserId: str
    sourceRideId: str
    targetUserId: str
    clearHeartRate: bool = True
    customTitle: str | None = None


class AdminRideCopyResponse(BaseModel):
    sourceUserId: str
    sourceRideId: str
    targetUserId: str
    ride: RideSummaryResponse


class AdminRideMergeRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    rideIds: list[str]
    newTitle: str | None = None
    deleteOriginals: bool = False


class AdminRideMergeResponse(BaseModel):
    userId: str
    mergedFrom: list[str]
    deletedOriginals: bool
    ride: RideSummaryResponse


class AdminRideCropRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    startIndex: int
    endIndex: int


class AdminRideCropResponse(BaseModel):
    userId: str
    ride: RideSummaryResponse
    originalPointCount: int
    croppedPointCount: int


class AdminImportGpxResponse(BaseModel):
    userId: str
    ride: RideSummaryResponse
    importedPointCount: int


class AdminBackupFileItem(BaseModel):
    filename: str
    sizeBytes: int
    sizeMb: float
    modifiedAt: str


class AdminUserBackupsItem(BaseModel):
    userId: str
    alias: str
    files: list[AdminBackupFileItem]


class AdminSystemResponse(BaseModel):
    serverVersion: str
    serverTimeUtc: str
    totalDiskUsageBytes: int
    totalDiskUsageMb: float
    userCount: int
    totalRideCount: int
    aiQueueStatus: dict[str, Any]
    recentAuditLogs: list[dict[str, Any]]
    backups: list[AdminUserBackupsItem]


def _build_admin_user_detail(user_id: str, meta_map: dict[str, dict[str, str]] | None = None) -> AdminUserDetail:
    paths = get_user_storage_paths(user_id)
    meta = (meta_map or {}).get(user_id) if meta_map is not None else get_user_meta(user_id)
    if meta is None:
        meta = {"alias": "", "tagColor": ADMIN_DEFAULT_TAG_COLOR}

    ride_count = 0
    total_distance_km = 0.0
    total_elev_gain_m = 0.0
    weekly_km = [0.0] * 12
    last_ride_at: str | None = None
    ignored_hk_count = 0
    ai_report_count = 0
    profile_dict: dict[str, Any] = {
        "max_hr": DEFAULT_MAX_HR,
        "rest_hr": DEFAULT_REST_HR,
        "max_hr_locked": False,
        "rest_hr_locked": False,
        "bike_type": None,
        "rider_weight_kg": None,
        "bike_weight_kg": None,
        "cadence_sensor_name": None,
        "cadence_sensor_battery": None,
        "cadence_sensor_battery_updated_at": None,
        "di2_device_name": None,
        "di2_battery": None,
        "di2_battery_updated_at": None,
        "di2_drivetrain": None,
        "has_custom_hr": False,
        "updated_at": None,
    }

    if paths.db_path.exists():
        try:
            ensure_user_storage_ready(user_id)
            with get_user_db(paths) as conn:
                agg = conn.execute(
                    """
                    SELECT COUNT(*) AS cnt,
                           COALESCE(SUM(total_distance), 0.0) AS sum_dist,
                           COALESCE(SUM(total_elevation_gain), 0.0) AS sum_elev,
                           MAX(start_date) AS last_start
                    FROM rides;
                    """
                ).fetchone()
                if agg is not None:
                    ride_count = int(agg["cnt"] or 0)
                    raw_sum_dist = _safe_float(agg["sum_dist"])
                    raw_sum_elev = _safe_float(agg["sum_elev"])
                    if raw_sum_dist is None or raw_sum_elev is None:
                        dist_acc = 0.0
                        elev_acc = 0.0
                        for r_num in conn.execute(
                            "SELECT total_distance, total_elevation_gain FROM rides;"
                        ).fetchall():
                            dist_acc += max(0.0, _finite_float_or_default(r_num["total_distance"], 0.0))
                            elev_acc += max(0.0, _finite_float_or_default(r_num["total_elevation_gain"], 0.0))
                        raw_sum_dist = dist_acc
                        raw_sum_elev = elev_acc
                    total_distance_km = round(max(0.0, raw_sum_dist) / 1000.0, 2)
                    total_elev_gain_m = round(max(0.0, raw_sum_elev), 1)
                    last_ride_at = str(agg["last_start"]) if agg["last_start"] else None

                weekly_km = _compute_weekly_km_12w(conn)
                profile_dict = _load_user_profile(conn)

                hk_row = conn.execute("SELECT COUNT(*) FROM ignored_healthkit_uuids;").fetchone()
                if hk_row is not None:
                    ignored_hk_count = int(hk_row[0] or 0)

                rep_row = conn.execute(
                    "SELECT COUNT(*) FROM ride_ai_reports WHERE schema_version = ?;",
                    (REPORT_SCHEMA_VERSION,),
                ).fetchone()
                if rep_row is not None:
                    ai_report_count = int(rep_row[0] or 0)
        except sqlite3.Error:
            logger.warning("Failed to gather admin stats for user %s", user_id)

    disk_bytes = _compute_directory_size_bytes(paths.root_dir)
    disk_mb = round(disk_bytes / (1024.0 * 1024.0), 3)

    return AdminUserDetail(
        userId=user_id,
        alias=meta.get("alias", ""),
        tagColor=meta.get("tagColor", ADMIN_DEFAULT_TAG_COLOR),
        rideCount=ride_count,
        totalDistanceKm=total_distance_km,
        totalElevationGainM=total_elev_gain_m,
        weeklyKm=weekly_km,
        lastRideAt=last_ride_at,
        diskUsageMb=disk_mb,
        diskUsageBytes=disk_bytes,
        userProfile=AdminUserProfileModel(
            maxHr=int(profile_dict["max_hr"]),
            restHr=int(profile_dict["rest_hr"]),
            maxHrLocked=bool(profile_dict.get("max_hr_locked", False)),
            restHrLocked=bool(profile_dict.get("rest_hr_locked", False)),
            bikeType=profile_dict["bike_type"],
            riderWeightKg=profile_dict.get("rider_weight_kg"),
            bikeWeightKg=profile_dict.get("bike_weight_kg"),
            cadenceSensorName=profile_dict.get("cadence_sensor_name"),
            cadenceSensorBattery=profile_dict.get("cadence_sensor_battery"),
            cadenceSensorBatteryUpdatedAt=profile_dict.get("cadence_sensor_battery_updated_at"),
            di2DeviceName=profile_dict.get("di2_device_name"),
            di2Battery=profile_dict.get("di2_battery"),
            di2BatteryUpdatedAt=profile_dict.get("di2_battery_updated_at"),
            di2Drivetrain=profile_dict.get("di2_drivetrain"),
            hasCustomHr=bool(profile_dict["has_custom_hr"]),
            updatedAt=profile_dict.get("updated_at"),
        ),
        ignoredHealthKitCount=ignored_hk_count,
        aiReportCount=ai_report_count,
    )


# MARK: - Admin Auth Endpoints


@app.post("/api/admin/login", response_model=AdminLoginResponse)
async def admin_login(
    body: AdminLoginRequest,
    request: Request,
    response: Response,
) -> AdminLoginResponse:
    expected_password = get_admin_password()
    if not expected_password:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Admin authentication is not configured",
        )
    verify_admin_csrf(request)

    client_ip = _get_client_ip(request)
    _check_admin_login_rate_limit(client_ip)

    candidate = body.password.strip() if isinstance(body.password, str) else ""
    if not candidate or not hmac.compare_digest(candidate, expected_password):
        _record_admin_login_failure(client_ip)
        delay = _get_admin_login_fail_delay()
        if delay > 0.0:
            await asyncio.sleep(delay)
        await asyncio.to_thread(append_admin_audit_log, "login_failed", detail=f"ip={client_ip}")
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid admin password",
        )

    _clear_admin_login_failures(client_ip)
    token, expires_at = create_admin_session_token(ADMIN_SESSION_TTL_SECONDS)
    cookie_secure = _resolve_admin_cookie_secure(request)
    response.set_cookie(
        key=ADMIN_SESSION_COOKIE_NAME,
        value=token,
        max_age=ADMIN_SESSION_TTL_SECONDS,
        httponly=True,
        samesite="strict",
        secure=cookie_secure,
        path="/",
    )
    await asyncio.to_thread(append_admin_audit_log, "login_success", detail=f"ip={client_ip}")
    return AdminLoginResponse(authenticated=True, expiresAt=expires_at)


@app.post("/api/admin/logout")
def admin_logout(
    request: Request,
    response: Response,
    admin_session: Annotated[str | None, Cookie(alias=ADMIN_SESSION_COOKIE_NAME)] = None,
    x_admin_token: Annotated[str | None, Header(alias="X-Admin-Token")] = None,
) -> dict[str, Any]:
    verify_admin_csrf(request)
    authenticated, _, _ = _resolve_admin_auth_context(admin_session, x_admin_token)
    _revoke_admin_session_token(admin_session)
    _revoke_admin_session_token(x_admin_token)
    response.delete_cookie(
        key=ADMIN_SESSION_COOKIE_NAME,
        path="/",
        httponly=True,
        samesite="strict",
        secure=_resolve_admin_cookie_secure(request),
    )
    if authenticated:
        append_admin_audit_log("logout")
    return {"authenticated": False, "status": "logged_out"}


@app.get("/api/admin/session", response_model=AdminSessionResponse)
def admin_session_status(
    admin_session: Annotated[str | None, Cookie(alias=ADMIN_SESSION_COOKIE_NAME)] = None,
    x_admin_token: Annotated[str | None, Header(alias="X-Admin-Token")] = None,
) -> AdminSessionResponse:
    authenticated, method, expires_at = _resolve_admin_auth_context(admin_session, x_admin_token)
    return AdminSessionResponse(
        authenticated=authenticated,
        expiresAt=expires_at,
        authMethod=method,
    )


# MARK: - Admin Users Management Endpoints


@app.get(
    "/api/admin/users",
    response_model=AdminUsersListResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_list_users() -> AdminUsersListResponse:
    meta_map = get_all_user_meta()
    users = [_build_admin_user_detail(uid, meta_map) for uid in list_existing_user_ids()]
    return AdminUsersListResponse(users=users)


@app.get(
    "/api/admin/users/{user_id}",
    response_model=AdminUserDetail,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_get_user(user_id: str) -> AdminUserDetail:
    paths = ensure_existing_user_paths(user_id)
    return _build_admin_user_detail(paths.user_id)


@app.patch(
    "/api/admin/users/{user_id}",
    response_model=AdminUserDetail,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_patch_user(
    user_id: str,
    body: AdminUserPatchRequest,
) -> AdminUserDetail:
    paths = ensure_existing_user_paths(user_id)
    fields = body.model_fields_set

    if "alias" in fields or "tagColor" in fields:
        upsert_user_meta(
            paths.user_id,
            alias=body.alias if "alias" in fields else None,
            tag_color=body.tagColor if "tagColor" in fields else None,
        )

    profile_patch_fields = (
        "maxHr",
        "restHr",
        "maxHrLocked",
        "restHrLocked",
        "bikeType",
        "riderWeightKg",
        "bikeWeightKg",
        "di2Drivetrain",
    )
    if any(k in fields for k in profile_patch_fields):
        if "maxHr" in fields and body.maxHr is not None and not (MIN_VALID_MAX_HR_BPM <= body.maxHr <= MAX_VALID_MAX_HR_BPM):
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail=f"maxHr must be between {MIN_VALID_MAX_HR_BPM} and {MAX_VALID_MAX_HR_BPM}",
            )
        if "restHr" in fields and body.restHr is not None and not (MIN_VALID_REST_HR <= body.restHr <= MAX_VALID_REST_HR):
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail=f"restHr must be between {MIN_VALID_REST_HR} and {MAX_VALID_REST_HR}",
            )
        if "riderWeightKg" in fields and body.riderWeightKg is not None:
            if not math.isfinite(body.riderWeightKg) or not (30.0 <= body.riderWeightKg <= 200.0):
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="riderWeightKg must be between 30.0 and 200.0",
                )
        if "bikeWeightKg" in fields and body.bikeWeightKg is not None:
            if not math.isfinite(body.bikeWeightKg) or not (3.0 <= body.bikeWeightKg <= 50.0):
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="bikeWeightKg must be between 3.0 and 50.0",
                )
        cleaned_bike: str | None = None
        if "bikeType" in fields and body.bikeType is not None and body.bikeType.strip():
            candidate = body.bikeType.strip().lower()
            if candidate not in VALID_BIKE_TYPES:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="bikeType must be one of road/gravel/mountain/commuter",
                )
            cleaned_bike = candidate

        cleaned_drivetrain: dict[str, Any] | None = None
        if "di2Drivetrain" in fields and body.di2Drivetrain is not None:
            cleaned_drivetrain = _sanitize_di2_drivetrain(body.di2Drivetrain)
            if cleaned_drivetrain is None:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="Invalid di2Drivetrain configuration",
                )

        with _write_transaction(paths) as conn:
            existing = conn.execute(
                "SELECT * FROM user_profile WHERE id = 1;"
            ).fetchone()
            cur = _read_user_profile_row_fields(existing)

            new_max = body.maxHr if "maxHr" in fields else cur["max_hr"]
            new_rest = body.restHr if "restHr" in fields else cur["rest_hr"]
            if "maxHrLocked" in fields and body.maxHrLocked is not None:
                new_max_locked = bool(body.maxHrLocked)
            elif "maxHr" in fields and body.maxHr is not None:
                new_max_locked = True
            else:
                new_max_locked = cur["max_hr_locked"]

            if "restHrLocked" in fields and body.restHrLocked is not None:
                new_rest_locked = bool(body.restHrLocked)
            elif "restHr" in fields and body.restHr is not None:
                new_rest_locked = True
            else:
                new_rest_locked = cur["rest_hr_locked"]

            new_bike = cleaned_bike if "bikeType" in fields else cur["bike_type"]
            new_rider_wt = (
                round(float(body.riderWeightKg), 1)
                if "riderWeightKg" in fields and body.riderWeightKg is not None
                else (None if "riderWeightKg" in fields else cur["rider_weight_kg"])
            )
            new_bike_wt = (
                round(float(body.bikeWeightKg), 1)
                if "bikeWeightKg" in fields and body.bikeWeightKg is not None
                else (None if "bikeWeightKg" in fields else cur["bike_weight_kg"])
            )
            new_di2_drivetrain = (
                cleaned_drivetrain
                if "di2Drivetrain" in fields and body.di2Drivetrain is not None
                else (None if "di2Drivetrain" in fields else cur["di2_drivetrain"])
            )

            eff_max = new_max if new_max is not None else DEFAULT_MAX_HR
            eff_rest = new_rest if new_rest is not None else DEFAULT_REST_HR
            if eff_rest > eff_max - MIN_HR_RESERVE_SPREAD_BPM:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail=f"restHr must be at least {MIN_HR_RESERVE_SPREAD_BPM} bpm lower than maxHr",
                )

            bumped_updated_at = (
                _bump_updated_at_iso(cur["updated_at"]) if cur["updated_at"] else utc_now_iso()
            )
            _upsert_user_profile_row(
                conn,
                {
                    **cur,
                    "max_hr": new_max,
                    "rest_hr": new_rest,
                    "max_hr_locked": 1 if new_max_locked else 0,
                    "rest_hr_locked": 1 if new_rest_locked else 0,
                    "bike_type": new_bike,
                    "rider_weight_kg": new_rider_wt,
                    "bike_weight_kg": new_bike_wt,
                    "di2_drivetrain_json": _serialize_di2_drivetrain(new_di2_drivetrain),
                    "updated_at": bumped_updated_at,
                },
            )
        schedule_rolling_backup_if_needed(paths)

    append_admin_audit_log(
        "update_user",
        target_user_id=paths.user_id,
        detail=f"fields={','.join(sorted(fields))}",
    )
    return _build_admin_user_detail(paths.user_id)


@app.delete(
    "/api/admin/users/{user_id}/ignored-healthkit",
    dependencies=[Depends(verify_admin_auth)],
)
def admin_clear_user_ignored_healthkit(user_id: str) -> dict[str, Any]:
    paths = ensure_existing_user_paths(user_id)
    with get_user_db(paths) as conn:
        cursor = conn.execute("DELETE FROM ignored_healthkit_uuids;")
        cleared_count = int(cursor.rowcount or 0)
        conn.commit()
    schedule_rolling_backup_if_needed(paths)
    append_admin_audit_log(
        "clear_ignored_healthkit",
        target_user_id=paths.user_id,
        detail=f"cleared={cleared_count}",
    )
    return {"status": "cleared", "userId": paths.user_id, "clearedCount": cleared_count}


@app.delete(
    "/api/admin/users/{user_id}",
    dependencies=[Depends(verify_admin_auth)],
)
def admin_delete_user(user_id: str) -> dict[str, Any]:
    paths = ensure_existing_user_paths(user_id)
    _purge_user_storage(paths, delete_meta=True)
    append_admin_audit_log("delete_user", target_user_id=paths.user_id)
    logger.info("Admin deleted all remote storage for user %s", paths.user_id)
    return {"status": "deleted", "userId": paths.user_id}


# MARK: - Admin Rides Browse, Detail, Edit, Delete & GPX Export Endpoints


@app.get(
    "/api/admin/users/{user_id}/rides",
    response_model=AdminRideListResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_list_user_rides(
    user_id: str,
    q: Annotated[str | None, Query(description="Keyword filter on title or locationName")] = None,
    start_date: Annotated[str | None, Query(description="Filter rides starting on or after ISO date/timestamp")] = None,
    end_date: Annotated[str | None, Query(description="Filter rides starting on or before ISO date/timestamp")] = None,
    sort_by: Annotated[str, Query(description="Sort column")] = "startDate",
    sort_order: Annotated[str, Query(description="asc or desc")] = "desc",
    limit: Annotated[int, Query(ge=1, le=1000)] = 200,
    offset: Annotated[int, Query(ge=0)] = 0,
) -> AdminRideListResponse:
    paths = ensure_existing_user_paths(user_id)

    sort_col_map = {
        "startDate": "r.start_date",
        "distance": "r.total_distance",
        "movingTime": "r.moving_time",
        "elevationGain": "r.total_elevation_gain",
        "averageSpeed": "r.average_moving_speed",
        "updatedAt": "r.updated_at",
    }
    order_col = sort_col_map.get(sort_by)
    if order_col is None:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Invalid sort_by value: {sort_by}",
        )
    order_dir = "ASC" if sort_order.strip().lower() == "asc" else "DESC"

    clauses: list[str] = []
    params: list[Any] = []

    if q and q.strip():
        like_pat = f"%{q.strip()}%"
        clauses.append("(r.title LIKE ? OR COALESCE(r.location_name, '') LIKE ?)")
        params.extend([like_pat, like_pat])

    tz_cn = timezone(timedelta(hours=8))

    if start_date and start_date.strip():
        raw_s = start_date.strip()
        try:
            if len(raw_s) == 10 and re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw_s):
                y, m, d = (int(part) for part in raw_s.split("-"))
                s_iso = format_iso8601_utc(datetime(y, m, d, 0, 0, 0, tzinfo=tz_cn).astimezone(timezone.utc))
            else:
                s_iso = parse_iso8601_utc(raw_s)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Invalid start_date") from exc
        clauses.append("r.start_date >= ?")
        params.append(s_iso)

    if end_date and end_date.strip():
        raw_e = end_date.strip()
        try:
            if len(raw_e) == 10 and re.fullmatch(r"\d{4}-\d{2}-\d{2}", raw_e):
                y, m, d = (int(part) for part in raw_e.split("-"))
                next_day_utc = format_iso8601_utc(
                    (datetime(y, m, d, 0, 0, 0, tzinfo=tz_cn) + timedelta(days=1)).astimezone(timezone.utc)
                )
                clauses.append("r.start_date < ?")
                params.append(next_day_utc)
            else:
                e_iso = parse_iso8601_utc(raw_e)
                clauses.append("r.start_date <= ?")
                params.append(e_iso)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Invalid end_date") from exc

    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""

    with get_user_db(paths) as conn:
        total_row = conn.execute(
            f"SELECT COUNT(*) FROM rides r {where_sql};",
            tuple(params),
        ).fetchone()
        total_count = int(total_row[0] or 0) if total_row is not None else 0

        rows = conn.execute(
            f"""
            SELECT r.*,
                   CASE
                       WHEN rep.ride_id IS NOT NULL
                        AND rep.schema_version = ?
                        AND rep.ride_updated_at = r.updated_at
                       THEN 1 ELSE 0
                   END AS has_ai_report
            FROM rides r
            LEFT JOIN ride_ai_reports rep ON rep.ride_id = r.id
            {where_sql}
            ORDER BY {order_col} {order_dir}, r.id ASC
            LIMIT ? OFFSET ?;
            """,
            (REPORT_SCHEMA_VERSION, *params, limit, offset),
        ).fetchall()

    items: list[AdminRideSummaryItem] = []
    for row in rows:
        base = row_to_summary(row)
        items.append(
            AdminRideSummaryItem(
                **base.model_dump(),
                hasAiReport=bool(row["has_ai_report"]),
            )
        )
    return AdminRideListResponse(userId=paths.user_id, total=total_count, rides=items)


@app.get(
    "/api/admin/users/{user_id}/rides/{ride_id}",
    response_model=AdminRideDetailResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_get_ride_detail(
    user_id: str,
    ride_id: str,
    max_points: Annotated[int, Query(ge=50, le=5000)] = 600,
) -> AdminRideDetailResponse:
    paths = ensure_existing_user_paths(user_id)
    normalized_id = normalize_ride_id(ride_id)

    with _read_snapshot_db(paths) as conn:
        row = conn.execute("SELECT * FROM rides WHERE id = ?;", (normalized_id,)).fetchone()
        if row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")
        summary = row_to_summary(row)
        ai_report = _read_cached_v2_analysis(conn, paths.user_id, normalized_id, str(row["updated_at"]))
        profile_dict = _load_user_profile(conn)

    raw_points = _load_ride_track_points_for_analysis(paths, normalized_id)
    norm_points = _normalize_raw_track_for_recompute(raw_points)
    preview = _downsample_normalized_track_points_for_preview(norm_points, max_points=max_points)
    gear_usage = _build_admin_gear_usage(
        norm_points,
        drivetrain_config=profile_dict.get("di2_drivetrain"),
    )

    return AdminRideDetailResponse(
        ride=summary,
        totalTrackPointCount=len(norm_points),
        previewTrackPoints=preview,
        aiReport=ai_report,
        gearUsage=gear_usage,
    )


@app.patch(
    "/api/admin/users/{user_id}/rides/{ride_id}",
    response_model=RideSummaryResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_patch_ride(
    user_id: str,
    ride_id: str,
    body: AdminRidePatchRequest,
) -> RideSummaryResponse:
    paths = ensure_existing_user_paths(user_id)
    normalized_id = normalize_ride_id(ride_id)
    fields = body.model_fields_set
    if not fields:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="No fields provided for update")

    with _write_transaction(paths) as conn:
        row = conn.execute("SELECT * FROM rides WHERE id = ?;", (normalized_id,)).fetchone()
        if row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")

        updates: dict[str, Any] = {}
        if "title" in fields:
            cleaned_title = (body.title or "").strip()
            if not cleaned_title:
                raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Title cannot be empty")
            updates["title"] = cleaned_title

        if "locationName" in fields:
            loc = body.locationName.strip() if isinstance(body.locationName, str) else ""
            updates["location_name"] = loc or None

        old_start_dt = _parse_utc_datetime(row["start_date"])
        old_end_dt = _parse_utc_datetime(row["end_date"])
        new_start_dt = _parse_utc_datetime(body.startDate) if ("startDate" in fields and body.startDate is not None) else old_start_dt
        new_end_dt = _parse_utc_datetime(body.endDate) if ("endDate" in fields and body.endDate is not None) else old_end_dt

        if "startDate" in fields and body.startDate is not None and "endDate" not in fields:
            if old_start_dt is not None and old_end_dt is not None and new_start_dt is not None:
                delta = old_end_dt - old_start_dt
                new_end_dt = new_start_dt + max(timedelta(0), delta)
        if new_start_dt is not None and new_end_dt is not None and new_end_dt < new_start_dt:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="endDate must not be earlier than startDate")
        if "startDate" in fields and new_start_dt is not None:
            updates["start_date"] = format_iso8601_utc(new_start_dt)
        if ("endDate" in fields or ("startDate" in fields and new_end_dt is not None)) and new_end_dt is not None:
            updates["end_date"] = format_iso8601_utc(new_end_dt)

        numeric_nonneg_map = {
            "totalDistance": "total_distance",
            "movingTime": "moving_time",
            "elapsedTime": "elapsed_time",
            "totalElevationGain": "total_elevation_gain",
            "totalElevationLoss": "total_elevation_loss",
            "averageMovingSpeed": "average_moving_speed",
            "maxSpeed": "max_speed",
            "activeCalories": "active_calories",
        }
        for field_name, col_name in numeric_nonneg_map.items():
            if field_name in fields:
                val = getattr(body, field_name)
                if val is None or not math.isfinite(val) or val < 0.0:
                    raise HTTPException(
                        status_code=status.HTTP_400_BAD_REQUEST,
                        detail=f"{field_name} must be a non-negative finite number",
                    )
                updates[col_name] = float(val)

        nullable_nonneg_map = {
            "averagePower": "average_power",
            "maxPower": "max_power",
            "normalizedPowerWatts": "normalized_power_watts",
        }
        for field_name, col_name in nullable_nonneg_map.items():
            if field_name in fields:
                val = getattr(body, field_name)
                if val is not None and (not math.isfinite(val) or val < 0.0):
                    raise HTTPException(
                        status_code=status.HTTP_400_BAD_REQUEST,
                        detail=f"{field_name} must be null or non-negative",
                    )
                updates[col_name] = float(val) if val is not None else None

        for int_field, col_name, lo, hi in (
            ("averageHeartRate", "average_heart_rate", MIN_VALID_HR_BPM, MAX_VALID_HR_BPM),
            ("maxHeartRate", "max_heart_rate", MIN_VALID_HR_BPM, MAX_VALID_HR_BPM),
            ("averageCadence", "average_cadence", 1, MAX_VALID_CADENCE_RPM),
            ("maxCadence", "max_cadence", 1, MAX_VALID_CADENCE_RPM),
        ):
            if int_field in fields:
                val = getattr(body, int_field)
                if val is not None and not (lo <= val <= hi):
                    raise HTTPException(
                        status_code=status.HTTP_400_BAD_REQUEST,
                        detail=f"{int_field} must be null or between {lo} and {hi}",
                    )
                updates[col_name] = int(val) if val is not None else None

        # 跨字段物理不变量校验（合并本次编辑值与库内现存值，拒绝物理矛盾脏数据）
        def _merged_val(col: str) -> Any:
            return updates[col] if col in updates else row[col]

        for cap_label, cap_col, cap_limit, cap_unit in (
            ("averageMovingSpeed", "average_moving_speed", MAX_VALID_SPEED_MPS, "m/s"),
            ("maxSpeed", "max_speed", MAX_VALID_SPEED_MPS, "m/s"),
            ("averagePower", "average_power", MAX_VALID_POWER_WATTS, "W"),
            ("normalizedPowerWatts", "normalized_power_watts", MAX_VALID_POWER_WATTS, "W"),
            ("maxPower", "max_power", MAX_VALID_POWER_WATTS, "W"),
        ):
            cap_val = _merged_val(cap_col)
            if cap_col in updates and cap_val is not None and float(cap_val) > cap_limit:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail=f"{cap_label} must not exceed {cap_limit} {cap_unit}",
                )

        def _check_pair_le(
            lo_col: str,
            hi_col: str,
            lo_label: str,
            hi_label: str,
            *,
            require_positive_hi: bool = False,
            tol: float = 1e-6,
        ) -> None:
            if lo_col not in updates and hi_col not in updates:
                return
            lo_v, hi_v = _merged_val(lo_col), _merged_val(hi_col)
            if lo_v is None or hi_v is None:
                return
            lo_f, hi_f = float(lo_v), float(hi_v)
            if require_positive_hi and hi_f <= 0.0:
                return
            if lo_f > hi_f + tol:
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail=f"{lo_label} must not exceed {hi_label}",
                )

        _check_pair_le("moving_time", "elapsed_time", "movingTime", "elapsedTime")
        _check_pair_le("average_moving_speed", "max_speed", "averageMovingSpeed", "maxSpeed", require_positive_hi=True)
        _check_pair_le("average_heart_rate", "max_heart_rate", "averageHeartRate", "maxHeartRate", tol=0.0)
        _check_pair_le("average_power", "normalized_power_watts", "averagePower", "normalizedPowerWatts")
        _check_pair_le("normalized_power_watts", "max_power", "normalizedPowerWatts", "maxPower")
        _check_pair_le("average_power", "max_power", "averagePower", "maxPower")
        _check_pair_le("average_cadence", "max_cadence", "averageCadence", "maxCadence", tol=0.0)

        # Value-diff AI invalidation: compare actual canonical values rather than key presence
        # so unchanged :00-second timestamps or identical numeric values never wipe valid AI reports.
        def _col_value_changed(col: str, new_val: Any) -> bool:
            old_val = row[col]
            if col in ("start_date", "end_date"):
                old_dt = _parse_utc_datetime(old_val)
                new_dt = _parse_utc_datetime(new_val)
                if old_dt is not None and new_dt is not None:
                    return abs((old_dt - new_dt).total_seconds()) > 1e-6
                return str(old_val or "") != str(new_val or "")
            if old_val is None and new_val is None:
                return False
            if old_val is None or new_val is None:
                return True
            if isinstance(new_val, float) or isinstance(old_val, float):
                return abs(float(old_val) - float(new_val)) > 1e-6
            return old_val != new_val

        metric_cols = (
            "start_date",
            "end_date",
            "total_distance",
            "moving_time",
            "elapsed_time",
            "total_elevation_gain",
            "total_elevation_loss",
            "average_moving_speed",
            "max_speed",
            "average_heart_rate",
            "max_heart_rate",
            "average_power",
            "max_power",
            "normalized_power_watts",
            "active_calories",
            "average_cadence",
            "max_cadence",
        )
        metric_fields_changed = any(
            col in updates and _col_value_changed(col, updates[col])
            for col in metric_cols
        )

        new_updated_at = _bump_updated_at_iso(str(row["updated_at"]))
        new_synced_at = _next_tx_sync_timestamp(conn)
        updates["updated_at"] = new_updated_at
        updates["synced_at"] = new_synced_at

        _update_ride_row_columns(conn, normalized_id, updates)
        if metric_fields_changed:
            conn.execute("DELETE FROM ride_ai_reports WHERE ride_id = ?;", (normalized_id,))
        else:
            conn.execute(
                "UPDATE ride_ai_reports SET ride_updated_at = ? WHERE ride_id = ?;",
                (new_updated_at, normalized_id),
            )
        updated_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (normalized_id,)).fetchone()

    schedule_rolling_backup_if_needed(paths)
    if metric_fields_changed:
        _enqueue_bg_analysis_if_eligible(
            paths.user_id,
            normalized_id,
            float(updated_row["total_distance"] or 0.0),
            float(updated_row["moving_time"] or 0.0),
            int(updated_row["track_point_count"] or 0),
        )

    append_admin_audit_log(
        "update_ride",
        target_user_id=paths.user_id,
        target_ride_id=normalized_id,
        detail=f"fields={','.join(sorted(fields))}",
    )
    return row_to_summary(updated_row)


@app.delete(
    "/api/admin/users/{user_id}/rides/{ride_id}",
    dependencies=[Depends(verify_admin_auth)],
)
def admin_delete_ride(
    user_id: str,
    ride_id: str,
    record_tombstone: Annotated[bool, Query(description="Record HealthKit UUID tombstone when deleting")] = True,
) -> dict[str, Any]:
    paths = ensure_existing_user_paths(user_id)
    normalized_id, tombstone_recorded = _delete_ride_storage(
        paths,
        ride_id,
        record_healthkit_tombstone=record_tombstone,
    )
    append_admin_audit_log(
        "delete_ride",
        target_user_id=paths.user_id,
        target_ride_id=normalized_id,
        detail=f"record_tombstone={record_tombstone},tombstone_recorded={tombstone_recorded}",
    )
    return {
        "status": "deleted",
        "userId": paths.user_id,
        "id": normalized_id,
        "tombstoneRecorded": tombstone_recorded,
    }


@app.get(
    "/api/admin/users/{user_id}/rides/{ride_id}/gpx",
    dependencies=[Depends(verify_admin_auth)],
)
def admin_export_ride_gpx(
    user_id: str,
    ride_id: str,
) -> Response:
    paths = ensure_existing_user_paths(user_id)
    normalized_id = normalize_ride_id(ride_id)

    with get_user_db(paths) as conn:
        row = conn.execute("SELECT title, start_date FROM rides WHERE id = ?;", (normalized_id,)).fetchone()
        if row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")

    raw_points = _load_ride_track_points_for_analysis(paths, normalized_id)
    gpx_bytes = _build_gpx_1_1_xml(str(row["title"]), str(row["start_date"]), raw_points)
    filename = _make_safe_gpx_filename(str(row["title"]), str(row["start_date"]))
    ascii_fallback = re.sub(r"[^A-Za-z0-9._-]+", "_", filename) or f"VeloPro_{normalized_id[:8]}.gpx"
    encoded_utf8 = urllib.parse.quote(filename, safe="")

    append_admin_audit_log(
        "export_gpx",
        target_user_id=paths.user_id,
        target_ride_id=normalized_id,
        detail=f"points={len(raw_points)}",
    )
    return Response(
        content=gpx_bytes,
        media_type="application/gpx+xml; charset=utf-8",
        headers={
            "Content-Disposition": f'attachment; filename="{ascii_fallback}"; filename*=UTF-8\'\'{encoded_utf8}',
        },
    )


# MARK: - Admin Crown-Jewel Endpoints: Cross-User Copy, Merge, Crop & GPX Import


@app.post(
    "/api/admin/rides/copy",
    response_model=AdminRideCopyResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_copy_ride(body: AdminRideCopyRequest) -> AdminRideCopyResponse:
    src_paths = ensure_existing_user_paths(body.sourceUserId)
    target_user_id = validate_admin_user_id(body.targetUserId)
    src_ride_id = normalize_ride_id(body.sourceRideId)

    with get_user_db(src_paths) as src_conn:
        src_row = src_conn.execute("SELECT * FROM rides WHERE id = ?;", (src_ride_id,)).fetchone()
        if src_row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Source ride not found")
        src_data = dict(src_row)

    src_raw_points = _load_ride_track_points_for_analysis(src_paths, src_ride_id)
    norm_points = _normalize_raw_track_for_recompute(src_raw_points)

    target_paths = ensure_user_storage_ready(target_user_id)
    with get_user_db(target_paths) as tgt_conn:
        target_profile = _load_user_profile(tgt_conn)

    if body.clearHeartRate:
        copied_points = [{**pt, "heartRate": None} for pt in norm_points]
        avg_hr: int | None = None
        max_hr: int | None = None
        zone_dict = {f"Z{i}": 0.0 for i in range(1, 6)}

        # Recompute reasonable calories independent of source user's HealthKit HR calories
        if len(copied_points) >= 2:
            ts_list = [pt["ts"] for pt in copied_points]
            raw_copied_powers = [
                0.0 if _sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0 else pt["power"]
                for pt in copied_points
            ]
            despiked_p = _despike_series(
                raw_copied_powers,
                ts_list,
                max_reasonable=MAX_VALID_POWER_WATTS,
                gap_threshold_seconds=OFFLINE_POWER_INTEGRATION_MAX_GAP_SECONDS,
            )
            for idx, pt in enumerate(copied_points):
                if _sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0:
                    despiked_p[idx] = 0.0
            joules, _ = _compute_mechanical_work(copied_points, despiked_p)
            if joules > 0.0:
                recomputed_calories = round(joules / 1000.0, 2)
            else:
                est_p = _estimate_track_powers_martin1998(
                    copied_points,
                    bike_type=target_profile.get("bike_type"),
                    total_mass_kg=float(target_profile.get("total_mass_kg") or DEFAULT_RIDER_TOTAL_MASS_KG),
                )
                est_j, _ = _compute_mechanical_work(copied_points, est_p)
                if est_j > 0.0:
                    recomputed_calories = round(est_j / 1000.0, 2)
                elif any(_sanitize_cadence_value(pt.get("cadence"), allow_zero=True) == 0 for pt in copied_points):
                    recomputed_calories = 0.0
                else:
                    recomputed_calories = round(max(0.0, (float(src_data["total_distance"] or 0.0) / 1000.0) * 28.0), 2)
        else:
            avg_p = _safe_float(src_data.get("average_power"))
            move_s = max(0.0, float(src_data.get("moving_time") or 0.0))
            if avg_p and avg_p > 0.0 and move_s > 0.0:
                recomputed_calories = round((avg_p * move_s) / 1000.0, 2)
            else:
                recomputed_calories = round(max(0.0, (float(src_data["total_distance"] or 0.0) / 1000.0) * 28.0), 2)
    else:
        copied_points = list(norm_points)
        avg_hr = src_data["average_heart_rate"]
        max_hr = src_data["max_heart_rate"]
        recomputed_calories = float(src_data["active_calories"] or 0.0)
        try:
            persisted_zones = normalize_hr_zone_seconds(
                json.loads(src_data["heart_rate_zone_seconds"] or "{}")
            )
        except json.JSONDecodeError:
            persisted_zones = {f"Z{i}": 0.0 for i in range(1, 6)}
        if copied_points and any(pt["heartRate"] is not None for pt in copied_points):
            zone_dict = _recompute_hr_zones_from_track(
                copied_points,
                int(target_profile["max_hr"]),
                int(target_profile["rest_hr"]),
            )
        else:
            zone_dict = persisted_zones

    new_ride_id = str(uuid.uuid4()).upper()
    final_title = (body.customTitle.strip() if body.customTitle and body.customTitle.strip() else str(src_data["title"]))
    track_models = _dict_points_to_track_models(copied_points)
    staged_tmp = stage_tracks_gzip_temp(target_paths, new_ride_id, track_models)

    try:
        with _write_transaction(target_paths) as tgt_conn:
            tx_now_iso = _next_tx_sync_timestamp(tgt_conn)
            _insert_ride_row(
                tgt_conn,
                {
                    "id": new_ride_id,
                    "title": final_title,
                    "start_date": src_data["start_date"],
                    "end_date": src_data["end_date"],
                    "total_distance": _finite_float_or_default(src_data["total_distance"], 0.0),
                    "moving_time": _finite_float_or_default(src_data["moving_time"], 0.0),
                    "elapsed_time": _finite_float_or_default(src_data["elapsed_time"], 0.0),
                    "total_elevation_gain": _finite_float_or_default(src_data["total_elevation_gain"], 0.0),
                    "total_elevation_loss": _finite_float_or_default(src_data["total_elevation_loss"], 0.0),
                    "average_moving_speed": _finite_float_or_default(src_data["average_moving_speed"], 0.0),
                    "max_speed": _finite_float_or_default(src_data["max_speed"], 0.0),
                    "average_heart_rate": avg_hr,
                    "max_heart_rate": max_hr,
                    "average_power": _safe_float(src_data["average_power"]),
                    "max_power": _safe_float(src_data["max_power"]),
                    "normalized_power_watts": _safe_float(src_data["normalized_power_watts"]),
                    "active_calories": recomputed_calories,
                    "heart_rate_zone_seconds": json.dumps(zone_dict, ensure_ascii=False),
                    "average_cadence": src_data.get("average_cadence"),
                    "max_cadence": src_data.get("max_cadence"),
                    "track_point_count": len(track_models),
                    "healthkit_workout_uuid": None,
                    "location_name": src_data.get("location_name"),
                    "import_algorithm_version": src_data.get("import_algorithm_version"),
                    "updated_at": tx_now_iso,
                    "synced_at": tx_now_iso,
                },
            )
            new_row = tgt_conn.execute("SELECT * FROM rides WHERE id = ?;", (new_ride_id,)).fetchone()
            os.replace(staged_tmp, track_file_path(target_paths, new_ride_id))
    finally:
        if staged_tmp.exists():
            staged_tmp.unlink(missing_ok=True)

    schedule_rolling_backup_if_needed(target_paths)
    _enqueue_bg_analysis_if_eligible(
        target_user_id,
        new_ride_id,
        float(new_row["total_distance"] or 0.0),
        float(new_row["moving_time"] or 0.0),
        int(new_row["track_point_count"] or 0),
    )

    append_admin_audit_log(
        "copy_ride",
        target_user_id=target_user_id,
        target_ride_id=new_ride_id,
        detail=f"from={src_paths.user_id}/{src_ride_id},clearHeartRate={body.clearHeartRate}",
    )
    return AdminRideCopyResponse(
        sourceUserId=src_paths.user_id,
        sourceRideId=src_ride_id,
        targetUserId=target_user_id,
        ride=row_to_summary(new_row),
    )


def _blend_trackless_ride_rows(
    rows: list[dict[str, Any]],
    *,
    base_metrics: dict[str, Any] | None = None,
    all_rows_for_dates: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """统一融合无轨迹骑行摘要行（支持独立合并或叠加到已重算的轨迹指标之上）。"""
    date_rows = all_rows_for_dates if all_rows_for_dates is not None else rows
    base_dist = float(base_metrics["total_distance"] or 0.0) if base_metrics else 0.0
    base_move = float(base_metrics["moving_time"] or 0.0) if base_metrics else 0.0
    base_gain = float(base_metrics["total_elevation_gain"] or 0.0) if base_metrics else 0.0
    base_loss = float(base_metrics["total_elevation_loss"] or 0.0) if base_metrics else 0.0
    base_cal = float(base_metrics["active_calories"] or 0.0) if base_metrics else 0.0

    extra_dist = sum(max(0.0, float(r["total_distance"] or 0.0)) for r in rows)
    extra_move = sum(max(0.0, float(r["moving_time"] or 0.0)) for r in rows)
    extra_gain = sum(max(0.0, float(r["total_elevation_gain"] or 0.0)) for r in rows)
    extra_loss = sum(max(0.0, float(r["total_elevation_loss"] or 0.0)) for r in rows)
    extra_cal = sum(max(0.0, float(r["active_calories"] or 0.0)) for r in rows)

    combined_dist = base_dist + extra_dist
    combined_move = base_move + extra_move
    combined_avg_speed = (combined_dist / combined_move) if combined_move > 0.0 else 0.0

    start_candidates = [
        dt
        for dt in (
            (_parse_utc_datetime(base_metrics["start_date"]) if base_metrics else None),
            *(_parse_utc_datetime(r["start_date"]) for r in date_rows),
        )
        if dt is not None
    ]
    end_candidates = [
        dt
        for dt in (
            (_parse_utc_datetime(base_metrics["end_date"]) if base_metrics else None),
            *(_parse_utc_datetime(r["end_date"]) for r in date_rows),
        )
        if dt is not None
    ]
    combined_start = min(start_candidates) if start_candidates else datetime.now(timezone.utc)
    combined_end = max(end_candidates) if end_candidates else combined_start
    combined_elapsed = max(
        float(base_metrics["elapsed_time"] or 0.0) if base_metrics else 0.0,
        max(0.0, (combined_end - combined_start).total_seconds()),
    )
    combined_max_speed = max(
        [
            float(base_metrics["max_speed"] or 0.0) if base_metrics else 0.0,
            combined_avg_speed,
            *(float(r["max_speed"] or 0.0) for r in rows),
        ]
    )

    zones_acc: dict[str, float] = (
        dict(base_metrics["heart_rate_zone_seconds"])
        if base_metrics
        else {f"Z{i}": 0.0 for i in range(1, 6)}
    )
    has_base_hr = bool(base_metrics and base_metrics["average_heart_rate"] and base_move > 0.0)
    hr_sum = float(base_metrics["average_heart_rate"]) * base_move if has_base_hr else 0.0
    hr_weight = base_move if has_base_hr else 0.0
    max_hr_vals = [int(base_metrics["max_heart_rate"])] if (base_metrics and base_metrics["max_heart_rate"]) else []

    has_base_p = bool(base_metrics and base_metrics["average_power"] is not None and base_move > 0.0)
    p_sum = float(base_metrics["average_power"]) * base_move if has_base_p else 0.0
    p_weight = base_move if has_base_p else 0.0
    max_p_vals = [float(base_metrics["max_power"])] if (base_metrics and base_metrics["max_power"] is not None) else []
    np_base = (
        float(base_metrics["normalized_power_watts"])
        if (base_metrics and base_metrics["normalized_power_watts"] is not None)
        else None
    )

    has_base_cad = bool(base_metrics and base_metrics["average_cadence"] and base_move > 0.0)
    cad_sum = float(base_metrics["average_cadence"]) * base_move if has_base_cad else 0.0
    cad_weight = base_move if has_base_cad else 0.0
    max_cad_vals = [int(base_metrics["max_cadence"])] if (base_metrics and base_metrics["max_cadence"]) else []

    for r in rows:
        w = max(1.0, float(r["moving_time"] or 0.0))
        if r["average_heart_rate"]:
            hr_sum += float(r["average_heart_rate"]) * w
            hr_weight += w
        if r["max_heart_rate"]:
            max_hr_vals.append(int(r["max_heart_rate"]))
        if r["average_power"] is not None and float(r["average_power"]) > 0.0:
            p_sum += float(r["average_power"]) * w
            p_weight += w
        if r["max_power"] is not None and float(r["max_power"]) > 0.0:
            max_p_vals.append(float(r["max_power"]))
        avg_c = _sanitize_cadence_value(r.get("average_cadence"), allow_zero=False)
        if avg_c is not None:
            cad_sum += float(avg_c) * w
            cad_weight += w
        max_c = _sanitize_cadence_value(r.get("max_cadence"), allow_zero=False)
        if max_c is not None:
            max_cad_vals.append(max_c)
        try:
            z = normalize_hr_zone_seconds(json.loads(r["heart_rate_zone_seconds"] or "{}"))
        except json.JSONDecodeError:
            z = {}
        for k, v in z.items():
            zones_acc[k] = zones_acc.get(k, 0.0) + v

    comb_avg_p = (p_sum / p_weight) if p_weight > 0.0 else None
    comb_max_p = max(max_p_vals) if max_p_vals else comb_avg_p
    comb_avg_p, comb_np, comb_max_p = _enforce_power_invariants(
        comb_avg_p,
        np_base if np_base is not None else comb_avg_p,
        comb_max_p,
    )
    comb_avg_cad = int(round(cad_sum / cad_weight)) if cad_weight > 0.0 else None
    comb_max_cad = max(max_cad_vals) if max_cad_vals else comb_avg_cad
    if comb_avg_cad is not None and comb_max_cad is not None:
        comb_max_cad = max(comb_max_cad, comb_avg_cad)

    if base_metrics is not None and comb_avg_p is None:
        final_calories = round(base_cal, 2)
    else:
        final_calories = round(base_cal + extra_cal, 2)

    return {
        "start_date": format_iso8601_utc(combined_start),
        "end_date": format_iso8601_utc(combined_end),
        "total_distance": round(combined_dist, 2),
        "moving_time": round(combined_move, 2),
        "elapsed_time": round(combined_elapsed, 2),
        "total_elevation_gain": round(base_gain + extra_gain, 2),
        "total_elevation_loss": round(base_loss + extra_loss, 2),
        "average_moving_speed": round(combined_avg_speed, 4),
        "max_speed": round(combined_max_speed, 4),
        "average_heart_rate": int(round(hr_sum / hr_weight)) if hr_weight > 0.0 else None,
        "max_heart_rate": max(max_hr_vals) if max_hr_vals else None,
        "average_power": round(comb_avg_p, 2) if comb_avg_p is not None else None,
        "max_power": round(comb_max_p, 2) if comb_max_p is not None else None,
        "normalized_power_watts": round(comb_np, 2) if comb_np is not None else None,
        "active_calories": final_calories,
        "heart_rate_zone_seconds": {k: round(v, 2) for k, v in zones_acc.items()},
        "average_cadence": comb_avg_cad,
        "max_cadence": comb_max_cad,
    }


@app.post(
    "/api/admin/users/{user_id}/rides/merge",
    response_model=AdminRideMergeResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_merge_rides(
    user_id: str,
    body: AdminRideMergeRequest,
) -> AdminRideMergeResponse:
    paths = ensure_existing_user_paths(user_id)
    unique_ids: list[str] = []
    seen: set[str] = set()
    for raw_rid in body.rideIds:
        norm = normalize_ride_id(raw_rid)
        if norm not in seen:
            seen.add(norm)
            unique_ids.append(norm)
    if len(unique_ids) < 2:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="At least 2 distinct rideIds are required to merge",
        )

    loaded_rides: list[dict[str, Any]] = []
    with get_user_db(paths) as conn:
        user_profile = _load_user_profile(conn)
        for rid in unique_ids:
            row = conn.execute("SELECT * FROM rides WHERE id = ?;", (rid,)).fetchone()
            if row is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail=f"Ride not found: {rid}",
                )
            raw_pts = _load_ride_track_points_for_analysis(paths, rid)
            norm_pts = _normalize_raw_track_for_recompute(raw_pts)
            norm_pts.sort(key=lambda p: (p["ts"], p["orig_idx"]))
            sort_ts = norm_pts[0]["ts"] if norm_pts else (_parse_utc_datetime(row["start_date"]) or datetime.min.replace(tzinfo=timezone.utc))
            loaded_rides.append(
                {
                    "id": rid,
                    "row": dict(row),
                    "points": norm_pts,
                    "sort_ts": sort_ts,
                }
            )

    loaded_rides.sort(key=lambda item: (item["sort_ts"], str(item["row"]["start_date"])))
    ordered_ids = [item["id"] for item in loaded_rides]

    merged_points: list[dict[str, Any]] = []
    segment_breaks: set[int] = set()
    cumulative_distance_offset = 0.0
    trackless_items: list[dict[str, Any]] = []
    contributing_items: list[dict[str, Any]] = []

    for item in loaded_rides:
        seg_pts = item["points"]
        if len(seg_pts) < 2:
            trackless_items.append(item)
            contributing_items.append(item)
            continue

        rebased_seg = _rebase_segment_distances(seg_pts)
        if merged_points:
            last_ts = merged_points[-1]["ts"]
            filtered_seg = [pt for pt in rebased_seg if pt["ts"] >= last_ts]
            if len(filtered_seg) < 2:
                # Fully overlapped tracked segment: skip instead of treating as trackless (prevents metric double-counting).
                logger.info(
                    "Skipped fully overlapping tracked ride %s during merge for user=%s",
                    item["id"],
                    paths.user_id,
                )
                continue
            rebased_seg = _rebase_segment_distances(filtered_seg)
            segment_breaks.add(len(merged_points))

        contributing_items.append(item)
        for pt in rebased_seg:
            merged_points.append({**pt, "distance": round(cumulative_distance_offset + pt["distance"], 2)})
        cumulative_distance_offset = merged_points[-1]["distance"]

    if len(merged_points) >= 2:
        metrics = _recompute_ride_metrics(
            merged_points,
            max_hr=int(user_profile["max_hr"]),
            rest_hr=int(user_profile["rest_hr"]),
            bike_type=user_profile.get("bike_type"),
            total_mass_kg=float(user_profile.get("total_mass_kg") or DEFAULT_RIDER_TOTAL_MASS_KG),
            segment_breaks=segment_breaks,
            writeback_estimated_power=True,
        )
        # If none of the tracks contained power data, preserve sum of original calories when larger
        if metrics["average_power"] is None:
            orig_cal_sum = sum(max(0.0, float(item["row"]["active_calories"] or 0.0)) for item in contributing_items)
            if orig_cal_sum > 0.0:
                metrics["active_calories"] = round(orig_cal_sum, 2)

        # Merge summary contributions from genuinely trackless rides so distance & moving_time stay physically aligned
        if trackless_items:
            metrics = _blend_trackless_ride_rows(
                [item["row"] for item in trackless_items],
                base_metrics=metrics,
                all_rows_for_dates=[item["row"] for item in contributing_items],
            )
    else:
        # Fallback merge when source rides lack track points
        metrics = _blend_trackless_ride_rows([item["row"] for item in loaded_rides])

    first_title = str(loaded_rides[0]["row"]["title"]).strip() or "骑行"
    resolved_title = (
        body.newTitle.strip()
        if body.newTitle and body.newTitle.strip()
        else f"{first_title}（合并）"
    )
    resolved_location = next(
        (
            str(item["row"]["location_name"]).strip()
            for item in loaded_rides
            if item["row"].get("location_name") and str(item["row"]["location_name"]).strip()
        ),
        None,
    )

    import_algo_candidates = [
        int(item["row"]["import_algorithm_version"])
        for item in loaded_rides
        if item["row"].get("import_algorithm_version") is not None
    ]
    resolved_import_algo_ver = max(import_algo_candidates) if import_algo_candidates else None

    new_ride_id = str(uuid.uuid4()).upper()
    track_models = _dict_points_to_track_models(merged_points)
    staged_tmp = stage_tracks_gzip_temp(paths, new_ride_id, track_models)

    try:
        with _write_transaction(paths) as conn:
            tx_now_iso = _next_tx_sync_timestamp(conn)
            _insert_ride_row(
                conn,
                _build_ride_row_from_metrics(
                    ride_id=new_ride_id,
                    title=resolved_title,
                    metrics=metrics,
                    track_point_count=len(track_models),
                    location_name=resolved_location,
                    import_algorithm_version=resolved_import_algo_ver,
                    updated_at=tx_now_iso,
                    synced_at=tx_now_iso,
                ),
            )
            if body.deleteOriginals:
                for item in loaded_rides:
                    old_id = item["id"]
                    _analysis_scheduler.cancel_ride_threadsafe(paths.user_id, old_id)
                    conn.execute("DELETE FROM rides WHERE id = ?;", (old_id,))
                    conn.execute("DELETE FROM ride_ai_reports WHERE ride_id = ?;", (old_id,))
                    _record_deleted_ride_tombstone(conn, old_id, tx_now_iso)
                    old_hk = item["row"].get("healthkit_workout_uuid")
                    if old_hk:
                        conn.execute(
                            "INSERT OR IGNORE INTO ignored_healthkit_uuids (uuid, created_at) VALUES (?, ?);",
                            (normalize_ride_id(old_hk), tx_now_iso),
                        )
            new_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (new_ride_id,)).fetchone()
            os.replace(staged_tmp, track_file_path(paths, new_ride_id))
            if body.deleteOriginals:
                for old_id in ordered_ids:
                    track_file_path(paths, old_id).unlink(missing_ok=True)
    finally:
        if staged_tmp.exists():
            staged_tmp.unlink(missing_ok=True)

    schedule_rolling_backup_if_needed(paths)
    _enqueue_bg_analysis_if_eligible(
        paths.user_id,
        new_ride_id,
        metrics["total_distance"],
        metrics["moving_time"],
        len(track_models),
    )

    append_admin_audit_log(
        "merge_rides",
        target_user_id=paths.user_id,
        target_ride_id=new_ride_id,
        detail=f"merged={','.join(ordered_ids)},deleteOriginals={body.deleteOriginals}",
    )
    return AdminRideMergeResponse(
        userId=paths.user_id,
        mergedFrom=ordered_ids,
        deletedOriginals=body.deleteOriginals,
        ride=row_to_summary(new_row),
    )


@app.post(
    "/api/admin/users/{user_id}/rides/{ride_id}/crop",
    response_model=AdminRideCropResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_crop_ride(
    user_id: str,
    ride_id: str,
    body: AdminRideCropRequest,
) -> AdminRideCropResponse:
    paths = ensure_existing_user_paths(user_id)
    normalized_id = normalize_ride_id(ride_id)

    with get_user_db(paths) as conn:
        row = conn.execute("SELECT * FROM rides WHERE id = ?;", (normalized_id,)).fetchone()
        if row is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")
        orig_calories = float(row["active_calories"] or 0.0)
        user_profile = _load_user_profile(conn)

    raw_points = _load_ride_track_points_for_analysis(paths, normalized_id)
    norm_points = _normalize_raw_track_for_recompute(raw_points)
    original_count = len(norm_points)
    if original_count < 2:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Ride track has fewer than 2 valid points",
        )
    if body.startIndex < 0 or body.endIndex >= original_count or body.startIndex >= body.endIndex:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=f"Invalid crop index range: startIndex={body.startIndex}, endIndex={body.endIndex}, count={original_count}",
        )

    sliced = norm_points[body.startIndex : body.endIndex + 1]
    rebased = _rebase_segment_distances(sliced)

    metrics = _recompute_ride_metrics(
        rebased,
        max_hr=int(user_profile["max_hr"]),
        rest_hr=int(user_profile["rest_hr"]),
        bike_type=user_profile.get("bike_type"),
        total_mass_kg=float(user_profile.get("total_mass_kg") or DEFAULT_RIDER_TOTAL_MASS_KG),
        original_active_calories=orig_calories,
        original_points_for_crop=norm_points,
        writeback_estimated_power=True,
    )

    _analysis_scheduler.cancel_ride_threadsafe(paths.user_id, normalized_id)
    track_models = _dict_points_to_track_models(rebased)
    staged_tmp = stage_tracks_gzip_temp(paths, normalized_id, track_models)

    try:
        with _write_transaction(paths) as conn:
            current_row = conn.execute(
                "SELECT updated_at FROM rides WHERE id = ?;",
                (normalized_id,),
            ).fetchone()
            if current_row is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")
            new_updated_at = _bump_updated_at_iso(str(current_row["updated_at"]))
            new_synced_at = _next_tx_sync_timestamp(conn)
            crop_updates = _build_ride_row_from_metrics(
                ride_id=normalized_id,
                title="",
                metrics=metrics,
                track_point_count=len(track_models),
                updated_at=new_updated_at,
                synced_at=new_synced_at,
            )
            for omit_col in ("id", "title", "healthkit_workout_uuid", "location_name", "import_algorithm_version"):
                crop_updates.pop(omit_col, None)
            cursor = _update_ride_row_columns(conn, normalized_id, crop_updates)
            if cursor.rowcount == 0:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")
            conn.execute("DELETE FROM ride_ai_reports WHERE ride_id = ?;", (normalized_id,))
            updated_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (normalized_id,)).fetchone()
            if updated_row is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Ride not found")
            os.replace(staged_tmp, track_file_path(paths, normalized_id))
    finally:
        if staged_tmp.exists():
            staged_tmp.unlink(missing_ok=True)

    schedule_rolling_backup_if_needed(paths)
    _enqueue_bg_analysis_if_eligible(
        paths.user_id,
        normalized_id,
        metrics["total_distance"],
        metrics["moving_time"],
        len(track_models),
    )

    append_admin_audit_log(
        "crop_ride",
        target_user_id=paths.user_id,
        target_ride_id=normalized_id,
        detail=f"range={body.startIndex}..{body.endIndex},orig={original_count},new={len(track_models)}",
    )
    return AdminRideCropResponse(
        userId=paths.user_id,
        ride=row_to_summary(updated_row),
        originalPointCount=original_count,
        croppedPointCount=len(track_models),
    )


def _admin_import_gpx_sync(
    *,
    valid_user_id: str,
    xml_bytes: bytes,
    override_title: str | None,
    override_location: str | None,
    uploaded_filename: str | None,
) -> AdminImportGpxResponse:
    paths = ensure_user_storage_ready(valid_user_id)
    with get_user_db(paths) as conn:
        user_profile = _load_user_profile(conn)

    total_mass_kg = float(user_profile.get("total_mass_kg") or DEFAULT_RIDER_TOTAL_MASS_KG)
    detected_title, parsed_points, segment_breaks = _parse_gpx_xml_to_points(
        xml_bytes,
        bike_type=user_profile.get("bike_type"),
        total_mass_kg=total_mass_kg,
    )

    metrics = _recompute_ride_metrics(
        parsed_points,
        max_hr=int(user_profile["max_hr"]),
        rest_hr=int(user_profile["rest_hr"]),
        bike_type=user_profile.get("bike_type"),
        total_mass_kg=total_mass_kg,
        segment_breaks=segment_breaks,
    )

    fallback_name = ""
    if uploaded_filename:
        fallback_name = Path(uploaded_filename).stem.strip()
    resolved_title = (
        (override_title or "").strip()
        or (detected_title or "").strip()
        or fallback_name
        or "GPX 导入骑行"
    )
    resolved_location = (override_location or "").strip() or None

    new_ride_id = str(uuid.uuid4()).upper()
    track_models = _dict_points_to_track_models(parsed_points)
    staged_tmp = stage_tracks_gzip_temp(paths, new_ride_id, track_models)

    try:
        with _write_transaction(paths) as conn:
            tx_now_iso = _next_tx_sync_timestamp(conn)
            _insert_ride_row(
                conn,
                _build_ride_row_from_metrics(
                    ride_id=new_ride_id,
                    title=resolved_title,
                    metrics=metrics,
                    track_point_count=len(track_models),
                    location_name=resolved_location,
                    updated_at=tx_now_iso,
                    synced_at=tx_now_iso,
                ),
            )
            new_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (new_ride_id,)).fetchone()
            os.replace(staged_tmp, track_file_path(paths, new_ride_id))
    finally:
        if staged_tmp.exists():
            staged_tmp.unlink(missing_ok=True)

    schedule_rolling_backup_if_needed(paths)
    _enqueue_bg_analysis_if_eligible(
        paths.user_id,
        new_ride_id,
        metrics["total_distance"],
        metrics["moving_time"],
        len(track_models),
    )

    append_admin_audit_log(
        "import_gpx",
        target_user_id=paths.user_id,
        target_ride_id=new_ride_id,
        detail=f"points={len(track_models)},title={resolved_title[:60]}",
    )
    return AdminImportGpxResponse(
        userId=paths.user_id,
        ride=row_to_summary(new_row),
        importedPointCount=len(track_models),
    )


async def _read_request_body_limited(request: Request, max_bytes: int) -> bytes:
    buf = bytearray()
    async for chunk in request.stream():
        if not chunk:
            continue
        if len(buf) + len(chunk) > max_bytes:
            raise HTTPException(
                status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                detail="GPX file too large",
            )
        buf.extend(chunk)
    return bytes(buf)


async def _read_upload_file_limited(file_obj: Any, max_bytes: int) -> bytes:
    buf = bytearray()
    chunk_size = 65536
    while True:
        chunk = await file_obj.read(chunk_size)
        if not chunk:
            break
        if len(buf) + len(chunk) > max_bytes:
            raise HTTPException(
                status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                detail="GPX file too large",
            )
        buf.extend(chunk)
    return bytes(buf)


@app.post(
    "/api/admin/users/{user_id}/import-gpx",
    response_model=AdminImportGpxResponse,
    dependencies=[Depends(verify_admin_auth)],
)
async def admin_import_gpx(
    user_id: str,
    request: Request,
    title: Annotated[str | None, Query()] = None,
    location_name: Annotated[str | None, Query()] = None,
    filename: Annotated[str | None, Query()] = None,
) -> AdminImportGpxResponse:
    valid_user_id = validate_admin_user_id(user_id)

    content_type = (request.headers.get("content-type") or "").lower()
    raw_content_length = request.headers.get("content-length")
    if raw_content_length and raw_content_length.strip().isdigit():
        overhead = 256 * 1024 if ("multipart/form-data" in content_type or "application/json" in content_type) else 0
        if int(raw_content_length.strip()) > MAX_GPX_UPLOAD_BYTES + overhead:
            raise HTTPException(
                status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                detail="GPX file too large",
            )

    xml_bytes = b""
    override_title = title
    override_location = location_name
    uploaded_filename = filename

    if "multipart/form-data" in content_type:
        # Enforce streaming upload cap BEFORE request.form() parses/spills to disk (covers chunked uploads).
        raw_multipart = await _read_request_body_limited(request, MAX_GPX_UPLOAD_BYTES + 256 * 1024)
        replayed = False

        async def _replay_receive() -> dict[str, Any]:
            nonlocal replayed
            if not replayed:
                replayed = True
                return {"type": "http.request", "body": raw_multipart, "more_body": False}
            return {"type": "http.request", "body": b"", "more_body": False}

        bounded_request = Request(request.scope, receive=_replay_receive)
        form = await bounded_request.form()
        try:
            file_obj = form.get("file")
            if file_obj is None or not hasattr(file_obj, "read"):
                raise HTTPException(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    detail="Multipart upload requires a 'file' field",
                )
            xml_bytes = await _read_upload_file_limited(file_obj, MAX_GPX_UPLOAD_BYTES)
            if getattr(file_obj, "filename", None):
                uploaded_filename = str(file_obj.filename)
            if not override_title and isinstance(form.get("title"), str) and str(form.get("title")).strip():
                override_title = str(form.get("title")).strip()
            form_loc = form.get("locationName") or form.get("location_name")
            if not override_location and isinstance(form_loc, str) and form_loc.strip():
                override_location = form_loc.strip()
        finally:
            await form.close()
    elif "application/json" in content_type:
        raw_body = await _read_request_body_limited(request, MAX_GPX_UPLOAD_BYTES + 256 * 1024)
        try:
            payload = json.loads(raw_body.decode("utf-8"))
        except Exception as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Invalid JSON body") from exc
        if not isinstance(payload, dict):
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Invalid JSON body")
        raw_xml = payload.get("gpxXml") or payload.get("content") or ""
        if not isinstance(raw_xml, str):
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Missing gpxXml string")
        xml_bytes = raw_xml.encode("utf-8")
        if len(xml_bytes) > MAX_GPX_UPLOAD_BYTES:
            raise HTTPException(
                status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                detail="GPX file too large",
            )
        if not override_title and isinstance(payload.get("title"), str):
            override_title = payload["title"].strip() or None
        if not override_location and isinstance(payload.get("locationName"), str):
            override_location = payload["locationName"].strip() or None
        if not uploaded_filename and isinstance(payload.get("filename"), str):
            uploaded_filename = payload["filename"].strip() or None
    else:
        xml_bytes = await _read_request_body_limited(request, MAX_GPX_UPLOAD_BYTES)

    return await asyncio.to_thread(
        _admin_import_gpx_sync,
        valid_user_id=valid_user_id,
        xml_bytes=xml_bytes,
        override_title=override_title,
        override_location=override_location,
        uploaded_filename=uploaded_filename,
    )


# MARK: - Admin System Ops & Hot Backup Download Endpoints


@app.get(
    "/api/admin/system",
    response_model=AdminSystemResponse,
    dependencies=[Depends(verify_admin_auth)],
)
def admin_system_status() -> AdminSystemResponse:
    wait_pending_backups(timeout=3.0)
    user_ids = list_existing_user_ids()
    meta_map = get_all_user_meta()
    total_rides = 0
    backups_list: list[AdminUserBackupsItem] = []

    for uid in user_ids:
        paths = get_user_storage_paths(uid)
        if paths.db_path.exists():
            try:
                with closing(sqlite3.connect(paths.db_path, check_same_thread=False)) as conn:
                    conn.execute("PRAGMA busy_timeout=5000;")
                    row = conn.execute("SELECT COUNT(*) FROM rides;").fetchone()
                    if row is not None:
                        total_rides += int(row[0] or 0)
            except sqlite3.Error:
                pass

        user_files: list[AdminBackupFileItem] = []
        if paths.backups_dir.exists():
            for fpath in sorted(paths.backups_dir.glob("velopro_*.db"), key=lambda p: p.name, reverse=True):
                if not BACKUP_FILENAME_PATTERN.fullmatch(fpath.name) or not fpath.is_file():
                    continue
                try:
                    st = fpath.stat()
                except OSError:
                    continue
                user_files.append(
                    AdminBackupFileItem(
                        filename=fpath.name,
                        sizeBytes=st.st_size,
                        sizeMb=round(st.st_size / (1024.0 * 1024.0), 3),
                        modifiedAt=format_iso8601_utc(datetime.fromtimestamp(st.st_mtime, tz=timezone.utc)),
                    )
                )
        backups_list.append(
            AdminUserBackupsItem(
                userId=uid,
                alias=meta_map.get(uid, {}).get("alias", ""),
                files=user_files[:BACKUP_RETENTION_DAYS],
            )
        )

    total_disk_bytes = _compute_directory_size_bytes(get_data_dir())
    return AdminSystemResponse(
        serverVersion=app.version,
        serverTimeUtc=utc_now_iso(),
        totalDiskUsageBytes=total_disk_bytes,
        totalDiskUsageMb=round(total_disk_bytes / (1024.0 * 1024.0), 3),
        userCount=len(user_ids),
        totalRideCount=total_rides,
        aiQueueStatus=_analysis_scheduler.get_status_snapshot(),
        recentAuditLogs=read_recent_audit_logs(limit=50),
        backups=backups_list,
    )


@app.get(
    "/api/admin/users/{user_id}/backups/{filename}",
    dependencies=[Depends(verify_admin_auth)],
)
def admin_download_backup(
    user_id: str,
    filename: str,
) -> FileResponse:
    paths = ensure_existing_user_paths(user_id)
    cleaned_name = filename.strip()
    if not BACKUP_FILENAME_PATTERN.fullmatch(cleaned_name):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid backup filename format",
        )
    backups_root = paths.backups_dir.resolve()
    target_path = (backups_root / cleaned_name).resolve()
    if target_path.parent != backups_root:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Invalid backup path",
        )
    if not target_path.exists() or not target_path.is_file():
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Backup file not found",
        )

    append_admin_audit_log(
        "download_backup",
        target_user_id=paths.user_id,
        detail=f"filename={cleaned_name}",
    )
    return FileResponse(
        path=target_path,
        media_type="application/x-sqlite3",
        filename=f"{paths.user_id}_{cleaned_name}",
    )


@app.post(
    "/api/admin/users/{user_id}/rides/{ride_id}/analysis",
    response_model=RideAnalysisReportResponse,
    dependencies=[Depends(verify_admin_auth)],
)
async def admin_generate_ride_analysis(
    user_id: str,
    ride_id: str,
    force: Annotated[bool, Query(description="Set true to bypass cache and regenerate")] = False,
) -> RideAnalysisReportResponse:
    paths = await asyncio.to_thread(ensure_existing_user_paths, user_id)
    normalized_id = normalize_ride_id(ride_id)
    report = await _analysis_scheduler.request_foreground(
        user_id=paths.user_id,
        ride_id=normalized_id,
        force=force,
        max_hr=None,
        rest_hr=None,
        bike_type=None,
        post_workout_recovery=None,
        preserve_cached_recovery=True,
    )
    await asyncio.to_thread(
        append_admin_audit_log,
        "generate_ai_report",
        target_user_id=paths.user_id,
        target_ride_id=normalized_id,
        detail=f"force={force},cached={report.cached},model={report.model}",
    )
    return report


BATCH_REGENERATE_MAX_CONCURRENCY = 2


class AdminBatchRegenerateRequest(BaseModel):
    model_config = ConfigDict(allow_inf_nan=False)

    userId: str | None = None
    onlyOutdated: bool = True


class AdminBatchRegenerateStatusResponse(BaseModel):
    running: bool
    total: int
    completed: int
    succeeded: int
    failed: int
    currentUserId: str | None = None
    lastError: str | None = None
    startedAt: str | None = None
    finishedAt: str | None = None
    onlyOutdated: bool = True
    targetUserId: str | None = None


class AdminBatchAnalysisManager:
    """受控后台批量 AI 报告重刷管理器：单任务互斥防并发、上限 2 并发保护上游限流、不阻塞前台详情请求。"""

    def __init__(self) -> None:
        self._start_lock: asyncio.Lock | None = None
        self._start_lock_loop: asyncio.AbstractEventLoop | None = None
        self._task: asyncio.Task[None] | None = None
        self._running: bool = False
        self._total: int = 0
        self._completed: int = 0
        self._succeeded: int = 0
        self._failed: int = 0
        self._current_user_id: str | None = None
        self._last_error: str | None = None
        self._started_at: str | None = None
        self._finished_at: str | None = None
        self._only_outdated: bool = True
        self._target_user_id: str | None = None

    def _get_start_lock(self) -> asyncio.Lock:
        loop = asyncio.get_running_loop()
        if self._start_lock is None or self._start_lock_loop is not loop:
            self._start_lock = asyncio.Lock()
            self._start_lock_loop = loop
        return self._start_lock

    def get_status(self) -> AdminBatchRegenerateStatusResponse:
        return AdminBatchRegenerateStatusResponse(
            running=self._running,
            total=self._total,
            completed=self._completed,
            succeeded=self._succeeded,
            failed=self._failed,
            currentUserId=self._current_user_id,
            lastError=self._last_error,
            startedAt=self._started_at,
            finishedAt=self._finished_at,
            onlyOutdated=self._only_outdated,
            targetUserId=self._target_user_id,
        )

    @staticmethod
    def _collect_targets_sync(
        target_user_id: str | None,
        only_outdated: bool,
    ) -> tuple[str | None, list[tuple[str, str]]]:
        normalized_uid: str | None = None
        if target_user_id is not None and target_user_id.strip():
            paths = ensure_existing_user_paths(target_user_id.strip())
            normalized_uid = paths.user_id
            user_ids = [paths.user_id]
        else:
            user_ids = list_existing_user_ids()

        targets: list[tuple[str, str]] = []
        for uid in user_ids:
            paths = get_user_storage_paths(uid)
            if not paths.db_path.exists():
                continue
            with get_user_db(paths) as conn:
                if only_outdated:
                    rows = conn.execute(
                        """
                        SELECT r.id
                        FROM rides r
                        LEFT JOIN ride_ai_reports rep ON rep.ride_id = r.id
                        WHERE NOT (
                              (r.total_distance < 50.0 AND r.moving_time < 15.0)
                              OR (r.total_distance < 50.0 AND COALESCE(r.track_point_count, 0) <= 0)
                          )
                          AND (
                              rep.ride_id IS NULL
                              OR COALESCE(rep.schema_version, 0) < ?
                              OR rep.ride_updated_at != r.updated_at
                              OR rep.model = ?
                          )
                        ORDER BY r.start_date DESC, r.id ASC;
                        """,
                        (REPORT_SCHEMA_VERSION, RULE_FALLBACK_MODEL_NAME),
                    ).fetchall()
                else:
                    rows = conn.execute(
                        """
                        SELECT r.id
                        FROM rides r
                        WHERE NOT (
                              (r.total_distance < 50.0 AND r.moving_time < 15.0)
                              OR (r.total_distance < 50.0 AND COALESCE(r.track_point_count, 0) <= 0)
                          )
                        ORDER BY r.start_date DESC, r.id ASC;
                        """
                    ).fetchall()
                for row in rows:
                    targets.append((uid, str(row["id"])))
        return normalized_uid, targets

    async def start(
        self,
        *,
        user_id: str | None,
        only_outdated: bool,
    ) -> AdminBatchRegenerateStatusResponse:
        async with self._get_start_lock():
            if self._running or (self._task is not None and not self._task.done()):
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="Batch AI analysis regeneration is already running",
                )
            if not get_llm_api_key():
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Ride analysis service is not configured (missing LLM_API_KEY)",
                )

            normalized_uid, targets = await asyncio.to_thread(
                self._collect_targets_sync,
                user_id,
                only_outdated,
            )
            now_iso = utc_now_iso()
            self._total = len(targets)
            self._completed = 0
            self._succeeded = 0
            self._failed = 0
            self._last_error = None
            self._started_at = now_iso
            self._only_outdated = only_outdated
            self._target_user_id = normalized_uid

            if not targets:
                self._running = False
                self._current_user_id = None
                self._finished_at = now_iso
                await asyncio.to_thread(
                    append_admin_audit_log,
                    "batch_regenerate_ai_reports",
                    target_user_id=normalized_uid,
                    detail=f"onlyOutdated={only_outdated},total=0",
                )
                return self.get_status()

            self._running = True
            self._finished_at = None
            self._current_user_id = targets[0][0]
            await asyncio.to_thread(
                append_admin_audit_log,
                "batch_regenerate_ai_reports",
                target_user_id=normalized_uid,
                detail=f"onlyOutdated={only_outdated},total={len(targets)}",
            )
            self._task = asyncio.create_task(self._run_batch(targets))
            return self.get_status()

    async def _run_batch(self, targets: list[tuple[str, str]]) -> None:
        _analysis_scheduler._ensure_loop_primitives()
        sem = asyncio.Semaphore(BATCH_REGENERATE_MAX_CONCURRENCY)

        async def _process_one(uid: str, rid: str) -> None:
            async with sem:
                self._current_user_id = uid
                try:
                    await _analysis_scheduler.run_batch_item(
                        user_id=uid,
                        ride_id=rid,
                    )
                    self._succeeded += 1
                    self._completed += 1
                except asyncio.CancelledError:
                    raise
                except Exception as exc:
                    self._failed += 1
                    self._completed += 1
                    self._last_error = _sanitize_llm_error_text(
                        f"{uid}/{rid[:8]}: {type(exc).__name__}: {exc}"
                    )
                    logger.warning(
                        "Batch AI regeneration failed for user=%s ride=%s: %s",
                        uid,
                        rid,
                        self._last_error,
                    )

        try:
            await asyncio.gather(*(_process_one(uid, rid) for uid, rid in targets))
        except asyncio.CancelledError:
            self._last_error = "Batch task cancelled"
            raise
        finally:
            self._running = False
            self._current_user_id = None
            self._finished_at = utc_now_iso()

    async def stop(self) -> None:
        if self._task is not None and not self._task.done():
            self._task.cancel()
            try:
                await self._task
            except asyncio.CancelledError:
                pass
        self._task = None
        self._running = False
        self._current_user_id = None


_batch_regen_manager = AdminBatchAnalysisManager()


@app.post(
    "/api/admin/analysis/regenerate-all",
    response_model=AdminBatchRegenerateStatusResponse,
    dependencies=[Depends(verify_admin_auth)],
)
async def admin_batch_regenerate_analysis(
    body: AdminBatchRegenerateRequest | None = None,
    userId: Annotated[str | None, Query(description="Optional single userId scope")] = None,
    onlyOutdated: Annotated[bool | None, Query(description="Only regenerate schema_version < current or missing")] = None,
) -> AdminBatchRegenerateStatusResponse:
    eff_user_id = body.userId if (body is not None and body.userId is not None) else userId
    if onlyOutdated is not None:
        eff_only_outdated = onlyOutdated
    elif body is not None:
        eff_only_outdated = body.onlyOutdated
    else:
        eff_only_outdated = True

    return await _batch_regen_manager.start(
        user_id=eff_user_id,
        only_outdated=eff_only_outdated,
    )


@app.get(
    "/api/admin/analysis/regenerate-status",
    response_model=AdminBatchRegenerateStatusResponse,
    dependencies=[Depends(verify_admin_auth)],
)
async def admin_batch_regenerate_status() -> AdminBatchRegenerateStatusResponse:
    return _batch_regen_manager.get_status()


# MARK: - Admin Web UI Static Hosting (/admin)

ADMIN_STATIC_DIR = BASE_DIR / "admin"
ADMIN_STATIC_MEDIA_TYPES: dict[str, str] = {
    ".html": "text/html; charset=utf-8",
    ".css": "text/css; charset=utf-8",
    ".js": "application/javascript; charset=utf-8",
    ".mjs": "application/javascript; charset=utf-8",
    ".svg": "image/svg+xml",
    ".json": "application/json; charset=utf-8",
    ".png": "image/png",
    ".ico": "image/x-icon",
    ".woff2": "font/woff2",
}


def _serve_admin_static_file(relative_path: str) -> FileResponse:
    admin_root = ADMIN_STATIC_DIR.resolve()
    if not admin_root.exists() or not admin_root.is_dir():
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Admin UI is not installed")

    cleaned = relative_path.strip().lstrip("/")
    if not cleaned or "\x00" in cleaned:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Asset not found")

    target = (admin_root / cleaned).resolve()
    try:
        target.relative_to(admin_root)
    except ValueError as exc:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Invalid asset path") from exc

    if not target.exists() or not target.is_file():
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Asset not found")

    suffix = target.suffix.lower()
    media_type = ADMIN_STATIC_MEDIA_TYPES.get(suffix)
    if media_type is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Unsupported asset type")

    return FileResponse(
        path=target,
        media_type=media_type,
        headers={
            "Cache-Control": "no-cache",
            "X-Content-Type-Options": "nosniff",
        },
    )


@app.get("/admin", include_in_schema=False)
@app.get("/admin/", include_in_schema=False)
def serve_admin_index() -> FileResponse:
    return _serve_admin_static_file("index.html")


@app.get("/admin/{asset_path:path}", include_in_schema=False)
def serve_admin_asset(asset_path: str) -> FileResponse:
    return _serve_admin_static_file(asset_path)

