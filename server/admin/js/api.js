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
  const headers = new Headers(options.headers || {});
  let reqBody = body;
  if (json !== undefined) {
    headers.set("Content-Type", "application/json");
    reqBody = JSON.stringify(json);
  }

  const res = await fetch(path, {
    method,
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

export const api = {
  getSession() {
    return request("/api/admin/session", { skipAuthRedirect: true });
  },

  login(password) {
    return request("/api/admin/login", {
      method: "POST",
      json: { password },
      skipAuthRedirect: true,
    });
  },

  logout() {
    return request("/api/admin/logout", {
      method: "POST",
      skipAuthRedirect: true,
    });
  },

  listUsers() {
    return request("/api/admin/users");
  },

  getUser(userId) {
    return request(`/api/admin/users/${encodeURIComponent(userId)}`);
  },

  patchUser(userId, payload) {
    return request(`/api/admin/users/${encodeURIComponent(userId)}`, {
      method: "PATCH",
      json: payload,
    });
  },

  clearIgnoredHealthKit(userId) {
    return request(`/api/admin/users/${encodeURIComponent(userId)}/ignored-healthkit`, {
      method: "DELETE",
    });
  },

  deleteUser(userId) {
    return request(`/api/admin/users/${encodeURIComponent(userId)}`, {
      method: "DELETE",
    });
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
      `/api/admin/users/${encodeURIComponent(userId)}/rides${queryStr ? `?${queryStr}` : ""}`,
      requestOptions
    );
  },

  getRideDetail(userId, rideId, maxPoints = 1200, requestOptions = {}) {
    return request(
      `/api/admin/users/${encodeURIComponent(userId)}/rides/${encodeURIComponent(rideId)}?max_points=${maxPoints}`,
      requestOptions
    );
  },

  patchRide(userId, rideId, payload) {
    return request(
      `/api/admin/users/${encodeURIComponent(userId)}/rides/${encodeURIComponent(rideId)}`,
      { method: "PATCH", json: payload }
    );
  },

  deleteRide(userId, rideId, recordTombstone = true) {
    return request(
      `/api/admin/users/${encodeURIComponent(userId)}/rides/${encodeURIComponent(rideId)}?record_tombstone=${recordTombstone ? "true" : "false"}`,
      { method: "DELETE" }
    );
  },

  copyRide(payload) {
    return request("/api/admin/rides/copy", {
      method: "POST",
      json: payload,
    });
  },

  mergeRides(userId, payload) {
    return request(`/api/admin/users/${encodeURIComponent(userId)}/rides/merge`, {
      method: "POST",
      json: payload,
    });
  },

  cropRide(userId, rideId, startIndex, endIndex) {
    return request(
      `/api/admin/users/${encodeURIComponent(userId)}/rides/${encodeURIComponent(rideId)}/crop`,
      {
        method: "POST",
        json: { startIndex, endIndex },
      }
    );
  },

  importGpx(userId, file) {
    const form = new FormData();
    form.append("file", file, file.name);
    return request(`/api/admin/users/${encodeURIComponent(userId)}/import-gpx`, {
      method: "POST",
      body: form,
    });
  },

  generateRideAnalysis(userId, rideId, force = true) {
    return request(
      `/api/admin/users/${encodeURIComponent(userId)}/rides/${encodeURIComponent(rideId)}/analysis?force=${force ? "true" : "false"}`,
      { method: "POST" }
    );
  },

  startBatchRegenerateAnalysis({ userId = null, onlyOutdated = true } = {}) {
    return request("/api/admin/analysis/regenerate-all", {
      method: "POST",
      json: {
        userId: userId || null,
        onlyOutdated: Boolean(onlyOutdated),
      },
    });
  },

  getBatchRegenerateStatus() {
    return request("/api/admin/analysis/regenerate-status");
  },

  getSystemStatus() {
    return request("/api/admin/system");
  },

  gpxDownloadUrl(userId, rideId) {
    return `/api/admin/users/${encodeURIComponent(userId)}/rides/${encodeURIComponent(rideId)}/gpx`;
  },

  backupDownloadUrl(userId, filename) {
    return `/api/admin/users/${encodeURIComponent(userId)}/backups/${encodeURIComponent(filename)}`;
  },
};
