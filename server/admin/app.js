/**
 * VeloPro Web Admin — 主控应用（纯原生 ES6+ 模块，零外部依赖，纯安全 DOM 构造）
 */

import { api, setUnauthorizedHandler } from "./js/api.js";
import { TelemetryChartsPanel } from "./js/charts.js";
import { RouteMapCanvas } from "./js/map-canvas.js";
import {
  bikeTypeLabel,
  buildWeeklySparklineSvg,
  cleanLocationName,
  clear,
  effectiveTrackPower,
  el,
  formatDateRange,
  formatDateTimeCompact,
  formatDateTimeLocal,
  formatDistanceKm,
  formatDuration,
  formatNumber,
  formatSpeedKmh,
  formatWeightKg,
  fromDatetimeLocalInputValue,
  showToast,
  toDatetimeLocalInputValue,
  userDisplayName,
  withBusyButton,
} from "./js/utils.js";

const COLOR_PRESETS = ["#007AFF", "#248A3D", "#FF2D55", "#404A7A", "#2A767E", "#111111"];

const state = {
  authenticated: false,
  activeView: "rides", // "rides" | "detail" | "system"
  users: [],
  selectedUserId: null,
  rides: [],
  ridesTotal: 0,
  selectedRideId: null,
  rideDetail: null,
  mergeMode: false,
  mergeSelectedIds: new Set(),
  cropMode: false,
  cropStartPreviewIdx: 0,
  cropEndPreviewIdx: 0,
  editingUserId: null,
  filters: {
    q: "",
    startDate: "",
    endDate: "",
    sortBy: "startDate",
    sortOrder: "desc",
  },
};

let mapCanvas = null;
let chartsPanel = null;
let searchDebounceTimer = null;
let batchRegenPollTimer = null;
let batchRegenControls = null;
let ridesAbortController = null;
let ridesRequestSeq = 0;
let rideDetailRequestSeq = 0;
let opsRequestSeq = 0;
let rideRowById = new Map();

function setDialogError(elementId, message = "") {
  const errEl = document.getElementById(elementId);
  if (!errEl) return;
  const text = String(message || "").trim();
  errEl.textContent = text;
  errEl.hidden = !text;
}

const RIDE_DETAIL_CACHE_MAX = 15;
const rideDetailCache = {
  _map: new Map(),
  _key(userId, rideId) {
    return `${userId}:${rideId}`;
  },
  get(userId, rideId) {
    const k = this._key(userId, rideId);
    if (!this._map.has(k)) return null;
    const val = this._map.get(k);
    this._map.delete(k);
    this._map.set(k, val);
    return val;
  },
  set(userId, rideId, detail) {
    const k = this._key(userId, rideId);
    if (this._map.has(k)) {
      this._map.delete(k);
    }
    this._map.set(k, detail);
    if (this._map.size > RIDE_DETAIL_CACHE_MAX) {
      const oldestKey = this._map.keys().next().value;
      if (oldestKey !== undefined) this._map.delete(oldestKey);
    }
  },
  invalidate(userId, rideId) {
    this._map.delete(this._key(userId, rideId));
  },
  invalidateUser(userId) {
    const prefix = `${userId}:`;
    for (const k of [...this._map.keys()]) {
      if (k.startsWith(prefix)) this._map.delete(k);
    }
  },
  clear() {
    this._map.clear();
  },
};

// MARK: - Theme Toggle (Two-State Override + Cross-Tab Sync)

function getSystemScheme() {
  return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
    ? "dark"
    : "light";
}

function getEffectiveScheme() {
  let stored = null;
  try {
    stored = localStorage.getItem("color-scheme");
  } catch (_) {}
  if (stored === "light" || stored === "dark") return stored;
  return getSystemScheme();
}

function applyColorSchemeMeta(value) {
  const meta = document.querySelector('meta[name="color-scheme"]');
  if (meta) {
    meta.content = value === "light" || value === "dark" ? value : "light dark";
  }
  if (mapCanvas) mapCanvas.scheduleDraw();
  if (chartsPanel) chartsPanel.drawAll();
}

function toggleColorScheme() {
  const current = getEffectiveScheme();
  const target = current === "dark" ? "light" : "dark";
  const system = getSystemScheme();
  try {
    if (target === system) {
      localStorage.removeItem("color-scheme");
      applyColorSchemeMeta("light dark");
    } else {
      localStorage.setItem("color-scheme", target);
      applyColorSchemeMeta(target);
    }
  } catch (_) {
    applyColorSchemeMeta(target);
  }
}

window.addEventListener("storage", (e) => {
  if (e.key === "color-scheme") {
    applyColorSchemeMeta(e.newValue ?? "light dark");
  }
});

if (window.matchMedia) {
  window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
    if (mapCanvas) mapCanvas.scheduleDraw();
    if (chartsPanel) chartsPanel.drawAll();
  });
}

// MARK: - Native <dialog> Light-Dismiss Fallback (Safari)

function setupDialogLightDismissFallback() {
  document.querySelectorAll("[data-close-dialog]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const dlg = btn.closest("dialog");
      if (dlg && dlg.open) dlg.close();
    });
  });

  if (!("closedBy" in HTMLDialogElement.prototype)) {
    const outside = (e, dialog) => {
      const r = dialog.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    document.querySelectorAll('dialog[closedby="any"]').forEach((dialog) => {
      let pressedOutside = false;
      dialog.addEventListener("pointerdown", (e) => {
        pressedOutside = outside(e, dialog);
      });
      dialog.addEventListener("pointerup", (e) => {
        if (pressedOutside && outside(e, dialog) && dialog.open) {
          dialog.close();
        }
        pressedOutside = false;
      });
    });
  }
}

// MARK: - View Routing

function setActiveView(viewName) {
  if (viewName !== "detail") {
    rideDetailRequestSeq += 1;
  }
  if (viewName !== "system") {
    opsRequestSeq += 1;
  }
  state.activeView = viewName;
  document.getElementById("view-rides").hidden = viewName !== "rides";
  document.getElementById("view-detail").hidden = viewName !== "detail";
  document.getElementById("view-system").hidden = viewName !== "system";

  const ridesTab = document.getElementById("nav-tab-rides");
  const systemTab = document.getElementById("nav-tab-system");
  const isSystem = viewName === "system";
  ridesTab.classList.toggle("is-active", !isSystem);
  systemTab.classList.toggle("is-active", isSystem);
  if (isSystem) {
    ridesTab.removeAttribute("aria-current");
    systemTab.setAttribute("aria-current", "page");
  } else {
    systemTab.removeAttribute("aria-current");
    ridesTab.setAttribute("aria-current", "page");
    stopBatchRegenPolling();
  }

  window.scrollTo({ top: 0, behavior: "instant" });

  if (viewName === "detail") {
    requestAnimationFrame(() => {
      if (mapCanvas) mapCanvas.fitToTrack();
      if (chartsPanel) chartsPanel.drawAll();
    });
  }
}

// MARK: - Auth & Shell Views

function showLoginView(message = "") {
  stopBatchRegenPolling();
  batchRegenControls = null;
  if (ridesAbortController) {
    ridesAbortController.abort();
    ridesAbortController = null;
  }
  ridesRequestSeq += 1;
  rideDetailRequestSeq += 1;
  opsRequestSeq += 1;
  if (searchDebounceTimer !== null) {
    clearTimeout(searchDebounceTimer);
    searchDebounceTimer = null;
  }
  rideDetailCache.clear();
  rideRowById.clear();

  state.authenticated = false;
  state.users = [];
  state.rides = [];
  state.rideDetail = null;
  state.selectedUserId = null;
  state.selectedRideId = null;

  document.querySelectorAll("dialog[open]").forEach((d) => d.close());
  document.getElementById("app-view").hidden = true;
  document.getElementById("login-view").hidden = false;

  const errEl = document.getElementById("login-error");
  if (message) {
    errEl.textContent = message;
    errEl.hidden = false;
  } else {
    errEl.hidden = true;
  }
  const pwInput = document.getElementById("login-password");
  pwInput.value = "";
  pwInput.focus();
}

function showAppView() {
  state.authenticated = true;
  document.getElementById("login-view").hidden = true;
  document.getElementById("app-view").hidden = false;
  setActiveView("rides");
}

async function handleLoginSubmit(e) {
  e.preventDefault();
  const pwInput = document.getElementById("login-password");
  const submitBtn = document.getElementById("login-submit-btn");
  const errEl = document.getElementById("login-error");
  const password = pwInput.value.trim();

  if (!password) {
    errEl.textContent = "请输入管理员密码";
    errEl.hidden = false;
    return;
  }

  errEl.hidden = true;
  await withBusyButton(
    submitBtn,
    async () => {
      try {
        await api.login(password);
        pwInput.value = "";
        showAppView();
        await loadUsers(true);
      } catch (err) {
        if (err.status === 429) {
          errEl.textContent = "失败次数过多，请 15 分钟后再试";
        } else if (err.status === 503) {
          errEl.textContent = "管理后台未启用，请先在服务端配置独立管理员密码";
        } else {
          errEl.textContent = err.status === 401 ? "密码错误，请核对后重试" : err.message;
        }
        errEl.hidden = false;
      }
    },
    { busyText: "验证中...", restoreText: "登录" }
  );
}

async function handleLogout() {
  try {
    await api.logout();
  } catch (_) {}
  showLoginView();
  showToast("已退出管理后台");
}

// MARK: - Users Strip & Rider Profile Card

function getSelectedUser() {
  return state.users.find((u) => u.userId === state.selectedUserId) || null;
}

async function loadUsers(autoSelectFirst = false) {
  const badgeEl = document.getElementById("users-count-badge");
  badgeEl.textContent = "加载中";

  try {
    const res = await api.listUsers();
    state.users = Array.isArray(res.users) ? res.users : [];
    renderUsersStrip();
    updateTopbarSummary();

    if (state.users.length === 0) {
      state.selectedUserId = null;
      state.rides = [];
      state.rideDetail = null;
      document.getElementById("no-users-state").hidden = false;
      document.getElementById("user-workspace").hidden = true;
      return;
    }

    document.getElementById("no-users-state").hidden = true;
    document.getElementById("user-workspace").hidden = false;

    const exists = state.users.some((u) => u.userId === state.selectedUserId);
    if (!exists && (autoSelectFirst || state.selectedUserId)) {
      await selectUser(state.users[0].userId);
    } else if (exists) {
      renderUsersStrip();
      renderRiderProfile(getSelectedUser());
    }
  } catch (err) {
    const stripEl = document.getElementById("users-list");
    clear(stripEl);
    stripEl.appendChild(el("div", { className: "inline-error", text: err.message }));
  }
}

async function refreshSingleUserInRoster(userId) {
  if (!userId) return;
  try {
    const refreshed = await api.getUser(userId);
    const idx = state.users.findIndex((u) => u.userId === userId);
    if (idx >= 0) {
      state.users[idx] = refreshed;
    } else {
      state.users.push(refreshed);
    }
    renderUsersStrip();
    updateTopbarSummary();
    if (state.selectedUserId === userId) {
      renderRiderProfile(refreshed);
    }
  } catch (err) {
    if (err?.status === 404) {
      await loadUsers(false);
    } else {
      showToast(`刷新用户汇总失败：${err.message}`, "error");
    }
  }
}

function updateTopbarSummary() {
  const summaryEl = document.getElementById("topbar-summary");
  if (!summaryEl) return;
  const totalUsers = state.users.length;
  const totalRides = state.users.reduce((acc, u) => acc + (u.rideCount || 0), 0);
  const totalKm = state.users.reduce((acc, u) => acc + (u.totalDistanceKm || 0), 0);
  const totalMb = state.users.reduce((acc, u) => acc + (u.diskUsageMb || 0), 0);
  summaryEl.textContent = `${totalUsers} 位用户 · ${totalRides} 条骑行 · ${totalKm.toFixed(1)} km · ${totalMb.toFixed(2)} MB`;
}

function renderUsersStrip() {
  const stripEl = document.getElementById("users-list");
  const badgeEl = document.getElementById("users-count-badge");
  clear(stripEl);
  badgeEl.textContent = `共 ${state.users.length} 位`;

  for (const user of state.users) {
    const selected = user.userId === state.selectedUserId;
    const displayName = userDisplayName(user);
    const dotColor = user.tagColor || "#007AFF";
    const metaText = `${user.rideCount || 0} 次 · ${formatNumber(user.totalDistanceKm, 1, "0.0")} km · ${bikeTypeLabel(user.userProfile?.bikeType)}`;

    const tabBtn = el(
      "button",
      {
        type: "button",
        role: "tab",
        "aria-selected": selected ? "true" : "false",
        className: `user-tab${selected ? " is-selected" : ""}`,
        onClick: () => selectUser(user.userId),
      },
      el(
        "div",
        { className: "user-tab-top" },
        el("span", { className: "user-dot", style: { backgroundColor: dotColor } }),
        el("span", { className: "user-tab-name", text: displayName })
      ),
      el("div", { className: "user-tab-meta tabular", text: metaText })
    );

    stripEl.appendChild(tabBtn);
  }
}

