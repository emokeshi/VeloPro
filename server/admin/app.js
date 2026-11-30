/**
 * VeloPro Web Admin — 主控应用（纯原生 ES6+ 模块，零外部依赖）
 */

import { api, setUnauthorizedHandler } from "./js/api.js";
import { TelemetryChartsPanel } from "./js/charts.js";
import { RouteMapCanvas } from "./js/map-canvas.js";
import {
  bikeTypeLabel,
  buildWeeklySparklineSvg,
  clear,
  el,
  formatDateShort,
  formatDateTimeLocal,
  formatDistanceKm,
  formatDuration,
  formatNumber,
  formatSpeedKmh,
  fromDatetimeLocalInputValue,
  showToast,
  toDatetimeLocalInputValue,
  userDisplayName,
} from "./js/utils.js";

const COLOR_PRESETS = ["#FC4C02", "#2D73C7", "#249E4D", "#7A46D4", "#D97A00", "#111111"];

const state = {
  authenticated: false,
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

// MARK: - Auth & Shell Views

function showLoginView(message = "") {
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
  submitBtn.disabled = true;
  submitBtn.textContent = "验证中...";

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
  } finally {
    submitBtn.disabled = false;
    submitBtn.textContent = "登录管理后台";
  }
}

async function handleLogout() {
  try {
    await api.logout();
  } catch (_) {}
  showLoginView();
  showToast("已退出管理后台");
}

// MARK: - Users Sidebar

async function loadUsers(autoSelectFirst = false) {
  const listEl = document.getElementById("users-list");
  const badgeEl = document.getElementById("users-count-badge");
  badgeEl.textContent = "加载中";

  try {
    const res = await api.listUsers();
    state.users = Array.isArray(res.users) ? res.users : [];
    renderUsersList();
    updateTopbarSummary();

    if (state.users.length === 0) {
      state.selectedUserId = null;
      state.rides = [];
      state.rideDetail = null;
      renderRidesList();
      renderDetailEmpty();
      return;
    }

    const exists = state.users.some((u) => u.userId === state.selectedUserId);
    if (!exists && (autoSelectFirst || state.selectedUserId)) {
      await selectUser(state.users[0].userId);
    } else if (exists) {
      renderUsersList();
    }
  } catch (err) {
    clear(listEl);
    listEl.appendChild(el("div", { className: "empty-state", text: err.message }));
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

function renderUsersList() {
  const listEl = document.getElementById("users-list");
  const badgeEl = document.getElementById("users-count-badge");
  clear(listEl);
  badgeEl.textContent = `共 ${state.users.length} 位用户`;

  if (state.users.length === 0) {
    listEl.appendChild(
      el(
        "div",
        { className: "empty-state" },
        el("h3", { className: "empty-title", text: "暂无同步用户" }),
        el("p", { className: "empty-desc", text: "等待客户端首次同步或导入 GPX 后自动出现" })
      )
    );
    return;
  }

  for (const user of state.users) {
    const selected = user.userId === state.selectedUserId;
    const displayName = userDisplayName(user);
    const hasAlias = Boolean(user.alias && user.alias.trim());
    const dotColor = user.tagColor || "#FC4C02";

    const settingsBtn = el("button", {
      type: "button",
      className: "btn btn-ghost btn-xs",
      text: "设置",
      onClick: (e) => {
        e.stopPropagation();
        openUserSettingsDialog(user);
      },
    });

    const card = el(
      "div",
      {
        className: `user-card${selected ? " is-selected" : ""}`,
        onClick: () => selectUser(user.userId),
      },
      el(
        "div",
        { className: "user-card-top" },
        el(
          "div",
          { className: "user-identity" },
          el("span", { className: "user-dot", style: { backgroundColor: dotColor } }),
          el(
            "div",
            { className: "user-names" },
            el("div", { className: "user-alias", text: displayName }),
            el("div", {
              className: "user-id-sub",
              text: hasAlias ? user.userId : `${bikeTypeLabel(user.userProfile?.bikeType)}`,
            })
          )
        ),
        settingsBtn
      ),
      el(
        "div",
        { className: "user-stats-row" },
        el(
          "div",
          { className: "user-stat-cell" },
          el("span", { className: "user-stat-val", text: String(user.rideCount || 0) }),
          el("span", { className: "user-stat-lbl", text: "骑行次数" })
        ),
        el(
          "div",
          { className: "user-stat-cell" },
          el(
            "span",
            { className: "user-stat-val" },
            formatNumber(user.totalDistanceKm, 1, "0.0"),
            el("span", { className: "user-stat-unit", text: "km" })
          ),
          el("span", { className: "user-stat-lbl", text: "总里程" })
        ),
        el(
          "div",
          { className: "user-stat-cell" },
          el(
            "span",
            { className: "user-stat-val" },
            formatNumber(user.totalElevationGainM, 0, "0"),
            el("span", { className: "user-stat-unit", text: "m" })
          ),
          el("span", { className: "user-stat-lbl", text: "总爬升" })
        )
      ),
      el(
        "div",
        { className: "user-spark-wrap" },
        el(
          "div",
          { className: "user-spark-head" },
          el("span", { text: "近 12 周里程" }),
          el("span", {
            className: "tabular",
            text: `本周 ${(Number(user.weeklyKm?.[11]) || 0).toFixed(1)} km`,
          })
        ),
        buildWeeklySparklineSvg(user.weeklyKm)
      ),
      el(
        "div",
        { className: "user-foot-meta" },
        el("span", { text: `最近 ${formatDateShort(user.lastRideAt)}` }),
        el("span", { text: `${formatNumber(user.diskUsageMb, 2, "0.00")} MB` })
      )
    );

    listEl.appendChild(card);
  }
}

async function selectUser(userId) {
  state.selectedUserId = userId;
  state.selectedRideId = null;
  state.rideDetail = null;
  exitMergeMode();
  exitCropMode();
  closeMobileDetail();
  renderUsersList();
  renderDetailEmpty();
  await loadUserRides(true);
}

// MARK: - User Settings Modal

function openUserSettingsDialog(user) {
  state.editingUserId = user.userId;
  const dlg = document.getElementById("dialog-user-settings");

  document.getElementById("dlg-user-id-sub").textContent = user.userId;
  document.getElementById("user-alias-input").value = user.alias || "";
  const colorVal = user.tagColor || "#FC4C02";
  document.getElementById("user-color-input").value = colorVal;
  renderColorSwatches(colorVal);

  document.getElementById("user-maxhr-input").value = user.userProfile?.maxHr ?? 190;
  document.getElementById("user-resthr-input").value = user.userProfile?.restHr ?? 60;
  document.getElementById("user-bike-select").value = user.userProfile?.bikeType || "";

  document.getElementById("danger-hk-desc").textContent =
    `当前共 ${user.ignoredHealthKitCount || 0} 条已忽略健康记录，清空后客户端可重新导入`;

  const confirmBox = document.getElementById("delete-user-confirm-box");
  const confirmInput = document.getElementById("delete-user-confirm-input");
  const confirmBtn = document.getElementById("btn-confirm-delete-user");
  confirmBox.hidden = true;
  confirmInput.value = "";
  confirmInput.placeholder = user.userId;
  confirmBtn.disabled = true;

  dlg.showModal();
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
      "aria-label": `选择颜色 ${hex}`,
      onClick: () => {
        document.getElementById("user-color-input").value = hex;
        renderColorSwatches(hex);
      },
    });
    wrap.appendChild(btn);
  }
}

