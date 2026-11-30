/**
 * VeloPro Web Admin — 4 张精简实心面积图（心率红 / 速度蓝 / 功率紫 / 海拔灰）
 * 纯原生 HTML5 Canvas 绘制，支持鼠标与手指悬停四图联动 + 同步地图高亮游标。
 */

const CHART_CONFIGS = [
  {
    key: "hr",
    canvasId: "chart-canvas-hr",
    metaId: "chart-meta-hr",
    unit: "bpm",
    digits: 0,
    fillLight: "#CE3C3C",
    fillDark: "#D64949",
    extract: (pt) => (pt.heartRate !== null && pt.heartRate !== undefined && pt.heartRate > 0 ? Number(pt.heartRate) : null),
    minFloor: 50,
  },
  {
    key: "speed",
    canvasId: "chart-canvas-speed",
    metaId: "chart-meta-speed",
    unit: "km/h",
    digits: 1,
    fillLight: "#2D73C7",
    fillDark: "#3E86DC",
    extract: (pt) => {
      const v = Number(pt.speed);
      return Number.isFinite(v) && v >= 0 ? v * 3.6 : null;
    },
    minFloor: 0,
  },
  {
    key: "power",
    canvasId: "chart-canvas-power",
    metaId: "chart-meta-power",
    unit: "W",
    digits: 0,
    fillLight: "#7A46D4",
    fillDark: "#8F5CE8",
    extract: (pt) => {
      if (pt.cadence !== null && pt.cadence !== undefined && Number(pt.cadence) === 0) {
        return 0;
      }
      const v = Number(pt.estimatedPower);
      return Number.isFinite(v) && v >= 0 ? v : null;
    },
    minFloor: 0,
  },
  {
    key: "cadence",
    cardId: "chart-card-cadence",
    canvasId: "chart-canvas-cadence",
    metaId: "chart-meta-cadence",
    unit: "RPM",
    digits: 0,
    fillLight: "#1D9A8C",
    fillDark: "#2BB3A4",
    optional: true,
    extract: (pt) => {
      if (pt.cadence === null || pt.cadence === undefined) return null;
      const v = Number(pt.cadence);
      return Number.isFinite(v) && v >= 0 ? v : null;
    },
    minFloor: 0,
  },
  {
    key: "elev",
    canvasId: "chart-canvas-elev",
    metaId: "chart-meta-elev",
    unit: "m",
    digits: 0,
    fillLight: "#B6B6B3",
    fillDark: "#7E7E7B",
    extract: (pt) => {
      const v = Number(pt.altitude);
      return Number.isFinite(v) ? v : null;
    },
    minFloor: null,
  },
];

export class TelemetryChartsPanel {
  constructor(options = {}) {
    this.onHoverIndex = options.onHoverIndex || (() => {});
    this.points = [];
    this.hoverIndex = null;
    this.charts = CHART_CONFIGS.map((cfg) => ({
      cfg,
      cardEl: cfg.cardId ? document.getElementById(cfg.cardId) : null,
      canvas: document.getElementById(cfg.canvasId),
      metaEl: document.getElementById(cfg.metaId),
      values: [],
      hasData: false,
      minVal: 0,
      maxVal: 1,
      avgVal: 0,
    }));

    this._bindEvents();
    this._setupResizeObserver();
  }

  _isDarkMode() {
    const meta = document.querySelector('meta[name="color-scheme"]');
    const content = meta ? meta.content : "light dark";
    if (content === "dark") return true;
    if (content === "light") return false;
    return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches;
  }

  _setupResizeObserver() {
    if (typeof ResizeObserver !== "undefined") {
      this._ro = new ResizeObserver(() => this.drawAll());
      for (const ch of this.charts) {
        if (ch.canvas) this._ro.observe(ch.canvas);
      }
    }
  }

  _bindEvents() {
    const padLeft = 36;
    const padRight = 10;

    for (const ch of this.charts) {
      if (!ch.canvas) continue;
      const handlePointer = (clientX) => {
        if (!this.points.length) return;
        const rect = ch.canvas.getBoundingClientRect();
        const plotW = Math.max(1, rect.width - padLeft - padRight);
        const rel = Math.max(0, Math.min(1, (clientX - rect.left - padLeft) / plotW));
        const idx = Math.round(rel * (this.points.length - 1));
        this.setHoverIndex(idx, true);
      };

      ch.canvas.addEventListener("pointermove", (e) => handlePointer(e.clientX));
      ch.canvas.addEventListener("pointerdown", (e) => handlePointer(e.clientX));
      ch.canvas.addEventListener("pointerleave", () => this.setHoverIndex(null, true));
    }
  }