function renderRiderProfile(user) {
  if (!user) return;
  const profile = user.userProfile || {};
  const displayName = userDisplayName(user);

  document.getElementById("profile-user-dot").style.backgroundColor = user.tagColor || "#007AFF";
  document.getElementById("profile-user-name").textContent = displayName;
  document.getElementById("profile-user-id").textContent = user.alias && user.alias.trim() ? user.userId : "";

  const metaBits = [];
  metaBits.push(
    profile.updatedAt
      ? `档案同步 ${formatDateTimeLocal(profile.updatedAt)}`
      : "档案尚未同步"
  );
  if (user.lastRideAt) {
    metaBits.push(`最近骑行 ${formatDateTimeCompact(user.lastRideAt)}`);
  }
  metaBits.push(`占用 ${formatNumber(user.diskUsageMb, 2, "0.00")} MB`);
  document.getElementById("profile-sync-meta").textContent = metaBits.join(" · ");

  // 同步档案 5 项核心网格
  const grid = document.getElementById("profile-fields-grid");
  clear(grid);

  // 1. 车型
  const bikeText = bikeTypeLabel(profile.bikeType);
  grid.appendChild(
    buildLedgerItem({
      label: "默认车型",
      value: bikeText,
      isTextValue: true,
      sub: profile.bikeType ? "已匹配物理滚阻与风阻参数" : "未设定默认车型",
    })
  );

  // 2. 体重、车重与总重
  const riderWt = formatWeightKg(profile.riderWeightKg);
  const bikeWt = formatWeightKg(profile.bikeWeightKg);
  const hasBothWeights = riderWt !== null && bikeWt !== null;
  const totalWt = hasBothWeights
    ? (Number(profile.riderWeightKg) + Number(profile.bikeWeightKg)).toFixed(1)
    : null;

  let weightMainVal = "--";
  let weightUnit = "";
  let weightSub = "等待手机端同步体重与车重";
  if (hasBothWeights) {
    weightMainVal = totalWt;
    weightUnit = "kg";
    weightSub = `体重 ${riderWt} kg · 车重 ${bikeWt} kg`;
  } else if (riderWt !== null) {
    weightMainVal = riderWt;
    weightUnit = "kg";
    weightSub = "体重已同步 · 车重未设";
  } else if (bikeWt !== null) {
    weightMainVal = bikeWt;
    weightUnit = "kg";
    weightSub = "车重已同步 · 体重未设";
  }

  grid.appendChild(
    buildLedgerItem({
      label: "人车总重",
      value: weightMainVal,
      unit: weightUnit,
      sub: weightSub,
    })
  );

  // 3. 最大心率 + 校准态
  const maxLocked = Boolean(profile.maxHrLocked);
  grid.appendChild(
    buildLedgerItem({
      label: "最大心率",
      value: profile.maxHr ? String(profile.maxHr) : "--",
      unit: profile.maxHr ? "bpm" : "",
      statusText: maxLocked ? "手动锁定" : "自动校准",
      statusLocked: maxLocked,
      sub: maxLocked ? "不受自动推算覆盖" : "跟随健康档案与实测突破",
    })
  );

  // 4. 静息心率 + 校准态
  const restLocked = Boolean(profile.restHrLocked);
  grid.appendChild(
    buildLedgerItem({
      label: "静息心率",
      value: profile.restHr ? String(profile.restHr) : "--",
      unit: profile.restHr ? "bpm" : "",
      statusText: restLocked ? "手动锁定" : "自动校准",
      statusLocked: restLocked,
      sub: restLocked ? "不受健康基线覆盖" : "跟随近 30 天健康静息基线",
    })
  );

  // 5. 踏频传感器只读摘要
  const sensorName = profile.cadenceSensorName && profile.cadenceSensorName.trim()
    ? profile.cadenceSensorName.trim()
    : null;
  const sensorBat =
    profile.cadenceSensorBattery !== null && profile.cadenceSensorBattery !== undefined
      ? Number(profile.cadenceSensorBattery)
      : null;
  const sensorBound = Boolean(sensorName || sensorBat !== null);

  let sensorSub = "手机端配对后自动同步";
  if (sensorBound) {
    const subParts = [];
    if (sensorBat !== null && Number.isFinite(sensorBat)) {
      subParts.push(`电量 ${sensorBat}%`);
    }
    if (profile.cadenceSensorBatteryUpdatedAt) {
      subParts.push(`更新 ${formatDateTimeCompact(profile.cadenceSensorBatteryUpdatedAt)}`);
    }
    sensorSub = subParts.length > 0 ? subParts.join(" · ") : "已绑定（待读取电量）";
  }

  grid.appendChild(
    buildLedgerItem({
      label: "踏频传感器",
      value: sensorBound ? (sensorName || "BLE 踏频器") : "未绑定",
      isTextValue: true,
      sub: sensorSub,
    })
  );

  // 6. 电变主电池只读摘要
  const di2Name = profile.di2DeviceName && profile.di2DeviceName.trim()
    ? profile.di2DeviceName.trim()
    : null;
  const di2Bat =
    profile.di2Battery !== null && profile.di2Battery !== undefined
      ? Number(profile.di2Battery)
      : null;
  const di2Bound = Boolean(di2Name || di2Bat !== null);

  if (di2Bat !== null && Number.isFinite(di2Bat)) {
    const di2SubParts = [];
    if (di2Name) di2SubParts.push(di2Name);
    if (profile.di2BatteryUpdatedAt) {
      di2SubParts.push(`更新 ${formatDateTimeCompact(profile.di2BatteryUpdatedAt)}`);
    }
    grid.appendChild(
      buildLedgerItem({
        label: "电变主电池",
        value: String(di2Bat),
        unit: "%",
        statusText: di2Bat <= 20 ? "电量偏低" : "",
        statusLocked: di2Bat <= 20,
        sub: di2SubParts.length > 0 ? di2SubParts.join(" · ") : "已同步",
      })
    );
  } else {
    grid.appendChild(
      buildLedgerItem({
        label: "电变主电池",
        value: di2Bound ? di2Name : "未绑定",
        isTextValue: true,
        sub: di2Bound ? "已绑定（待读取电量）" : "手机端配对后自动同步",
      })
    );
  }

  // 7. 传动齿比（双向同步）
  const drivetrainDisplay = formatDrivetrainProfile(profile.di2Drivetrain);
  grid.appendChild(
    buildLedgerItem({
      label: "传动齿比",
      value: drivetrainDisplay.value,
      isTextValue: true,
      sub: drivetrainDisplay.sub,
    })
  );

  // 累计统计行
  const kpiGrid = document.getElementById("user-kpis-grid");
  clear(kpiGrid);
  kpiGrid.appendChild(buildInlineKpi("骑行次数", String(user.rideCount || 0), "次"));
  kpiGrid.appendChild(buildInlineKpi("总里程", formatNumber(user.totalDistanceKm, 1, "0.0"), "km"));
  kpiGrid.appendChild(buildInlineKpi("累计爬升", formatNumber(user.totalElevationGainM, 0, "0"), "m"));
  kpiGrid.appendChild(buildInlineKpi("AI 简报", String(user.aiReportCount || 0), "份"));

  // 近 12 周柱图
  const thisWeekKm = Number(user.weeklyKm?.[11]) || 0;
  document.getElementById("user-spark-week-val").textContent = `本周 ${thisWeekKm.toFixed(1)} km`;
  const sparkHost = document.getElementById("user-spark-container");
  clear(sparkHost);
  sparkHost.appendChild(buildWeeklySparklineSvg(user.weeklyKm));
}

function buildLedgerItem({ label, value, unit = "", isTextValue = false, statusText = "", statusLocked = false, sub = "" }) {
  return el(
    "div",
    { className: "ledger-item" },
    el("span", { className: "metric-label", text: label }),
    el(
      "div",
      { className: "ledger-value-row" },
      el(
        "span",
        { className: isTextValue ? "ledger-value-text" : "ledger-value" },
        value,
        unit ? el("span", { className: "metric-unit", text: unit }) : null
      ),
      statusText
        ? el("span", {
            className: `status-note${statusLocked ? " is-locked" : ""}`,
            text: statusText,
          })
        : null
    ),
    sub ? el("span", { className: "ledger-sub", text: sub }) : null
  );
}

function buildInlineKpi(label, value, unit) {
  return el(
    "div",
    { className: "kpi-inline-cell" },
    el("span", { className: "metric-label", text: label }),
    el(
      "span",
      { className: "kpi-inline-val" },
      value,
      unit ? el("span", { className: "metric-unit", text: unit }) : null
    )
  );
}

async function selectUser(userId) {
  state.selectedUserId = userId;
  state.selectedRideId = null;
  state.rideDetail = null;
  exitMergeMode(false);
  exitCropMode();
  renderUsersStrip();
  renderRiderProfile(getSelectedUser());
  if (state.activeView === "detail") {
    setActiveView("rides");
  }
  await loadUserRides();
}

// MARK: - Edit Rider Profile Dialog (Full Bidirectional Sync)

function formatDrivetrainProfile(drivetrain) {
  const cassetteLabels = {
    shimano12s11to34: "11-34T",
    shimano12s11to30: "11-30T",
    shimano12s11to36: "11-36T",
  };
  if (!drivetrain || typeof drivetrain !== "object" || !drivetrain.chainring) {
    return {
      value: "52T · 11-34T",
      sub: "默认规格（单盘 1x · 12 速飞轮）",
    };
  }
  const cr = drivetrain.chainring;
  const customCogs = Array.isArray(drivetrain.customCassetteCogs) && drivetrain.customCassetteCogs.length >= 8
    ? drivetrain.customCassetteCogs
    : null;
  const cassetteText = customCogs
    ? `${Math.min(...customCogs)}-${Math.max(...customCogs)}T`
    : (cassetteLabels[drivetrain.cassettePreset] || "11-34T");
  const speedSub = customCogs ? `${customCogs.length} 速自定义飞轮` : "12 速飞轮";
  if (cr.kind === "double2x") {
    const small = Number(cr.smallTeeth) || 36;
    const large = Number(cr.largeTeeth) || 52;
    return {
      value: `${large}-${small}T · ${cassetteText}`,
      sub: `双盘 2x · ${speedSub}`,
    };
  }
  const teeth = Number(cr.teeth) || 52;
  return {
    value: `${teeth}T · ${cassetteText}`,
    sub: `单盘 1x · ${speedSub}`,
  };
}

const DOUBLE_CHAINRING_PRESETS = ["34-50", "36-52", "40-54"];

function normalizeDrivetrainForCompare(drivetrain) {
  if (!drivetrain || typeof drivetrain !== "object" || !drivetrain.chainring) {
    return null;
  }
  const cr = drivetrain.chainring;
  const cassettePreset = drivetrain.cassettePreset || "shimano12s11to34";
  const normalized = {
    chainring:
      cr.kind === "double2x"
        ? {
            kind: "double2x",
            smallTeeth: Number(cr.smallTeeth),
            largeTeeth: Number(cr.largeTeeth),
          }
        : {
            kind: "single1x",
            teeth: Number(cr.teeth),
          },
    cassettePreset,
  };
  if (Array.isArray(drivetrain.customCassetteCogs) && drivetrain.customCassetteCogs.length >= 8) {
    normalized.customCassetteCogs = drivetrain.customCassetteCogs.map((n) => Number(n));
  }
  return normalized;
}

function updateDrivetrainDialogFields() {
  const kind = document.getElementById("profile-chainring-kind").value;
  const isDouble = kind === "double2x";
  document.getElementById("profile-single-teeth-group").hidden = isDouble;
  document.getElementById("profile-double-preset-group").hidden = !isDouble;
  const presetVal = document.getElementById("profile-double-preset").value;
  const customRow = document.getElementById("profile-double-custom-row");
  if (customRow) {
    customRow.hidden = !(isDouble && presetVal === "custom");
  }
}

function handleDoublePresetChange() {
  const presetVal = document.getElementById("profile-double-preset").value;
  if (DOUBLE_CHAINRING_PRESETS.includes(presetVal)) {
    const [smallStr, largeStr] = presetVal.split("-");
    document.getElementById("profile-double-small-teeth").value = smallStr;
    document.getElementById("profile-double-large-teeth").value = largeStr;
  }
  updateDrivetrainDialogFields();
}

function updateTotalWeightPreview() {
  const previewEl = document.getElementById("profile-total-weight-preview");
  const riderRaw = document.getElementById("profile-rider-weight").value.trim();
  const bikeRaw = document.getElementById("profile-bike-weight").value.trim();
  const riderVal = riderRaw === "" ? null : Number(riderRaw);
  const bikeVal = bikeRaw === "" ? null : Number(bikeRaw);

  if (riderVal !== null && bikeVal !== null && Number.isFinite(riderVal) && Number.isFinite(bikeVal)) {
    previewEl.textContent = `当前人车总重：${(riderVal + bikeVal).toFixed(1)} kg（体重 ${riderVal.toFixed(1)} kg + 车重 ${bikeVal.toFixed(1)} kg）`;
  } else {
    previewEl.textContent = "填写体重与车重后，后端功率估算与 AI 分析将实时采用最新人车总重。";
  }
}

function openEditProfileDialog() {
  const user = getSelectedUser();
  if (!user) return;
  state.editingUserId = user.userId;

  const profile = user.userProfile || {};
  document.getElementById("dlg-profile-sub").textContent = user.userId;
  document.getElementById("profile-bike-select").value = profile.bikeType || "";
  document.getElementById("profile-rider-weight").value =
    profile.riderWeightKg !== null && profile.riderWeightKg !== undefined
      ? Number(profile.riderWeightKg).toFixed(1)
      : "";
  document.getElementById("profile-bike-weight").value =
    profile.bikeWeightKg !== null && profile.bikeWeightKg !== undefined
      ? Number(profile.bikeWeightKg).toFixed(1)
      : "";

  document.getElementById("profile-maxhr-input").value = profile.maxHr ?? 190;
  document.getElementById("profile-maxhr-locked").checked = Boolean(profile.maxHrLocked);
  document.getElementById("profile-resthr-input").value = profile.restHr ?? 60;
  document.getElementById("profile-resthr-locked").checked = Boolean(profile.restHrLocked);

  const hasPersistedDrivetrain = Boolean(profile.di2Drivetrain && profile.di2Drivetrain.chainring);
  const drivetrain = hasPersistedDrivetrain
    ? profile.di2Drivetrain
    : {
        chainring: { kind: "single1x", teeth: 52 },
        cassettePreset: "shimano12s11to34",
      };
  const cr = drivetrain.chainring || { kind: "single1x", teeth: 52 };
  const isDouble = cr.kind === "double2x";
  document.getElementById("profile-chainring-kind").value = isDouble ? "double2x" : "single1x";
  document.getElementById("profile-single-teeth").value = isDouble ? 52 : (Number(cr.teeth) || 52);
  const smallTeeth = Number.isFinite(Number(cr.smallTeeth)) ? Math.round(Number(cr.smallTeeth)) : 36;
  const largeTeeth = Number.isFinite(Number(cr.largeTeeth)) ? Math.round(Number(cr.largeTeeth)) : 52;
  const doubleKey = `${smallTeeth}-${largeTeeth}`;
  const doubleSelect = document.getElementById("profile-double-preset");
  if (isDouble && !DOUBLE_CHAINRING_PRESETS.includes(doubleKey)) {
    doubleSelect.value = "custom";
  } else if (isDouble) {
    doubleSelect.value = doubleKey;
  } else {
    doubleSelect.value = "36-52";
  }
  document.getElementById("profile-double-small-teeth").value = isDouble ? smallTeeth : 36;
  document.getElementById("profile-double-large-teeth").value = isDouble ? largeTeeth : 52;
  document.getElementById("profile-cassette-preset").value =
    drivetrain.cassettePreset || "shimano12s11to34";
  updateDrivetrainDialogFields();

  document.getElementById("user-alias-input").value = user.alias || "";
  const colorVal = user.tagColor || "#007AFF";
  document.getElementById("user-color-input").value = colorVal;
  renderColorSwatches(colorVal);

  state.editingUserSnapshot = {
    userId: user.userId,
    bikeType: profile.bikeType || null,
    riderWeightKg:
      profile.riderWeightKg !== null && profile.riderWeightKg !== undefined
        ? Math.round(Number(profile.riderWeightKg) * 10) / 10
        : null,
    bikeWeightKg:
      profile.bikeWeightKg !== null && profile.bikeWeightKg !== undefined
        ? Math.round(Number(profile.bikeWeightKg) * 10) / 10
        : null,
    maxHr: Number(profile.maxHr ?? 190),
    maxHrLocked: Boolean(profile.maxHrLocked),
    restHr: Number(profile.restHr ?? 60),
    restHrLocked: Boolean(profile.restHrLocked),
    hasPersistedDrivetrain,
    initialDrivetrain: normalizeDrivetrainForCompare(drivetrain),
    alias: (user.alias || "").trim(),
    tagColor: colorVal.trim().toLowerCase(),
  };

  const errEl = document.getElementById("profile-form-error");
  errEl.hidden = true;
  errEl.textContent = "";

  updateTotalWeightPreview();
  document.getElementById("dialog-user-profile").showModal();
}

function renderColorSwatches(activeHex) {
  const wrap = document.getElementById("user-color-swatches");
  clear(wrap);
  const normalized = (activeHex || "").toUpperCase();
  for (const hex of COLOR_PRESETS) {
    const btn = el("button", {
      type: "button",
      className: `swatch-btn${hex.toUpperCase() === normalized ? " is-active" : ""}`,
      style: { backgroundColor: hex },
      "aria-label": `选择标识色 ${hex}`,
      onClick: () => {
        document.getElementById("user-color-input").value = hex;
        renderColorSwatches(hex);
      },
    });
    wrap.appendChild(btn);
  }
}