async function handleSaveUserSettings(e) {
  e.preventDefault();
  const userId = state.editingUserId;
  if (!userId) return;

  const payload = {
    alias: document.getElementById("user-alias-input").value.trim(),
    tagColor: document.getElementById("user-color-input").value.trim(),
    bikeType: document.getElementById("user-bike-select").value || null,
  };
  const maxHrRaw = document.getElementById("user-maxhr-input").value.trim();
  const restHrRaw = document.getElementById("user-resthr-input").value.trim();
  if (maxHrRaw !== "") payload.maxHr = Number.parseInt(maxHrRaw, 10);
  if (restHrRaw !== "") payload.restHr = Number.parseInt(restHrRaw, 10);

  const btn = document.getElementById("btn-save-user");
  btn.disabled = true;
  try {
    await api.patchUser(userId, payload);
    document.getElementById("dialog-user-settings").close();
    showToast("用户设置已保存", "success");
    await loadUsers(false);
    updateRidesHeaderTitle();
  } catch (err) {
    showToast(err.message, "error");
  } finally {
    btn.disabled = false;
  }
}

async function handleClearUserTombstones() {
  const userId = state.editingUserId;
  if (!userId) return;
  const btn = document.getElementById("btn-clear-hk");
  btn.disabled = true;
  try {
    const res = await api.clearIgnoredHealthKit(userId);
    showToast(`已清空 ${res.clearedCount || 0} 条 Apple 健康删除墓碑`, "success");
    document.getElementById("danger-hk-desc").textContent = "当前共 0 条已忽略健康记录，清空后客户端可重新导入";
    await loadUsers(false);
  } catch (err) {
    showToast(err.message, "error");
  } finally {
    btn.disabled = false;
  }
}

async function handleConfirmDeleteUser() {
  const userId = state.editingUserId;
  if (!userId) return;
  const inputVal = document.getElementById("delete-user-confirm-input").value.trim();
  if (inputVal !== userId) return;

  const btn = document.getElementById("btn-confirm-delete-user");
  btn.disabled = true;
  try {
    await api.deleteUser(userId);
    document.getElementById("dialog-user-settings").close();
    showToast(`已永久清空用户 ${userId} 的全部云端数据`, "success");
    if (state.selectedUserId === userId) {
      state.selectedUserId = null;
      state.selectedRideId = null;
      state.rideDetail = null;
    }
    await loadUsers(true);
  } catch (err) {
    showToast(err.message, "error");
    btn.disabled = false;
  }
}

// MARK: - Rides List, Filters, GPX Import & Multi-Select Merge

function updateRidesHeaderTitle() {
  const user = state.users.find((u) => u.userId === state.selectedUserId);
  const titleEl = document.getElementById("rides-panel-title");
  titleEl.textContent = user ? `${userDisplayName(user)} · 骑行记录` : "骑行记录";
}

async function loadUserRides(autoSelectFirst = false) {
  updateRidesHeaderTitle();
  const listEl = document.getElementById("rides-list");
  const badgeEl = document.getElementById("rides-count-badge");

  if (!state.selectedUserId) {
    clear(listEl);
    badgeEl.textContent = "请选择用户";
    return;
  }

  badgeEl.textContent = "加载中";
  try {
    const res = await api.listUserRides(state.selectedUserId, {
      q: state.filters.q,
      start_date: state.filters.startDate,
      end_date: state.filters.endDate,
      sort_by: state.filters.sortBy,
      sort_order: state.filters.sortOrder,
      limit: 300,
    });
    state.rides = Array.isArray(res.rides) ? res.rides : [];
    state.ridesTotal = res.total || state.rides.length;
    badgeEl.textContent = `共 ${state.ridesTotal} 条记录`;
    renderRidesList();

    if (state.rides.length === 0) {
      state.selectedRideId = null;
      state.rideDetail = null;
      renderDetailEmpty();
      return;
    }

    const stillExists = state.rides.some((r) => r.id === state.selectedRideId);
    if (stillExists) {
      // Keep current selection highlighted
    } else if (autoSelectFirst && window.innerWidth > 960) {
      await selectRide(state.rides[0].id);
    } else if (!stillExists) {
      state.selectedRideId = null;
      state.rideDetail = null;
      renderDetailEmpty();
    }
  } catch (err) {
    clear(listEl);
    listEl.appendChild(el("div", { className: "empty-state", text: err.message }));
  }
}

