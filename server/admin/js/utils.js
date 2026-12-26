/**
 * VeloPro Web Admin — 安全 DOM 工具与格式化函数（强制防 XSS，严禁注入未转义 HTML）
 */

export function clear(node) {
  while (node.firstChild) {
    node.removeChild(node.firstChild);
  }
}

export function el(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, val] of Object.entries(attrs)) {
    if (val === undefined || val === null || val === false) continue;
    if (key === "className") {
      node.className = String(val);
    } else if (key === "text") {
      node.textContent = String(val);
    } else if (key === "dataset" && typeof val === "object") {
      for (const [dk, dv] of Object.entries(val)) {
        if (dv !== undefined && dv !== null) node.dataset[dk] = String(dv);
      }
    } else if (key.startsWith("on") && typeof val === "function") {
      node.addEventListener(key.slice(2).toLowerCase(), val);
    } else if (key === "style" && typeof val === "object") {
      Object.assign(node.style, val);
    } else if (val === true) {
      node.setAttribute(key, "");
    } else {
      node.setAttribute(key, String(val));
    }
  }
  for (const child of children.flat()) {
    if (child === undefined || child === null || child === false) continue;
    if (typeof child === "string" || typeof child === "number") {
      node.appendChild(document.createTextNode(String(child)));
    } else {
      node.appendChild(child);
    }
  }
  return node;
}

export function showToast(message, type = "info") {
  const stack = document.getElementById("toast-stack");
  if (!stack) return;
  if (typeof stack.showPopover === "function") {
    try {
      if (!stack.matches(":popover-open")) {
        stack.showPopover();
      }
    } catch (_) {}
  }
  const item = el("div", {
    className: `toast ${type === "error" ? "toast-error" : type === "success" ? "toast-success" : ""}`,
    text: message,
  });
  stack.appendChild(item);
  setTimeout(() => {
    item.style.opacity = "0";
    item.style.transition = "opacity 0.18s ease";
    setTimeout(() => {
      item.remove();
      if (stack.childElementCount === 0 && typeof stack.hidePopover === "function") {
        try {
          if (stack.matches(":popover-open")) {
            stack.hidePopover();
          }
        } catch (_) {}
      }
    }, 200);
  }, type === "error" ? 4200 : 2800);
}

export function formatDistanceKm(meters, digits = 2) {
  const num = Number(meters);
  if (!Number.isFinite(num)) return "0.00";
  return (num / 1000).toFixed(digits);
}

export function formatSpeedKmh(mps, digits = 1) {
  const num = Number(mps);
  if (!Number.isFinite(num) || num < 0) return "0.0";
  return (num * 3.6).toFixed(digits);
}