async function handleSaveUserProfile(e) {
  e.preventDefault();
  const userId = state.editingUserId;
  if (!userId) return;

  const errEl = document.getElementById("profile-form-error");
  const showFormErr = (msg) => {
    errEl.textContent = msg;
    errEl.hidden = false;
  };
  errEl.hidden = true;

  const maxHrRaw = document.getElementById("profile-maxhr-input").value.trim();
  const restHrRaw = document.getElementById("profile-resthr-input").value.trim();
  const maxHr = Number.parseInt(maxHrRaw, 10);
  const restHr = Number.parseInt(restHrRaw, 10);

  if (!Number.isInteger(maxHr) || maxHr < 100 || maxHr > 230) {
    showFormErr("最大心率须为 100 至 230 之间的整数");
    return;
  }
  if (!Number.isInteger(restHr) || restHr < 38 || restHr > 85) {
    showFormErr("静息心率须为 38 至 85 之间的整数");
    return;
  }
  if (restHr > maxHr - 15) {
    showFormErr("静息心率须至少低于最大心率 15 bpm");
    return;
  }

  const riderRaw = document.getElementById("profile-rider-weight").value.trim();
  const bikeRaw = document.getElementById("profile-bike-weight").value.trim();
  let riderWeightKg = null;
  let bikeWeightKg = null;

  if (riderRaw !== "") {
    riderWeightKg = Number(riderRaw);
    if (!Number.isFinite(riderWeightKg) || riderWeightKg < 30 || riderWeightKg > 200) {
      showFormErr("骑行者体重须在 30.0 至 200.0 kg 之间");
      return;
    }
    riderWeightKg = Math.round(riderWeightKg * 10) / 10;
  }

  if (bikeRaw !== "") {
    bikeWeightKg = Number(bikeRaw);
    if (!Number.isFinite(bikeWeightKg) || bikeWeightKg < 3 || bikeWeightKg > 50) {
      showFormErr("整车重量须在 3.0 至 50.0 kg 之间");
      return;
    }
    bikeWeightKg = Math.round(bikeWeightKg * 10) / 10;
  }

  const chainringKind = document.getElementById("profile-chainring-kind").value;
  let di2Drivetrain = null;
  const cassettePreset = document.getElementById("profile-cassette-preset").value || "shimano12s11to34";
  const currentUser = state.users.find((u) => u.userId === userId) || getSelectedUser();
  const existingCustomCogs = currentUser?.userProfile?.di2Drivetrain?.customCassetteCogs;
  const existingPreset = currentUser?.userProfile?.di2Drivetrain?.cassettePreset || "shimano12s11to34";
  if (chainringKind === "double2x") {
    const presetVal = document.getElementById("profile-double-preset").value;
    let smallTeeth;
    let largeTeeth;
    if (presetVal === "custom") {
      smallTeeth = Number.parseInt(document.getElementById("profile-double-small-teeth").value.trim(), 10);
      largeTeeth = Number.parseInt(document.getElementById("profile-double-large-teeth").value.trim(), 10);
      if (!Number.isInteger(smallTeeth) || smallTeeth < 20 || smallTeeth > 64) {
        showFormErr("双盘小盘齿数须为 20 至 64 之间的整数");
        return;
      }
      if (!Number.isInteger(largeTeeth) || largeTeeth < 21 || largeTeeth > 65) {
        showFormErr("双盘大盘齿数须为 21 至 65 之间的整数");
        return;
      }
      if (smallTeeth >= largeTeeth) {
        showFormErr("双盘大盘齿数须大于小盘齿数");
        return;
      }
    } else {
      const [smallStr, largeStr] = (presetVal || "36-52").split("-");
      smallTeeth = Number.parseInt(smallStr, 10) || 36;
      largeTeeth = Number.parseInt(largeStr, 10) || 52;
    }
    di2Drivetrain = {
      chainring: {
        kind: "double2x",
        smallTeeth,
        largeTeeth,
      },
      cassettePreset,
    };
  } else {
    const singleTeeth = Number.parseInt(document.getElementById("profile-single-teeth").value.trim(), 10);
    if (!Number.isInteger(singleTeeth) || singleTeeth < 24 || singleTeeth > 62) {
      showFormErr("单盘前盘齿数须为 24 至 62 之间的整数");
      return;
    }
    di2Drivetrain = {
      chainring: {
        kind: "single1x",
        teeth: singleTeeth,
      },
      cassettePreset,
    };
  }
  if (Array.isArray(existingCustomCogs) && existingCustomCogs.length >= 8 && cassettePreset === existingPreset) {
    di2Drivetrain.customCassetteCogs = existingCustomCogs;
  }

  const nextBikeType = document.getElementById("profile-bike-select").value || null;
  const nextMaxHrLocked = document.getElementById("profile-maxhr-locked").checked;
  const nextRestHrLocked = document.getElementById("profile-resthr-locked").checked;
  const nextAlias = document.getElementById("user-alias-input").value.trim();
  const nextTagColor = document.getElementById("user-color-input").value.trim();
  const snap = state.editingUserSnapshot && state.editingUserSnapshot.userId === userId
    ? state.editingUserSnapshot
    : null;

  const payload = {};
  if (!snap || nextBikeType !== snap.bikeType) payload.bikeType = nextBikeType;
  if (!snap || riderWeightKg !== snap.riderWeightKg) payload.riderWeightKg = riderWeightKg;
  if (!snap || bikeWeightKg !== snap.bikeWeightKg) payload.bikeWeightKg = bikeWeightKg;
  if (!snap || maxHr !== snap.maxHr) payload.maxHr = maxHr;
  if (!snap || nextMaxHrLocked !== snap.maxHrLocked) payload.maxHrLocked = nextMaxHrLocked;
  if (!snap || restHr !== snap.restHr) payload.restHr = restHr;
  if (!snap || nextRestHrLocked !== snap.restHrLocked) payload.restHrLocked = nextRestHrLocked;

  const normalizedNextDrivetrain = normalizeDrivetrainForCompare(di2Drivetrain);
  const drivetrainChanged =
    !snap ||
    JSON.stringify(normalizedNextDrivetrain) !== JSON.stringify(snap.initialDrivetrain);
  if (drivetrainChanged) {
    payload.di2Drivetrain = di2Drivetrain;
  }

  if (!snap || nextAlias !== snap.alias) payload.alias = nextAlias;
  if (!snap || nextTagColor.toLowerCase() !== snap.tagColor) payload.tagColor = nextTagColor;

  if (Object.keys(payload).length === 0) {
    document.getElementById("dialog-user-profile").close();
    showToast("未检测到字段改动");
    return;
  }

  const targetUserId = userId;
  const btn = document.getElementById("btn-save-profile");
  await withBusyButton(
    btn,
    async () => {
      try {
        const updatedUser = await api.patchUser(targetUserId, payload);
        rideDetailCache.invalidateUser(targetUserId);
        const idx = state.users.findIndex((u) => u.userId === targetUserId);
        if (idx >= 0) {
          state.users[idx] = updatedUser;
        }
        document.getElementById("dialog-user-profile").close();
        renderUsersStrip();
        if (state.selectedUserId === targetUserId) {
          renderRiderProfile(updatedUser);
          updateRidesHeaderTitle();
        }
        showToast("骑行者档案已保存，手机端下次同步自动更新", "success");
      } catch (err) {
        showFormErr(err.message);
      }
    },
    { busyText: "保存中...", restoreText: "保存档案" }
  );
}

// MARK: - User Account Danger Ops Dialog

function openUserOpsDialog() {
  const user = getSelectedUser();
  if (!user) return;
  state.editingUserId = user.userId;

  document.getElementById("dlg-user-ops-sub").textContent = user.userId;
  document.getElementById("danger-hk-desc").textContent =
    `当前共 ${user.ignoredHealthKitCount || 0} 条已忽略健康记录，清空后手机端可重新导入`;

  const confirmBox = document.getElementById("delete-user-confirm-box");
  const confirmInput = document.getElementById("delete-user-confirm-input");
  const confirmBtn = document.getElementById("btn-confirm-delete-user");
  confirmBox.hidden = true;
  confirmInput.value = "";
  confirmInput.placeholder = user.userId;
  confirmBtn.disabled = true;
  setDialogError("user-ops-error", "");

  document.getElementById("dialog-user-ops").showModal();
}

async function handleClearUserTombstones() {
  const userId = state.editingUserId;
  if (!userId) return;
  setDialogError("user-ops-error", "");
  const btn = document.getElementById("btn-clear-hk");
  await withBusyButton(btn, async () => {
    try {
      const res = await api.clearIgnoredHealthKit(userId);
      showToast(`已重置 ${res.clearedCount || 0} 条健康忽略记录`, "success");
      document.getElementById("danger-hk-desc").textContent =
        "当前共 0 条已忽略健康记录，清空后手机端可重新导入";
      await refreshSingleUserInRoster(userId);
    } catch (err) {
      setDialogError("user-ops-error", err.message);
    }
  });
}

async function handleConfirmDeleteUser() {
  const userId = state.editingUserId;
  if (!userId) return;
  const inputVal = document.getElementById("delete-user-confirm-input").value.trim();
  if (inputVal !== userId) return;

  setDialogError("user-ops-error", "");
  const btn = document.getElementById("btn-confirm-delete-user");
  await withBusyButton(
    btn,
    async () => {
      try {
        await api.deleteUser(userId);
        rideDetailCache.invalidateUser(userId);
        document.getElementById("dialog-user-ops").close();
        showToast(`已永久清空用户 ${userId} 的全部云端数据`, "success");
        if (state.selectedUserId === userId) {
          state.selectedUserId = null;
          state.selectedRideId = null;
          state.rideDetail = null;
        }
        await loadUsers(true);
      } catch (err) {
        setDialogError("user-ops-error", err.message);
        btn.disabled = false;
      }
    },
    { restoreDisabled: false }
  );
}

// MARK: - Rides Table, Filters, GPX Import & Multi-Select Merge

function updateRidesHeaderTitle() {
  const user = getSelectedUser();
  const titleEl = document.getElementById("rides-panel-title");
  titleEl.textContent = user ? `${userDisplayName(user)} 的骑行记录` : "骑行记录";
}

function updateResetFilterVisibility() {
  const hasFilter = Boolean(
    state.filters.q.trim() ||
    state.filters.startDate ||
    state.filters.endDate ||
    state.filters.sortBy !== "startDate" ||
    state.filters.sortOrder !== "desc"
  );
  document.getElementById("btn-reset-filters").hidden = !hasFilter;
}

async function loadUserRides() {
  updateRidesHeaderTitle();
  updateResetFilterVisibility();
  const hostEl = document.getElementById("rides-table-host");
  const badgeEl = document.getElementById("rides-count-badge");

  const reqSeq = ++ridesRequestSeq;
  if (ridesAbortController) {
    ridesAbortController.abort();
    ridesAbortController = null;
  }

  const targetUserId = state.selectedUserId;
  if (!targetUserId) {
    clear(hostEl);
    rideRowById.clear();
    badgeEl.textContent = "未选择用户";
    return;
  }

  const controller = new AbortController();
  ridesAbortController = controller;
  badgeEl.textContent = "加载中";
  try {
    const res = await api.listUserRides(
      targetUserId,
      {
        q: state.filters.q,
        start_date: state.filters.startDate,
        end_date: state.filters.endDate,
        sort_by: state.filters.sortBy,
        sort_order: state.filters.sortOrder,
        limit: 300,
      },
      { signal: controller.signal }
    );
    if (reqSeq !== ridesRequestSeq || state.selectedUserId !== targetUserId) return;
    state.rides = Array.isArray(res.rides) ? res.rides : [];
    state.ridesTotal = res.total || state.rides.length;
    badgeEl.textContent = `共 ${state.ridesTotal} 条`;
    renderRidesTable();
  } catch (err) {
    if (err?.name === "AbortError" || reqSeq !== ridesRequestSeq || state.selectedUserId !== targetUserId) {
      return;
    }
    clear(hostEl);
    rideRowById.clear();
    hostEl.appendChild(el("div", { className: "inline-error", text: err.message }));
  } finally {
    if (ridesAbortController === controller) {
      ridesAbortController = null;
    }
  }
}

function renderRidesTable() {
  const hostEl = document.getElementById("rides-table-host");
  clear(hostEl);
  rideRowById.clear();

  if (!state.selectedUserId) return;

  if (state.rides.length === 0) {
    hostEl.appendChild(
      el(
        "div",
        { className: "empty-state" },
        el("h3", { className: "empty-title", text: "暂无匹配骑行记录" }),
        el("p", { className: "empty-desc", text: "可调整筛选条件，或直接将 .gpx 文件拖入此卡片导入。" })
      )
    );
    return;
  }

  const headRow = el("tr");
  if (state.mergeMode) {
    headRow.appendChild(el("th", { className: "col-check", text: "选" }));
  }
  headRow.append(
    el("th", { text: "骑行" }),
    el("th", { className: "col-time", text: "时间" }),
    el("th", { className: "col-num", text: "里程" }),
    el("th", { className: "col-num", text: "均速" }),
    el("th", { className: "col-num", text: "时长" }),
    el("th", { className: "col-num", text: "爬升" }),
    el("th", { className: "col-num", text: "均心率" }),
    el("th", { className: "col-num", text: "均功" }),
    el("th", { className: "col-num", text: "均踏频" }),
    el("th", { className: "col-action", text: "操作" })
  );

  const tbody = el("tbody");
  tbody.addEventListener("click", (e) => {
    const target = e.target;
    if (target instanceof HTMLInputElement && target.type === "checkbox") {
      return;
    }
    const row = target instanceof Element ? target.closest("tr[data-ride-id]") : null;
    if (!row) return;
    const rideId = row.dataset.rideId;
    if (!rideId) return;
    if (state.mergeMode) {
      toggleMergeSelection(rideId);
    } else {
      selectRide(rideId);
    }
  });
  tbody.addEventListener("change", (e) => {
    const target = e.target;
    if (!(target instanceof HTMLInputElement) || target.type !== "checkbox") return;
    const row = target.closest("tr[data-ride-id]");
    const rideId = row?.dataset.rideId;
    if (!rideId) return;
    toggleMergeSelection(rideId, target.checked);
  });
  tbody.addEventListener("keydown", (e) => {
    if (state.mergeMode) return;
    const row = e.target instanceof Element ? e.target.closest("tr[data-ride-id]") : null;
    if (!row || e.target !== row) return;
    const rideId = row.dataset.rideId;
    if (!rideId) return;
    if (e.key === "Enter") {
      e.preventDefault();
      selectRide(rideId);
    } else if (e.key === " ") {
      e.preventDefault();
    }
  });
  tbody.addEventListener("keyup", (e) => {
    if (state.mergeMode || e.key !== " ") return;
    const row = e.target instanceof Element ? e.target.closest("tr[data-ride-id]") : null;
    if (!row || e.target !== row) return;
    const rideId = row.dataset.rideId;
    if (!rideId) return;
    e.preventDefault();
    selectRide(rideId);
  });

  const frag = document.createDocumentFragment();
  for (const ride of state.rides) {
    const isChecked = state.mergeSelectedIds.has(ride.id);
    const cleanedLoc = cleanLocationName(ride.locationName);

    const row = el("tr", {
      className: `is-clickable${state.mergeMode && isChecked ? " is-checked" : ""}`,
      tabindex: state.mergeMode ? undefined : "0",
      dataset: { rideId: ride.id },
    });

    if (state.mergeMode) {
      row.appendChild(
        el(
          "td",
          { className: "col-check" },
          el("input", {
            type: "checkbox",
            checked: isChecked,
            "aria-label": `选择 ${ride.title}`,
          })
        )
      );
    }

    const titleCell = el(
      "td",
      {},
      el(
        "div",
        { className: "ride-cell-main" },
        el(
          "div",
          { className: "ride-cell-title-row" },
          el("span", { className: "ride-cell-title", text: ride.title, title: ride.title }),
          ride.hasAiReport ? el("span", { className: "inline-marker", text: "AI" }) : null
        ),
        cleanedLoc
          ? el("span", { className: "ride-cell-loc", text: cleanedLoc, title: cleanedLoc })
          : null
      )
    );

    row.append(
      titleCell,
      el("td", { className: "col-time", text: formatDateTimeCompact(ride.startDate) }),
      buildNumCell(formatDistanceKm(ride.totalDistance), "km"),
      buildNumCell(formatSpeedKmh(ride.averageMovingSpeed), "km/h"),
      buildNumCell(formatDuration(ride.movingTime), ""),
      buildNumCell(formatNumber(ride.totalElevationGain, 0, "0"), "m"),
      ride.averageHeartRate
        ? buildNumCell(String(ride.averageHeartRate), "bpm")
        : el("td", { className: "col-num num-muted", text: "--" }),
      ride.averagePower
        ? buildNumCell(String(Math.round(ride.averagePower)), "W")
        : el("td", { className: "col-num num-muted", text: "--" }),
      ride.averageCadence
        ? buildNumCell(String(ride.averageCadence), "RPM")
        : el("td", { className: "col-num num-muted", text: "--" }),
      el(
        "td",
        { className: "col-action" },
        el("span", { className: "row-action-label", text: state.mergeMode ? (isChecked ? "已选" : "选择") : "详情" })
      )
    );

    rideRowById.set(ride.id, row);
    frag.appendChild(row);
  }
  tbody.appendChild(frag);

  hostEl.appendChild(
    el(
      "div",
      {
        className: "table-wrap",
        tabindex: "0",
        role: "region",
        "aria-label": "骑行记录列表",
      },
      el("table", { className: "data-table rides-table" }, el("thead", {}, headRow), tbody)
    )
  );
}