function renderRidesList() {
  const listEl = document.getElementById("rides-list");
  clear(listEl);

  if (!state.selectedUserId) {
    listEl.appendChild(
      el("div", { className: "empty-state" }, el("p", { className: "empty-desc", text: "请先在左侧选择一位用户" }))
    );
    return;
  }

  if (state.rides.length === 0) {
    listEl.appendChild(
      el(
        "div",
        { className: "empty-state" },
        el("h3", { className: "empty-title", text: "暂无匹配骑行" }),
        el("p", { className: "empty-desc", text: "可调整筛选条件，或直接将 .gpx 文件拖入此区域导入" })
      )
    );
    return;
  }

  for (const ride of state.rides) {
    const isSelected = ride.id === state.selectedRideId;
    const isChecked = state.mergeSelectedIds.has(ride.id);

    const metaParts = [formatDateTimeLocal(ride.startDate)];
    if (ride.locationName) metaParts.push(ride.locationName);
    if (ride.averageCadence) metaParts.push(`均踏频 ${ride.averageCadence} RPM`);

    const checkbox = state.mergeMode
      ? el("input", {
          type: "checkbox",
          className: "ride-card-check",
          checked: isChecked,
          onClick: (e) => e.stopPropagation(),
          onChange: () => toggleMergeSelection(ride.id),
        })
      : null;

    const hrVal = ride.averageHeartRate ? `${ride.averageHeartRate}` : "--";
    const pwrVal = ride.averagePower ? `${Math.round(ride.averagePower)}` : "--";

    const card = el(
      "article",
      {
        className: `ride-card${isSelected && !state.mergeMode ? " is-selected" : ""}`,
        onClick: () => {
          if (state.mergeMode) {
            toggleMergeSelection(ride.id);
          } else {
            selectRide(ride.id, true);
          }
        },
      },
      checkbox,
      el(
        "div",
        { className: "ride-card-body" },
        el(
          "div",
          { className: "ride-card-head" },
          el("div", { className: "ride-card-title", text: ride.title }),
          ride.hasAiReport ? el("span", { className: "ai-pill", text: "AI 简报" }) : null
        ),
        el("div", { className: "ride-card-sub", text: metaParts.join(" · ") }),
        el(
          "div",
          { className: "ride-card-metrics" },
          buildMiniMetric(formatDistanceKm(ride.totalDistance), "km", "里程"),
          buildMiniMetric(formatSpeedKmh(ride.averageMovingSpeed), "km/h", "均速"),
          buildMiniMetric(formatDuration(ride.movingTime), "", "时长"),
          buildMiniMetric(formatNumber(ride.totalElevationGain, 0, "0"), "m", "爬升"),
          buildMiniMetric(hrVal, ride.averageHeartRate ? "bpm" : "", "均心率"),
          buildMiniMetric(pwrVal, ride.averagePower ? "W" : "", "均功率")
        )
      )
    );

    listEl.appendChild(card);
  }
}

function buildMiniMetric(value, unit, label) {
  return el(
    "div",
    { className: "mini-metric" },
    el(
      "span",
      { className: "mini-metric-val" },
      value,
      unit ? el("span", { className: "mini-metric-unit", text: unit }) : null
    ),
    el("span", { className: "mini-metric-lbl", text: label })
  );
}

// Merge mode
function toggleMergeMode() {
  if (!state.selectedUserId) {
    showToast("请先选择一位用户", "error");
    return;
  }
  if (state.mergeMode) {
    exitMergeMode();
  } else {
    state.mergeMode = true;
    state.mergeSelectedIds.clear();
    document.getElementById("btn-toggle-merge").classList.add("is-active");
    document.getElementById("merge-bar").hidden = false;
    document.getElementById("merge-title-input").value = "";
    document.getElementById("merge-delete-originals").checked = false;
    updateMergeBar();
    renderRidesList();
  }
}

function exitMergeMode() {
  state.mergeMode = false;
  state.mergeSelectedIds.clear();
  document.getElementById("btn-toggle-merge").classList.remove("is-active");
  document.getElementById("merge-bar").hidden = true;
  renderRidesList();
}

function toggleMergeSelection(rideId) {
  if (state.mergeSelectedIds.has(rideId)) {
    state.mergeSelectedIds.delete(rideId);
  } else {
    state.mergeSelectedIds.add(rideId);
  }
  updateMergeBar();
  renderRidesList();
}

function updateMergeBar() {
  const count = state.mergeSelectedIds.size;
  document.getElementById("merge-count-label").textContent = `已选 ${count} 条骑行（至少 2 条）`;
  document.getElementById("btn-confirm-merge").disabled = count < 2;
}

async function handleConfirmMerge() {
  if (!state.selectedUserId || state.mergeSelectedIds.size < 2) return;
  const btn = document.getElementById("btn-confirm-merge");
  const newTitle = document.getElementById("merge-title-input").value.trim() || null;
  const deleteOriginals = document.getElementById("merge-delete-originals").checked;

  btn.disabled = true;
  btn.textContent = "合并中...";
  try {
    const res = await api.mergeRides(state.selectedUserId, {
      rideIds: [...state.mergeSelectedIds],
      newTitle,
      deleteOriginals,
    });
    exitMergeMode();
    showToast(`合并完成：${res.ride.title}`, "success");
    await Promise.all([loadUsers(false), loadUserRides(false)]);
    await selectRide(res.ride.id, false);
  } catch (err) {
    showToast(err.message, "error");
    btn.disabled = false;
  } finally {
    btn.textContent = "合并为一条";
  }
}