  setTrackPoints(points) {
    this.points = Array.isArray(points) ? points : [];
    this.hoverIndex = null;

    for (const ch of this.charts) {
      const vals = this.points.map((pt) => ch.cfg.extract(pt));
      const valid = vals.filter((v) => v !== null && Number.isFinite(v));
      ch.values = vals;
      ch.hasData =
        valid.length >= 2 &&
        ((ch.cfg.key !== "power" && ch.cfg.key !== "cadence") || valid.some((v) => v > 0));
      if (ch.cardEl && ch.cfg.optional) {
        ch.cardEl.hidden = !ch.hasData;
      }
      if (ch.hasData) {
        const rawMin = Math.min(...valid);
        const rawMax = Math.max(...valid);
        const avgPool =
          ch.cfg.key === "cadence" ? valid.filter((v) => v > 0) : valid;
        ch.avgVal = avgPool.length > 0
          ? avgPool.reduce((a, b) => a + b, 0) / avgPool.length
          : 0;
        if (ch.cfg.minFloor !== null) {
          ch.minVal = Math.min(ch.cfg.minFloor, rawMin);
        } else {
          const margin = Math.max(4, (rawMax - rawMin) * 0.14);
          ch.minVal = rawMin - margin;
        }
        ch.maxVal = rawMax <= ch.minVal ? ch.minVal + 10 : rawMax + (rawMax - ch.minVal) * 0.08;
      } else {
        ch.minVal = 0;
        ch.maxVal = 1;
        ch.avgVal = 0;
      }
      this._updateMetaHeader(ch);
    }

    this.drawAll();
  }

  setHoverIndex(idx, notify = false) {
    const next = idx === null || idx === undefined ? null : idx;
    if (this.hoverIndex === next) return;
    this.hoverIndex = next;
    for (const ch of this.charts) {
      this._updateMetaHeader(ch);
    }
    this.drawAll();
    if (notify) {
      this.onHoverIndex(next);
    }
  }

  _updateMetaHeader(ch) {
    if (!ch.metaEl) return;
    if (!ch.hasData) {
      ch.metaEl.textContent = "无数据";
      return;
    }
    const { digits, unit } = ch.cfg;
    if (this.hoverIndex !== null && ch.values[this.hoverIndex] !== null && ch.values[this.hoverIndex] !== undefined) {
      const v = ch.values[this.hoverIndex];
      const pt = this.points[this.hoverIndex];
      const distKm = ((Number(pt?.distanceFromStart) || 0) / 1000).toFixed(2);
      ch.metaEl.textContent = `${v.toFixed(digits)} ${unit} · ${distKm} km`;
    } else {
      const valid = ch.values.filter((v) => v !== null);
      const peak = Math.max(...valid);
      ch.metaEl.textContent = `均 ${ch.avgVal.toFixed(digits)} / 峰 ${peak.toFixed(digits)} ${unit}`;
    }
  }

  drawAll() {
    for (const ch of this.charts) {
      this._drawChart(ch);
    }
  }

  _drawChart(ch) {
    const canvas = ch.canvas;
    if (!canvas) return;
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return;

    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const pxW = Math.round(rect.width * dpr);
    const pxH = Math.round(rect.height * dpr);
    if (canvas.width !== pxW || canvas.height !== pxH) {
      canvas.width = pxW;
      canvas.height = pxH;
    }

    const ctx = canvas.getContext("2d");
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, rect.width, rect.height);

    const w = rect.width;
    const h = rect.height;
    const dark = this._isDarkMode();
    const padLeft = 36;
    const padRight = 10;
    const padTop = 8;
    const padBottom = 20;
    const plotW = Math.max(10, w - padLeft - padRight);
    const plotH = Math.max(10, h - padTop - padBottom);

    if (!ch.hasData) {
      ctx.fillStyle = dark ? "#6D6D75" : "#8F8D87";
      ctx.font = "500 12px -apple-system, BlinkMacSystemFont, PingFang SC, sans-serif";
      ctx.textAlign = "center";
      ctx.fillText("本次骑行未记录该项数据", w / 2, h / 2 + 3);
      return;
    }