function updateRideRowMetadataInPlace(ride) {
  const row = rideRowById.get(ride.id);
  if (!row) return;
  const titleEl = row.querySelector(".ride-cell-title");
  if (titleEl) {
    titleEl.textContent = ride.title;
    titleEl.title = ride.title;
  }
  const mainEl = row.querySelector(".ride-cell-main");
  if (mainEl) {
    const cleanedLoc = cleanLocationName(ride.locationName);
    let locEl = mainEl.querySelector(".ride-cell-loc");
    if (cleanedLoc) {
      if (!locEl) {
        locEl = el("span", { className: "ride-cell-loc" });
        mainEl.appendChild(locEl);
      }
      locEl.textContent = cleanedLoc;
      locEl.title = cleanedLoc;
    } else if (locEl) {
      locEl.remove();
    }
  }
  const titleRow = row.querySelector(".ride-cell-title-row");
  if (titleRow && ride.hasAiReport && !titleRow.querySelector(".inline-marker")) {
    titleRow.appendChild(el("span", { className: "inline-marker", text: "AI" }));
  }
}

function buildNumCell(val, unit) {
  return el(
    "td",
    { className: "col-num" },
    el("span", { className: "num-val", text: val }),
    unit ? el("span", { className: "num-unit", text: unit }) : null
  );
}

// Merge Mode
function toggleMergeMode() {
  if (!state.selectedUserId) {
    showToast("请先选择一位用户", "error");
    return;
  }
  if (state.mergeMode) {
    exitMergeMode(true);
  } else {
    state.mergeMode = true;
    state.mergeSelectedIds.clear();
    document.getElementById("btn-toggle-merge").classList.add("is-active");
    document.getElementById("merge-bar").hidden = false;
    document.getElementById("merge-title-input").value = "";
    document.getElementById("merge-delete-originals").checked = false;
    updateMergeBar();
    renderRidesTable();
  }
}

function exitMergeMode(shouldRender = true) {
  state.mergeMode = false;
  state.mergeSelectedIds.clear();
  document.getElementById("btn-toggle-merge").classList.remove("is-active");
  document.getElementById("merge-bar").hidden = true;
  if (shouldRender) renderRidesTable();
}

function toggleMergeSelection(rideId, forcedChecked = null) {
  const nextChecked =
    typeof forcedChecked === "boolean" ? forcedChecked : !state.mergeSelectedIds.has(rideId);
  if (nextChecked) {
    state.mergeSelectedIds.add(rideId);
  } else {
    state.mergeSelectedIds.delete(rideId);
  }
  updateMergeBar();

  const row = rideRowById.get(rideId);
  if (row) {
    row.classList.toggle("is-checked", state.mergeMode && nextChecked);
    const cb = row.querySelector('input[type="checkbox"]');
    if (cb) cb.checked = nextChecked;
    const actionLabel = row.querySelector(".row-action-label");
    if (actionLabel && state.mergeMode) {
      actionLabel.textContent = nextChecked ? "已选" : "选择";
    }
  }
}

function updateMergeBar() {
  const count = state.mergeSelectedIds.size;
  document.getElementById("merge-count-label").textContent = `已选 ${count} 条骑行（至少 2 条）`;
  document.getElementById("btn-confirm-merge").disabled = count < 2;
}

async function handleConfirmMerge() {
  const targetUserId = state.selectedUserId;
  const selectedIds = [...state.mergeSelectedIds];
  if (!targetUserId || selectedIds.length < 2) return;
  const btn = document.getElementById("btn-confirm-merge");
  const newTitle = document.getElementById("merge-title-input").value.trim() || null;
  const deleteOriginals = document.getElementById("merge-delete-originals").checked;

  await withBusyButton(
    btn,
    async () => {
      try {
        const res = await api.mergeRides(targetUserId, {
          rideIds: selectedIds,
          newTitle,
          deleteOriginals,
        });
        rideDetailCache.invalidateUser(targetUserId);
        showToast(`合并完成：${res.ride.title}`, "success");
        await refreshSingleUserInRoster(targetUserId);
        if (state.selectedUserId === targetUserId) {
          exitMergeMode(false);
          await loadUserRides();
          if (state.selectedUserId === targetUserId) {
            await selectRide(res.ride.id, { forceRefresh: true });
          }
        }
      } catch (err) {
        showToast(err.message, "error");
        btn.disabled = false;
      }
    },
    { busyText: "合并中...", restoreText: "合并为一条", restoreDisabled: false }
  );
}

// GPX Upload & Drag-and-Drop
async function handleGpxFiles(files) {
  const targetUserId = state.selectedUserId;
  if (!targetUserId) {
    showToast("请先选择目标用户", "error");
    return;
  }
  const gpxFiles = [...files].filter(
    (f) => f.name.toLowerCase().endsWith(".gpx") || f.type.includes("xml")
  );
  if (gpxFiles.length === 0) {
    showToast("请选择有效的 .gpx 轨迹文件", "error");
    return;
  }

  let lastImportedId = null;
  let successCount = 0;
  for (const file of gpxFiles) {
    try {
      showToast(`正在导入 ${file.name}...`);
      const res = await api.importGpx(targetUserId, file);
      lastImportedId = res.ride.id;
      successCount += 1;
      showToast(`导入成功：${res.ride.title}（${res.importedPointCount} 点）`, "success");
    } catch (err) {
      showToast(`导入 ${file.name} 失败：${err.message}`, "error");
    }
  }

  if (successCount > 0) {
    rideDetailCache.invalidateUser(targetUserId);
    await refreshSingleUserInRoster(targetUserId);
    if (state.selectedUserId === targetUserId) {
      await loadUserRides();
      if (lastImportedId && state.selectedUserId === targetUserId) {
        await selectRide(lastImportedId);
      }
    }
  }
}

function setupGpxDropZone() {
  const panel = document.getElementById("rides-panel");
  const overlay = document.getElementById("gpx-drop-overlay");
  let dragDepth = 0;

  const isFileDrag = (e) => {
    const types = e.dataTransfer?.types;
    return Boolean(types && Array.from(types).includes("Files"));
  };
  const resetOverlay = () => {
    dragDepth = 0;
    overlay.hidden = true;
  };

  panel.addEventListener("dragenter", (e) => {
    if (!state.selectedUserId || !isFileDrag(e)) return;
    e.preventDefault();
    dragDepth += 1;
    overlay.hidden = false;
  });

  panel.addEventListener("dragover", (e) => {
    if (!state.selectedUserId || !isFileDrag(e)) return;
    e.preventDefault();
    e.dataTransfer.dropEffect = "copy";
  });

  panel.addEventListener("dragleave", () => {
    if (dragDepth === 0) return;
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) overlay.hidden = true;
  });

  panel.addEventListener("drop", (e) => {
    const hasFiles = isFileDrag(e);
    resetOverlay();
    if (!hasFiles) return;
    e.preventDefault();
    if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length > 0) {
      handleGpxFiles(e.dataTransfer.files);
    }
  });

  window.addEventListener("dragend", resetOverlay);
  window.addEventListener("blur", resetOverlay);
}

// MARK: - Ride Detail View

async function selectRide(rideId, { forceRefresh = false } = {}) {
  const userId = state.selectedUserId;
  if (!userId) return;
  const reqSeq = ++rideDetailRequestSeq;
  state.selectedRideId = rideId;
  exitCropMode();

  if (!forceRefresh) {
    const cached = rideDetailCache.get(userId, rideId);
    if (cached) {
      state.rideDetail = cached;
      renderRideDetail(cached);
      setActiveView("detail");
      return;
    }
  }

  try {
    const detail = await api.getRideDetail(userId, rideId, 1200);
    if (
      reqSeq !== rideDetailRequestSeq ||
      state.selectedUserId !== userId ||
      state.selectedRideId !== rideId ||
      state.activeView === "system"
    ) {
      return;
    }
    rideDetailCache.set(userId, rideId, detail);
    state.rideDetail = detail;
    renderRideDetail(detail);
    setActiveView("detail");
  } catch (err) {
    if (reqSeq !== rideDetailRequestSeq || state.selectedUserId !== userId) {
      return;
    }
    showToast(`加载骑行详情失败：${err.message}`, "error");
  }
}

function renderRideDetail(detail) {
  const { ride, totalTrackPointCount, previewTrackPoints, aiReport } = detail;
  const user = getSelectedUser();

  document.getElementById("detail-breadcrumb-user").textContent = user
    ? `${userDisplayName(user)} / ${ride.title}`
    : ride.title;

  document.getElementById("detail-title").textContent = ride.title;
  document.getElementById("detail-hk-badge").hidden = !ride.healthKitWorkoutUUID;

  const metaRow = document.getElementById("detail-meta-row");
  clear(metaRow);
  const cleanedLoc = cleanLocationName(ride.locationName);
  if (cleanedLoc) {
    metaRow.appendChild(el("span", { className: "detail-meta-location", text: cleanedLoc }));
  }
  metaRow.appendChild(el("span", { text: formatDateRange(ride.startDate, ride.endDate) }));
  metaRow.appendChild(el("span", { className: "mono", text: `ID ${ride.id.slice(0, 8)}` }));

  document.getElementById("btn-ride-crop").disabled = totalTrackPointCount < 2;

  // 核心指标网格（宽松自适应，含条件踏频）
  const metricsGrid = document.getElementById("detail-metrics-grid");
  clear(metricsGrid);

  const metricDefs = [
    {
      label: "总里程",
      val: formatDistanceKm(ride.totalDistance),
      unit: "km",
      sub: `轨迹 ${totalTrackPointCount} 点`,
    },
    {
      label: "平均速度",
      val: formatSpeedKmh(ride.averageMovingSpeed),
      unit: "km/h",
      sub: `最高速度 ${formatSpeedKmh(ride.maxSpeed)} km/h`,
    },
    {
      label: "移动时长",
      val: formatDuration(ride.movingTime),
      unit: "",
      sub: `总耗时 ${formatDuration(ride.elapsedTime)}`,
    },
    {
      label: "累计爬升",
      val: formatNumber(ride.totalElevationGain, 0, "0"),
      unit: "m",
      sub: `下降 ${formatNumber(ride.totalElevationLoss, 0, "0")} m`,
    },
    {
      label: "平均心率",
      val: ride.averageHeartRate ? String(ride.averageHeartRate) : "--",
      unit: ride.averageHeartRate ? "bpm" : "",
      sub: ride.maxHeartRate ? `峰值 ${ride.maxHeartRate} bpm` : "未采集心率",
    },
    {
      label: "平均功率",
      val: ride.averagePower ? String(Math.round(ride.averagePower)) : "--",
      unit: ride.averagePower ? "W" : "",
      sub: ride.maxPower ? `峰值 ${Math.round(ride.maxPower)} W` : "无功率数据",
    },
    {
      label: "标准化功率",
      val: ride.normalizedPowerWatts ? String(Math.round(ride.normalizedPowerWatts)) : "--",
      unit: ride.normalizedPowerWatts ? "W" : "",
      sub: "Coggan 30s NP",
    },
    {
      label: "活跃消耗",
      val: formatNumber(ride.activeCalories, 0, "0"),
      unit: "kcal",
      sub: `同步 ${formatDateTimeCompact(ride.syncedAt)}`,
    },
  ];

  if (ride.averageCadence || ride.maxCadence) {
    metricDefs.push({
      label: "平均踏频",
      val: ride.averageCadence ? String(ride.averageCadence) : "--",
      unit: ride.averageCadence ? "RPM" : "",
      sub: ride.maxCadence ? `峰值 ${ride.maxCadence} RPM` : "有效踩踏均值",
    });
  }

  for (const m of metricDefs) {
    metricsGrid.appendChild(
      el(
        "div",
        { className: "metric-tile" },
        el("div", { className: "metric-tile-label", text: m.label }),
        el(
          "div",
          { className: "metric-tile-value" },
          m.val,
          m.unit ? el("span", { className: "metric-tile-unit", text: m.unit }) : null
        ),
        el("div", { className: "metric-tile-sub", text: m.sub })
      )
    );
  }

  // 地图与多维图表
  document.getElementById("map-point-caption").textContent =
    previewTrackPoints.length < totalTrackPointCount
      ? `降采样预览 ${previewTrackPoints.length} / ${totalTrackPointCount} 点`
      : `完整轨迹 ${totalTrackPointCount} 点`;

  document.getElementById("map-hover-readout").hidden = true;
  mapCanvas.setTrackPoints(previewTrackPoints);
  chartsPanel.setTrackPoints(previewTrackPoints);

  // E-TUBE 风格档位与齿比使用率
  renderGearUsageCard(detail.gearUsage || null);

  // AI 报告
  renderAiReport(aiReport);
}