// GPX Upload & Drag-and-Drop
async function handleGpxFiles(files) {
  if (!state.selectedUserId) {
    showToast("请先选择要导入的目标用户", "error");
    return;
  }
  const gpxFiles = [...files].filter((f) => f.name.toLowerCase().endsWith(".gpx") || f.type.includes("xml"));
  if (gpxFiles.length === 0) {
    showToast("请选择有效的 .gpx 轨迹文件", "error");
    return;
  }

  let lastImportedId = null;
  let successCount = 0;
  for (const file of gpxFiles) {
    try {
      showToast(`正在导入 ${file.name}...`);
      const res = await api.importGpx(state.selectedUserId, file);
      lastImportedId = res.ride.id;
      successCount += 1;
      showToast(`导入成功：${res.ride.title}（${res.importedPointCount} 点）`, "success");
    } catch (err) {
      showToast(`导入 ${file.name} 失败：${err.message}`, "error");
    }
  }

  if (successCount > 0) {
    await Promise.all([loadUsers(false), loadUserRides(false)]);
    if (lastImportedId) {
      await selectRide(lastImportedId, false);
    }
  }
}

function setupGpxDropZone() {
  const panel = document.getElementById("rides-panel");
  const overlay = document.getElementById("gpx-drop-overlay");
  let dragDepth = 0;

  panel.addEventListener("dragenter", (e) => {
    if (!state.selectedUserId) return;
    e.preventDefault();
    dragDepth += 1;
    overlay.hidden = false;
  });

  panel.addEventListener("dragover", (e) => {
    if (!state.selectedUserId) return;
    e.preventDefault();
    e.dataTransfer.dropEffect = "copy";
  });

  panel.addEventListener("dragleave", () => {
    dragDepth = Math.max(0, dragDepth - 1);
    if (dragDepth === 0) overlay.hidden = true;
  });

  panel.addEventListener("drop", (e) => {
    e.preventDefault();
    dragDepth = 0;
    overlay.hidden = true;
    if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length > 0) {
      handleGpxFiles(e.dataTransfer.files);
    }
  });
}

// MARK: - Ride Detail Workbench

function openMobileDetail() {
  if (window.innerWidth <= 960) {
    document.getElementById("workspace").classList.add("mobile-detail-open");
    window.scrollTo({ top: 0, behavior: "instant" });
  }
}

function closeMobileDetail() {
  document.getElementById("workspace").classList.remove("mobile-detail-open");
}

function renderDetailEmpty() {
  document.getElementById("detail-empty").hidden = false;
  document.getElementById("detail-content").hidden = true;
}

async function selectRide(rideId, openOnMobile = false) {
  if (!state.selectedUserId) return;
  state.selectedRideId = rideId;
  exitCropMode();
  renderRidesList();
  if (openOnMobile) openMobileDetail();

  try {
    const detail = await api.getRideDetail(state.selectedUserId, rideId, 1200);
    if (state.selectedRideId !== rideId) return;
    state.rideDetail = detail;
    renderRideDetail(detail);
  } catch (err) {
    showToast(`加载骑行详情失败：${err.message}`, "error");
  }
}

function renderRideDetail(detail) {
  const { ride, totalTrackPointCount, previewTrackPoints, aiReport } = detail;

  document.getElementById("detail-empty").hidden = true;
  document.getElementById("detail-content").hidden = false;

  document.getElementById("detail-title").textContent = ride.title;
  document.getElementById("detail-hk-badge").hidden = !ride.healthKitWorkoutUUID;

  const metaParts = [
    `${formatDateTimeLocal(ride.startDate)} 至 ${formatDateTimeLocal(ride.endDate)}`,
  ];
  if (ride.locationName) metaParts.push(ride.locationName);
  metaParts.push(`ID ${ride.id.slice(0, 8)}`);
  document.getElementById("detail-meta-line").textContent = metaParts.join(" · ");

  // 裁剪按钮在轨迹点不足 2 个时禁用
  document.getElementById("btn-ride-crop").disabled = totalTrackPointCount < 2;

  // 核心指标 8 格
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
      sub: `极速 ${formatSpeedKmh(ride.maxSpeed)} km/h`,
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
      label: "标准化功率 NP",
      val: ride.normalizedPowerWatts ? String(Math.round(ride.normalizedPowerWatts)) : "--",
      unit: ride.normalizedPowerWatts ? "W" : "",
      sub: "Coggan 30s 滚动",
    },
    {
      label: "活跃消耗",
      val: formatNumber(ride.activeCalories, 0, "0"),
      unit: "kcal",
      sub: `同步 ${formatDateShort(ride.syncedAt)}`,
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

  // 地图与四维图表
  document.getElementById("map-point-caption").textContent =
    previewTrackPoints.length < totalTrackPointCount
      ? `降采样展示 ${previewTrackPoints.length} / ${totalTrackPointCount} 点`
      : `完整轨迹 ${totalTrackPointCount} 点`;

  document.getElementById("map-hover-readout").hidden = true;
  mapCanvas.setTrackPoints(previewTrackPoints);
  chartsPanel.setTrackPoints(previewTrackPoints);

  // AI 报告
  renderAiReport(aiReport);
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
  const gatedPower = pt.cadence !== null && pt.cadence !== undefined && Number(pt.cadence) === 0 ? 0 : Number(pt.estimatedPower);
  if (Number.isFinite(gatedPower) && gatedPower > 0) parts.push(`功率 ${Math.round(gatedPower)} W`);
  if (pt.cadence !== null && pt.cadence !== undefined && Number.isFinite(Number(pt.cadence))) {
    parts.push(`踏频 ${Math.round(Number(pt.cadence))} RPM`);
  }
  readoutEl.textContent = parts.join(" · ");
  readoutEl.hidden = false;
}

