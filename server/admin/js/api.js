/**
 * VeloPro Web Admin — 管理接口客户端（完全基于 HttpOnly Session Cookie，严禁前端持有任何密钥）
 */

let unauthorizedHandler = null;

export function setUnauthorizedHandler(fn) {
  unauthorizedHandler = fn;
}

export class ApiError extends Error {
  constructor(status, message, detail = null) {
    super(message);
    this.status = status;
    this.detail = detail;
  }
}

async function request(path, options = {}) {
  const { method = "GET", json, body, skipAuthRedirect = false, signal } = options;
  const normalizedMethod = String(method || "GET").toUpperCase();
  const headers = new Headers(options.headers || {});
  if (["POST", "PUT", "PATCH", "DELETE"].includes(normalizedMethod)) {
    headers.set("X-Requested-With", "VeloProAdmin");
  }
  let reqBody = body;
  if (json !== undefined) {
    headers.set("Content-Type", "application/json");
    reqBody = JSON.stringify(json);
  }

  const res = await fetch(path, {
    method: normalizedMethod,
    headers,
    body: reqBody,
    credentials: "same-origin",
    signal,
  });

  if (res.status === 401 && !skipAuthRedirect && unauthorizedHandler) {
    unauthorizedHandler();
  }

  const ct = res.headers.get("content-type") || "";
  let data = null;
  if (ct.includes("application/json")) {
    try {
      data = await res.json();
    } catch (_) {
      data = null;
    }
  } else {
    data = await res.text();
  }

  if (!res.ok) {
    const msg =
      (data && typeof data === "object" && (data.detail || data.message)) ||
      (typeof data === "string" && data.trim()) ||
      `请求失败 (${res.status})`;
    throw new ApiError(res.status, String(msg), data);
  }

  return data;
}

const ADMIN_BASE = "/api/admin";

function userPath(userId, suffix = "") {
  return `${ADMIN_BASE}/users/${encodeURIComponent(userId)}${suffix}`;
}

function ridePath(userId, rideId, suffix = "") {
  return `${userPath(userId, "/rides")}/${encodeURIComponent(rideId)}${suffix}`;
}

export const api = {
  getSession() {
    return request(`${ADMIN_BASE}/session`, { skipAuthRedirect: true });
  },

  login(password) {
    return request(`${ADMIN_BASE}/login`, {
      method: "POST",
      json: { password },
      skipAuthRedirect: true,
    });
  },

  logout() {
    return request(`${ADMIN_BASE}/logout`, {
      method: "POST",
      skipAuthRedirect: true,
    });
  },

  listUsers() {
    return request(`${ADMIN_BASE}/users`);
  },

  getUser(userId) {
    return request(userPath(userId));
  },

  patchUser(userId, payload) {
    return request(userPath(userId), { method: "PATCH", json: payload });
  },

  clearIgnoredHealthKit(userId) {
    return request(userPath(userId, "/ignored-healthkit"), { method: "DELETE" });
  },

  deleteUser(userId) {
    return request(userPath(userId), { method: "DELETE" });
  },

  listUserRides(userId, params = {}, requestOptions = {}) {
    const qs = new URLSearchParams();
    for (const [k, v] of Object.entries(params)) {
      if (v !== undefined && v !== null && String(v).trim() !== "") {
        qs.set(k, String(v).trim());
      }
    }
    const queryStr = qs.toString();
    return request(
      userPath(userId, `/rides${queryStr ? `?${queryStr}` : ""}`),
      requestOptions
    );
  },

  getRideDetail(userId, rideId, maxPoints = 1200, requestOptions = {}) {
    return request(ridePath(userId, rideId, `?max_points=${maxPoints}`), requestOptions);
  },

  patchRide(userId, rideId, payload) {
    return request(ridePath(userId, rideId), { method: "PATCH", json: payload });
  },

  deleteRide(userId, rideId, recordTombstone = true) {
    return request(
      ridePath(userId, rideId, `?record_tombstone=${recordTombstone ? "true" : "false"}`),
      { method: "DELETE" }
    );
  },

  copyRide(payload) {
    return request(`${ADMIN_BASE}/rides/copy`, { method: "POST", json: payload });
  },

  mergeRides(userId, payload) {
    return request(userPath(userId, "/rides/merge"), { method: "POST", json: payload });
  },

  cropRide(userId, rideId, startIndex, endIndex) {
    return request(ridePath(userId, rideId, "/crop"), {
      method: "POST",
      json: { startIndex, endIndex },
    });
  },

  importGpx(userId, file) {
    const form = new FormData();
    form.append("file", file, file.name);
    return request(userPath(userId, "/import-gpx"), { method: "POST", body: form });
  },

  generateRideAnalysis(userId, rideId, force = true) {
    return request(
      ridePath(userId, rideId, `/analysis?force=${force ? "true" : "false"}`),
      { method: "POST" }
    );
  },

  startBatchRegenerateAnalysis({ userId = null, onlyOutdated = true } = {}) {
    return request(`${ADMIN_BASE}/analysis/regenerate-all`, {
      method: "POST",
      json: {
        userId: userId || null,
        onlyOutdated: Boolean(onlyOutdated),
      },
    });
  },

  getBatchRegenerateStatus() {
    return request(`${ADMIN_BASE}/analysis/regenerate-status`);
  },

  getSystemStatus() {
    return request(`${ADMIN_BASE}/system`);
  },

  gpxDownloadUrl(userId, rideId) {
    return ridePath(userId, rideId, "/gpx");
  },

  backupDownloadUrl(userId, filename) {
    return userPath(userId, `/backups/${encodeURIComponent(filename)}`);
  },
};