export function formatDuration(seconds) {
  const total = Math.max(0, Math.round(Number(seconds) || 0));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = total % 60;
  if (h > 0) {
    return `${h}:${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
  }
  return `${String(m).padStart(2, "0")}:${String(s).padStart(2, "0")}`;
}

export function formatNumber(val, digits = 0, fallback = "--") {
  if (val === null || val === undefined || val === "") return fallback;
  const num = Number(val);
  if (!Number.isFinite(num)) return fallback;
  return num.toFixed(digits);
}

export function formatWeightKg(val) {
  if (val === null || val === undefined || val === "") return null;
  const num = Number(val);
  if (!Number.isFinite(num) || num <= 0) return null;
  return num.toFixed(1);
}

const UTC8_OFFSET_MS = 8 * 60 * 60 * 1000;

function parseUtcIsoDate(isoStr) {
  if (!isoStr) return null;
  let normalized = String(isoStr).trim();
  if (!normalized) return null;
  if (/^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?$/.test(normalized)) {
    normalized = normalized.replace(" ", "T") + "Z";
  }
  const dt = new Date(normalized);
  return Number.isNaN(dt.getTime()) ? null : dt;
}

function getUtc8Parts(dt) {
  const shifted = new Date(dt.getTime() + UTC8_OFFSET_MS);
  return {
    y: shifted.getUTCFullYear(),
    m: String(shifted.getUTCMonth() + 1).padStart(2, "0"),
    d: String(shifted.getUTCDate()).padStart(2, "0"),
    hh: String(shifted.getUTCHours()).padStart(2, "0"),
    mm: String(shifted.getUTCMinutes()).padStart(2, "0"),
    ss: String(shifted.getUTCSeconds()).padStart(2, "0"),
  };
}

export function formatDateTimeLocal(isoStr) {
  const dt = parseUtcIsoDate(isoStr);
  if (!dt) return "--";
  const p = getUtc8Parts(dt);
  return `${p.y}-${p.m}-${p.d} ${p.hh}:${p.mm}`;
}

export function formatDateTimeCompact(isoStr) {
  const dt = parseUtcIsoDate(isoStr);
  if (!dt) return "--";
  const nowYear = getUtc8Parts(new Date()).y;
  const p = getUtc8Parts(dt);
  return p.y === nowYear ? `${p.m}-${p.d} ${p.hh}:${p.mm}` : `${p.y}-${p.m}-${p.d} ${p.hh}:${p.mm}`;
}

export function formatDateRange(startIso, endIso) {
  const s = parseUtcIsoDate(startIso);
  if (!s) return "--";
  const startText = formatDateTimeLocal(startIso);
  if (!endIso) return startText;
  const e = parseUtcIsoDate(endIso);
  if (!e) return startText;
  const sp = getUtc8Parts(s);
  const ep = getUtc8Parts(e);
  const sameDay = sp.y === ep.y && sp.m === ep.m && sp.d === ep.d;
  if (sameDay) {
    return `${startText} – ${ep.hh}:${ep.mm}`;
  }
  return `${startText} – ${formatDateTimeLocal(endIso)}`;
}

export function toDatetimeLocalInputValue(isoStr) {
  const dt = parseUtcIsoDate(isoStr);
  if (!dt) return "";
  const p = getUtc8Parts(dt);
  return `${p.y}-${p.m}-${p.d}T${p.hh}:${p.mm}:${p.ss}`;
}

export function fromDatetimeLocalInputValue(val) {
  if (!val) return null;
  const trimmed = String(val).trim();
  if (!trimmed) return null;
  const withTz = /(?:Z|[+-]\d{2}:?\d{2})$/i.test(trimmed) ? trimmed : `${trimmed}+08:00`;
  const dt = new Date(withTz);
  if (Number.isNaN(dt.getTime())) return null;
  return dt.toISOString();
}

export function bikeTypeLabel(code) {
  const map = {
    road: "公路车",
    gravel: "砾石车",
    mountain: "山地车",
    commuter: "通勤车",
  };
  return map[code] || "未指定";
}

/**
 * 清洗地名展示（与 iOS RideMetricsFormatter.cleanedLocationName 对齐）
 */
export function cleanLocationName(raw) {
  if (!raw || typeof raw !== "string") return "";
  const trimmed = raw.trim();
  if (!trimmed) return "";
  const ignored = new Set(["中国", "中国大陆", "中华人民共和国", "china", "china mainland", "mainland china"]);
  const parts = trimmed
    .split(/[,，·]/)
    .map((seg) => {
      let t = seg.trim();
      if (!t || ignored.has(t.toLowerCase())) return "";
      for (const prefix of ["中华人民共和国", "中国大陆", "中国"]) {
        if (t.startsWith(prefix) && t.length > prefix.length) {
          t = t.slice(prefix.length).trim();
        }
      }
      return t;
    })
    .filter(Boolean);
  return parts.join(" · ");
}

export function userDisplayName(user) {
  if (!user) return "";
  return user.alias && user.alias.trim() ? user.alias.trim() : user.userId;
}

export function isDarkTheme() {
  const meta = document.querySelector('meta[name="color-scheme"]');
  const content = meta ? meta.content : "light dark";
  if (content === "dark") return true;
  if (content === "light") return false;
  return Boolean(window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches);
}

/**
 * 与后端和 iOS 对齐的 0 RPM 踏频功率门控：踏频明确为 0 时强制功率为 0 W。
 */
export function effectiveTrackPower(pt) {
  if (!pt) return null;
  if (pt.cadence !== null && pt.cadence !== undefined && Number(pt.cadence) === 0) {
    return 0;
  }
  const v = Number(pt.estimatedPower);
  return Number.isFinite(v) && v >= 0 ? v : null;
}

/**
 * 统一按钮异步防重入包装：执行前禁用并切换文案，结束后按配置恢复状态。
 */
export async function withBusyButton(btn, fn, options = {}) {
  const { busyText = null, restoreText = null, restoreDisabled = true } = options;
  const prevText = btn ? btn.textContent : null;
  if (btn) {
    btn.disabled = true;
    if (busyText !== null) btn.textContent = busyText;
  }
  try {
    return await fn();
  } finally {
    if (btn) {
      if (restoreDisabled) btn.disabled = false;
      if (restoreText !== null) {
        btn.textContent = typeof restoreText === "function" ? restoreText(prevText) : restoreText;
      } else if (busyText !== null && prevText !== null) {
        btn.textContent = prevText;
      }
    }
  }
}

/**
 * 构建近 12 周每周里程纯 SVG 微型柱状图
 */
export function buildWeeklySparklineSvg(weeklyKm = []) {
  const ns = "http://www.w3.org/2000/svg";
  const values = Array.isArray(weeklyKm) && weeklyKm.length === 12
    ? weeklyKm.map((v) => Math.max(0, Number(v) || 0))
    : new Array(12).fill(0);
  const maxVal = Math.max(...values, 1);

  const svg = document.createElementNS(ns, "svg");
  svg.setAttribute("viewBox", "0 0 180 36");
  svg.setAttribute("class", "user-spark-svg");
  svg.setAttribute("role", "img");
  svg.setAttribute("aria-label", "近 12 周每周里程柱图");

  const barW = 10;
  const gap = 5;
  values.forEach((km, idx) => {
    const x = idx * (barW + gap) + 2;
    const h = km > 0 ? Math.max(4, Math.round((km / maxVal) * 32)) : 3;
    const y = 35 - h;
    const rect = document.createElementNS(ns, "rect");
    rect.setAttribute("x", String(x));
    rect.setAttribute("y", String(y));
    rect.setAttribute("width", String(barW));
    rect.setAttribute("height", String(h));
    rect.setAttribute("rx", "2.5");
    rect.setAttribute("fill", "currentColor");
    rect.setAttribute("fill-opacity", km > 0 ? (idx === 11 ? "1" : "0.68") : "0.14");

    const title = document.createElementNS(ns, "title");
    const weeksAgo = 11 - idx;
    const label = weeksAgo === 0 ? "本周" : `${weeksAgo} 周前`;
    title.textContent = `${label}：${km.toFixed(1)} km`;
    rect.appendChild(title);
    svg.appendChild(rect);
  });

  return svg;
}