// MARK: - AI Ride Analysis Section

function renderAiReport(report) {
  const bodyEl = document.getElementById("ai-report-body");
  const captionEl = document.getElementById("ai-model-caption");
  const regenBtn = document.getElementById("btn-ai-regenerate");
  clear(bodyEl);

  if (!report) {
    captionEl.textContent = "尚未生成";
    regenBtn.textContent = "生成分析";
    bodyEl.appendChild(
      el(
        "div",
        { className: "ai-empty" },
        el("span", { text: "当前骑行暂无缓存的 AI 骑行分析报告（点击右上角按钮立即生成）。" })
      )
    );
    return;
  }

  captionEl.textContent = `${report.model} · Schema v${report.schemaVersion}`;
  regenBtn.textContent = "重新生成";

  bodyEl.appendChild(
    el(
      "div",
      { className: "ai-head-row" },
      el("div", { className: "ai-tag", text: report.tag || "骑行简报" }),
      el("span", { className: "ai-generated-at", text: `生成于 ${formatDateTimeLocal(report.generatedAt)}` })
    ),
    el("p", { className: "ai-summary", text: report.summary || "" })
  );

  // 4 档有氧/无氧彩条
  const ib = report.visual?.intensity_breakdown;
  if (ib) {
    const segs = [
      { key: "recovery", label: "恢复", pct: Number(ib.recovery) || 0, cls: "seg-recovery" },
      { key: "aerobic", label: "有氧", pct: Number(ib.aerobic) || 0, cls: "seg-aerobic" },
      { key: "tempo", label: "节奏", pct: Number(ib.tempo) || 0, cls: "seg-tempo" },
      { key: "anaerobic", label: "无氧", pct: Number(ib.anaerobic) || 0, cls: "seg-anaerobic" },
    ];
    const bar = el("div", { className: "ai-intensity-bar" });
    const legend = el("div", { className: "ai-intensity-legend" });
    for (const s of segs) {
      if (s.pct > 0) {
        bar.appendChild(
          el("div", {
            className: `ai-intensity-seg ${s.cls}`,
            style: { width: `${s.pct}%` },
            title: `${s.label} ${s.pct}%`,
          })
        );
      }
      legend.appendChild(
        el(
          "span",
          { className: "ai-intensity-item" },
          el("span", { className: `chart-swatch ${s.cls}` }),
          `${s.label} ${s.pct}%`
        )
      );
    }

    bodyEl.appendChild(
      el(
        "div",
        { className: "ai-intensity-wrap" },
        el("div", { className: "ai-intensity-title", text: "强度分布（四档）" }),
        bar,
        legend
      )
    );
  }

  // 3 条洞察
  if (Array.isArray(report.highlights) && report.highlights.length > 0) {
    const ul = el("ul", { className: "ai-highlights-list" });
    for (const item of report.highlights) {
      ul.appendChild(el("li", { text: item }));
    }
    bodyEl.appendChild(ul);
  }

  // 1 句务实建议
  if (report.advice) {
    bodyEl.appendChild(
      el(
        "div",
        { className: "ai-advice-box" },
        el("span", { className: "ai-advice-label", text: "下次建议" }),
        document.createTextNode(report.advice)
      )
    );
  }
}

async function handleRegenerateAiReport() {
  if (!state.selectedUserId || !state.selectedRideId) return;
  const btn = document.getElementById("btn-ai-regenerate");
  const prevText = btn.textContent;
  btn.disabled = true;
  btn.textContent = "生成中...";

  try {
    const report = await api.generateRideAnalysis(state.selectedUserId, state.selectedRideId, true);
    if (state.rideDetail && state.rideDetail.ride.id === state.selectedRideId) {
      state.rideDetail.aiReport = report;
      renderAiReport(report);
    }
    // 刷新列表中的 AI 简报标记
    const targetRide = state.rides.find((r) => r.id === state.selectedRideId);
    if (targetRide) {
      targetRide.hasAiReport = true;
      renderRidesList();
    }
    showToast("AI 骑行分析已更新", "success");
  } catch (err) {
    showToast(`AI 分析失败：${err.message}`, "error");
  } finally {
    btn.disabled = false;
    btn.textContent = state.rideDetail?.aiReport ? "重新生成" : prevText;
  }
}

// MARK: - Inline Crop Panel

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

  let s = Math.max(0, Math.min(maxIdx - 1, state.cropStartPreviewIdx));
  let e = Math.max(s + 1, Math.min(maxIdx, state.cropEndPreviewIdx));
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

  const isTrimmed = (startPt.index ?? s) > 0 || (endPt.index ?? e) < state.rideDetail.totalTrackPointCount - 1;
  document.getElementById("btn-crop-apply").disabled = !isTrimmed;

  mapCanvas.setCropRange({ startIdx: s, endIdx: e });
}

async function handleApplyCrop() {
  if (!state.cropMode || !state.rideDetail || !state.selectedUserId || !state.selectedRideId) return;
  const pts = state.rideDetail.previewTrackPoints;
  const startOrig = pts[state.cropStartPreviewIdx]?.index ?? state.cropStartPreviewIdx;
  const endOrig = pts[state.cropEndPreviewIdx]?.index ?? state.cropEndPreviewIdx;

  if (endOrig <= startOrig) {
    showToast("裁剪区间无效", "error");
    return;
  }

  const btn = document.getElementById("btn-crop-apply");
  btn.disabled = true;
  btn.textContent = "裁剪重算中...";
  try {
    const res = await api.cropRide(state.selectedUserId, state.selectedRideId, startOrig, endOrig);
    exitCropMode();
    showToast(`裁剪完成：保留 ${res.croppedPointCount} / ${res.originalPointCount} 点`, "success");
    await Promise.all([loadUsers(false), loadUserRides(false)]);
    await selectRide(state.selectedRideId, false);
  } catch (err) {
    showToast(`裁剪失败：${err.message}`, "error");
    btn.disabled = false;
  } finally {
    btn.textContent = "确认裁剪并重算指标";
  }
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
    const label = u.alias && u.alias.trim()
      ? `${u.alias.trim()} (${u.userId})`
      : u.userId;
    selectEl.appendChild(el("option", { value: u.userId, text: label }));
  }

  document.getElementById("dlg-copy-sub").textContent = `源记录：${ride.title} (${formatDistanceKm(ride.totalDistance)} km)`;
  document.getElementById("copy-custom-title").value = "";
  document.getElementById("copy-clear-hr").checked = true;
  document.getElementById("dialog-copy-ride").showModal();
}