function formatGearDuration(seconds) {
  const clamped = Math.max(0, Math.round(Number(seconds) || 0));
  const hours = Math.floor(clamped / 3600);
  const mins = Math.floor((clamped % 3600) / 60);
  const secs = clamped % 60;
  if (hours > 0) {
    return mins > 0 ? `${hours}小时${String(mins).padStart(2, "0")}分` : `${hours}小时`;
  }
  if (mins > 0) {
    return `${mins}分${String(secs).padStart(2, "0")}秒`;
  }
  return `${secs}秒`;
}

function formatGearPct(pct) {
  const val = Number(pct);
  if (!Number.isFinite(val) || val <= 0) return "0%";
  if (val < 0.5) return "<1%";
  return `${Math.round(val)}%`;
}

function formatGearCogDetailLine(cog) {
  const parts = [`${cog.label} (${cog.rearGearIndex}档)`];
  if (Number(cog.durationSeconds) > 0) {
    parts.push(`${formatGearDuration(cog.durationSeconds)} (${formatGearPct(cog.usagePct)})`);
  } else {
    parts.push("未使用");
  }
  if (cog.avgSpeedKmh !== null && cog.avgSpeedKmh !== undefined && Number(cog.avgSpeedKmh) > 0) {
    parts.push(`均速 ${Number(cog.avgSpeedKmh).toFixed(1)} km/h`);
  }
  if (cog.avgCadenceRpm !== null && cog.avgCadenceRpm !== undefined && Number(cog.avgCadenceRpm) > 0) {
    parts.push(`踏频 ${Math.round(Number(cog.avgCadenceRpm))} RPM`);
  }
  return parts.join(" · ");
}

function renderGearUsageCard(gearUsage) {
  const cardEl = document.getElementById("gear-usage-card");
  const specEl = document.getElementById("gear-spec-caption");
  const bodyEl = document.getElementById("gear-usage-body");
  if (!cardEl || !bodyEl) return;

  clear(bodyEl);
  const groups = Array.isArray(gearUsage?.groups) ? gearUsage.groups : [];
  if (!gearUsage || groups.length === 0) {
    cardEl.hidden = true;
    if (specEl) specEl.textContent = "";
    return;
  }

  cardEl.hidden = false;
  if (specEl) {
    specEl.textContent = gearUsage.drivetrainLabel || "";
  }

  const mostUsed = gearUsage.mostUsedGear || null;
  const totalShifts = Number(gearUsage.totalShifts) || 0;
  const frontShifts = Number(gearUsage.frontShifts) || 0;
  const rearShifts = Number(gearUsage.rearShifts) || 0;
  const rawAvgRatio =
    gearUsage.weightedAverageRatio !== null && gearUsage.weightedAverageRatio !== undefined
      ? Number(gearUsage.weightedAverageRatio)
      : NaN;
  const avgRatio = Number.isFinite(rawAvgRatio) && rawAvgRatio > 0 ? rawAvgRatio : null;
  const movingSec = Number(gearUsage.totalGearMovingSeconds) || 0;
  const rawMostUsedRatio =
    mostUsed && mostUsed.ratio !== null && mostUsed.ratio !== undefined
      ? Number(mostUsed.ratio)
      : NaN;
  const mostUsedSub = mostUsed
    ? Number.isFinite(rawMostUsedRatio) && rawMostUsedRatio > 0
      ? `齿比 ${rawMostUsedRatio.toFixed(2)} · 占 ${formatGearPct(mostUsed.usagePct)}`
      : `占 ${formatGearPct(mostUsed.usagePct)}`
    : "--";

  // 1. 3 列无框核心速览（总换挡 ｜ 主力齿比 ｜ 平均齿比）
  const shiftSub = !gearUsage.isSingleChainring && frontShifts > 0
    ? `前拨 ${frontShifts} · 后拨 ${rearShifts}`
    : "防抖有效换挡";
  const summaryStrip = el(
    "div",
    { className: "gear-summary-strip tabular" },
    el(
      "div",
      { className: "gear-summary-cell" },
      el("span", { className: "metric-label", text: "总换挡" }),
      el(
        "div",
        { className: "gear-summary-val" },
        String(totalShifts),
        el("span", { className: "metric-unit", text: "次" })
      ),
      el("span", { className: "gear-summary-sub", text: shiftSub })
    ),
    el(
      "div",
      { className: "gear-summary-cell" },
      el("span", { className: "metric-label", text: "主力齿比" }),
      el("div", {
        className: "gear-summary-val is-brand",
        text: mostUsed?.label || "--",
      }),
      el("span", {
        className: "gear-summary-sub",
        text: mostUsedSub,
      })
    ),
    el(
      "div",
      { className: "gear-summary-cell" },
      el("span", { className: "metric-label", text: "平均齿比" }),
      el("div", {
        className: "gear-summary-val",
        text: avgRatio !== null ? avgRatio.toFixed(2) : "--",
      }),
      el("span", {
        className: "gear-summary-sub",
        text: movingSec > 0 ? `有效移动 ${formatGearDuration(movingSec)}` : "--",
      })
    )
  );
  bodyEl.appendChild(summaryStrip);

  // 2. 选中/悬停飞轮单行联动明细条
  const defaultHint = "点击或悬停任意飞轮柱，查看该档时长、均速与踏频明细";
  const detailBarAccent = el("span", { className: "gear-detail-accent" });
  const detailBarText = el("span", { className: "gear-detail-text", text: defaultHint });
  const detailStrip = el("div", { className: "gear-detail-strip tabular" }, detailBarAccent, detailBarText);
  bodyEl.appendChild(detailStrip);

  const allCogs = groups.flatMap((g) => (Array.isArray(g.cogs) ? g.cogs : []));
  const maxPct = allCogs.reduce((acc, c) => Math.max(acc, Number(c.usagePct) || 0), 0);

  let selectedCogId = null;
  const colNodesById = new Map();
  const cogById = new Map();

  function refreshSelection(activeCogId) {
    const activeCog = activeCogId ? cogById.get(activeCogId) || null : null;
    if (activeCog) {
      detailBarAccent.classList.add("is-active");
      detailBarText.classList.add("is-active");
      detailBarText.textContent = formatGearCogDetailLine(activeCog);
    } else {
      detailBarAccent.classList.remove("is-active");
      detailBarText.classList.remove("is-active");
      detailBarText.textContent = defaultHint;
    }
    for (const [cid, node] of colNodesById.entries()) {
      node.classList.toggle("is-selected", cid === activeCogId);
      node.classList.toggle("is-dimmed", Boolean(activeCogId) && cid !== activeCogId);
      node.setAttribute("aria-pressed", cid === selectedCogId ? "true" : "false");
    }
  }

  // 3. 12 速飞轮使用率柱状图（轻/大飞轮 34T -> 重/小飞轮 11T）
  const groupsHost = el("div", { className: "gear-groups-stack" });
  for (const group of groups) {
    const cogs = Array.isArray(group.cogs) ? group.cogs : [];
    const groupBlock = el("div", { className: "gear-group-block" });

    if (!gearUsage.isSingleChainring) {
      groupBlock.appendChild(
        el(
          "div",
          { className: "gear-group-head tabular" },
          el("span", { className: "gear-group-title", text: group.title || "" }),
          el("span", { className: "gear-group-pct", text: formatGearPct(group.usagePct) })
        )
      );
    }

    const barsRow = el("div", {
      className: "gear-bars-row tabular",
      style: { gridTemplateColumns: `repeat(${Math.max(1, cogs.length)}, minmax(0, 1fr))` },
    });
    for (const cog of cogs) {
      const cid = String(cog.id ?? `${cog.frontGearIndex ?? 0}-${cog.rearGearIndex}`);
      cogById.set(cid, cog);

      const hasUsage = Number(cog.durationSeconds) > 0;
      const isMostUsed = Boolean(mostUsed && cid === String(mostUsed.id) && hasUsage);
      const normRatio = hasUsage && maxPct > 0
        ? Math.min(1, Math.max(0, (Number(cog.usagePct) || 0) / maxPct))
        : 0;
      const heightPx = hasUsage ? Math.max(6, Math.round(normRatio * 112)) : 3;

      const colClass = [
        "gear-bar-col",
        hasUsage ? "has-usage" : "is-unused",
        isMostUsed ? "is-most-used" : "",
      ].filter(Boolean).join(" ");

      const colBtn = el(
        "button",
        {
          type: "button",
          className: colClass,
          "aria-label": formatGearCogDetailLine(cog),
          "aria-pressed": "false",
          onClick: () => {
            selectedCogId = selectedCogId === cid ? null : cid;
            refreshSelection(selectedCogId);
          },
          onMouseenter: () => {
            refreshSelection(cid);
          },
          onMouseleave: () => {
            refreshSelection(selectedCogId);
          },
        },
        el("span", {
          className: "gear-bar-pct",
          text: hasUsage ? formatGearPct(cog.usagePct) : "",
        }),
        el(
          "div",
          { className: "gear-bar-track" },
          el("span", {
            className: "gear-bar-fill",
            style: { height: `${heightPx}px` },
          })
        ),
        el("span", {
          className: "gear-bar-teeth",
          text: `${cog.rearTeeth}T`,
        })
      );

      colNodesById.set(cid, colBtn);
      barsRow.appendChild(colBtn);
    }

    groupBlock.appendChild(barsRow);
    groupsHost.appendChild(groupBlock);
  }
  bodyEl.appendChild(groupsHost);

  // 4. 轻重方向底标
  bodyEl.appendChild(
    el(
      "div",
      { className: "gear-axis-footer" },
      el("span", { text: "轻 · 大飞轮" }),
      el("span", { text: "重 · 小飞轮" })
    )
  );
}

function handleChartHover(idx) {
  mapCanvas.setHoverIndex(idx);
  const readoutEl = document.getElementById("map-hover-readout");
  const pts = state.rideDetail?.previewTrackPoints || [];
  if (idx === null || !pts[idx]) {
    readoutEl.hidden = true;
    return;
  }
  const pt = pts[idx];
  const parts = [
    `${((Number(pt.distanceFromStart) || 0) / 1000).toFixed(2)} km`,
    `${formatSpeedKmh(pt.speed)} km/h`,
    `海拔 ${formatNumber(pt.altitude, 0, "0")} m`,
  ];
  if (pt.heartRate) parts.push(`心率 ${pt.heartRate} bpm`);
  const gatedPower = effectiveTrackPower(pt);
  if (gatedPower !== null && gatedPower > 0) {
    parts.push(`功率 ${Math.round(gatedPower)} W`);
  }
  if (pt.cadence !== null && pt.cadence !== undefined && Number.isFinite(Number(pt.cadence))) {
    parts.push(`踏频 ${Math.round(Number(pt.cadence))} RPM`);
  }
  if (pt.frontGearTeeth && pt.rearGearTeeth) {
    parts.push(`档位 ${pt.frontGearTeeth}×${pt.rearGearTeeth}T`);
  }
  readoutEl.textContent = parts.join(" · ");
  readoutEl.hidden = false;
}

// MARK: - AI Ride Analysis Section

function aiToneClass(tone) {
  const allowed = new Set(["orange", "green", "blue", "red", "neutral"]);
  const cleaned = typeof tone === "string" ? tone.trim().toLowerCase() : "neutral";
  return `ai-tone-${allowed.has(cleaned) ? cleaned : "neutral"}`;
}

