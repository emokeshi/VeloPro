from __future__ import annotations

import asyncio
import gzip
import json
import os
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
import uuid
import xml.etree.ElementTree as ET
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any
from unittest import mock

from fastapi.testclient import TestClient

SERVER_DIR = Path(__file__).resolve().parent
if str(SERVER_DIR) not in sys.path:
    sys.path.insert(0, str(SERVER_DIR))

import main as server_main  # noqa: E402


def _iso(dt: datetime) -> str:
    return dt.astimezone(timezone.utc).replace(microsecond=0).strftime("%Y-%m-%dT%H:%M:%SZ")


def _make_track_points(
    *,
    start_dt: datetime,
    count: int = 40,
    step_seconds: int = 5,
    speed_mps: float = 7.5,
    base_lat: float = 31.2304,
    base_lon: float = 121.4737,
    base_alt: float = 10.0,
    alt_step: float = 0.4,
    hr_base: int | None = 148,
    power_watts: float = 185.0,
) -> list[dict[str, Any]]:
    points: list[dict[str, Any]] = []
    cum_dist = 0.0
    for i in range(count):
        ts = start_dt + timedelta(seconds=i * step_seconds)
        if i > 0:
            cum_dist += speed_mps * step_seconds
        lat = base_lat + (cum_dist / 111_320.0)
        lon = base_lon
        alt = base_alt + i * alt_step
        hr = (hr_base + (i % 7) - 3) if hr_base is not None else None
        points.append(
            {
                "timestamp": _iso(ts),
                "latitude": round(lat, 6),
                "longitude": round(lon, 6),
                "altitude": round(alt, 1),
                "horizontalAccuracy": 4.0,
                "speed": round(speed_mps, 2),
                "heartRate": hr,
                "estimatedPower": round(power_watts + (i % 5) * 4.0, 2),
                "grade": round((alt_step / max(1.0, speed_mps * step_seconds)) * 100.0, 2),
                "distanceFromStart": round(cum_dist, 1),
            }
        )
    return points


def _make_ride_payload(
    *,
    ride_id: str | None = None,
    title: str = "滨江夜骑",
    location_name: str | None = "上海浦东",
    start_dt: datetime | None = None,
    track_points: list[dict[str, Any]] | None = None,
    hk_uuid: str | None = None,
    active_calories: float = 320.0,
) -> dict[str, Any]:
    rid = (ride_id or str(uuid.uuid4())).upper()
    s_dt = start_dt or (datetime.now(timezone.utc) - timedelta(hours=4)).replace(microsecond=0)
    pts = track_points if track_points is not None else _make_track_points(start_dt=s_dt)
    end_dt = datetime.fromisoformat(pts[-1]["timestamp"].replace("Z", "+00:00")) if pts else s_dt + timedelta(minutes=20)
    total_dist = pts[-1]["distanceFromStart"] if pts else 5000.0
    elapsed = max(1.0, (end_dt - s_dt).total_seconds())
    avg_speed = total_dist / elapsed if elapsed > 0 else 0.0
    hrs = [p["heartRate"] for p in pts if p.get("heartRate") is not None]
    pwrs = [p["estimatedPower"] for p in pts if p.get("estimatedPower", 0) > 0]
    return {
        "id": rid,
        "title": title,
        "startDate": _iso(s_dt),
        "endDate": _iso(end_dt),
        "totalDistance": total_dist,
        "movingTime": elapsed,
        "elapsedTime": elapsed,
        "totalElevationGain": 18.0,
        "totalElevationLoss": 4.0,
        "averageMovingSpeed": round(avg_speed, 3),
        "maxSpeed": round(avg_speed + 1.5, 3),
        "averageHeartRate": int(round(sum(hrs) / len(hrs))) if hrs else None,
        "maxHeartRate": max(hrs) if hrs else None,
        "averagePower": round(sum(pwrs) / len(pwrs), 1) if pwrs else None,
        "maxPower": round(max(pwrs), 1) if pwrs else None,
        "normalizedPowerWatts": round((sum(pwrs) / len(pwrs)) * 1.03, 1) if pwrs else None,
        "activeCalories": active_calories,
        "heartRateZoneSeconds": {"Z1": 60.0, "Z2": 120.0, "Z3": 15.0, "Z4": 0.0, "Z5": 0.0} if hrs else {},
        "healthKitWorkoutUUID": hk_uuid,
        "updatedAt": _iso(end_dt),
        "trackPoints": pts,
        "locationName": location_name,
    }


def _make_v4_llm_report(
    *,
    tag: str = "稳态有氧巡航",
    summary: str = "本次骑行节奏分布均衡，移动均速保持稳定，心肺区间落在舒适有氧范围内，后程未见明显衰减。",
    advice: str = "下次可选红绿灯更少的路段连续巡航 45 分钟，稳住 82 到 90 RPM 提升有氧巡航效率。",
) -> dict[str, Any]:
    insights = [
        {
            "category": "配速效率",
            "headline": "后半程配速稳定未见掉速",
            "metric": "+0.6 km/h",
            "metricLabel": "后半程变化",
            "detail": "前半程控制克制，后半程顺势小幅提速，路口启停后的再加速衔接顺畅，整体配速波动很小。",
            "tone": "green",
        },
        {
            "category": "心肺恢复",
            "headline": "有氧心率平稳体能留有余量",
            "metric": "148 bpm",
            "metricLabel": "平均心率",
            "detail": "心率主要落在有氧区间，后半程心率漂移幅度很小，说明当前巡航强度对心肺压力完全可控。",
            "tone": "blue",
        },
        {
            "category": "近期趋势",
            "headline": "输出连贯契合近期训练节奏",
            "metric": "2.64 W/kg",
            "metricLabel": "平均功重比",
            "detail": "本次功率与速度匹配良好，整场骑行没有出现无谓的猛踩猛停，适合作为周中耐力打底。",
            "tone": "orange",
        },
    ]
    return {
        "tag": tag,
        "summary": summary,
        "insights": insights,
        "highlights": server_main._insights_to_highlights(insights),
        "nextRideTarget": {
            "title": "下次骑行目标",
            "target": "连续骑行 45 分钟稳住 28.0 km/h",
            "tone": "orange",
        },
        "advice": advice,
    }


class VeloProAdminBackendIsolationTests(unittest.TestCase):
    API_KEY = "test-velopro-sync-api-key-001"
    ADMIN_PW = "Adm1nPass9876"
    USER_A = "u_alice123456"
    USER_B = "u_bob78901234"

    def setUp(self) -> None:
        self._tmpdir = tempfile.TemporaryDirectory(prefix="velopro_admin_test_")
        self.data_dir = Path(self._tmpdir.name)
        self._env_backup = {
            k: os.environ.get(k)
            for k in (
                "VELOPRO_DATA_DIR",
                "VELOPRO_API_KEY",
                "ADMIN_PASSWORD",
                "ADMIN_SESSION_SECRET",
                "ADMIN_LOGIN_FAIL_DELAY",
                "ADMIN_SECURE_COOKIE",
                "TRUSTED_PROXY_IPS",
                "MAX_REQUEST_BODY_BYTES",
                "MAX_TRACK_DECOMPRESSED_BYTES",
                "LLM_API_KEY",
                "LLM_API_BASE",
                "LLM_MODEL",
                "LLM_FALLBACK_MODEL",
                "LLM_REQUEST_TIMEOUT_SECONDS",
                "LLM_MAX_TOKENS",
                "LLM_THINKING_MODE",
            )
        }
        os.environ["VELOPRO_DATA_DIR"] = str(self.data_dir)
        os.environ["VELOPRO_API_KEY"] = self.API_KEY
        os.environ["ADMIN_PASSWORD"] = self.ADMIN_PW
        os.environ["ADMIN_SESSION_SECRET"] = "unit-test-session-secret-xyz"
        os.environ["ADMIN_LOGIN_FAIL_DELAY"] = "0.02"
        for k in (
            "ADMIN_SECURE_COOKIE",
            "TRUSTED_PROXY_IPS",
            "MAX_REQUEST_BODY_BYTES",
            "MAX_TRACK_DECOMPRESSED_BYTES",
            "LLM_API_KEY",
            "LLM_API_BASE",
            "LLM_MODEL",
            "LLM_FALLBACK_MODEL",
            "LLM_REQUEST_TIMEOUT_SECONDS",
            "LLM_MAX_TOKENS",
            "LLM_THINKING_MODE",
        ):
            os.environ.pop(k, None)

        # Reset mutable global rate-limit, revocation, storage, gear, TTS, audit & backup caches between tests
        server_main._admin_login_failures.clear()
        server_main._admin_revoked_tokens.clear()
        server_main._last_backup_at_by_user.clear()
        server_main._backup_user_locks.clear()
        server_main.invalidate_user_storage_ready_cache()
        server_main._invalidate_gear_token_cache_for_user()
        server_main._tts_cache_entry_count = None
        server_main._tts_cache_tracked_dir = None
        server_main._admin_audit_line_count = None
        server_main._admin_audit_tracked_path = None
        server_main._clear_weather_wind_caches()

        # Keep entire backend test suite 100% offline: never reach live Open-Meteo during unittest
        self._orig_open_meteo_get_json = server_main._open_meteo_get_json

        async def _offline_open_meteo_stub(
            url: str,
            params: dict[str, Any],
            *,
            timeout: float = server_main.OPEN_METEO_TIMEOUT_SECONDS,
        ) -> dict[str, Any] | None:
            return None

        server_main._open_meteo_get_json = _offline_open_meteo_stub

        self._client_cm = TestClient(
            server_main.app,
            headers={server_main.ADMIN_CSRF_HEADER_NAME: server_main.ADMIN_CSRF_HEADER_VALUE},
        )
        self.client = self._client_cm.__enter__()

    def tearDown(self) -> None:
        try:
            self._client_cm.__exit__(None, None, None)
        finally:
            server_main._open_meteo_get_json = self._orig_open_meteo_get_json
            server_main._clear_weather_wind_caches()
            for k, v in self._env_backup.items():
                if v is None:
                    os.environ.pop(k, None)
                else:
                    os.environ[k] = v
            server_main.invalidate_user_storage_ready_cache()
            server_main._invalidate_gear_token_cache_for_user()
            self._tmpdir.cleanup()

    def _sync_headers(self, user_id: str) -> dict[str, str]:
        return {"X-API-Key": self.API_KEY, "X-User-Id": user_id}

    def _upload_ride(self, user_id: str, payload: dict[str, Any]) -> str:
        res = self.client.post("/api/rides", json=payload, headers=self._sync_headers(user_id))
        self.assertEqual(res.status_code, 200, res.text)
        return res.json()["serverId"]

    def _login_admin(self, password: str | None = None) -> dict[str, Any]:
        res = self.client.post(
            "/api/admin/login",
            json={"password": password if password is not None else self.ADMIN_PW},
        )
        self.assertEqual(res.status_code, 200, res.text)
        return res.json()

    # 1. Auth, Cookie/Token/API-Key, Brute-Force Protection, Path Traversal
    def test_admin_auth_session_logout_and_rate_limit(self) -> None:
        # Unauthenticated session check
        sess = self.client.get("/api/admin/session")
        self.assertEqual(sess.status_code, 200)
        self.assertFalse(sess.json()["authenticated"])

        # Protected admin endpoints must return 401 without credentials
        for method, path in (
            ("GET", "/api/admin/users"),
            ("GET", "/api/admin/system"),
            ("GET", f"/api/admin/users/{self.USER_A}/rides"),
            ("POST", "/api/admin/rides/copy"),
            ("POST", f"/api/admin/users/{self.USER_A}/rides/merge"),
            ("POST", f"/api/admin/users/{self.USER_A}/import-gpx"),
        ):
            r = self.client.request(method, path)
            self.assertEqual(r.status_code, 401, f"{method} {path} should require auth")

        # Tampered token must be rejected
        r_bad_tok = self.client.get(
            "/api/admin/users",
            headers={"X-Admin-Token": "eyJzdWIiOiJhZG1pbiJ9.invalid_signature"},
        )
        self.assertEqual(r_bad_tok.status_code, 401)

        # Wrong password -> 401
        r_wrong = self.client.post("/api/admin/login", json={"password": "wrong-password"})
        self.assertEqual(r_wrong.status_code, 401)

        # Correct password -> 200 + HttpOnly SameSite=Strict cookie (NO plaintext token in JSON body)
        login_res = self.client.post("/api/admin/login", json={"password": self.ADMIN_PW})
        self.assertEqual(login_res.status_code, 200)
        set_cookie_header = login_res.headers.get("set-cookie", "")
        self.assertIn("velopro_admin_session=", set_cookie_header)
        self.assertIn("httponly", set_cookie_header.lower())
        self.assertIn("samesite=strict", set_cookie_header.lower())
        self.assertNotIn("token", login_res.json())
        self.assertTrue(login_res.json()["authenticated"])
        self.assertTrue(login_res.json()["expiresAt"])
        token = login_res.cookies.get(server_main.ADMIN_SESSION_COOKIE_NAME)
        self.assertTrue(token)

        # Cookie auth and X-Admin-Token header both work while session is active
        sess_ok = self.client.get("/api/admin/session")
        self.assertTrue(sess_ok.json()["authenticated"])
        self.assertEqual(sess_ok.json()["authMethod"], "cookie")
        self.assertEqual(self.client.get("/api/admin/users").status_code, 200)
        self.assertEqual(
            self.client.get("/api/admin/users", headers={"X-Admin-Token": token}).status_code,
            200,
        )

        # Logout clears cookie AND revokes token server-side immediately
        logout_res = self.client.post("/api/admin/logout")
        self.assertEqual(logout_res.status_code, 200)
        self.assertFalse(self.client.get("/api/admin/session").json()["authenticated"])
        self.assertEqual(self.client.get("/api/admin/users").status_code, 401)
        self.assertEqual(
            self.client.get("/api/admin/users", headers={"X-Admin-Token": token}).status_code,
            401,
        )

        # Client VELOPRO_API_KEY MUST be rejected on /api/admin/* endpoints
        self.assertEqual(
            self.client.get("/api/admin/users", headers={"X-API-Key": self.API_KEY}).status_code,
            401,
        )
        sess_with_api_key = self.client.get("/api/admin/session", headers={"X-API-Key": self.API_KEY})
        self.assertEqual(sess_with_api_key.status_code, 200)
        self.assertFalse(sess_with_api_key.json()["authenticated"])
        self.assertEqual(
            self.client.post("/api/admin/login", json={"password": self.API_KEY}).status_code,
            401,
        )

        # Ordinary client sync endpoint with VELOPRO_API_KEY still works normally
        self.assertEqual(
            self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).status_code,
            200,
        )

        # Reset login failure bucket before testing exact rate-limit threshold
        server_main._admin_login_failures.clear()

        # Brute-force rate limit triggers 429 after 10 failures
        for _ in range(server_main.ADMIN_LOGIN_MAX_FAILURES):
            r_fail = self.client.post("/api/admin/login", json={"password": "bad"})
            self.assertEqual(r_fail.status_code, 401)
        r_blocked = self.client.post("/api/admin/login", json={"password": self.ADMIN_PW})
        self.assertEqual(r_blocked.status_code, 429)

    def test_admin_auth_fail_closed_without_admin_password_and_decoupled_from_api_key(self) -> None:
        # 1. Mint a valid session while ADMIN_PASSWORD is set, then unset ADMIN_PASSWORD
        self._login_admin()
        token = self.client.cookies.get(server_main.ADMIN_SESSION_COOKIE_NAME)
        self.assertTrue(token)
        self.assertEqual(self.client.get("/api/admin/users").status_code, 200)

        for unset_value in (None, "   "):
            if unset_value is None:
                os.environ.pop("ADMIN_PASSWORD", None)
            else:
                os.environ["ADMIN_PASSWORD"] = unset_value

            # Fail-closed: login with VELOPRO_API_KEY or any password MUST return 503 (never fallback)
            r_login_api_key = self.client.post("/api/admin/login", json={"password": self.API_KEY})
            self.assertEqual(r_login_api_key.status_code, 503)

            # Protected admin routes fail closed with 503 regardless of X-API-Key, cookie, or X-Admin-Token
            self.assertEqual(
                self.client.get("/api/admin/users", headers={"X-API-Key": self.API_KEY}).status_code,
                503,
            )
            self.assertEqual(
                self.client.get("/api/admin/users", headers={"X-Admin-Token": token}).status_code,
                503,
            )
            self.assertFalse(
                self.client.get("/api/admin/session", headers={"X-API-Key": self.API_KEY}).json()["authenticated"]
            )

            # Ordinary client sync endpoint remains completely unaffected
            self.assertEqual(
                self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).status_code,
                200,
            )

        # 2. With ADMIN_PASSWORD set and ADMIN_SESSION_SECRET unset, session signing derives only from ADMIN_PASSWORD
        os.environ["ADMIN_PASSWORD"] = self.ADMIN_PW
        os.environ.pop("ADMIN_SESSION_SECRET", None)
        self._login_admin()
        derived_token = self.client.cookies.get(server_main.ADMIN_SESSION_COOKIE_NAME)
        self.assertTrue(derived_token)
        self.client.cookies.clear()

        # Rotating VELOPRO_API_KEY must not break admin session verification
        os.environ["VELOPRO_API_KEY"] = "rotated-different-client-sync-key"
        self.assertEqual(
            self.client.get("/api/admin/users", headers={"X-Admin-Token": derived_token}).status_code,
            200,
        )
        self.assertEqual(
            self.client.get("/api/admin/users", headers={"X-API-Key": os.environ["VELOPRO_API_KEY"]}).status_code,
            401,
        )

    def test_upsert_empty_track_points_preserves_existing_server_tracks(self) -> None:
        base_t = datetime(2026, 11, 25, 3, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=40, step_seconds=5, speed_mps=8.0)
        payload = _make_ride_payload(title="原始完整骑行", start_dt=base_t, track_points=pts)
        ride_id = self._upload_ride(self.USER_A, payload)

        # Confirm initial 40 points stored
        initial_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(initial_tracks.status_code, 200)
        self.assertEqual(len(initial_tracks.json()), 40)

        # Re-upsert same ride with trackPoints: [] (simulating client missing local track file)
        empty_tracks_payload = dict(payload)
        empty_tracks_payload["title"] = "二次补传不应清空轨迹"
        empty_tracks_payload["updatedAt"] = _iso(base_t + timedelta(hours=1))
        empty_tracks_payload["trackPoints"] = []
        res_empty = self.client.post(
            "/api/rides",
            json=empty_tracks_payload,
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(res_empty.status_code, 200, res_empty.text)

        # Server MUST preserve original 40 points and trackPointCount == 40
        rides_after = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(len(rides_after), 1)
        self.assertEqual(rides_after[0]["title"], "二次补传不应清空轨迹")
        self.assertEqual(rides_after[0]["trackPointCount"], 40)

        preserved_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(preserved_tracks), 40)
        self.assertAlmostEqual(preserved_tracks[0]["latitude"], pts[0]["latitude"], places=5)
        self.assertAlmostEqual(preserved_tracks[-1]["distanceFromStart"], pts[-1]["distanceFromStart"], places=1)

        # Re-upsert omitting trackPoints key completely also preserves existing tracks
        omitted_tracks_payload = dict(empty_tracks_payload)
        omitted_tracks_payload.pop("trackPoints", None)
        omitted_tracks_payload["updatedAt"] = _iso(base_t + timedelta(hours=2))
        res_omitted = self.client.post(
            "/api/rides",
            json=omitted_tracks_payload,
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(res_omitted.status_code, 200, res_omitted.text)
        tracks_after_omitted = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(tracks_after_omitted), 40)

        # Brand-new genuinely trackless ride with trackPoints: [] still works cleanly
        trackless_payload = _make_ride_payload(title="无轨迹室内骑行", start_dt=base_t + timedelta(hours=3), track_points=[])
        trackless_id = self._upload_ride(self.USER_A, trackless_payload)
        trackless_tracks = self.client.get(
            f"/api/rides/{trackless_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(trackless_tracks.status_code, 200)
        self.assertEqual(trackless_tracks.json(), [])

    def test_path_traversal_and_invalid_params_blocked(self) -> None:
        self._login_admin()
        self._upload_ride(self.USER_A, _make_ride_payload())

        # Invalid user IDs / traversal attempts
        for bad_uid in ("..%2Fadmin_meta", "u_short", "INVALID_USER", "u_abc..12345"):
            res = self.client.get(f"/api/admin/users/{bad_uid}/rides")
            self.assertIn(res.status_code, (400, 404), f"bad_uid={bad_uid} got {res.status_code}")

        # Backup filename traversal attempts (URL-encoded slashes may be 404 at router or 400 at handler)
        for bad_file in ("..%2Fvelopro.db", "..%2F..%2Fadmin_meta.db"):
            res = self.client.get(f"/api/admin/users/{self.USER_A}/backups/{bad_file}")
            self.assertIn(res.status_code, (400, 404), f"bad_file={bad_file} got {res.status_code}")
        for bad_file in ("..velopro.db", "velopro.db", "velopro_20261126.db.bak"):
            res = self.client.get(f"/api/admin/users/{self.USER_A}/backups/{bad_file}")
            self.assertEqual(res.status_code, 400, f"bad_file={bad_file} should be 400, got {res.status_code}")
        # Direct handler call with raw traversal path must raise 400
        with self.assertRaises(server_main.HTTPException) as ctx:
            server_main.admin_download_backup(self.USER_A, "../velopro.db")
        self.assertEqual(ctx.exception.status_code, 400)

        # Copy traversal attempt
        res_copy = self.client.post(
            "/api/admin/rides/copy",
            json={
                "sourceUserId": "../etc",
                "sourceRideId": str(uuid.uuid4()),
                "targetUserId": self.USER_B,
            },
        )
        self.assertEqual(res_copy.status_code, 400)

    # 2. User Overview, Isolated Admin Meta, Profile, Tombstones & Delete User
    def test_user_overview_metadata_isolation_and_management(self) -> None:
        hk_uuid = str(uuid.uuid4()).upper()
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(
                title="清晨滨江",
                location_name="徐汇滨江",
                start_dt=datetime.now(timezone.utc).replace(microsecond=0),
                hk_uuid=hk_uuid,
            ),
        )
        self.client.post(
            "/api/ignored-healthkit",
            json={"uuid": hk_uuid},
            headers=self._sync_headers(self.USER_A),
        )
        self._login_admin()

        # Patch alias, tagColor, and physiological profile
        patch_res = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={
                "alias": "我自己",
                "tagColor": "#007AFF",
                "maxHr": 195,
                "restHr": 52,
                "bikeType": "road",
            },
        )
        self.assertEqual(patch_res.status_code, 200, patch_res.text)
        patched = patch_res.json()
        self.assertEqual(patched["alias"], "我自己")
        self.assertEqual(patched["userProfile"]["maxHr"], 195)
        self.assertEqual(patched["userProfile"]["restHr"], 52)
        self.assertEqual(patched["userProfile"]["bikeType"], "road")
        self.assertEqual(patched["ignoredHealthKitCount"], 1)
        self.assertEqual(len(patched["weeklyKm"]), 12)
        self.assertGreater(patched["weeklyKm"][-1], 0.0)
        self.assertGreater(patched["diskUsageBytes"], 0)

        # Verify admin_meta.db is isolated from user's velopro.db
        self.assertTrue((self.data_dir / "admin_meta.db").exists())
        user_db_path = self.data_dir / "users" / self.USER_A / "velopro.db"
        with closing(sqlite3.connect(user_db_path)) as conn:
            tables = {r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table';").fetchall()}
        self.assertNotIn("user_meta", tables)

        # List users includes full profile & stats
        list_res = self.client.get("/api/admin/users")
        self.assertEqual(list_res.status_code, 200)
        users = list_res.json()["users"]
        self.assertEqual(len(users), 1)
        self.assertEqual(users[0]["userId"], self.USER_A)
        self.assertEqual(users[0]["alias"], "我自己")
        self.assertEqual(users[0]["rideCount"], 1)

        # Clear ignored HealthKit tombstones
        clear_hk = self.client.delete(f"/api/admin/users/{self.USER_A}/ignored-healthkit")
        self.assertEqual(clear_hk.status_code, 200)
        self.assertEqual(clear_hk.json()["clearedCount"], 1)

        # Verify rides list filter & detail & patch & delete
        q_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides", params={"q": "徐汇"})
        self.assertEqual(q_res.status_code, 200)
        self.assertEqual(q_res.json()["total"], 1)

        detail_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{ride_id}", params={"max_points": 50})
        self.assertEqual(detail_res.status_code, 200)
        detail = detail_res.json()
        self.assertEqual(detail["ride"]["id"], ride_id)
        self.assertEqual(detail["totalTrackPointCount"], 40)
        self.assertEqual(detail["previewTrackPoints"][0]["index"], 0)
        self.assertEqual(detail["previewTrackPoints"][-1]["index"], 39)

        # Patch ride refreshes updated_at for ?since= incremental sync
        old_updated = detail["ride"]["updatedAt"]
        edit_res = self.client.patch(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}",
            json={"title": "徐汇滨江晚风", "locationName": "上海徐汇"},
        )
        self.assertEqual(edit_res.status_code, 200)
        self.assertEqual(edit_res.json()["title"], "徐汇滨江晚风")
        self.assertGreater(edit_res.json()["updatedAt"], old_updated)

        # Mobile incremental sync sees the updated ride via synced_at cursor
        sync_pull = self.client.get(
            "/api/rides",
            params={"since": edit_res.json()["syncedAt"]},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(sync_pull.status_code, 200)
        self.assertTrue(sync_pull.headers.get("x-server-cursor"))
        self.assertEqual(len(sync_pull.json()), 1)
        self.assertEqual(sync_pull.json()[0]["title"], "徐汇滨江晚风")

        # Delete ride with record_tombstone=false does NOT add tombstone
        del_ride = self.client.delete(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}",
            params={"record_tombstone": "false"},
        )
        self.assertEqual(del_ride.status_code, 200)
        self.assertFalse(del_ride.json()["tombstoneRecorded"])

        # Delete user clears directory and writes audit log
        del_user = self.client.delete(f"/api/admin/users/{self.USER_A}")
        self.assertEqual(del_user.status_code, 200)
        self.assertFalse((self.data_dir / "users" / self.USER_A).exists())
        audit_log = (self.data_dir / "admin_audit.log").read_text(encoding="utf-8")
        self.assertIn("delete_user", audit_log)

    # 3. Cross-User Copy (clearHeartRate=True, source untouched)
    def test_cross_user_copy_clears_heart_rate_and_preserves_source(self) -> None:
        hk_uuid = str(uuid.uuid4()).upper()
        src_payload = _make_ride_payload(
            title="滴水湖环线",
            location_name="上海临港",
            hk_uuid=hk_uuid,
            active_calories=650.0,
        )
        src_id = self._upload_ride(self.USER_A, src_payload)
        self._login_admin()

        copy_res = self.client.post(
            "/api/admin/rides/copy",
            json={
                "sourceUserId": self.USER_A,
                "sourceRideId": src_id,
                "targetUserId": self.USER_B,
                "clearHeartRate": True,
                "customTitle": "临港同骑副本",
            },
        )
        self.assertEqual(copy_res.status_code, 200, copy_res.text)
        copied = copy_res.json()["ride"]
        new_id = copied["id"]

        # Verify target ride properties
        self.assertNotEqual(new_id, src_id)
        self.assertEqual(new_id, new_id.upper())
        self.assertEqual(copied["title"], "临港同骑副本")
        self.assertIsNone(copied["healthKitWorkoutUUID"])
        self.assertIsNone(copied["averageHeartRate"])
        self.assertIsNone(copied["maxHeartRate"])
        self.assertEqual(sum(copied["heartRateZoneSeconds"].values()), 0.0)
        self.assertAlmostEqual(copied["totalDistance"], src_payload["totalDistance"], places=1)
        self.assertGreater(copied["activeCalories"], 0.0)
        self.assertNotAlmostEqual(copied["activeCalories"], 650.0, places=0)  # recomputed from mechanical work

        # Verify every copied track point has heartRate == None
        tgt_tracks = self.client.get(
            f"/api/rides/{new_id}/tracks",
            headers=self._sync_headers(self.USER_B),
        )
        self.assertEqual(tgt_tracks.status_code, 200)
        tgt_pts = tgt_tracks.json()
        self.assertEqual(len(tgt_pts), len(src_payload["trackPoints"]))
        self.assertTrue(all(pt["heartRate"] is None for pt in tgt_pts))

        # Verify source user's ride and tracks are completely untouched
        src_detail = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{src_id}").json()["ride"]
        self.assertEqual(src_detail["title"], "滴水湖环线")
        self.assertEqual(src_detail["healthKitWorkoutUUID"], hk_uuid)
        self.assertIsNotNone(src_detail["averageHeartRate"])
        self.assertEqual(src_detail["activeCalories"], 650.0)
        src_tracks = self.client.get(
            f"/api/rides/{src_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertTrue(all(pt["heartRate"] is not None for pt in src_tracks))

    # 4. Same-User Merge Two Rides (distance chaining & rest gap excluded from movingTime)
    def test_merge_two_rides_chains_distance_and_excludes_break_from_moving_time(self) -> None:
        base_t = datetime(2026, 11, 20, 1, 0, 0, tzinfo=timezone.utc)
        # Segment 1: 21 points, 5s apart => 100s moving, 8.0 m/s => 800m
        pts_1 = _make_track_points(
            start_dt=base_t,
            count=21,
            step_seconds=5,
            speed_mps=8.0,
            base_alt=20.0,
            alt_step=0.5,
            hr_base=140,
            power_watts=170.0,
        )
        # 30-minute coffee break (1800s) between segments!
        seg2_start = base_t + timedelta(seconds=100 + 1800)
        # Segment 2: 31 points, 5s apart => 150s moving, 10.0 m/s => 1500m
        pts_2 = _make_track_points(
            start_dt=seg2_start,
            count=31,
            step_seconds=5,
            speed_mps=10.0,
            base_lat=pts_1[-1]["latitude"],
            base_lon=pts_1[-1]["longitude"],
            base_alt=30.0,
            alt_step=0.4,
            hr_base=160,
            power_watts=210.0,
        )

        id_1 = self._upload_ride(self.USER_A, _make_ride_payload(title="去程", start_dt=base_t, track_points=pts_1))
        id_2 = self._upload_ride(self.USER_A, _make_ride_payload(title="返程", start_dt=seg2_start, track_points=pts_2))
        self._login_admin()

        # Pass IDs in reverse order to verify chronological sorting
        merge_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={
                "rideIds": [id_2, id_1],
                "newTitle": "往返全程合并",
                "deleteOriginals": False,
            },
        )
        self.assertEqual(merge_res.status_code, 200, merge_res.text)
        body = merge_res.json()
        self.assertEqual(body["mergedFrom"], [id_1, id_2])
        self.assertFalse(body["deletedOriginals"])

        merged = body["ride"]
        self.assertEqual(merged["title"], "往返全程合并")
        self.assertAlmostEqual(merged["totalDistance"], 2300.0, delta=2.0)
        # Moving time MUST be 100s + 150s = 250s (30-min gap excluded!)
        self.assertAlmostEqual(merged["movingTime"], 250.0, delta=1.0)
        # Elapsed time MUST include the 1800s break: 100 + 1800 + 150 = 2050s
        self.assertAlmostEqual(merged["elapsedTime"], 2050.0, delta=1.0)
        self.assertAlmostEqual(merged["averageMovingSpeed"], merged["totalDistance"] / merged["movingTime"], places=2)
        self.assertGreaterEqual(merged["maxSpeed"], merged["averageMovingSpeed"])
        self.assertIsNotNone(merged["averageHeartRate"])
        self.assertGreater(merged["averageHeartRate"], 145)
        self.assertLess(merged["averageHeartRate"], 160)
        self.assertGreater(merged["totalElevationGain"], 15.0)
        self.assertIsNotNone(merged["averagePower"])
        self.assertIsNotNone(merged["normalizedPowerWatts"])
        self.assertLessEqual(merged["averagePower"], merged["normalizedPowerWatts"])
        self.assertLessEqual(merged["normalizedPowerWatts"], merged["maxPower"])

        # Verify merged track distances are monotonic and chained seamlessly
        merged_tracks = self.client.get(
            f"/api/rides/{merged['id']}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(merged_tracks), 52)
        self.assertEqual(merged_tracks[0]["distanceFromStart"], 0.0)
        self.assertAlmostEqual(merged_tracks[20]["distanceFromStart"], 800.0, delta=1.0)
        self.assertAlmostEqual(merged_tracks[21]["distanceFromStart"], 800.0, delta=1.0)
        self.assertAlmostEqual(merged_tracks[-1]["distanceFromStart"], 2300.0, delta=1.0)
        for i in range(1, len(merged_tracks)):
            self.assertGreaterEqual(merged_tracks[i]["distanceFromStart"], merged_tracks[i - 1]["distanceFromStart"])

        # Originals are still intact when deleteOriginals=False
        all_rides = self.client.get(f"/api/admin/users/{self.USER_A}/rides").json()["rides"]
        self.assertEqual(len(all_rides), 3)

        # Merge again with deleteOriginals=True removes the original segments cleanly
        merge_del = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={
                "rideIds": [id_1, id_2],
                "newTitle": "往返全程（清理旧段）",
                "deleteOriginals": True,
            },
        )
        self.assertEqual(merge_del.status_code, 200, merge_del.text)
        remaining_ids = {r["id"] for r in self.client.get(f"/api/admin/users/{self.USER_A}/rides").json()["rides"]}
        self.assertNotIn(id_1, remaining_ids)
        self.assertNotIn(id_2, remaining_ids)
        self.assertIn(merge_del.json()["ride"]["id"], remaining_ids)

    # 5. Web Crop Ride
    def test_crop_ride_rebases_distance_and_invalidates_ai_cache(self) -> None:
        base_t = datetime(2026, 11, 21, 2, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=41, step_seconds=5, speed_mps=8.0, power_watts=200.0)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="待裁剪骑行", start_dt=base_t, track_points=pts, active_calories=400.0),
        )
        # Seed a cached AI report to verify crop clears it
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            conn.execute(
                """
                INSERT INTO ride_ai_reports (ride_id, ride_updated_at, model, report_json, generated_at, schema_version)
                VALUES (?, ?, 'test', '{}', ?, 3);
                """,
                (ride_id, _iso(base_t + timedelta(seconds=200)), _iso(base_t)),
            )
            conn.commit()

        self._login_admin()

        # Invalid range rejected
        bad_crop = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": 20, "endIndex": 20},
        )
        self.assertEqual(bad_crop.status_code, 400)

        # Valid crop: indices 10..30 => 21 points, 20 intervals * 5s = 100s, 800m (half of 1600m)
        crop_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": 10, "endIndex": 30},
        )
        self.assertEqual(crop_res.status_code, 200, crop_res.text)
        data = crop_res.json()
        self.assertEqual(data["originalPointCount"], 41)
        self.assertEqual(data["croppedPointCount"], 21)

        cropped = data["ride"]
        self.assertAlmostEqual(cropped["totalDistance"], 800.0, delta=2.0)
        self.assertAlmostEqual(cropped["movingTime"], 100.0, delta=1.0)
        self.assertAlmostEqual(cropped["activeCalories"], 200.0, delta=15.0)
        self.assertEqual(cropped["trackPointCount"], 21)

        # Rebased distance starts at 0
        cropped_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(cropped_tracks), 21)
        self.assertEqual(cropped_tracks[0]["distanceFromStart"], 0.0)
        self.assertAlmostEqual(cropped_tracks[-1]["distanceFromStart"], 800.0, delta=1.0)

        # Old AI cache cleared
        with server_main.get_user_db(paths) as conn:
            cnt = conn.execute("SELECT COUNT(*) FROM ride_ai_reports WHERE ride_id = ?;", (ride_id,)).fetchone()[0]
        self.assertEqual(cnt, 0)

    # 6. GPX Export & GPX Import (with HR & Power extensions + XXE defense)
    def test_gpx_export_and_import_roundtrip_and_xxe_guard(self) -> None:
        base_t = datetime(2026, 11, 22, 0, 30, 0, tzinfo=timezone.utc)
        pts = _make_track_points(
            start_dt=base_t,
            count=25,
            step_seconds=4,
            speed_mps=7.0,
            alt_step=0.5,
            hr_base=152,
            power_watts=195.0,
        )
        src_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="西湖晨骑 & 龙井", start_dt=base_t, track_points=pts),
        )
        self._login_admin()

        # Export GPX 1.1
        gpx_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{src_id}/gpx")
        self.assertEqual(gpx_res.status_code, 200)
        self.assertIn("application/gpx+xml", gpx_res.headers["content-type"])
        self.assertIn("attachment;", gpx_res.headers["content-disposition"])
        gpx_bytes = gpx_res.content
        gpx_text = gpx_bytes.decode("utf-8")
        self.assertIn("gpxtpx:hr", gpx_text)
        self.assertIn("<power>", gpx_text)

        # Validate exported XML structure
        root = ET.fromstring(gpx_bytes)
        self.assertEqual(root.attrib.get("version"), "1.1")
        trkpts = [el for el in root.iter() if el.tag.endswith("trkpt")]
        self.assertEqual(len(trkpts), 25)

        # Import exported GPX into USER_B via multipart form-data
        import_res = self.client.post(
            f"/api/admin/users/{self.USER_B}/import-gpx",
            files={"file": ("westlake.gpx", gpx_bytes, "application/gpx+xml")},
            data={"locationName": "杭州西湖"},
        )
        self.assertEqual(import_res.status_code, 200, import_res.text)
        imported = import_res.json()
        self.assertEqual(imported["importedPointCount"], 25)
        imp_ride = imported["ride"]
        self.assertEqual(imp_ride["title"], "西湖晨骑 & 龙井")
        self.assertEqual(imp_ride["locationName"], "杭州西湖")
        self.assertGreater(imp_ride["totalDistance"], 600.0)
        self.assertAlmostEqual(imp_ride["movingTime"], 96.0, delta=2.0)
        self.assertIsNotNone(imp_ride["averageHeartRate"])
        self.assertGreaterEqual(imp_ride["averageHeartRate"], 148)
        self.assertIsNotNone(imp_ride["averagePower"])
        self.assertGreater(imp_ride["averagePower"], 180.0)
        self.assertGreater(imp_ride["totalElevationGain"], 8.0)

        # Imported ride is immediately available to iPhone sync endpoint
        sync_list = self.client.get("/api/rides", headers=self._sync_headers(self.USER_B)).json()
        self.assertEqual(len(sync_list), 1)
        self.assertEqual(sync_list[0]["id"], imp_ride["id"])

        # XXE / DOCTYPE guard
        evil_gpx = b'<?xml version="1.0"?><!DOCTYPE foo [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><gpx version="1.1"></gpx>'
        evil_res = self.client.post(
            f"/api/admin/users/{self.USER_B}/import-gpx",
            files={"file": ("evil.gpx", evil_gpx, "application/gpx+xml")},
        )
        self.assertEqual(evil_res.status_code, 400)

        # GPX without <power> should estimate power via Martin (1998) physics model
        no_power_pts = []
        for i in range(15):
            ts = _iso(base_t + timedelta(seconds=i * 5))
            lat = 31.2304 + (i * 35.0) / 111_320.0
            no_power_pts.append(
                f'<trkpt lat="{lat:.6f}" lon="121.473700"><ele>{15.0 + i * 0.3:.1f}</ele><time>{ts}</time></trkpt>'
            )
        minimal_gpx = (
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1">'
            '<trk><name>无功率GPX测试</name><trkseg>'
            + "".join(no_power_pts)
            + "</trkseg></trk></gpx>"
        ).encode("utf-8")
        min_res = self.client.post(
            f"/api/admin/users/{self.USER_B}/import-gpx",
            content=minimal_gpx,
            headers={"Content-Type": "application/gpx+xml"},
        )
        self.assertEqual(min_res.status_code, 200, min_res.text)
        min_ride = min_res.json()["ride"]
        self.assertEqual(min_ride["title"], "无功率GPX测试")
        self.assertIsNotNone(min_ride["averagePower"])
        self.assertGreater(min_ride["averagePower"], 30.0)
        self.assertGreater(min_ride["activeCalories"], 0.0)

    # 7. System Status & Backup Download
    def test_system_ops_and_hot_backup_download(self) -> None:
        self._upload_ride(self.USER_A, _make_ride_payload())
        self._login_admin()

        sys_res = self.client.get("/api/admin/system")
        self.assertEqual(sys_res.status_code, 200, sys_res.text)
        sys_data = sys_res.json()
        self.assertEqual(sys_data["userCount"], 1)
        self.assertEqual(sys_data["totalRideCount"], 1)
        self.assertGreater(sys_data["totalDiskUsageBytes"], 0)
        self.assertIn("maxConcurrency", sys_data["aiQueueStatus"])
        self.assertGreater(len(sys_data["recentAuditLogs"]), 0)
        self.assertEqual(len(sys_data["backups"]), 1)
        backup_files = sys_data["backups"][0]["files"]
        self.assertGreaterEqual(len(backup_files), 1)

        backup_name = backup_files[0]["filename"]
        dl_res = self.client.get(f"/api/admin/users/{self.USER_A}/backups/{backup_name}")
        self.assertEqual(dl_res.status_code, 200)
        self.assertTrue(dl_res.content.startswith(b"SQLite format 3\x00"))

    # 8. Admin Web UI Static Hosting, Traversal Guard & Zero-Secret Hygiene
    def test_admin_static_ui_assets_and_zero_secrets(self) -> None:
        # GET /admin and /admin/ return 200 HTML directly (no redirect)
        res_index = self.client.get("/admin", follow_redirects=False)
        self.assertEqual(res_index.status_code, 200)
        self.assertIn("text/html", res_index.headers.get("content-type", ""))
        self.assertIn("VeloPro", res_index.text)
        self.assertIn("/admin/app.js", res_index.text)
        self.assertIn("/admin/styles.css", res_index.text)

        res_slash = self.client.get("/admin/", follow_redirects=False)
        self.assertEqual(res_slash.status_code, 200)
        self.assertIn("text/html", res_slash.headers.get("content-type", ""))

        # Static CSS & ES6 JS modules are accessible with proper MIME types
        expected_assets = {
            "/admin/styles.css": "text/css",
            "/admin/app.js": "application/javascript",
            "/admin/js/api.js": "application/javascript",
            "/admin/js/geo.js": "application/javascript",
            "/admin/js/map-canvas.js": "application/javascript",
            "/admin/js/charts.js": "application/javascript",
            "/admin/js/utils.js": "application/javascript",
        }
        forbidden_tokens = (
            "VELOPRO_API_KEY",
            "LLM_API_KEY",
            "ADMIN_PASSWORD",
            self.API_KEY,
            self.ADMIN_PW,
            "innerHTML",
        )
        for path, expected_mime in expected_assets.items():
            r = self.client.get(path)
            self.assertEqual(r.status_code, 200, f"Asset {path} failed with {r.status_code}")
            self.assertIn(expected_mime, r.headers.get("content-type", ""))
            for token in forbidden_tokens:
                self.assertNotIn(token, r.text, f"Forbidden token {token!r} found in {path}")

        for token in forbidden_tokens:
            self.assertNotIn(token, res_index.text, f"Forbidden token {token!r} found in /admin")

        # Traversal attempts must be blocked
        for bad_path in ("/admin/..%2Fmain.py", "/admin/..%2F.env", "/admin/nonexistent.js"):
            r_bad = self.client.get(bad_path)
            self.assertIn(r_bad.status_code, (400, 404), f"{bad_path} returned {r_bad.status_code}")
        with self.assertRaises(server_main.HTTPException) as ctx:
            server_main._serve_admin_static_file("../main.py")
        self.assertEqual(ctx.exception.status_code, 400)

    # 9. Admin Cookie AI Analysis Proxy Endpoint (401 Unauth & 200 Cookie Auth with force=true)
    def test_admin_ai_analysis_proxy_cookie_auth_and_force_regenerate(self) -> None:
        base_t = datetime(2026, 11, 24, 1, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=60, step_seconds=5, speed_mps=8.2, power_watts=195.0)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="浦东世纪公园绕圈", start_dt=base_t, track_points=pts),
        )

        # Unauthenticated request must return 401
        unauth_res = self.client.post(f"/api/admin/users/{self.USER_A}/rides/{ride_id}/analysis?force=true")
        self.assertEqual(unauth_res.status_code, 401)

        # Login with admin password -> HttpOnly session cookie (no X-API-Key header needed)
        self._login_admin()

        # Mock LLM key & generator to test end-to-end regeneration without external network call
        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        original_llm_fn = server_main.generate_ride_analysis_with_llm

        async def _fake_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            return (
                _make_v4_llm_report(
                    tag="稳态有氧巡航",
                    summary="本次浦东绕圈全程节奏均匀，移动均速稳定，后半程速度保持良好，心率与功率输出匹配度高。",
                    advice="下次可将耐力巡航时长拉长 15 分钟，巩固有氧基础。",
                ),
                "glm-4.7-flash",
            )

        server_main.generate_ride_analysis_with_llm = _fake_llm
        try:
            gen_res = self.client.post(
                f"/api/admin/users/{self.USER_A}/rides/{ride_id}/analysis",
                params={"force": "true"},
            )
            self.assertEqual(gen_res.status_code, 200, gen_res.text)
            body = gen_res.json()
            self.assertEqual(body["rideId"], ride_id)
            self.assertEqual(body["userId"], self.USER_A)
            self.assertEqual(body["schemaVersion"], server_main.REPORT_SCHEMA_VERSION)
            self.assertEqual(body["tag"], "稳态有氧巡航")
            self.assertEqual(body["model"], "glm-4.7-flash")
            self.assertFalse(body["cached"])
            self.assertEqual(len(body["highlights"]), 3)

            # Subsequent call with force=false hits cache via admin cookie
            cached_res = self.client.post(
                f"/api/admin/users/{self.USER_A}/rides/{ride_id}/analysis",
                params={"force": "false"},
            )
            self.assertEqual(cached_res.status_code, 200, cached_res.text)
            self.assertTrue(cached_res.json()["cached"])
            self.assertEqual(cached_res.json()["tag"], "稳态有氧巡航")

            # Audit log records admin AI generation
            audit_log = (self.data_dir / "admin_audit.log").read_text(encoding="utf-8")
            self.assertIn("generate_ai_report", audit_log)
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

    def test_user_profile_rest_hr_guardrail_sanitizes_dirty_values(self) -> None:
        # 1. PUT /api/user/profile with out-of-range restHr (103) must clamp/fallback to 65
        res = self.client.put(
            "/api/user/profile",
            headers={"X-API-Key": self.API_KEY, "X-User-Id": self.USER_A},
            json={"maxHr": 195, "restHr": 103, "bikeType": "road"},
        )
        self.assertEqual(res.status_code, 200, res.text)
        body = res.json()
        self.assertEqual(body["maxHr"], 195)
        self.assertEqual(body["restHr"], 65)
        self.assertEqual(body["bikeType"], "road")

        # 2. Even if a legacy DB row directly stores rest_hr = 103, _load_user_profile sanitizes it to 65
        paths = server_main.ensure_user_storage_ready(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            conn.execute("UPDATE user_profile SET rest_hr = 103 WHERE id = 1;")
            conn.commit()
            loaded = server_main._load_user_profile(conn)
            self.assertEqual(loaded["rest_hr"], 65)
            self.assertEqual(loaded["max_hr"], 195)

        # 3. Valid restHr within 38..85 is preserved
        res_valid = self.client.put(
            "/api/user/profile",
            headers={"X-API-Key": self.API_KEY, "X-User-Id": self.USER_A},
            json={"maxHr": 196, "restHr": 56, "bikeType": "road"},
        )
        self.assertEqual(res_valid.status_code, 200, res_valid.text)
        self.assertEqual(res_valid.json()["restHr"], 56)

    def test_ai_analysis_cache_invalidates_on_recovery_hr_and_hr_baseline_change(self) -> None:
        base_t = datetime(2026, 11, 24, 3, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=50, step_seconds=5, speed_mps=8.0, power_watts=190.0)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="恢复心率缓存失效测试", start_dt=base_t, track_points=pts),
        )

        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        original_llm_fn = server_main.generate_ride_analysis_with_llm
        llm_calls: list[dict[str, Any]] = []

        async def _fake_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            llm_calls.append(features)
            has_rec = bool(features.get("post_workout_recovery", {}).get("has_recovery_data"))
            max_hr = features.get("rider_profile", {}).get("max_hr_setting")
            tag = f"恢复版{max_hr}" if has_rec else f"无恢复版{max_hr}"
            return (
                _make_v4_llm_report(
                    tag=tag,
                    summary="测试总结：全程节奏均匀，移动均速稳定，心率输出平稳。",
                    advice="下次保持相同配速节奏。",
                ),
                "glm-4.7-flash",
            )

        server_main.generate_ride_analysis_with_llm = _fake_llm
        try:
            # 1. Initial call without recovery HR -> cache miss, stores mhr=190|rhr=60|rec=none|bike=road
            r1 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "false", "max_hr": 190, "rest_hr": 60, "bike_type": "road"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r1.status_code, 200, r1.text)
            b1 = r1.json()
            self.assertFalse(b1["cached"])
            self.assertEqual(b1["schemaVersion"], server_main.REPORT_SCHEMA_VERSION)
            self.assertEqual(b1["contextFingerprint"], "mhr=190|rhr=60|rec=none|bike=road|rw=70.0|bw=9.0")
            self.assertEqual(len(llm_calls), 1)

            # 2. Repeat identical request -> cache HIT
            r2 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "false", "max_hr": 190, "rest_hr": 60, "bike_type": "road"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r2.status_code, 200, r2.text)
            self.assertTrue(r2.json()["cached"])
            self.assertEqual(len(llm_calls), 1)

            # 3. 3-minute recovery HR arrives -> cache MISS and regenerates with recovery HR
            r3 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={
                    "force": "false",
                    "max_hr": 190,
                    "rest_hr": 60,
                    "bike_type": "road",
                    "recovery_drop_1m": 24,
                    "recovery_start_hr": 140,
                    "recovery_end_hr": 108,
                },
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r3.status_code, 200, r3.text)
            b3 = r3.json()
            self.assertFalse(b3["cached"])
            self.assertEqual(b3["tag"], "恢复版190")
            self.assertEqual(b3["contextFingerprint"], "mhr=190|rhr=60|rec=d24-s140-e108|bike=road|rw=70.0|bw=9.0")
            self.assertEqual(len(llm_calls), 2)

            # 4. Subsequent request without recovery params keeps recovery-enriched cache (no downgrade)
            r4 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "false", "max_hr": 190, "rest_hr": 60, "bike_type": "road"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r4.status_code, 200, r4.text)
            self.assertTrue(r4.json()["cached"])
            self.assertEqual(r4.json()["tag"], "恢复版190")
            self.assertEqual(len(llm_calls), 2)

            # 5. User changes HR baseline -> cache MISS and regenerates
            r5 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={
                    "force": "false",
                    "max_hr": 196,
                    "rest_hr": 52,
                    "bike_type": "road",
                    "recovery_drop_1m": 24,
                    "recovery_start_hr": 140,
                    "recovery_end_hr": 108,
                },
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r5.status_code, 200, r5.text)
            b5 = r5.json()
            self.assertFalse(b5["cached"])
            self.assertEqual(b5["tag"], "恢复版196")
            self.assertEqual(b5["contextFingerprint"], "mhr=196|rhr=52|rec=d24-s140-e108|bike=road|rw=70.0|bw=9.0")
            self.assertEqual(len(llm_calls), 3)
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

    def test_recent_ride_defers_background_pregen_during_recovery_grace_window(self) -> None:
        now_utc = datetime.now(timezone.utc).replace(microsecond=0)
        recent_end_iso = _iso(now_utc - timedelta(seconds=30))
        mature_end_iso = _iso(now_utc - timedelta(seconds=300))

        recent_delay = server_main._background_pregen_delay_seconds(recent_end_iso, now_utc=now_utc)
        mature_delay = server_main._background_pregen_delay_seconds(mature_end_iso, now_utc=now_utc)
        self.assertGreater(recent_delay, 170.0)
        self.assertLessEqual(recent_delay, server_main.POST_WORKOUT_RECOVERY_GRACE_SECONDS)
        self.assertEqual(mature_delay, 0.0)

        # Uploading a freshly finished ride (< 210s ago) must NOT immediately invoke LLM
        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        original_llm_fn = server_main.generate_ride_analysis_with_llm
        llm_call_count = 0

        async def _counting_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            nonlocal llm_call_count
            llm_call_count += 1
            return (_make_v4_llm_report(tag="测试巡航"), "glm-4.7-flash")

        server_main.generate_ride_analysis_with_llm = _counting_llm
        try:
            fresh_start = now_utc - timedelta(seconds=215)
            fresh_pts = _make_track_points(start_dt=fresh_start, count=40, step_seconds=5, speed_mps=8.0)
            fresh_payload = _make_ride_payload(title="刚结束骑行", start_dt=fresh_start, track_points=fresh_pts)
            ride_id = self._upload_ride(self.USER_A, fresh_payload)
            self.assertEqual(llm_call_count, 0)
            self.assertNotIn((self.USER_A, ride_id), server_main._analysis_scheduler._bg_queued_keys)
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

    def test_legacy_sqlite_idempotent_cadence_column_migration_preserves_old_data(self) -> None:
        legacy_user = "u_legacy123456"
        paths = server_main.get_user_storage_paths(legacy_user)
        paths.root_dir.mkdir(parents=True, exist_ok=True)
        paths.tracks_dir.mkdir(parents=True, exist_ok=True)
        paths.backups_dir.mkdir(parents=True, exist_ok=True)

        legacy_ride_id = str(uuid.uuid4()).upper()
        now_iso = _iso(datetime(2026, 11, 20, 8, 0, 0, tzinfo=timezone.utc))
        # 构造缺少 average_cadence / max_cadence 列的老版本 SQLite 数据库与历史数据行
        with closing(sqlite3.connect(paths.db_path)) as conn:
            conn.execute(
                """
                CREATE TABLE rides (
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
                    normalized_power_watts REAL,
                    active_calories REAL NOT NULL,
                    heart_rate_zone_seconds TEXT NOT NULL,
                    track_point_count INTEGER NOT NULL DEFAULT 0,
                    healthkit_workout_uuid TEXT,
                    location_name TEXT,
                    updated_at TEXT NOT NULL,
                    synced_at TEXT NOT NULL
                );
                """
            )
            conn.execute(
                """
                INSERT INTO rides (
                    id, title, start_date, end_date,
                    total_distance, moving_time, elapsed_time,
                    total_elevation_gain, total_elevation_loss,
                    average_moving_speed, max_speed,
                    average_heart_rate, max_heart_rate,
                    average_power, max_power, normalized_power_watts,
                    active_calories, heart_rate_zone_seconds,
                    track_point_count, healthkit_workout_uuid, location_name, updated_at, synced_at
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                (
                    legacy_ride_id,
                    "老库历史骑行",
                    now_iso,
                    now_iso,
                    12500.0,
                    1800.0,
                    1900.0,
                    85.0,
                    80.0,
                    6.94,
                    11.2,
                    146,
                    172,
                    175.0,
                    320.0,
                    182.0,
                    340.0,
                    '{"Z1":100,"Z2":1200,"Z3":500,"Z4":0,"Z5":0}',
                    0,
                    None,
                    "上海徐汇",
                    now_iso,
                    now_iso,
                ),
            )
            conn.commit()

        # 连续两次执行幂等迁移：安全加列且不报错、不丢历史数据
        server_main.ensure_user_storage_ready(legacy_user)
        server_main.ensure_user_storage_ready(legacy_user)

        with closing(sqlite3.connect(paths.db_path)) as conn:
            cols = {row[1] for row in conn.execute("PRAGMA table_info(rides);").fetchall()}
            self.assertIn("average_cadence", cols)
            self.assertIn("max_cadence", cols)
            row = conn.execute(
                "SELECT title, total_distance, average_cadence, max_cadence FROM rides WHERE id = ?;",
                (legacy_ride_id,),
            ).fetchone()
            self.assertIsNotNone(row)
            self.assertEqual(row[0], "老库历史骑行")
            self.assertAlmostEqual(row[1], 12500.0)
            self.assertIsNone(row[2])
            self.assertIsNone(row[3])

        # 通过 /api/rides 拉取老数据返回 null 踏频且字段完整
        res = self.client.get("/api/rides", headers=self._sync_headers(legacy_user))
        self.assertEqual(res.status_code, 200, res.text)
        rides = res.json()
        self.assertEqual(len(rides), 1)
        self.assertEqual(rides[0]["id"], legacy_ride_id)
        self.assertEqual(rides[0]["title"], "老库历史骑行")
        self.assertIsNone(rides[0]["averageCadence"])
        self.assertIsNone(rides[0]["maxCadence"])

    def test_cadence_upload_query_gzip_roundtrip_and_legacy_compatibility(self) -> None:
        base_t = datetime(2026, 11, 25, 1, 0, 0, tzinfo=timezone.utc)
        pts_with_cad = _make_track_points(start_dt=base_t, count=20, step_seconds=2, speed_mps=8.0)
        for i, pt in enumerate(pts_with_cad):
            if 8 <= i <= 10:
                pt["cadence"] = 0  # 停脚滑行
            elif i == 15:
                pt["cadence"] = 108  # 峰值
            else:
                pt["cadence"] = 86

        cad_payload = _make_ride_payload(title="带踏频公路巡航", start_dt=base_t, track_points=pts_with_cad)
        cad_payload["averageCadence"] = 87
        cad_payload["maxCadence"] = 108
        cad_ride_id = self._upload_ride(self.USER_A, cad_payload)

        # 不含踏频的旧格式载荷（完全不传 averageCadence / maxCadence / trackPoints[].cadence）
        legacy_t = base_t + timedelta(hours=2)
        legacy_pts = _make_track_points(start_dt=legacy_t, count=15, step_seconds=3, speed_mps=7.2)
        legacy_payload = _make_ride_payload(title="老客户端无踏频骑行", start_dt=legacy_t, track_points=legacy_pts)
        self.assertNotIn("averageCadence", legacy_payload)
        self.assertNotIn("maxCadence", legacy_payload)
        legacy_ride_id = self._upload_ride(self.USER_A, legacy_payload)

        # 查询列表验证双记录往返
        rides = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        by_id = {r["id"]: r for r in rides}
        self.assertEqual(by_id[cad_ride_id]["averageCadence"], 87)
        self.assertEqual(by_id[cad_ride_id]["maxCadence"], 108)
        self.assertIsNone(by_id[legacy_ride_id]["averageCadence"])
        self.assertIsNone(by_id[legacy_ride_id]["maxCadence"])

        # 验证 .json.gz 轨迹文件完整保留 cadence（含 0 RPM 滑行）且老记录不写入多余 cadence 键
        cad_tracks = self.client.get(
            f"/api/rides/{cad_ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(cad_tracks), 20)
        self.assertEqual(cad_tracks[0]["cadence"], 86)
        self.assertEqual(cad_tracks[9]["cadence"], 0)
        self.assertEqual(cad_tracks[15]["cadence"], 108)

        legacy_tracks = self.client.get(
            f"/api/rides/{legacy_ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(legacy_tracks), 15)
        self.assertTrue(all("cadence" not in pt for pt in legacy_tracks))

    def test_admin_crop_merge_and_gpx_roundtrip_with_cadence(self) -> None:
        base_t = datetime(2026, 11, 26, 1, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=35, step_seconds=1, speed_mps=8.0)
        # 0..4: 开头被裁掉的 118 RPM
        # 5..14: 10 个 80 RPM
        # 15..19: 5 个 0 RPM 滑行（非零口径排除）
        # 20..29: 9 个 90 RPM + 1 个 104 RPM 峰值（索引 25）
        # 30..34: 结尾被裁掉的 125 RPM
        for i, pt in enumerate(pts):
            if i < 5:
                pt["cadence"] = 118
            elif i < 15:
                pt["cadence"] = 80
            elif i < 20:
                pt["cadence"] = 0
            elif i == 25:
                pt["cadence"] = 104
            elif i < 30:
                pt["cadence"] = 90
            else:
                pt["cadence"] = 125

        payload = _make_ride_payload(title="踏频裁剪测试", start_dt=base_t, track_points=pts)
        payload["averageCadence"] = 96
        payload["maxCadence"] = 125
        ride_id = self._upload_ride(self.USER_A, payload)
        self._login_admin()

        # 1. /admin 裁剪保留 5..29 -> 非零均值 = (10*80 + 9*90 + 104) / 20 = 1714 / 20 = 85.7 -> 86 RPM，峰值 = 104 RPM
        crop_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": 5, "endIndex": 29},
        )
        self.assertEqual(crop_res.status_code, 200, crop_res.text)
        cropped = crop_res.json()["ride"]
        self.assertEqual(cropped["averageCadence"], 86)
        self.assertEqual(cropped["maxCadence"], 104)

        cropped_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(cropped_tracks), 25)
        self.assertEqual(cropped_tracks[0]["cadence"], 80)
        self.assertEqual(cropped_tracks[10]["cadence"], 0)
        self.assertEqual(cropped_tracks[20]["cadence"], 104)

        # 2. /admin GPX 导出包含 <gpxtpx:cad> 且导入后完整还原非零均踏频与峰值踏频
        gpx_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{ride_id}/gpx")
        self.assertEqual(gpx_res.status_code, 200)
        gpx_text = gpx_res.content.decode("utf-8")
        self.assertIn("<gpxtpx:cad>80</gpxtpx:cad>", gpx_text)
        self.assertIn("<gpxtpx:cad>0</gpxtpx:cad>", gpx_text)
        self.assertIn("<gpxtpx:cad>104</gpxtpx:cad>", gpx_text)

        imp_res = self.client.post(
            f"/api/admin/users/{self.USER_B}/import-gpx",
            files={"file": ("cadence.gpx", gpx_res.content, "application/gpx+xml")},
        )
        self.assertEqual(imp_res.status_code, 200, imp_res.text)
        imp_ride = imp_res.json()["ride"]
        self.assertEqual(imp_ride["averageCadence"], 86)
        self.assertEqual(imp_ride["maxCadence"], 104)

        # 3. /admin 合并两段含踏频骑行，重算非零踏频
        seg2_t = base_t + timedelta(minutes=30)
        seg2_pts = _make_track_points(start_dt=seg2_t, count=10, step_seconds=1, speed_mps=9.0)
        for pt in seg2_pts:
            pt["cadence"] = 96
        seg2_payload = _make_ride_payload(title="踏频后段", start_dt=seg2_t, track_points=seg2_pts)
        seg2_payload["averageCadence"] = 96
        seg2_payload["maxCadence"] = 96
        seg2_id = self._upload_ride(self.USER_A, seg2_payload)

        merge_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={"rideIds": [ride_id, seg2_id], "newTitle": "踏频合并全程", "deleteOriginals": False},
        )
        self.assertEqual(merge_res.status_code, 200, merge_res.text)
        merged = merge_res.json()["ride"]
        # 20 个踩踏点(总和1714) + 10 个 96 RPM(总和960) => 2674 / 30 = 89.13 -> 89 RPM，峰值 104 RPM
        self.assertEqual(merged["averageCadence"], 89)
        self.assertEqual(merged["maxCadence"], 104)

    def test_offline_power_recompute_gates_zero_cadence_and_preserves_nil_cadence(self) -> None:
        base_t = datetime(2026, 11, 28, 2, 0, 0, tzinfo=timezone.utc)

        def _build_norm_points(cadence_fn, raw_power: float = 0.0) -> list[dict[str, Any]]:
            pts: list[dict[str, Any]] = []
            for sec in range(20):
                pts.append(
                    {
                        "orig_idx": sec,
                        "ts": base_t + timedelta(seconds=sec),
                        "lat": 31.23 + (sec * 10.0) / 111_320.0,
                        "lon": 121.47,
                        "altitude": 10.0,
                        "horizontalAccuracy": 4.0,
                        "speed": 10.0,
                        "heartRate": 145,
                        "power": raw_power,
                        "grade": 0.0,
                        "distance": float(sec * 10.0),
                        "cadence": cadence_fn(sec),
                    }
                )
            return pts

        # 1. Martin (1998) 离线估算：cadence=None 正常输出物理功率，cadence=0 全程门控为 0 W
        nil_pts = _build_norm_points(lambda _: None, raw_power=0.0)
        zero_pts = _build_norm_points(lambda _: 0, raw_power=0.0)
        est_nil = server_main._estimate_track_powers_martin1998(nil_pts, bike_type="road")
        est_zero = server_main._estimate_track_powers_martin1998(zero_pts, bike_type="road")
        self.assertGreater(min(est_nil), 200.0)
        self.assertTrue(all(p == 0.0 for p in est_zero))

        # 2. 离线全指标重算：全程 0 RPM 滑行（即便原始点携带假功率）功率为 None 且兜底千卡为 0
        zero_with_fake_pwr = _build_norm_points(lambda _: 0, raw_power=240.0)
        zero_metrics = server_main._recompute_ride_metrics(zero_with_fake_pwr, bike_type="road")
        self.assertIsNone(zero_metrics["average_power"])
        self.assertIsNone(zero_metrics["max_power"])
        self.assertIsNone(zero_metrics["normalized_power_watts"])
        self.assertEqual(zero_metrics["active_calories"], 0.0)

        # 3. cadence=None 老记录保留原有 240 W 功率与千卡，且满足 avg <= NP <= max
        nil_with_pwr = _build_norm_points(lambda _: None, raw_power=240.0)
        nil_metrics = server_main._recompute_ride_metrics(nil_with_pwr, bike_type="road")
        self.assertAlmostEqual(nil_metrics["average_power"], 240.0, delta=1.0)
        self.assertAlmostEqual(nil_metrics["normalized_power_watts"], 240.0, delta=1.0)
        self.assertAlmostEqual(nil_metrics["max_power"], 240.0, delta=1.0)
        self.assertGreater(nil_metrics["active_calories"], 4.0)

        # 4. 前 10 秒踩踏（88 RPM）+ 后 10 秒滑行（0 RPM）：滑行段功率门控为 0 W，均功下降且满足 avg <= NP <= max
        mixed_pts = _build_norm_points(lambda s: 88 if s < 10 else 0, raw_power=240.0)
        mixed_metrics = server_main._recompute_ride_metrics(mixed_pts, bike_type="road")
        self.assertIsNotNone(mixed_metrics["average_power"])
        self.assertLess(mixed_metrics["average_power"], 150.0)
        self.assertLessEqual(mixed_metrics["average_power"], mixed_metrics["normalized_power_watts"])
        self.assertLessEqual(mixed_metrics["normalized_power_watts"], mixed_metrics["max_power"])
        # 仅前 9 个有效踩踏区间做功（9 * 240 / 1000 = 2.16 kcal）
        self.assertLess(mixed_metrics["active_calories"], 2.5)

    # 10. Batch B Regression Tests
    def test_cancel_single_ai_child_task_does_not_kill_background_worker_loop(self) -> None:
        import asyncio

        async def _run() -> None:
            scheduler = server_main.RideAnalysisScheduler()
            loop = asyncio.get_running_loop()
            await scheduler.start(loop)

            started_first = asyncio.Event()
            completed_second = asyncio.Event()
            executed_rides: list[str] = []

            async def _fake_generate(
                *,
                user_id: str,
                ride_id: str,
                is_foreground: bool,
                force: bool,
                max_hr: int | None,
                rest_hr: int | None,
                bike_type: str | None,
                post_workout_recovery: dict[str, Any] | None = None,
            ) -> Any:
                executed_rides.append(ride_id)
                if ride_id == "RIDE_1":
                    started_first.set()
                    await asyncio.sleep(30.0)
                else:
                    completed_second.set()
                return None

            scheduler._generate_analysis_core = _fake_generate  # type: ignore[method-assign]
            try:
                scheduler._schedule_background_on_loop(self.USER_A, "RIDE_1", 0.0)
                await asyncio.wait_for(started_first.wait(), timeout=2.0)

                # Cancel the in-flight child task for RIDE_1 via _cancel_ride_on_loop
                scheduler._cancel_ride_on_loop(self.USER_A, "RIDE_1")
                await asyncio.sleep(0.05)

                # Global worker loop MUST still be alive!
                self.assertIsNotNone(scheduler._bg_worker_task)
                self.assertFalse(scheduler._bg_worker_task.done())

                # Enqueue a subsequent ride and confirm worker continues consuming the queue
                scheduler._schedule_background_on_loop(self.USER_A, "RIDE_2", 0.0)
                await asyncio.wait_for(completed_second.wait(), timeout=2.0)
                self.assertEqual(executed_rides, ["RIDE_1", "RIDE_2"])
            finally:
                await scheduler.stop()

        asyncio.run(_run())

    def test_upsert_ride_deduplicates_same_user_healthkit_workout_uuid(self) -> None:
        base_t = datetime(2026, 11, 28, 3, 0, 0, tzinfo=timezone.utc)
        hk_uuid = str(uuid.uuid4()).upper()
        pts = _make_track_points(start_dt=base_t, count=15, step_seconds=5, speed_mps=8.0)

        first_id = str(uuid.uuid4()).upper()
        first_payload = _make_ride_payload(
            ride_id=first_id,
            title="原机导入骑行",
            start_dt=base_t,
            track_points=pts,
            hk_uuid=hk_uuid,
        )
        res1 = self.client.post("/api/rides", json=first_payload, headers=self._sync_headers(self.USER_A))
        self.assertEqual(res1.status_code, 200, res1.text)
        self.assertEqual(res1.json()["serverId"], first_id)

        # Simulate reinstall assigning a brand-new random ride UUID for the SAME HealthKit workout UUID
        second_id = str(uuid.uuid4()).upper()
        self.assertNotEqual(second_id, first_id)
        second_payload = _make_ride_payload(
            ride_id=second_id,
            title="重装后再次导入",
            start_dt=base_t,
            track_points=pts,
            hk_uuid=hk_uuid,
        )
        res2 = self.client.post("/api/rides", json=second_payload, headers=self._sync_headers(self.USER_A))
        self.assertEqual(res2.status_code, 200, res2.text)
        # Must deduplicate onto canonical first_id
        self.assertEqual(res2.json()["serverId"], first_id)

        rides = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(len(rides), 1)
        self.assertEqual(rides[0]["id"], first_id)
        self.assertEqual(rides[0]["healthKitWorkoutUUID"], hk_uuid)

        # Another user can still upload the same HealthKit UUID independently (strict isolation)
        res_other = self.client.post("/api/rides", json=second_payload, headers=self._sync_headers(self.USER_B))
        self.assertEqual(res_other.status_code, 200, res_other.text)
        self.assertEqual(res_other.json()["serverId"], second_id)

    def test_track_millisecond_precision_roundtrip(self) -> None:
        base_t = datetime(2026, 11, 28, 4, 0, 0, tzinfo=timezone.utc)
        sub_sec_points = [
            {
                "timestamp": "2026-11-28T04:00:00Z",
                "latitude": 31.2304,
                "longitude": 121.4737,
                "altitude": 10.0,
                "horizontalAccuracy": 4.0,
                "speed": 8.0,
                "heartRate": 145,
                "estimatedPower": 190.0,
                "grade": 0.0,
                "distanceFromStart": 0.0,
            },
            {
                "timestamp": "2026-11-28T04:00:00.250Z",
                "latitude": 31.23042,
                "longitude": 121.4737,
                "altitude": 10.1,
                "horizontalAccuracy": 4.0,
                "speed": 8.1,
                "heartRate": 146,
                "estimatedPower": 192.0,
                "grade": 0.0,
                "distanceFromStart": 2.0,
            },
            {
                "timestamp": "2026-11-28T04:00:00.750Z",
                "latitude": 31.23046,
                "longitude": 121.4737,
                "altitude": 10.2,
                "horizontalAccuracy": 4.0,
                "speed": 8.2,
                "heartRate": 147,
                "estimatedPower": 194.0,
                "grade": 0.0,
                "distanceFromStart": 6.0,
            },
        ]
        payload = _make_ride_payload(title="毫秒精度轨迹测试", start_dt=base_t, track_points=sub_sec_points)
        ride_id = self._upload_ride(self.USER_A, payload)

        fetched = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(fetched.status_code, 200)
        pts = fetched.json()
        self.assertEqual(len(pts), 3)
        self.assertEqual(pts[0]["timestamp"], "2026-11-28T04:00:00Z")
        self.assertEqual(pts[1]["timestamp"], "2026-11-28T04:00:00.250Z")
        self.assertEqual(pts[2]["timestamp"], "2026-11-28T04:00:00.750Z")

    def test_incremental_sync_since_uses_synced_at_and_returns_server_cursor(self) -> None:
        # 1. Establish initial cursor when user has no rides yet
        first_pull = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
        self.assertEqual(first_pull.status_code, 200)
        cursor_before_upload = first_pull.headers.get("x-server-cursor")
        self.assertTrue(cursor_before_upload)

        # 2. Simulate delayed offline upload: ride happened 5 days ago (old updatedAt), uploaded NOW
        old_start = datetime(2026, 11, 10, 2, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=old_start, count=12, step_seconds=5, speed_mps=7.5)
        delayed_payload = _make_ride_payload(title="延迟上传离线骑行", start_dt=old_start, track_points=pts)
        delayed_id = self._upload_ride(self.USER_A, delayed_payload)

        # 3. Incremental pull with cursor_before_upload MUST return the delayed upload (synced_at >= since)
        inc_pull = self.client.get(
            "/api/rides",
            params={"since": cursor_before_upload},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(inc_pull.status_code, 200, inc_pull.text)
        self.assertTrue(inc_pull.headers.get("x-server-cursor"))
        items = inc_pull.json()
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], delayed_id)
        self.assertEqual(items[0]["serverCursor"], inc_pull.headers.get("x-server-cursor"))

        # 4. Legacy DB missing synced_at column gets idempotently migrated and backfilled from updated_at
        legacy_uid = "u_syncmig12345"
        lpaths = server_main.get_user_storage_paths(legacy_uid)
        lpaths.root_dir.mkdir(parents=True, exist_ok=True)
        lpaths.tracks_dir.mkdir(parents=True, exist_ok=True)
        lpaths.backups_dir.mkdir(parents=True, exist_ok=True)
        old_iso = "2026-11-12T08:00:00Z"
        old_rid = str(uuid.uuid4()).upper()
        with closing(sqlite3.connect(lpaths.db_path)) as conn:
            conn.execute(
                """
                CREATE TABLE rides (
                    id TEXT PRIMARY KEY, title TEXT NOT NULL, start_date TEXT NOT NULL, end_date TEXT NOT NULL,
                    total_distance REAL NOT NULL, moving_time REAL NOT NULL, elapsed_time REAL NOT NULL,
                    total_elevation_gain REAL NOT NULL, total_elevation_loss REAL NOT NULL,
                    average_moving_speed REAL NOT NULL, max_speed REAL NOT NULL,
                    average_heart_rate INTEGER, max_heart_rate INTEGER,
                    average_power REAL, max_power REAL, active_calories REAL NOT NULL,
                    heart_rate_zone_seconds TEXT NOT NULL, track_point_count INTEGER NOT NULL DEFAULT 0,
                    updated_at TEXT NOT NULL
                );
                """
            )
            conn.execute(
                """
                INSERT INTO rides VALUES (
                    ?, '无synced_at老库', ?, ?, 5000, 700, 720, 30, 30, 7.1, 10.0,
                    140, 165, 170, 260, 150, '{}', 0, ?
                );
                """,
                (old_rid, old_iso, old_iso, old_iso),
            )
            conn.commit()
        server_main.ensure_user_storage_ready(legacy_uid)
        with closing(sqlite3.connect(lpaths.db_path)) as conn:
            cols = {r[1] for r in conn.execute("PRAGMA table_info(rides);").fetchall()}
            self.assertIn("synced_at", cols)
            synced_val = conn.execute("SELECT synced_at FROM rides WHERE id = ?;", (old_rid,)).fetchone()[0]
            self.assertEqual(synced_val, old_iso)

    def test_admin_detail_and_crop_align_indices_with_dirty_points_and_handle_concurrent_delete(self) -> None:
        base_t = datetime(2026, 11, 28, 5, 0, 0, tzinfo=timezone.utc)
        valid_pts = _make_track_points(start_dt=base_t, count=20, step_seconds=5, speed_mps=8.0)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="含脏点轨迹裁剪测试", start_dt=base_t, track_points=valid_pts),
        )
        # Inject dirty points directly into stored .json.gz (invalid lat, missing timestamp, non-dict)
        paths = server_main.get_user_storage_paths(self.USER_A)
        dirty_raw: list[Any] = [
            {"timestamp": "not-a-timestamp", "latitude": 31.23, "longitude": 121.47},
            {"timestamp": _iso(base_t), "latitude": 999.0, "longitude": 121.47},
            *valid_pts[:10],
            "corrupted-entry",
            *valid_pts[10:],
            {"timestamp": _iso(base_t + timedelta(seconds=120)), "latitude": -95.0, "longitude": 121.47},
        ]
        server_main.track_file_path(paths, ride_id).write_bytes(
            gzip.compress(json.dumps(dirty_raw).encode("utf-8"))
        )
        self._login_admin()

        # 1. Detail preview MUST use normalized index space (0..19, count=20, NOT raw 0..23)
        detail = self.client.get(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}",
            params={"max_points": 50},
        ).json()
        self.assertEqual(detail["totalTrackPointCount"], 20)
        preview = detail["previewTrackPoints"]
        self.assertEqual(len(preview), 20)
        self.assertEqual(preview[0]["index"], 0)
        self.assertEqual(preview[-1]["index"], 19)

        # 2. Crop using preview indices [5..19] succeeds cleanly with exact alignment (no 400 / index shift)
        crop_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": preview[5]["index"], "endIndex": preview[-1]["index"]},
        )
        self.assertEqual(crop_res.status_code, 200, crop_res.text)
        self.assertEqual(crop_res.json()["originalPointCount"], 20)
        self.assertEqual(crop_res.json()["croppedPointCount"], 15)

        # 3. Concurrent delete between read and DB UPDATE returns 404 (never 500) and leaves no orphan .json.gz or .tmp
        original_stage = server_main.stage_tracks_gzip_temp

        def _delete_during_stage(p: server_main.UserStoragePaths, rid: str, pts_models: Any) -> Path:
            tmp_path = original_stage(p, rid, pts_models)
            with server_main.get_user_db(p) as conn:
                conn.execute("DELETE FROM rides WHERE id = ?;", (rid,))
                conn.commit()
            server_main.track_file_path(p, rid).unlink(missing_ok=True)
            return tmp_path

        server_main.stage_tracks_gzip_temp = _delete_during_stage
        try:
            race_res = self.client.post(
                f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
                json={"startIndex": 1, "endIndex": 10},
            )
            self.assertEqual(race_res.status_code, 404, race_res.text)
            self.assertFalse(server_main.track_file_path(paths, ride_id).exists())
            self.assertEqual(list(paths.tracks_dir.glob("*.tmp")), [])
        finally:
            server_main.stage_tracks_gzip_temp = original_stage

    def test_admin_merge_trackless_and_tracked_rides_preserves_realistic_speed(self) -> None:
        base_t = datetime(2026, 11, 28, 6, 0, 0, tzinfo=timezone.utc)
        # Ride 1: trackless indoor ride (10 km in 1800s -> 5.56 m/s)
        trackless_payload = _make_ride_payload(
            title="室内骑行台热身",
            start_dt=base_t,
            track_points=[],
            active_calories=300.0,
        )
        trackless_payload["endDate"] = _iso(base_t + timedelta(seconds=1800))
        trackless_payload["totalDistance"] = 10_000.0
        trackless_payload["movingTime"] = 1800.0
        trackless_payload["elapsedTime"] = 1800.0
        trackless_payload["averageMovingSpeed"] = round(10_000.0 / 1800.0, 3)
        trackless_payload["maxSpeed"] = 8.0
        id_trackless = self._upload_ride(self.USER_A, trackless_payload)

        # Ride 2: tracked outdoor ride (1 km in 125s -> 8.0 m/s)
        seg2_start = base_t + timedelta(seconds=2400)
        tracked_pts = _make_track_points(start_dt=seg2_start, count=26, step_seconds=5, speed_mps=8.0)
        id_tracked = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="户外放松", start_dt=seg2_start, track_points=tracked_pts, active_calories=60.0),
        )
        self._login_admin()

        merge_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={"rideIds": [id_trackless, id_tracked], "newTitle": "室内+户外合并", "deleteOriginals": False},
        )
        self.assertEqual(merge_res.status_code, 200, merge_res.text)
        merged = merge_res.json()["ride"]
        # Distance = 10000 + 1000 = 11000m, movingTime = 1800 + 125 = 1925s => avgSpeed ~ 5.71 m/s (NOT 88 m/s!)
        self.assertAlmostEqual(merged["totalDistance"], 11_000.0, delta=5.0)
        self.assertAlmostEqual(merged["movingTime"], 1925.0, delta=2.0)
        self.assertAlmostEqual(merged["averageMovingSpeed"], 11_000.0 / 1925.0, places=1)
        self.assertLess(merged["averageMovingSpeed"], 10.0)

    def test_zero_rpm_gating_across_gpx_export_import_and_copy_ride(self) -> None:
        base_t = datetime(2026, 11, 28, 7, 0, 0, tzinfo=timezone.utc)
        # First 10s pedaling at 88 RPM, then 10s coasting at 0 RPM (with bogus non-zero power in raw data)
        pts = _make_track_points(start_dt=base_t, count=20, step_seconds=1, speed_mps=9.0, power_watts=210.0)
        for i, pt in enumerate(pts):
            pt["cadence"] = 88 if i < 10 else 0

        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="0RPM门控测试", start_dt=base_t, track_points=pts),
        )
        self._login_admin()

        # 1. GPX export must emit <power>0</power> whenever cadence == 0
        gpx_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{ride_id}/gpx")
        self.assertEqual(gpx_res.status_code, 200)
        root = ET.fromstring(gpx_res.content)
        trkpts = [el for el in root.iter() if el.tag.endswith("trkpt")]
        self.assertEqual(len(trkpts), 20)
        for idx, trkpt in enumerate(trkpts):
            pwr_el = next((c for c in trkpt.iter() if server_main._xml_local_name(c.tag) == "power"), None)
            self.assertIsNotNone(pwr_el)
            if idx >= 10:
                self.assertEqual(int(pwr_el.text or "999"), 0)

        # 2. Martin (1998) GPX import estimation must drop immediately to 0 W on 0 RPM (zero 3s EMA tail)
        no_power_gpx_pts = []
        for i in range(16):
            ts = _iso(base_t + timedelta(seconds=i))
            lat = 31.2304 + (i * 9.0) / 111_320.0
            cad = 88 if i < 8 else 0
            no_power_gpx_pts.append(
                f'<trkpt lat="{lat:.6f}" lon="121.473700"><ele>10.0</ele><time>{ts}</time>'
                f'<extensions><gpxtpx:TrackPointExtension><gpxtpx:cad>{cad}</gpxtpx:cad></gpxtpx:TrackPointExtension></extensions></trkpt>'
            )
        gpx_xml = (
            '<?xml version="1.0" encoding="UTF-8"?>'
            '<gpx version="1.1" xmlns="http://www.topografix.com/GPX/1/1" '
            'xmlns:gpxtpx="http://www.garmin.com/xmlschemas/TrackPointExtension/v1">'
            '<trk><name>无EMA拖尾测试</name><trkseg>' + "".join(no_power_gpx_pts) + "</trkseg></trk></gpx>"
        ).encode("utf-8")
        _, parsed_pts, _ = server_main._parse_gpx_xml_to_points(gpx_xml, bike_type="road")
        self.assertGreater(parsed_pts[7]["power"], 50.0)
        self.assertEqual(parsed_pts[8]["power"], 0.0)
        self.assertTrue(all(p["power"] == 0.0 for p in parsed_pts[8:]))

        # 3. admin_copy_ride with clearHeartRate=True on all-0-RPM ride yields 0 kcal (no distance*28 fallback)
        zero_pts = _make_track_points(start_dt=base_t + timedelta(hours=1), count=15, step_seconds=2, speed_mps=8.0, power_watts=0.0)
        for pt in zero_pts:
            pt["cadence"] = 0
        zero_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="纯0RPM滑行", start_dt=base_t + timedelta(hours=1), track_points=zero_pts, active_calories=120.0),
        )
        copy_res = self.client.post(
            "/api/admin/rides/copy",
            json={
                "sourceUserId": self.USER_A,
                "sourceRideId": zero_id,
                "targetUserId": self.USER_B,
                "clearHeartRate": True,
            },
        )
        self.assertEqual(copy_res.status_code, 200, copy_res.text)
        self.assertEqual(copy_res.json()["ride"]["activeCalories"], 0.0)

    def test_user_profile_weight_sync_and_offline_motion_threshold_parity(self) -> None:
        self.assertEqual(server_main.OFFLINE_MOVING_SPEED_MPS, 0.7)
        self.assertEqual(server_main.OFFLINE_PAUSE_GAP_SECONDS, 10.0)
        self.assertEqual(server_main.DEFAULT_RIDER_TOTAL_MASS_KG, 79.0)

        # GET /api/user/profile returns default weights when unset
        put_res = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 192,
                "restHr": 54,
                "bikeType": "road",
                "riderWeightKg": 72.5,
                "bikeWeightKg": 8.5,
            },
        )
        self.assertEqual(put_res.status_code, 200, put_res.text)
        self.assertAlmostEqual(put_res.json()["riderWeightKg"], 72.5)
        self.assertAlmostEqual(put_res.json()["bikeWeightKg"], 8.5)

        get_res = self.client.get("/api/user/profile", headers=self._sync_headers(self.USER_A))
        self.assertEqual(get_res.status_code, 200, get_res.text)
        body = get_res.json()
        self.assertEqual(body["maxHr"], 192)
        self.assertEqual(body["restHr"], 54)
        self.assertEqual(body["bikeType"], "road")
        self.assertAlmostEqual(body["riderWeightKg"], 72.5)
        self.assertAlmostEqual(body["bikeWeightKg"], 8.5)

        # Legacy payload omitting weights remains 100% compatible and preserves stored weights
        legacy_put = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"maxHr": 194, "restHr": 53, "bikeType": "gravel"},
        )
        self.assertEqual(legacy_put.status_code, 200, legacy_put.text)
        self.assertAlmostEqual(legacy_put.json()["riderWeightKg"], 72.5)
        self.assertAlmostEqual(legacy_put.json()["bikeWeightKg"], 8.5)

    def test_ai_v4_cadence_features_presence_zones_and_coasting(self) -> None:
        base_t = datetime(2026, 11, 29, 8, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=30, step_seconds=2, speed_mps=8.0)
        # 0..9: flat pedaling 86 RPM; 10..19: climbing (grade 5.0%) heavy 64 RPM; 20..24: coasting 0 RPM; 25..29: flat 98 RPM
        for i, pt in enumerate(pts):
            if i < 10:
                pt["grade"] = 0.5
                pt["cadence"] = 86
            elif i < 20:
                pt["grade"] = 5.0
                pt["cadence"] = 64
            elif i < 25:
                pt["grade"] = -2.0
                pt["cadence"] = 0
            else:
                pt["grade"] = 0.0
                pt["cadence"] = 98

        payload = _make_ride_payload(title="深度踏频AI特征测试", start_dt=base_t, track_points=pts)
        payload["averageCadence"] = 80
        payload["maxCadence"] = 98
        ride_id = self._upload_ride(self.USER_A, payload)

        no_cad_t = base_t + timedelta(hours=3)
        no_cad_pts = _make_track_points(start_dt=no_cad_t, count=30, step_seconds=2, speed_mps=8.5)
        no_cad_ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="无踏频AI测试", start_dt=no_cad_t, track_points=no_cad_pts),
        )

        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        original_llm_fn = server_main.generate_ride_analysis_with_llm
        captured: dict[str, dict[str, Any]] = {}

        async def _capture(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            captured[features["ride"]["title"]] = features
            return _make_v4_llm_report(), "glm-4.7-flash"

        server_main.generate_ride_analysis_with_llm = _capture
        try:
            res = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(res.status_code, 200, res.text)
            report = res.json()
            self.assertEqual(report["schemaVersion"], server_main.REPORT_SCHEMA_VERSION)

            r_no_cad = self.client.get(
                f"/api/rides/{no_cad_ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_no_cad.status_code, 200, r_no_cad.text)
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

        cad = captured["深度踏频AI特征测试"]["cadence"]
        self.assertTrue(cad["has_cadence"])
        self.assertEqual(cad["avg_cadence_rpm"], 80)
        self.assertEqual(cad["max_cadence_rpm"], 98)
        self.assertIsNotNone(cad["cadence_efficiency_note"])
        self.assertAlmostEqual(cad["coasting_zero_cadence_pct"], 16.7, places=1)
        self.assertAlmostEqual(cad["active_pedaling_pct"], 83.3, places=1)
        self.assertEqual(cad["climb_avg_cadence_rpm"], 64)
        self.assertEqual(cad["flat_avg_cadence_rpm"], 90)
        zones = cad["cadence_zones_pct"]
        self.assertAlmostEqual(zones["low_heavy_lt70"], 40.0, places=1)
        self.assertAlmostEqual(zones["efficient_70_95"], 40.0, places=1)
        self.assertAlmostEqual(zones["high_gt95"], 20.0, places=1)
        self.assertEqual(len(report["insights"]), 3)
        self.assertNotIn("cadence", captured["无踏频AI测试"])

    def test_ai_v4_cache_fingerprint_invalidates_on_cadence_change(self) -> None:
        profile = {"max_hr": 190, "rest_hr": 58}
        fp_no_cad = server_main._build_analysis_context_fingerprint(profile)
        fp_cad_82 = server_main._build_analysis_context_fingerprint(profile, average_cadence=82, max_cadence=104)
        fp_cad_88 = server_main._build_analysis_context_fingerprint(profile, average_cadence=88, max_cadence=104)

        self.assertEqual(fp_no_cad, "mhr=190|rhr=58|rec=none|bike=road|rw=70.0|bw=9.0")
        self.assertEqual(fp_cad_82, "mhr=190|rhr=58|rec=none|bike=road|rw=70.0|bw=9.0|cad=a82-m104")
        self.assertTrue(server_main._analysis_context_fingerprint_matches("", fp_no_cad))
        self.assertTrue(server_main._analysis_context_fingerprint_matches("mhr=190|rhr=58|rec=none", fp_no_cad))
        self.assertFalse(server_main._analysis_context_fingerprint_matches("", fp_cad_82))
        self.assertFalse(server_main._analysis_context_fingerprint_matches(fp_no_cad, fp_cad_82))
        self.assertFalse(server_main._analysis_context_fingerprint_matches(fp_cad_82, fp_cad_88))
        self.assertTrue(server_main._analysis_context_fingerprint_matches(fp_cad_82, fp_cad_82))

    def test_admin_rides_detail_and_static_assets_expose_cadence(self) -> None:
        base_t = datetime(2026, 11, 29, 10, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_t, count=12, step_seconds=2, speed_mps=7.5)
        for i, pt in enumerate(pts):
            pt["cadence"] = 0 if i == 5 else 85 + (i % 4)
        payload = _make_ride_payload(title="后台踏频展示校验", start_dt=base_t, track_points=pts)
        payload["averageCadence"] = 87
        payload["maxCadence"] = 92
        ride_id = self._upload_ride(self.USER_A, payload)

        self._login_admin()
        list_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides")
        self.assertEqual(list_res.status_code, 200, list_res.text)
        listed = next(r for r in list_res.json()["rides"] if r["id"] == ride_id)
        self.assertEqual(listed["averageCadence"], 87)
        self.assertEqual(listed["maxCadence"], 92)

        detail_res = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{ride_id}")
        self.assertEqual(detail_res.status_code, 200, detail_res.text)
        detail = detail_res.json()
        self.assertEqual(detail["ride"]["averageCadence"], 87)
        self.assertEqual(detail["ride"]["maxCadence"], 92)
        preview_cadences = [pt["cadence"] for pt in detail["previewTrackPoints"]]
        self.assertIn(0, preview_cadences)
        self.assertTrue(any(c is not None and c > 80 for c in preview_cadences))

        html_res = self.client.get("/admin/index.html")
        self.assertEqual(html_res.status_code, 200)
        self.assertIn("chart-canvas-cadence", html_res.text)
        self.assertIn("edit-avg-cadence", html_res.text)

        charts_res = self.client.get("/admin/js/charts.js")
        self.assertEqual(charts_res.status_code, 200)
        self.assertIn('key: "cadence"', charts_res.text)

    # 12. Full Bidirectional UserProfile, Physics Recompute & Location Sync Regression Tests
    def test_legacy_user_profile_idempotent_column_migration(self) -> None:
        legacy_user = "u_legacyprof01"
        paths = server_main.get_user_storage_paths(legacy_user)
        paths.root_dir.mkdir(parents=True, exist_ok=True)
        paths.tracks_dir.mkdir(parents=True, exist_ok=True)
        paths.backups_dir.mkdir(parents=True, exist_ok=True)

        # Simulate a legacy SQLite DB whose user_profile table only has minimal old columns
        with closing(sqlite3.connect(paths.db_path)) as conn:
            conn.execute(
                """
                CREATE TABLE user_profile (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    max_hr INTEGER,
                    rest_hr INTEGER,
                    bike_type TEXT,
                    updated_at TEXT NOT NULL
                );
                """
            )
            conn.execute(
                """
                INSERT INTO user_profile (id, max_hr, rest_hr, bike_type, updated_at)
                VALUES (1, 188, 55, 'gravel', '2026-10-01T08:00:00Z');
                """
            )
            conn.commit()

        # Idempotent migration must add all new columns without losing legacy row data
        server_main.ensure_user_storage_ready(legacy_user)
        server_main.ensure_user_storage_ready(legacy_user)

        with server_main.get_user_db(paths) as conn:
            cols = {row[1] for row in conn.execute("PRAGMA table_info(user_profile);").fetchall()}
            for expected in (
                "bike_type",
                "rider_weight_kg",
                "bike_weight_kg",
                "max_hr_locked",
                "rest_hr_locked",
                "cadence_sensor_name",
                "cadence_sensor_battery",
                "cadence_sensor_battery_updated_at",
                "updated_at",
            ):
                self.assertIn(expected, cols)

            loaded = server_main._load_user_profile(conn)
            self.assertEqual(loaded["max_hr"], 188)
            self.assertEqual(loaded["rest_hr"], 55)
            self.assertEqual(loaded["bike_type"], "gravel")
            self.assertFalse(loaded["max_hr_locked"])
            self.assertFalse(loaded["rest_hr_locked"])
            self.assertIsNone(loaded["rider_weight_kg"])
            self.assertIsNone(loaded["bike_weight_kg"])
            self.assertEqual(loaded["updated_at"], "2026-10-01T08:00:00Z")

    def test_user_profile_full_fields_roundtrip_and_admin_user_endpoints(self) -> None:
        t_put = "2026-11-30T09:15:00Z"
        t_bat = "2026-11-30T09:10:00Z"

        put_res = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 193,
                "restHr": 52,
                "maxHrLocked": True,
                "restHrLocked": False,
                "bikeType": "mountain",
                "riderWeightKg": 82.5,
                "bikeWeightKg": 12.5,
                "cadenceSensorName": "XOSS ARENA C5368",
                "cadenceSensorBattery": 88,
                "cadenceSensorBatteryUpdatedAt": t_bat,
                "updatedAt": t_put,
            },
        )
        self.assertEqual(put_res.status_code, 200, put_res.text)
        put_body = put_res.json()
        self.assertEqual(put_body["maxHr"], 193)
        self.assertEqual(put_body["restHr"], 52)
        self.assertTrue(put_body["maxHrLocked"])
        self.assertFalse(put_body["restHrLocked"])
        self.assertEqual(put_body["bikeType"], "mountain")
        self.assertAlmostEqual(put_body["riderWeightKg"], 82.5)
        self.assertAlmostEqual(put_body["bikeWeightKg"], 12.5)
        self.assertEqual(put_body["cadenceSensorName"], "XOSS ARENA C5368")
        self.assertEqual(put_body["cadenceSensorBattery"], 88)
        self.assertEqual(put_body["cadenceSensorBatteryUpdatedAt"], t_bat)
        self.assertEqual(put_body["updatedAt"], t_put)

        # GET /api/user/profile returns identical complete contract
        get_res = self.client.get("/api/user/profile", headers=self._sync_headers(self.USER_A))
        self.assertEqual(get_res.status_code, 200, get_res.text)
        get_body = get_res.json()
        for key in (
            "maxHr",
            "restHr",
            "maxHrLocked",
            "restHrLocked",
            "bikeType",
            "riderWeightKg",
            "bikeWeightKg",
            "cadenceSensorName",
            "cadenceSensorBattery",
            "cadenceSensorBatteryUpdatedAt",
            "updatedAt",
        ):
            self.assertEqual(get_body[key], put_body[key])

        # GET /api/admin/users/{id} returns full userProfile including bikeType, weights, lock states, and sensor summary
        self._login_admin()
        admin_get = self.client.get(f"/api/admin/users/{self.USER_A}")
        self.assertEqual(admin_get.status_code, 200, admin_get.text)
        admin_prof = admin_get.json()["userProfile"]
        self.assertEqual(admin_prof["bikeType"], "mountain")
        self.assertAlmostEqual(admin_prof["riderWeightKg"], 82.5)
        self.assertAlmostEqual(admin_prof["bikeWeightKg"], 12.5)
        self.assertTrue(admin_prof["maxHrLocked"])
        self.assertFalse(admin_prof["restHrLocked"])
        self.assertEqual(admin_prof["cadenceSensorName"], "XOSS ARENA C5368")
        self.assertEqual(admin_prof["cadenceSensorBattery"], 88)
        self.assertEqual(admin_prof["updatedAt"], t_put)

        # PATCH /api/admin/users/{id} updates bikeType, weights, HR lock states while preserving sensor summary & bumping updatedAt
        admin_patch = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={
                "bikeType": "gravel",
                "riderWeightKg": 76.0,
                "bikeWeightKg": 10.0,
                "maxHr": 191,
                "maxHrLocked": False,
                "restHr": 50,
                "restHrLocked": True,
            },
        )
        self.assertEqual(admin_patch.status_code, 200, admin_patch.text)
        patched_prof = admin_patch.json()["userProfile"]
        self.assertEqual(patched_prof["bikeType"], "gravel")
        self.assertAlmostEqual(patched_prof["riderWeightKg"], 76.0)
        self.assertAlmostEqual(patched_prof["bikeWeightKg"], 10.0)
        self.assertEqual(patched_prof["maxHr"], 191)
        self.assertFalse(patched_prof["maxHrLocked"])
        self.assertEqual(patched_prof["restHr"], 50)
        self.assertTrue(patched_prof["restHrLocked"])
        self.assertEqual(patched_prof["cadenceSensorName"], "XOSS ARENA C5368")
        self.assertEqual(patched_prof["cadenceSensorBattery"], 88)
        self.assertGreater(patched_prof["updatedAt"], t_put)

        # Explicit null sensor in PUT /api/user/profile clears sensor summary cleanly
        unbind_res = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 191,
                "restHr": 50,
                "maxHrLocked": False,
                "restHrLocked": True,
                "bikeType": "gravel",
                "riderWeightKg": 76.0,
                "bikeWeightKg": 10.0,
                "cadenceSensorName": None,
                "cadenceSensorBattery": None,
                "cadenceSensorBatteryUpdatedAt": None,
            },
        )
        self.assertEqual(unbind_res.status_code, 200, unbind_res.text)
        self.assertIsNone(unbind_res.json()["cadenceSensorName"])
        self.assertIsNone(unbind_res.json()["cadenceSensorBattery"])

    def test_backend_physics_recompute_and_ai_context_use_synced_bike_type_and_weights(self) -> None:
        # User A: Mountain bike 90kg rider + 14kg bike = 104kg (Crr=0.0125, CdA=0.56)
        res_a = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 188,
                "restHr": 55,
                "maxHrLocked": True,
                "restHrLocked": False,
                "bikeType": "mountain",
                "riderWeightKg": 90.0,
                "bikeWeightKg": 14.0,
            },
        )
        self.assertEqual(res_a.status_code, 200, res_a.text)

        # User B: Road bike 62kg rider + 8kg bike = 70kg (Crr=0.0060, CdA=0.42)
        res_b = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_B),
            json={
                "maxHr": 194,
                "restHr": 50,
                "maxHrLocked": False,
                "restHrLocked": False,
                "bikeType": "road",
                "riderWeightKg": 62.0,
                "bikeWeightKg": 8.0,
            },
        )
        self.assertEqual(res_b.status_code, 200, res_b.text)

        # 1. Identical powerless track uploaded to both users and cropped -> recompute must use each user's synced bikeType & total mass
        base_t = datetime(2026, 11, 29, 6, 0, 0, tzinfo=timezone.utc)
        raw_pts = _make_track_points(
            start_dt=base_t,
            count=30,
            step_seconds=2,
            speed_mps=8.5,
            alt_step=0.25,
            power_watts=0.0,
        )
        for pt in raw_pts:
            pt["estimatedPower"] = 0.0

        payload_a = _make_ride_payload(title="山地车重算对比", start_dt=base_t, track_points=raw_pts, active_calories=0.0)
        payload_a["averagePower"] = None
        payload_a["maxPower"] = None
        payload_a["normalizedPowerWatts"] = None
        ride_a = self._upload_ride(self.USER_A, payload_a)

        payload_b = _make_ride_payload(title="公路车重算对比", start_dt=base_t, track_points=raw_pts, active_calories=0.0)
        payload_b["averagePower"] = None
        payload_b["maxPower"] = None
        payload_b["normalizedPowerWatts"] = None
        ride_b = self._upload_ride(self.USER_B, payload_b)

        self._login_admin()
        crop_a = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_a}/crop",
            json={"startIndex": 2, "endIndex": 27},
        )
        crop_b = self.client.post(
            f"/api/admin/users/{self.USER_B}/rides/{ride_b}/crop",
            json={"startIndex": 2, "endIndex": 27},
        )
        self.assertEqual(crop_a.status_code, 200, crop_a.text)
        self.assertEqual(crop_b.status_code, 200, crop_b.text)

        power_a = crop_a.json()["ride"]["averagePower"]
        power_b = crop_b.json()["ride"]["averagePower"]
        self.assertIsNotNone(power_a)
        self.assertIsNotNone(power_b)
        # Mountain 104kg vs Road 70kg at 8.5 m/s uphill must yield substantially higher power (> 80W difference)
        self.assertGreater(power_a - power_b, 80.0)

        # 2. Identical GPX imported to both users yields matching physics disparity
        gpx_lines = [
            '<?xml version="1.0" encoding="UTF-8"?>',
            '<gpx version="1.1" creator="VeloProTest" xmlns="http://www.topografix.com/GPX/1/1">',
            "<trk><name>PhysicsParity</name><trkseg>",
        ]
        for pt in raw_pts:
            gpx_lines.append(
                f'<trkpt lat="{pt["latitude"]}" lon="{pt["longitude"]}"><ele>{pt["altitude"]}</ele><time>{pt["timestamp"]}</time></trkpt>'
            )
        gpx_lines.append("</trkseg></trk></gpx>")
        gpx_xml = "\n".join(gpx_lines).encode("utf-8")

        gpx_a = self.client.post(
            f"/api/admin/users/{self.USER_A}/import-gpx",
            files={"file": ("parity.gpx", gpx_xml, "application/gpx+xml")},
        )
        gpx_b = self.client.post(
            f"/api/admin/users/{self.USER_B}/import-gpx",
            files={"file": ("parity.gpx", gpx_xml, "application/gpx+xml")},
        )
        self.assertEqual(gpx_a.status_code, 200, gpx_a.text)
        self.assertEqual(gpx_b.status_code, 200, gpx_b.text)
        self.assertGreater(
            gpx_a.json()["ride"]["averagePower"] - gpx_b.json()["ride"]["averagePower"],
            80.0,
        )

        # 3. AI analysis feature context carries synced bikeType, riderWeightKg, bikeWeightKg, totalMassKg & HR locks
        paths_a = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths_a) as conn:
            row_a = conn.execute("SELECT * FROM rides WHERE id = ?;", (ride_a,)).fetchone()
            prof_a = server_main._load_user_profile(conn)
            features_a, _, _ = server_main.compute_ride_analysis_features(
                conn=conn,
                ride_row=row_a,
                raw_track_points=raw_pts,
                user_profile=prof_a,
            )
        rider_profile_ctx = features_a["rider_profile"]
        self.assertEqual(rider_profile_ctx["bike_type"], "mountain")
        self.assertEqual(rider_profile_ctx["bike_type_cn"], "山地车")
        self.assertAlmostEqual(rider_profile_ctx["rider_weight_kg"], 90.0)
        self.assertAlmostEqual(rider_profile_ctx["bike_weight_kg"], 14.0)
        self.assertAlmostEqual(rider_profile_ctx["total_mass_kg"], 104.0)
        self.assertTrue(rider_profile_ctx["max_hr_locked"])
        self.assertFalse(rider_profile_ctx["rest_hr_locked"])

    def test_patch_ride_location_name_sync_preserves_cached_ai_report(self) -> None:
        base_t = datetime(2026, 11, 29, 7, 0, 0, tzinfo=timezone.utc)
        payload = _make_ride_payload(title="地名补传测试", location_name=None, start_dt=base_t)
        ride_id = self._upload_ride(self.USER_A, payload)

        # Seed a valid v3 AI report cache row matching the uploaded ride
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            row = conn.execute("SELECT updated_at FROM rides WHERE id = ?;", (ride_id,)).fetchone()
            orig_updated_at = str(row["updated_at"])
            profile = server_main._load_user_profile(conn)
            fp = server_main._build_analysis_context_fingerprint(profile)
            cached_payload = {
                **_make_v4_llm_report(
                    tag="轻松巡航",
                    summary="节奏平稳，整体配速控制克制，有氧输出顺畅。",
                    advice="保持恢复骑行。",
                ),
                "tagTone": "green",
                "visual": {
                    "intensity_breakdown": None,
                    "pace_comparison": None,
                    "quick_stats": [{"label": "负荷", "value": "轻松", "tone": "green"}],
                    "baseline_deltas": [],
                    "cadence_visual": None,
                },
            }
            conn.execute(
                """
                INSERT INTO ride_ai_reports (
                    ride_id, ride_updated_at, model, report_json, generated_at, schema_version, context_fingerprint
                )
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                (
                    ride_id,
                    orig_updated_at,
                    "glm-4.7-flash",
                    json.dumps(cached_payload, ensure_ascii=False),
                    orig_updated_at,
                    server_main.REPORT_SCHEMA_VERSION,
                    fp,
                ),
            )
            conn.commit()

        # Client PATCHes locationName only -> GET /api/rides returns updated locationName AND cached AI report remains valid
        new_ts = _iso(base_t + timedelta(hours=1))
        patch_res = self.client.patch(
            f"/api/rides/{ride_id}",
            headers=self._sync_headers(self.USER_A),
            json={"locationName": "滨湖区, 中国", "updatedAt": new_ts},
        )
        self.assertEqual(patch_res.status_code, 200, patch_res.text)
        self.assertEqual(patch_res.json()["locationName"], "滨湖区, 中国")

        list_res = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
        self.assertEqual(list_res.status_code, 200)
        listed = next(r for r in list_res.json() if r["id"] == ride_id)
        self.assertEqual(listed["locationName"], "滨湖区, 中国")

        with server_main.get_user_db(paths) as conn:
            cached = server_main._read_cached_v2_analysis(
                conn,
                self.USER_A,
                ride_id,
                new_ts,
                expected_context_fingerprint=fp,
            )
        self.assertIsNotNone(cached)
        self.assertEqual(cached.tag, "轻松巡航")

        # Admin PATCHes title/locationName only -> AI report cache stays valid too
        self._login_admin()
        admin_patch = self.client.patch(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}",
            json={"title": "滨湖环湖骑行", "locationName": "无锡滨湖"},
        )
        self.assertEqual(admin_patch.status_code, 200, admin_patch.text)
        admin_updated_at = admin_patch.json()["updatedAt"]
        with server_main.get_user_db(paths) as conn:
            cached_after_admin = server_main._read_cached_v2_analysis(
                conn,
                self.USER_A,
                ride_id,
                admin_updated_at,
                expected_context_fingerprint=fp,
            )
        self.assertIsNotNone(cached_after_admin)
        self.assertEqual(cached_after_admin.tag, "轻松巡航")

    # 13. Multi-Provider LLM Client Hardening (Timeout, Token Budget, Thinking, 400 Retry & Fallback)
    def test_llm_client_multi_provider_payload_timeout_and_max_tokens(self) -> None:
        import asyncio
        import httpx

        valid_report_json = json.dumps(
            _make_v4_llm_report(
                tag="稳态有氧巡航",
                summary="本次骑行整体配速分布均衡，平路巡航控制稳定，心肺区间落在高效有氧范围内，后程未见明显衰减。",
                advice="下次可选择连续无红灯路段维持 80 到 90 RPM 踩踏，逐步延长稳态有氧巡航时间。",
            ),
            ensure_ascii=False,
        )

        recorded_calls: list[dict[str, Any]] = []

        class _FakeResponse:
            def __init__(self, status_code: int, payload: dict[str, Any] | None = None, text: str = "") -> None:
                self.status_code = status_code
                self._payload = payload or {}
                self.text = text or json.dumps(self._payload, ensure_ascii=False)

            def json(self) -> dict[str, Any]:
                return self._payload

        class _FakeAsyncClient:
            def __init__(self, *args: Any, timeout: Any = None, **kwargs: Any) -> None:
                self._timeout = timeout

            async def __aenter__(self) -> "_FakeAsyncClient":
                return self

            async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
                return None

            async def post(self, url: str, headers: dict[str, str], json: dict[str, Any]) -> _FakeResponse:
                recorded_calls.append({"url": url, "timeout": self._timeout, "body": dict(json)})
                return _FakeResponse(
                    200,
                    {"choices": [{"message": {"content": valid_report_json}}]},
                )

        orig_client = httpx.AsyncClient
        httpx.AsyncClient = _FakeAsyncClient  # type: ignore[misc]
        try:
            # 1) DeepSeek endpoint: no Zhipu `thinking`, has `response_format`, max_tokens >= 2048, timeout respects env
            os.environ["LLM_API_KEY"] = "test-deepseek-dummy-key"
            os.environ["LLM_API_BASE"] = "https://api.deepseek.com/v1"
            os.environ["LLM_MODEL"] = "deepseek-v4-pro"
            os.environ["LLM_FALLBACK_MODEL"] = "deepseek-flash"
            os.environ["LLM_REQUEST_TIMEOUT_SECONDS"] = "55"
            os.environ.pop("LLM_MAX_TOKENS", None)
            os.environ.pop("LLM_THINKING_MODE", None)

            report, used_model = asyncio.run(
                server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 25.0}})
            )
            self.assertEqual(used_model, "deepseek-v4-pro")
            self.assertEqual(report["tag"], "稳态有氧巡航")
            self.assertEqual(len(recorded_calls), 1)
            call_ds = recorded_calls[-1]
            self.assertEqual(call_ds["url"], "https://api.deepseek.com/v1/chat/completions")
            self.assertEqual(call_ds["timeout"], 55.0)
            self.assertNotIn("thinking", call_ds["body"])
            self.assertEqual(call_ds["body"]["response_format"], {"type": "json_object"})
            self.assertGreaterEqual(call_ds["body"]["max_tokens"], 2048)

            # 2) Alibaba DashScope endpoint + custom LLM_MAX_TOKENS: never injects `thinking` even with LLM_THINKING_MODE=disabled
            os.environ["LLM_API_BASE"] = "https://dashscope.aliyuncs.com/compatible-mode/v1"
            os.environ["LLM_MODEL"] = "qwen3.8-max"
            os.environ["LLM_MAX_TOKENS"] = "3072"
            os.environ["LLM_THINKING_MODE"] = "disabled"
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 30.0}}))
            call_qwen = recorded_calls[-1]
            self.assertNotIn("thinking", call_qwen["body"])
            self.assertEqual(call_qwen["body"]["max_tokens"], 3072)
            self.assertEqual(call_qwen["body"]["response_format"], {"type": "json_object"})

            # 3) Zhipu endpoint with glm-5.3: default -> disabled, enabled -> enabled, omit -> omitted
            os.environ["LLM_API_BASE"] = "https://open.bigmodel.cn/api/paas/v4"
            os.environ["LLM_MODEL"] = "glm-5.3"
            os.environ.pop("LLM_THINKING_MODE", None)
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertEqual(recorded_calls[-1]["body"].get("thinking"), {"type": "disabled"})

            os.environ["LLM_THINKING_MODE"] = "enabled"
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertEqual(recorded_calls[-1]["body"].get("thinking"), {"type": "enabled"})

            os.environ["LLM_THINKING_MODE"] = "omit"
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertNotIn("thinking", recorded_calls[-1]["body"])

            # Non-thinking Zhipu model should not receive `thinking` by default
            os.environ["LLM_MODEL"] = "glm-4-flash-250414"
            os.environ.pop("LLM_THINKING_MODE", None)
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertNotIn("thinking", recorded_calls[-1]["body"])

            # 4) DeepSeek endpoint with explicit LLM_THINKING_MODE=disabled/enabled/omit
            os.environ["LLM_API_BASE"] = "https://api.deepseek.com/v1"
            os.environ["LLM_MODEL"] = "deepseek-flash"
            os.environ["LLM_THINKING_MODE"] = "disabled"
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertEqual(recorded_calls[-1]["body"].get("thinking"), {"type": "disabled"})

            os.environ["LLM_THINKING_MODE"] = "enabled"
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertEqual(recorded_calls[-1]["body"].get("thinking"), {"type": "enabled"})

            os.environ["LLM_THINKING_MODE"] = "omit"
            asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 20.0}}))
            self.assertNotIn("thinking", recorded_calls[-1]["body"])
        finally:
            httpx.AsyncClient = orig_client  # type: ignore[misc]

    def test_deepseek_empty_content_502_detail_and_v4_lenient_parsing(self) -> None:
        import asyncio
        import httpx

        # 1) Lenient v4 parsing: snake_case aliases, numeric metric (including 0), uppercase/unknown tone, empty target
        lenient_raw = json.dumps(
            {
                "tag": "平路节奏",
                "summary": "全程配速稳定，后半程心率控制得当，整体负荷适中。",
                "insights": [
                    {
                        "category": "配速",
                        "headline": "均速保持在目标区间",
                        "metric": 24.5,
                        "metric_label": "移动均速",
                        "detail": "前后半程速度差控制在 2% 以内，节奏连贯。",
                        "tone": "ORANGE",
                    },
                    {
                        "category": "心率",
                        "headline": "平均心率位于有氧区间",
                        "metric": 148,
                        "metric_label": "平均心率",
                        "detail": "高强度占比很低，心肺压力可控。",
                        "tone": "WEIRD_TONE",
                    },
                    {
                        "category": "爬升",
                        "headline": "平路路线零爬升波动",
                        "metric": 0,
                        "metric_label": "爬升米数",
                        "detail": "全程以平路巡航为主，适合积累基础有氧。",
                        "tone": "Blue",
                    },
                ],
                "next_ride_target": {"title": "下次目标", "target": "", "tone": "red"},
                "advice": "下次可增加 15 分钟有氧巡航并保持 82 RPM 踏频；注意补水。",
            },
            ensure_ascii=False,
        )
        parsed = server_main._parse_and_validate_llm_report_v4(lenient_raw)
        self.assertEqual(parsed["insights"][0]["metric"], "24.5")
        self.assertEqual(parsed["insights"][0]["metricLabel"], "移动均速")
        self.assertEqual(parsed["insights"][0]["tone"], "orange")
        self.assertEqual(parsed["insights"][1]["metric"], "148")
        self.assertEqual(parsed["insights"][1]["tone"], "neutral")
        self.assertEqual(parsed["insights"][2]["metric"], "0")
        self.assertEqual(parsed["insights"][2]["tone"], "blue")
        # Empty next_ride_target.target falls back cleanly to advice first clause, and red tone clamps to orange
        self.assertEqual(parsed["nextRideTarget"]["tone"], "orange")
        self.assertEqual(parsed["nextRideTarget"]["target"], "下次可增加 15 分钟有氧巡航并保持 82 RPM 踏频")

        # 2) Thinking token exhaustion (empty content + reasoning_content + finish_reason=length) surfaces concrete detail in 502
        class _EmptyContentResponse:
            status_code = 200
            text = ""

            def json(self) -> dict[str, Any]:
                return {
                    "choices": [
                        {
                            "finish_reason": "length",
                            "message": {
                                "role": "assistant",
                                "content": "",
                                "reasoning_content": "long chain of thought truncated at max_tokens...",
                            },
                        }
                    ]
                }

        class _FakeEmptyAsyncClient:
            def __init__(self, timeout: float = 30.0, **kwargs: Any) -> None:
                self.timeout = timeout

            async def __aenter__(self) -> "_FakeEmptyAsyncClient":
                return self

            async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
                return None

            async def post(self, url: str, headers: dict[str, str], json: dict[str, Any]) -> _EmptyContentResponse:
                return _EmptyContentResponse()

        orig_client = httpx.AsyncClient
        httpx.AsyncClient = _FakeEmptyAsyncClient  # type: ignore[misc]
        try:
            os.environ["LLM_API_KEY"] = "test-deepseek-dummy-key"
            os.environ["LLM_API_BASE"] = "https://api.deepseek.com/v1"
            os.environ["LLM_MODEL"] = "deepseek-flash"
            os.environ["LLM_FALLBACK_MODEL"] = "deepseek-flash"
            with self.assertRaises(server_main.HTTPException) as ctx:
                asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 15.0}}))
            self.assertEqual(ctx.exception.status_code, 502)
            self.assertIn("empty message content", str(ctx.exception.detail))
            self.assertIn("finish_reason=length", str(ctx.exception.detail))
            self.assertIn("has_reasoning=True", str(ctx.exception.detail))
        finally:
            httpx.AsyncClient = orig_client  # type: ignore[misc]

    def test_llm_client_400_strips_unsupported_params_and_retries(self) -> None:
        import asyncio
        import httpx

        valid_report_json = json.dumps(
            _make_v4_llm_report(
                tag="平路节奏骑行",
                summary="平路巡航速度稳定，整体踩踏节奏流畅，心率曲线平缓，是一次完成度较高的常规训练。",
                advice="下次可增加一段 15 分钟持续稳态巡航，进一步巩固有氧巡航能力。",
            ),
            ensure_ascii=False,
        )

        sent_bodies: list[dict[str, Any]] = []

        class _FakeResponse:
            def __init__(self, status_code: int, payload: dict[str, Any] | None = None, text: str = "") -> None:
                self.status_code = status_code
                self._payload = payload or {}
                self.text = text or json.dumps(self._payload, ensure_ascii=False)

            def json(self) -> dict[str, Any]:
                return self._payload

        class _FakeAsyncClient:
            def __init__(self, *args: Any, timeout: Any = None, **kwargs: Any) -> None:
                self._timeout = timeout

            async def __aenter__(self) -> "_FakeAsyncClient":
                return self

            async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
                return None

            async def post(self, url: str, headers: dict[str, str], json: dict[str, Any]) -> _FakeResponse:
                sent_bodies.append(dict(json))
                if "thinking" in json:
                    return _FakeResponse(400, text='{"error":{"message":"Unsupported parameter: thinking"}}')
                if "response_format" in json:
                    return _FakeResponse(400, text='{"error":{"message":"response_format json_object is not supported"}}')
                return _FakeResponse(200, {"choices": [{"message": {"content": valid_report_json}}]})

        orig_client = httpx.AsyncClient
        httpx.AsyncClient = _FakeAsyncClient  # type: ignore[misc]
        try:
            os.environ["LLM_API_KEY"] = "test-zhipu-dummy-key"
            os.environ["LLM_API_BASE"] = "https://open.bigmodel.cn/api/paas/v4"
            os.environ["LLM_MODEL"] = "glm-5.3"
            os.environ["LLM_FALLBACK_MODEL"] = "glm-4-flash-250414"

            report, used_model = asyncio.run(
                server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 18.0}})
            )
            self.assertEqual(used_model, "glm-5.3")
            self.assertEqual(report["tag"], "平路节奏骑行")
            self.assertEqual(len(sent_bodies), 3)
            self.assertIn("thinking", sent_bodies[0])
            self.assertIn("response_format", sent_bodies[0])
            self.assertNotIn("thinking", sent_bodies[1])
            self.assertIn("response_format", sent_bodies[1])
            self.assertNotIn("thinking", sent_bodies[2])
            self.assertNotIn("response_format", sent_bodies[2])
        finally:
            httpx.AsyncClient = orig_client  # type: ignore[misc]

    def test_llm_client_retries_transient_errors_and_falls_back_with_timeout_cap(self) -> None:
        import asyncio
        import httpx
        from fastapi import HTTPException

        valid_report_json = json.dumps(
            _make_v4_llm_report(
                tag="有氧耐力拉练",
                summary="本次骑行距离与爬升搭配均衡，后程配速保持良好，有氧输出连贯稳定。",
                advice="骑后注意补水与腿部拉伸，隔天安排轻松恢复骑即可。",
            ),
            ensure_ascii=False,
        )

        attempt_log: list[tuple[str, float]] = []
        mode = {"scenario": "timeout_then_ok"}

        class _FakeResponse:
            def __init__(self, status_code: int, payload: dict[str, Any] | None = None, text: str = "") -> None:
                self.status_code = status_code
                self._payload = payload or {}
                self.text = text or json.dumps(self._payload, ensure_ascii=False)

            def json(self) -> dict[str, Any]:
                return self._payload

        class _FakeAsyncClient:
            def __init__(self, *args: Any, timeout: Any = None, **kwargs: Any) -> None:
                self._timeout = float(timeout)

            async def __aenter__(self) -> "_FakeAsyncClient":
                return self

            async def __aexit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
                return None

            async def post(self, url: str, headers: dict[str, str], json: dict[str, Any]) -> _FakeResponse:
                model_name = str(json["model"])
                attempt_log.append((model_name, self._timeout))
                if mode["scenario"] == "timeout_then_ok":
                    if len(attempt_log) == 1:
                        raise httpx.ReadTimeout("simulated transient timeout")
                    return _FakeResponse(200, {"choices": [{"message": {"content": valid_report_json}}]})
                if mode["scenario"] == "primary_503_fallback_ok":
                    if model_name == "deepseek-v4-pro":
                        return _FakeResponse(503, text="upstream overloaded")
                    return _FakeResponse(200, {"choices": [{"message": {"content": valid_report_json}}]})
                return _FakeResponse(502, text="bad gateway Bearer secret-token-123 sk-abcdef123456")

        orig_client = httpx.AsyncClient
        orig_backoff = server_main.LLM_RETRY_BACKOFF_SECONDS
        httpx.AsyncClient = _FakeAsyncClient  # type: ignore[misc]
        server_main.LLM_RETRY_BACKOFF_SECONDS = 0.0
        try:
            os.environ["LLM_API_KEY"] = "test-dummy-key"
            os.environ["LLM_API_BASE"] = "https://api.deepseek.com/v1"
            os.environ["LLM_MODEL"] = "deepseek-v4-pro"
            os.environ["LLM_FALLBACK_MODEL"] = "deepseek-flash"
            os.environ["LLM_REQUEST_TIMEOUT_SECONDS"] = "50"

            # Scenario 1: transient timeout on primary -> retries primary once and succeeds
            _, used_model = asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 22.0}}))
            self.assertEqual(used_model, "deepseek-v4-pro")
            self.assertEqual(attempt_log, [("deepseek-v4-pro", 50.0), ("deepseek-v4-pro", 50.0)])

            # Scenario 2: primary returns 503 twice -> falls back to secondary with timeout capped at 30.0s
            attempt_log.clear()
            mode["scenario"] = "primary_503_fallback_ok"
            _, used_model_fb = asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 22.0}}))
            self.assertEqual(used_model_fb, "deepseek-flash")
            self.assertEqual(
                attempt_log,
                [("deepseek-v4-pro", 50.0), ("deepseek-v4-pro", 50.0), ("deepseek-flash", 30.0)],
            )

            # Scenario 3: both primary and fallback fail -> raises 502 (never poisons cache), and sanitizer redacts secrets
            attempt_log.clear()
            mode["scenario"] = "all_fail"
            with self.assertRaises(HTTPException) as ctx:
                asyncio.run(server_main.generate_ride_analysis_with_llm({"ride": {"distance_km": 22.0}}))
            self.assertEqual(ctx.exception.status_code, 502)
            sanitized = server_main._sanitize_llm_error_text("Bearer secret-token-123 sk-abcdef123456")
            self.assertNotIn("secret-token-123", sanitized)
            self.assertNotIn("sk-abcdef123456", sanitized)
        finally:
            httpx.AsyncClient = orig_client  # type: ignore[misc]
            server_main.LLM_RETRY_BACKOFF_SECONDS = orig_backoff

    # 14. AI Analysis v4: Full Sports-Science Feature Injection & Deterministic Visual Contract
    def test_ai_v4_sports_science_features_and_visual_contract(self) -> None:
        self.assertEqual(server_main.REPORT_SCHEMA_VERSION, 5)

        # Configure rider profile with custom weight & HR bounds for exact W/kg and HR% verification
        put_prof = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 192,
                "restHr": 52,
                "bikeType": "road",
                "riderWeightKg": 70.0,
                "bikeWeightKg": 8.0,
            },
        )
        self.assertEqual(put_prof.status_code, 200, put_prof.text)

        # Seed 2 historical rides within 30d & 7d so has_sufficient_baseline == True
        now_base = datetime(2026, 11, 25, 8, 0, 0, tzinfo=timezone.utc)
        for day_offset, speed_mps, hr_val, pwr_val in ((6, 7.2, 140, 165.0), (2, 7.6, 144, 175.0)):
            st = now_base - timedelta(days=day_offset)
            h_pts = _make_track_points(
                start_dt=st,
                count=80,
                step_seconds=5,
                speed_mps=speed_mps,
                hr_base=hr_val,
                power_watts=pwr_val,
            )
            self._upload_ride(
                self.USER_A,
                _make_ride_payload(title=f"历史基线骑行-{day_offset}d", start_dt=st, track_points=h_pts),
            )

        # Target ride (> 2.5 km, 2 distinct speed/power/HR halves + cadence + climb)
        pts: list[dict[str, Any]] = []
        cum_dist = 0.0
        for i in range(120):
            ts = now_base + timedelta(seconds=i * 5)
            is_second = i >= 60
            spd = 8.6 if is_second else 7.4
            hr = 154 if is_second else 142
            pwr = 210.0 if is_second else 170.0
            alt = 10.0 + (i * 0.65 if i < 40 else 26.0 + (i - 40) * 0.1)
            cad = 0 if (i % 12 == 0) else (66 if i < 40 else 86)
            if i > 0:
                cum_dist += spd * 5.0
            pts.append(
                {
                    "timestamp": _iso(ts),
                    "latitude": round(31.2304 + cum_dist / 111_320.0, 6),
                    "longitude": 121.4737,
                    "altitude": round(alt, 1),
                    "horizontalAccuracy": 4.0,
                    "speed": spd,
                    "heartRate": hr,
                    "estimatedPower": pwr,
                    "cadence": cad,
                    "grade": 4.2 if i < 40 else 0.5,
                    "distanceFromStart": round(cum_dist, 1),
                }
            )
        target_payload = _make_ride_payload(title="v4全量特征目标骑行", start_dt=now_base, track_points=pts)
        target_payload["totalElevationGain"] = 45.0
        target_payload["averagePower"] = 189.0
        target_payload["normalizedPowerWatts"] = 198.5
        target_payload["averageCadence"] = 80
        target_payload["maxCadence"] = 94
        target_ride_id = self._upload_ride(self.USER_A, target_payload)

        # Also upload a second ride without cadence to verify cadence_visual == None when absent
        no_cad_start = now_base + timedelta(hours=3)
        no_cad_pts = _make_track_points(start_dt=no_cad_start, count=80, step_seconds=5, speed_mps=7.8)
        no_cad_ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="v4无踏频对照骑行", start_dt=no_cad_start, track_points=no_cad_pts),
        )

        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        original_llm_fn = server_main.generate_ride_analysis_with_llm
        captured_features: dict[str, dict[str, Any]] = {}

        async def _capture(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            captured_features[features["ride"]["title"]] = features
            return _make_v4_llm_report(), "glm-4.7-flash"

        server_main.generate_ride_analysis_with_llm = _capture
        try:
            res = self.client.get(
                f"/api/rides/{target_ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(res.status_code, 200, res.text)
            body = res.json()

            res_no_cad = self.client.get(
                f"/api/rides/{no_cad_ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(res_no_cad.status_code, 200, res_no_cad.text)
            body_no_cad = res_no_cad.json()
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

        # Verify Task 1 sports-science features injected into llm_features
        feat = captured_features["v4全量特征目标骑行"]
        ride_f = feat["ride"]
        self.assertAlmostEqual(ride_f["np_w"], 198.5, places=1)
        self.assertIsNotNone(ride_f["elev_gain_per_km"])
        self.assertGreater(ride_f["elev_gain_per_km"], 0.0)
        self.assertAlmostEqual(ride_f["power_to_weight_w_per_kg"], round(189.0 / 70.0, 2), places=2)
        self.assertIsNotNone(ride_f["mechanical_work_kj"])
        self.assertGreater(ride_f["mechanical_work_kj"], 50.0)

        hr_f = feat["heart_rate"]
        self.assertIsNotNone(hr_f["avg_hr_pct_of_max"])
        self.assertIsNotNone(hr_f["max_hr_pct_of_max"])
        self.assertIsNotNone(hr_f["intensity_breakdown_minutes"])
        for k in ("recovery_minutes", "aerobic_minutes", "tempo_minutes", "anaerobic_minutes"):
            self.assertIn(k, hr_f["intensity_breakdown_minutes"])
            self.assertGreaterEqual(hr_f["intensity_breakdown_minutes"][k], 0.0)

        hs_f = feat["half_splits"]
        self.assertIsNotNone(hs_f)
        self.assertIsNotNone(hs_f["first_half_avg_power_w"])
        self.assertIsNotNone(hs_f["second_half_avg_power_w"])
        self.assertIsNotNone(hs_f["power_diff_pct"])
        self.assertIn("decoupling_pct", hs_f)
        self.assertIsNotNone(hs_f["decoupling_pct"])

        km_f = feat["km_highlights"]
        self.assertIsNotNone(km_f)
        self.assertIsNotNone(km_f["fastest_km"]["avg_hr_bpm"])
        self.assertIsNotNone(km_f["slowest_km"]["avg_hr_bpm"])
        self.assertIsNotNone(km_f["max_climb_km"])
        self.assertIsNotNone(km_f["max_climb_km"]["avg_hr_bpm"])

        base_f = feat["history_baseline"]
        self.assertTrue(base_f["has_sufficient_baseline"])
        self.assertIsNotNone(base_f["avg_hr_30d_bpm"])
        self.assertIsNotNone(base_f["avg_np_30d_w"])
        self.assertIsNotNone(base_f["vs_30d_np_pct"])
        self.assertIsNotNone(base_f["total_moving_time_7d_hours"])
        self.assertGreater(base_f["total_moving_time_7d_hours"], 0.0)

        # Verify Task 2 v5 top-level contract & deterministic visual payload
        self.assertEqual(body["schemaVersion"], 5)
        self.assertEqual(len(body["insights"]), 3)
        self.assertEqual(len(body["highlights"]), 3)
        for ins in body["insights"]:
            for key in ("category", "headline", "metric", "metricLabel", "detail", "tone"):
                self.assertIn(key, ins)
                self.assertTrue(str(ins[key]).strip())
        self.assertIn("nextRideTarget", body)
        self.assertTrue(body["nextRideTarget"]["title"])
        self.assertTrue(body["nextRideTarget"]["target"])
        self.assertIn(body["nextRideTarget"]["tone"], ("orange", "green", "blue", "neutral"))

        vis = body["visual"]
        self.assertEqual(len(vis["quick_stats"]), 3)
        self.assertGreaterEqual(len(vis["baseline_deltas"]), 2)
        for delta in vis["baseline_deltas"]:
            for key in ("label", "value_text", "delta_pct", "direction", "tone"):
                self.assertIn(key, delta)
            self.assertIn(delta["direction"], ("positive", "negative", "neutral"))

        pace_vis = vis["pace_comparison"]
        self.assertIsNotNone(pace_vis)
        self.assertIsNotNone(pace_vis["first_half_hr_bpm"])
        self.assertIsNotNone(pace_vis["second_half_hr_bpm"])
        self.assertIsNotNone(pace_vis["speed_diff_pct"])

        ib_vis = vis["intensity_breakdown"]
        self.assertIsNotNone(ib_vis)
        for k in ("recovery_minutes", "aerobic_minutes", "tempo_minutes", "anaerobic_minutes"):
            self.assertIn(k, ib_vis)
            self.assertIsNotNone(ib_vis[k])

        cad_vis = vis["cadence_visual"]
        self.assertIsNotNone(cad_vis)
        self.assertEqual(cad_vis["avg_rpm"], 80)
        self.assertEqual(cad_vis["max_rpm"], 94)
        self.assertIsNotNone(cad_vis["coasting_pct"])
        self.assertIsNotNone(cad_vis["low_heavy_pct"])
        self.assertIsNotNone(cad_vis["efficient_pct"])
        self.assertIsNotNone(cad_vis["high_pct"])

        # Ride without cadence must have cadence_visual == None
        self.assertIsNone(body_no_cad["visual"]["cadence_visual"])

    # 15. AI Analysis v4: Prompt Hygiene, Strict Parser Validation & Rule-Based Fallback Contract
    def test_ai_v4_prompt_parser_validation_and_rule_fallback_contract(self) -> None:
        prompt = server_main.CYCLING_COACH_SYSTEM_PROMPT
        self.assertIn("insights", prompt)
        self.assertIn("nextRideTarget", prompt)
        self.assertIn("headline", prompt)
        self.assertIn("metricLabel", prompt)
        self.assertIn("W/kg", prompt)
        self.assertIn("climb_avg_cadence_rpm", prompt)
        self.assertIn("coasting_zero_cadence_pct", prompt)

        # Valid v4 JSON parses cleanly, strips markdown/emoji, fills missing metricLabel/tone, maps highlights
        raw_valid = json.dumps(
            {
                "tag": "稳态节奏拉练、额外词",
                "summary": "**本场配速控制非常紧凑**，全程移动均速 28.4 公里每小时，后程心率漂移很低。",
                "insights": [
                    {
                        "category": "配速效率",
                        "headline": "后半程提速且心率很稳",
                        "metric": "+0.9 km/h",
                        "metricLabel": "后半程变化",
                        "detail": "前半程按 27.9 km/h 压住节奏，后半程顺势拉到 28.8 km/h 且心率几乎没飘，说明有氧耐力余量充足。",
                        "tone": "green",
                    },
                    {
                        "category": "踏频发力",
                        "headline": "爬坡偏重齿比注意护膝",
                        "metric": "68 RPM",
                        "detail": "平路踏频保持在 86 RPM 很顺畅，但上坡掉到 68 RPM 偏重齿比硬踩，长时间拉练会增加膝关节压力。",
                        "tone": "invalid-tone",
                    },
                    {
                        "category": "功率输出",
                        "headline": "功重比稳在 2.65 W/kg",
                        "metric": "2.65 W/kg",
                        "metricLabel": "平均功重比",
                        "detail": "整场估算均功 186 W、总机械功 558 kJ，发力连贯度高，适合继续拉长稳态巡航时间。",
                        "tone": "orange",
                    },
                ],
                "nextRideTarget": {
                    "title": "下次骑行目标",
                    "target": "爬坡稳住 78–85 RPM",
                    "tone": "orange",
                },
                "advice": "下次遇到 3% 以上坡段提前退两档轻齿比，把转速拉到 80 RPM 左右，能明显减轻下肢疲劳。",
            },
            ensure_ascii=False,
        )
        parsed = server_main._parse_and_validate_llm_report_v4(f"```json\n{raw_valid}\n```")
        self.assertEqual(parsed["tag"], "稳态节奏拉练")
        self.assertIn("km/h", parsed["summary"])
        self.assertNotIn("公里每小时", parsed["summary"])
        self.assertNotIn("**", parsed["summary"])
        self.assertEqual(len(parsed["insights"]), 3)
        self.assertEqual(parsed["insights"][1]["tone"], "neutral")
        self.assertEqual(parsed["insights"][1]["metricLabel"], "关键指标")
        self.assertEqual(len(parsed["highlights"]), 3)
        self.assertIn("配速效率：后半程提速且心率很稳", parsed["highlights"][0])
        self.assertEqual(parsed["nextRideTarget"]["target"], "爬坡稳住 78–85 RPM")

        # Invalid payloads (missing insights) must raise ValueError
        with self.assertRaises(ValueError):
            server_main._parse_and_validate_llm_report_v4(
                json.dumps({"tag": "测试", "summary": "总结", "highlights": ["a", "b", "c"], "advice": "建议"})
            )

        # Missing nextRideTarget must gracefully fall back from advice instead of failing the whole report
        no_target_payload = json.loads(raw_valid)
        no_target_payload.pop("nextRideTarget")
        parsed_fallback_target = server_main._parse_and_validate_llm_report_v4(
            json.dumps(no_target_payload, ensure_ascii=False)
        )
        self.assertEqual(parsed_fallback_target["nextRideTarget"]["title"], "下次骑行目标")
        self.assertEqual(parsed_fallback_target["nextRideTarget"]["tone"], "orange")
        self.assertTrue(parsed_fallback_target["nextRideTarget"]["target"])
        self.assertIn("爬坡" if "爬坡" in no_target_payload["advice"] else "下次遇到", parsed_fallback_target["nextRideTarget"]["target"])

    # 16. Admin Batch Regenerate AI Reports: Auth, Outdated Filtering, Scoping, Conflict & Status Tracking
    def test_admin_batch_regenerate_auth_scoping_concurrency_and_status(self) -> None:
        import time

        # 1. Both endpoints must reject unauthenticated requests with 401
        r_unauth_post = self.client.post("/api/admin/analysis/regenerate-all", json={"onlyOutdated": True})
        self.assertEqual(r_unauth_post.status_code, 401)
        r_unauth_get = self.client.get("/api/admin/analysis/regenerate-status")
        self.assertEqual(r_unauth_get.status_code, 401)

        # 2. Seed rides across USER_A and USER_B:
        #    - USER_A ride_v3: has outdated schema_version = 3 cache
        #    - USER_A ride_v4: already has up-to-date schema_version = 4 cache
        #    - USER_A ride_tiny: < 50m and < 15s (must always be excluded)
        #    - USER_B ride_missing: no AI cache yet
        t0 = datetime(2026, 11, 20, 8, 0, 0, tzinfo=timezone.utc)
        ride_v3 = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="旧版v3待升级", start_dt=t0),
        )
        ride_v4 = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="新版v4已就绪", start_dt=t0 + timedelta(days=1)),
        )
        tiny_pts = _make_track_points(start_dt=t0 + timedelta(days=2), count=2, step_seconds=5, speed_mps=2.0)
        tiny_payload = _make_ride_payload(title="短测试忽略", start_dt=t0 + timedelta(days=2), track_points=tiny_pts)
        tiny_payload["totalDistance"] = 12.0
        tiny_payload["movingTime"] = 6.0
        tiny_payload["elapsedTime"] = 6.0
        self._upload_ride(self.USER_A, tiny_payload)

        ride_b_missing = self._upload_ride(
            self.USER_B,
            _make_ride_payload(title="用户B缺失缓存", start_dt=t0 + timedelta(days=3)),
        )

        # Manually seed v3 row for ride_v3 and v4 row for ride_v4
        paths_a = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths_a) as conn:
            row_v3 = conn.execute("SELECT updated_at FROM rides WHERE id = ?;", (ride_v3,)).fetchone()
            row_v4 = conn.execute("SELECT updated_at FROM rides WHERE id = ?;", (ride_v4,)).fetchone()
            conn.execute(
                """
                INSERT INTO ride_ai_reports (
                    ride_id, ride_updated_at, model, report_json, generated_at, schema_version, context_fingerprint
                ) VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                (ride_v3, str(row_v3["updated_at"]), "glm-4.7-flash", "{}", str(row_v3["updated_at"]), 3, ""),
            )
            v4_cached_json = json.dumps(
                {
                    **_make_v4_llm_report(tag="已有新版缓存"),
                    "tagTone": "green",
                    "visual": {
                        "intensity_breakdown": None,
                        "pace_comparison": None,
                        "quick_stats": [{"label": "负荷", "value": "适中", "tone": "green"}],
                        "baseline_deltas": [],
                        "cadence_visual": None,
                    },
                },
                ensure_ascii=False,
            )
            conn.execute(
                """
                INSERT INTO ride_ai_reports (
                    ride_id, ride_updated_at, model, report_json, generated_at, schema_version, context_fingerprint
                ) VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                (ride_v4, str(row_v4["updated_at"]), "glm-4.7-flash", v4_cached_json, str(row_v4["updated_at"]), server_main.REPORT_SCHEMA_VERSION, ""),
            )
            conn.commit()

        self._login_admin()
        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"

        original_llm_fn = server_main.generate_ride_analysis_with_llm
        regenerated_titles: list[str] = []

        async def _fake_batch_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            title = str(features["ride"]["title"])
            regenerated_titles.append(title)
            return _make_v4_llm_report(tag="批量升级成功"), "glm-4.7-flash"

        server_main.generate_ride_analysis_with_llm = _fake_batch_llm
        try:
            # 3. Trigger onlyOutdated=true across all users -> should process ride_v3 + ride_b_missing (total=2)
            start_res = self.client.post(
                "/api/admin/analysis/regenerate-all",
                json={"onlyOutdated": True},
            )
            self.assertEqual(start_res.status_code, 200, start_res.text)
            start_body = start_res.json()
            self.assertEqual(start_body["total"], 2)

            # Poll until finished
            status_body = start_body
            for _ in range(40):
                st_res = self.client.get("/api/admin/analysis/regenerate-status")
                self.assertEqual(st_res.status_code, 200, st_res.text)
                status_body = st_res.json()
                if not status_body["running"]:
                    break
                time.sleep(0.05)

            self.assertFalse(status_body["running"])
            self.assertEqual(status_body["total"], 2)
            self.assertEqual(status_body["completed"], 2)
            self.assertEqual(status_body["succeeded"], 2)
            self.assertEqual(status_body["failed"], 0)
            self.assertIsNotNone(status_body["startedAt"])
            self.assertIsNotNone(status_body["finishedAt"])
            self.assertEqual(set(regenerated_titles), {"旧版v3待升级", "用户B缺失缓存"})

            # Verify DB schema_version upgraded to current (5) for ride_v3 and ride_b_missing, while ride_v4 kept original
            with server_main.get_user_db(paths_a) as conn:
                v3_now = conn.execute(
                    "SELECT schema_version, report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (ride_v3,),
                ).fetchone()
                self.assertEqual(int(v3_now["schema_version"]), server_main.REPORT_SCHEMA_VERSION)
                self.assertIn("批量升级成功", str(v3_now["report_json"]))
                v4_now = conn.execute(
                    "SELECT report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (ride_v4,),
                ).fetchone()
                self.assertIn("已有新版缓存", str(v4_now["report_json"]))

            paths_b = server_main.get_user_storage_paths(self.USER_B)
            with server_main.get_user_db(paths_b) as conn:
                b_now = conn.execute(
                    "SELECT schema_version FROM ride_ai_reports WHERE ride_id = ?;",
                    (ride_b_missing,),
                ).fetchone()
                self.assertIsNotNone(b_now)
                self.assertEqual(int(b_now["schema_version"]), server_main.REPORT_SCHEMA_VERSION)

            # 4. Trigger onlyOutdated=false scoped to USER_A -> regenerates both valid USER_A rides (total=2), ignores tiny & USER_B
            regenerated_titles.clear()
            force_res = self.client.post(
                "/api/admin/analysis/regenerate-all",
                json={"userId": self.USER_A, "onlyOutdated": False},
            )
            self.assertEqual(force_res.status_code, 200, force_res.text)
            self.assertEqual(force_res.json()["total"], 2)

            for _ in range(40):
                st_res = self.client.get("/api/admin/analysis/regenerate-status")
                status_body = st_res.json()
                if not status_body["running"]:
                    break
                time.sleep(0.05)

            self.assertFalse(status_body["running"])
            self.assertEqual(status_body["succeeded"], 2)
            self.assertEqual(set(regenerated_titles), {"旧版v3待升级", "新版v4已就绪"})

            # 5. Concurrent trigger guard: when already running, second POST returns 409
            server_main._batch_regen_manager._running = True
            try:
                conflict_res = self.client.post(
                    "/api/admin/analysis/regenerate-all",
                    json={"onlyOutdated": True},
                )
                self.assertEqual(conflict_res.status_code, 409)
            finally:
                server_main._batch_regen_manager._running = False
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

    # 17. Dual-User Same-Ride-ID Concurrent AI v4 Isolation + Historical Baseline Anti-Time-Travel Proof
    def test_ai_v4_dual_user_same_ride_id_concurrent_isolation_and_anti_time_travel_baseline(self) -> None:
        import asyncio
        import threading
        import time
        from concurrent.futures import ThreadPoolExecutor

        # 1. Configure completely distinct profiles for User A (MTB 90kg) and User B (Road 55kg)
        res_prof_a = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 195,
                "restHr": 58,
                "bikeType": "mountain",
                "riderWeightKg": 90.0,
                "bikeWeightKg": 13.0,
            },
        )
        self.assertEqual(res_prof_a.status_code, 200, res_prof_a.text)

        res_prof_b = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_B),
            json={
                "maxHr": 182,
                "restHr": 48,
                "bikeType": "road",
                "riderWeightKg": 55.0,
                "bikeWeightKg": 7.5,
            },
        )
        self.assertEqual(res_prof_b.status_code, 200, res_prof_b.text)

        def _make_fixed_ride(
            *,
            ride_id: str | None = None,
            title: str,
            start_dt: datetime,
            distance_km: float,
            speed_kmh: float,
            avg_hr: int,
            avg_power: float,
        ) -> dict[str, Any]:
            speed_mps = speed_kmh / 3.6
            pts = _make_track_points(
                start_dt=start_dt,
                count=36,
                step_seconds=5,
                speed_mps=speed_mps,
                hr_base=avg_hr,
                power_watts=avg_power,
            )
            payload = _make_ride_payload(
                ride_id=ride_id,
                title=title,
                start_dt=start_dt,
                track_points=pts,
            )
            moving_s = round((distance_km * 1000.0) / speed_mps, 1)
            payload["totalDistance"] = round(distance_km * 1000.0, 1)
            payload["movingTime"] = moving_s
            payload["elapsedTime"] = moving_s
            payload["averageMovingSpeed"] = round(speed_mps, 4)
            payload["averageHeartRate"] = avg_hr
            payload["maxHeartRate"] = avg_hr + 12
            payload["averagePower"] = avg_power
            payload["normalizedPowerWatts"] = round(avg_power * 1.03, 1)
            return payload

        now_anchor = datetime(2026, 11, 25, 8, 0, 0, tzinfo=timezone.utc)
        shared_ride_id = str(uuid.uuid4()).upper()

        # 2. Seed User A historical rides:
        #    - 2 older baseline rides BEFORE the 60-day-old ride (-75d, -68d): 15 km, 21 km/h, 138 bpm
        for idx, days_ago in enumerate((75, 68), start=1):
            self._upload_ride(
                self.USER_A,
                _make_fixed_ride(
                    title=f"用户A远古基线{idx}",
                    start_dt=now_anchor - timedelta(days=days_ago),
                    distance_km=15.0,
                    speed_kmh=21.0,
                    avg_hr=138,
                    avg_power=165.0,
                ),
            )
        #    - Target 60-day-old ride for anti-time-travel verification (-60d): 18 km, 22 km/h, 140 bpm
        old_ride_a_id = self._upload_ride(
            self.USER_A,
            _make_fixed_ride(
                title="用户A60天前老骑行",
                start_dt=now_anchor - timedelta(days=60),
                distance_km=18.0,
                speed_kmh=22.0,
                avg_hr=140,
                avg_power=175.0,
            ),
        )
        #    - 5 recent 30-day rides (-25d, -20d, -15d, -10d, -4d): 25 km, 28 km/h, 160 bpm
        for idx, days_ago in enumerate((25, 20, 15, 10, 4), start=1):
            self._upload_ride(
                self.USER_A,
                _make_fixed_ride(
                    title=f"用户A近30天基线{idx}",
                    start_dt=now_anchor - timedelta(days=days_ago),
                    distance_km=25.0,
                    speed_kmh=28.0,
                    avg_hr=160,
                    avg_power=240.0,
                ),
            )
        #    - User A target ride using shared_ride_id
        self._upload_ride(
            self.USER_A,
            _make_fixed_ride(
                ride_id=shared_ride_id,
                title="用户A当前同ID骑行",
                start_dt=now_anchor,
                distance_km=30.0,
                speed_kmh=30.0,
                avg_hr=164,
                avg_power=260.0,
            ),
        )

        # 3. Seed User B historical rides:
        #    - 3 recent 30-day rides (-22d, -14d, -3d): 12 km, 18 km/h, 125 bpm
        for idx, days_ago in enumerate((22, 14, 3), start=1):
            self._upload_ride(
                self.USER_B,
                _make_fixed_ride(
                    title=f"用户B近30天基线{idx}",
                    start_dt=now_anchor - timedelta(days=days_ago),
                    distance_km=12.0,
                    speed_kmh=18.0,
                    avg_hr=125,
                    avg_power=115.0,
                ),
            )
        #    - User B target ride using the EXACT SAME shared_ride_id
        self._upload_ride(
            self.USER_B,
            _make_fixed_ride(
                ride_id=shared_ride_id,
                title="用户B当前同ID骑行",
                start_dt=now_anchor,
                distance_km=16.0,
                speed_kmh=20.0,
                avg_hr=130,
                avg_power=130.0,
            ),
        )

        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        original_llm_fn = server_main.generate_ride_analysis_with_llm
        captured_lock = threading.Lock()
        captured_by_title: dict[str, dict[str, Any]] = {}
        active_llm_calls = 0
        max_concurrent_llm_calls = 0

        async def _fake_isolated_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            nonlocal active_llm_calls, max_concurrent_llm_calls
            with captured_lock:
                active_llm_calls += 1
                if active_llm_calls > max_concurrent_llm_calls:
                    max_concurrent_llm_calls = active_llm_calls
            try:
                await asyncio.sleep(0.06)
                title = str(features["ride"]["title"])
                with captured_lock:
                    captured_by_title[title] = json.loads(json.dumps(features, ensure_ascii=False))
                bike = str(features["rider_profile"]["bike_type"])
                wt = int(round(float(features["rider_profile"]["rider_weight_kg"])))
                tag = f"{'山地' if bike == 'mountain' else '公路'}{wt}kg"
                return _make_v4_llm_report(
                    tag=tag,
                    summary=f"{title}：{bike}/{wt}kg 独立基线验证通过。",
                ), "glm-4.7-flash"
            finally:
                with captured_lock:
                    active_llm_calls -= 1

        server_main.generate_ride_analysis_with_llm = _fake_isolated_llm
        try:
            # 4. Concurrent foreground requests for User A & User B with identical shared_ride_id
            def _fetch_for(uid: str) -> Any:
                return self.client.get(
                    f"/api/rides/{shared_ride_id}/analysis",
                    headers=self._sync_headers(uid),
                )

            with ThreadPoolExecutor(max_workers=2) as pool:
                fut_a = pool.submit(_fetch_for, self.USER_A)
                fut_b = pool.submit(_fetch_for, self.USER_B)
                res_a = fut_a.result()
                res_b = fut_b.result()

            self.assertEqual(res_a.status_code, 200, res_a.text)
            self.assertEqual(res_b.status_code, 200, res_b.text)
            self.assertGreaterEqual(
                max_concurrent_llm_calls,
                2,
                "Expected User A and User B requests with identical ride_id to execute concurrently without inflight collision",
            )
            body_a = res_a.json()
            body_b = res_b.json()

            self.assertEqual(body_a["userId"], self.USER_A)
            self.assertEqual(body_b["userId"], self.USER_B)
            self.assertEqual(body_a["rideId"], shared_ride_id)
            self.assertEqual(body_b["rideId"], shared_ride_id)
            self.assertEqual(body_a["tag"], "山地90kg")
            self.assertEqual(body_b["tag"], "公路55kg")
            self.assertIn("用户A当前同ID骑行", body_a["summary"])
            self.assertIn("用户B当前同ID骑行", body_b["summary"])

            # Verify LLM inputs for User A vs User B had zero cross-leakage
            feat_a = captured_by_title["用户A当前同ID骑行"]
            feat_b = captured_by_title["用户B当前同ID骑行"]

            self.assertEqual(feat_a["rider_profile"]["bike_type"], "mountain")
            self.assertAlmostEqual(feat_a["rider_profile"]["rider_weight_kg"], 90.0)
            self.assertEqual(feat_a["rider_profile"]["max_hr_setting"], 195)
            self.assertEqual(feat_a["history_baseline"]["has_sufficient_baseline"], True)
            self.assertEqual(feat_a["history_baseline"]["ride_count_30d"], 5)
            self.assertAlmostEqual(feat_a["history_baseline"]["avg_speed_30d_kmh"], 28.0, places=1)
            self.assertAlmostEqual(feat_a["history_baseline"]["avg_hr_30d_bpm"], 160.0, places=1)
            self.assertAlmostEqual(feat_a["history_baseline"]["avg_distance_30d_km"], 25.0, places=1)
            self.assertAlmostEqual(feat_a["history_baseline"]["rest_days_since_last_ride"], 4.0, places=1)

            self.assertEqual(feat_b["rider_profile"]["bike_type"], "road")
            self.assertAlmostEqual(feat_b["rider_profile"]["rider_weight_kg"], 55.0)
            self.assertEqual(feat_b["rider_profile"]["max_hr_setting"], 182)
            self.assertEqual(feat_b["history_baseline"]["has_sufficient_baseline"], True)
            self.assertEqual(feat_b["history_baseline"]["ride_count_30d"], 3)
            self.assertAlmostEqual(feat_b["history_baseline"]["avg_speed_30d_kmh"], 18.0, places=1)
            self.assertAlmostEqual(feat_b["history_baseline"]["avg_hr_30d_bpm"], 125.0, places=1)
            self.assertAlmostEqual(feat_b["history_baseline"]["avg_distance_30d_km"], 12.0, places=1)
            self.assertAlmostEqual(feat_b["history_baseline"]["rest_days_since_last_ride"], 3.0, places=1)

            # Verify persisted SQLite reports for shared_ride_id did not overwrite each other
            paths_a = server_main.get_user_storage_paths(self.USER_A)
            paths_b = server_main.get_user_storage_paths(self.USER_B)
            with server_main.get_user_db(paths_a) as conn_a:
                row_a = conn_a.execute(
                    "SELECT schema_version, report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (shared_ride_id,),
                ).fetchone()
                self.assertIsNotNone(row_a)
                self.assertEqual(int(row_a["schema_version"]), server_main.REPORT_SCHEMA_VERSION)
                self.assertIn("山地90kg", str(row_a["report_json"]))
                self.assertNotIn("公路55kg", str(row_a["report_json"]))

            with server_main.get_user_db(paths_b) as conn_b:
                row_b = conn_b.execute(
                    "SELECT schema_version, report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (shared_ride_id,),
                ).fetchone()
                self.assertIsNotNone(row_b)
                self.assertEqual(int(row_b["schema_version"]), server_main.REPORT_SCHEMA_VERSION)
                self.assertIn("公路55kg", str(row_b["report_json"]))
                self.assertNotIn("山地90kg", str(row_b["report_json"]))

            # 5. Execute admin regenerate-all across both users (onlyOutdated=False) and verify:
            #    - All rides across A & B stay strictly isolated (including shared_ride_id)
            #    - 60-day-old ride strictly anchors baseline to its own start_date (-60d),
            #      seeing ONLY the 2 rides in [-90d, -60d) and NEVER future rides (-25d..now) or itself!
            captured_by_title.clear()
            self._login_admin()
            regen_res = self.client.post(
                "/api/admin/analysis/regenerate-all",
                json={"onlyOutdated": False},
            )
            self.assertEqual(regen_res.status_code, 200, regen_res.text)
            # User A has 9 rides (2 old + 1 60d + 5 recent + 1 current); User B has 4 rides (3 recent + 1 current) = 13
            self.assertEqual(regen_res.json()["total"], 13)

            status_body = regen_res.json()
            for _ in range(80):
                st_res = self.client.get("/api/admin/analysis/regenerate-status")
                self.assertEqual(st_res.status_code, 200, st_res.text)
                status_body = st_res.json()
                if not status_body["running"]:
                    break
                time.sleep(0.05)

            self.assertFalse(status_body["running"])
            self.assertEqual(status_body["succeeded"], 13)
            self.assertEqual(status_body["failed"], 0)

            # Verify every User A ride got mountain/90kg and every User B ride got road/55kg
            for title, feat in captured_by_title.items():
                if title.startswith("用户A"):
                    self.assertEqual(feat["rider_profile"]["bike_type"], "mountain", title)
                    self.assertAlmostEqual(feat["rider_profile"]["rider_weight_kg"], 90.0)
                elif title.startswith("用户B"):
                    self.assertEqual(feat["rider_profile"]["bike_type"], "road", title)
                    self.assertAlmostEqual(feat["rider_profile"]["rider_weight_kg"], 55.0)

            # Anti-time-travel proof on 60-day-old ride:
            old_feat = captured_by_title["用户A60天前老骑行"]
            old_base = old_feat["history_baseline"]
            self.assertTrue(old_base["has_sufficient_baseline"])
            self.assertEqual(old_base["ride_count_30d"], 2)
            self.assertAlmostEqual(old_base["avg_distance_30d_km"], 15.0, places=1)
            self.assertAlmostEqual(old_base["avg_speed_30d_kmh"], 21.0, places=1)
            self.assertAlmostEqual(old_base["avg_hr_30d_bpm"], 138.0, places=1)
            self.assertEqual(old_base["ride_count_7d"], 0)
            self.assertAlmostEqual(old_base["rest_days_since_last_ride"], 8.0, places=1)

            # Verify persisted DB report for old_ride_a_id and shared_ride_id after regenerate-all
            with server_main.get_user_db(paths_a) as conn_a:
                old_row = conn_a.execute(
                    "SELECT schema_version, report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (old_ride_a_id,),
                ).fetchone()
                self.assertIsNotNone(old_row)
                self.assertEqual(int(old_row["schema_version"]), server_main.REPORT_SCHEMA_VERSION)
                self.assertIn("用户A60天前老骑行", str(old_row["report_json"]))

                cur_row_a = conn_a.execute(
                    "SELECT report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (shared_ride_id,),
                ).fetchone()
                self.assertIn("山地90kg", str(cur_row_a["report_json"]))
                self.assertNotIn("公路55kg", str(cur_row_a["report_json"]))

            with server_main.get_user_db(paths_b) as conn_b:
                cur_row_b = conn_b.execute(
                    "SELECT report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (shared_ride_id,),
                ).fetchone()
                self.assertIn("公路55kg", str(cur_row_b["report_json"]))
                self.assertNotIn("山地90kg", str(cur_row_b["report_json"]))
        finally:
            server_main.generate_ride_analysis_with_llm = original_llm_fn

    def test_44_di2_gear_gzip_roundtrip_and_legacy_zero_bloat(self) -> None:
        start_dt = datetime(2026, 12, 1, 8, 0, 0, tzinfo=timezone.utc)
        gear_pts = _make_track_points(start_dt=start_dt, count=12, step_seconds=5, speed_mps=8.2)
        for idx, pt in enumerate(gear_pts):
            pt["cadence"] = 86 if idx % 2 == 0 else 82
            pt["frontGearIndex"] = None
            pt["rearGearIndex"] = 7 if idx < 6 else 8
            pt["frontGearTeeth"] = 52
            pt["rearGearTeeth"] = 17 if idx < 6 else 15

        gear_payload = _make_ride_payload(title="Di2 档位同步测试", start_dt=start_dt, track_points=gear_pts)
        res = self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=gear_payload)
        self.assertEqual(res.status_code, 200, res.text)
        gear_ride_id = gear_payload["id"]

        # Verify raw .json.gz preserves non-None gear fields and omits None frontGearIndex
        paths = server_main.get_user_storage_paths(self.USER_A)
        gz_path = paths.tracks_dir / f"{gear_ride_id}.json.gz"
        raw_pts = json.loads(gzip.decompress(gz_path.read_bytes()).decode("utf-8"))
        self.assertEqual(len(raw_pts), 12)
        self.assertNotIn("frontGearIndex", raw_pts[0])
        self.assertEqual(raw_pts[0]["rearGearIndex"], 7)
        self.assertEqual(raw_pts[0]["frontGearTeeth"], 52)
        self.assertEqual(raw_pts[0]["rearGearTeeth"], 17)
        self.assertEqual(raw_pts[8]["rearGearIndex"], 8)
        self.assertEqual(raw_pts[8]["rearGearTeeth"], 15)

        # Verify GET /api/rides/{id}/tracks round-trips gear fields
        tracks_res = self.client.get(
            f"/api/rides/{gear_ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(tracks_res.status_code, 200, tracks_res.text)
        fetched = tracks_res.json()
        self.assertEqual(fetched[0]["rearGearIndex"], 7)
        self.assertEqual(fetched[0]["frontGearTeeth"], 52)
        self.assertEqual(fetched[0]["rearGearTeeth"], 17)
        self.assertNotIn("frontGearIndex", fetched[0])

        # Verify legacy no-gear ride writes zero gear keys to .json.gz
        legacy_payload = _make_ride_payload(
            title="无档位历史骑行",
            start_dt=start_dt + timedelta(hours=2),
            track_points=_make_track_points(start_dt=start_dt + timedelta(hours=2), count=10, step_seconds=5),
        )
        res_legacy = self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=legacy_payload)
        self.assertEqual(res_legacy.status_code, 200, res_legacy.text)
        legacy_gz = paths.tracks_dir / f"{legacy_payload['id']}.json.gz"
        legacy_raw = json.loads(gzip.decompress(legacy_gz.read_bytes()).decode("utf-8"))
        for key in ("frontGearIndex", "rearGearIndex", "frontGearTeeth", "rearGearTeeth"):
            self.assertNotIn(key, legacy_raw[0])

    def test_45_di2_gear_preserved_across_crop_and_copy(self) -> None:
        start_dt = datetime(2026, 12, 1, 9, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=start_dt, count=30, step_seconds=5, speed_mps=8.0)
        for idx, pt in enumerate(pts):
            pt["cadence"] = 84
            pt["frontGearIndex"] = 2 if idx >= 10 else 1
            pt["rearGearIndex"] = 5 if idx < 15 else 7
            pt["frontGearTeeth"] = 52 if idx >= 10 else 36
            pt["rearGearTeeth"] = 21 if idx < 15 else 17

        payload = _make_ride_payload(title="裁剪保留档位", start_dt=start_dt, track_points=pts)
        res = self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=payload)
        self.assertEqual(res.status_code, 200, res.text)
        ride_id = payload["id"]

        self._login_admin()

        # Copy to USER_B and verify gear fields survive copy
        copy_res = self.client.post(
            "/api/admin/rides/copy",
            json={
                "sourceUserId": self.USER_A,
                "sourceRideId": ride_id,
                "targetUserId": self.USER_B,
                "customTitle": "复制档位骑行",
            },
        )
        self.assertEqual(copy_res.status_code, 200, copy_res.text)
        copied_id = copy_res.json()["ride"]["id"]
        copied_tracks = self.client.get(
            f"/api/rides/{copied_id}/tracks",
            headers=self._sync_headers(self.USER_B),
        ).json()
        self.assertEqual(copied_tracks[0]["frontGearIndex"], 1)
        self.assertEqual(copied_tracks[0]["frontGearTeeth"], 36)
        self.assertEqual(copied_tracks[20]["rearGearIndex"], 7)
        self.assertEqual(copied_tracks[20]["rearGearTeeth"], 17)

        # Crop USER_A ride to indices [12, 24] and verify gear fields inside range are preserved
        crop_res = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": 12, "endIndex": 24},
        )
        self.assertEqual(crop_res.status_code, 200, crop_res.text)
        cropped_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(cropped_tracks), 13)
        self.assertEqual(cropped_tracks[0]["frontGearIndex"], 2)
        self.assertEqual(cropped_tracks[0]["rearGearIndex"], 5)
        self.assertEqual(cropped_tracks[0]["frontGearTeeth"], 52)
        self.assertEqual(cropped_tracks[0]["rearGearTeeth"], 21)
        self.assertEqual(cropped_tracks[-1]["rearGearIndex"], 7)
        self.assertEqual(cropped_tracks[-1]["rearGearTeeth"], 17)

    def test_46_compute_drivetrain_usage_and_heavy_gear_low_cadence(self) -> None:
        start_dt = datetime(2026, 12, 1, 10, 0, 0, tzinfo=timezone.utc)
        pts: list[dict[str, Any]] = []
        t = start_dt
        dist = 0.0

        def add_pt(
            *,
            speed: float,
            rear_idx: int,
            rear_t: int,
            cadence: int | None,
            grade: float,
        ) -> None:
            nonlocal t, dist
            pts.append(
                {
                    "timestamp": _iso(t),
                    "latitude": 31.23,
                    "longitude": 121.47 + dist * 1e-5,
                    "altitude": 10.0,
                    "horizontalAccuracy": 4.0,
                    "speed": speed,
                    "heartRate": 150,
                    "estimatedPower": 200.0,
                    "grade": grade,
                    "distanceFromStart": round(dist, 1),
                    "cadence": cadence,
                    "rearGearIndex": rear_idx,
                    "frontGearTeeth": 52,
                    "rearGearTeeth": rear_t,
                }
            )
            t += timedelta(seconds=1)
            dist += max(0.0, speed)

        # 1) Flat cruising in 52x17T (index 7, ratio 3.06): 6 ticks including 1 single-tick bounce to 8th -> debounced
        add_pt(speed=8.5, rear_idx=7, rear_t=17, cadence=88, grade=0.3)
        add_pt(speed=8.5, rear_idx=7, rear_t=17, cadence=88, grade=0.3)
        add_pt(speed=8.5, rear_idx=8, rear_t=15, cadence=88, grade=0.3)  # single-tick bounce
        add_pt(speed=8.5, rear_idx=7, rear_t=17, cadence=86, grade=0.2)
        add_pt(speed=8.5, rear_idx=7, rear_t=17, cadence=86, grade=0.2)
        add_pt(speed=8.5, rear_idx=7, rear_t=17, cadence=0, grade=0.2)  # coasting

        # 2) Stationary red light in 1st gear (52x34T) -> must be excluded from moving usage
        for _ in range(8):
            add_pt(speed=0.2, rear_idx=1, rear_t=34, cadence=0, grade=0.0)

        # 3) Heavy-gear low-cadence grinding on climb (grade 4.5%, 52x19T ratio=2.74 >= 2.1, cadence=60 < 70)
        for _ in range(4):
            add_pt(speed=5.0, rear_idx=6, rear_t=19, cadence=60, grade=4.5)

        # 4) Smooth climb in 52x28T (index 3, ratio=1.86 < 2.1, cadence=80)
        for _ in range(4):
            add_pt(speed=4.2, rear_idx=3, rear_t=28, cadence=80, grade=5.2)

        usage = server_main._compute_drivetrain_usage(pts)
        self.assertIsNotNone(usage)
        assert usage is not None
        self.assertTrue(usage["is_single_chainring"])
        self.assertEqual(usage["drivetrain_label"], "52T · 11-34T")
        # Confirmed shifts: 7 -> 6 -> 3 (single-tick 7->8->7 bounce ignored; stationary 1st ignored)
        self.assertEqual(usage["total_shifts"], 2)
        self.assertEqual(usage["front_shifts"], 0)
        self.assertEqual(usage["rear_shifts"], 2)
        self.assertEqual(usage["most_used_gear"]["label"], "52×17T")
        self.assertAlmostEqual(usage["most_used_gear"]["ratio"], round(52 / 17, 2), places=2)
        self.assertGreaterEqual(len(usage["top_gears"]), 3)
        self.assertIsNotNone(usage["climb_avg_ratio"])
        self.assertIsNotNone(usage["flat_avg_ratio"])
        self.assertLess(usage["climb_avg_ratio"], usage["flat_avg_ratio"])
        self.assertIsNotNone(usage["heavy_gear_low_cadence_pct"])
        self.assertGreater(usage["heavy_gear_low_cadence_pct"], 20.0)
        # 12-speed cassette ordered lightest (34T) to heaviest (11T)
        self.assertEqual(len(usage["groups"]), 1)
        cogs = usage["groups"][0]["cogs"]
        self.assertEqual(len(cogs), 12)
        self.assertEqual(cogs[0]["rearTeeth"], 34)
        self.assertEqual(cogs[-1]["rearTeeth"], 11)
        # Stationary 34T must have 0% usage
        self.assertEqual(cogs[0]["usagePct"], 0.0)

    def test_47_ai_v4_drivetrain_features_prompt_fallback_and_fingerprint_compat(self) -> None:
        self.assertEqual(server_main.REPORT_SCHEMA_VERSION, 5)
        # Verify prompt guidelines for drivetrain + anti-fabrication guard
        self.assertIn("drivetrain", server_main.CYCLING_COACH_SYSTEM_PROMPT)
        self.assertIn("heavy_gear_low_cadence_pct", server_main.CYCLING_COACH_SYSTEM_PROMPT)
        self.assertIn("严禁编造任何具体牙盘齿数、飞轮齿数、齿比组合或换挡次数", server_main.CYCLING_COACH_SYSTEM_PROMPT)

        start_dt = datetime(2026, 12, 1, 11, 0, 0, tzinfo=timezone.utc)
        gear_pts = _make_track_points(start_dt=start_dt, count=30, step_seconds=5, speed_mps=8.2, alt_step=0.8)
        for idx, pt in enumerate(gear_pts):
            pt["cadence"] = 62 if idx < 12 else 88
            pt["rearGearIndex"] = 7 if idx < 18 else 5
            pt["frontGearTeeth"] = 52
            pt["rearGearTeeth"] = 17 if idx < 18 else 21
        gear_ride = _make_ride_payload(title="电变齿比分析", start_dt=start_dt, track_points=gear_pts)
        legacy_pts = _make_track_points(start_dt=start_dt + timedelta(hours=1), count=30, step_seconds=5, speed_mps=8.2)
        legacy_ride = _make_ride_payload(title="传统无档位分析", start_dt=start_dt + timedelta(hours=1), track_points=legacy_pts)
        self.assertEqual(
            self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=gear_ride).status_code,
            200,
        )
        self.assertEqual(
            self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=legacy_ride).status_code,
            200,
        )

        paths = server_main.get_user_storage_paths(self.USER_A)
        profile = {"max_hr": 190, "rest_hr": 55, "bike_type": "road", "has_custom_hr": True}
        with server_main.get_user_db(paths) as conn:
            gear_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (gear_ride["id"],)).fetchone()
            legacy_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (legacy_ride["id"],)).fetchone()
            self.assertIsNotNone(gear_row)
            self.assertIsNotNone(legacy_row)

            # Feature extraction with gear -> injects drivetrain
            llm_features_gear, _, _ = server_main.compute_ride_analysis_features(
                conn=conn,
                ride_row=gear_row,
                raw_track_points=gear_pts,
                user_profile=profile,
            )
            # Feature extraction without gear -> omits drivetrain completely
            llm_features_legacy, _, _ = server_main.compute_ride_analysis_features(
                conn=conn,
                ride_row=legacy_row,
                raw_track_points=legacy_pts,
                user_profile=profile,
            )

        self.assertIn("drivetrain", llm_features_gear)
        self.assertEqual(llm_features_gear["drivetrain"]["drivetrain_label"], "52T · 11-34T")
        self.assertEqual(llm_features_gear["drivetrain"]["most_used_gear"]["label"], "52×17T")
        self.assertNotIn("drivetrain", llm_features_legacy)

        # Fingerprint exact compatibility: no-gear rides omit gear token & stay compatible with legacy cached strings
        legacy_fp = server_main._build_analysis_context_fingerprint(
            profile=profile,
            post_workout_recovery=None,
            gear_token=server_main._drivetrain_fingerprint_token(server_main._compute_drivetrain_usage(legacy_pts)),
        )
        self.assertEqual(legacy_fp, "mhr=190|rhr=55|rec=none|bike=road|rw=70.0|bw=9.0")

        gear_token = server_main._drivetrain_fingerprint_token(server_main._compute_drivetrain_usage(gear_pts))
        self.assertEqual(gear_token, "s1-g52x17")
        gear_fp = server_main._build_analysis_context_fingerprint(
            profile=profile,
            post_workout_recovery=None,
            gear_token=gear_token,
        )
        self.assertEqual(gear_fp, "mhr=190|rhr=55|rec=none|bike=road|rw=70.0|bw=9.0|gear=s1-g52x17")
        # Legacy cached fingerprint without bike=road still matches legacy_fp
        self.assertTrue(server_main._analysis_context_fingerprint_matches("mhr=190|rhr=55|rec=none", legacy_fp))
        # Cached legacy report without gear MUST miss when gear_fp is expected
        self.assertFalse(server_main._analysis_context_fingerprint_matches(legacy_fp, gear_fp))
        # Cached gear report MUST NOT downgrade when expected omits gear
        self.assertTrue(server_main._analysis_context_fingerprint_matches(gear_fp, legacy_fp))
        # Exact match passes
        self.assertTrue(server_main._analysis_context_fingerprint_matches(gear_fp, gear_fp))

    def test_48_admin_ride_detail_returns_gear_usage_and_hides_for_legacy(self) -> None:
        start_dt = datetime(2026, 12, 1, 13, 0, 0, tzinfo=timezone.utc)
        gear_pts = _make_track_points(start_dt=start_dt, count=24, step_seconds=5, speed_mps=8.0)
        for idx, pt in enumerate(gear_pts):
            pt["cadence"] = 85
            pt["rearGearIndex"] = 7 if idx < 16 else 4
            pt["frontGearTeeth"] = 52
            pt["rearGearTeeth"] = 17 if idx < 16 else 24

        gear_ride = _make_ride_payload(title="后台齿比详情", start_dt=start_dt, track_points=gear_pts)
        legacy_ride = _make_ride_payload(
            title="后台无档位详情",
            start_dt=start_dt + timedelta(hours=1),
            track_points=_make_track_points(start_dt=start_dt + timedelta(hours=1), count=20, step_seconds=5),
        )
        self.assertEqual(
            self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=gear_ride).status_code,
            200,
        )
        self.assertEqual(
            self.client.post("/api/rides", headers=self._sync_headers(self.USER_A), json=legacy_ride).status_code,
            200,
        )

        self._login_admin()

        gear_detail = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{gear_ride['id']}")
        self.assertEqual(gear_detail.status_code, 200, gear_detail.text)
        gear_body = gear_detail.json()
        usage = gear_body.get("gearUsage")
        self.assertIsNotNone(usage)
        self.assertEqual(usage["totalShifts"], 1)
        self.assertEqual(usage["drivetrainLabel"], "52T · 11-34T")
        self.assertEqual(usage["mostUsedGear"]["label"], "52×17T")
        self.assertEqual(len(usage["groups"]), 1)
        cogs = usage["groups"][0]["cogs"]
        self.assertEqual(len(cogs), 12)
        self.assertEqual(cogs[0]["rearTeeth"], 34)
        self.assertEqual(cogs[-1]["rearTeeth"], 11)

        legacy_detail = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{legacy_ride['id']}")
        self.assertEqual(legacy_detail.status_code, 200, legacy_detail.text)
        self.assertIsNone(legacy_detail.json().get("gearUsage"))

    def test_49_tts_auth_voice_mapping_validation_and_static_disk_cache(self) -> None:
        import types

        # 1. Missing or invalid X-API-Key must be rejected with 401
        res_no_key = self.client.post("/api/tts", json={"text": "继续骑行", "voice": "female"})
        self.assertEqual(res_no_key.status_code, 401)

        res_bad_key = self.client.post(
            "/api/tts",
            headers={"X-API-Key": "wrong-key", "X-User-Id": self.USER_A},
            json={"text": "继续骑行", "voice": "female"},
        )
        self.assertEqual(res_bad_key.status_code, 401)

        # Invalid X-User-Id must be rejected with 400
        res_bad_uid = self.client.post(
            "/api/tts",
            headers={"X-API-Key": self.API_KEY, "X-User-Id": "../bad"},
            json={"text": "继续骑行", "voice": "female"},
        )
        self.assertEqual(res_bad_uid.status_code, 400)

        # 2. Empty / whitespace / emoji-only / over-160-char text must be blocked with 400; invalid voice with 422
        for bad_text in ("", "   \n\t ", "🚴🔥✨", "骑" * 161):
            r_bad = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_A),
                json={"text": bad_text, "voice": "female"},
            )
            self.assertIn(r_bad.status_code, (400, 422), f"Expected 400/422 for {bad_text!r}, got {r_bad.status_code}")

        r_bad_voice = self.client.post(
            "/api/tts",
            headers=self._sync_headers(self.USER_A),
            json={"text": "已暂停", "voice": "robot"},
        )
        self.assertEqual(r_bad_voice.status_code, 422)

        # 3. Missing DASHSCOPE_API_KEY must return clean 503 Service Unavailable
        env_keys = (
            "TTS_PROVIDER",
            "VELOPRO_TTS_PROVIDER",
            "TTS_TIMEOUT_SECONDS",
            "VELOPRO_TTS_TIMEOUT_SECONDS",
            "DASHSCOPE_API_KEY",
            "DASHSCOPE_WORKSPACE_ID",
            "COSYVOICE_MODEL",
            "COSYVOICE_AUDIO_FORMAT",
            "COSYVOICE_SPEECH_RATE",
            "COSYVOICE_VOICE_FEMALE",
            "COSYVOICE_VOICE_MALE",
        )
        saved_env = {key: os.environ.get(key) for key in env_keys}
        for key in env_keys:
            os.environ.pop(key, None)

        res_missing_key = self.client.post(
            "/api/tts",
            headers=self._sync_headers(self.USER_A),
            json={"text": "已暂停", "voice": "female"},
        )
        self.assertEqual(res_missing_key.status_code, 503, res_missing_key.text)

        # 4. Mock dashscope SpeechSynthesizer to verify CosyVoice v3-flash, 128kbps format, 6.0s timeout, volume=100, and cache isolation
        recorded_calls: list[dict[str, object]] = []
        fake_format = types.SimpleNamespace(
            MP3_16000HZ_MONO_128KBPS="MP3_16000HZ_MONO_128KBPS",
            MP3_22050HZ_MONO_256KBPS="MP3_22050HZ_MONO_256KBPS",
        )
        fake_dashscope = types.SimpleNamespace(
            api_key=None,
            base_websocket_api_url="wss://dashscope.aliyuncs.com/api-ws/v1/inference",
        )

        class _FakeSynthesizer:
            def __init__(
                self,
                *,
                model: str,
                voice: str,
                format: object,
                volume: int,
                speech_rate: float,
                workspace: str | None = None,
            ) -> None:
                self.model = model
                self.voice = voice
                self.format = format
                self.volume = volume
                self.speech_rate = speech_rate
                self.workspace = workspace

            def call(self, text: str, timeout_millis: int | None = None) -> bytes:
                recorded_calls.append(
                    {
                        "text": text,
                        "model": self.model,
                        "voice": self.voice,
                        "format": self.format,
                        "volume": self.volume,
                        "speech_rate": self.speech_rate,
                        "workspace": self.workspace,
                        "timeout_millis": timeout_millis,
                        "api_key": fake_dashscope.api_key,
                    }
                )
                return f"ID3-MP3:{self.model}:{self.voice}:{text}".encode("utf-8")

        original_dashscope = server_main.dashscope
        original_synth = server_main.DashScopeSpeechSynthesizer
        original_format = server_main.DashScopeAudioFormat
        server_main.dashscope = fake_dashscope
        server_main.DashScopeSpeechSynthesizer = _FakeSynthesizer
        server_main.DashScopeAudioFormat = fake_format
        os.environ["DASHSCOPE_API_KEY"] = "test-dashscope-key"
        try:
            # Default voice omits 'voice' -> female (longanhuan_v3), model cosyvoice-v3-flash, volume=100
            res_female_1 = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_A),
                json={"text": "已暂停\x00🚴"},
            )
            self.assertEqual(res_female_1.status_code, 200, res_female_1.text)
            self.assertTrue(res_female_1.headers["content-type"].startswith("audio/mpeg"))
            self.assertEqual(res_female_1.headers.get("x-tts-cache"), "MISS")
            self.assertEqual(
                res_female_1.content,
                "ID3-MP3:cosyvoice-v3-flash:longanhuan_v3:已暂停".encode("utf-8"),
            )
            self.assertEqual(len(recorded_calls), 1)
            self.assertEqual(recorded_calls[0]["text"], "已暂停")
            self.assertEqual(recorded_calls[0]["model"], "cosyvoice-v3-flash")
            self.assertEqual(recorded_calls[0]["voice"], "longanhuan_v3")
            self.assertEqual(recorded_calls[0]["format"], "MP3_16000HZ_MONO_128KBPS")
            self.assertEqual(recorded_calls[0]["volume"], 100)
            self.assertAlmostEqual(float(recorded_calls[0]["speech_rate"]), 1.12, places=2)
            self.assertEqual(recorded_calls[0]["timeout_millis"], 6000)
            self.assertEqual(recorded_calls[0]["api_key"], "test-dashscope-key")
            self.assertNotEqual(
                server_main._tts_cache_file_path(
                    voice_key="female",
                    provider="dashscope",
                    model="cosyvoice-v3-flash",
                    voice_id="longanhuan_v3",
                    audio_format="MP3_16000HZ_MONO_128KBPS",
                    volume=100,
                    speech_rate=1.12,
                    cleaned_text="已暂停",
                ),
                server_main._tts_cache_file_path(
                    voice_key="female",
                    provider="dashscope",
                    model="cosyvoice-v3-flash",
                    voice_id="longanhuan_v3",
                    audio_format="MP3_22050HZ_MONO_256KBPS",
                    volume=100,
                    speech_rate=1.12,
                    cleaned_text="已暂停",
                ),
            )

            # Second request for same phrase from USER_B -> hits shared static disk cache (0 extra upstream calls)
            res_female_2 = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_B),
                json={"text": "已暂停", "voice": "female"},
            )
            self.assertEqual(res_female_2.status_code, 200)
            self.assertEqual(res_female_2.headers.get("x-tts-cache"), "HIT")
            self.assertEqual(res_female_2.content, res_female_1.content)
            self.assertEqual(len(recorded_calls), 1)

            # Male voice maps to longanyang and caches under tts_cache/dashscope_male/
            res_male = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_A),
                json={"text": "继续骑行", "voice": "male"},
            )
            self.assertEqual(res_male.status_code, 200, res_male.text)
            self.assertEqual(res_male.headers.get("x-tts-cache"), "MISS")
            self.assertEqual(
                res_male.content,
                "ID3-MP3:cosyvoice-v3-flash:longanyang:继续骑行".encode("utf-8"),
            )
            self.assertEqual(recorded_calls[1]["voice"], "longanyang")
            self.assertEqual(recorded_calls[1]["volume"], 100)

            # Changing model isolates cache key (must MISS instead of returning old model's audio)
            os.environ["COSYVOICE_MODEL"] = "cosyvoice-v3-plus"
            res_female_other_model = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_A),
                json={"text": "已暂停", "voice": "female"},
            )
            self.assertEqual(res_female_other_model.status_code, 200, res_female_other_model.text)
            self.assertEqual(res_female_other_model.headers.get("x-tts-cache"), "MISS")
            self.assertEqual(
                res_female_other_model.content,
                "ID3-MP3:cosyvoice-v3-plus:longanhuan_v3:已暂停".encode("utf-8"),
            )

            cache_root = server_main.get_tts_cache_dir()
            self.assertEqual(len(list((cache_root / "dashscope_female").glob("*.mp3"))), 2)
            self.assertEqual(len(list((cache_root / "dashscope_male").glob("*.mp3"))), 1)
            # Must NOT create user DB directories just for TTS requests
            self.assertFalse((server_main.get_users_dir() / self.USER_A).exists())
            self.assertFalse((server_main.get_users_dir() / self.USER_B).exists())
        finally:
            server_main.dashscope = original_dashscope
            server_main.DashScopeSpeechSynthesizer = original_synth
            server_main.DashScopeAudioFormat = original_format
            for key, value in saved_env.items():
                if value is None:
                    os.environ.pop(key, None)
                else:
                    os.environ[key] = value

    def test_50_tts_upstream_timeout_504_and_failure_502(self) -> None:
        import time
        import types

        fake_format = types.SimpleNamespace(MP3_16000HZ_MONO_128KBPS="MP3_16000HZ_MONO_128KBPS")
        fake_dashscope = types.SimpleNamespace(
            api_key=None,
            base_websocket_api_url="wss://dashscope.aliyuncs.com/api-ws/v1/inference",
        )

        class _SlowSynthesizer:
            def __init__(self, **kwargs: object) -> None:
                pass

            def call(self, text: str, timeout_millis: int | None = None) -> bytes:
                time.sleep(0.8)
                return b"late-audio"

        class _FailingSynthesizer:
            def __init__(self, **kwargs: object) -> None:
                pass

            def call(self, text: str, timeout_millis: int | None = None) -> bytes:
                raise RuntimeError("synthetic upstream disconnect")

        original_dashscope = server_main.dashscope
        original_synth = server_main.DashScopeSpeechSynthesizer
        original_format = server_main.DashScopeAudioFormat
        old_timeout_env = os.environ.get("TTS_TIMEOUT_SECONDS")
        old_key_env = os.environ.get("DASHSCOPE_API_KEY")
        os.environ["TTS_TIMEOUT_SECONDS"] = "0.2"
        os.environ["DASHSCOPE_API_KEY"] = "test-dashscope-key"
        server_main.dashscope = fake_dashscope
        server_main.DashScopeAudioFormat = fake_format
        try:
            server_main.DashScopeSpeechSynthesizer = _SlowSynthesizer
            res_timeout = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_A),
                json={"text": "超时测试短句", "voice": "female"},
            )
            self.assertEqual(res_timeout.status_code, 504, res_timeout.text)
            self.assertNotIn("超时测试短句", res_timeout.text)

            server_main.DashScopeSpeechSynthesizer = _FailingSynthesizer
            res_error = self.client.post(
                "/api/tts",
                headers=self._sync_headers(self.USER_A),
                json={"text": "异常测试短句", "voice": "male"},
            )
            self.assertEqual(res_error.status_code, 502, res_error.text)
            self.assertNotIn("异常测试短句", res_error.text)
        finally:
            server_main.dashscope = original_dashscope
            server_main.DashScopeSpeechSynthesizer = original_synth
            server_main.DashScopeAudioFormat = original_format
            if old_timeout_env is None:
                os.environ.pop("TTS_TIMEOUT_SECONDS", None)
            else:
                os.environ["TTS_TIMEOUT_SECONDS"] = old_timeout_env
            if old_key_env is None:
                os.environ.pop("DASHSCOPE_API_KEY", None)
            else:
                os.environ["DASHSCOPE_API_KEY"] = old_key_env

    def test_51_ssot_bounds_unified_3s_peak_and_llm_provider_capabilities(self) -> None:
        # 1. Dual-end SSOT bounds contract matches iOS PhysiologyBounds / RideMotionThresholds 100%
        self.assertEqual((server_main.MIN_VALID_HR_BPM, server_main.MAX_VALID_HR_BPM), (30, 240))
        self.assertEqual((server_main.MIN_VALID_MAX_HR_BPM, server_main.MAX_VALID_MAX_HR_BPM), (100, 230))
        self.assertEqual((server_main.MIN_VALID_REST_HR, server_main.MAX_VALID_REST_HR), (38, 85))
        self.assertEqual(server_main.DEFAULT_REST_HR, 60)
        self.assertEqual(server_main.FALLBACK_REST_HR, 65)
        self.assertEqual(server_main.MIN_HR_RESERVE_SPREAD_BPM, 15)
        self.assertEqual(server_main.MAX_VALID_SPEED_MPS, 35.0)
        self.assertEqual(server_main.OFFLINE_MOVING_SPEED_MPS, 0.7)
        self.assertEqual(server_main.MAX_VALID_POWER_WATTS, 2000.0)

        # 2. Unified 3s sustained peak speed: AI feature engine and offline recompute match 100% (both despike isolated 32 m/s spike)
        base_dt = datetime(2026, 12, 1, 8, 0, 0, tzinfo=timezone.utc)
        speeds = [8.0, 8.0, 8.0, 32.0, 8.0, 12.0, 12.0, 12.0, 12.0, 8.0]
        raw_points = []
        cum_dist = 0.0
        for idx, spd in enumerate(speeds):
            if idx > 0:
                cum_dist += 8.0 if spd > 20.0 else spd
            raw_points.append(
                {
                    "timestamp": server_main.format_iso8601_utc(base_dt + timedelta(seconds=idx)),
                    "latitude": 31.2304 + (cum_dist / 111_320.0),
                    "longitude": 121.4737,
                    "altitude": 15.0,
                    "horizontalAccuracy": 5.0,
                    "speed": spd,
                    "heartRate": 145,
                    "estimatedPower": 210.0,
                    "grade": 0.0,
                    "distanceFromStart": cum_dist,
                }
            )
        sanitized = server_main._sanitize_track_points(raw_points)
        normalized = server_main._normalize_raw_track_for_recompute(raw_points)
        ai_peak_kmh = server_main._compute_3s_peak_speed_kmh(sanitized, fallback_max_speed_mps=0.0)
        recomputed = server_main._recompute_ride_metrics(normalized)
        self.assertIsNotNone(ai_peak_kmh)
        self.assertAlmostEqual(ai_peak_kmh, round(recomputed["max_speed"] * 3.6, 2), places=2)
        self.assertAlmostEqual(ai_peak_kmh, 43.2, places=1)  # 12.0 m/s = 43.2 km/h; 32 m/s spike despiked

        # 3. Declarative LLMProviderCapabilities strategy behavior (zero vendor if/else sprawl)
        zhipu_cap = server_main.resolve_llm_provider_capabilities("https://open.bigmodel.cn/api/paas/v4", "glm-4.7-flash")
        self.assertEqual(zhipu_cap.provider_id, "zhipu")
        self.assertEqual(zhipu_cap.resolve_thinking_payload("glm-4.7-flash", "auto"), {"type": "disabled"})
        self.assertIsNone(zhipu_cap.resolve_thinking_payload("glm-4-flash-250414", "auto"))
        self.assertTrue(zhipu_cap.is_retryable_error(RuntimeError("Upstream LLM HTTP 400: code 1305")))

        ds_cap = server_main.resolve_llm_provider_capabilities("https://api.deepseek.com/v1", "deepseek-chat")
        self.assertEqual(ds_cap.provider_id, "deepseek")
        self.assertIsNone(ds_cap.resolve_thinking_payload("deepseek-chat", "auto"))
        self.assertEqual(ds_cap.resolve_thinking_payload("deepseek-chat", "enabled"), {"type": "enabled"})
        self.assertFalse(ds_cap.is_retryable_error(RuntimeError("Upstream LLM HTTP 400: code 1305")))

        qwen_cap = server_main.resolve_llm_provider_capabilities("https://dashscope.aliyuncs.com/compatible-mode/v1", "qwen-max")
        self.assertEqual(qwen_cap.provider_id, "dashscope")
        self.assertIsNone(qwen_cap.resolve_thinking_payload("qwen-max", "disabled"))

        generic_cap = server_main.resolve_llm_provider_capabilities("https://api.example-llm.test/v1", "custom-model")
        self.assertEqual(generic_cap.provider_id, "openai-compatible")
        self.assertTrue(generic_cap.supports_response_format)
        body = {"model": "custom-model", "thinking": {"type": "disabled"}, "response_format": {"type": "json_object"}}
        stripped = generic_cap.strip_unsupported_params_on_400(body, "unknown parameter: thinking")
        self.assertEqual(stripped, ["thinking"])
        self.assertNotIn("thinking", body)
        self.assertIn("response_format", body)

        # 4. Admin PATCH enforces unified 15 bpm reserve spread
        self._login_admin()
        self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"maxHr": 190, "restHr": 60, "bikeType": "road"},
        )
        res_bad_spread = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"maxHr": 100, "restHr": 86},
        )
        self.assertEqual(res_bad_spread.status_code, 400)
        res_ok_spread = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"maxHr": 100, "restHr": 85},
        )
        self.assertEqual(res_ok_spread.status_code, 200, res_ok_spread.text)

    def test_52_di2_profile_drivetrain_bidirectional_sync_and_index_only_resolution(self) -> None:
        self._login_admin()
        di2_drivetrain_1x = {
            "chainring": {"kind": "single1x", "teeth": 48},
            "cassettePreset": "shimano12s11to30",
        }
        bat_at = "2026-12-06T12:00:00Z"

        # 1. Client PUT /api/user/profile persists Di2 summary + drivetrain
        res_put = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 192,
                "restHr": 54,
                "bikeType": "road",
                "riderWeightKg": 68.5,
                "bikeWeightKg": 7.8,
                "di2DeviceName": "SHIMANO 105 Di2",
                "di2Battery": 80,
                "di2BatteryUpdatedAt": bat_at,
                "di2Drivetrain": di2_drivetrain_1x,
                "updatedAt": "2026-12-06T12:01:00Z",
            },
        )
        self.assertEqual(res_put.status_code, 200, res_put.text)
        body = res_put.json()
        self.assertEqual(body["di2DeviceName"], "SHIMANO 105 Di2")
        self.assertEqual(body["di2Battery"], 80)
        self.assertEqual(body["di2BatteryUpdatedAt"], bat_at)
        self.assertEqual(body["di2Drivetrain"], di2_drivetrain_1x)

        # 2. Legacy client omitting Di2 fields does NOT wipe stored Di2 fields
        res_legacy = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"maxHr": 193, "restHr": 54, "bikeType": "road"},
        )
        self.assertEqual(res_legacy.status_code, 200)
        legacy_body = res_legacy.json()
        self.assertEqual(legacy_body["di2DeviceName"], "SHIMANO 105 Di2")
        self.assertEqual(legacy_body["di2Battery"], 80)
        self.assertEqual(legacy_body["di2Drivetrain"], di2_drivetrain_1x)

        # 3. Upload index-only Di2 ride (rearGearIndex=1 without frontGearTeeth/rearGearTeeth):
        #    backend must resolve teeth from synced di2Drivetrain (48T x 30T, NOT default 52T x 34T)!
        ride_id = str(uuid.uuid4()).upper()
        base_dt = datetime(2026, 12, 6, 9, 0, 0, tzinfo=timezone.utc)
        index_only_pts = [
            {
                "timestamp": server_main.format_iso8601_utc(base_dt + timedelta(seconds=i * 5)),
                "latitude": 31.2304 + (i * 40.0) / 111_320.0,
                "longitude": 121.4737,
                "altitude": 20.0,
                "horizontalAccuracy": 5.0,
                "speed": 8.0,
                "heartRate": 148,
                "estimatedPower": 195.0,
                "grade": 0.0,
                "distanceFromStart": float(i * 40),
                "cadence": 86,
                "rearGearIndex": 1,
            }
            for i in range(12)
        ]
        res_up = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json={
                "id": ride_id,
                "title": "Di2 齿比档案解析测试",
                "startDate": server_main.format_iso8601_utc(base_dt),
                "endDate": server_main.format_iso8601_utc(base_dt + timedelta(seconds=55)),
                "totalDistance": 440.0,
                "movingTime": 55.0,
                "elapsedTime": 55.0,
                "totalElevationGain": 0.0,
                "totalElevationLoss": 0.0,
                "averageMovingSpeed": 8.0,
                "maxSpeed": 8.2,
                "averageHeartRate": 148,
                "maxHeartRate": 152,
                "averagePower": 195.0,
                "maxPower": 210.0,
                "activeCalories": 25.0,
                "heartRateZoneSeconds": {"Z2": 55.0},
                "updatedAt": server_main.format_iso8601_utc(base_dt + timedelta(seconds=60)),
                "trackPoints": index_only_pts,
            },
        )
        self.assertEqual(res_up.status_code, 200, res_up.text)

        admin_detail = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{ride_id}")
        self.assertEqual(admin_detail.status_code, 200, admin_detail.text)
        gear_usage = admin_detail.json()["gearUsage"]
        self.assertEqual(gear_usage["mostUsedGear"]["frontTeeth"], 48)
        self.assertEqual(gear_usage["mostUsedGear"]["rearTeeth"], 30)
        self.assertEqual(gear_usage["drivetrainLabel"], "48T · 11-30T")

        # Without drivetrain_config, index-only tracks NEVER fabricate 52T / 34T teeth
        fallback_usage = server_main._compute_drivetrain_usage(index_only_pts, drivetrain_config=None)
        self.assertIsNotNone(fallback_usage)
        self.assertIsNone(fallback_usage["most_used_cog_detail"]["frontTeeth"])
        self.assertIsNone(fallback_usage["most_used_cog_detail"]["rearTeeth"])
        self.assertEqual(fallback_usage["most_used_cog_detail"]["label"], "1档")

        # 4. Admin PATCH updates di2Drivetrain to double2x while preserving read-only Di2 battery summary
        di2_drivetrain_2x = {
            "chainring": {"kind": "double2x", "smallTeeth": 34, "largeTeeth": 50},
            "cassettePreset": "shimano12s11to36",
        }
        res_admin_bad = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"di2Drivetrain": {"chainring": {"kind": "triple3x"}, "cassettePreset": "invalid"}},
        )
        self.assertEqual(res_admin_bad.status_code, 400)

        res_admin_patch = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"di2Drivetrain": di2_drivetrain_2x},
        )
        self.assertEqual(res_admin_patch.status_code, 200, res_admin_patch.text)
        patched_prof = res_admin_patch.json()["userProfile"]
        self.assertEqual(patched_prof["di2Drivetrain"], di2_drivetrain_2x)
        self.assertEqual(patched_prof["di2DeviceName"], "SHIMANO 105 Di2")
        self.assertEqual(patched_prof["di2Battery"], 80)

        # 5. Client unbind sends di2DeviceName=null -> clears Di2 device summary while preserving di2Drivetrain
        res_unbind = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"di2DeviceName": None, "di2Battery": None, "di2BatteryUpdatedAt": None},
        )
        self.assertEqual(res_unbind.status_code, 200)
        unbound = res_unbind.json()
        self.assertIsNone(unbound["di2DeviceName"])
        self.assertIsNone(unbound["di2Battery"])
        self.assertIsNone(unbound["di2BatteryUpdatedAt"])
        self.assertEqual(unbound["di2Drivetrain"], di2_drivetrain_2x)

    def test_53_admin_delete_and_merge_tombstones_plus_unconditional_edge_tts_cleanup(self) -> None:
        self._login_admin()
        r1 = str(uuid.uuid4()).upper()
        r2 = str(uuid.uuid4()).upper()
        r3 = str(uuid.uuid4()).upper()
        base = datetime(2026, 12, 5, 7, 0, 0, tzinfo=timezone.utc)

        for idx, rid in enumerate((r1, r2, r3)):
            start = base + timedelta(hours=idx)
            pts = [
                {
                    "timestamp": server_main.format_iso8601_utc(start + timedelta(seconds=step * 5)),
                    "latitude": 31.2304 + (step * 35.0) / 111_320.0,
                    "longitude": 121.4737,
                    "altitude": 15.0,
                    "horizontalAccuracy": 5.0,
                    "speed": 7.0,
                    "heartRate": 140,
                    "estimatedPower": 170.0,
                    "grade": 0.0,
                    "distanceFromStart": float(step * 35),
                }
                for step in range(6)
            ]
            res_up = self.client.post(
                "/api/rides",
                headers=self._sync_headers(self.USER_A),
                json={
                    "id": rid,
                    "title": f"骑行-{idx + 1}",
                    "startDate": server_main.format_iso8601_utc(start),
                    "endDate": server_main.format_iso8601_utc(start + timedelta(seconds=25)),
                    "totalDistance": 175.0,
                    "movingTime": 25.0,
                    "elapsedTime": 25.0,
                    "totalElevationGain": 0.0,
                    "totalElevationLoss": 0.0,
                    "averageMovingSpeed": 7.0,
                    "maxSpeed": 7.2,
                    "activeCalories": 15.0,
                    "heartRateZoneSeconds": {"Z2": 25.0},
                    "updatedAt": server_main.format_iso8601_utc(start + timedelta(seconds=30)),
                    "trackPoints": pts,
                },
            )
            self.assertEqual(res_up.status_code, 200, res_up.text)

        # Capture initial sync cursor before /admin deletion & merge
        res_initial = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
        self.assertEqual(res_initial.status_code, 200)
        since_cursor = res_initial.headers["X-Server-Cursor"]
        self.assertNotIn("X-Deleted-Ride-Ids", res_initial.headers)

        # 1. Admin deletes R1 -> incremental GET /api/rides?since= surfaces R1 in X-Deleted-Ride-Ids
        res_del = self.client.delete(f"/api/admin/users/{self.USER_A}/rides/{r1}")
        self.assertEqual(res_del.status_code, 200)

        res_inc_1 = self.client.get(
            "/api/rides",
            params={"since": since_cursor},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(res_inc_1.status_code, 200)
        self.assertIsInstance(res_inc_1.json(), list)
        deleted_hdr_1 = set(res_inc_1.headers.get("X-Deleted-Ride-Ids", "").split(","))
        self.assertIn(r1, deleted_hdr_1)

        # 2. Admin merges R2 + R3 with deleteOriginals=True -> incremental sync returns merged ride + R2/R3 tombstones
        res_merge = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={"rideIds": [r2, r3], "newTitle": "合并后骑行", "deleteOriginals": True},
        )
        self.assertEqual(res_merge.status_code, 200, res_merge.text)
        merged_id = res_merge.json()["ride"]["id"]

        res_inc_2 = self.client.get(
            "/api/rides",
            params={"since": since_cursor},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(res_inc_2.status_code, 200)
        returned_ids = {item["id"] for item in res_inc_2.json()}
        self.assertIn(merged_id, returned_ids)
        deleted_hdr_2 = set(res_inc_2.headers.get("X-Deleted-Ride-Ids", "").split(","))
        self.assertTrue({r1, r2, r3}.issubset(deleted_hdr_2))

        # 3. Unconditional stale TTS cache cleanup sweeps all edge_* dirs even when total entries == 1 (<< 300)
        cache_root = server_main.get_tts_cache_dir()
        active_dir = cache_root / "dashscope_female"
        active_dir.mkdir(parents=True, exist_ok=True)
        active_file = active_dir / "mp3_16000hz_mono_128kbps_valid.mp3"
        active_file.write_bytes(b"valid-audio")
        stale_format_file = active_dir / "mp3_22050hz_mono_256kbps_old.mp3"
        stale_format_file.write_bytes(b"old-format")
        edge_female = cache_root / "edge_female"
        edge_male = cache_root / "edge_male"
        edge_female.mkdir(parents=True, exist_ok=True)
        edge_male.mkdir(parents=True, exist_ok=True)
        (edge_female / "legacy.mp3").write_bytes(b"edge-audio")
        (edge_male / "legacy.mp3").write_bytes(b"edge-audio")

        with server_main._tts_cache_lock:
            server_main._evict_tts_cache_lru_locked(max_entries=300)

        self.assertFalse(edge_female.exists())
        self.assertFalse(edge_male.exists())
        self.assertFalse(stale_format_file.exists())
        self.assertTrue(active_file.exists())

    def test_54_analysis_get_is_read_only_and_preserves_recovery_on_admin_regen(self) -> None:
        base_dt = datetime(2026, 12, 3, 8, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=30, step_seconds=5, speed_mps=8.2)
        payload = _make_ride_payload(title="只读分析与恢复心率保留测试", start_dt=base_dt, track_points=pts)
        ride_id = self._upload_ride(self.USER_A, payload)

        # Save initial user profile with an explicit timestamp
        initial_ts = "2026-12-03T07:00:00Z"
        r_prof = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 188,
                "restHr": 54,
                "riderWeightKg": 68.0,
                "bikeWeightKg": 8.2,
                "bikeType": "road",
                "updatedAt": initial_ts,
            },
        )
        self.assertEqual(r_prof.status_code, 200, r_prof.text)
        before_prof = self.client.get("/api/user/profile", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(before_prof["updatedAt"], initial_ts)

        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        llm_calls: list[dict[str, Any]] = []
        orig_llm = server_main.generate_ride_analysis_with_llm

        async def _fake_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            llm_calls.append(features)
            return (
                _make_v4_llm_report(
                    tag="稳态测试",
                    summary="本次骑行节奏稳定，心率输出均匀，整体控制良好。",
                    advice="下次继续保持稳态有氧节奏。",
                ),
                "glm-4.7-flash",
            )

        server_main.generate_ride_analysis_with_llm = _fake_llm
        try:
            dt_json = json.dumps(
                {
                    "chainring": {"kind": "single1x", "teeth": 44},
                    "cassettePreset": "shimano12s11to34",
                }
            )
            # 1. GET /analysis with different query params + recovery HR MUST NOT mutate user_profile
            r_ana = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={
                    "force": "false",
                    "max_hr": 195,
                    "rest_hr": 50,
                    "rider_weight_kg": 72.5,
                    "bike_weight_kg": 9.0,
                    "bike_type": "gravel",
                    "di2_drivetrain": dt_json,
                    "recovery_drop_1m": 31,
                    "recovery_start_hr": 146,
                    "recovery_end_hr": 102,
                },
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_ana.status_code, 200, r_ana.text)
            body1 = r_ana.json()
            self.assertIn("bike=gravel", body1["contextFingerprint"])
            self.assertIn("rw=72.5", body1["contextFingerprint"])
            self.assertIn("bw=9.0", body1["contextFingerprint"])
            self.assertIn("dt=1x44@34,30,27,24,21,19,17,15,14,13,12,11", body1["contextFingerprint"])
            self.assertIn("rec=d31-s146-e102", body1["contextFingerprint"])
            self.assertEqual(len(llm_calls), 1)

            after_prof = self.client.get("/api/user/profile", headers=self._sync_headers(self.USER_A)).json()
            self.assertEqual(after_prof["updatedAt"], initial_ts)
            self.assertEqual(after_prof["maxHr"], 188)
            self.assertEqual(after_prof["bikeType"], "road")

            # 2. Weight change invalidates cache
            r_ana2 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={
                    "force": "false",
                    "max_hr": 195,
                    "rest_hr": 50,
                    "rider_weight_kg": 75.0,
                    "bike_weight_kg": 9.0,
                    "bike_type": "gravel",
                    "di2_drivetrain": dt_json,
                    "recovery_drop_1m": 31,
                    "recovery_start_hr": 146,
                    "recovery_end_hr": 102,
                },
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_ana2.status_code, 200, r_ana2.text)
            self.assertFalse(r_ana2.json()["cached"])
            self.assertEqual(len(llm_calls), 2)

            # 3. Admin force-regenerate preserves cached post_workout_recovery instead of clobbering to None
            self._login_admin()
            r_admin_regen = self.client.post(
                f"/api/admin/users/{self.USER_A}/rides/{ride_id}/analysis",
                params={"force": "true"},
            )
            self.assertEqual(r_admin_regen.status_code, 200, r_admin_regen.text)
            regen_body = r_admin_regen.json()
            self.assertIn("rec=d31-s146-e102", regen_body["contextFingerprint"])
            self.assertIn("post_workout_recovery", llm_calls[-1])
            self.assertEqual(llm_calls[-1]["post_workout_recovery"]["drop_1m_bpm"], 31)
        finally:
            server_main.generate_ride_analysis_with_llm = orig_llm

    def test_55_drivetrain_custom_cassette_anti_fabrication_and_bike_type_heavy_gear(self) -> None:
        # 1. Custom 13-speed cassette + MTB 28T 1x chainring passes validation and round-trips through profile
        custom_13s_cogs = [46, 40, 36, 32, 28, 25, 22, 19, 17, 15, 13, 12, 10]
        custom_cfg = {
            "chainring": {"kind": "single1x", "teeth": 28},
            "cassettePreset": "shimano12s11to34",
            "customCassetteCogs": custom_13s_cogs,
        }
        r_put = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"di2Drivetrain": custom_cfg, "bikeType": "mountain"},
        )
        self.assertEqual(r_put.status_code, 200, r_put.text)
        saved_dt = r_put.json()["di2Drivetrain"]
        self.assertEqual(saved_dt["chainring"], {"kind": "single1x", "teeth": 28})
        self.assertEqual(saved_dt["customCassetteCogs"], custom_13s_cogs)

        # 2. 13-speed tracks with custom cassette resolve exact 13th cog (10T), while without config rearTeeth stays None
        base_dt = datetime(2026, 12, 4, 9, 0, 0, tzinfo=timezone.utc)
        pts_13s = _make_track_points(start_dt=base_dt, count=15, step_seconds=5, speed_mps=6.5)
        for pt in pts_13s:
            pt["cadence"] = 60
            pt["rearGearIndex"] = 13

        usage_custom = server_main._compute_drivetrain_usage(pts_13s, drivetrain_config=custom_cfg)
        self.assertIsNotNone(usage_custom)
        self.assertEqual(usage_custom["most_used_cog_detail"]["frontTeeth"], 28)
        self.assertEqual(usage_custom["most_used_cog_detail"]["rearTeeth"], 10)
        self.assertEqual(usage_custom["drivetrain_label"], "28T · 10-46T")

        usage_unknown = server_main._compute_drivetrain_usage(pts_13s, drivetrain_config=None)
        self.assertIsNotNone(usage_unknown)
        self.assertIsNone(usage_unknown["most_used_cog_detail"]["frontTeeth"])
        self.assertIsNone(usage_unknown["most_used_cog_detail"]["rearTeeth"])
        self.assertEqual(usage_unknown["most_used_cog_detail"]["label"], "13档")

        # 3. Bike-type-aware heavy-gear-low-cadence threshold: ratio=2.4 triggers for mountain (>=2.0) but not road (>=2.8)
        pts_ratio_24 = _make_track_points(start_dt=base_dt, count=20, step_seconds=5, speed_mps=6.0)
        for pt in pts_ratio_24:
            pt["cadence"] = 58
            pt["rearGearIndex"] = 8
            pt["frontGearTeeth"] = 36
            pt["rearGearTeeth"] = 15  # ratio = 2.40

        usage_mtb = server_main._compute_drivetrain_usage(pts_ratio_24, bike_type="mountain")
        usage_road = server_main._compute_drivetrain_usage(pts_ratio_24, bike_type="road")
        self.assertIsNotNone(usage_mtb)
        self.assertIsNotNone(usage_road)
        self.assertGreater(usage_mtb["heavy_gear_low_cadence_pct"], 90.0)
        self.assertEqual(usage_road["heavy_gear_low_cadence_pct"], 0.0)

    def test_56_karvonen_rounding_admin_patch_invariants_power_source_and_short_filter(self) -> None:
        # 1. Karvonen integer-rounded boundaries aligned with iOS RideSettings.heartRateZoneBoundaries()
        # rest=60, max=190 => hrr=130 => bounds: 138, 151, 164, 177
        self.assertEqual(server_main._karvonen_zone(137, 190, 60), "Z1")
        self.assertEqual(server_main._karvonen_zone(138, 190, 60), "Z2")
        self.assertEqual(server_main._karvonen_zone(150, 190, 60), "Z2")
        self.assertEqual(server_main._karvonen_zone(151, 190, 60), "Z3")
        self.assertEqual(server_main._karvonen_zone(164, 190, 60), "Z4")
        self.assertEqual(server_main._karvonen_zone(177, 190, 60), "Z5")

        # 2. Short excluded ride SSOT aligns with iOS RideRecord.shouldExcludeFromCloudSync:
        #    (<50m && <15s) OR (<50m && track_point_count <= 0)
        self.assertTrue(server_main._is_short_excluded_ride(20.0, 120.0, 0))
        self.assertFalse(server_main._is_short_excluded_ride(1000.0, 120.0, 0))
        self.assertTrue(server_main._is_short_excluded_ride(30.0, 10.0, 5))
        self.assertFalse(server_main._is_short_excluded_ride(100.0, 20.0, 5))

        # 3. TrackPoint powerSource='meter' round-trips cleanly & admin_patch_ride enforces cross-field invariants
        base_dt = datetime(2026, 12, 5, 10, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=12, step_seconds=5, speed_mps=8.0)
        for pt in pts:
            pt["power"] = 215.0
            pt["powerSource"] = "meter"
            pt["cadence"] = 88
        payload = _make_ride_payload(title="功率来源与物理不变量校验", start_dt=base_dt, track_points=pts)
        payload["averagePower"] = 215.0
        payload["normalizedPower"] = 220.0
        payload["maxPower"] = 250.0
        payload["averageCadence"] = 88
        payload["maxCadence"] = 96
        ride_id = self._upload_ride(self.USER_A, payload)

        res_tracks = self.client.get(f"/api/rides/{ride_id}/tracks", headers=self._sync_headers(self.USER_A))
        self.assertEqual(res_tracks.status_code, 200, res_tracks.text)
        returned_pts = res_tracks.json()
        self.assertEqual(returned_pts[0]["powerSource"], "meter")

        self._login_admin()
        for bad_patch in (
            {"movingTime": 9999.0, "elapsedTime": 100.0},
            {"averageMovingSpeed": 15.0, "maxSpeed": 10.0},
            {"averageHeartRate": 170, "maxHeartRate": 150},
            {"averagePower": 260.0, "maxPower": 200.0},
            {"normalizedPower": 260.0, "maxPower": 200.0},
            {"averageCadence": 110, "maxCadence": 95},
        ):
            r_bad = self.client.patch(
                f"/api/admin/users/{self.USER_A}/rides/{ride_id}",
                json=bad_patch,
            )
            self.assertEqual(r_bad.status_code, 400, f"Expected 400 for {bad_patch}, got {r_bad.status_code}: {r_bad.text}")

    def test_57_admin_gear_usage_handles_none_weighted_avg_ratio_without_500(self) -> None:
        base_dt = datetime(2026, 12, 6, 7, 30, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=18, step_seconds=5, speed_mps=8.0)
        for idx, pt in enumerate(pts):
            # Only Di2 gear indices without teeth, and user has no drivetrain config -> weighted_avg_ratio is None
            pt["rearGearIndex"] = 5 if idx < 9 else 7
            pt["frontGearIndex"] = None
            pt["frontGearTeeth"] = None
            pt["rearGearTeeth"] = None

        direct = server_main._build_admin_gear_usage(pts, drivetrain_config=None)
        self.assertIsNotNone(direct)
        self.assertIsNone(direct["weightedAverageRatio"])
        self.assertEqual(direct["totalShifts"], 1)
        self.assertIsNone(direct["mostUsedGear"]["ratio"])

        payload = _make_ride_payload(title="纯档位索引无齿数详情不崩500", start_dt=base_dt, track_points=pts)
        ride_id = self._upload_ride(self.USER_A, payload)

        self._login_admin()
        res_detail = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{ride_id}")
        self.assertEqual(res_detail.status_code, 200, res_detail.text)
        body = res_detail.json()
        self.assertIsNotNone(body["gearUsage"])
        self.assertIsNone(body["gearUsage"]["weightedAverageRatio"])
        self.assertEqual(body["gearUsage"]["totalShifts"], 1)

    def test_58_recompute_crop_copy_and_merge_preserve_power_source_meter(self) -> None:
        base_dt = datetime(2026, 12, 6, 9, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=20, step_seconds=5, speed_mps=8.5, power_watts=230.0)
        for pt in pts:
            pt["powerSource"] = "meter"
            pt["cadence"] = 90

        normalized = server_main._normalize_raw_track_for_recompute(pts)
        self.assertEqual(len(normalized), 20)
        self.assertTrue(all(p.get("powerSource") == "meter" for p in normalized))

        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="功率计源头保留测试", start_dt=base_dt, track_points=pts),
        )
        self._login_admin()

        # 1. Crop preserves powerSource="meter"
        res_crop = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": 2, "endIndex": 16},
        )
        self.assertEqual(res_crop.status_code, 200, res_crop.text)
        cropped_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(cropped_tracks), 15)
        self.assertTrue(all(p.get("powerSource") == "meter" for p in cropped_tracks))

        # 2. Cross-user copy preserves powerSource="meter"
        res_copy = self.client.post(
            "/api/admin/rides/copy",
            json={
                "sourceUserId": self.USER_A,
                "sourceRideId": ride_id,
                "targetUserId": self.USER_B,
                "clearHeartRate": True,
            },
        )
        self.assertEqual(res_copy.status_code, 200, res_copy.text)
        copied_id = res_copy.json()["ride"]["id"]
        copied_tracks = self.client.get(
            f"/api/rides/{copied_id}/tracks",
            headers=self._sync_headers(self.USER_B),
        ).json()
        self.assertEqual(len(copied_tracks), 15)
        self.assertTrue(all(p.get("powerSource") == "meter" for p in copied_tracks))

    def test_59_get_ride_tracks_gzip_passthrough_and_identity_fallback(self) -> None:
        base_dt = datetime(2026, 12, 6, 11, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=30, step_seconds=5, speed_mps=8.2)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="Gzip零解压直通校验", start_dt=base_dt, track_points=pts),
        )

        # 1. Accept-Encoding: gzip -> Content-Encoding: gzip, valid JSON matching on-disk gzip
        headers_gz = {**self._sync_headers(self.USER_A), "Accept-Encoding": "gzip"}
        res_gz = self.client.get(f"/api/rides/{ride_id}/tracks", headers=headers_gz)
        self.assertEqual(res_gz.status_code, 200)
        self.assertEqual(res_gz.headers.get("content-encoding"), "gzip")
        self.assertIn("application/json", res_gz.headers.get("content-type", ""))
        self.assertIn("Accept-Encoding", res_gz.headers.get("vary", ""))
        parsed_gz = res_gz.json()
        self.assertEqual(len(parsed_gz), 30)

        # Verify raw on-disk .json.gz decompresses to the exact same payload (no double-gzip)
        paths = server_main.get_user_storage_paths(self.USER_A)
        disk_bytes = server_main.track_file_path(paths, ride_id).read_bytes()
        disk_parsed = json.loads(gzip.decompress(disk_bytes).decode("utf-8"))
        self.assertEqual(parsed_gz, disk_parsed)

        # 2. Accept-Encoding: identity -> plain uncompressed JSON matching gzip output
        headers_plain = {**self._sync_headers(self.USER_A), "Accept-Encoding": "identity"}
        res_plain = self.client.get(f"/api/rides/{ride_id}/tracks", headers=headers_plain)
        self.assertEqual(res_plain.status_code, 200)
        self.assertIsNone(res_plain.headers.get("content-encoding"))
        self.assertEqual(res_plain.json(), disk_parsed)

    def test_60_storage_ready_cache_invalidates_after_db_delete_and_recreate(self) -> None:
        # 1. Warm storage cache via normal ride upload
        base_dt = datetime(2026, 12, 6, 14, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=10, step_seconds=5, speed_mps=7.5)
        self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="建表缓存校验1", start_dt=base_dt, track_points=pts),
        )
        paths = server_main.get_user_storage_paths(self.USER_A)
        cache_key = str(paths.db_path.resolve())
        self.assertIn(cache_key, server_main._storage_ready_cache)

        # 2. Delete user via API -> cache entry & backup lock must be invalidated
        res_clear = self.client.delete("/api/user/data", headers=self._sync_headers(self.USER_A))
        self.assertEqual(res_clear.status_code, 200)
        self.assertNotIn(cache_key, server_main._storage_ready_cache)
        self.assertNotIn(self.USER_A, server_main._backup_user_locks)
        self.assertFalse(paths.db_path.exists())

        # 3. Recreate user via ensure_user_storage_ready & upload again -> tables recreated cleanly
        server_main.ensure_user_storage_ready(self.USER_A)
        self.assertTrue(paths.db_path.exists())
        new_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="删库重建后写入", start_dt=base_dt, track_points=pts),
        )
        res_list = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
        self.assertEqual(res_list.status_code, 200)
        self.assertEqual([r["id"] for r in res_list.json()], [new_id])

        # 4. Even if DB file is unlinked directly on disk and replaced with an empty file, DDL re-runs
        paths.db_path.unlink()
        for wal_suffix in ("-wal", "-shm"):
            wal_file = Path(f"{paths.db_path}{wal_suffix}")
            wal_file.unlink(missing_ok=True)
        paths.db_path.touch()  # 0-byte empty file
        server_main.ensure_user_storage_ready(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            tables = {
                row[0]
                for row in conn.execute(
                    "SELECT name FROM sqlite_master WHERE type='table';"
                ).fetchall()
            }
        self.assertTrue({"rides", "user_profile", "ride_ai_reports", "deleted_rides"}.issubset(tables))

    # MARK: - Red-Team Fix Batch 2 Regression Suites (P0 / P1 / P2)

    def test_61_readonly_endpoints_never_create_storage_for_nonexistent_users(self) -> None:
        ghost_uid = "u_ghostuser999"
        ghost_paths = server_main.get_user_storage_paths(ghost_uid)
        self.assertFalse(ghost_paths.root_dir.exists())
        fake_ride_id = str(uuid.uuid4()).upper()
        headers = self._sync_headers(ghost_uid)

        # 1. GET /api/health
        res_health = self.client.get("/api/health", headers=headers)
        self.assertEqual(res_health.status_code, 200)
        self.assertEqual(res_health.json(), {"status": "ok"})
        self.assertFalse(ghost_paths.root_dir.exists())

        # 2. GET /api/rides (list + envelope)
        res_rides = self.client.get("/api/rides", headers=headers)
        self.assertEqual(res_rides.status_code, 200)
        self.assertEqual(res_rides.json(), [])
        self.assertTrue(res_rides.headers.get("X-Server-Cursor"))
        res_env = self.client.get("/api/rides?format=envelope", headers=headers)
        self.assertEqual(res_env.status_code, 200)
        self.assertEqual(res_env.json()["rides"], [])
        self.assertEqual(res_env.json()["deletedRideIds"], [])
        self.assertFalse(ghost_paths.root_dir.exists())

        # 3. GET /api/user/profile -> 404 (aligns with iOS Batch 1 .notFound)
        res_prof = self.client.get("/api/user/profile", headers=headers)
        self.assertEqual(res_prof.status_code, 404)
        self.assertFalse(ghost_paths.root_dir.exists())

        # 4. GET /api/ignored-healthkit -> empty list
        res_hk = self.client.get("/api/ignored-healthkit", headers=headers)
        self.assertEqual(res_hk.status_code, 200)
        self.assertEqual(res_hk.json(), {"uuids": []})
        self.assertFalse(ghost_paths.root_dir.exists())

        # 5. GET /api/rides/{id}/tracks & /analysis -> 404
        self.assertEqual(self.client.get(f"/api/rides/{fake_ride_id}/tracks", headers=headers).status_code, 404)
        self.assertEqual(self.client.get(f"/api/rides/{fake_ride_id}/analysis", headers=headers).status_code, 404)
        self.assertFalse(ghost_paths.root_dir.exists())

        # 6. PATCH/DELETE non-existent ride and DELETE ignored-healthkit also avoid creating empty dirs
        self.assertEqual(
            self.client.patch(f"/api/rides/{fake_ride_id}", json={"title": "ghost"}, headers=headers).status_code,
            404,
        )
        self.assertEqual(self.client.delete(f"/api/rides/{fake_ride_id}", headers=headers).status_code, 404)
        self.assertEqual(self.client.delete("/api/ignored-healthkit", headers=headers).status_code, 200)
        self.assertFalse(ghost_paths.root_dir.exists())

    def test_62_reject_nan_infinity_float_poisoning_and_sanitize_legacy_sqlite_reads(self) -> None:
        base_dt = datetime(2026, 12, 7, 8, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=6, step_seconds=5, speed_mps=7.0)
        base_payload = _make_ride_payload(title="正常骑行", start_dt=base_dt, track_points=pts)

        # 1. Raw JSON with NaN / Infinity in ride upload top-level, trackPoints, and heartRateZoneSeconds -> 422
        raw_nan_body = json.dumps(base_payload).replace(
            f'"totalDistance": {base_payload["totalDistance"]}',
            '"totalDistance": NaN',
            1,
        )
        r_nan = self.client.post(
            "/api/rides",
            content=raw_nan_body.encode("utf-8"),
            headers={**self._sync_headers(self.USER_A), "Content-Type": "application/json"},
        )
        self.assertEqual(r_nan.status_code, 422, r_nan.text)

        raw_inf_pt = json.dumps(base_payload).replace('"speed": 7.0', '"speed": Infinity', 1)
        r_inf = self.client.post(
            "/api/rides",
            content=raw_inf_pt.encode("utf-8"),
            headers={**self._sync_headers(self.USER_A), "Content-Type": "application/json"},
        )
        self.assertEqual(r_inf.status_code, 422, r_inf.text)

        zone_payload = dict(base_payload)
        zone_payload["heartRateZoneSeconds"] = {"Z2": "__INF_PLACEHOLDER__"}
        raw_zone_inf = json.dumps(zone_payload).replace('"__INF_PLACEHOLDER__"', "Infinity")
        r_zone = self.client.post(
            "/api/rides",
            content=raw_zone_inf.encode("utf-8"),
            headers={**self._sync_headers(self.USER_A), "Content-Type": "application/json"},
        )
        self.assertEqual(r_zone.status_code, 422, r_zone.text)

        # 2. normalize_hr_zone_seconds rejects Infinity and NaN cleanly
        norm_z = server_main.normalize_hr_zone_seconds(
            {"Z1": float("inf"), "Z2": float("nan"), "Z3": float("-inf"), "Z4": 120.5}
        )
        self.assertEqual(norm_z, {"Z1": 0.0, "Z2": 0.0, "Z3": 0.0, "Z4": 120.5, "Z5": 0.0})

        # 3. PUT /api/user/profile rejects NaN / Infinity -> 422
        r_prof_nan = self.client.put(
            "/api/user/profile",
            content=b'{"riderWeightKg": NaN, "bikeType": "road"}',
            headers={**self._sync_headers(self.USER_A), "Content-Type": "application/json"},
        )
        self.assertEqual(r_prof_nan.status_code, 422, r_prof_nan.text)

        # 4. Legacy SQLite row containing Inf (9e999) never triggers HTTP 500 on GET /api/rides or /api/admin/users
        ride_id = self._upload_ride(self.USER_A, base_payload)
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            conn.execute(
                "UPDATE rides SET total_distance = 9e999, average_power = 9e999, active_calories = -9e999 WHERE id = ?;",
                (ride_id,),
            )
            conn.commit()

        r_list = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_list.status_code, 200, r_list.text)
        summary = r_list.json()[0]
        self.assertEqual(summary["totalDistance"], 0.0)
        self.assertIsNone(summary["averagePower"])
        self.assertEqual(summary["activeCalories"], 0.0)

        self._login_admin()
        r_users = self.client.get("/api/admin/users")
        self.assertEqual(r_users.status_code, 200, r_users.text)
        self.assertEqual(r_users.json()["users"][0]["totalDistanceKm"], 0.0)

    def test_63_streaming_size_caps_gzip_bomb_guard_and_nonblocking_startup(self) -> None:
        # 1. Global MAX_REQUEST_BODY_BYTES cap rejects both Content-Length and chunked (no Content-Length) bodies with 413
        os.environ["MAX_REQUEST_BODY_BYTES"] = "1024"
        big_body = b"{" + b'"x":"' + (b"a" * 2048) + b'"}'
        r_cl = self.client.post(
            "/api/rides",
            content=big_body,
            headers={**self._sync_headers(self.USER_A), "Content-Type": "application/json"},
        )
        self.assertEqual(r_cl.status_code, 413, r_cl.text)

        def _chunked_gen():
            for _ in range(16):
                yield b"a" * 256

        r_chunked = self.client.post(
            "/api/rides",
            content=_chunked_gen(),
            headers={**self._sync_headers(self.USER_A), "Content-Type": "application/json"},
        )
        self.assertEqual(r_chunked.status_code, 413, r_chunked.text)
        os.environ.pop("MAX_REQUEST_BODY_BYTES", None)

        # 2. MAX_TRACK_DECOMPRESSED_BYTES blocks gzip bombs cleanly with 413
        base_dt = datetime(2026, 12, 7, 9, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=40, step_seconds=2, speed_mps=7.0)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="Gzip炸弹防线测试", start_dt=base_dt, track_points=pts),
        )
        os.environ["MAX_TRACK_DECOMPRESSED_BYTES"] = "512"
        r_bomb = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers={**self._sync_headers(self.USER_A), "Accept-Encoding": "identity"},
        )
        self.assertEqual(r_bomb.status_code, 413, r_bomb.text)
        os.environ.pop("MAX_TRACK_DECOMPRESSED_BYTES", None)

        # 3. admin_import_gpx enforces streaming cap BEFORE request.form() on chunked multipart without Content-Length
        self._login_admin()
        orig_gpx_limit = server_main.MAX_GPX_UPLOAD_BYTES
        try:
            server_main.MAX_GPX_UPLOAD_BYTES = 1024
            boundary = "----VeloProBoundaryTest"

            def _multipart_stream():
                yield f"--{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"huge.gpx\"\r\nContent-Type: application/gpx+xml\r\n\r\n".encode()
                for _ in range(12):
                    yield b"X" * (64 * 1024)
                yield f"\r\n--{boundary}--\r\n".encode()

            with mock.patch.object(
                server_main.Request,
                "form",
                side_effect=AssertionError("request.form() must NOT be called before streaming size cap!"),
            ):
                r_gpx = self.client.post(
                    f"/api/admin/users/{self.USER_A}/import-gpx",
                    content=_multipart_stream(),
                    headers={"Content-Type": f"multipart/form-data; boundary={boundary}"},
                )
            self.assertEqual(r_gpx.status_code, 413, r_gpx.text)
        finally:
            server_main.MAX_GPX_UPLOAD_BYTES = orig_gpx_limit

        # 4. Startup lifespan yields immediately without waiting for slow per-user backup maintenance
        entered_backup = threading.Event()
        release_backup = threading.Event()

        def _slow_maintain(_uid: str) -> None:
            entered_backup.set()
            release_backup.wait(timeout=3.0)

        async def _check_nonblocking_lifespan() -> float:
            isolated_sched = server_main.RideAnalysisScheduler()
            with (
                mock.patch.object(server_main, "_analysis_scheduler", isolated_sched),
                mock.patch.object(server_main, "_maintain_single_user_sync", side_effect=_slow_maintain),
            ):
                t0 = time.monotonic()
                async with server_main.lifespan(server_main.app):
                    elapsed = time.monotonic() - t0
                    await asyncio.sleep(0.05)
                    release_backup.set()
                return elapsed

        try:
            startup_elapsed = asyncio.run(_check_nonblocking_lifespan())
            self.assertLess(startup_elapsed, 1.0, "Lifespan must not block on startup backups")
            self.assertTrue(entered_backup.is_set(), "Background maintenance task should run after yield")
        finally:
            release_backup.set()

    def test_64_profile_strict_lww_rejects_older_updated_at(self) -> None:
        t_newer = "2026-12-10T10:00:00Z"
        t_older = "2026-12-09T10:00:00Z"
        t_newest = "2026-12-11T10:00:00Z"

        # 1. Store newer profile
        r1 = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 192,
                "restHr": 51,
                "bikeType": "gravel",
                "riderWeightKg": 74.5,
                "bikeWeightKg": 9.8,
                "updatedAt": t_newer,
            },
        )
        self.assertEqual(r1.status_code, 200, r1.text)
        self.assertEqual(r1.json()["updatedAt"], t_newer)

        # 2. Stale client sends older updatedAt with different values -> MUST NOT overwrite or bump updatedAt
        r_stale = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 180,
                "restHr": 64,
                "bikeType": "mountain",
                "riderWeightKg": 95.0,
                "bikeWeightKg": 14.0,
                "updatedAt": t_older,
            },
        )
        self.assertEqual(r_stale.status_code, 200, r_stale.text)
        stale_body = r_stale.json()
        self.assertEqual(stale_body["maxHr"], 192)
        self.assertEqual(stale_body["restHr"], 51)
        self.assertEqual(stale_body["bikeType"], "gravel")
        self.assertAlmostEqual(stale_body["riderWeightKg"], 74.5)
        self.assertAlmostEqual(stale_body["bikeWeightKg"], 9.8)
        self.assertEqual(stale_body["updatedAt"], t_newer)

        # 3. Newer updatedAt overwrites cleanly
        r_new = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={
                "maxHr": 194,
                "restHr": 49,
                "bikeType": "road",
                "riderWeightKg": 72.0,
                "bikeWeightKg": 7.8,
                "updatedAt": t_newest,
            },
        )
        self.assertEqual(r_new.status_code, 200, r_new.text)
        self.assertEqual(r_new.json()["bikeType"], "road")
        self.assertEqual(r_new.json()["updatedAt"], t_newest)

    def test_65_import_algorithm_version_roundtrip_and_preserved_across_admin_ops(self) -> None:
        base_dt = datetime(2026, 12, 8, 7, 0, 0, tzinfo=timezone.utc)
        pts1 = _make_track_points(start_dt=base_dt, count=15, step_seconds=5, speed_mps=7.5)
        payload1 = _make_ride_payload(title="健康导入骑行1", start_dt=base_dt, track_points=pts1)
        payload1["importAlgorithmVersion"] = 3
        ride_id_1 = self._upload_ride(self.USER_A, payload1)

        # 1. GET /api/rides returns importAlgorithmVersion=3
        rides = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(rides[0]["importAlgorithmVersion"], 3)

        # 2. Legacy upsert omitting importAlgorithmVersion preserves stored 3 via COALESCE
        payload1_legacy = dict(payload1)
        payload1_legacy.pop("importAlgorithmVersion")
        payload1_legacy["title"] = "健康导入骑行1-更新"
        self._upload_ride(self.USER_A, payload1_legacy)
        rides_after = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(rides_after[0]["importAlgorithmVersion"], 3)

        # 3. Preserved across admin copy, crop, and merge
        self._login_admin()
        r_copy = self.client.post(
            "/api/admin/rides/copy",
            json={
                "sourceUserId": self.USER_A,
                "sourceRideId": ride_id_1,
                "targetUserId": self.USER_B,
                "clearHeartRate": True,
            },
        )
        self.assertEqual(r_copy.status_code, 200, r_copy.text)
        self.assertEqual(r_copy.json()["ride"]["importAlgorithmVersion"], 3)

        r_crop = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id_1}/crop",
            json={"startIndex": 2, "endIndex": 12},
        )
        self.assertEqual(r_crop.status_code, 200, r_crop.text)
        self.assertEqual(r_crop.json()["ride"]["importAlgorithmVersion"], 3)

        pts2 = _make_track_points(start_dt=base_dt + timedelta(hours=1), count=10, step_seconds=5, speed_mps=7.5)
        payload2 = _make_ride_payload(title="健康导入骑行2", start_dt=base_dt + timedelta(hours=1), track_points=pts2)
        payload2["importAlgorithmVersion"] = 2
        ride_id_2 = self._upload_ride(self.USER_A, payload2)

        r_merge = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={"rideIds": [ride_id_1, ride_id_2], "deleteOriginals": False},
        )
        self.assertEqual(r_merge.status_code, 200, r_merge.text)
        self.assertEqual(r_merge.json()["ride"]["importAlgorithmVersion"], 3)

    def test_66_transactional_sync_cursor_and_bounded_deleted_ride_ids_envelope(self) -> None:
        base_dt = datetime(2026, 12, 9, 6, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=8, step_seconds=5, speed_mps=7.0)

        # 1. Verify synced_at is assigned INSIDE BEGIN IMMEDIATE AFTER gzip temp staging completes
        orig_stage_gz = server_main.stage_tracks_gzip_temp
        post_gzip_iso_holder: list[str] = []

        def _slow_stage_gz(paths, ride_id, points):
            tmp_path = orig_stage_gz(paths, ride_id, points)
            time.sleep(1.1)
            post_gzip_iso_holder.append(server_main.utc_now_iso())
            return tmp_path

        with mock.patch.object(server_main, "stage_tracks_gzip_temp", side_effect=_slow_stage_gz):
            r_up = self.client.post(
                "/api/rides",
                json=_make_ride_payload(title="事务游标验证", start_dt=base_dt, track_points=pts),
                headers=self._sync_headers(self.USER_A),
            )
        self.assertEqual(r_up.status_code, 200, r_up.text)
        self.assertGreaterEqual(r_up.json()["syncedAt"], post_gzip_iso_holder[0])

        # 2. Seed 260 deleted_rides tombstones -> header capped <= 4096 bytes AND JSON envelope delivers all 260 IDs
        paths = server_main.ensure_user_storage_ready(self.USER_A)
        since_cursor = "2026-12-09T00:00:00Z"
        deleted_at = "2026-12-09T12:00:00Z"
        expected_deleted = [str(uuid.uuid4()).upper() for _ in range(260)]
        with server_main._write_transaction(paths) as conn:
            for rid in expected_deleted:
                server_main._record_deleted_ride_tombstone(conn, rid, deleted_at)

        r_inc = self.client.get(
            f"/api/rides?since={since_cursor}",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_inc.status_code, 200, r_inc.text)
        hdr_val = r_inc.headers.get("X-Deleted-Ride-Ids", "")
        self.assertLessEqual(len(hdr_val.encode("ascii")), server_main.MAX_DELETED_RIDE_IDS_HEADER_BYTES)
        self.assertEqual(r_inc.headers.get("X-Deleted-Ride-Ids-Truncated"), "true")
        # Ensure header never slices a UUID mid-string
        for tok in hdr_val.split(","):
            uuid.UUID(tok)

        body = r_inc.json()
        self.assertIsInstance(body, dict)
        self.assertEqual(body["serverCursor"], r_inc.headers["X-Server-Cursor"])
        self.assertEqual(set(body["deletedRideIds"]), set(expected_deleted))
        self.assertEqual(len(body["deletedRideIds"]), 260)

    def test_67_analysis_scheduler_disconnect_shield_force_coalesce_and_stale_updated_at_guard(self) -> None:
        base_dt = datetime(2026, 12, 10, 7, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=30, step_seconds=5, speed_mps=8.0, hr_base=145)
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(title="并发AI防重计费测试", start_dt=base_dt, track_points=pts),
        )
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            orig_updated_at = str(
                conn.execute("SELECT updated_at FROM rides WHERE id = ?;", (ride_id,)).fetchone()["updated_at"]
            )

        os.environ["LLM_API_KEY"] = "test-llm-key-scheduler"

        async def _run_concurrency_scenario() -> tuple[int, bool]:
            llm_calls = 0
            llm_started = asyncio.Event()
            llm_release = asyncio.Event()

            async def _fake_llm(_features: dict[str, Any]) -> tuple[dict[str, Any], str]:
                nonlocal llm_calls
                llm_calls += 1
                llm_started.set()
                await llm_release.wait()
                return (
                    {
                        "tag": "稳态有氧",
                        "summary": "整体配速稳定，心率维持在有氧区间，体能分配比较均匀，后半程没有明显掉速。",
                        "insights": [
                            {
                                "category": "配速",
                                "headline": "配速控制稳定",
                                "metric": "28.8 km/h",
                                "metricLabel": "均速",
                                "detail": "巡航速度波动小。",
                                "tone": "green",
                            },
                            {
                                "category": "心率",
                                "headline": "心率处于有氧稳态",
                                "metric": "148 bpm",
                                "metricLabel": "均心率",
                                "detail": "心率响应平稳。",
                                "tone": "blue",
                            },
                            {
                                "category": "功率",
                                "headline": "踩踏输出均匀",
                                "metric": "185 W",
                                "metricLabel": "均功率",
                                "detail": "输出平稳无大幅衰减。",
                                "tone": "neutral",
                            },
                        ],
                        "highlights": ["配速控制：稳定", "心率响应：稳态", "踩踏输出：均匀"],
                        "nextRideTarget": {
                            "title": "下次目标",
                            "target": "保持当前巡航配速并拉长 10 分钟。",
                            "tone": "blue",
                        },
                        "advice": "下次可保持同等节奏延长稳态巡航时间。",
                    },
                    "mock-glm-flash",
                )

            sched = server_main.RideAnalysisScheduler()
            loop = asyncio.get_running_loop()
            await sched.start(loop)
            try:
                with mock.patch.object(server_main, "generate_ride_analysis_with_llm", side_effect=_fake_llm):
                    # Caller 1 starts force=True generation and disconnects mid-flight
                    caller1 = asyncio.create_task(
                        sched.request_foreground(
                            user_id=self.USER_A,
                            ride_id=ride_id,
                            force=True,
                            max_hr=None,
                            rest_hr=None,
                            bike_type=None,
                        )
                    )
                    await asyncio.wait_for(llm_started.wait(), timeout=2.0)
                    caller1.cancel()
                    with self.assertRaises(asyncio.CancelledError):
                        await caller1

                    # _inflight entry MUST still exist after caller1 disconnects
                    self.assertIn((self.USER_A, ride_id), sched._inflight)

                    # Caller 2 (retry) AND Caller 3 (concurrent force=True) must coalesce onto the single LLM task
                    caller2 = asyncio.create_task(
                        sched.request_foreground(
                            user_id=self.USER_A,
                            ride_id=ride_id,
                            force=False,
                            max_hr=None,
                            rest_hr=None,
                            bike_type=None,
                        )
                    )
                    caller3 = asyncio.create_task(
                        sched.request_foreground(
                            user_id=self.USER_A,
                            ride_id=ride_id,
                            force=True,
                            max_hr=None,
                            rest_hr=None,
                            bike_type=None,
                        )
                    )
                    await asyncio.sleep(0.05)
                    llm_release.set()
                    res2, res3 = await asyncio.gather(caller2, caller3)
                    self.assertEqual(res2.model, "mock-glm-flash")
                    self.assertEqual(res3.model, "mock-glm-flash")

                    # Wait briefly for done_callback cleanup
                    await asyncio.sleep(0.02)
                    self.assertNotIn((self.USER_A, ride_id), sched._inflight)
            finally:
                await sched.stop()

            # Optimistic concurrency lock: simulate ride updated_at advancing (e.g. cropped) before stale persist
            new_updated_at = server_main._bump_updated_at_iso(orig_updated_at)
            with server_main._write_transaction(paths) as conn:
                conn.execute("UPDATE rides SET updated_at = ? WHERE id = ?;", (new_updated_at, ride_id))
                conn.execute("DELETE FROM ride_ai_reports WHERE ride_id = ?;", (ride_id,))

            stale_persisted = server_main.RideAnalysisScheduler._persist_analysis_report_sync(
                paths=paths,
                ride_id=ride_id,
                ride_updated_at=orig_updated_at,
                used_model="stale-model",
                report_json_str="{}",
                generated_at=server_main.utc_now_iso(),
                expected_fingerprint="fp",
            )
            return llm_calls, stale_persisted

        llm_calls, stale_persisted = asyncio.run(_run_concurrency_scenario())
        self.assertEqual(llm_calls, 1)
        self.assertFalse(stale_persisted)
        with server_main.get_user_db(paths) as conn:
            self.assertIsNone(
                conn.execute("SELECT 1 FROM ride_ai_reports WHERE ride_id = ?;", (ride_id,)).fetchone()
            )

    def test_68_admin_csrf_secure_cookie_logout_revocation_and_trusted_proxy_ip(self) -> None:
        # 1. Login without X-Requested-With header is rejected with 403
        r_no_csrf_login = self.client.post(
            "/api/admin/login",
            json={"password": self.ADMIN_PW},
            headers={server_main.ADMIN_CSRF_HEADER_NAME: ""},
        )
        self.assertEqual(r_no_csrf_login.status_code, 403)

        # 2. Mismatched Origin / Referer on state-changing admin request is rejected with 403
        r_bad_origin = self.client.post(
            "/api/admin/login",
            json={"password": self.ADMIN_PW},
            headers={"Origin": "https://evil.example"},
        )
        self.assertEqual(r_bad_origin.status_code, 403)

        # 3. ADMIN_SECURE_COOKIE=1 sets Secure + SameSite=Strict cookie
        os.environ["ADMIN_SECURE_COOKIE"] = "1"
        r_sec_login = self.client.post(
            "/api/admin/login",
            json={"password": self.ADMIN_PW},
            headers={"Origin": "http://testserver"},
        )
        self.assertEqual(r_sec_login.status_code, 200, r_sec_login.text)
        sc = r_sec_login.headers.get("set-cookie", "").lower()
        self.assertIn("samesite=strict", sc)
        self.assertIn("secure", sc)
        os.environ.pop("ADMIN_SECURE_COOKIE", None)

        # 4. Authenticated mutation without CSRF header returns 403
        base_dt = datetime(2026, 12, 11, 7, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=8, step_seconds=5, speed_mps=7.0)
        self._upload_ride(self.USER_A, _make_ride_payload(title="CSRF校验骑行", start_dt=base_dt, track_points=pts))

        r_login = self.client.post("/api/admin/login", json={"password": self.ADMIN_PW})
        self.assertEqual(r_login.status_code, 200)
        active_token = r_login.cookies.get(server_main.ADMIN_SESSION_COOKIE_NAME)
        self.assertTrue(active_token)

        r_patch_no_csrf = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"alias": "hacked"},
            headers={server_main.ADMIN_CSRF_HEADER_NAME: ""},
        )
        self.assertEqual(r_patch_no_csrf.status_code, 403)

        r_patch_bad_ref = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"alias": "hacked"},
            headers={"Referer": "https://attacker.example/csrf.html"},
        )
        self.assertEqual(r_patch_bad_ref.status_code, 403)

        # 5. Logout revokes cookie immediately: replaying saved cookie returns 401
        r_logout = self.client.post("/api/admin/logout")
        self.assertEqual(r_logout.status_code, 200)
        r_replay = self.client.get(
            "/api/admin/users",
            headers={"Cookie": f"{server_main.ADMIN_SESSION_COOKIE_NAME}={active_token}"},
        )
        self.assertEqual(r_replay.status_code, 401)

        # 6. TRUSTED_PROXY_IPS isolates per-client rate-limit buckets and blocks untrusted XFF spoofing
        server_main._admin_login_failures.clear()
        os.environ.pop("TRUSTED_PROXY_IPS", None)
        # Without TRUSTED_PROXY_IPS, X-Forwarded-For is ignored (all requests share peer "testclient")
        for idx in range(server_main.ADMIN_LOGIN_MAX_FAILURES):
            r_f = self.client.post(
                "/api/admin/login",
                json={"password": "wrong"},
                headers={"X-Forwarded-For": f"203.0.113.{idx + 1}"},
            )
            self.assertEqual(r_f.status_code, 401)
        r_blocked = self.client.post(
            "/api/admin/login",
            json={"password": self.ADMIN_PW},
            headers={"X-Forwarded-For": "198.51.100.77"},
        )
        self.assertEqual(r_blocked.status_code, 429)

        # With TRUSTED_PROXY_IPS=testclient, distinct clients get isolated buckets & rightmost untrusted hop wins
        server_main._admin_login_failures.clear()
        os.environ["TRUSTED_PROXY_IPS"] = "testclient"
        for _ in range(server_main.ADMIN_LOGIN_MAX_FAILURES):
            r_a = self.client.post(
                "/api/admin/login",
                json={"password": "wrong"},
                headers={"X-Forwarded-For": "1.1.1.1, 203.0.113.10"},
            )
            self.assertEqual(r_a.status_code, 401)
        # Client 203.0.113.10 is blocked even if attacker changes spoofed leftmost IP
        r_a_blocked = self.client.post(
            "/api/admin/login",
            json={"password": self.ADMIN_PW},
            headers={"X-Forwarded-For": "9.9.9.9, 203.0.113.10"},
        )
        self.assertEqual(r_a_blocked.status_code, 429)
        # Separate client 203.0.113.20 behind same proxy is NOT blocked
        r_b_ok = self.client.post(
            "/api/admin/login",
            json={"password": self.ADMIN_PW},
            headers={"X-Forwarded-For": "203.0.113.20"},
        )
        self.assertEqual(r_b_ok.status_code, 200, r_b_ok.text)

    def test_69_offline_recompute_skips_10_to_60s_pause_gaps_for_power_calories_and_np(self) -> None:
        base_dt = datetime(2026, 12, 12, 8, 0, 0, tzinfo=timezone.utc)

        def _build_ride_points(*, pause_seconds: int) -> list[dict[str, Any]]:
            raw: list[dict[str, Any]] = []
            t = base_dt
            dist = 0.0
            # First moving segment: 45s @ 8 m/s, 220 W
            for i in range(45):
                raw.append(
                    {
                        "timestamp": server_main.format_iso8601_utc(t),
                        "latitude": 31.23 + dist * 1e-5,
                        "longitude": 121.47,
                        "altitude": 10.0,
                        "horizontalAccuracy": 5.0,
                        "speed": 8.0,
                        "estimatedPower": 220.0,
                        "grade": 0.0,
                        "distanceFromStart": dist,
                    }
                )
                t += timedelta(seconds=1)
                dist += 8.0
            # Optional red-light pause gap (15-55s with 0m movement -> seg_speed = 0 < 0.7 m/s)
            if pause_seconds > 0:
                t += timedelta(seconds=pause_seconds)
            # Second moving segment: 45s @ 8 m/s, 220 W
            for i in range(45):
                raw.append(
                    {
                        "timestamp": server_main.format_iso8601_utc(t),
                        "latitude": 31.23 + dist * 1e-5,
                        "longitude": 121.47,
                        "altitude": 10.0,
                        "horizontalAccuracy": 5.0,
                        "speed": 8.0,
                        "estimatedPower": 220.0,
                        "grade": 0.0,
                        "distanceFromStart": dist,
                    }
                )
                t += timedelta(seconds=1)
                dist += 8.0
            return server_main._normalize_raw_track_for_recompute(raw)

        pts_no_pause = _build_ride_points(pause_seconds=0)
        pts_45s_pause = _build_ride_points(pause_seconds=45)

        m_clean = server_main._recompute_ride_metrics(pts_no_pause)
        m_paused = server_main._recompute_ride_metrics(pts_45s_pause)

        # Red-light 45s pause must NOT inflate moving_time, mechanical work/calories, average power, or NP
        self.assertAlmostEqual(m_paused["moving_time"], m_clean["moving_time"], delta=2.0)
        self.assertAlmostEqual(m_paused["active_calories"], m_clean["active_calories"], delta=0.5)
        self.assertAlmostEqual(m_paused["average_power"], m_clean["average_power"], delta=1.0)
        self.assertAlmostEqual(m_paused["normalized_power_watts"], m_clean["normalized_power_watts"], delta=1.0)

        # Genuine moving tunnel gap (25s with 150m movement -> seg_speed = 6.0 m/s >= 0.7) IS still integrated
        tunnel_pts = [
            {"ts": base_dt, "distance": 0.0, "speed": 6.0, "cadence": 85},
            {"ts": base_dt + timedelta(seconds=25), "distance": 150.0, "speed": 6.0, "cadence": 85},
        ]
        work_j, dur_s = server_main._compute_mechanical_work(tunnel_pts, [200.0, 200.0])
        self.assertAlmostEqual(work_j, 5000.0, delta=1.0)
        self.assertAlmostEqual(dur_s, 25.0, delta=0.1)

    def test_70_atomic_track_file_coordination_and_zero_point_hk_protection(self) -> None:
        base_dt = datetime(2026, 12, 13, 7, 0, 0, tzinfo=timezone.utc)
        hk_uuid = str(uuid.uuid4()).upper()
        pts = _make_track_points(start_dt=base_dt, count=18, step_seconds=5, speed_mps=8.0, hr_base=142)
        payload1 = _make_ride_payload(
            title="原版完整轨迹",
            start_dt=base_dt,
            track_points=pts,
            hk_uuid=hk_uuid,
        )
        payload1["updatedAt"] = _iso(base_dt + timedelta(minutes=10))
        canonical_id = self._upload_ride(self.USER_A, payload1)
        paths = server_main.get_user_storage_paths(self.USER_A)

        # Incoming 0-point HealthKit dedup collision with different ride ID and newer updatedAt
        # MUST NOT overwrite canonical non-empty .json.gz or leave temp files behind.
        payload_empty_collision = _make_ride_payload(
            title="健康重复空壳上传",
            start_dt=base_dt,
            track_points=[],
            hk_uuid=hk_uuid,
        )
        payload_empty_collision["updatedAt"] = _iso(base_dt + timedelta(minutes=20))
        r_dup = self.client.post(
            "/api/rides",
            json=payload_empty_collision,
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_dup.status_code, 200, r_dup.text)
        self.assertEqual(r_dup.json()["serverId"], canonical_id)

        r_tracks = self.client.get(
            f"/api/rides/{canonical_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_tracks.status_code, 200, r_tracks.text)
        self.assertEqual(len(r_tracks.json()), 18)
        self.assertEqual(list(paths.tracks_dir.glob("*.tmp")), [])

        # Delete removes both DB row and track file atomically
        r_del = self.client.delete(
            f"/api/rides/{canonical_id}",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_del.status_code, 200, r_del.text)
        self.assertFalse(server_main.track_file_path(paths, canonical_id).exists())

    def test_71_strict_lww_tombstone_and_ignored_healthkit_guards(self) -> None:
        base_dt = datetime(2026, 12, 13, 8, 0, 0, tzinfo=timezone.utc)
        pts_new = _make_track_points(start_dt=base_dt, count=12, step_seconds=5, speed_mps=8.5)
        pts_old = _make_track_points(start_dt=base_dt, count=4, step_seconds=5, speed_mps=5.0)
        ride_id = str(uuid.uuid4()).upper()

        p_new = _make_ride_payload(ride_id=ride_id, title="新版骑行", start_dt=base_dt, track_points=pts_new)
        p_new["updatedAt"] = "2026-12-13T10:00:00Z"
        r1 = self.client.post("/api/rides", json=p_new, headers=self._sync_headers(self.USER_A))
        self.assertEqual(r1.status_code, 200, r1.text)

        # 1. Stale upsert (older updatedAt) MUST NOT overwrite DB or .json.gz
        p_stale = _make_ride_payload(ride_id=ride_id, title="陈旧覆盖", start_dt=base_dt, track_points=pts_old)
        p_stale["updatedAt"] = "2026-12-13T09:00:00Z"
        r_stale = self.client.post("/api/rides", json=p_stale, headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_stale.status_code, 200, r_stale.text)
        self.assertEqual(r_stale.json()["serverId"], ride_id)

        rides_after = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(rides_after[0]["title"], "新版骑行")
        self.assertEqual(rides_after[0]["trackPointCount"], 12)
        self.assertEqual(rides_after[0]["updatedAt"], "2026-12-13T10:00:00Z")

        # 2. Stale PATCH MUST NOT overwrite title or decrease updatedAt
        r_stale_patch = self.client.patch(
            f"/api/rides/{ride_id}",
            json={"title": "陈旧标题", "updatedAt": "2026-12-13T09:30:00Z"},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_stale_patch.status_code, 200, r_stale_patch.text)
        self.assertEqual(r_stale_patch.json()["title"], "新版骑行")
        self.assertEqual(r_stale_patch.json()["updatedAt"], "2026-12-13T10:00:00Z")

        # Newer PATCH succeeds
        r_new_patch = self.client.patch(
            f"/api/rides/{ride_id}",
            json={"title": "更新后标题", "updatedAt": "2026-12-13T10:05:00Z"},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_new_patch.status_code, 200, r_new_patch.text)
        self.assertEqual(r_new_patch.json()["title"], "更新后标题")

        # 3. Delete records tombstone; stale re-upload (updatedAt <= deleted_at) MUST NOT resurrect or remove tombstone
        r_del = self.client.delete(f"/api/rides/{ride_id}", headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_del.status_code, 200)
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            tomb_row = conn.execute("SELECT deleted_at FROM deleted_rides WHERE ride_id = ?;", (ride_id,)).fetchone()
            self.assertIsNotNone(tomb_row)
            tomb_ts = str(tomb_row["deleted_at"])

        p_resurrect = _make_ride_payload(ride_id=ride_id, title="试图复活", start_dt=base_dt, track_points=pts_new)
        p_resurrect["updatedAt"] = tomb_ts
        r_res = self.client.post("/api/rides", json=p_resurrect, headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_res.status_code, 200, r_res.text)
        self.assertEqual(self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json(), [])
        self.assertFalse(server_main.track_file_path(paths, ride_id).exists())
        with server_main.get_user_db(paths) as conn:
            self.assertIsNotNone(conn.execute("SELECT 1 FROM deleted_rides WHERE ride_id = ?;", (ride_id,)).fetchone())

        # 4. Ignored HealthKit UUID blocks resurrection of a new upload until explicitly cleared
        hk_uuid = str(uuid.uuid4()).upper()
        r_ign = self.client.post(
            "/api/ignored-healthkit",
            json={"uuids": [hk_uuid]},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_ign.status_code, 200)
        hk_ride_id = str(uuid.uuid4()).upper()
        p_hk = _make_ride_payload(ride_id=hk_ride_id, title="已忽略健康骑行", start_dt=base_dt, track_points=pts_new, hk_uuid=hk_uuid)
        p_hk["updatedAt"] = "2099-01-01T00:00:00Z"
        r_hk_blocked = self.client.post("/api/rides", json=p_hk, headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_hk_blocked.status_code, 200, r_hk_blocked.text)
        self.assertEqual(self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json(), [])
        self.assertFalse(server_main.track_file_path(paths, hk_ride_id).exists())

        # After clearing ignored-healthkit, explicit re-import upload succeeds
        self.assertEqual(self.client.delete("/api/ignored-healthkit", headers=self._sync_headers(self.USER_A)).status_code, 200)
        r_hk_ok = self.client.post("/api/rides", json=p_hk, headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_hk_ok.status_code, 200, r_hk_ok.text)
        self.assertEqual(len(self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()), 1)

    def test_72_committed_snapshot_server_cursor_never_outruns_uncommitted_writer(self) -> None:
        base_dt = datetime(2026, 12, 13, 9, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=6, step_seconds=5, speed_mps=7.5)

        # Empty user returns epoch cursor (never future wall-clock)
        r_empty = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_empty.status_code, 200)
        self.assertEqual(r_empty.headers["X-Server-Cursor"], "1970-01-01T00:00:00Z")

        # Seed ride 1 with deterministic committed synced_at T1
        ride1_id = self._upload_ride(self.USER_A, _make_ride_payload(title="已提交1", start_dt=base_dt, track_points=pts))
        paths = server_main.get_user_storage_paths(self.USER_A)
        t1 = "2026-12-13T09:05:00Z"
        t2 = "2026-12-13T09:06:00Z"
        with server_main._write_transaction(paths) as conn:
            conn.execute("UPDATE rides SET synced_at = ? WHERE id = ?;", (t1, ride1_id))

        # Open an uncommitted BEGIN IMMEDIATE writer inserting ride 2 with synced_at = T2
        ride2_id = str(uuid.uuid4()).upper()
        writer_conn = sqlite3.connect(paths.db_path, check_same_thread=False, isolation_level=None)
        server_main.configure_sqlite_connection(writer_conn)
        writer_conn.execute("BEGIN IMMEDIATE;")
        try:
            server_main._insert_ride_row(
                writer_conn,
                {
                    "id": ride2_id,
                    "title": "未提交2",
                    "start_date": _iso(base_dt + timedelta(hours=1)),
                    "end_date": _iso(base_dt + timedelta(hours=1, minutes=10)),
                    "total_distance": 3000.0,
                    "moving_time": 400.0,
                    "elapsed_time": 420.0,
                    "total_elevation_gain": 20.0,
                    "total_elevation_loss": 15.0,
                    "average_moving_speed": 7.5,
                    "max_speed": 10.0,
                    "average_heart_rate": None,
                    "max_heart_rate": None,
                    "average_power": 180.0,
                    "max_power": 240.0,
                    "normalized_power_watts": 185.0,
                    "active_calories": 80.0,
                    "heart_rate_zone_seconds": "{}",
                    "average_cadence": None,
                    "max_cadence": None,
                    "track_point_count": 0,
                    "healthkit_workout_uuid": None,
                    "location_name": None,
                    "import_algorithm_version": None,
                    "updated_at": t2,
                    "synced_at": t2,
                },
            )
            # Reader under WAL sees only T1, so X-Server-Cursor MUST be T1 (NOT wall-clock > T2!)
            r_mid = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A))
            self.assertEqual(r_mid.status_code, 200, r_mid.text)
            cursor_mid = r_mid.headers["X-Server-Cursor"]
            self.assertEqual(cursor_mid, t1)
            self.assertEqual([item["id"] for item in r_mid.json()], [ride1_id])
            writer_conn.execute("COMMIT;")
        finally:
            if writer_conn.in_transaction:
                writer_conn.execute("ROLLBACK;")
            writer_conn.close()

        # Next incremental pull using cursor_mid MUST receive ride2 (committed at T2 >= T1)
        r_inc = self.client.get(f"/api/rides?since={cursor_mid}", headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_inc.status_code, 200, r_inc.text)
        returned_ids = {item["id"] for item in r_inc.json()}
        self.assertIn(ride2_id, returned_ids)
        self.assertEqual(r_inc.headers["X-Server-Cursor"], t2)

        # Incremental pull with newer since never regresses cursor
        future_since = "2026-12-14T00:00:00Z"
        r_future = self.client.get(f"/api/rides?since={future_since}", headers=self._sync_headers(self.USER_A))
        self.assertEqual(r_future.status_code, 200)
        self.assertEqual(r_future.headers["X-Server-Cursor"], future_since)

    def test_73_serialized_profile_and_user_meta_rmw_transactions(self) -> None:
        import concurrent.futures

        # Ensure user exists
        self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"maxHr": 188, "restHr": 55, "bikeType": "road", "updatedAt": "2026-12-13T10:00:00Z"},
        )
        self._login_admin()

        # Concurrent meta updates (alias vs tagColor) MUST preserve both fields without TOCTOU clobber
        def _set_alias() -> dict[str, str]:
            return server_main.upsert_user_meta(self.USER_A, alias="并发骑手")

        def _set_color() -> dict[str, str]:
            return server_main.upsert_user_meta(self.USER_A, tag_color="#007AFF")

        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            f1 = pool.submit(_set_alias)
            f2 = pool.submit(_set_color)
            f1.result()
            f2.result()

        meta = server_main.get_user_meta(self.USER_A)
        self.assertEqual(meta["alias"], "并发骑手")
        self.assertEqual(meta["tagColor"], "#007AFF")

        # Concurrent profile writes (stale iOS PUT vs newer admin PATCH) never rewind updated_at
        r_admin = self.client.patch(
            f"/api/admin/users/{self.USER_A}",
            json={"maxHr": 195, "bikeType": "gravel"},
        )
        self.assertEqual(r_admin.status_code, 200, r_admin.text)
        admin_updated_at = r_admin.json()["userProfile"]["updatedAt"]

        r_stale_put = self.client.put(
            "/api/user/profile",
            headers=self._sync_headers(self.USER_A),
            json={"maxHr": 180, "bikeType": "road", "updatedAt": "2026-12-13T09:00:00Z"},
        )
        self.assertEqual(r_stale_put.status_code, 200, r_stale_put.text)
        self.assertEqual(r_stale_put.json()["maxHr"], 195)
        self.assertEqual(r_stale_put.json()["bikeType"], "gravel")
        self.assertEqual(r_stale_put.json()["updatedAt"], admin_updated_at)

    def test_74_offline_recompute_hr_despike_pause_exclusion_45s_cap_and_power_writeback(self) -> None:
        base_dt = datetime(2026, 12, 13, 10, 0, 0, tzinfo=timezone.utc)
        # Build points with:
        # - moving segment 1 (0..25s @ 5s steps, HR=145, with isolated optical spike 215 at t=10s)
        # - stationary pause gap (30s with 0m movement, HR=110)
        # - moving segment 2 (55..75s @ 5s steps, HR=148)
        # - >45s moving gap (60s gap -> exceeds 45s offline HR cap)
        # - moving segment 3 (135..150s @ 5s steps, HR=150)
        raw_pts: list[dict[str, Any]] = []
        dist = 0.0

        def _add_pt(offset_s: int, speed_mps: float, hr: int, delta_d: float) -> None:
            nonlocal dist
            dist += delta_d
            raw_pts.append(
                {
                    "timestamp": _iso(base_dt + timedelta(seconds=offset_s)),
                    "latitude": 31.23 + dist * 1e-5,
                    "longitude": 121.47,
                    "altitude": 10.0,
                    "horizontalAccuracy": 5.0,
                    "speed": speed_mps,
                    "heartRate": hr,
                    "estimatedPower": 0.0,
                    "grade": 0.0,
                    "distanceFromStart": dist,
                }
            )

        _add_pt(0, 8.0, 145, 0.0)
        _add_pt(5, 8.0, 145, 40.0)
        _add_pt(10, 8.0, 215, 40.0)  # isolated optical spike (+70 bpm)
        _add_pt(15, 8.0, 145, 40.0)
        _add_pt(20, 8.0, 145, 40.0)
        _add_pt(25, 0.0, 110, 0.0)  # enter pause
        _add_pt(55, 0.0, 110, 0.0)  # 30s stationary pause gap -> must be excluded from HR zones
        _add_pt(60, 8.0, 148, 40.0)
        _add_pt(65, 8.0, 148, 40.0)
        _add_pt(70, 8.0, 148, 40.0)
        _add_pt(130, 8.0, 150, 480.0)  # 60s gap > 45s cap -> must NOT accumulate 60s
        _add_pt(135, 8.0, 150, 40.0)
        _add_pt(140, 8.0, 150, 40.0)

        norm = server_main._normalize_raw_track_for_recompute(raw_pts)
        metrics = server_main._recompute_ride_metrics(norm, max_hr=190, rest_hr=60)

        # Despiked max HR must be ~150 (never 215!)
        self.assertLessEqual(metrics["max_heart_rate"], 155)
        self.assertEqual(metrics["heart_rate_zone_seconds"]["Z5"], 0.0)
        # Total accumulated HR zone duration excludes both the 30s pause and the 60s (>45s) gap:
        # Seg 1: 0->25 (25s), pause 25->55 skipped, 55->60 (5s, moving into seg2), seg2 60->70 (10s), 70->130 skipped, seg3 130->140 (10s) => <= 50s
        total_hr_sec = sum(metrics["heart_rate_zone_seconds"].values())
        self.assertLessEqual(total_hr_sec, 50.0)
        self.assertGreaterEqual(total_hr_sec, 40.0)

        # Crop & Merge persist Martin 1998 estimated power back onto saved track_models
        payload_no_pwr = _make_ride_payload(title="无功率估算回写测试", start_dt=base_dt, track_points=raw_pts)
        payload_no_pwr["averagePower"] = None
        payload_no_pwr["maxPower"] = None
        payload_no_pwr["normalizedPowerWatts"] = None
        ride_id = self._upload_ride(self.USER_A, payload_no_pwr)
        self._login_admin()

        r_crop = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
            json={"startIndex": 0, "endIndex": len(raw_pts) - 2},
        )
        self.assertEqual(r_crop.status_code, 200, r_crop.text)
        self.assertGreater(r_crop.json()["ride"]["averagePower"] or 0.0, 0.0)
        cropped_tracks = self.client.get(
            f"/api/rides/{ride_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertTrue(any(float(pt.get("estimatedPower") or 0.0) > 0.0 for pt in cropped_tracks))

        # Also verify merge writes back estimated power on power-less tracks
        pts_m1 = _make_track_points(start_dt=base_dt + timedelta(hours=2), count=10, step_seconds=5, speed_mps=8.0, power_watts=0.0)
        pts_m2 = _make_track_points(start_dt=base_dt + timedelta(hours=2, minutes=5), count=10, step_seconds=5, speed_mps=8.0, power_watts=0.0)
        for pt in pts_m1 + pts_m2:
            pt["estimatedPower"] = 0.0
        id_m1 = self._upload_ride(self.USER_A, _make_ride_payload(title="合并无功1", start_dt=base_dt + timedelta(hours=2), track_points=pts_m1))
        id_m2 = self._upload_ride(self.USER_A, _make_ride_payload(title="合并无功2", start_dt=base_dt + timedelta(hours=2, minutes=5), track_points=pts_m2))
        r_merge = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={"rideIds": [id_m1, id_m2], "deleteOriginals": False},
        )
        self.assertEqual(r_merge.status_code, 200, r_merge.text)
        merged_id = r_merge.json()["ride"]["id"]
        self.assertGreater(r_merge.json()["ride"]["averagePower"] or 0.0, 0.0)
        merged_tracks = self.client.get(
            f"/api/rides/{merged_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertTrue(any(float(pt.get("estimatedPower") or 0.0) > 0.0 for pt in merged_tracks))

    def test_75_ai_profile_has_custom_hr_and_canonical_fingerprint_parity(self) -> None:
        base_dt = datetime(2026, 12, 13, 11, 0, 0, tzinfo=timezone.utc)
        pts = _make_track_points(start_dt=base_dt, count=30, step_seconds=5, speed_mps=8.0, hr_base=160)
        payload = _make_ride_payload(title="指纹与自定义心率校验", start_dt=base_dt, track_points=pts)
        # Persist deliberately stale Z2-only zones to verify query max_hr/rest_hr override triggers recomputation
        payload["heartRateZoneSeconds"] = {"Z1": 0.0, "Z2": 145.0, "Z3": 0.0, "Z4": 0.0, "Z5": 0.0}
        ride_id = self._upload_ride(self.USER_A, payload)

        # 1. _resolve_effective_analysis_profile sets has_custom_hr=True when query HR override is passed
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            eff_default = server_main._resolve_effective_analysis_profile(conn)
            self.assertFalse(eff_default["has_custom_hr"])
            eff_override = server_main._resolve_effective_analysis_profile(conn, max_hr=175, rest_hr=50)
            self.assertTrue(eff_override["has_custom_hr"])

        # 2. Background/admin analysis (no weights, no dt) caches canonical rw=70.0|bw=9.0;
        #    subsequent iOS 3.8 request with rw=70.0, bw=9.0, di2_drivetrain on gearless ride MUST HIT cache!
        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        llm_calls: list[dict[str, Any]] = []
        orig_llm = server_main.generate_ride_analysis_with_llm

        async def _fake_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            llm_calls.append(features)
            return (_make_v4_llm_report(tag="指纹命中测试"), "glm-4.7-flash")

        server_main.generate_ride_analysis_with_llm = _fake_llm
        try:
            r_bg_like = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_bg_like.status_code, 200, r_bg_like.text)
            self.assertFalse(r_bg_like.json()["cached"])
            self.assertEqual(len(llm_calls), 1)

            dt_json = json.dumps({"chainring": {"kind": "single1x", "teeth": 52}, "cassettePreset": "shimano12s11to34"})
            r_ios38 = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={
                    "max_hr": 190,
                    "rest_hr": 60,
                    "bike_type": "road",
                    "rider_weight_kg": 70.0,
                    "bike_weight_kg": 9.0,
                    "di2_drivetrain": dt_json,
                },
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_ios38.status_code, 200, r_ios38.text)
            self.assertTrue(r_ios38.json()["cached"])
            self.assertEqual(len(llm_calls), 1)
            self.assertIn("dt=1x52@34,30,27,24,21,19,17,15,14,13,12,11", r_ios38.json()["contextFingerprint"])

            # Query HR override (max_hr=175) recomputes zones from track (160 bpm is Z4/Z5 for max_hr=175!)
            r_custom_hr = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"max_hr": 175, "rest_hr": 50},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_custom_hr.status_code, 200, r_custom_hr.text)
            self.assertFalse(r_custom_hr.json()["cached"])
            ib = r_custom_hr.json()["visual"]["intensity_breakdown"]
            self.assertGreater((ib["tempo"] + ib["anaerobic"]), 50)
        finally:
            server_main.generate_ride_analysis_with_llm = orig_llm

    def test_76_admin_patch_value_diff_ai_preservation_and_utc8_date_filters(self) -> None:
        # Ride at 2026-05-01 00:30:00+08:00 == 2026-04-30 16:30:00Z
        ride_may1_cn = datetime(2026, 4, 30, 16, 30, 0, tzinfo=timezone.utc)
        # Ride at 2026-05-02 00:30:00+08:00 == 2026-05-01 16:30:00Z
        ride_may2_cn = datetime(2026, 5, 1, 16, 30, 0, tzinfo=timezone.utc)
        pts1 = _make_track_points(start_dt=ride_may1_cn, count=12, step_seconds=5, speed_mps=8.0)
        pts2 = _make_track_points(start_dt=ride_may2_cn, count=12, step_seconds=5, speed_mps=8.0)
        id1 = self._upload_ride(self.USER_A, _make_ride_payload(title="五月一日凌晨骑行", start_dt=ride_may1_cn, track_points=pts1))
        id2 = self._upload_ride(self.USER_A, _make_ride_payload(title="五月二日凌晨骑行", start_dt=ride_may2_cn, track_points=pts2))

        self._login_admin()

        # 1. Bare YYYY-MM-DD filter uses UTC+8 calendar day bounds
        r_day1 = self.client.get(
            f"/api/admin/users/{self.USER_A}/rides",
            params={"start_date": "2026-05-01", "end_date": "2026-05-01"},
        )
        self.assertEqual(r_day1.status_code, 200, r_day1.text)
        self.assertEqual([r["id"] for r in r_day1.json()["rides"]], [id1])

        # Explicit UTC timestamp filter is still respected verbatim
        r_utc_explicit = self.client.get(
            f"/api/admin/users/{self.USER_A}/rides",
            params={"start_date": "2026-05-01T00:00:00Z", "end_date": "2026-05-01T23:59:59Z"},
        )
        self.assertEqual(r_utc_explicit.status_code, 200)
        self.assertEqual([r["id"] for r in r_utc_explicit.json()["rides"]], [id2])

        # 2. Seed cached AI report on id1, then PATCH with unchanged startDate (:00) + new title -> AI report preserved!
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main._write_transaction(paths) as conn:
            row1 = conn.execute("SELECT updated_at, start_date, end_date FROM rides WHERE id = ?;", (id1,)).fetchone()
            conn.execute(
                """
                INSERT INTO ride_ai_reports (ride_id, ride_updated_at, model, report_json, generated_at, schema_version, context_fingerprint)
                VALUES (?, ?, ?, ?, ?, ?, ?);
                """,
                (
                    id1,
                    row1["updated_at"],
                    "glm-4.7-flash",
                    json.dumps(_make_v4_llm_report(), ensure_ascii=False),
                    server_main.utc_now_iso(),
                    server_main.REPORT_SCHEMA_VERSION,
                    "mhr=190|rhr=60|rec=none|bike=road|rw=70.0|bw=9.0",
                ),
            )
            orig_start = str(row1["start_date"])
            orig_end = str(row1["end_date"])

        r_noop_ts = self.client.patch(
            f"/api/admin/users/{self.USER_A}/rides/{id1}",
            json={"title": "重命名不破坏AI", "startDate": orig_start.replace("Z", ".000+00:00"), "endDate": orig_end},
        )
        self.assertEqual(r_noop_ts.status_code, 200, r_noop_ts.text)
        with server_main.get_user_db(paths) as conn:
            rep_after = conn.execute("SELECT ride_updated_at FROM ride_ai_reports WHERE ride_id = ?;", (id1,)).fetchone()
            self.assertIsNotNone(rep_after)
            self.assertEqual(rep_after["ride_updated_at"], r_noop_ts.json()["updatedAt"])

        # Actual metric edit invalidates AI report
        r_metric_edit = self.client.patch(
            f"/api/admin/users/{self.USER_A}/rides/{id1}",
            json={"totalDistance": 9999.0},
        )
        self.assertEqual(r_metric_edit.status_code, 200, r_metric_edit.text)
        with server_main.get_user_db(paths) as conn:
            self.assertIsNone(conn.execute("SELECT 1 FROM ride_ai_reports WHERE ride_id = ?;", (id1,)).fetchone())

    def test_77_batch_lock_persistent_revocation_tts_limit_and_gpx_xxe_full_scan(self) -> None:
        # 1. Persistent admin token revocation survives in-memory dict clear (container restart)
        self._login_admin()
        r_login = self.client.post("/api/admin/login", json={"password": self.ADMIN_PW})
        self.assertEqual(r_login.status_code, 200)
        token = r_login.cookies.get(server_main.ADMIN_SESSION_COOKIE_NAME)
        self.assertTrue(token)
        self.assertEqual(self.client.post("/api/admin/logout").status_code, 200)

        # Simulate container restart by wiping in-memory revocation map
        server_main._admin_revoked_tokens.clear()
        r_replay = self.client.get(
            "/api/admin/users",
            headers={"Cookie": f"{server_main.ADMIN_SESSION_COOKIE_NAME}={token}"},
        )
        self.assertEqual(r_replay.status_code, 401)

        # 2. TTS request text bounded by max_length=512 at Pydantic layer (422)
        r_big_tts = self.client.post(
            "/api/tts",
            headers=self._sync_headers(self.USER_A),
            json={"text": "骑" * 513, "voice": "female"},
        )
        self.assertEqual(r_big_tts.status_code, 422)

        # 3. GPX DOCTYPE/ENTITY hidden after >4KB comment MUST still be rejected with 400
        long_comment = "<!-- " + ("x" * 5000) + " -->\n"
        evil_gpx = (
            '<?xml version="1.0" encoding="UTF-8"?>\n'
            + long_comment
            + '<!DOCTYPE gpx [<!ENTITY xxe "boom">]>\n'
            + '<gpx version="1.1"><trk><trkseg></trkseg></trk></gpx>'
        ).encode("utf-8")
        with self.assertRaises(server_main.HTTPException) as ctx:
            server_main._parse_gpx_xml_to_points(evil_gpx)
        self.assertEqual(ctx.exception.status_code, 400)

        # 4. AdminBatchAnalysisManager.start() serializes concurrent calls with asyncio.Lock (one 200, one 409)
        async def _verify_concurrent_batch_lock() -> tuple[int, int]:
            mgr = server_main.AdminBatchAnalysisManager()
            os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
            orig_collect = mgr._collect_targets_sync
            orig_run = mgr._run_batch
            gate = asyncio.Event()

            def _slow_collect(uid, only_outdated):
                time.sleep(0.08)
                return uid, [(self.USER_A, str(uuid.uuid4()).upper())]

            async def _fake_run(targets):
                await gate.wait()

            mgr._collect_targets_sync = _slow_collect  # type: ignore[method-assign]
            mgr._run_batch = _fake_run  # type: ignore[method-assign]
            try:
                results = await asyncio.gather(
                    mgr.start(user_id=None, only_outdated=True),
                    mgr.start(user_id=None, only_outdated=True),
                    return_exceptions=True,
                )
                ok_count = sum(1 for r in results if isinstance(r, server_main.AdminBatchRegenerateStatusResponse))
                conflict_count = sum(
                    1
                    for r in results
                    if isinstance(r, server_main.HTTPException) and r.status_code == 409
                )
                return ok_count, conflict_count
            finally:
                gate.set()
                await mgr.stop()
                mgr._collect_targets_sync = orig_collect  # type: ignore[method-assign]
                mgr._run_batch = orig_run  # type: ignore[method-assign]

        ok_cnt, conflict_cnt = asyncio.run(_verify_concurrent_batch_lock())
        self.assertEqual(ok_cnt, 1)
        self.assertEqual(conflict_cnt, 1)

    def test_78_overlapping_merge_no_double_count_and_bpm_unit_consistency(self) -> None:
        base_dt = datetime(2026, 12, 13, 14, 0, 0, tzinfo=timezone.utc)
        # Ride A: 14:00:00 -> 14:04:55 (60 pts @ 5s, 8 m/s => ~2360m)
        pts_a = _make_track_points(start_dt=base_dt, count=60, step_seconds=5, speed_mps=8.0, hr_base=145)
        # Ride B: 14:01:00 -> 14:03:55 (completely overlapped inside Ride A's timestamp window!)
        pts_b = _make_track_points(
            start_dt=base_dt + timedelta(minutes=1),
            count=36,
            step_seconds=5,
            speed_mps=8.0,
            hr_base=148,
        )
        id_a = self._upload_ride(self.USER_A, _make_ride_payload(title="主骑行A", start_dt=base_dt, track_points=pts_a))
        id_b = self._upload_ride(self.USER_A, _make_ride_payload(title="重叠骑行B", start_dt=base_dt + timedelta(minutes=1), track_points=pts_b))

        self._login_admin()
        r_merge = self.client.post(
            f"/api/admin/users/{self.USER_A}/rides/merge",
            json={"rideIds": [id_a, id_b], "deleteOriginals": False},
        )
        self.assertEqual(r_merge.status_code, 200, r_merge.text)
        merged = r_merge.json()["ride"]
        # Must NOT double-count Ride B's distance (~1400m) on top of Ride A (~2360m)
        self.assertLess(merged["totalDistance"], 2600.0)
        self.assertGreater(merged["totalDistance"], 2100.0)

        # Verify zero "次/分" in backend prompt & visual HR delta formatting
        self.assertNotIn("次/分", server_main.CYCLING_COACH_SYSTEM_PROMPT)
        visual, _, _ = server_main._compute_visual_payload(
            distance_km=25.0,
            moving_time_s=3200.0,
            avg_moving_speed_kmh=28.0,
            elev_gain_m=120.0,
            pause_ratio_pct=0.0,
            avg_hr_bpm=148,
            intensity_breakdown={"recovery": 10, "aerobic": 70, "tempo": 20, "anaerobic": 0},
            half_splits=None,
            history_baseline={
                "has_sufficient_baseline": True,
                "vs_30d_hr_pct": 5.5,
                "avg_hr_30d_bpm": 140.0,
            },
            max_hr=190,
            rest_hr=60,
        )
        hr_deltas = [d for d in visual["baseline_deltas"] if d["label"] == "心率"]
        self.assertEqual(len(hr_deltas), 1)
        self.assertIn("bpm", hr_deltas[0]["value_text"])
        self.assertNotIn("次/分", hr_deltas[0]["value_text"])

    def test_79_healthkit_import_cannot_overwrite_native_ride_by_id_or_hk_uuid(self) -> None:
        base_dt = datetime(2026, 12, 26, 8, 0, 0, tzinfo=timezone.utc)
        native_pts = _make_track_points(
            start_dt=base_dt,
            count=24,
            step_seconds=5,
            speed_mps=8.2,
            hr_base=154,
        )
        for pt in native_pts:
            pt["cadence"] = 90
        hk_uuid = str(uuid.uuid4()).upper()
        native_payload = _make_ride_payload(
            title="原生高密骑行",
            start_dt=base_dt,
            track_points=native_pts,
        )
        native_payload["healthKitWorkoutUUID"] = hk_uuid
        native_payload["averageCadence"] = 90
        native_payload["maxCadence"] = 104
        native_payload["updatedAt"] = (base_dt + timedelta(hours=1)).isoformat().replace("+00:00", "Z")
        native_payload.pop("importAlgorithmVersion", None)

        r_create = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json=native_payload,
        )
        self.assertEqual(r_create.status_code, 200, r_create.text)
        native_id = r_create.json()["serverId"]
        original_synced_at = r_create.json()["syncedAt"]

        paths = server_main.ensure_user_storage_ready(self.USER_A)
        original_track_bytes = server_main.track_file_path(paths, native_id).read_bytes()

        # 1. Overwrite attempt matching by SAME ride id with importAlgorithmVersion=3 and NEWER updatedAt -> BLOCKED
        hk_sparse_pts = _make_track_points(
            start_dt=base_dt,
            count=6,
            step_seconds=20,
            speed_mps=6.5,
            hr_base=140,
        )
        overwrite_by_id = dict(native_payload)
        overwrite_by_id["id"] = native_id
        overwrite_by_id["title"] = "被健康覆盖的标题"
        overwrite_by_id["totalDistance"] = 777.0
        overwrite_by_id["averageCadence"] = None
        overwrite_by_id["maxCadence"] = None
        overwrite_by_id["importAlgorithmVersion"] = 3
        overwrite_by_id["trackPoints"] = hk_sparse_pts
        overwrite_by_id["updatedAt"] = (base_dt + timedelta(hours=2)).isoformat().replace("+00:00", "Z")

        r_block_id = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json=overwrite_by_id,
        )
        self.assertEqual(r_block_id.status_code, 200, r_block_id.text)
        self.assertEqual(r_block_id.json()["serverId"], native_id)
        self.assertEqual(r_block_id.json()["syncedAt"], original_synced_at)

        # 2. Overwrite attempt matching by healthKitWorkoutUUID with DIFFERENT ride id, importAlgorithmVersion=3 & NEWER updatedAt -> BLOCKED
        overwrite_by_hk = dict(overwrite_by_id)
        overwrite_by_hk["id"] = str(uuid.uuid4()).upper()
        overwrite_by_hk["updatedAt"] = (base_dt + timedelta(hours=3)).isoformat().replace("+00:00", "Z")

        r_block_hk = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json=overwrite_by_hk,
        )
        self.assertEqual(r_block_hk.status_code, 200, r_block_hk.text)
        self.assertEqual(r_block_hk.json()["serverId"], native_id)
        self.assertEqual(r_block_hk.json()["syncedAt"], original_synced_at)

        # Verify DB row and .json.gz track bytes are 100% untouched
        rides = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(len(rides), 1)
        stored = rides[0]
        self.assertEqual(stored["id"], native_id)
        self.assertEqual(stored["title"], "原生高密骑行")
        self.assertIsNone(stored["importAlgorithmVersion"])
        self.assertEqual(stored["trackPointCount"], len(native_pts))
        self.assertEqual(stored["averageCadence"], 90)
        self.assertEqual(stored["updatedAt"], native_payload["updatedAt"])
        self.assertEqual(server_main.track_file_path(paths, native_id).read_bytes(), original_track_bytes)

        # 3. Legitimate native edit (importAlgorithmVersion=None) still updates cleanly
        native_edit = dict(native_payload)
        native_edit["id"] = native_id
        native_edit["title"] = "原生高密骑行-已改名"
        native_edit["updatedAt"] = (base_dt + timedelta(hours=4)).isoformat().replace("+00:00", "Z")
        r_native_edit = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json=native_edit,
        )
        self.assertEqual(r_native_edit.status_code, 200, r_native_edit.text)
        rides_after_edit = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(rides_after_edit[0]["title"], "原生高密骑行-已改名")
        self.assertIsNone(rides_after_edit[0]["importAlgorithmVersion"])

    def test_79_cropped_native_ride_updates_and_upsert_guards_skip_staging_and_gzip_decompress(self) -> None:
        base_dt = datetime(2026, 12, 28, 7, 30, 0, tzinfo=timezone.utc)
        native_pts = _make_track_points(
            start_dt=base_dt,
            count=24,
            step_seconds=5,
            speed_mps=8.2,
            hr_base=148,
        )
        for pt in native_pts:
            pt["cadence"] = 92
        hk_uuid = str(uuid.uuid4()).upper()
        native_payload = _make_ride_payload(
            title="原生高密骑行-待裁剪",
            start_dt=base_dt,
            track_points=native_pts,
        )
        native_payload["healthKitWorkoutUUID"] = hk_uuid
        native_payload["averageCadence"] = 92
        native_payload["maxCadence"] = 104
        native_payload["updatedAt"] = _iso(base_dt + timedelta(hours=1))
        native_payload.pop("importAlgorithmVersion", None)

        r_create = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json=native_payload,
        )
        self.assertEqual(r_create.status_code, 200, r_create.text)
        native_id = r_create.json()["serverId"]
        paths = server_main.ensure_user_storage_ready(self.USER_A)

        # 1. Cropped native ride (importAlgorithmVersion=None, healthKitWorkoutUUID set, fewer track points)
        #    MUST update DB row and track file cleanly, while keeping importAlgorithmVersion=None.
        cropped_pts = native_pts[4:18]
        cropped_payload = dict(native_payload)
        cropped_payload["id"] = native_id
        cropped_payload["startDate"] = cropped_pts[0]["timestamp"]
        cropped_payload["endDate"] = cropped_pts[-1]["timestamp"]
        cropped_payload["totalDistance"] = 600.0
        cropped_payload["movingTime"] = 65.0
        cropped_payload["elapsedTime"] = 65.0
        cropped_payload["trackPoints"] = cropped_pts
        cropped_payload["updatedAt"] = _iso(base_dt + timedelta(hours=2))
        cropped_payload.pop("importAlgorithmVersion", None)

        r_crop = self.client.post(
            "/api/rides",
            headers=self._sync_headers(self.USER_A),
            json=cropped_payload,
        )
        self.assertEqual(r_crop.status_code, 200, r_crop.text)
        rides_after_crop = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(len(rides_after_crop), 1)
        self.assertEqual(rides_after_crop[0]["trackPointCount"], len(cropped_pts))
        self.assertIsNone(rides_after_crop[0]["importAlgorithmVersion"])
        cropped_tracks = self.client.get(
            f"/api/rides/{native_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(cropped_tracks), len(cropped_pts))

        # 2. Rejected/guarded upserts (native protection, LWW stale) MUST NOT call stage_tracks_gzip_temp
        #    or leave any temp files on disk.
        stage_calls = 0
        original_stage = server_main.stage_tracks_gzip_temp

        def _counting_stage(*args: Any, **kwargs: Any) -> Path:
            nonlocal stage_calls
            stage_calls += 1
            return original_stage(*args, **kwargs)

        with mock.patch.object(server_main, "stage_tracks_gzip_temp", side_effect=_counting_stage):
            # 2a. Imported overwrite attempt (importAlgorithmVersion=3) targeting native ride -> blocked, 0 stage calls
            blocked_import = dict(cropped_payload)
            blocked_import["importAlgorithmVersion"] = 3
            blocked_import["updatedAt"] = _iso(base_dt + timedelta(hours=3))
            r_blocked = self.client.post(
                "/api/rides",
                headers=self._sync_headers(self.USER_A),
                json=blocked_import,
            )
            self.assertEqual(r_blocked.status_code, 200, r_blocked.text)

            # 2b. Stale LWW upsert -> ignored, 0 stage calls
            stale_payload = dict(cropped_payload)
            stale_payload["title"] = "陈旧标题"
            stale_payload["updatedAt"] = _iso(base_dt + timedelta(minutes=30))
            r_stale = self.client.post(
                "/api/rides",
                headers=self._sync_headers(self.USER_A),
                json=stale_payload,
            )
            self.assertEqual(r_stale.status_code, 200, r_stale.text)

            self.assertEqual(stage_calls, 0)

        self.assertEqual(list(paths.tracks_dir.glob("*.tmp")), [])

        # 3. Empty trackPoints metadata update preserves existing SQLite track_point_count & .json.gz
        #    WITHOUT decompressing .json.gz under write lock (nor staging a temp file).
        empty_meta_payload = dict(cropped_payload)
        empty_meta_payload["title"] = "原生裁剪-仅改标题"
        empty_meta_payload["trackPoints"] = []
        empty_meta_payload["averageCadence"] = None
        empty_meta_payload["maxCadence"] = None
        empty_meta_payload["updatedAt"] = _iso(base_dt + timedelta(hours=4))

        with (
            mock.patch.object(server_main, "stage_tracks_gzip_temp", side_effect=AssertionError("should not stage")),
            mock.patch.object(
                server_main,
                "decompress_gzip_file_bounded",
                side_effect=AssertionError("must not decompress .json.gz during upsert_ride"),
            ),
        ):
            r_empty = self.client.post(
                "/api/rides",
                headers=self._sync_headers(self.USER_A),
                json=empty_meta_payload,
            )
            self.assertEqual(r_empty.status_code, 200, r_empty.text)

        rides_after_empty = self.client.get("/api/rides", headers=self._sync_headers(self.USER_A)).json()
        self.assertEqual(rides_after_empty[0]["title"], "原生裁剪-仅改标题")
        self.assertEqual(rides_after_empty[0]["trackPointCount"], len(cropped_pts))
        self.assertEqual(rides_after_empty[0]["averageCadence"], 92)
        self.assertIsNone(rides_after_empty[0]["importAlgorithmVersion"])
        preserved_tracks = self.client.get(
            f"/api/rides/{native_id}/tracks",
            headers=self._sync_headers(self.USER_A),
        ).json()
        self.assertEqual(len(preserved_tracks), len(cropped_pts))

        # 4. admin_get_ride_detail uses WAL read snapshot (does not block behind an active write lock)
        self._login_admin()
        writer_conn = sqlite3.connect(paths.db_path, check_same_thread=False, isolation_level=None)
        try:
            server_main.configure_sqlite_connection(writer_conn)
            writer_conn.execute("BEGIN IMMEDIATE;")
            r_detail = self.client.get(f"/api/admin/users/{self.USER_A}/rides/{native_id}")
            self.assertEqual(r_detail.status_code, 200, r_detail.text)
            self.assertEqual(r_detail.json()["ride"]["title"], "原生裁剪-仅改标题")
            self.assertEqual(r_detail.json()["totalTrackPointCount"], len(cropped_pts))
            writer_conn.execute("ROLLBACK;")
        finally:
            if writer_conn.in_transaction:
                writer_conn.execute("ROLLBACK;")
            writer_conn.close()

    # 80. Batch 3 Part A: AI v5 Factual Parity, Terrain Tiers, 5-Zone Karvonen, Signed Recovery & Prompt Guardrails
    def test_80_ai_v5_factual_parity_terrain_karvonen_signed_recovery_and_prompt_guardrails(self) -> None:
        self.assertEqual(server_main.REPORT_SCHEMA_VERSION, 5)

        # 1. Terrain tiers: 150m climb MUST NEVER be classified as "平路" / "纯平路"
        self.assertEqual(server_main._classify_terrain_type(20.0, 1.0), "平路")
        self.assertEqual(server_main._classify_terrain_type(80.0, 2.0), "微起伏")
        self.assertNotIn(server_main._classify_terrain_type(150.0, 5.0), ("平路", "纯平路"))
        self.assertNotIn(server_main._classify_terrain_type(150.0, 3.0), ("平路", "纯平路"))
        self.assertEqual(server_main._classify_terrain_type(150.0, 5.0), "起伏爬坡")
        self.assertEqual(server_main._classify_terrain_type(450.0, 7.5), "爬坡路线")

        # 2. Time-weighted (dt) Normalized Power: 0.2 Hz (dt=5s) 60s ride with 30s at 300W & 30s at 100W
        #    True 30s rolling window sees pure 300W and pure 100W blocks -> NP significantly above avg (200W),
        #    unlike naive 30-sample count which would average only 12 samples (< 30) and return flat mean 200W.
        np_dt = server_main._compute_normalized_power([300.0] * 6 + [100.0] * 6, durations=[5.0] * 12)
        self.assertIsNotNone(np_dt)
        self.assertGreater(np_dt, 220.0)
        self.assertLessEqual(np_dt, 300.0)

        # 3. Signed post-workout recovery HR & fingerprint roundtrip
        neg_rec = server_main._sanitize_post_workout_recovery(
            recovery_drop_1m=-6,
            recovery_start_hr=142,
            recovery_end_hr=146,
        )
        self.assertIsNotNone(neg_rec)
        self.assertTrue(neg_rec["has_recovery_data"])
        self.assertTrue(neg_rec["has_one_minute_drop"])
        self.assertTrue(neg_rec["has_recovery_curve"])
        self.assertEqual(neg_rec["drop_1m_bpm"], -6)
        self.assertIn("反升", str(neg_rec["recovery_status"]))

        fp_neg = server_main._build_analysis_context_fingerprint({"max_hr": 190, "rest_hr": 60}, neg_rec)
        self.assertIn("rec=d-6-s142-e146", fp_neg)
        restored_neg = server_main._extract_recovery_from_fingerprint(fp_neg)
        self.assertIsNotNone(restored_neg)
        self.assertEqual(restored_neg["drop_1m_bpm"], -6)

        curve_only = server_main._sanitize_post_workout_recovery(
            recovery_drop_1m=None,
            recovery_start_hr=150,
            recovery_end_hr=120,
        )
        self.assertIsNotNone(curve_only)
        self.assertTrue(curve_only["has_recovery_data"])
        self.assertFalse(curve_only["has_one_minute_drop"])
        self.assertTrue(curve_only["has_recovery_curve"])
        self.assertIsNone(curve_only["drop_1m_bpm"])
        self.assertIsNone(curve_only["recovery_status"])

        # 4. End-to-end feature extraction: despiked HR, avg<=max HR, 5-zone Karvonen BPM ranges,
        #    dt-weighted cadence (varied dt), 2m barometer noise excluded from max_climb_km,
        #    power_source="estimated", default weight flags, pre-computed diffs, no hallucination note.
        base_dt = datetime(2026, 12, 10, 7, 0, 0, tzinfo=timezone.utc)
        # Seed 2 baseline rides for 30d diff checks
        for days_back, spd, hr in ((5, 7.0, 140), (2, 7.5, 145)):
            st = base_dt - timedelta(days=days_back)
            h_pts = _make_track_points(start_dt=st, count=60, step_seconds=5, speed_mps=spd, hr_base=hr, power_watts=170.0)
            self._upload_ride(self.USER_A, _make_ride_payload(title=f"v5基线-{days_back}", start_dt=st, track_points=h_pts))

        pts: list[dict[str, Any]] = []
        cum_dist = 0.0
        cur_ts = base_dt
        for i in range(120):
            # Vary dt: first 35 points coasting at dt=4s (140s total), next 85 points pedaling at dt=1s (85s total)
            # Total distance ~ 225s * 10 m/s = 2250m (>= 2 full km splits for km_highlights).
            # Sample count would say 29.2% coasting; true dt-weighted says ~62% coasting!
            step = 4 if i < 35 else 1
            if i > 0:
                cur_ts = cur_ts + timedelta(seconds=step)
                cum_dist += 10.0 * step
            # Isolated optical HR spike at i=50 (220 bpm between 148 bpm neighbors)
            hr = 220 if i == 50 else 148
            cad = 0 if i < 35 else (66 if i < 70 else 88)
            # Only ~2.0m barometer drift per km -> MUST NOT trigger max_climb_km
            alt = 10.0 + (cum_dist / 1000.0) * 2.0
            pts.append(
                {
                    "timestamp": _iso(cur_ts),
                    "latitude": round(31.2304 + cum_dist / 111_320.0, 6),
                    "longitude": 121.4737,
                    "altitude": round(alt, 2),
                    "horizontalAccuracy": 4.0,
                    "speed": 10.0,
                    "heartRate": hr,
                    "estimatedPower": 0.0 if cad == 0 else 190.0,
                    "cadence": cad,
                    "grade": 3.5 if 35 <= i < 70 else 0.2,
                    "distanceFromStart": round(cum_dist, 1),
                }
            )
        payload = _make_ride_payload(title="v5事实对齐校验", start_dt=base_dt, track_points=pts)
        # Deliberately pass raw un-despiked maxHeartRate=220 and elevationGain=150m over 30km
        payload["totalDistance"] = 30_000.0
        payload["totalElevationGain"] = 150.0
        payload["averageHeartRate"] = 155
        payload["maxHeartRate"] = 220
        payload["averagePower"] = 185.0
        payload["maxPower"] = 170.0  # deliberately broken < avg to prove invariant enforcement
        payload["normalizedPowerWatts"] = 260.0  # deliberately > maxPower
        payload["averageCadence"] = 80
        payload["maxCadence"] = 92
        ride_id = self._upload_ride(self.USER_A, payload)

        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            ride_row = conn.execute("SELECT * FROM rides WHERE id = ?;", (ride_id,)).fetchone()
            profile = server_main._load_user_profile(conn)
            raw_pts = server_main._load_ride_track_points_for_analysis(paths, ride_id)
            feat, _, _ = server_main.compute_ride_analysis_features(
                conn=conn,
                ride_row=ride_row,
                raw_track_points=raw_pts,
                user_profile=profile,
                post_workout_recovery=curve_only,
            )

        # Despiked HR removes isolated 220 bpm spike & guarantees avg <= max
        self.assertEqual(feat["heart_rate"]["max_hr_bpm"], 148)
        self.assertLessEqual(feat["heart_rate"]["avg_hr_bpm"], feat["heart_rate"]["max_hr_bpm"])

        # Full 5-zone Karvonen BPM ranges
        z5 = feat["heart_rate"]["zones_5"]
        self.assertIsNotNone(z5)
        self.assertEqual(set(z5.keys()), {"Z1", "Z2", "Z3", "Z4", "Z5"})
        self.assertEqual(sum(z5[k]["pct"] for k in z5), 100)
        for k in ("Z1", "Z2", "Z3", "Z4", "Z5"):
            self.assertLessEqual(z5[k]["min_bpm"], z5[k]["max_bpm"])
        self.assertEqual(z5["Z2"]["min_bpm"], 138)  # 60 + 0.60 * (190 - 60) = 138

        # Power source & invariants: avg_power_w <= np_w <= max_power_w
        self.assertEqual(feat["ride"]["power_source"], "estimated")
        self.assertLessEqual(feat["ride"]["avg_power_w"], feat["ride"]["np_w"])
        self.assertLessEqual(feat["ride"]["np_w"], feat["ride"]["max_power_w"])

        # Default weight booleans
        self.assertTrue(feat["rider_profile"]["rider_weight_is_default"])
        self.assertTrue(feat["rider_profile"]["bike_weight_is_default"])

        # 150m climb over 30km -> NOT flat; 2m drift km -> max_climb_km is None
        self.assertEqual(feat["ride"]["terrain_type"], "起伏爬坡")
        self.assertIsNotNone(feat["km_highlights"])
        self.assertIsNone(feat["km_highlights"]["max_climb_km"])

        # Time-weighted coasting > 45% (naive count would be 25%) and no hallucination phrase
        self.assertGreater(feat["cadence"]["coasting_zero_cadence_pct"], 45.0)
        self.assertNotIn("路口或下坡溜车较多", str(feat["cadence"].get("cadence_efficiency_note") or ""))

        # Pre-computed arithmetic fields & curve-only recovery flags
        self.assertIsNotNone(feat["ride"]["pause_time_display"])
        self.assertIsNotNone(feat["half_splits"]["speed_diff_kmh"])
        self.assertIsNotNone(feat["history_baseline"]["vs_30d_speed_diff_kmh"])
        self.assertIsNotNone(feat["history_baseline"]["vs_30d_hr_diff_bpm"])
        self.assertFalse(feat["post_workout_recovery"]["has_one_minute_drop"])
        self.assertTrue(feat["post_workout_recovery"]["has_recovery_curve"])

        # Prompt guardrails & lowered temperature=0.18
        prompt = server_main.CYCLING_COACH_SYSTEM_PROMPT
        for anchor in ("+0.8 km/h", "-24 bpm", "+18%"):
            self.assertNotIn(anchor, prompt)
        self.assertIn("power_source", prompt)
        self.assertIn("is_single_chainring", prompt)
        self.assertIn("weather_wind", prompt)
        self.assertIn("has_one_minute_drop", prompt)

        captured_llm_body: dict[str, Any] = {}

        class _DummyResp:
            status_code = 200
            text = ""

            def json(self) -> dict[str, Any]:
                return {
                    "choices": [
                        {"message": {"content": json.dumps(_make_v4_llm_report(), ensure_ascii=False)}}
                    ]
                }

        class _DummyClient:
            async def post(self, url: str, headers: Any = None, json: Any = None, timeout: Any = None) -> _DummyResp:
                captured_llm_body.update(json)
                return _DummyResp()

        asyncio.run(
            server_main._invoke_llm_once(
                client=_DummyClient(),  # type: ignore[arg-type]
                api_base="https://api.example.com/v1",
                api_key="test-key",
                model_name="glm-4.7-flash",
                features_json_str="{}",
            )
        )
        self.assertAlmostEqual(float(captured_llm_body["temperature"]), 0.18, places=4)

    # 81. Batch 3 Part B: Open-Meteo Wind Alignment Physics, Fail-Silent AI & /api/weather/wind Auth/Grid Cache
    def test_81_open_meteo_wind_heading_physics_fail_silent_and_live_proxy_auth_cache(self) -> None:
        base_dt = datetime(2026, 12, 15, 8, 0, 0, tzinfo=timezone.utc)
        hourly_north_wind = [
            {
                "ts": base_dt,
                "wind_speed_kmh": 18.0,
                "wind_from_deg": 0.0,  # Blowing FROM North toward South
                "temperature_c": 16.5,
            }
        ]

        def _make_directional_points(dlat_step: float, dlon_step: float, count: int = 20) -> list[dict[str, Any]]:
            raw: list[dict[str, Any]] = []
            lat, lon = 31.2300, 121.4700
            dist = 0.0
            for i in range(count):
                if i > 0:
                    prev_lat, prev_lon = lat, lon
                    lat += dlat_step
                    lon += dlon_step
                    dist += server_main._haversine_meters(prev_lat, prev_lon, lat, lon)
                raw.append(
                    {
                        "timestamp": _iso(base_dt + timedelta(seconds=i * 5)),
                        "latitude": lat,
                        "longitude": lon,
                        "altitude": 10.0,
                        "speed": 8.0,
                        "distanceFromStart": dist,
                    }
                )
            return server_main._sanitize_track_points(raw)

        # Riding straight North (0°) into 0° North wind -> 100% headwind
        w_north = server_main._compute_ride_weather_wind_context(_make_directional_points(0.0004, 0.0), hourly_north_wind)
        self.assertIsNotNone(w_north)
        self.assertEqual(w_north["headwind_pct"], 100)
        self.assertEqual(w_north["tailwind_pct"], 0)
        self.assertEqual(w_north["crosswind_pct"], 0)
        self.assertEqual(w_north["cardinal_zh"], "北风")
        self.assertAlmostEqual(w_north["temperature_c"], 16.5, places=1)

        # Riding straight South (180°) with 0° North wind -> 100% tailwind
        w_south = server_main._compute_ride_weather_wind_context(_make_directional_points(-0.0004, 0.0), hourly_north_wind)
        self.assertIsNotNone(w_south)
        self.assertEqual(w_south["tailwind_pct"], 100)
        self.assertEqual(w_south["headwind_pct"], 0)

        # Riding straight East (90°) with 0° North wind -> 100% crosswind
        w_east = server_main._compute_ride_weather_wind_context(_make_directional_points(0.0, 0.0004), hourly_north_wind)
        self.assertIsNotNone(w_east)
        self.assertEqual(w_east["crosswind_pct"], 100)
        self.assertEqual(w_east["headwind_pct"], 0)
        self.assertEqual(w_east["tailwind_pct"], 0)

        # Out-and-back (North first half, South second half) -> first_half=逆风, second_half=顺风
        ob_raw: list[dict[str, Any]] = []
        lat, lon, dist = 31.2300, 121.4700, 0.0
        for i in range(41):
            if i > 0:
                prev_lat = lat
                lat += 0.0004 if i <= 20 else -0.0004
                dist += server_main._haversine_meters(prev_lat, lon, lat, lon)
            ob_raw.append(
                {
                    "timestamp": _iso(base_dt + timedelta(seconds=i * 5)),
                    "latitude": lat,
                    "longitude": lon,
                    "altitude": 10.0,
                    "horizontalAccuracy": 4.0,
                    "speed": 8.0,
                    "distanceFromStart": dist,
                }
            )
        w_ob = server_main._compute_ride_weather_wind_context(server_main._sanitize_track_points(ob_raw), hourly_north_wind)
        self.assertIsNotNone(w_ob)
        self.assertEqual(w_ob["first_half_dominant"], "逆风")
        self.assertEqual(w_ob["second_half_dominant"], "顺风")

        # Fail-silent AI generation when Open-Meteo raises TimeoutError -> weather_wind omitted & 200 OK
        ride_id = self._upload_ride(self.USER_A, _make_ride_payload(title="风况超时降级测试", start_dt=base_dt, track_points=ob_raw))
        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"
        captured_feats: list[dict[str, Any]] = []

        async def _capture_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            captured_feats.append(features)
            return _make_v4_llm_report(), "glm-4.7-flash"

        async def _timeout_meteo(url: str, params: dict[str, Any], *, timeout: float = 3.0) -> dict[str, Any] | None:
            raise TimeoutError("simulated open-meteo timeout")

        with (
            mock.patch.object(server_main, "generate_ride_analysis_with_llm", side_effect=_capture_llm),
            mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_timeout_meteo),
        ):
            r_ai = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_ai.status_code, 200, r_ai.text)
            self.assertEqual(len(captured_feats), 1)
            self.assertNotIn("weather_wind", captured_feats[0])

        # With working Open-Meteo mock -> weather_wind attached to LLM features
        async def _ok_hist_meteo(url: str, params: dict[str, Any], *, timeout: float = 3.0) -> dict[str, Any] | None:
            return {
                "hourly": {
                    "time": [_iso(base_dt)],
                    "wind_speed_10m": [18.0],
                    "wind_direction_10m": [0.0],
                    "temperature_2m": [16.5],
                }
            }

        captured_feats.clear()
        server_main._clear_weather_wind_caches()
        with (
            mock.patch.object(server_main, "generate_ride_analysis_with_llm", side_effect=_capture_llm),
            mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_ok_hist_meteo),
        ):
            r_ai_ok = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_ai_ok.status_code, 200, r_ai_ok.text)
            self.assertIn("weather_wind", captured_feats[0])
            self.assertEqual(captured_feats[0]["weather_wind"]["first_half_dominant"], "逆风")
            self.assertEqual(captured_feats[0]["weather_wind"]["second_half_dominant"], "顺风")

        # GET /api/weather/wind auth (401 without key), validation (422), 200 + 0.05° grid cache + no negative cache
        r_unauth = self.client.get("/api/weather/wind", params={"lat": 31.23, "lon": 121.47})
        self.assertEqual(r_unauth.status_code, 401)

        r_bad_lat = self.client.get(
            "/api/weather/wind",
            params={"lat": 95.0, "lon": 121.47},
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_bad_lat.status_code, 422)

        live_calls = 0

        async def _mock_live_meteo(url: str, params: dict[str, Any], *, timeout: float = 3.0) -> dict[str, Any] | None:
            nonlocal live_calls
            live_calls += 1
            return {
                "current": {
                    "wind_speed_10m": 14.4,
                    "wind_direction_10m": 45.0,
                    "temperature_2m": 21.2,
                }
            }

        server_main._clear_weather_wind_caches()
        with mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_mock_live_meteo):
            r1 = self.client.get(
                "/api/weather/wind",
                params={"lat": 31.2301, "lon": 121.4701},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r1.status_code, 200, r1.text)
            b1 = r1.json()
            self.assertAlmostEqual(b1["wind_speed_kmh"], 14.4, places=1)
            self.assertAlmostEqual(b1["wind_direction_from_deg"], 45.0, places=1)
            self.assertEqual(b1["cardinal_zh"], "东北风")
            self.assertAlmostEqual(b1["temperature_c"], 21.2, places=1)
            self.assertTrue(b1["fetched_at"])

            # Nearby point in same 0.05° grid hits cache (still 1 upstream call)
            r2 = self.client.get(
                "/api/weather/wind",
                params={"lat": 31.2310, "lon": 121.4710},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r2.status_code, 200)
            self.assertEqual(live_calls, 1)

            # Far point (> 0.05° away) misses cache -> 2nd upstream call
            r3 = self.client.get(
                "/api/weather/wind",
                params={"lat": 31.5000, "lon": 121.8000},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r3.status_code, 200)
            self.assertEqual(live_calls, 2)

        # Transient upstream failure -> 503 and NO negative cache
        server_main._clear_weather_wind_caches()
        with mock.patch.object(server_main, "_open_meteo_get_json", return_value=None):
            r_503 = self.client.get(
                "/api/weather/wind",
                params={"lat": 31.2301, "lon": 121.4701},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_503.status_code, 503)
        with mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_mock_live_meteo):
            r_recovered = self.client.get(
                "/api/weather/wind",
                params={"lat": 31.2301, "lon": 121.4701},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_recovered.status_code, 200)

    # 82. Open-Meteo UTC Alignment, Archive Cutoff, Multi-Hour Matching, Calm Gate, 4-Case display_line & v5 Visual Compat
    def test_82_open_meteo_utc_multihour_calm_gate_4case_display_line_and_v5_visual_compat(self) -> None:
        # 1. Forecast vs archive routing + explicit GMT timezone + UTC date normalization (no +8h date shift)
        captured_calls: list[tuple[str, dict[str, Any]]] = []

        async def _capture_meteo(url: str, params: dict[str, Any], *, timeout: float = 3.0) -> dict[str, Any] | None:
            captured_calls.append((url, dict(params)))
            return {
                "utc_offset_seconds": 0,
                "hourly": {
                    "time": ["2026-12-15T00:00", "2026-12-15T01:00"],
                    "wind_speed_10m": [15.0, 16.0],
                    "wind_direction_10m": [45.0, 45.0],
                    "temperature_2m": [14.0, 14.2],
                },
            }

        now_utc = datetime(2026, 12, 18, 12, 0, 0, tzinfo=timezone.utc)
        # Recent ride (3 days ago, given in UTC+8 local tz -> 2026-12-15T00:00Z) must hit forecast past_days=7 & GMT
        recent_cst = datetime(2026, 12, 15, 8, 0, 0, tzinfo=timezone(timedelta(hours=8)))
        server_main._clear_weather_wind_caches()
        with mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_capture_meteo):
            recent_samples = asyncio.run(
                server_main._fetch_open_meteo_historical_hourly_wind(
                    31.23, 121.47, recent_cst, recent_cst + timedelta(hours=1), now_utc=now_utc
                )
            )
        self.assertIsNotNone(recent_samples)
        self.assertEqual(len(captured_calls), 1)
        self.assertEqual(captured_calls[0][0], server_main.OPEN_METEO_FORECAST_URL)
        self.assertEqual(captured_calls[0][1]["past_days"], 7)
        self.assertEqual(captured_calls[0][1]["timezone"], "GMT")
        self.assertEqual(recent_samples[0]["ts"], datetime(2026, 12, 15, 0, 0, tzinfo=timezone.utc))

        # Older ride (> 6 days ago, e.g. 10 days ago at 00:30+08 -> previous UTC date 2026-12-07) must hit archive with UTC date
        captured_calls.clear()
        old_cst = datetime(2026, 12, 8, 0, 30, 0, tzinfo=timezone(timedelta(hours=8)))
        server_main._clear_weather_wind_caches()
        with mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_capture_meteo):
            _ = asyncio.run(
                server_main._fetch_open_meteo_historical_hourly_wind(
                    31.23, 121.47, old_cst, old_cst + timedelta(hours=1), now_utc=now_utc
                )
            )
        self.assertEqual(captured_calls[0][0], server_main.OPEN_METEO_ARCHIVE_URL)
        self.assertEqual(captured_calls[0][1]["start_date"], "2026-12-07")
        self.assertEqual(captured_calls[0][1]["end_date"], "2026-12-07")
        self.assertEqual(captured_calls[0][1]["timezone"], "GMT")

        # Defensive UTC offset recovery: if naive hourly.time carries non-zero utc_offset_seconds (+28800), shift to true UTC
        async def _local_offset_meteo(url: str, params: dict[str, Any], *, timeout: float = 3.0) -> dict[str, Any] | None:
            return {
                "utc_offset_seconds": 28800,
                "hourly": {
                    "time": ["2026-12-15T16:00"],
                    "wind_speed_10m": [16.0],
                    "wind_direction_10m": [45.0],
                    "temperature_2m": [14.0],
                },
            }

        server_main._clear_weather_wind_caches()
        with mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_local_offset_meteo):
            shifted = asyncio.run(
                server_main._fetch_open_meteo_historical_hourly_wind(
                    31.23,
                    121.47,
                    datetime(2026, 12, 15, 8, 0, tzinfo=timezone.utc),
                    datetime(2026, 12, 15, 9, 0, tzinfo=timezone.utc),
                    now_utc=now_utc,
                )
            )
        self.assertIsNotNone(shifted)
        self.assertEqual(shifted[0]["ts"], datetime(2026, 12, 15, 8, 0, tzinfo=timezone.utc))

        # 2. Multi-hour per-segment matching (4-hour straight North ride: hours 0-1 North wind, hours 2-3 South wind)
        base_dt = datetime(2026, 12, 15, 6, 0, 0, tzinfo=timezone.utc)
        multi_raw: list[dict[str, Any]] = []
        lat, lon, dist = 31.0, 121.47, 0.0
        for h in range(4):
            seg_base = base_dt + timedelta(hours=h, minutes=10)
            for step in range(10):
                if h > 0 or step > 0:
                    prev_lat = lat
                    lat += 0.0005  # ~55.6m per 10s = 5.56 m/s heading North (0°)
                    dist += server_main._haversine_meters(prev_lat, lon, lat, lon)
                multi_raw.append(
                    {
                        "timestamp": _iso(seg_base + timedelta(seconds=step * 10)),
                        "latitude": lat,
                        "longitude": lon,
                        "altitude": 10.0,
                        "speed": 6.0,
                        "distanceFromStart": dist,
                    }
                )
        multi_hourly = [
            {"ts": base_dt + timedelta(hours=0), "wind_speed_kmh": 16.0, "wind_from_deg": 0.0, "temperature_c": 14.0},
            {"ts": base_dt + timedelta(hours=1), "wind_speed_kmh": 16.0, "wind_from_deg": 0.0, "temperature_c": 14.0},
            {"ts": base_dt + timedelta(hours=2), "wind_speed_kmh": 16.0, "wind_from_deg": 180.0, "temperature_c": 14.0},
            {"ts": base_dt + timedelta(hours=3), "wind_speed_kmh": 16.0, "wind_from_deg": 180.0, "temperature_c": 14.0},
        ]
        w_multi = server_main._compute_ride_weather_wind_context(
            server_main._sanitize_track_points(multi_raw), multi_hourly
        )
        self.assertIsNotNone(w_multi)
        self.assertFalse(w_multi["is_calm"])
        self.assertEqual(w_multi["headwind_pct"], 50)
        self.assertEqual(w_multi["tailwind_pct"], 50)
        self.assertEqual(w_multi["first_half_dominant"], "逆风")
        self.assertEqual(w_multi["second_half_dominant"], "顺风")
        self.assertEqual(w_multi["exposure_summary"], "去程逆风，返程顺风")

        # Helper to build directional tracks at base_dt
        def _make_track(legs: list[tuple[float, float, int]]) -> list[dict[str, Any]]:
            raw_pts: list[dict[str, Any]] = []
            c_lat, c_lon, c_dist, sec = 31.23, 121.47, 0.0, 0
            raw_pts.append(
                {
                    "timestamp": _iso(base_dt),
                    "latitude": c_lat,
                    "longitude": c_lon,
                    "altitude": 10.0,
                    "horizontalAccuracy": 4.0,
                    "speed": 8.0,
                    "distanceFromStart": 0.0,
                }
            )
            for dlat, dlon, steps in legs:
                for _ in range(steps):
                    sec += 5
                    p_lat, p_lon = c_lat, c_lon
                    c_lat += dlat
                    c_lon += dlon
                    c_dist += server_main._haversine_meters(p_lat, p_lon, c_lat, c_lon)
                    raw_pts.append(
                        {
                            "timestamp": _iso(base_dt + timedelta(seconds=sec)),
                            "latitude": c_lat,
                            "longitude": c_lon,
                            "altitude": 10.0,
                            "horizontalAccuracy": 4.0,
                            "speed": 8.0,
                            "distanceFromStart": c_dist,
                        }
                    )
            return raw_pts

        # 3. Case 1: Calm gate (< 8.0 km/h) strips exposure claims & formats clean "微风 X km/h"
        north_pts = server_main._sanitize_track_points(_make_track([(0.0004, 0.0, 20)]))
        w_calm = server_main._compute_ride_weather_wind_context(
            north_pts,
            [{"ts": base_dt, "wind_speed_kmh": 4.2, "wind_from_deg": 45.0, "temperature_c": 14.1}],
        )
        self.assertIsNotNone(w_calm)
        self.assertTrue(w_calm["is_calm"])
        self.assertEqual(w_calm["display_line"], "14°C · 微风 4 km/h")
        for omitted_key in ("headwind_pct", "tailwind_pct", "crosswind_pct", "first_half_dominant", "second_half_dominant", "exposure_summary"):
            self.assertNotIn(omitted_key, w_calm)

        w_calm_no_temp = server_main._compute_ride_weather_wind_context(
            north_pts,
            [{"ts": base_dt, "wind_speed_kmh": 7.9, "wind_from_deg": 45.0, "temperature_c": None}],
        )
        self.assertIsNotNone(w_calm_no_temp)
        self.assertTrue(w_calm_no_temp["is_calm"])
        self.assertEqual(w_calm_no_temp["display_line"], "微风 8 km/h")

        # 4. Case 2: Outbound/return reversal (both directions) with NE 16 km/h wind (45°)
        ne_hourly = [{"ts": base_dt, "wind_speed_kmh": 16.0, "wind_from_deg": 45.0, "temperature_c": 14.0}]
        # NE outbound (heading ~45°, headwind) -> SW return (heading ~225°, tailwind)
        ob_head_tail = server_main._sanitize_track_points(_make_track([(0.0003, 0.00035, 20), (-0.0003, -0.00035, 20)]))
        w_rev1 = server_main._compute_ride_weather_wind_context(ob_head_tail, ne_hourly)
        self.assertIsNotNone(w_rev1)
        self.assertFalse(w_rev1["is_calm"])
        self.assertEqual(w_rev1["display_line"], "14°C · 东北风 16 km/h · 去程逆风，返程顺风")

        # SW outbound (tailwind) -> NE return (headwind)
        ob_tail_head = server_main._sanitize_track_points(_make_track([(-0.0003, -0.00035, 20), (0.0003, 0.00035, 20)]))
        w_rev2 = server_main._compute_ride_weather_wind_context(ob_tail_head, ne_hourly)
        self.assertIsNotNone(w_rev2)
        self.assertEqual(w_rev2["display_line"], "14°C · 东北风 16 km/h · 去程顺风，返程逆风")

        # 5. Case 3: Single dominant direction (>= 55% overall headwind or tailwind)
        # 17 NE steps (headwind ~68%) + 8 NW steps (crosswind ~32%) -> ~68% headwind
        dom_head = server_main._sanitize_track_points(_make_track([(0.0003, 0.00035, 17), (0.0003, -0.00035, 8)]))
        w_dom_head = server_main._compute_ride_weather_wind_context(dom_head, ne_hourly)
        self.assertIsNotNone(w_dom_head)
        self.assertEqual(w_dom_head["headwind_pct"], 68)
        self.assertEqual(w_dom_head["display_line"], "14°C · 东北风 16 km/h · 逆风为主 68%")

        dom_tail = server_main._sanitize_track_points(_make_track([(-0.0003, -0.00035, 17), (0.0003, -0.00035, 8)]))
        w_dom_tail = server_main._compute_ride_weather_wind_context(dom_tail, ne_hourly)
        self.assertIsNotNone(w_dom_tail)
        self.assertEqual(w_dom_tail["tailwind_pct"], 68)
        self.assertEqual(w_dom_tail["display_line"], "14°C · 东北风 16 km/h · 顺风为主 68%")

        # 6. Case 4: Balanced square loop (25% headwind, 25% tailwind, 50% crosswind) -> clean no-suffix display_line
        loop_pts = server_main._sanitize_track_points(
            _make_track(
                [
                    (0.0003, 0.00035, 10),   # NE headwind
                    (0.0003, -0.00035, 10),  # NW crosswind
                    (-0.0003, -0.00035, 10), # SW tailwind
                    (-0.0003, 0.00035, 10),  # SE crosswind
                ]
            )
        )
        w_loop = server_main._compute_ride_weather_wind_context(loop_pts, ne_hourly)
        self.assertIsNotNone(w_loop)
        self.assertFalse(w_loop["is_calm"])
        self.assertNotIn("exposure_summary", w_loop)
        self.assertEqual(w_loop["display_line"], "14°C · 东北风 16 km/h")

        # 7. End-to-end v5 visual.weather_wind persistence + backwards-compatible legacy v5 cache decoding
        ride_id = self._upload_ride(
            self.USER_A,
            _make_ride_payload(
                title="风况可视化兼容测试",
                start_dt=base_dt,
                track_points=_make_track([(0.0003, 0.00035, 20), (-0.0003, -0.00035, 20)]),
            ),
        )
        os.environ["LLM_API_KEY"] = "test-dummy-llm-key"

        async def _stub_llm(features: dict[str, Any]) -> tuple[dict[str, Any], str]:
            return _make_v4_llm_report(), "glm-4.7-flash"

        async def _ok_ne_meteo(url: str, params: dict[str, Any], *, timeout: float = 3.0) -> dict[str, Any] | None:
            return {
                "utc_offset_seconds": 0,
                "hourly": {
                    "time": ["2026-12-15T06:00"],
                    "wind_speed_10m": [16.0],
                    "wind_direction_10m": [45.0],
                    "temperature_2m": [14.0],
                },
            }

        server_main._clear_weather_wind_caches()
        with (
            mock.patch.object(server_main, "generate_ride_analysis_with_llm", side_effect=_stub_llm),
            mock.patch.object(server_main, "_open_meteo_get_json", side_effect=_ok_ne_meteo),
        ):
            r_fresh = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                params={"force": "true"},
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_fresh.status_code, 200, r_fresh.text)
            b_fresh = r_fresh.json()
            self.assertEqual(b_fresh["schemaVersion"], 5)
            self.assertEqual(
                b_fresh["visual"]["weather_wind"],
                {
                    "display_line": "14°C · 东北风 16 km/h · 去程逆风，返程顺风",
                    "is_calm": False,
                    "wind_speed_kmh": 16.0,
                    "cardinal_zh": "东北风",
                    "temperature_c": 14.0,
                },
            )

            # Cached hit preserves visual.weather_wind identically
            r_cached = self.client.get(
                f"/api/rides/{ride_id}/analysis",
                headers=self._sync_headers(self.USER_A),
            )
            self.assertEqual(r_cached.status_code, 200)
            self.assertTrue(r_cached.json()["cached"])
            self.assertEqual(r_cached.json()["visual"]["weather_wind"], b_fresh["visual"]["weather_wind"])

        # Legacy cached v5 SQLite row without visual.weather_wind still decodes cleanly as None
        paths = server_main.get_user_storage_paths(self.USER_A)
        with server_main.get_user_db(paths) as conn:
            row = conn.execute("SELECT report_json FROM ride_ai_reports WHERE ride_id = ?;", (ride_id,)).fetchone()
            legacy_obj = json.loads(str(row["report_json"]))
            legacy_obj["visual"].pop("weather_wind", None)
            conn.execute(
                "UPDATE ride_ai_reports SET report_json = ? WHERE ride_id = ?;",
                (json.dumps(legacy_obj, ensure_ascii=False), ride_id),
            )
            conn.commit()
        r_legacy_v5 = self.client.get(
            f"/api/rides/{ride_id}/analysis",
            headers=self._sync_headers(self.USER_A),
        )
        self.assertEqual(r_legacy_v5.status_code, 200, r_legacy_v5.text)
        self.assertTrue(r_legacy_v5.json()["cached"])
        self.assertEqual(r_legacy_v5.json()["schemaVersion"], 5)
        self.assertIsNone(r_legacy_v5.json()["visual"]["weather_wind"])

        # 8. Sharpened CYCLING_COACH_SYSTEM_PROMPT invariants
        prompt = server_main.CYCLING_COACH_SYSTEM_PROMPT
        self.assertLess(len(prompt), 2700)
        self.assertIn("is_calm", prompt)
        self.assertIn("elevation_gain_m >= 80", prompt)


if __name__ == "__main__":
    unittest.main()