async function handleSubmitCopyRide(e) {
  e.preventDefault();
  if (!state.rideDetail || !state.selectedUserId) return;
  const targetUserId = document.getElementById("copy-target-user").value;
  if (!targetUserId) {
    showToast("请选择目标用户", "error");
    return;
  }
  const customTitle = document.getElementById("copy-custom-title").value.trim() || null;
  const clearHeartRate = document.getElementById("copy-clear-hr").checked;

  const btn = document.getElementById("btn-submit-copy");
  btn.disabled = true;
  btn.textContent = "复制中...";
  try {
    const res = await api.copyRide({
      sourceUserId: state.selectedUserId,
      sourceRideId: state.rideDetail.ride.id,
      targetUserId,
      clearHeartRate,
      customTitle,
    });
    document.getElementById("dialog-copy-ride").close();
    const tgtUser = state.users.find((u) => u.userId === targetUserId);
    showToast(`已复制至 ${userDisplayName(tgtUser || { userId: targetUserId })}：${res.ride.title}`, "success");
    await loadUsers(false);
    if (targetUserId === state.selectedUserId) {
      await loadUserRides(false);
    }
  } catch (err) {
    showToast(`复制失败：${err.message}`, "error");
  } finally {
    btn.disabled = false;
    btn.textContent = "立即复制";
  }
}

// MARK: - Edit Ride Modal

function openEditRideDialog() {
  if (!state.rideDetail) return;
  const r = state.rideDetail.ride;

  document.getElementById("dlg-edit-sub").textContent = r.id;
  document.getElementById("edit-title").value = r.title || "";
  document.getElementById("edit-location").value = r.locationName || "";
  document.getElementById("edit-start-date").value = toDatetimeLocalInputValue(r.startDate);
  document.getElementById("edit-end-date").value = toDatetimeLocalInputValue(r.endDate);

  document.getElementById("edit-distance-km").value = (Number(r.totalDistance) / 1000).toFixed(2);
  document.getElementById("edit-moving-sec").value = Math.round(Number(r.movingTime) || 0);
  document.getElementById("edit-elapsed-sec").value = Math.round(Number(r.elapsedTime) || 0);
  document.getElementById("edit-avg-speed").value = (Number(r.averageMovingSpeed) * 3.6).toFixed(1);
  document.getElementById("edit-max-speed").value = (Number(r.maxSpeed) * 3.6).toFixed(1);
  document.getElementById("edit-calories").value = Math.round(Number(r.activeCalories) || 0);
  document.getElementById("edit-elev-gain").value = Number(r.totalElevationGain || 0).toFixed(1);
  document.getElementById("edit-elev-loss").value = Number(r.totalElevationLoss || 0).toFixed(1);

  document.getElementById("edit-avg-hr").value = r.averageHeartRate ?? "";
  document.getElementById("edit-max-hr").value = r.maxHeartRate ?? "";
  document.getElementById("edit-avg-power").value = r.averagePower !== null && r.averagePower !== undefined ? Math.round(r.averagePower) : "";
  document.getElementById("edit-np-power").value = r.normalizedPowerWatts !== null && r.normalizedPowerWatts !== undefined ? Math.round(r.normalizedPowerWatts) : "";
  document.getElementById("edit-avg-cadence").value = r.averageCadence ?? "";
  document.getElementById("edit-max-cadence").value = r.maxCadence ?? "";

  document.getElementById("dialog-edit-ride").showModal();
}