    const gridColor = dark ? "rgba(255,255,255,0.09)" : "rgba(17,17,17,0.075)";
    const labelColor = dark ? "#8C8C94" : "#807E78";
    const fillColor = dark ? ch.cfg.fillDark : ch.cfg.fillLight;

    // 水平参考线与 Y 轴刻度（3 档）
    ctx.font = "500 10px -apple-system, BlinkMacSystemFont, sans-serif";
    ctx.textAlign = "right";
    ctx.textBaseline = "middle";
    for (let i = 0; i <= 2; i++) {
      const frac = i / 2;
      const y = padTop + plotH * (1 - frac);
      const val = ch.minVal + (ch.maxVal - ch.minVal) * frac;

      ctx.beginPath();
      ctx.moveTo(padLeft, y);
      ctx.lineTo(padLeft + plotW, y);
      ctx.strokeStyle = gridColor;
      ctx.lineWidth = 1;
      ctx.stroke();

      ctx.fillStyle = labelColor;
      ctx.fillText(val.toFixed(0), padLeft - 5, y);
    }

    // 实心面积图绘制
    const n = ch.values.length;
    const denom = Math.max(1, n - 1);
    const baseY = padTop + plotH;
    const range = Math.max(1e-6, ch.maxVal - ch.minVal);

    const xOf = (idx) => padLeft + (idx / denom) * plotW;
    const yOf = (val) => padTop + plotH * (1 - Math.max(0, Math.min(1, (val - ch.minVal) / range)));

    ctx.save();
    ctx.fillStyle = fillColor;
    ctx.globalAlpha = ch.cfg.key === "elev" ? 0.55 : 0.88;

    let runStart = null;
    const flushRun = (startI, endI) => {
      if (startI === null || endI < startI) return;
      ctx.beginPath();
      ctx.moveTo(xOf(startI), baseY);
      for (let i = startI; i <= endI; i++) {
        ctx.lineTo(xOf(i), yOf(ch.values[i]));
      }
      ctx.lineTo(xOf(endI), baseY);
      ctx.closePath();
      ctx.fill();
    };

    for (let i = 0; i < n; i++) {
      if (ch.values[i] !== null) {
        if (runStart === null) runStart = i;
      } else if (runStart !== null) {
        flushRun(runStart, i - 1);
        runStart = null;
      }
    }
    if (runStart !== null) flushRun(runStart, n - 1);
    ctx.restore();

    // 底部距离刻度
    const totalDistKm = (Number(this.points[n - 1]?.distanceFromStart) || 0) / 1000;
    ctx.fillStyle = labelColor;
    ctx.font = "500 10px -apple-system, BlinkMacSystemFont, sans-serif";
    ctx.textBaseline = "top";
    ctx.textAlign = "left";
    ctx.fillText("0 km", padLeft, baseY + 5);
    if (totalDistKm > 0.2) {
      ctx.textAlign = "center";
      ctx.fillText(`${(totalDistKm / 2).toFixed(1)} km`, padLeft + plotW / 2, baseY + 5);
      ctx.textAlign = "right";
      ctx.fillText(`${totalDistKm.toFixed(1)} km`, padLeft + plotW, baseY + 5);
    }

    // 同步悬停标尺线与圆点
    if (this.hoverIndex !== null && this.hoverIndex >= 0 && this.hoverIndex < n) {
      const hx = xOf(this.hoverIndex);
      ctx.save();
      ctx.beginPath();
      ctx.moveTo(hx, padTop);
      ctx.lineTo(hx, baseY);
      ctx.strokeStyle = dark ? "rgba(255,255,255,0.55)" : "rgba(17,17,17,0.45)";
      ctx.lineWidth = 1;
      ctx.stroke();

      const hv = ch.values[this.hoverIndex];
      if (hv !== null) {
        const hy = yOf(hv);
        ctx.beginPath();
        ctx.arc(hx, hy, 4, 0, Math.PI * 2);
        ctx.fillStyle = "#FFFFFF";
        ctx.fill();
        ctx.lineWidth = 2;
        ctx.strokeStyle = fillColor;
        ctx.stroke();
      }
      ctx.restore();
    }
  }
}
