/**
 * VeloPro Web Admin — 安全 DOM 工具与格式化函数（强制防 XSS，严禁注入未转义 HTML）
 */

export function escapeHtml(raw) {
  return String(raw ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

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
  const item = el("div", {
    className: `toast ${type === "error" ? "toast-error" : type === "success" ? "toast-success" : ""}`,
    text: message,
  });
  stack.appendChild(item);
  setTimeout(() => {
    item.style.opacity = "0";
    item.style.transition = "opacity 0.18s ease";
    setTimeout(() => item.remove(), 200);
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

export function formatDateTimeLocal(isoStr) {
  if (!isoStr) return "--";
  const dt = new Date(isoStr);
  if (Number.isNaN(dt.getTime())) return String(isoStr);
  const y = dt.getFullYear();
  const m = String(dt.getMonth() + 1).padStart(2, "0");
  const d = String(dt.getDate()).padStart(2, "0");
  const hh = String(dt.getHours()).padStart(2, "0");
  const mm = String(dt.getMinutes()).padStart(2, "0");
  return `${y}-${m}-${d} ${hh}:${mm}`;
}

export function formatDateShort(isoStr) {
  if (!isoStr) return "暂无记录";
  const dt = new Date(isoStr);
  if (Number.isNaN(dt.getTime())) return String(isoStr);
  const y = dt.getFullYear();
  const m = String(dt.getMonth() + 1).padStart(2, "0");
  const d = String(dt.getDate()).padStart(2, "0");
  return `${y}-${m}-${d}`;
}

export function toDatetimeLocalInputValue(isoStr) {
  if (!isoStr) return "";
  const dt = new Date(isoStr);
  if (Number.isNaN(dt.getTime())) return "";
  const y = dt.getFullYear();
  const m = String(dt.getMonth() + 1).padStart(2, "0");
  const d = String(dt.getDate()).padStart(2, "0");
  const hh = String(dt.getHours()).padStart(2, "0");
  const mm = String(dt.getMinutes()).padStart(2, "0");
  const ss = String(dt.getSeconds()).padStart(2, "0");
  return `${y}-${m}-${d}T${hh}:${mm}:${ss}`;
}

export function fromDatetimeLocalInputValue(val) {
  if (!val) return null;
  const dt = new Date(val);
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

export function userDisplayName(user) {
  if (!user) return "";
  return user.alias && user.alias.trim() ? user.alias.trim() : user.userId;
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
  svg.setAttribute("viewBox", "0 0 120 28");
  svg.setAttribute("class", "user-spark-svg");
  svg.setAttribute("role", "img");
  svg.setAttribute("aria-label", "近 12 周每周里程柱图");

  const barW = 7;
  const gap = 3;
  values.forEach((km, idx) => {
    const x = idx * (barW + gap) + 1;
    const h = km > 0 ? Math.max(3, Math.round((km / maxVal) * 24)) : 2;
    const y = 27 - h;
    const rect = document.createElementNS(ns, "rect");
    rect.setAttribute("x", String(x));
    rect.setAttribute("y", String(y));
    rect.setAttribute("width", String(barW));
    rect.setAttribute("height", String(h));
    rect.setAttribute("rx", "2");
    rect.setAttribute("fill", km > 0 ? "#FC4C02" : "currentColor");
    rect.setAttribute("fill-opacity", km > 0 ? (idx === 11 ? "1" : "0.78") : "0.14");

    const title = document.createElementNS(ns, "title");
    const weeksAgo = 11 - idx;
    const label = weeksAgo === 0 ? "本周" : `${weeksAgo} 周前`;
    title.textContent = `${label}：${km.toFixed(1)} km`;
    rect.appendChild(title);
    svg.appendChild(rect);
  });

  return svg;
}