async function handleSubmitEditRide(e) {
  e.preventDefault();
  if (!state.rideDetail || !state.selectedUserId) return;
  const orig = state.rideDetail.ride;
  const payload = {};

  const nextTitle = document.getElementById("edit-title").value.trim();
  if (!nextTitle) {
    showToast("骑行标题不能为空", "error");
    return;
  }
  if (nextTitle !== orig.title) payload.title = nextTitle;

  const nextLoc = document.getElementById("edit-location").value.trim();
  if (nextLoc !== (orig.locationName || "")) payload.locationName = nextLoc;

  const origStartLocal = toDatetimeLocalInputValue(orig.startDate);
  const origEndLocal = toDatetimeLocalInputValue(orig.endDate);
  const nextStartLocal = document.getElementById("edit-start-date").value;
  const nextEndLocal = document.getElementById("edit-end-date").value;
  if (nextStartLocal && nextStartLocal !== origStartLocal) {
    const iso = fromDatetimeLocalInputValue(nextStartLocal);
    if (iso) payload.startDate = iso;
  }
  if (nextEndLocal && nextEndLocal !== origEndLocal) {
    const iso = fromDatetimeLocalInputValue(nextEndLocal);
    if (iso) payload.endDate = iso;
  }

  const numField = (id) => {
    const raw = document.getElementById(id).value.trim();
    return raw === "" ? null : Number(raw);
  };

  const distKm = numField("edit-distance-km");
  if (distKm !== null && Math.abs(distKm - orig.totalDistance / 1000) > 0.005) {
    payload.totalDistance = Math.round(distKm * 1000 * 100) / 100;
  }
  const movSec = numField("edit-moving-sec");
  if (movSec !== null && Math.abs(movSec - orig.movingTime) > 0.5) {
    payload.movingTime = movSec;
  }
  const elapSec = numField("edit-elapsed-sec");
  if (elapSec !== null && Math.abs(elapSec - orig.elapsedTime) > 0.5) {
    payload.elapsedTime = elapSec;
  }
  const avgKmh = numField("edit-avg-speed");
  if (avgKmh !== null && Math.abs(avgKmh - orig.averageMovingSpeed * 3.6) > 0.05) {
    payload.averageMovingSpeed = Math.round((avgKmh / 3.6) * 10000) / 10000;
  }
  const maxKmh = numField("edit-max-speed");
  if (maxKmh !== null && Math.abs(maxKmh - orig.maxSpeed * 3.6) > 0.05) {
    payload.maxSpeed = Math.round((maxKmh / 3.6) * 10000) / 10000;
  }
  const cal = numField("edit-calories");
  if (cal !== null && Math.abs(cal - orig.activeCalories) > 0.5) {
    payload.activeCalories = cal;
  }
  const elevGain = numField("edit-elev-gain");
  if (elevGain !== null && Math.abs(elevGain - orig.totalElevationGain) > 0.05) {
    payload.totalElevationGain = elevGain;
  }
  const elevLoss = numField("edit-elev-loss");
  if (elevLoss !== null && Math.abs(elevLoss - orig.totalElevationLoss) > 0.05) {
    payload.totalElevationLoss = elevLoss;
  }

  const avgHr = numField("edit-avg-hr");
  if (avgHr !== (orig.averageHeartRate ?? null)) payload.averageHeartRate = avgHr === null ? null : Math.round(avgHr);
  const maxHr = numField("edit-max-hr");
  if (maxHr !== (orig.maxHeartRate ?? null)) payload.maxHeartRate = maxHr === null ? null : Math.round(maxHr);
  const avgPwr = numField("edit-avg-power");
  const origAvgPwr = orig.averagePower !== null && orig.averagePower !== undefined ? Math.round(orig.averagePower) : null;
  if (avgPwr !== origAvgPwr) payload.averagePower = avgPwr;
  const npPwr = numField("edit-np-power");
  const origNpPwr = orig.normalizedPowerWatts !== null && orig.normalizedPowerWatts !== undefined ? Math.round(orig.normalizedPowerWatts) : null;
  if (npPwr !== origNpPwr) payload.normalizedPowerWatts = npPwr;
  const avgCad = numField("edit-avg-cadence");
  if (avgCad !== (orig.averageCadence ?? null)) payload.averageCadence = avgCad === null ? null : Math.round(avgCad);
  const maxCad = numField("edit-max-cadence");
  if (maxCad !== (orig.maxCadence ?? null)) payload.maxCadence = maxCad === null ? null : Math.round(maxCad);

  if (Object.keys(payload).length === 0) {
    document.getElementById("dialog-edit-ride").close();
    showToast("未检测到字段改动");
    return;
  }

  const btn = document.getElementById("btn-submit-edit");
  btn.disabled = true;
  try {
    await api.patchRide(state.selectedUserId, orig.id, payload);
    document.getElementById("dialog-edit-ride").close();
    showToast("骑行记录已更新", "success");
    await Promise.all([loadUsers(false), loadUserRides(false)]);
    await selectRide(orig.id, false);
  } catch (err) {
    showToast(`更新失败：${err.message}`, "error");
  } finally {
    btn.disabled = false;
  }
}

// MARK: - Delete Ride Modal

function openDeleteRideDialog() {
  if (!state.rideDetail) return;
  const r = state.rideDetail.ride;
  document.getElementById("delete-ride-desc").textContent =
    `确定永久删除「${r.title}」（${formatDistanceKm(r.totalDistance)} km，${formatDateTimeLocal(r.startDate)}）吗？此操作不可撤销。`;
  document.getElementById("delete-record-tombstone").checked = Boolean(r.healthKitWorkoutUUID);
  document.getElementById("dialog-delete-ride").showModal();
}

async function handleConfirmDeleteRide() {
  if (!state.rideDetail || !state.selectedUserId) return;
  const rideId = state.rideDetail.ride.id;
  const recordTombstone = document.getElementById("delete-record-tombstone").checked;
  const btn = document.getElementById("btn-confirm-delete-ride");
  btn.disabled = true;
  try {
    const res = await api.deleteRide(state.selectedUserId, rideId, recordTombstone);
    document.getElementById("dialog-delete-ride").close();
    state.selectedRideId = null;
    state.rideDetail = null;
    closeMobileDetail();
    renderDetailEmpty();
    showToast(
      res.tombstoneRecorded ? "骑行已删除并记入健康墓碑" : "骑行已删除",
      "success"
    );
    await Promise.all([loadUsers(false), loadUserRides(true)]);
  } catch (err) {
    showToast(`删除失败：${err.message}`, "error");
  } finally {
    btn.disabled = false;
  }
}

// MARK: - System Ops & Hot Backups Modal

async function openSystemOpsDialog() {
  const dlg = document.getElementById("dialog-system-ops");
  if (!dlg.open) dlg.showModal();
  await loadSystemOpsContent();
}

