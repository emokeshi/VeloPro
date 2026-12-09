from __future__ import annotations

import gzip
import importlib
import json
import os
import plistlib
import sqlite3
import struct
import sys
import tempfile
import unittest
import uuid
import xml.etree.ElementTree as ET
import zipfile
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

from fastapi.testclient import TestClient

SERVER_DIR = Path(__file__).resolve().parent
if str(SERVER_DIR) not in sys.path:
    sys.path.insert(0, str(SERVER_DIR))

import main as server_main  # noqa: E402
import publish_sidestore_release as sidestore_publisher  # noqa: E402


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
            "metric": "148 次/分",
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
                "LLM_API_KEY",
                "LLM_API_BASE",
                "LLM_MODEL",
                "LLM_FALLBACK_MODEL",
                "LLM_REQUEST_TIMEOUT_SECONDS",
                "LLM_MAX_TOKENS",
                "LLM_THINKING_MODE",
                "SIDESTORE_TOKEN",
                "SIDESTORE_PUBLIC_BASE_URL",
            )
        }
        os.environ["VELOPRO_DATA_DIR"] = str(self.data_dir)
        os.environ["VELOPRO_API_KEY"] = self.API_KEY
        os.environ["ADMIN_PASSWORD"] = self.ADMIN_PW
        os.environ["ADMIN_SESSION_SECRET"] = "unit-test-session-secret-xyz"
        os.environ["ADMIN_LOGIN_FAIL_DELAY"] = "0.02"
        for k in (
            "LLM_API_KEY",
            "LLM_API_BASE",
            "LLM_MODEL",
            "LLM_FALLBACK_MODEL",
            "LLM_REQUEST_TIMEOUT_SECONDS",
            "LLM_MAX_TOKENS",
            "LLM_THINKING_MODE",
            "SIDESTORE_TOKEN",
            "SIDESTORE_PUBLIC_BASE_URL",
        ):
            os.environ.pop(k, None)

        # Reset mutable global rate-limit & backup caches between tests
        server_main._admin_login_failures.clear()
        server_main._last_backup_at_by_user.clear()

        self._client_cm = TestClient(server_main.app)
        self.client = self._client_cm.__enter__()

    def tearDown(self) -> None:
        self._client_cm.__exit__(None, None, None)
        for k, v in self._env_backup.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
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

        # Correct password -> 200 + HttpOnly SameSite=Lax cookie (NO plaintext token in JSON body)
        login_res = self.client.post("/api/admin/login", json={"password": self.ADMIN_PW})
        self.assertEqual(login_res.status_code, 200)
        set_cookie_header = login_res.headers.get("set-cookie", "")
        self.assertIn("velopro_admin_session=", set_cookie_header)
        self.assertIn("httponly", set_cookie_header.lower())
        self.assertIn("samesite=lax", set_cookie_header.lower())
        self.assertNotIn("token", login_res.json())
        self.assertTrue(login_res.json()["authenticated"])
        self.assertTrue(login_res.json()["expiresAt"])
        token = login_res.cookies.get(server_main.ADMIN_SESSION_COOKIE_NAME)
        self.assertTrue(token)

        # Cookie auth works
        sess_ok = self.client.get("/api/admin/session")
        self.assertTrue(sess_ok.json()["authenticated"])
        self.assertEqual(sess_ok.json()["authMethod"], "cookie")
        self.assertEqual(self.client.get("/api/admin/users").status_code, 200)

        # Logout clears cookie
        logout_res = self.client.post("/api/admin/logout")
        self.assertEqual(logout_res.status_code, 200)
        self.assertFalse(self.client.get("/api/admin/session").json()["authenticated"])
        self.assertEqual(self.client.get("/api/admin/users").status_code, 401)

        # X-Admin-Token header works
        self.assertEqual(
            self.client.get("/api/admin/users", headers={"X-Admin-Token": token}).status_code,
            200,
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
                "tagColor": "#FC4C02",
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
        with sqlite3.connect(user_db_path) as conn:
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
            self.assertEqual(b1["contextFingerprint"], "mhr=190|rhr=60|rec=none|bike=road")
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
            self.assertEqual(b3["contextFingerprint"], "mhr=190|rhr=60|rec=d24-s140-e108|bike=road")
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
            self.assertEqual(b5["contextFingerprint"], "mhr=196|rhr=52|rec=d24-s140-e108|bike=road")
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
        with sqlite3.connect(paths.db_path) as conn:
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

        with sqlite3.connect(paths.db_path) as conn:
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
        with sqlite3.connect(lpaths.db_path) as conn:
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
        with sqlite3.connect(lpaths.db_path) as conn:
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

        # 3. Concurrent delete between read and DB UPDATE returns 404 (never 500) and leaves no orphan .json.gz
        original_write = server_main.write_tracks_gzip_atomic

        def _delete_during_write(p: server_main.UserStoragePaths, rid: str, pts_models: Any) -> None:
            original_write(p, rid, pts_models)
            with server_main.get_user_db(p) as conn:
                conn.execute("DELETE FROM rides WHERE id = ?;", (rid,))
                conn.commit()

        server_main.write_tracks_gzip_atomic = _delete_during_write
        try:
            race_res = self.client.post(
                f"/api/admin/users/{self.USER_A}/rides/{ride_id}/crop",
                json={"startIndex": 1, "endIndex": 10},
            )
            self.assertEqual(race_res.status_code, 404, race_res.text)
            self.assertFalse(server_main.track_file_path(paths, ride_id).exists())
        finally:
            server_main.write_tracks_gzip_atomic = original_write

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

        self.assertEqual(fp_no_cad, "mhr=190|rhr=58|rec=none|bike=road")
        self.assertEqual(fp_cad_82, "mhr=190|rhr=58|rec=none|bike=road|cad=a82-m104")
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
        with sqlite3.connect(paths.db_path) as conn:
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
        self.assertEqual(server_main.REPORT_SCHEMA_VERSION, 4)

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
            alt = 10.0 + (i * 0.55 if i < 40 else 22.0 + (i - 40) * 0.1)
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

        # Verify Task 2 v4 top-level contract & deterministic visual payload
        self.assertEqual(body["schemaVersion"], 4)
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
                (ride_v4, str(row_v4["updated_at"]), "glm-4.7-flash", v4_cached_json, str(row_v4["updated_at"]), 4, ""),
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

            # Verify DB schema_version upgraded to 4 for ride_v3 and ride_b_missing, while ride_v4 kept original
            with server_main.get_user_db(paths_a) as conn:
                v3_now = conn.execute(
                    "SELECT schema_version, report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (ride_v3,),
                ).fetchone()
                self.assertEqual(int(v3_now["schema_version"]), 4)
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
                self.assertEqual(int(b_now["schema_version"]), 4)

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
                self.assertEqual(int(row_a["schema_version"]), 4)
                self.assertIn("山地90kg", str(row_a["report_json"]))
                self.assertNotIn("公路55kg", str(row_a["report_json"]))

            with server_main.get_user_db(paths_b) as conn_b:
                row_b = conn_b.execute(
                    "SELECT schema_version, report_json FROM ride_ai_reports WHERE ride_id = ?;",
                    (shared_ride_id,),
                ).fetchone()
                self.assertIsNotNone(row_b)
                self.assertEqual(int(row_b["schema_version"]), 4)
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
                self.assertEqual(int(old_row["schema_version"]), 4)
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
        self.assertEqual(server_main.REPORT_SCHEMA_VERSION, 4)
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
        self.assertEqual(legacy_fp, "mhr=190|rhr=55|rec=none|bike=road")

        gear_token = server_main._drivetrain_fingerprint_token(server_main._compute_drivetrain_usage(gear_pts))
        self.assertEqual(gear_token, "s1-g52x17")
        gear_fp = server_main._build_analysis_context_fingerprint(
            profile=profile,
            post_workout_recovery=None,
            gear_token=gear_token,
        )
        self.assertEqual(gear_fp, "mhr=190|rhr=55|rec=none|bike=road|gear=s1-g52x17")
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

    def test_57_sidestore_fail_closed_auth_and_source_manifest(self) -> None:
        sidestore_dir = self.data_dir / "sidestore"
        releases_dir = sidestore_dir / "releases"
        releases_dir.mkdir(parents=True, exist_ok=True)
        (sidestore_dir / "icon.png").write_bytes(b"\x89PNG\r\n\x1a\n" + b"\x00" * 32)
        (releases_dir / "VeloPro-3.1-b32.ipa").write_bytes(b"PK\x03\x04fake-ipa-bytes")
        (sidestore_dir / "releases.json").write_text(
            json.dumps(
                [
                    {
                        "version": "3.1",
                        "buildVersion": "32",
                        "date": "2026-12-10T01:00:00Z",
                        "localizedDescription": "修复权限竞态与补签校验",
                        "filename": "VeloPro-3.1-b32.ipa",
                        "size": 18,
                        "minOSVersion": "26.0",
                        "sha256": "a" * 64,
                    }
                ]
            ),
            encoding="utf-8",
        )

        # 1. Fail-closed 404 when SIDESTORE_TOKEN is unset or blank
        for unset_val in (None, "", "   "):
            if unset_val is None:
                os.environ.pop("SIDESTORE_TOKEN", None)
            else:
                os.environ["SIDESTORE_TOKEN"] = unset_val
            for path in (
                "/sidestore/any-token/source.json",
                "/sidestore/any-token/icon.png",
                "/sidestore/any-token/releases/VeloPro-3.1-b32.ipa",
            ):
                res = self.client.get(path)
                self.assertEqual(res.status_code, 404, f"Expected 404 for {path} with token={unset_val!r}")

        # 2. Wrong token returns 404
        os.environ["SIDESTORE_TOKEN"] = "unit-test-sidestore-secret-token"
        for path in (
            "/sidestore/wrong-token/source.json",
            "/sidestore/wrong-token/icon.png",
            "/sidestore/wrong-token/releases/VeloPro-3.1-b32.ipa",
        ):
            res = self.client.get(path)
            self.assertEqual(res.status_code, 404, f"Expected 404 for wrong token on {path}")
            res_head = self.client.head(path)
            self.assertEqual(res_head.status_code, 404, f"Expected HEAD 404 for wrong token on {path}")

        # 3. Valid token with SIDESTORE_PUBLIC_BASE_URL configured
        os.environ["SIDESTORE_PUBLIC_BASE_URL"] = "https://source.example.test/velopro-source/"
        res_src = self.client.get("/sidestore/unit-test-sidestore-secret-token/source.json")
        self.assertEqual(res_src.status_code, 200, res_src.text)
        self.assertEqual(res_src.headers.get("cache-control"), "no-cache, max-age=0")
        body = res_src.json()
        self.assertEqual(body["name"], "VeloPro")
        self.assertEqual(body["identifier"], "com.aaron.velopro.source")
        self.assertIsInstance(body.get("subtitle"), str)
        self.assertTrue(body["subtitle"].strip())
        self.assertIsInstance(body.get("description"), str)
        self.assertTrue(body["description"].strip())
        self.assertEqual(body["tintColor"], "#FC4C02")
        self.assertEqual(
            body["sourceURL"],
            "https://source.example.test/velopro-source/unit-test-sidestore-secret-token/source.json",
        )
        self.assertEqual(
            body["iconURL"],
            "https://source.example.test/velopro-source/unit-test-sidestore-secret-token/icon.png",
        )
        self.assertEqual(len(body["apps"]), 1)
        app_entry = body["apps"][0]
        self.assertEqual(app_entry["bundleIdentifier"], "com.aaron.VeloPro")
        self.assertIsInstance(app_entry.get("subtitle"), str)
        self.assertTrue(app_entry["subtitle"].strip())
        self.assertIsInstance(app_entry.get("localizedDescription"), str)
        self.assertTrue(app_entry["localizedDescription"].strip())
        self.assertIn("com.apple.developer.healthkit", app_entry["appPermissions"]["entitlements"])
        privacy_map = app_entry["appPermissions"]["privacy"]
        self.assertIsInstance(privacy_map, dict)
        self.assertGreaterEqual(len(privacy_map), 1)
        for priv_key, priv_desc in privacy_map.items():
            self.assertIsInstance(priv_desc, str)
            self.assertTrue(priv_desc.strip(), f"Empty privacy description for {priv_key}")
        self.assertEqual(len(app_entry["versions"]), 1)
        ver = app_entry["versions"][0]
        self.assertEqual(ver["version"], "3.1")
        self.assertEqual(ver["buildVersion"], "32")
        self.assertEqual(ver["date"], "2026-12-10T01:00:00Z")
        self.assertEqual(ver["localizedDescription"], "修复权限竞态与补签校验")
        self.assertEqual(ver["size"], 18)
        self.assertEqual(ver["minOSVersion"], "26.0")
        self.assertEqual(ver["sha256"], "a" * 64)
        self.assertEqual(
            ver["downloadURL"],
            "https://source.example.test/velopro-source/unit-test-sidestore-secret-token/releases/VeloPro-3.1-b32.ipa",
        )
        # Top-level AltStore/SideStore compatibility fields must mirror versions[0]
        self.assertEqual(app_entry["version"], ver["version"])
        self.assertEqual(app_entry["versionDate"], ver["date"])
        self.assertEqual(app_entry["versionDescription"], ver["localizedDescription"])
        self.assertEqual(app_entry["downloadURL"], ver["downloadURL"])
        self.assertEqual(app_entry["size"], ver["size"])

        res_src_head = self.client.head("/sidestore/unit-test-sidestore-secret-token/source.json")
        self.assertEqual(res_src_head.status_code, 200)
        self.assertEqual(res_src_head.headers.get("cache-control"), "no-cache, max-age=0")
        self.assertEqual(int(res_src_head.headers.get("content-length", "0")), len(res_src.content))

        # 4. Fallback to X-Forwarded-Proto + Host + /sidestore when SIDESTORE_PUBLIC_BASE_URL is unset
        os.environ.pop("SIDESTORE_PUBLIC_BASE_URL", None)
        res_fallback = self.client.get(
            "/sidestore/unit-test-sidestore-secret-token/source.json",
            headers={"X-Forwarded-Proto": "https", "Host": "proxy.example.test"},
        )
        self.assertEqual(res_fallback.status_code, 200, res_fallback.text)
        fb = res_fallback.json()
        self.assertEqual(
            fb["sourceURL"],
            "https://proxy.example.test/sidestore/unit-test-sidestore-secret-token/source.json",
        )
        self.assertEqual(
            fb["apps"][0]["versions"][0]["downloadURL"],
            "https://proxy.example.test/sidestore/unit-test-sidestore-secret-token/releases/VeloPro-3.1-b32.ipa",
        )

    def test_58_sidestore_icon_ipa_download_and_path_traversal_guard(self) -> None:
        token = "unit-test-sidestore-dl-token"
        os.environ["SIDESTORE_TOKEN"] = token
        sidestore_dir = self.data_dir / "sidestore"
        releases_dir = sidestore_dir / "releases"
        releases_dir.mkdir(parents=True, exist_ok=True)

        # Missing icon & missing release return 404
        self.assertEqual(self.client.get(f"/sidestore/{token}/icon.png").status_code, 404)
        self.assertEqual(self.client.get(f"/sidestore/{token}/releases/VeloPro-9.9-b99.ipa").status_code, 404)

        # Present icon & release succeed with expected media types
        icon_bytes = b"\x89PNG\r\n\x1a\n" + b"\x11" * 24
        ipa_bytes = b"PK\x03\x04velopro-test-archive-payload"
        (sidestore_dir / "icon.png").write_bytes(icon_bytes)
        (releases_dir / "VeloPro-3.1-b32.ipa").write_bytes(ipa_bytes)

        r_icon = self.client.get(f"/sidestore/{token}/icon.png")
        self.assertEqual(r_icon.status_code, 200)
        self.assertEqual(r_icon.headers.get("content-type"), "image/png")
        self.assertEqual(r_icon.content, icon_bytes)

        r_icon_head = self.client.head(f"/sidestore/{token}/icon.png")
        self.assertEqual(r_icon_head.status_code, 200)
        self.assertEqual(int(r_icon_head.headers.get("content-length", "0")), len(icon_bytes))

        r_ipa = self.client.get(f"/sidestore/{token}/releases/VeloPro-3.1-b32.ipa")
        self.assertEqual(r_ipa.status_code, 200)
        self.assertEqual(r_ipa.headers.get("content-type"), "application/octet-stream")
        self.assertEqual(r_ipa.headers.get("cache-control"), "public, max-age=31536000, immutable")
        self.assertEqual(r_ipa.content, ipa_bytes)

        r_ipa_head = self.client.head(f"/sidestore/{token}/releases/VeloPro-3.1-b32.ipa")
        self.assertEqual(r_ipa_head.status_code, 200)
        self.assertEqual(r_ipa_head.headers.get("content-type"), "application/octet-stream")
        self.assertEqual(r_ipa_head.headers.get("cache-control"), "public, max-age=31536000, immutable")
        self.assertEqual(int(r_ipa_head.headers.get("content-length", "0")), len(ipa_bytes))

        # Path traversal, non-.ipa, double-dot, and symlink escape must all be blocked
        outside_secret = sidestore_dir / "secret.ipa"
        outside_secret.write_bytes(b"SECRET")
        escape_link = releases_dir / "escape.ipa"
        escape_link.symlink_to(outside_secret)

        for bad_path in (
            f"/sidestore/{token}/releases/releases.json",
            f"/sidestore/{token}/releases/..%2Fsecret.ipa",
            f"/sidestore/{token}/releases/a..b.ipa",
            f"/sidestore/{token}/releases/escape.ipa",
            f"/sidestore/{token}/releases/../secret.ipa",
            f"/sidestore/{token}/releases/../releases.json",
        ):
            r_bad = self.client.get(bad_path)
            self.assertIn(r_bad.status_code, (400, 404), f"Expected 400/404 for {bad_path}, got {r_bad.status_code}")

        # Direct handler call also rejects raw '../' traversal strings
        with self.assertRaises(server_main.HTTPException) as ctx:
            server_main.serve_sidestore_release_ipa(token, "../secret.ipa")
        self.assertEqual(ctx.exception.status_code, 400)

    def test_59_sidestore_publisher_ipa_metadata_icon_and_manifest_merge(self) -> None:
        # 1. Synthetic IPA metadata parsing (Info.plist + size + sha256)
        synth_ipa = self.data_dir / "VeloPro-test.ipa"
        plist_payload = plistlib.dumps(
            {
                "CFBundleShortVersionString": "3.2",
                "CFBundleVersion": "35",
                "MinimumOSVersion": "26.0",
            }
        )
        with zipfile.ZipFile(synth_ipa, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("Payload/VeloPro.app/Info.plist", plist_payload)
            zf.writestr("Payload/VeloPro.app/VeloPro", b"fake-binary")

        meta = sidestore_publisher.extract_ipa_metadata(
            synth_ipa,
            notes="新增 SideStore 私有源分发",
            release_date="2026-12-10T02:00:00Z",
        )
        self.assertEqual(meta["version"], "3.2")
        self.assertEqual(meta["buildVersion"], "35")
        self.assertEqual(meta["minOSVersion"], "26.0")
        self.assertEqual(meta["filename"], "VeloPro-3.2-b35.ipa")
        self.assertEqual(meta["size"], synth_ipa.stat().st_size)
        self.assertEqual(len(meta["sha256"]), 64)
        self.assertEqual(meta["localizedDescription"], "新增 SideStore 私有源分发")

        default_meta = sidestore_publisher.extract_ipa_metadata(synth_ipa, notes="   ")
        self.assertIsInstance(default_meta["localizedDescription"], str)
        self.assertTrue(default_meta["localizedDescription"].strip())

        # Missing Info.plist raises ValueError
        bad_ipa = self.data_dir / "bad.ipa"
        with zipfile.ZipFile(bad_ipa, "w") as zf:
            zf.writestr("Payload/Other.app/Info.plist", plist_payload)
        with self.assertRaises(ValueError):
            sidestore_publisher.extract_ipa_metadata(bad_ipa)

        # 2. Manifest merge: dedupe by (version, buildVersion), sort newest-first, prune beyond keep
        existing = [
            {"version": "3.0", "buildVersion": "30", "date": "2026-12-01T00:00:00Z", "filename": "VeloPro-3.0-b30.ipa"},
            {"version": "3.1", "buildVersion": "31", "date": "2026-12-05T00:00:00Z", "filename": "VeloPro-3.1-b31.ipa"},
            {"version": "3.1", "buildVersion": "32", "date": "2026-12-08T00:00:00Z", "filename": "VeloPro-3.1-b32.ipa"},
            {"version": "3.2", "buildVersion": "35", "date": "2026-12-09T00:00:00Z", "filename": "VeloPro-3.2-b35.ipa", "localizedDescription": "旧说明"},
        ]
        kept, pruned = sidestore_publisher.merge_release_manifest(existing, meta, keep=3)
        self.assertEqual([(r["version"], r["buildVersion"]) for r in kept], [("3.2", "35"), ("3.1", "32"), ("3.1", "31")])
        self.assertEqual(kept[0]["localizedDescription"], "新增 SideStore 私有源分发")
        self.assertEqual(pruned, ["VeloPro-3.0-b30.ipa"])

        # 3. Largest PNG icon selector
        icon_dir = self.data_dir / "icons"
        icon_dir.mkdir(parents=True, exist_ok=True)
        for name, w, h in (("small.png", 120, 120), ("large.png", 1024, 1024), ("mid.png", 512, 512)):
            ihdr = b"\x89PNG\r\n\x1a\n" + b"\x00\x00\x00\x0dIHDR" + struct.pack(">II", w, h)
            (icon_dir / name).write_bytes(ihdr)
        picked = sidestore_publisher.find_largest_app_icon(icon_dir)
        self.assertIsNotNone(picked)
        self.assertEqual(picked.name, "large.png")

    def test_60_sidestore_external_https_download_url_and_protocol_guard(self) -> None:
        token = "unit-test-sidestore-cos-token"
        os.environ["SIDESTORE_TOKEN"] = token
        os.environ["SIDESTORE_PUBLIC_BASE_URL"] = "https://source.example.test/sidestore"

        sidestore_dir = self.data_dir / "sidestore"
        sidestore_dir.mkdir(parents=True, exist_ok=True)
        external_cos_url = "https://dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com/velopro-releases/VeloPro-3.2-b35.ipa"
        (sidestore_dir / "releases.json").write_text(
            json.dumps(
                [
                    {
                        "version": "3.2",
                        "buildVersion": "35",
                        "date": "2026-12-10T03:00:00Z",
                        "localizedDescription": "高速下载测试版本",
                        "filename": "VeloPro-3.2-b35.ipa",
                        "downloadURL": external_cos_url,
                        "size": 45000000,
                        "minOSVersion": "26.0",
                        "sha256": "b" * 64,
                    },
                    {
                        "version": "3.1.2",
                        "buildVersion": "34",
                        "date": "2026-12-10T02:00:00Z",
                        "localizedDescription": "非 HTTPS 链接回退测试",
                        "filename": "VeloPro-3.1.2-b34.ipa",
                        "downloadURL": "http://insecure.example.test/VeloPro-3.1.2-b34.ipa",
                        "size": 1024,
                        "minOSVersion": "26.0",
                        "sha256": "c" * 64,
                    },
                    {
                        "version": "3.1.1",
                        "buildVersion": "33",
                        "date": "2026-12-10T01:30:00Z",
                        "localizedDescription": "非法协议注入拦截测试",
                        "filename": "VeloPro-3.1.1-b33.ipa",
                        "downloadURL": "javascript:alert(1)",
                        "size": 1024,
                        "minOSVersion": "26.0",
                        "sha256": "d" * 64,
                    },
                    {
                        "version": "3.1",
                        "buildVersion": "32",
                        "date": "2026-12-10T01:00:00Z",
                        "localizedDescription": "旧清单无外部链接兼容测试",
                        "filename": "VeloPro-3.1-b32.ipa",
                        "size": 1024,
                        "minOSVersion": "26.0",
                        "sha256": "e" * 64,
                    },
                ]
            ),
            encoding="utf-8",
        )

        res = self.client.get(f"/sidestore/{token}/source.json")
        self.assertEqual(res.status_code, 200, res.text)
        body = res.json()
        app_entry = body["apps"][0]
        versions = app_entry["versions"]
        self.assertEqual(len(versions), 4)

        # Latest entry uses validated external HTTPS downloadURL and mirrors to apps[0].downloadURL
        self.assertEqual(versions[0]["downloadURL"], external_cos_url)
        self.assertEqual(app_entry["downloadURL"], external_cos_url)

        # Non-https, javascript:, and missing downloadURL all safely fall back to local /releases/{filename}
        expected_prefix = f"https://source.example.test/sidestore/{token}/releases"
        self.assertEqual(versions[1]["downloadURL"], f"{expected_prefix}/VeloPro-3.1.2-b34.ipa")
        self.assertEqual(versions[2]["downloadURL"], f"{expected_prefix}/VeloPro-3.1.1-b33.ipa")
        self.assertEqual(versions[3]["downloadURL"], f"{expected_prefix}/VeloPro-3.1-b32.ipa")

    def test_61_sidestore_cos_env_v5_signature_url_and_dry_run(self) -> None:
        import io
        from contextlib import redirect_stdout
        from unittest import mock

        dummy_secret_id = "FAKE_COS_SECRET_ID_UNIT_TEST"
        dummy_secret_key = "FAKE_COS_SECRET_KEY_UNIT_TEST"
        cos_env_file = self.data_dir / "cos.env"
        cos_env_file.write_text(
            "\n".join(
                [
                    "# Dummy COS config for unit testing only",
                    f'export COS_SECRET_ID="{dummy_secret_id}"',
                    f"COS_SECRET_KEY='{dummy_secret_key}'",
                    "COS_BUCKET=dummy-bucket-1250000000",
                    "COS_REGION=ap-shanghai",
                    "COS_PREFIX=/custom-prefix/",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        # 1. Parse .env file and verify default & custom public base URL formatting
        cfg = sidestore_publisher.load_cos_config(cos_env_file, env={})
        self.assertIsNotNone(cfg)
        self.assertEqual(cfg.bucket, "dummy-bucket-1250000000")
        self.assertEqual(cfg.region, "ap-shanghai")
        self.assertEqual(cfg.prefix, "custom-prefix")
        self.assertEqual(cfg.endpoint_host, "dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com")
        self.assertEqual(
            cfg.public_url_for("VeloPro-3.2-b35.ipa"),
            "https://dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com/custom-prefix/VeloPro-3.2-b35.ipa",
        )
        # Repr must never leak credentials
        self.assertNotIn(dummy_secret_id, repr(cfg))
        self.assertNotIn(dummy_secret_key, repr(cfg))

        # Process env overrides file values (including optional COS_PUBLIC_BASE_URL)
        cfg_custom = sidestore_publisher.load_cos_config(
            cos_env_file,
            env={"COS_PUBLIC_BASE_URL": "https://cdn.example.test/"},
        )
        self.assertIsNotNone(cfg_custom)
        self.assertEqual(
            cfg_custom.public_url_for("VeloPro-3.2-b35.ipa"),
            "https://cdn.example.test/custom-prefix/VeloPro-3.2-b35.ipa",
        )

        # Empty config returns None (SCP fallback); partial config raises ValueError without leaking secrets
        self.assertIsNone(sidestore_publisher.load_cos_config(self.data_dir / "missing.env", env={}))
        with self.assertRaises(ValueError) as partial_ctx:
            sidestore_publisher.load_cos_config(
                self.data_dir / "missing.env",
                env={"COS_SECRET_ID": dummy_secret_id, "COS_BUCKET": "dummy-bucket"},
            )
        self.assertNotIn(dummy_secret_id, str(partial_ctx.exception))
        self.assertIn("COS_SECRET_KEY", str(partial_ctx.exception))

        # 2. COS object key extraction for pruning (only matches own bucket/custom domain + prefix)
        self.assertEqual(
            sidestore_publisher.cos_object_key_from_download_url(
                cfg_custom,
                "https://cdn.example.test/custom-prefix/VeloPro-3.1-b32.ipa",
            ),
            "custom-prefix/VeloPro-3.1-b32.ipa",
        )
        self.assertIsNone(
            sidestore_publisher.cos_object_key_from_download_url(
                cfg_custom,
                "https://other-host.example.test/custom-prefix/VeloPro-3.1-b32.ipa",
            )
        )
        self.assertIsNone(
            sidestore_publisher.cos_object_key_from_download_url(
                cfg_custom,
                "https://cdn.example.test/other-prefix/VeloPro-3.1-b32.ipa",
            )
        )

        # 3. COS V5 Authorization header format and deterministic SHA-1 HMAC calculation
        fixed_now = 1700000000
        req_headers = {
            "Host": "dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com",
            "Content-Length": "1234",
            "Content-Type": "application/octet-stream",
            "Cache-Control": "public, max-age=31536000, immutable",
        }
        auth = sidestore_publisher.build_cos_v5_authorization(
            dummy_secret_id,
            dummy_secret_key,
            "PUT",
            "/custom-prefix/VeloPro-3.2-b35.ipa",
            req_headers,
            now=fixed_now,
            expire_seconds=600,
        )
        self.assertTrue(auth.startswith("q-sign-algorithm=sha1&"))
        parts = dict(item.split("=", 1) for item in auth.split("&"))
        self.assertEqual(parts["q-ak"], dummy_secret_id)
        self.assertEqual(parts["q-sign-time"], f"{fixed_now - 60};{fixed_now + 600}")
        self.assertEqual(parts["q-key-time"], f"{fixed_now - 60};{fixed_now + 600}")
        self.assertEqual(parts["q-header-list"], "cache-control;content-length;content-type;host")
        self.assertEqual(parts["q-url-param-list"], "")
        self.assertEqual(len(parts["q-signature"]), 40)
        # Verify deterministic repeatability
        auth_again = sidestore_publisher.build_cos_v5_authorization(
            dummy_secret_id,
            dummy_secret_key,
            "PUT",
            "/custom-prefix/VeloPro-3.2-b35.ipa",
            req_headers,
            now=fixed_now,
            expire_seconds=600,
        )
        self.assertEqual(auth, auth_again)

        # 4. Dry-run mode with COS config vs SCP fallback (no network, no secret leakage)
        synth_ipa = self.data_dir / "VeloPro-dryrun.ipa"
        plist_payload = plistlib.dumps(
            {
                "CFBundleShortVersionString": "3.2",
                "CFBundleVersion": "35",
                "MinimumOSVersion": "26.0",
            }
        )
        with zipfile.ZipFile(synth_ipa, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("Payload/VeloPro.app/Info.plist", plist_payload)
            zf.writestr("Payload/VeloPro.app/VeloPro", b"fake-binary")

        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("COS_")}
        with mock.patch.dict(os.environ, clean_env, clear=True):
            with mock.patch.object(
                sidestore_publisher,
                "verify_ipa_healthkit_entitlement",
                return_value={sidestore_publisher.REQUIRED_HEALTHKIT_ENTITLEMENT: True},
            ):
                cos_buf = io.StringIO()
                with redirect_stdout(cos_buf):
                    rc = sidestore_publisher.main(
                        [
                            "--ipa",
                            str(synth_ipa),
                            "--notes",
                            "优化同步速度。",
                            "--cos-env",
                            str(cos_env_file),
                            "--dry-run",
                        ]
                    )
                self.assertEqual(rc, 0)
                cos_out = cos_buf.getvalue()
                self.assertNotIn(dummy_secret_id, cos_out)
                self.assertNotIn(dummy_secret_key, cos_out)
                cos_summary = json.loads(cos_out)
                self.assertEqual(cos_summary["distributionMode"], "cos")
                self.assertTrue(cos_summary["cosEnabled"])
                expected_url = "https://dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com/custom-prefix/VeloPro-3.2-b35.ipa"
                self.assertEqual(cos_summary["downloadURL"], expected_url)
                self.assertEqual(cos_summary["manifestPreview"][0]["downloadURL"], expected_url)

                scp_buf = io.StringIO()
                with redirect_stdout(scp_buf):
                    rc_scp = sidestore_publisher.main(
                        [
                            "--ipa",
                            str(synth_ipa),
                            "--cos-env",
                            str(self.data_dir / "nonexistent-cos.env"),
                            "--dry-run",
                        ]
                    )
                self.assertEqual(rc_scp, 0)
                scp_summary = json.loads(scp_buf.getvalue())
                self.assertEqual(scp_summary["distributionMode"], "scp")
                self.assertFalse(scp_summary["cosEnabled"])
                self.assertIsNone(scp_summary["downloadURL"])
                self.assertNotIn("downloadURL", scp_summary["manifestPreview"][0])

    def test_62_sidestore_cos_object_suffix_zip_headers_and_pruning(self) -> None:
        import http.client
        import io
        from contextlib import redirect_stdout
        from unittest import mock

        dummy_secret_id = "FAKE_COS_SECRET_ID_SUFFIX_TEST"
        dummy_secret_key = "FAKE_COS_SECRET_KEY_SUFFIX_TEST"
        cos_env_file = self.data_dir / "cos-zip.env"
        cos_env_file.write_text(
            "\n".join(
                [
                    f"COS_SECRET_ID={dummy_secret_id}",
                    f"COS_SECRET_KEY={dummy_secret_key}",
                    "COS_BUCKET=dummy-bucket-1250000000",
                    "COS_REGION=ap-shanghai",
                    "COS_PREFIX=velopro-releases",
                    "COS_OBJECT_SUFFIX=.zip",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        # 1. Load COS_OBJECT_SUFFIX=.zip from .env, validate default .ipa & reject invalid suffixes
        cfg_zip = sidestore_publisher.load_cos_config(cos_env_file, env={})
        self.assertIsNotNone(cfg_zip)
        self.assertEqual(cfg_zip.object_suffix, ".zip")
        self.assertEqual(
            cfg_zip.object_key_for("VeloPro-3.1.1-b33.ipa"),
            "velopro-releases/VeloPro-3.1.1-b33.zip",
        )
        self.assertEqual(
            cfg_zip.public_url_for("VeloPro-3.1.1-b33.ipa"),
            "https://dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com/velopro-releases/VeloPro-3.1.1-b33.zip",
        )

        cfg_cdn_zip = sidestore_publisher.load_cos_config(
            cos_env_file,
            env={"COS_PUBLIC_BASE_URL": "https://cdn.example.test/"},
        )
        self.assertIsNotNone(cfg_cdn_zip)
        self.assertEqual(
            cfg_cdn_zip.public_url_for("VeloPro-3.1.1-b33.ipa"),
            "https://cdn.example.test/velopro-releases/VeloPro-3.1.1-b33.zip",
        )

        # Invalid suffixes are rejected both via load_cos_config and direct CosConfig construction
        for bad_suffix in (".exe", ".dmg", "zip", ".ipa.zip"):
            with self.assertRaises(ValueError):
                sidestore_publisher.load_cos_config(cos_env_file, env={"COS_OBJECT_SUFFIX": bad_suffix})
            with self.assertRaises(ValueError):
                sidestore_publisher.CosConfig(
                    secret_id=dummy_secret_id,
                    secret_key=dummy_secret_key,
                    bucket="dummy-bucket-1250000000",
                    region="ap-shanghai",
                    object_suffix=bad_suffix,
                )

        # 2. PUT headers & upload_file_to_cos include Content-Disposition with .ipa filename and signed .zip path
        synth_ipa = self.data_dir / "VeloPro-3.1.1-b33.ipa"
        plist_payload = plistlib.dumps(
            {
                "CFBundleShortVersionString": "3.1.1",
                "CFBundleVersion": "33",
                "MinimumOSVersion": "26.0",
            }
        )
        with zipfile.ZipFile(synth_ipa, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr("Payload/VeloPro.app/Info.plist", plist_payload)
            zf.writestr("Payload/VeloPro.app/VeloPro", b"fake-binary-bytes")

        captured: dict[str, Any] = {"headers": {}, "body": bytearray()}

        class _FakeResponse:
            status = 200

            def read(self) -> bytes:
                return b""

        class _FakeHTTPSConnection:
            def __init__(self, host: str, timeout: int = 120) -> None:
                captured["host"] = host
                captured["timeout"] = timeout

            def putrequest(self, method: str, url: str, skip_host: bool = False) -> None:
                captured["method"] = method
                captured["url"] = url
                captured["skip_host"] = skip_host

            def putheader(self, header: str, value: str) -> None:
                captured["headers"][header] = value

            def endheaders(self) -> None:
                captured["headers_ended"] = True

            def send(self, data: bytes) -> None:
                captured["body"].extend(data)

            def getresponse(self) -> _FakeResponse:
                return _FakeResponse()

            def close(self) -> None:
                captured["closed"] = True

        with mock.patch.object(http.client, "HTTPSConnection", _FakeHTTPSConnection):
            uploaded_url = sidestore_publisher.upload_file_to_cos(
                cfg_zip,
                synth_ipa,
                "VeloPro-3.1.1-b33.ipa",
            )

        self.assertEqual(
            uploaded_url,
            "https://dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com/velopro-releases/VeloPro-3.1.1-b33.zip",
        )
        self.assertEqual(captured["method"], "PUT")
        self.assertEqual(captured["url"], "/velopro-releases/VeloPro-3.1.1-b33.zip")
        self.assertEqual(
            captured["headers"]["Content-Disposition"],
            'attachment; filename="VeloPro-3.1.1-b33.ipa"',
        )
        self.assertEqual(captured["headers"]["Content-Type"], "application/octet-stream")
        self.assertEqual(captured["headers"]["Content-Length"], str(synth_ipa.stat().st_size))
        self.assertEqual(bytes(captured["body"]), synth_ipa.read_bytes())
        auth_parts = dict(item.split("=", 1) for item in captured["headers"]["Authorization"].split("&"))
        self.assertIn("content-disposition", auth_parts["q-header-list"].split(";"))

        # 3. Pruning strictly uses actual downloadURL under COS_PREFIX (.ipa or .zip), cleans stale same-version .ipa
        base = "https://dummy-bucket-1250000000.cos.ap-shanghai.myqcloud.com"
        self.assertEqual(
            sidestore_publisher.cos_object_key_from_download_url(
                cfg_zip, f"{base}/velopro-releases/VeloPro-3.1.0-b32.ipa"
            ),
            "velopro-releases/VeloPro-3.1.0-b32.ipa",
        )
        self.assertEqual(
            sidestore_publisher.cos_object_key_from_download_url(
                cfg_zip, f"{base}/velopro-releases/VeloPro-3.1.1-b33.zip"
            ),
            "velopro-releases/VeloPro-3.1.1-b33.zip",
        )
        for unsafe_url in (
            f"{base}/other-prefix/VeloPro-3.1.0-b32.zip",
            f"{base}/velopro-releases/VeloPro-3.1.0-b32.exe",
            f"{base}/velopro-releases/nested/VeloPro-3.1.0-b32.zip",
            f"{base}/velopro-releases/../other/VeloPro-3.1.0-b32.zip",
            "https://your-bucket.cos.ap-region.myqcloud.com/velopro-releases/VeloPro-3.1.0-b32.zip",
        ):
            self.assertIsNone(sidestore_publisher.cos_object_key_from_download_url(cfg_zip, unsafe_url))

        existing_releases = [
            {
                "version": "3.1.1",
                "buildVersion": "33",
                "date": "2026-12-10T01:00:00Z",
                "filename": "VeloPro-3.1.1-b33.ipa",
                "downloadURL": f"{base}/velopro-releases/VeloPro-3.1.1-b33.ipa",
            },
            {
                "version": "3.1.0",
                "buildVersion": "32",
                "date": "2026-12-09T01:00:00Z",
                "filename": "VeloPro-3.1.0-b32.ipa",
                "downloadURL": f"{base}/velopro-releases/VeloPro-3.1.0-b32.zip",
            },
            {
                "version": "3.0.9",
                "buildVersion": "31",
                "date": "2026-12-08T01:00:00Z",
                "filename": "VeloPro-3.0.9-b31.ipa",
                "downloadURL": f"{base}/other-dir/VeloPro-3.0.9-b31.ipa",
            },
        ]
        new_entry = {
            "version": "3.1.1",
            "buildVersion": "33",
            "date": "2026-12-10T02:00:00Z",
            "filename": "VeloPro-3.1.1-b33.ipa",
            "downloadURL": f"{base}/velopro-releases/VeloPro-3.1.1-b33.zip",
        }
        kept_releases, pruned_filenames = sidestore_publisher.merge_release_manifest(
            existing_releases,
            new_entry,
            keep=1,
        )
        self.assertEqual(len(kept_releases), 1)
        self.assertEqual(kept_releases[0]["downloadURL"], f"{base}/velopro-releases/VeloPro-3.1.1-b33.zip")
        self.assertEqual(pruned_filenames, ["VeloPro-3.0.9-b31.ipa", "VeloPro-3.1.0-b32.ipa"])

        prunable_cos_keys = sidestore_publisher.collect_prunable_cos_object_keys(
            cfg_zip,
            existing_releases,
            kept_releases,
        )
        # Must delete stale same-version .ipa AND pruned old .zip, while ignoring other-dir/
        self.assertEqual(
            prunable_cos_keys,
            [
                "velopro-releases/VeloPro-3.1.1-b33.ipa",
                "velopro-releases/VeloPro-3.1.0-b32.zip",
            ],
        )

        # 4. Dry-run with COS_OBJECT_SUFFIX=.zip outputs .zip downloadURL while keeping .ipa filename
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("COS_")}
        with mock.patch.dict(os.environ, clean_env, clear=True):
            with mock.patch.object(
                sidestore_publisher,
                "verify_ipa_healthkit_entitlement",
                return_value={sidestore_publisher.REQUIRED_HEALTHKIT_ENTITLEMENT: True},
            ):
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = sidestore_publisher.main(
                        [
                            "--ipa",
                            str(synth_ipa),
                            "--cos-env",
                            str(cos_env_file),
                            "--dry-run",
                        ]
                    )
                self.assertEqual(rc, 0)
                summary = json.loads(buf.getvalue())
                expected_zip_url = f"{base}/velopro-releases/VeloPro-3.1.1-b33.zip"
                self.assertEqual(summary["downloadURL"], expected_zip_url)
                self.assertEqual(summary["remoteTarget"], expected_zip_url)
                self.assertEqual(summary["release"]["filename"], "VeloPro-3.1.1-b33.ipa")
                self.assertEqual(summary["manifestPreview"][0]["downloadURL"], expected_zip_url)


if __name__ == "__main__":
    unittest.main()