function renderAiReport(report) {
  const bodyEl = document.getElementById("ai-report-body");
  const captionEl = document.getElementById("ai-model-caption");
  const regenBtn = document.getElementById("btn-ai-regenerate");
  clear(bodyEl);

  if (!report) {
    captionEl.textContent = "尚未生成";
    regenBtn.textContent = "生成分析";
    bodyEl.appendChild(
      el("p", {
        className: "ai-empty",
        text: "当前骑行暂无 AI 分析缓存，点击右上角按钮即可生成。",
      })
    );
    return;
  }

  captionEl.textContent = `${report.model} · v${report.schemaVersion}`;
  regenBtn.textContent = "重新生成";

  bodyEl.appendChild(
    el(
      "div",
      { className: "ai-head-row" },
      el(
        "div",
        { className: "ai-tag-group" },
        el("div", { className: `ai-tag ${aiToneClass(report.tagTone)}`, text: report.tag || "骑行简报" })
      ),
      el("span", { className: "ai-generated-at tabular", text: `生成于 ${formatDateTimeLocal(report.generatedAt)}` })
    )
  );

  // 顶栏 3 枚确定性速览（无嵌套灰盒，轻量竖线分隔）
  const quickStats = Array.isArray(report.visual?.quick_stats) ? report.visual.quick_stats : [];
  if (quickStats.length > 0) {
    const strip = el("div", { className: "ai-quick-stats tabular" });
    for (const stat of quickStats) {
      strip.appendChild(
        el(
          "div",
          { className: "ai-quick-stat" },
          el("span", { className: "ai-quick-stat-label", text: stat.label || "--" }),
          el("span", { className: `ai-quick-stat-val ${aiToneClass(stat.tone)}`, text: stat.value || "--" })
        )
      );
    }
    bodyEl.appendChild(strip);
  }

  bodyEl.appendChild(el("p", { className: "ai-summary", text: report.summary || "" }));

  // 强度分布（百分比 + 精准分钟数）
  const ib = report.visual?.intensity_breakdown;
  if (ib) {
    const segs = [
      { key: "recovery", minKey: "recovery_minutes", label: "恢复", pct: Number(ib.recovery) || 0, cls: "seg-recovery" },
      { key: "aerobic", minKey: "aerobic_minutes", label: "有氧", pct: Number(ib.aerobic) || 0, cls: "seg-aerobic" },
      { key: "tempo", minKey: "tempo_minutes", label: "节奏", pct: Number(ib.tempo) || 0, cls: "seg-tempo" },
      { key: "anaerobic", minKey: "anaerobic_minutes", label: "无氧", pct: Number(ib.anaerobic) || 0, cls: "seg-anaerobic" },
    ];
    const bar = el("div", { className: "ai-intensity-bar" });
    const legend = el("div", { className: "ai-intensity-legend" });
    for (const s of segs) {
      const mins = ib[s.minKey];
      const minsSuffix = typeof mins === "number" && Number.isFinite(mins) ? ` · ${mins.toFixed(1)}分` : "";
      if (s.pct > 0) {
        bar.appendChild(
          el("div", {
            className: `ai-intensity-seg ${s.cls}`,
            style: { width: `${s.pct}%` },
            title: `${s.label} ${s.pct}%${minsSuffix}`,
          })
        );
      }
      legend.appendChild(
        el(
          "span",
          { className: "ai-intensity-item" },
          el("span", { className: `chart-swatch ${s.cls}` }),
          `${s.label} ${s.pct}%${minsSuffix}`
        )
      );
    }

    bodyEl.appendChild(
      el(
        "div",
        { className: "ai-visual-section" },
        el("div", { className: "ai-visual-title", text: "心率强度分布" }),
        bar,
        legend
      )
    );
  }

  // 前后半程对比 + 近30天基线变化 + 踏频分布（仅在有数据时展示）
  const pace = report.visual?.pace_comparison;
  const deltas = Array.isArray(report.visual?.baseline_deltas) ? report.visual.baseline_deltas : [];
  const cadVis = report.visual?.cadence_visual;

  if (pace || deltas.length > 0 || cadVis) {
    const metaGrid = el("div", { className: "ai-visual-meta-grid tabular" });

    if (pace) {
      const diffPct = pace.speed_diff_pct;
      const diffText =
        typeof diffPct === "number" && Number.isFinite(diffPct)
          ? ` (${diffPct > 0 ? "+" : ""}${diffPct.toFixed(1)}%)`
          : "";
      const hrText =
        pace.first_half_hr_bpm != null && pace.second_half_hr_bpm != null
          ? ` · 心率 ${Math.round(pace.first_half_hr_bpm)} → ${Math.round(pace.second_half_hr_bpm)} bpm`
          : "";
      metaGrid.appendChild(
        el(
          "div",
          { className: "ai-visual-meta-item" },
          el("span", { className: "ai-visual-title", text: `前后半程 · ${pace.label || "配速对比"}` }),
          el("span", {
            className: "ai-visual-meta-val",
            text: `${formatNumber(pace.first_half_kmh, 1)} → ${formatNumber(pace.second_half_kmh, 1)} km/h${diffText}${hrText}`,
          })
        )
      );
    }

    if (deltas.length > 0) {
      const deltaRow = el("div", { className: "ai-deltas-inline" });
      for (const d of deltas) {
        deltaRow.appendChild(
          el(
            "span",
            { className: "ai-delta-chip" },
            el("span", { className: "ai-delta-label", text: `${d.label} ` }),
            el("strong", { className: aiToneClass(d.tone), text: d.value_text || "--" })
          )
        );
      }
      metaGrid.appendChild(
        el(
          "div",
          { className: "ai-visual-meta-item" },
          el("span", { className: "ai-visual-title", text: "对比近 30 天均值" }),
          deltaRow
        )
      );
    }

    if (cadVis) {
      const cadParts = [];
      if (cadVis.avg_rpm != null) cadParts.push(`均 ${cadVis.avg_rpm} RPM`);
      if (cadVis.max_rpm != null) cadParts.push(`峰 ${cadVis.max_rpm} RPM`);
      if (cadVis.coasting_pct != null) cadParts.push(`滑行 ${formatNumber(cadVis.coasting_pct, 1)}%`);
      if (cadVis.efficient_pct != null) cadParts.push(`高效区 ${formatNumber(cadVis.efficient_pct, 1)}%`);
      if (cadVis.low_heavy_pct != null && Number(cadVis.low_heavy_pct) > 0) {
        cadParts.push(`重齿比 ${formatNumber(cadVis.low_heavy_pct, 1)}%`);
      }
      metaGrid.appendChild(
        el(
          "div",
          { className: "ai-visual-meta-item" },
          el("span", { className: "ai-visual-title", text: "踏频与踩踏分布" }),
          el("span", { className: "ai-visual-meta-val", text: cadParts.join(" · ") || "--" })
        )
      );
    }

    bodyEl.appendChild(metaGrid);
  }

  // v4 结构化 3 条洞察（带 headline + 右侧醒目 metric 锚点；旧版回退 highlights）
  if (Array.isArray(report.insights) && report.insights.length > 0) {
    const list = el("div", { className: "ai-insights-list" });
    for (const ins of report.insights) {
      list.appendChild(
        el(
          "article",
          { className: "ai-insight-row" },
          el(
            "div",
            { className: "ai-insight-main" },
            el(
              "div",
              { className: "ai-insight-head" },
              el("span", { className: "ai-insight-category", text: ins.category || "洞察" }),
              el("h3", { className: "ai-insight-headline", text: ins.headline || "" })
            ),
            el("p", { className: "ai-insight-detail", text: ins.detail || "" })
          ),
          el(
            "div",
            { className: "ai-insight-metric tabular" },
            el("div", { className: `ai-insight-metric-val ${aiToneClass(ins.tone)}`, text: ins.metric || "--" }),
            el("div", { className: "ai-insight-metric-label", text: ins.metricLabel || "" })
          )
        )
      );
    }
    bodyEl.appendChild(list);
  } else if (Array.isArray(report.highlights) && report.highlights.length > 0) {
    const ul = el("ul", { className: "ai-highlights-list" });
    for (const item of report.highlights) {
      ul.appendChild(el("li", { text: item }));
    }
    bodyEl.appendChild(ul);
  }

  // 下次骑行目标 + 落地建议
  const nextTarget = report.nextRideTarget;
  if ((nextTarget && nextTarget.target) || report.advice) {
    const adviceBox = el("div", { className: "ai-advice-box" });
    if (nextTarget && nextTarget.target) {
      adviceBox.appendChild(
        el(
          "div",
          { className: "ai-next-target-row" },
          el("span", { className: "ai-advice-label", text: nextTarget.title || "下次骑行目标" }),
          el("span", { className: `ai-next-target-val ${aiToneClass(nextTarget.tone)}`, text: nextTarget.target })
        )
      );
    }
    if (report.advice) {
      adviceBox.appendChild(
        el(
          "p",
          { className: "ai-advice-text" },
          el("span", { className: "ai-advice-label", text: "落地建议" }),
          document.createTextNode(report.advice)
        )
      );
    }
    bodyEl.appendChild(adviceBox);
  }
}

async function handleRegenerateAiReport() {
  if (!state.selectedUserId || !state.selectedRideId) return;
  const targetUserId = state.selectedUserId;
  const targetRideId = state.selectedRideId;
  const btn = document.getElementById("btn-ai-regenerate");
  await withBusyButton(
    btn,
    async () => {
      try {
        const report = await api.generateRideAnalysis(targetUserId, targetRideId, true);
        const cachedDetail = rideDetailCache.get(targetUserId, targetRideId);
        if (cachedDetail) {
          cachedDetail.aiReport = report;
          rideDetailCache.set(targetUserId, targetRideId, cachedDetail);
        }
        const isStillSameDetail =
          state.selectedUserId === targetUserId &&
          state.selectedRideId === targetRideId &&
          state.rideDetail &&
          state.rideDetail.ride.id === targetRideId;
        if (isStillSameDetail) {
          state.rideDetail.aiReport = report;
          rideDetailCache.set(targetUserId, targetRideId, state.rideDetail);
          renderAiReport(report);
        }
        if (state.selectedUserId === targetUserId) {
          const targetRide = state.rides.find((r) => r.id === targetRideId);
          if (targetRide) {
            targetRide.hasAiReport = true;
            updateRideRowMetadataInPlace(targetRide);
          }
        }
        showToast("AI 骑行分析已更新", "success");
      } catch (err) {
        showToast(`AI 分析失败：${err.message}`, "error");
      }
    },
    {
      busyText: "生成中...",
      restoreText: (prev) => (state.rideDetail?.aiReport ? "重新生成" : prev),
    }
  );
}

// MARK: - Inline Dual-Slider Crop Panel

function toggleCropMode() {
  if (!state.rideDetail || state.rideDetail.previewTrackPoints.length < 2) {
    showToast("轨迹点不足，无法裁剪", "error");
    return;
  }
  if (state.cropMode) {
    exitCropMode();
    return;
  }

  state.cropMode = true;
  const maxPreviewIdx = state.rideDetail.previewTrackPoints.length - 1;
  state.cropStartPreviewIdx = 0;
  state.cropEndPreviewIdx = maxPreviewIdx;

  const startSlider = document.getElementById("crop-start-range");
  const endSlider = document.getElementById("crop-end-range");
  startSlider.min = "0";
  startSlider.max = String(maxPreviewIdx);
  startSlider.value = "0";
  endSlider.min = "0";
  endSlider.max = String(maxPreviewIdx);
  endSlider.value = String(maxPreviewIdx);

  document.getElementById("btn-ride-crop").classList.add("is-active");
  document.getElementById("crop-panel").hidden = false;
  syncCropPreview();
}

function exitCropMode() {
  state.cropMode = false;
  document.getElementById("btn-ride-crop").classList.remove("is-active");
  document.getElementById("crop-panel").hidden = true;
  if (mapCanvas) mapCanvas.setCropRange(null);
}

function syncCropPreview() {
  if (!state.cropMode || !state.rideDetail) return;
  const pts = state.rideDetail.previewTrackPoints;
  const maxIdx = pts.length - 1;

  const s = Math.max(0, Math.min(maxIdx - 1, state.cropStartPreviewIdx));
  const e = Math.max(s + 1, Math.min(maxIdx, state.cropEndPreviewIdx));
  state.cropStartPreviewIdx = s;
  state.cropEndPreviewIdx = e;

  document.getElementById("crop-start-range").value = String(s);
  document.getElementById("crop-end-range").value = String(e);

  const startPt = pts[s];
  const endPt = pts[e];
  const startKm = (Number(startPt.distanceFromStart) || 0) / 1000;
  const endKm = (Number(endPt.distanceFromStart) || 0) / 1000;
  const keepDistKm = Math.max(0, endKm - startKm);
  const keepOriginalPts = Math.max(2, (endPt.index ?? e) - (startPt.index ?? s) + 1);

  document.getElementById("crop-start-readout").textContent = `${startKm.toFixed(2)} km`;
  document.getElementById("crop-end-readout").textContent = `${endKm.toFixed(2)} km`;
  document.getElementById("crop-stats").textContent =
    `保留 ${keepOriginalPts} 点 · 约 ${keepDistKm.toFixed(2)} km`;

  const isTrimmed =
    (startPt.index ?? s) > 0 ||
    (endPt.index ?? e) < state.rideDetail.totalTrackPointCount - 1;
  document.getElementById("btn-crop-apply").disabled = !isTrimmed;

  mapCanvas.setCropRange({ startIdx: s, endIdx: e });
}

async function handleApplyCrop() {
  if (!state.cropMode || !state.rideDetail || !state.selectedUserId || !state.selectedRideId) return;
  const targetUserId = state.selectedUserId;
  const targetRideId = state.selectedRideId;
  const pts = state.rideDetail.previewTrackPoints;
  const startOrig = pts[state.cropStartPreviewIdx]?.index ?? state.cropStartPreviewIdx;
  const endOrig = pts[state.cropEndPreviewIdx]?.index ?? state.cropEndPreviewIdx;

  if (endOrig <= startOrig) {
    showToast("裁剪区间无效", "error");
    return;
  }

  const btn = document.getElementById("btn-crop-apply");
  await withBusyButton(
    btn,
    async () => {
      try {
        const res = await api.cropRide(targetUserId, targetRideId, startOrig, endOrig);
        rideDetailCache.invalidate(targetUserId, targetRideId);
        if (state.selectedUserId === targetUserId && state.selectedRideId === targetRideId) {
          exitCropMode();
        }
        showToast(`裁剪完成：保留 ${res.croppedPointCount} / ${res.originalPointCount} 点`, "success");
        await refreshSingleUserInRoster(targetUserId);
        if (state.selectedUserId === targetUserId) {
          await loadUserRides();
          if (state.selectedRideId === targetRideId) {
            await selectRide(targetRideId, { forceRefresh: true });
          }
        }
      } catch (err) {
        showToast(`裁剪失败：${err.message}`, "error");
        btn.disabled = false;
      }
    },
    { busyText: "重算中...", restoreText: "确认裁剪并重算", restoreDisabled: false }
  );
}

// MARK: - Copy Ride Modal

function openCopyRideDialog() {
  if (!state.rideDetail || !state.selectedUserId) return;
  const ride = state.rideDetail.ride;
  const selectEl = document.getElementById("copy-target-user");
  clear(selectEl);

  const others = state.users.filter((u) => u.userId !== state.selectedUserId);
  const candidates = others.length > 0 ? others : state.users;
  for (const u of candidates) {
    const label = u.alias && u.alias.trim() ? `${u.alias.trim()} (${u.userId})` : u.userId;
    selectEl.appendChild(el("option", { value: u.userId, text: label }));
  }

  document.getElementById("dlg-copy-sub").textContent =
    `源记录：${ride.title}（${formatDistanceKm(ride.totalDistance)} km）`;
  document.getElementById("copy-custom-title").value = "";
  document.getElementById("copy-clear-hr").checked = true;
  setDialogError("copy-ride-error", "");
  document.getElementById("dialog-copy-ride").showModal();
}

async function handleSubmitCopyRide(e) {
  e.preventDefault();
  if (!state.rideDetail || !state.selectedUserId) return;
  setDialogError("copy-ride-error", "");
  const targetUserId = document.getElementById("copy-target-user").value;
  if (!targetUserId) {
    setDialogError("copy-ride-error", "请选择目标用户");
    return;
  }
  const customTitle = document.getElementById("copy-custom-title").value.trim() || null;
  const clearHeartRate = document.getElementById("copy-clear-hr").checked;

  const sourceUserId = state.selectedUserId;
  const sourceRideId = state.rideDetail.ride.id;
  const btn = document.getElementById("btn-submit-copy");
  await withBusyButton(
    btn,
    async () => {
      try {
        const res = await api.copyRide({
          sourceUserId,
          sourceRideId,
          targetUserId,
          clearHeartRate,
          customTitle,
        });
        document.getElementById("dialog-copy-ride").close();
        const tgtUser = state.users.find((u) => u.userId === targetUserId);
        showToast(
          `已复制至 ${userDisplayName(tgtUser || { userId: targetUserId })}：${res.ride.title}`,
          "success"
        );
        await refreshSingleUserInRoster(targetUserId);
        if (targetUserId === state.selectedUserId) {
          await loadUserRides();
        }
      } catch (err) {
        setDialogError("copy-ride-error", `复制失败：${err.message}`);
      }
    },
    { busyText: "复制中...", restoreText: "立即复制" }
  );
}

// MARK: - Edit Ride Modal (Declarative Field Schema)

const RIDE_EDIT_FIELD_SCHEMA = [
  {
    id: "edit-title",
    key: "title",
    kind: "text",
    required: true,
    emptyError: "骑行标题不能为空",
    toInput: (r) => r.title || "",
  },
  {
    id: "edit-location",
    key: "locationName",
    kind: "text",
    toInput: (r) => r.locationName || "",
  },
  { id: "edit-start-date", key: "startDate", kind: "datetime" },
  { id: "edit-end-date", key: "endDate", kind: "datetime" },
  {
    id: "edit-distance-km",
    key: "totalDistance",
    kind: "float",
    scale: 1 / 1000,
    digits: 2,
    eps: 0.005,
    fromInput: (v) => Math.round(v * 1000 * 100) / 100,
  },
  { id: "edit-moving-sec", key: "movingTime", kind: "int", eps: 0.5 },
  { id: "edit-elapsed-sec", key: "elapsedTime", kind: "int", eps: 0.5 },
  {
    id: "edit-avg-speed",
    key: "averageMovingSpeed",
    kind: "float",
    scale: 3.6,
    digits: 1,
    eps: 0.05,
    fromInput: (v) => Math.round((v / 3.6) * 10000) / 10000,
  },
  {
    id: "edit-max-speed",
    key: "maxSpeed",
    kind: "float",
    scale: 3.6,
    digits: 1,
    eps: 0.05,
    fromInput: (v) => Math.round((v / 3.6) * 10000) / 10000,
  },
  { id: "edit-calories", key: "activeCalories", kind: "int", eps: 0.5 },
  { id: "edit-elev-gain", key: "totalElevationGain", kind: "float", scale: 1, digits: 1, eps: 0.05 },
  { id: "edit-elev-loss", key: "totalElevationLoss", kind: "float", scale: 1, digits: 1, eps: 0.05 },
  { id: "edit-avg-hr", key: "averageHeartRate", kind: "nullableInt" },
  { id: "edit-max-hr", key: "maxHeartRate", kind: "nullableInt" },
  { id: "edit-avg-power", key: "averagePower", kind: "nullableRounded" },
  { id: "edit-np-power", key: "normalizedPowerWatts", kind: "nullableRounded" },
  { id: "edit-max-power", key: "maxPower", kind: "nullableRounded" },
  { id: "edit-avg-cadence", key: "averageCadence", kind: "nullableInt" },
  { id: "edit-max-cadence", key: "maxCadence", kind: "nullableInt" },
];