async function loadSystemOpsContent() {
  const bodyEl = document.getElementById("ops-body");
  const metaEl = document.getElementById("ops-server-meta");
  metaEl.textContent = "正在获取服务器实时状态...";
  clear(bodyEl);

  try {
    const data = await api.getSystemStatus();
    metaEl.textContent = `VeloPro Server v${data.serverVersion} · 服务器时间 ${formatDateTimeLocal(data.serverTimeUtc)}`;

    // 4 KPI 卡片
    const kpis = el(
      "div",
      { className: "ops-kpis" },
      buildOpsKpi("总磁盘占用", `${formatNumber(data.totalDiskUsageMb, 2, "0.00")} MB`),
      buildOpsKpi("同步用户数", String(data.userCount || 0)),
      buildOpsKpi("云端总骑行", String(data.totalRideCount || 0)),
      buildOpsKpi("LLM 配置状态", data.aiQueueStatus?.llmConfigured ? "已启用" : "未配置")
    );
    bodyEl.appendChild(kpis);

    // AI 调度队列实时状态
    const q = data.aiQueueStatus || {};
    bodyEl.appendChild(el("h2", { className: "ops-section-title", text: "AI 分析调度队列状态" }));
    bodyEl.appendChild(
      el(
        "div",
        { className: "ops-queue-grid" },
        buildQueueItem("活跃并发槽位", `${q.activeSlots ?? 0} / ${q.maxConcurrency ?? 0}`),
        buildQueueItem("前台排队 / 进行中", `${q.foregroundWaiters ?? 0} / ${q.inflightCount ?? 0}`),
        buildQueueItem("后台预热队列", `${q.queuedBackgroundCount ?? 0} 条`),
        buildQueueItem("主分析模型", q.primaryModel || "--"),
        buildQueueItem("备用模型", q.fallbackModel || "--"),
        buildQueueItem("后台进行中", `${q.backgroundInflightCount ?? 0} 条`)
      )
    );

    // 近 7 天各用户热备份安全下载
    bodyEl.appendChild(el("h2", { className: "ops-section-title", text: "各用户近 7 天 SQLite 热备份" }));
    const backups = Array.isArray(data.backups) ? data.backups : [];
    if (backups.length === 0) {
      bodyEl.appendChild(el("p", { className: "field-hint", text: "暂无用户备份文件" }));
    } else {
      for (const grp of backups) {
        const titleText = grp.alias ? `${grp.alias} (${grp.userId})` : grp.userId;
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
        bodyEl.appendChild(
          el(
            "div",
            { className: "backup-group" },
            el(
              "div",
              { className: "backup-group-head" },
              el("span", { text: titleText }),
              el("span", { className: "panel-caption", text: `共 ${grp.files?.length || 0} 份` })
            ),
            filesWrap
          )
        );
      }
    }

    // 近期审计日志
    bodyEl.appendChild(el("h2", { className: "ops-section-title", text: "近期管理审计记录（admin_audit.log）" }));
    const logs = Array.isArray(data.recentAuditLogs) ? data.recentAuditLogs : [];
    if (logs.length === 0) {
      bodyEl.appendChild(el("p", { className: "field-hint", text: "暂无审计记录" }));
    } else {
      const tbody = el("tbody");
      for (const entry of logs) {
        const tsVal = entry.timestamp || entry.ts;
        const userVal = entry.targetUserId || entry.userId;
        const rideVal = entry.targetRideId || entry.rideId;
        tbody.appendChild(
          el(
            "tr",
            {},
            el("td", { className: "tabular", text: formatDateTimeLocal(tsVal) }),
            el("td", { className: "mono", text: entry.action || "--" }),
            el("td", { className: "mono", text: userVal || "--" }),
            el("td", { className: "mono", text: rideVal ? String(rideVal).slice(0, 8) : "--" }),
            el("td", { text: entry.detail || "--" })
          )
        );
      }
      bodyEl.appendChild(
        el(
          "div",
          { className: "ops-table-wrap" },
          el(
            "table",
            { className: "ops-table" },
            el(
              "thead",
              {},
              el(
                "tr",
                {},
                el("th", { text: "时间" }),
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
  } catch (err) {
    metaEl.textContent = "加载失败";
    bodyEl.appendChild(el("p", { className: "inline-error", text: err.message }));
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
    el("span", { style: { color: "var(--text-secondary)" }, text: label }),
    el("strong", { text: String(val) })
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

  // Topbar & Sidebar
  document.getElementById("btn-open-system").addEventListener("click", openSystemOpsDialog);
  document.getElementById("btn-refresh-ops").addEventListener("click", loadSystemOpsContent);
  document.getElementById("btn-refresh-users").addEventListener("click", () => loadUsers(false));

  // Rides filters
  document.getElementById("filter-search").addEventListener("input", (e) => {
    state.filters.q = e.target.value;
    clearTimeout(searchDebounceTimer);
    searchDebounceTimer = setTimeout(() => loadUserRides(false), 260);
  });
  document.getElementById("filter-start-date").addEventListener("change", (e) => {
    state.filters.startDate = e.target.value;
    loadUserRides(false);
  });
  document.getElementById("filter-end-date").addEventListener("change", (e) => {
    state.filters.endDate = e.target.value;
    loadUserRides(false);
  });
  document.getElementById("filter-sort").addEventListener("change", (e) => {
    const [sortBy, sortOrder] = e.target.value.split(":");
    state.filters.sortBy = sortBy;
    state.filters.sortOrder = sortOrder || "desc";
    loadUserRides(false);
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
  document.getElementById("btn-cancel-merge").addEventListener("click", exitMergeMode);
  document.getElementById("btn-confirm-merge").addEventListener("click", handleConfirmMerge);

  // Mobile back
  document.getElementById("btn-mobile-back").addEventListener("click", closeMobileDetail);

  // Detail toolbar actions
  document.getElementById("btn-ride-copy").addEventListener("click", openCopyRideDialog);
  document.getElementById("btn-ride-crop").addEventListener("click", toggleCropMode);
  document.getElementById("btn-ride-edit").addEventListener("click", openEditRideDialog);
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

  // User Settings modal
  document.getElementById("user-color-input").addEventListener("input", (e) => {
    renderColorSwatches(e.target.value);
  });
  document.getElementById("form-user-settings").addEventListener("submit", handleSaveUserSettings);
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
      showLoginView("管理员登录态已过期，请重新登录");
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