function openEditRideDialog() {
  if (!state.rideDetail) return;
  const r = state.rideDetail.ride;
  document.getElementById("dlg-edit-sub").textContent = r.id;

  for (const field of RIDE_EDIT_FIELD_SCHEMA) {
    const input = document.getElementById(field.id);
    if (!input) continue;
    const raw = r[field.key];
    if (field.toInput) {
      input.value = field.toInput(r);
    } else if (field.kind === "datetime") {
      input.value = toDatetimeLocalInputValue(raw);
    } else if (field.kind === "float") {
      input.value = (Number(raw || 0) * (field.scale ?? 1)).toFixed(field.digits ?? 1);
    } else if (field.kind === "int") {
      input.value = Math.round(Number(raw) || 0);
    } else if (field.kind === "nullableRounded") {
      input.value = raw !== null && raw !== undefined ? Math.round(raw) : "";
    } else {
      input.value = raw ?? "";
    }
  }

  setDialogError("edit-ride-error", "");
  document.getElementById("dialog-edit-ride").showModal();
}

async function handleSubmitEditRide(e) {
  e.preventDefault();
  if (!state.rideDetail || !state.selectedUserId) return;
  setDialogError("edit-ride-error", "");
  const orig = state.rideDetail.ride;
  const payload = {};

  for (const field of RIDE_EDIT_FIELD_SCHEMA) {
    const elNode = document.getElementById(field.id);
    if (!elNode) continue;
    if (field.kind === "text") {
      const next = elNode.value.trim();
      if (field.required && !next) {
        setDialogError("edit-ride-error", field.emptyError || "字段不能为空");
        return;
      }
      if (next !== (orig[field.key] || "")) payload[field.key] = next;
    } else if (field.kind === "datetime") {
      const nextLocal = elNode.value;
      if (nextLocal) {
        const nextIso = fromDatetimeLocalInputValue(nextLocal);
        if (!nextIso) {
          setDialogError("edit-ride-error", "日期时间格式无效");
          return;
        }
        const nextMs = Date.parse(nextIso);
        const origMs = orig[field.key] ? Date.parse(orig[field.key]) : NaN;
        if (!Number.isFinite(origMs) || Math.abs(nextMs - origMs) >= 1000) {
          payload[field.key] = nextIso;
        }
      }
    } else {
      const rawStr = elNode.value.trim();
      const numVal = rawStr === "" ? null : Number(rawStr);
      if (numVal !== null && !Number.isFinite(numVal)) {
        setDialogError("edit-ride-error", "请输入有效数字");
        return;
      }
      if (field.kind === "float" || field.kind === "int") {
        const scale = field.scale ?? 1;
        if (numVal !== null && Math.abs(numVal - Number(orig[field.key] || 0) * scale) > field.eps) {
          payload[field.key] = field.fromInput ? field.fromInput(numVal) : numVal;
        }
      } else if (field.kind === "nullableRounded") {
        const origRounded =
          orig[field.key] !== null && orig[field.key] !== undefined ? Math.round(orig[field.key]) : null;
        if (numVal !== origRounded) payload[field.key] = numVal;
      } else if (field.kind === "nullableInt") {
        if (numVal !== (orig[field.key] ?? null)) {
          payload[field.key] = numVal === null ? null : Math.round(numVal);
        }
      }
    }
  }

  if (Object.keys(payload).length === 0) {
    document.getElementById("dialog-edit-ride").close();
    showToast("未检测到字段改动");
    return;
  }

  const targetUserId = state.selectedUserId;
  const targetRideId = orig.id;
  const btn = document.getElementById("btn-submit-edit");
  const changedKeys = Object.keys(payload);
  const isMetadataOnlyPatch = changedKeys.every((k) => k === "title" || k === "locationName");
  await withBusyButton(btn, async () => {
    try {
      const updatedRide = await api.patchRide(targetUserId, targetRideId, payload);
      document.getElementById("dialog-edit-ride").close();
      showToast("骑行记录已更新", "success");
      const isSameDetail =
        state.selectedUserId === targetUserId &&
        state.selectedRideId === targetRideId &&
        state.rideDetail &&
        state.rideDetail.ride.id === targetRideId;
      if (isMetadataOnlyPatch && updatedRide) {
        const cachedDetail = rideDetailCache.get(targetUserId, targetRideId);
        if (cachedDetail) {
          cachedDetail.ride = { ...cachedDetail.ride, ...updatedRide };
          rideDetailCache.set(targetUserId, targetRideId, cachedDetail);
        }
        if (isSameDetail) {
          state.rideDetail.ride = { ...state.rideDetail.ride, ...updatedRide };
          rideDetailCache.set(targetUserId, targetRideId, state.rideDetail);
          renderRideDetail(state.rideDetail);
        }
        if (state.selectedUserId === targetUserId) {
          const listRide = state.rides.find((r) => r.id === targetRideId);
          if (listRide) {
            Object.assign(listRide, updatedRide);
            updateRideRowMetadataInPlace(listRide);
          }
        }
      } else {
        rideDetailCache.invalidate(targetUserId, targetRideId);
        await refreshSingleUserInRoster(targetUserId);
        if (state.selectedUserId === targetUserId) {
          await loadUserRides();
          if (state.selectedRideId === targetRideId) {
            await selectRide(targetRideId, { forceRefresh: true });
          }
        }
      }
    } catch (err) {
      setDialogError("edit-ride-error", `更新失败：${err.message}`);
    }
  });
}

// MARK: - Delete Ride Modal

function openDeleteRideDialog() {
  if (!state.rideDetail) return;
  const r = state.rideDetail.ride;
  document.getElementById("delete-ride-desc").textContent =
    `确定永久删除「${r.title}」（${formatDistanceKm(r.totalDistance)} km，${formatDateTimeLocal(r.startDate)}）吗？此操作不可撤销。`;
  document.getElementById("delete-record-tombstone").checked = Boolean(r.healthKitWorkoutUUID);
  setDialogError("delete-ride-error", "");
  document.getElementById("dialog-delete-ride").showModal();
}

async function handleConfirmDeleteRide() {
  if (!state.rideDetail || !state.selectedUserId) return;
  setDialogError("delete-ride-error", "");
  const targetUserId = state.selectedUserId;
  const targetRideId = state.rideDetail.ride.id;
  const recordTombstone = document.getElementById("delete-record-tombstone").checked;
  const btn = document.getElementById("btn-confirm-delete-ride");
  await withBusyButton(btn, async () => {
    try {
      const res = await api.deleteRide(targetUserId, targetRideId, recordTombstone);
      rideDetailCache.invalidate(targetUserId, targetRideId);
      document.getElementById("dialog-delete-ride").close();
      if (state.selectedUserId === targetUserId && state.selectedRideId === targetRideId) {
        state.selectedRideId = null;
        state.rideDetail = null;
        setActiveView("rides");
      }
      showToast(
        res.tombstoneRecorded ? "骑行已删除并加入健康忽略列表" : "骑行已删除",
        "success"
      );
      await refreshSingleUserInRoster(targetUserId);
      if (state.selectedUserId === targetUserId) {
        await loadUserRides();
      }
    } catch (err) {
      setDialogError("delete-ride-error", `删除失败：${err.message}`);
    }
  });
}

// MARK: - System Ops, Hot Backups & 5-Column Audit Log View

function stopBatchRegenPolling() {
  if (batchRegenPollTimer !== null) {
    clearTimeout(batchRegenPollTimer);
    batchRegenPollTimer = null;
  }
}

function updateBatchRegenUi(statusData) {
  if (!batchRegenControls || !statusData) return;
  const { badgeEl, btnEl, scopeSelectEl, modeCheckEl, progressFillEl, summaryEl, errorEl } = batchRegenControls;
  const running = Boolean(statusData.running);
  const total = Number(statusData.total) || 0;
  const completed = Number(statusData.completed) || 0;
  const succeeded = Number(statusData.succeeded) || 0;
  const failed = Number(statusData.failed) || 0;
  const pct = total > 0 ? Math.min(100, Math.round((completed / total) * 100)) : (statusData.finishedAt ? 100 : 0);

  btnEl.disabled = running;
  btnEl.textContent = running ? "升级执行中..." : "开始批量升级";
  scopeSelectEl.disabled = running;
  modeCheckEl.disabled = running;

  if (running) {
    badgeEl.textContent = `执行中 · ${completed}/${total}`;
    badgeEl.className = "ops-batch-badge is-running tabular";
  } else if (statusData.finishedAt) {
    badgeEl.textContent = failed > 0 ? `已完成（${failed} 项失败）` : "已完成";
    badgeEl.className = "ops-batch-badge is-done tabular";
  } else {
    badgeEl.textContent = "空闲";
    badgeEl.className = "ops-batch-badge tabular";
  }

  progressFillEl.style.width = `${pct}%`;

  const parts = [];
  if (running || statusData.startedAt) {
    parts.push(`进度 ${completed} / ${total}（${pct}%）`);
    parts.push(`成功 ${succeeded}`);
    parts.push(`失败 ${failed}`);
    if (running && statusData.currentUserId) {
      parts.push(`当前用户 ${statusData.currentUserId}`);
    }
    if (statusData.startedAt) {
      parts.push(`开始于 ${formatDateTimeCompact(statusData.startedAt)}`);
    }
    if (!running && statusData.finishedAt) {
      parts.push(`结束于 ${formatDateTimeCompact(statusData.finishedAt)}`);
    }
  } else {
    parts.push("支持仅升级旧版或缺失报告，或全量重新生成 v4 报告。");
  }
  summaryEl.textContent = parts.join(" · ");

  if (statusData.lastError) {
    errorEl.textContent = `最近错误：${statusData.lastError}`;
    errorEl.hidden = false;
  } else {
    errorEl.textContent = "";
    errorEl.hidden = true;
  }
}

function scheduleBatchRegenPoll() {
  stopBatchRegenPolling();
  if (!state.authenticated || state.activeView !== "system") return;
  batchRegenPollTimer = setTimeout(async () => {
    batchRegenPollTimer = null;
    if (!state.authenticated || state.activeView !== "system") return;
    try {
      const st = await api.getBatchRegenerateStatus();
      if (!state.authenticated || state.activeView !== "system") return;
      updateBatchRegenUi(st);
      if (st && st.running) {
        scheduleBatchRegenPoll();
      } else if (st && st.finishedAt) {
        rideDetailCache.clear();
        const msg = st.failed > 0
          ? `批量升级结束：成功 ${st.succeeded} 条，失败 ${st.failed} 条`
          : `批量升级完成：共更新 ${st.succeeded} 条 v4 报告`;
        showToast(msg, st.failed > 0 ? "error" : "success");
      }
    } catch (_) {
      // 网络短暂抖动时下次手动刷新即可
    }
  }, 2000);
}

function buildBatchRegenCard(backupsList, initialStatus, llmConfigured) {
  const badgeEl = el("span", { className: "ops-batch-badge tabular", text: "空闲" });
  const scopeSelectEl = el(
    "select",
    { className: "input-control ops-batch-select", "aria-label": "批量升级范围" },
    el("option", { value: "", text: "全部用户" })
  );
  const seenUsers = new Set();
  for (const grp of backupsList) {
    if (!grp.userId || seenUsers.has(grp.userId)) continue;
    seenUsers.add(grp.userId);
    const label = grp.alias ? `${grp.alias}（${grp.userId}）` : grp.userId;
    scopeSelectEl.appendChild(el("option", { value: grp.userId, text: label }));
  }

  const modeCheckEl = el("input", { type: "checkbox", id: "ops-batch-only-outdated", checked: true });
  const modeLabelEl = el(
    "label",
    { className: "checkbox-label", for: "ops-batch-only-outdated" },
    modeCheckEl,
    el("span", { text: "仅升级旧版或缺失报告" })
  );

  const btnEl = el("button", {
    type: "button",
    className: "btn btn-primary btn-sm",
    text: "开始批量升级",
    disabled: !llmConfigured,
  });

  const progressFillEl = el("div", { className: "ops-batch-progress-fill", style: { width: "0%" } });
  const progressTrackEl = el("div", { className: "ops-batch-progress-track" }, progressFillEl);
  const summaryEl = el("p", { className: "ops-batch-summary tabular" });
  const errorEl = el("p", { className: "inline-error", hidden: true });

  batchRegenControls = {
    badgeEl,
    btnEl,
    scopeSelectEl,
    modeCheckEl,
    progressFillEl,
    summaryEl,
    errorEl,
  };

  btnEl.addEventListener("click", async () => {
    const selectedUid = scopeSelectEl.value.trim() || null;
    const onlyOutdated = Boolean(modeCheckEl.checked);
    btnEl.disabled = true;
    btnEl.textContent = "启动中...";
    try {
      const st = await api.startBatchRegenerateAnalysis({
        userId: selectedUid,
        onlyOutdated,
      });
      updateBatchRegenUi(st);
      if (st.running) {
        showToast(`已启动批量升级，共 ${st.total} 条有效骑行`, "success");
        scheduleBatchRegenPoll();
      } else {
        showToast("所有目标骑行均已是最新 v4 报告，无需重刷", "success");
      }
    } catch (err) {
      showToast(`启动批量升级失败：${err.message}`, "error");
      try {
        const latest = await api.getBatchRegenerateStatus();
        updateBatchRegenUi(latest);
        if (latest && latest.running) scheduleBatchRegenPoll();
      } catch (_) {
        btnEl.disabled = !llmConfigured;
        btnEl.textContent = "开始批量升级";
      }
    }
  });

  if (initialStatus) {
    updateBatchRegenUi(initialStatus);
    if (initialStatus.running) {
      scheduleBatchRegenPoll();
    }
  } else {
    updateBatchRegenUi({
      running: false,
      total: 0,
      completed: 0,
      succeeded: 0,
      failed: 0,
    });
  }
  if (!llmConfigured && !(initialStatus && initialStatus.running)) {
    btnEl.disabled = true;
  }

  return el(
    "section",
    { className: "card ops-section-card", "aria-label": "批量升级 AI 报告" },
    el(
      "div",
      { className: "card-head" },
      el(
        "div",
        { className: "card-head-title-group" },
        el("h2", { className: "card-title", text: "批量升级 AI 报告" }),
        badgeEl
      ),
      btnEl
    ),
    el(
      "div",
      { className: "ops-batch-controls" },
      scopeSelectEl,
      modeLabelEl
    ),
    progressTrackEl,
    summaryEl,
    errorEl
  );
}

async function openSystemOpsView() {
  setActiveView("system");
  await loadSystemOpsContent();
}

async function loadSystemOpsContent() {
  const reqSeq = ++opsRequestSeq;
  const bodyEl = document.getElementById("ops-body");
  const metaEl = document.getElementById("ops-server-meta");
  const refreshBtn = document.getElementById("btn-refresh-ops");
  if (refreshBtn) refreshBtn.disabled = true;
  metaEl.textContent = "正在读取服务器实时状态...";
  stopBatchRegenPolling();
  batchRegenControls = null;
  clear(bodyEl);

  try {
    const [data, batchStatus] = await Promise.all([
      api.getSystemStatus(),
      api.getBatchRegenerateStatus().catch(() => null),
    ]);
    if (reqSeq !== opsRequestSeq || !state.authenticated || state.activeView !== "system") {
      return;
    }
    clear(bodyEl);
    metaEl.textContent =
      `VeloPro Server v${data.serverVersion} · 服务器时间 ${formatDateTimeLocal(data.serverTimeUtc)}`;

    // 4 自适应 KPI 卡片
    bodyEl.appendChild(
      el(
        "section",
        { className: "ops-kpis", "aria-label": "系统总览指标" },
        buildOpsKpi("总磁盘占用", `${formatNumber(data.totalDiskUsageMb, 2, "0.00")} MB`),
        buildOpsKpi("同步用户数", String(data.userCount || 0)),
        buildOpsKpi("云端总骑行", String(data.totalRideCount || 0)),
        buildOpsKpi("AI 模型状态", data.aiQueueStatus?.llmConfigured ? "已启用" : "未配置")
      )
    );

    // AI 调度队列
    const q = data.aiQueueStatus || {};
    bodyEl.appendChild(
      el(
        "section",
        { className: "card ops-section-card", "aria-label": "AI 调度状态" },
        el("h2", { className: "card-title", text: "AI 分析调度队列" }),
        el(
          "div",
          { className: "ops-queue-grid" },
          buildQueueItem("活跃并发槽位", `${q.activeSlots ?? 0} / ${q.maxConcurrency ?? 0}`),
          buildQueueItem("前台排队 / 进行中", `${q.foregroundWaiters ?? 0} / ${q.inflightCount ?? 0}`),
          buildQueueItem("后台预热队列", `${q.queuedBackgroundCount ?? 0} 条`),
          buildQueueItem("后台进行中", `${q.backgroundInflightCount ?? 0} 条`),
          buildQueueItem("主分析模型", q.primaryModel || "--"),
          buildQueueItem("备用模型", q.fallbackModel || "--")
        )
      )
    );

    // 批量升级 AI 报告（v3 -> v4 / 全量重刷）
    const backups = Array.isArray(data.backups) ? data.backups : [];
    bodyEl.appendChild(buildBatchRegenCard(backups, batchStatus, Boolean(q.llmConfigured)));

    // 数据备份
    const backupCard = el(
      "section",
      { className: "card ops-section-card", "aria-label": "数据备份" },
      el("h2", { className: "card-title", text: "各用户近 7 天数据备份" })
    );
    if (backups.length === 0) {
      backupCard.appendChild(el("p", { className: "field-hint", text: "暂无用户备份文件" }));
    } else {
      const listWrap = el("div", { className: "backup-list" });
      for (const grp of backups) {
        const titleText = grp.alias ? `${grp.alias}（${grp.userId}）` : grp.userId;
        const filesWrap = el("div", { className: "backup-files-list" });
        if (!grp.files || grp.files.length === 0) {
          filesWrap.appendChild(el("span", { className: "field-hint", text: "暂无热备文件" }));
        } else {
          for (const f of grp.files) {
            filesWrap.appendChild(
              el("a", {
                className: "backup-link mono",
                href: api.backupDownloadUrl(grp.userId, f.filename),
                download: `${grp.userId}_${f.filename}`,
                text: `${f.filename} (${formatNumber(f.sizeMb, 2, "0.00")} MB)`,
              })
            );
          }
        }
        listWrap.appendChild(
          el(
            "div",
            { className: "backup-group" },
            el(
              "div",
              { className: "backup-group-head" },
              el("span", { text: titleText }),
              el("span", { className: "muted-count tabular", text: `共 ${grp.files?.length || 0} 份` })
            ),
            filesWrap
          )
        );
      }
      backupCard.appendChild(listWrap);
    }
    bodyEl.appendChild(backupCard);

    // 5 列管理审计日志（宽敞防挤压）
    const logs = Array.isArray(data.recentAuditLogs) ? data.recentAuditLogs : [];
    const auditCard = el(
      "section",
      { className: "card ops-section-card", "aria-label": "管理审计日志" },
      el(
        "div",
        { className: "card-head" },
        el(
          "div",
          { className: "card-head-title-group" },
          el("h2", { className: "card-title", text: "管理审计日志" }),
          el("span", { className: "muted-count tabular", text: `最近 ${logs.length} 条` })
        )
      )
    );

    if (logs.length === 0) {
      auditCard.appendChild(el("p", { className: "field-hint", text: "暂无审计记录" }));
    } else {
      const tbody = el("tbody");
      for (const entry of logs) {
        const tsVal = entry.timestamp || entry.ts;
        const userVal = entry.targetUserId || entry.userId;
        const rideVal = entry.targetRideId || entry.rideId;
        const detailText = entry.detail
          ? String(entry.detail).replace(/,(?!\s)/g, ", ")
          : "--";
        tbody.appendChild(
          el(
            "tr",
            {},
            el("td", { className: "col-time", text: formatDateTimeLocal(tsVal) }),
            el("td", { className: "col-action-code mono", text: entry.action || "--" }),
            el("td", { className: "col-user-id mono", text: userVal || "--" }),
            el("td", { className: "col-ride-id mono", text: rideVal ? String(rideVal).slice(0, 8) : "--" }),
            el("td", { className: "col-detail", text: detailText })
          )
        );
      }

      auditCard.appendChild(
        el(
          "div",
          {
            className: "table-wrap",
            tabindex: "0",
            role: "region",
            "aria-label": "管理审计日志表格",
          },
          el(
            "table",
            { className: "data-table audit-table" },
            el(
              "thead",
              {},
              el(
                "tr",
                {},
                el("th", { className: "col-time", text: "时间" }),
                el("th", { text: "操作" }),
                el("th", { text: "用户" }),
                el("th", { text: "骑行" }),
                el("th", { text: "详情" })
              )
            ),
            tbody
          )
        )
      );
    }
    bodyEl.appendChild(auditCard);
  } catch (err) {
    if (reqSeq !== opsRequestSeq || !state.authenticated || state.activeView !== "system") {
      return;
    }
    metaEl.textContent = "加载失败";
    clear(bodyEl);
    bodyEl.appendChild(el("p", { className: "inline-error", text: err.message }));
  } finally {
    if (refreshBtn && reqSeq === opsRequestSeq) {
      refreshBtn.disabled = false;
    }
  }
}

function buildOpsKpi(label, val) {
  return el(
    "div",
    { className: "ops-kpi" },
    el("div", { className: "ops-kpi-label", text: label }),
    el("div", { className: "ops-kpi-val", text: val })
  );
}

function buildQueueItem(label, val) {
  return el(
    "div",
    { className: "ops-queue-item" },
    el("span", { className: "metric-label", text: label }),
    el("span", { className: "ops-queue-val", text: String(val) })
  );
}

// MARK: - Event Binding & Bootstrap

function bindEvents() {
  // Login & Logout
  document.getElementById("login-form").addEventListener("submit", handleLoginSubmit);
  document.getElementById("btn-logout").addEventListener("click", handleLogout);

  // Theme toggles
  document.querySelectorAll(".theme-toggle-btn").forEach((btn) => {
    btn.addEventListener("click", toggleColorScheme);
  });

  // Topbar Navigation
  document.getElementById("brand-home-link").addEventListener("click", (e) => {
    e.preventDefault();
    setActiveView("rides");
  });
  document.getElementById("nav-tab-rides").addEventListener("click", () => {
    setActiveView("rides");
  });
  document.getElementById("nav-tab-system").addEventListener("click", openSystemOpsView);
  document.getElementById("btn-refresh-ops").addEventListener("click", loadSystemOpsContent);
  document.getElementById("btn-refresh-users").addEventListener("click", () => loadUsers(false));

  // Rider Profile & Danger Ops buttons
  document.getElementById("btn-edit-profile").addEventListener("click", openEditProfileDialog);
  document.getElementById("btn-user-ops").addEventListener("click", openUserOpsDialog);
  document.getElementById("profile-rider-weight").addEventListener("input", updateTotalWeightPreview);
  document.getElementById("profile-bike-weight").addEventListener("input", updateTotalWeightPreview);
  document.getElementById("profile-chainring-kind").addEventListener("change", updateDrivetrainDialogFields);
  document.getElementById("profile-double-preset").addEventListener("change", handleDoublePresetChange);
  document.getElementById("user-color-input").addEventListener("input", (e) => {
    renderColorSwatches(e.target.value);
  });
  document.getElementById("form-user-profile").addEventListener("submit", handleSaveUserProfile);

  // User Danger Ops modal controls
  document.getElementById("btn-clear-hk").addEventListener("click", handleClearUserTombstones);
  document.getElementById("btn-arm-delete-user").addEventListener("click", () => {
    const box = document.getElementById("delete-user-confirm-box");
    box.hidden = !box.hidden;
    if (!box.hidden) document.getElementById("delete-user-confirm-input").focus();
  });
  document.getElementById("delete-user-confirm-input").addEventListener("input", (e) => {
    document.getElementById("btn-confirm-delete-user").disabled =
      e.target.value.trim() !== state.editingUserId;
  });
  document.getElementById("btn-confirm-delete-user").addEventListener("click", handleConfirmDeleteUser);

  // Rides filters
  document.getElementById("filter-search").addEventListener("input", (e) => {
    state.filters.q = e.target.value;
    clearTimeout(searchDebounceTimer);
    searchDebounceTimer = setTimeout(() => loadUserRides(), 260);
  });
  document.getElementById("filter-start-date").addEventListener("change", (e) => {
    state.filters.startDate = e.target.value;
    loadUserRides();
  });
  document.getElementById("filter-end-date").addEventListener("change", (e) => {
    state.filters.endDate = e.target.value;
    loadUserRides();
  });
  document.getElementById("filter-sort").addEventListener("change", (e) => {
    const [sortBy, sortOrder] = e.target.value.split(":");
    state.filters.sortBy = sortBy;
    state.filters.sortOrder = sortOrder || "desc";
    loadUserRides();
  });
  document.getElementById("btn-reset-filters").addEventListener("click", () => {
    state.filters = { q: "", startDate: "", endDate: "", sortBy: "startDate", sortOrder: "desc" };
    document.getElementById("filter-search").value = "";
    document.getElementById("filter-start-date").value = "";
    document.getElementById("filter-end-date").value = "";
    document.getElementById("filter-sort").value = "startDate:desc";
    loadUserRides();
  });

  // GPX Import & Dropzone
  const gpxInput = document.getElementById("gpx-file-input");
  document.getElementById("btn-import-gpx").addEventListener("click", () => {
    if (!state.selectedUserId) {
      showToast("请先选择一位用户", "error");
      return;
    }
    gpxInput.value = "";
    gpxInput.click();
  });
  gpxInput.addEventListener("change", () => {
    if (gpxInput.files && gpxInput.files.length > 0) {
      handleGpxFiles(gpxInput.files);
    }
  });
  setupGpxDropZone();

  // Merge mode
  document.getElementById("btn-toggle-merge").addEventListener("click", toggleMergeMode);
  document.getElementById("btn-cancel-merge").addEventListener("click", () => exitMergeMode(true));
  document.getElementById("btn-confirm-merge").addEventListener("click", handleConfirmMerge);

  // Back to list from Detail
  document.getElementById("btn-back-to-list").addEventListener("click", () => {
    exitCropMode();
    setActiveView("rides");
  });

  // Detail toolbar actions
  document.getElementById("btn-ride-edit").addEventListener("click", openEditRideDialog);
  document.getElementById("btn-ride-crop").addEventListener("click", toggleCropMode);
  document.getElementById("btn-ride-copy").addEventListener("click", openCopyRideDialog);
  document.getElementById("btn-ride-gpx").addEventListener("click", () => {
    if (!state.selectedUserId || !state.selectedRideId) return;
    window.location.href = api.gpxDownloadUrl(state.selectedUserId, state.selectedRideId);
  });
  document.getElementById("btn-ride-delete").addEventListener("click", openDeleteRideDialog);

  // Map controls
  const mapModeBtn = document.getElementById("btn-map-mode");
  mapModeBtn.addEventListener("click", () => {
    const next = !mapCanvas.showRoadTiles;
    mapCanvas.setRoadTilesMode(next);
    mapModeBtn.textContent = next ? "纯轨迹素净" : "路网地图";
  });
  document.getElementById("btn-map-zoom-in").addEventListener("click", () => mapCanvas.zoomBy(1));
  document.getElementById("btn-map-zoom-out").addEventListener("click", () => mapCanvas.zoomBy(-1));
  document.getElementById("btn-map-fit").addEventListener("click", () => mapCanvas.fitToTrack());

  // Crop sliders & actions
  document.getElementById("crop-start-range").addEventListener("input", (e) => {
    state.cropStartPreviewIdx = Number.parseInt(e.target.value, 10) || 0;
    if (state.cropStartPreviewIdx >= state.cropEndPreviewIdx) {
      state.cropStartPreviewIdx = Math.max(0, state.cropEndPreviewIdx - 1);
    }
    syncCropPreview();
  });
  document.getElementById("crop-end-range").addEventListener("input", (e) => {
    state.cropEndPreviewIdx = Number.parseInt(e.target.value, 10) || 1;
    if (state.cropEndPreviewIdx <= state.cropStartPreviewIdx) {
      state.cropEndPreviewIdx = state.cropStartPreviewIdx + 1;
    }
    syncCropPreview();
  });
  document.getElementById("btn-crop-reset").addEventListener("click", () => {
    if (!state.rideDetail) return;
    state.cropStartPreviewIdx = 0;
    state.cropEndPreviewIdx = state.rideDetail.previewTrackPoints.length - 1;
    syncCropPreview();
  });
  document.getElementById("btn-crop-cancel").addEventListener("click", exitCropMode);
  document.getElementById("btn-crop-apply").addEventListener("click", handleApplyCrop);

  // AI regenerate
  document.getElementById("btn-ai-regenerate").addEventListener("click", handleRegenerateAiReport);

  // Copy / Edit / Delete ride modals
  document.getElementById("form-copy-ride").addEventListener("submit", handleSubmitCopyRide);
  document.getElementById("form-edit-ride").addEventListener("submit", handleSubmitEditRide);
  document.getElementById("btn-confirm-delete-ride").addEventListener("click", handleConfirmDeleteRide);
}

async function bootstrap() {
  setupDialogLightDismissFallback();
  mapCanvas = new RouteMapCanvas(document.getElementById("route-map-canvas"), {
    onTileStatus: (statusText) => {
      const elStatus = document.getElementById("map-tile-status");
      if (elStatus) elStatus.textContent = statusText;
    },
  });
  chartsPanel = new TelemetryChartsPanel({
    onHoverIndex: handleChartHover,
  });

  bindEvents();

  setUnauthorizedHandler(() => {
    if (state.authenticated) {
      showLoginView("管理员会话已过期，请重新登录");
    }
  });

  try {
    const sess = await api.getSession();
    if (sess && sess.authenticated) {
      showAppView();
      await loadUsers(true);
    } else {
      showLoginView();
    }
  } catch (_) {
    showLoginView();
  }
}

bootstrap();
