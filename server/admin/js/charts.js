/**
 * VeloPro Web Admin — 多维遥测图表（速度 / 心率 / 功率 / 条件踏频 / 海拔）
 * 纯原生 HTML5 Canvas 绘制，与 iOS VeloPalette 同源克制色板，
 * 支持多图同步游标、干净悬浮读数气泡与高 DPI 锐利曲线。
 */

import { effectiveTrackPower, isDarkTheme } from "./utils.js";

const CHART_CONFIGS = [
  {
    key: "speed",
    canvasId: "chart-canvas-speed",
    metaId: "chart-meta-speed",
    unit: "km/h",
    digits: 1,
    strokeLight: "#007AFF",
    strokeDark: "#0A84FF",
    fillTopLight: "rgba(0, 122, 255, 0.28)",
    fillBotLight: "rgba(0, 122, 255, 0.02)",
    fillTopDark: "rgba(10, 132, 255, 0.28)",
    fillBotDark: "rgba(10, 132, 255, 0.02)",
    extract: (pt) => {
      const v = Number(pt.speed);
      return Number.isFinite(v) && v >= 0 ? v * 3.6 : null;
    },
    minFloor: 0,
  },
  {
    key: "hr",
    canvasId: "chart-canvas-hr",
    metaId: "chart-meta-hr",
    unit: "bpm",
    digits: 0,
    strokeLight: "#FF2D55",
    strokeDark: "#FF375F",
    fillTopLight: "rgba(255, 45, 85, 0.28)",
    fillBotLight: "rgba(255, 45, 85, 0.02)",
    fillTopDark: "rgba(255, 55, 95, 0.28)",
    fillBotDark: "rgba(255, 55, 95, 0.02)",
    extract: (pt) =>
      pt.heartRate !== null && pt.heartRate !== undefined && Number(pt.heartRate) > 0
        ? Number(pt.heartRate)
        : null,
    minFloor: 50,
  },
  {
    key: "power",
    canvasId: "chart-canvas-power",
    metaId: "chart-meta-power",
    unit: "W",
    digits: 0,
    strokeLight: "#5856D6",
    strokeDark: "#7D7AFF",
    fillTopLight: "rgba(88, 86, 214, 0.28)",
    fillBotLight: "rgba(88, 86, 214, 0.02)",
    fillTopDark: "rgba(125, 122, 255, 0.28)",
    fillBotDark: "rgba(125, 122, 255, 0.02)",
    extract: effectiveTrackPower,
    minFloor: 0,
  },
  {
    key: "cadence",
    cardId: "chart-card-cadence",
    canvasId: "chart-canvas-cadence",
    metaId: "chart-meta-cadence",
    unit: "RPM",
    digits: 0,
    strokeLight: "#00A8B5",
    strokeDark: "#40CBE0",
    fillTopLight: "rgba(0, 168, 181, 0.28)",
    fillBotLight: "rgba(0, 168, 181, 0.02)",
    fillTopDark: "rgba(64, 203, 224, 0.28)",
    fillBotDark: "rgba(64, 203, 224, 0.02)",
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
    strokeLight: "#6E7F91",
    strokeDark: "#8E9FAD",
    fillTopLight: "rgba(110, 127, 145, 0.28)",
    fillBotLight: "rgba(110, 127, 145, 0.02)",
    fillTopDark: "rgba(142, 159, 173, 0.28)",
    fillBotDark: "rgba(142, 159, 173, 0.02)",
    extract: (pt) => {
      const v = Number(pt.altitude);
      return Number.isFinite(v) ? v : null;
    },
    minFloor: null,
  },
];

const PAD_LEFT = 46;
const PAD_RIGHT = 14;
const PAD_TOP = 30;
const PAD_BOTTOM = 24;
const CANVAS_FONT_STACK = '"Figtree", -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif';
const HR_DISPLAY_MAX_GAP_SEC = 45.0;
const HR_DISPLAY_TARGET_BINS = 140;
const HR_DISPLAY_SPATIAL_BLACKOUT_MIN_METERS = 1000.0;
const HR_DISPLAY_SPATIAL_BLACKOUT_FRACTION = 0.08;
const HR_MIN_VALID_BPM = 30;
const HR_MAX_VALID_BPM = 230;

/**
 * 纯展示层心率 Double 精度平滑管线（绝不修改原始 points 或平均/峰值统计）：
 * 1. 过滤有效心率点（跳过 nil/无效值）并执行孤立单点光学毛刺剔除；
 * 2. 仅在 > 45s 时间暂停处阻止去阶梯跨暂停造假斜坡，全部结果保留在单一连续距离有序数组中（绝不因红灯暂停或瞬时 nil 丢点切碎距离轴曲线）；
 * 3. 仅当出现真实大跨度空间断流（> max(1.0 km, totalDistanceKm * 0.08) 且零心率样本）时切分视觉分段；
 * 4. 合并同横轴重合点（消除红灯同坐标垂直断崖），统一按距离等宽分桶求 Double 均值（~140 桶）并精确保留全局峰值桶；
 * 5. 1 轮轻度 Double 精度 3 点二项平滑 [0.25, 0.50, 0.25]（保护段首尾与全局峰值）。
 *
 * @param {Array<object>} points
 * @param {Array<number>} xFractions
 * @param {{ targetBins?: number, maxGapSeconds?: number, smoothingPasses?: number }} [options]
 * @returns {Array<Array<{ xFrac: number, bpm: number }>>}
 */
export function buildSmoothHeartRateDisplaySeries(points, xFractions, options = {}) {
  const n = Array.isArray(points) ? points.length : 0;
  if (n === 0) return [];

  const targetBins = Math.max(20, Number(options.targetBins) || HR_DISPLAY_TARGET_BINS);
  const maxGapSeconds = Number.isFinite(options.maxGapSeconds) ? options.maxGapSeconds : HR_DISPLAY_MAX_GAP_SEC;
  const smoothingPasses = Number.isFinite(options.smoothingPasses) ? Math.max(0, options.smoothingPasses) : 1;

  // 提取有效心率点与时间戳/距离/横轴位置（跳过 nil/无效心率点）
  const rawValid = [];
  for (let i = 0; i < n; i++) {
    const pt = points[i];
    const hr = pt && pt.heartRate !== null && pt.heartRate !== undefined ? Number(pt.heartRate) : NaN;
    if (!Number.isFinite(hr) || hr < HR_MIN_VALID_BPM || hr > HR_MAX_VALID_BPM) continue;
    const ms = Date.parse(pt.timestamp || "");
    const tSec = Number.isFinite(ms) ? ms / 1000 : null;
    const rawDist = pt.distanceFromStart;
    const distMeters = rawDist !== null && rawDist !== undefined && Number.isFinite(Number(rawDist))
      ? Math.max(0, Number(rawDist))
      : null;
    const xFrac = Number.isFinite(xFractions?.[i]) ? xFractions[i] : (n > 1 ? i / (n - 1) : 0);
    rawValid.push({ index: i, tSec, distMeters, xFrac, bpm: hr });
  }
  if (rawValid.length === 0) return [];

  // 1. 孤立单点光学毛刺清洗（与 iOS despikeSamples 同源）
  const despiked = rawValid.map((s) => ({ ...s }));
  for (let i = 1; i < despiked.length - 1; i++) {
    const prev = despiked[i - 1];
    const curr = despiked[i];
    const next = despiked[i + 1];
    const hasTimes = prev.tSec !== null && curr.tSec !== null && next.tSec !== null;
    const leftDt = hasTimes ? curr.tSec - prev.tSec : 1;
    const rightDt = hasTimes ? next.tSec - curr.tSec : 1;
    if (leftDt < 0 || leftDt > maxGapSeconds || rightDt < 0 || rightDt > maxGapSeconds) continue;
    const dLeft = curr.bpm - prev.bpm;
    const dRight = curr.bpm - next.bpm;
    if (
      Math.abs(dLeft) >= 18 &&
      Math.abs(dRight) >= 18 &&
      Math.abs(prev.bpm - next.bpm) <= 12 &&
      dLeft * dRight > 0
    ) {
      const totalDt = leftDt + rightDt;
      const frac = totalDt > 1e-6 ? leftDt / totalDt : 0.5;
      curr.bpm = prev.bpm + (next.bpm - prev.bpm) * frac;
    }
  }

  // 计算真实空间断流阈值：仅当距离有效且存在 > max(1.0 km, totalDistance * 0.08) 的大跨度零样本空白时才切分视觉段
  const allHaveDist = despiked.every((s) => s.distMeters !== null);
  const totalDistMeters = allHaveDist
    ? Math.max(0, despiked[despiked.length - 1].distMeters - despiked[0].distMeters)
    : 0;
  const spatialBlackoutMeters = Math.max(
    HR_DISPLAY_SPATIAL_BLACKOUT_MIN_METERS,
    totalDistMeters * HR_DISPLAY_SPATIAL_BLACKOUT_FRACTION
  );
  const enableSpatialSplit = allHaveDist && totalDistMeters > spatialBlackoutMeters;

  // 2. 按时间暂停（> 45s）仅切分去阶梯子块（防止跨红灯暂停造假斜坡），但将全部结果合并回单一连续有序数组
  const deStaircaseChunks = [];
  let chunk = [despiked[0]];
  for (let i = 1; i < despiked.length; i++) {
    const prev = despiked[i - 1];
    const curr = despiked[i];
    const hasTimes = prev.tSec !== null && curr.tSec !== null;
    const dt = hasTimes ? curr.tSec - prev.tSec : 1;
    const isSpatialBlackout = enableSpatialSplit && (curr.distMeters - prev.distMeters) > spatialBlackoutMeters;
    if (dt < 0 || dt > maxGapSeconds || isSpatialBlackout) {
      deStaircaseChunks.push(chunk);
      chunk = [curr];
    } else {
      chunk.push(curr);
    }
  }
  deStaircaseChunks.push(chunk);

  const continuousPoints = [];
  for (const seg of deStaircaseChunks) {
    if (seg.length < 2) {
      continuousPoints.push({ ...seg[0] });
      continue;
    }
    const runs = [];
    let runStart = 0;
    let runVal = seg[0].bpm;
    for (let i = 1; i < seg.length; i++) {
      if (Math.abs(seg[i].bpm - runVal) > 1e-9) {
        runs.push({ start: runStart, end: i - 1, bpm: runVal, length: i - runStart });
        runStart = i;
        runVal = seg[i].bpm;
      }
    }
    runs.push({ start: runStart, end: seg.length - 1, bpm: runVal, length: seg.length - runStart });

    if (runs.length < 2 || !runs.some((r) => r.length >= 2)) {
      for (const s of seg) continuousPoints.push({ ...s });
      continue;
    }

    const useTimeAxis = seg.every((s) => s.tSec !== null) &&
      (seg[seg.length - 1].tSec - seg[0].tSec) > 1e-6;
    const coordOf = (s) => (useTimeAxis ? s.tSec : s.xFrac);

    const anchors = runs.map((run, idx) => {
      let c;
      if (idx === 0) {
        c = coordOf(seg[run.start]);
      } else if (idx === runs.length - 1) {
        c = coordOf(seg[run.end]);
      } else {
        const isInteriorPeak = run.bpm > runs[idx - 1].bpm && run.bpm > runs[idx + 1].bpm;
        if (isInteriorPeak) {
          c = coordOf(seg[run.start + (run.length >> 1)]);
        } else {
          c = 0.5 * (coordOf(seg[run.start]) + coordOf(seg[run.end]));
        }
      }
      return { c, bpm: run.bpm };
    });

    let cursor = 0;
    for (let i = 0; i < seg.length; i++) {
      const c = coordOf(seg[i]);
      while (cursor + 1 < anchors.length && anchors[cursor + 1].c <= c) {
        cursor += 1;
      }
      let bpm;
      if (c <= anchors[0].c) {
        bpm = anchors[0].bpm;
      } else if (cursor + 1 >= anchors.length) {
        bpm = anchors[anchors.length - 1].bpm;
      } else {
        const left = anchors[cursor];
        const right = anchors[cursor + 1];
        const gap = right.c - left.c;
        const frac = gap > 1e-9 ? Math.min(1, Math.max(0, (c - left.c) / gap)) : 0.5;
        bpm = left.bpm + (right.bpm - left.bpm) * frac;
      }
      continuousPoints.push({ ...seg[i], bpm });
    }
  }

  // 仅按真实大跨度空间断流切分视觉段（常规城市骑行恒为 1 段）
  const spatialSegments = [];
  let currentSeg = [continuousPoints[0]];
  for (let i = 1; i < continuousPoints.length; i++) {
    const prev = continuousPoints[i - 1];
    const curr = continuousPoints[i];
    if (enableSpatialSplit && (curr.distMeters - prev.distMeters) > spatialBlackoutMeters) {
      spatialSegments.push(currentSeg);
      currentSeg = [curr];
    } else {
      currentSeg.push(curr);
    }
  }
  spatialSegments.push(currentSeg);

  let globalPeak = -Infinity;
  let totalValid = 0;
  for (const s of spatialSegments) {
    totalValid += s.length;
    for (const pt of s) {
      if (pt.bpm > globalPeak) globalPeak = pt.bpm;
    }
  }

  // 3. 统一全段等宽横轴（距离）分桶 Double 均值降采样 + 精确保留全局峰值桶
  const binnedSegments = spatialSegments.map((segment) => {
    // 合并同横轴重合点（消除红灯停顿同距离垂直断崖）
    const deduped = [];
    let i = 0;
    while (i < segment.length) {
      const start = i;
      const anchorX = segment[i].xFrac;
      const anchorDist = segment[i].distMeters;
      let end = i;
      while (
        end + 1 < segment.length &&
        (Math.abs(segment[end + 1].xFrac - anchorX) < 1e-5 ||
          (anchorDist !== null &&
            segment[end + 1].distMeters !== null &&
            (segment[end + 1].distMeters - anchorDist) < 0.5))
      ) {
        end += 1;
      }
      if (start === end) {
        deduped.push({ xFrac: segment[start].xFrac, bpm: segment[start].bpm });
      } else {
        let sumBpm = 0;
        let peakIdx = -1;
        for (let j = start; j <= end; j++) {
          sumBpm += segment[j].bpm;
          if (segment[j].bpm >= globalPeak - 1e-6) peakIdx = j;
        }
        if (peakIdx >= 0) {
          deduped.push({ xFrac: segment[peakIdx].xFrac, bpm: segment[peakIdx].bpm });
        } else {
          deduped.push({ xFrac: anchorX, bpm: sumBpm / (end - start + 1) });
        }
      }
      i = end + 1;
    }

    const segBudget = Math.max(4, Math.round((targetBins * segment.length) / Math.max(1, totalValid)));
    if (deduped.length <= segBudget || deduped.length < 3) {
      return deduped;
    }

    const first = deduped[0];
    const last = deduped[deduped.length - 1];
    const spanX = last.xFrac - first.xFrac;
    const interiorBins = Math.max(2, segBudget - 2);
    const out = [first];
    const lastIdx = deduped.length - 1;

    if (spanX > 1e-5) {
      const binW = spanX / interiorBins;
      let cursor = 1;
      for (let b = 0; b < interiorBins; b++) {
        const binEnd = first.xFrac + (b + 1) * binW;
        let sumX = 0;
        let sumBpm = 0;
        let cnt = 0;
        let peakIdx = cursor;
        let peakVal = -Infinity;
        while (cursor < lastIdx && deduped[cursor].xFrac <= binEnd) {
          const item = deduped[cursor];
          sumX += item.xFrac;
          sumBpm += item.bpm;
          if (item.bpm > peakVal) {
            peakVal = item.bpm;
            peakIdx = cursor;
          }
          cnt += 1;
          cursor += 1;
        }
        if (cnt === 0) continue;
        const usePeak = peakVal >= globalPeak - 1e-6;
        const targetX = usePeak ? deduped[peakIdx].xFrac : sumX / cnt;
        const prevX = out[out.length - 1].xFrac;
        const safeX = Math.max(targetX, prevX + 1e-6);
        if (safeX >= last.xFrac - 1e-6) continue;
        out.push({ xFrac: safeX, bpm: usePeak ? deduped[peakIdx].bpm : sumBpm / cnt });
      }
    } else {
      const interiorCount = deduped.length - 2;
      for (let b = 0; b < interiorBins; b++) {
        const lo = 1 + Math.floor((b * interiorCount) / interiorBins);
        const hi = Math.min(lastIdx, 1 + Math.floor(((b + 1) * interiorCount) / interiorBins));
        if (lo >= hi) continue;
        let sumX = 0;
        let sumBpm = 0;
        let peakIdx = lo;
        let peakVal = -Infinity;
        for (let idx = lo; idx < hi; idx++) {
          sumX += deduped[idx].xFrac;
          sumBpm += deduped[idx].bpm;
          if (deduped[idx].bpm > peakVal) {
            peakVal = deduped[idx].bpm;
            peakIdx = idx;
          }
        }
        const cnt = hi - lo;
        const usePeak = peakVal >= globalPeak - 1e-6;
        out.push({
          xFrac: usePeak ? deduped[peakIdx].xFrac : sumX / cnt,
          bpm: usePeak ? deduped[peakIdx].bpm : sumBpm / cnt,
        });
      }
    }

    if (last.xFrac > out[out.length - 1].xFrac + 1e-6 || out.length === 1) {
      out.push(last);
    }
    return out;
  });

  // 4. 1 轮轻度 Double 精度 3 点二项平滑 [0.25, 0.50, 0.25]（保护段首尾与全局峰值）
  return binnedSegments.map((segment) => {
    if (segment.length < 3 || smoothingPasses <= 0) return segment;
    let cur = segment.map((p) => ({ ...p }));
    for (let pass = 0; pass < smoothingPasses; pass++) {
      const nxt = cur.map((p) => ({ ...p }));
      for (let i = 1; i < cur.length - 1; i++) {
        if (Math.abs(cur[i].bpm - globalPeak) < 1e-6) continue;
        nxt[i].bpm = cur[i - 1].bpm * 0.25 + cur[i].bpm * 0.5 + cur[i + 1].bpm * 0.25;
      }
      cur = nxt;
    }
    return cur;
  });
}

function interpolateDisplaySegments(segments, xFrac, requireInBounds = false) {
  if (!Array.isArray(segments) || segments.length === 0 || !Number.isFinite(xFrac)) return null;
  let best = null;
  let bestDist = Infinity;
  for (const seg of segments) {
    if (!seg.length) continue;
    if (seg.length === 1) {
      const d = Math.abs(xFrac - seg[0].xFrac);
      if (!requireInBounds && d < bestDist) {
        bestDist = d;
        best = seg[0].bpm;
      }
      continue;
    }
    if (xFrac >= seg[0].xFrac && xFrac <= seg[seg.length - 1].xFrac) {
      let lo = 0;
      let hi = seg.length - 1;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (seg[mid].xFrac < xFrac) lo = mid + 1;
        else hi = mid;
      }
      if (lo === 0) return seg[0].bpm;
      const p0 = seg[lo - 1];
      const p1 = seg[lo];
      const span = p1.xFrac - p0.xFrac;
      const frac = span > 1e-9 ? Math.min(1, Math.max(0, (xFrac - p0.xFrac) / span)) : 0;
      return p0.bpm + (p1.bpm - p0.bpm) * frac;
    }
    if (requireInBounds) continue;
    const dStart = Math.abs(xFrac - seg[0].xFrac);
    if (dStart < bestDist) {
      bestDist = dStart;
      best = seg[0].bpm;
    }
    const dEnd = Math.abs(xFrac - seg[seg.length - 1].xFrac);
    if (dEnd < bestDist) {
      bestDist = dEnd;
      best = seg[seg.length - 1].bpm;
    }
  }
  return best;
}

/**
 * Fritsch-Carlson 单调三次 Hermite 曲线路径（与 iOS Swift Charts `.interpolationMethod(.monotone)` 同源）。
 */
function traceMonotoneCubicPath(ctx, pts, moveToFirst) {
  const m = pts.length;
  if (m === 0) return;
  if (moveToFirst) ctx.moveTo(pts[0].x, pts[0].y);
  else ctx.lineTo(pts[0].x, pts[0].y);
  if (m === 1) return;
  if (m === 2) {
    ctx.lineTo(pts[1].x, pts[1].y);
    return;
  }

  const dx = new Array(m - 1);
  const slope = new Array(m - 1);
  for (let i = 0; i < m - 1; i++) {
    dx[i] = pts[i + 1].x - pts[i].x;
    slope[i] = Math.abs(dx[i]) > 1e-6 ? (pts[i + 1].y - pts[i].y) / dx[i] : 0;
  }

  const tangents = new Array(m);
  tangents[0] = slope[0];
  tangents[m - 1] = slope[m - 2];
  for (let i = 1; i < m - 1; i++) {
    if (slope[i - 1] * slope[i] <= 0) {
      tangents[i] = 0;
    } else {
      const w1 = 2 * dx[i] + dx[i - 1];
      const w2 = dx[i] + 2 * dx[i - 1];
      tangents[i] = (w1 + w2) / (w1 / slope[i - 1] + w2 / slope[i]);
    }
  }

  for (let i = 0; i < m - 1; i++) {
    if (Math.abs(slope[i]) < 1e-9) {
      tangents[i] = 0;
      tangents[i + 1] = 0;
    } else {
      const a = tangents[i] / slope[i];
      const b = tangents[i + 1] / slope[i];
      const h = Math.hypot(a, b);
      if (h > 3) {
        const t = 3 / h;
        tangents[i] = t * a * slope[i];
        tangents[i + 1] = t * b * slope[i];
      }
    }
  }

  for (let i = 0; i < m - 1; i++) {
    const step = dx[i] / 3;
    const cp1x = pts[i].x + step;
    const cp1y = pts[i].y + tangents[i] * step;
    const cp2x = pts[i + 1].x - step;
    const cp2y = pts[i + 1].y - tangents[i + 1] * step;
    ctx.bezierCurveTo(cp1x, cp1y, cp2x, cp2y, pts[i + 1].x, pts[i + 1].y);
  }
}

export class TelemetryChartsPanel {
  constructor(options = {}) {
    this.onHoverIndex = options.onHoverIndex || (() => {});
    this.points = [];
    this.xFractions = [];
    this.useDistanceAxis = false;
    this.axisStartDistKm = 0;
    this.axisSpanDistKm = 0;
    this.hoverIndex = null;
    this._dataVersion = 0;
    this._pendingHover = null;
    this._hoverRafId = null;
    this._drawRafId = null;
    this.charts = CHART_CONFIGS.map((cfg) => ({
      cfg,
      cardEl: cfg.cardId ? document.getElementById(cfg.cardId) : null,
      canvas: document.getElementById(cfg.canvasId),
      metaEl: document.getElementById(cfg.metaId),
      offscreen: document.createElement("canvas"),
      offscreenKey: "",
      layoutW: 0,
      layoutH: 0,
      rectLeft: 0,
      values: [],
      displaySegments: null,
      hasData: false,
      minVal: 0,
      maxVal: 1,
      avgVal: 0,
      peakVal: 0,
    }));

    this._bindEvents();
    this._setupResizeObserver();
  }

  _isDarkMode() {
    return isDarkTheme();
  }

  _setupResizeObserver() {
    if (typeof ResizeObserver !== "undefined") {
      this._ro = new ResizeObserver(() => {
        if (this._drawRafId !== null) return;
        this._drawRafId = requestAnimationFrame(() => {
          this._drawRafId = null;
          this.drawAll();
        });
      });
      for (const ch of this.charts) {
        if (ch.canvas) this._ro.observe(ch.canvas);
      }
    }
  }

  _bindEvents() {
    const flushHover = () => {
      this._hoverRafId = null;
      const pending = this._pendingHover;
      this._pendingHover = null;
      if (!pending) return;
      if (pending.clear) {
        this.setHoverIndex(null, true);
        return;
      }
      if (!this.points.length) return;
      const ch = pending.ch;
      const rect = ch.canvas.getBoundingClientRect();
      ch.rectLeft = rect.left;
      ch.layoutW = rect.width;
      ch.layoutH = rect.height;
      const plotW = Math.max(1, rect.width - PAD_LEFT - PAD_RIGHT);
      const rel = Math.max(0, Math.min(1, (pending.clientX - rect.left - PAD_LEFT) / plotW));
      const idx = this._nearestIndexForFraction(rel);
      this.setHoverIndex(idx, true);
    };

    const schedulePointer = (ch, clientX) => {
      if (!this.points.length) return;
      this._pendingHover = { ch, clientX, clear: false };
      if (this._hoverRafId === null) {
        this._hoverRafId = requestAnimationFrame(flushHover);
      }
    };

    for (const ch of this.charts) {
      if (!ch.canvas) continue;
      ch.canvas.addEventListener("pointermove", (e) => schedulePointer(ch, e.clientX));
      ch.canvas.addEventListener("pointerdown", (e) => schedulePointer(ch, e.clientX));
      ch.canvas.addEventListener("pointerleave", () => {
        this._pendingHover = { clear: true };
        if (this._hoverRafId === null) {
          this._hoverRafId = requestAnimationFrame(flushHover);
        }
      });
    }
  }

  _computeXAxisMapping() {
    const n = this.points.length;
    this.xFractions = new Array(n);
    this.useDistanceAxis = false;
    this.axisStartDistKm = 0;
    this.axisSpanDistKm = 0;
    if (n === 0) return;
    if (n === 1) {
      this.xFractions[0] = 0;
      return;
    }

    // 1. Prefer honest distanceFromStart axis when all points have finite, monotonic distance spanning > 1m
    let distValid = true;
    let prevDist = -Infinity;
    const dists = new Array(n);
    for (let i = 0; i < n; i++) {
      const raw = this.points[i]?.distanceFromStart;
      const d = raw === null || raw === undefined ? NaN : Number(raw);
      if (!Number.isFinite(d) || d < prevDist - 1e-3) {
        distValid = false;
        break;
      }
      dists[i] = d;
      prevDist = d;
    }
    const distSpan = distValid ? dists[n - 1] - dists[0] : 0;
    if (distValid && distSpan > 1.0) {
      this.useDistanceAxis = true;
      this.axisStartDistKm = dists[0] / 1000;
      this.axisSpanDistKm = distSpan / 1000;
      for (let i = 0; i < n; i++) {
        this.xFractions[i] = Math.max(0, Math.min(1, (dists[i] - dists[0]) / distSpan));
      }
      return;
    }

    // 2. Fallback to monotonic elapsed timestamps when distance is unavailable
    let timeValid = true;
    let prevMs = -Infinity;
    const times = new Array(n);
    for (let i = 0; i < n; i++) {
      const ms = Date.parse(this.points[i]?.timestamp || "");
      if (!Number.isFinite(ms) || ms < prevMs) {
        timeValid = false;
        break;
      }
      times[i] = ms;
      prevMs = ms;
    }
    const timeSpan = timeValid ? times[n - 1] - times[0] : 0;
    if (timeValid && timeSpan > 0) {
      for (let i = 0; i < n; i++) {
        this.xFractions[i] = Math.max(0, Math.min(1, (times[i] - times[0]) / timeSpan));
      }
      return;
    }

    // 3. Last-resort uniform index mapping
    const denom = Math.max(1, n - 1);
    for (let i = 0; i < n; i++) {
      this.xFractions[i] = i / denom;
    }
  }

  _nearestIndexForFraction(rel) {
    const n = this.xFractions.length;
    if (n <= 1) return 0;
    if (rel <= this.xFractions[0]) return 0;
    if (rel >= this.xFractions[n - 1]) return n - 1;
    let lo = 0;
    let hi = n - 1;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      if (this.xFractions[mid] < rel) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo === 0) return 0;
    const dPrev = Math.abs(rel - this.xFractions[lo - 1]);
    const dCurr = Math.abs(this.xFractions[lo] - rel);
    return dPrev <= dCurr ? lo - 1 : lo;
  }

  setTrackPoints(points) {
    this.points = Array.isArray(points) ? points : [];
    this.hoverIndex = null;
    this._dataVersion += 1;
    this._computeXAxisMapping();

    for (const ch of this.charts) {
      const vals = this.points.map((pt) => ch.cfg.extract(pt));
      const valid = vals.filter((v) => v !== null && Number.isFinite(v));
      ch.values = vals;
      ch.displaySegments =
        ch.cfg.key === "hr" && valid.length >= 2
          ? buildSmoothHeartRateDisplaySeries(this.points, this.xFractions)
          : null;
      ch.hasData =
        valid.length >= 2 &&
        ((ch.cfg.key !== "power" && ch.cfg.key !== "cadence") || valid.some((v) => v > 0));
      ch.offscreenKey = "";

      if (ch.cardEl && ch.cfg.optional) {
        ch.cardEl.hidden = !ch.hasData;
      }

      if (ch.hasData) {
        const rawMin = Math.min(...valid);
        const rawMax = Math.max(...valid);
        const avgPool = ch.cfg.key === "cadence" ? valid.filter((v) => v > 0) : valid;
        ch.avgVal = avgPool.length > 0
          ? avgPool.reduce((a, b) => a + b, 0) / avgPool.length
          : 0;
        ch.peakVal = rawMax;

        if (ch.cfg.minFloor !== null) {
          ch.minVal = Math.min(ch.cfg.minFloor, rawMin);
        } else {
          const margin = Math.max(4, (rawMax - rawMin) * 0.14);
          ch.minVal = rawMin - margin;
        }
        ch.maxVal = rawMax <= ch.minVal ? ch.minVal + 10 : rawMax + (rawMax - ch.minVal) * 0.10;
      } else {
        ch.minVal = 0;
        ch.maxVal = 1;
        ch.avgVal = 0;
        ch.peakVal = 0;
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
    this.drawAll(true);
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
    if (
      this.hoverIndex !== null &&
      ch.values[this.hoverIndex] !== null &&
      ch.values[this.hoverIndex] !== undefined
    ) {
      const v = ch.values[this.hoverIndex];
      const pt = this.points[this.hoverIndex];
      const distKm = ((Number(pt?.distanceFromStart) || 0) / 1000).toFixed(2);
      ch.metaEl.textContent = `${v.toFixed(digits)} ${unit} · ${distKm} km`;
    } else {
      ch.metaEl.textContent = `均 ${ch.avgVal.toFixed(digits)} / 峰 ${ch.peakVal.toFixed(digits)} ${unit}`;
    }
  }

  drawAll(reuseLayout = false) {
    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const dark = this._isDarkMode();

    // 阶段 1：统一集中读取可见 Canvas 布局尺寸，杜绝读写交替触发布局重排风暴
    const visibleCharts = [];
    for (const ch of this.charts) {
      if (!ch.canvas || (ch.cardEl && ch.cardEl.hidden)) continue;
      if (!reuseLayout || ch.layoutW <= 0 || ch.layoutH <= 0) {
        const rect = ch.canvas.getBoundingClientRect();
        ch.layoutW = rect.width;
        ch.layoutH = rect.height;
        ch.rectLeft = rect.left;
      }
      if (ch.layoutW > 0 && ch.layoutH > 0) {
        visibleCharts.push(ch);
      }
    }

    // 阶段 2：统一绘制（静态底图命中离屏缓存，悬停仅重绘前景十字准星与读数气泡）
    for (const ch of visibleCharts) {
      this._drawChart(ch, ch.layoutW, ch.layoutH, dpr, dark);
    }
  }

  _drawRoundedRect(ctx, x, y, width, height, radius) {
    const r = Math.min(radius, width / 2, height / 2);
    ctx.beginPath();
    ctx.moveTo(x + r, y);
    ctx.arcTo(x + width, y, x + width, y + height, r);
    ctx.arcTo(x + width, y + height, x, y + height, r);
    ctx.arcTo(x, y + height, x, y, r);
    ctx.arcTo(x, y, x + width, y, r);
    ctx.closePath();
  }

  _renderStaticLayer(ch, w, h, pxW, pxH, dpr, dark) {
    const off = ch.offscreen;
    if (off.width !== pxW || off.height !== pxH) {
      off.width = pxW;
      off.height = pxH;
    }
    const ctx = off.getContext("2d");
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, h);

    const plotW = Math.max(10, w - PAD_LEFT - PAD_RIGHT);
    const plotH = Math.max(10, h - PAD_TOP - PAD_BOTTOM);
    const baseY = PAD_TOP + plotH;

    if (!ch.hasData) {
      ctx.fillStyle = dark ? "#8E8E93" : "#6E6E73";
      ctx.font = `500 12.5px ${CANVAS_FONT_STACK}`;
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText("本次骑行未记录该项数据", w / 2, h / 2);
      return;
    }

    const gridColor = dark ? "rgba(255, 255, 255, 0.08)" : "rgba(17, 17, 17, 0.065)";
    const labelColor = dark ? "#98989F" : "#6E6E73";
    const strokeColor = dark ? ch.cfg.strokeDark : ch.cfg.strokeLight;

    // 极淡水平参考线与 3 档 Y 轴刻度
    ctx.font = `500 11px ${CANVAS_FONT_STACK}`;
    ctx.textAlign = "right";
    ctx.textBaseline = "middle";
    for (let i = 0; i <= 2; i++) {
      const frac = i / 2;
      const y = Math.round(PAD_TOP + plotH * (1 - frac)) + 0.5;
      const val = ch.minVal + (ch.maxVal - ch.minVal) * frac;

      ctx.beginPath();
      ctx.moveTo(PAD_LEFT, y);
      ctx.lineTo(PAD_LEFT + plotW, y);
      ctx.strokeStyle = gridColor;
      ctx.lineWidth = 1;
      ctx.stroke();

      ctx.fillStyle = labelColor;
      ctx.fillText(Math.round(val).toString(), PAD_LEFT - 8, y);
    }

    const n = ch.values.length;
    const range = Math.max(1e-6, ch.maxVal - ch.minVal);
    const xOf = (idx) => PAD_LEFT + (this.xFractions[idx] ?? 0) * plotW;
    const yOf = (val) => PAD_TOP + plotH * (1 - Math.max(0, Math.min(1, (val - ch.minVal) / range)));

    // 柔和低饱和填充 + 锐利主曲线
    const fillGrad = ctx.createLinearGradient(0, PAD_TOP, 0, baseY);
    fillGrad.addColorStop(0, dark ? ch.cfg.fillTopDark : ch.cfg.fillTopLight);
    fillGrad.addColorStop(1, dark ? ch.cfg.fillBotDark : ch.cfg.fillBotLight);

    const drawRun = (startI, endI) => {
      if (startI === null || endI < startI) return;

      // 柔淡面积填充
      ctx.save();
      ctx.beginPath();
      ctx.moveTo(xOf(startI), baseY);
      for (let i = startI; i <= endI; i++) {
        ctx.lineTo(xOf(i), yOf(ch.values[i]));
      }
      ctx.lineTo(xOf(endI), baseY);
      ctx.closePath();
      ctx.fillStyle = fillGrad;
      ctx.fill();
      ctx.restore();

      // 清晰克制曲线描边
      ctx.save();
      ctx.beginPath();
      for (let i = startI; i <= endI; i++) {
        const px = xOf(i);
        const py = yOf(ch.values[i]);
        if (i === startI) ctx.moveTo(px, py);
        else ctx.lineTo(px, py);
      }
      ctx.strokeStyle = strokeColor;
      ctx.lineWidth = 2.0;
      ctx.lineJoin = "round";
      ctx.lineCap = "round";
      ctx.stroke();
      ctx.restore();
    };

    if (ch.cfg.key === "hr" && Array.isArray(ch.displaySegments) && ch.displaySegments.length > 0) {
      for (const seg of ch.displaySegments) {
        if (!seg.length) continue;
        const pts = seg.map((s) => ({
          x: PAD_LEFT + s.xFrac * plotW,
          y: yOf(s.bpm),
        }));
        if (pts.length === 1) {
          ctx.save();
          ctx.beginPath();
          ctx.arc(pts[0].x, pts[0].y, 3, 0, Math.PI * 2);
          ctx.fillStyle = strokeColor;
          ctx.fill();
          ctx.restore();
          continue;
        }

        // 柔淡面积填充（单调三次平滑曲线）
        ctx.save();
        ctx.beginPath();
        ctx.moveTo(pts[0].x, baseY);
        traceMonotoneCubicPath(ctx, pts, false);
        ctx.lineTo(pts[pts.length - 1].x, baseY);
        ctx.closePath();
        ctx.fillStyle = fillGrad;
        ctx.fill();
        ctx.restore();

        // 清晰克制平滑曲线描边
        ctx.save();
        ctx.beginPath();
        traceMonotoneCubicPath(ctx, pts, true);
        ctx.strokeStyle = strokeColor;
        ctx.lineWidth = 2.0;
        ctx.lineJoin = "round";
        ctx.lineCap = "round";
        ctx.stroke();
        ctx.restore();
      }
    } else {
      let runStart = null;
      for (let i = 0; i < n; i++) {
        if (ch.values[i] !== null) {
          if (runStart === null) runStart = i;
        } else if (runStart !== null) {
          drawRun(runStart, i - 1);
          runStart = null;
        }
      }
      if (runStart !== null) drawRun(runStart, n - 1);
    }

    // 底部距离刻度（仅在有效距离轴上标注真实距离刻度，确保与数据点 X 位置严格一致）
    ctx.fillStyle = labelColor;
    ctx.font = `500 11px ${CANVAS_FONT_STACK}`;
    ctx.textBaseline = "top";
    if (this.useDistanceAxis && this.axisSpanDistKm > 0.01) {
      const startKm = this.axisStartDistKm;
      const midKm = startKm + this.axisSpanDistKm / 2;
      const endKm = startKm + this.axisSpanDistKm;
      ctx.textAlign = "left";
      ctx.fillText(`${startKm < 0.05 ? "0" : startKm.toFixed(1)} km`, PAD_LEFT, baseY + 7);
      if (this.axisSpanDistKm > 0.2) {
        if (plotW > 220) {
          ctx.textAlign = "center";
          ctx.fillText(`${midKm.toFixed(1)} km`, PAD_LEFT + plotW / 2, baseY + 7);
        }
        ctx.textAlign = "right";
        ctx.fillText(`${endKm.toFixed(1)} km`, PAD_LEFT + plotW, baseY + 7);
      }
    } else {
      ctx.textAlign = "left";
      ctx.fillText("起点", PAD_LEFT, baseY + 7);
      ctx.textAlign = "right";
      ctx.fillText("终点", PAD_LEFT + plotW, baseY + 7);
    }
  }

  _drawChart(ch, w, h, dpr, dark) {
    const canvas = ch.canvas;
    if (!canvas) return;

    const pxW = Math.round(w * dpr);
    const pxH = Math.round(h * dpr);
    if (canvas.width !== pxW || canvas.height !== pxH) {
      canvas.width = pxW;
      canvas.height = pxH;
    }

    const bgKey = `${this._dataVersion}|${pxW}|${pxH}|${dpr}|${dark ? 1 : 0}`;
    if (ch.offscreenKey !== bgKey) {
      this._renderStaticLayer(ch, w, h, pxW, pxH, dpr, dark);
      ch.offscreenKey = bgKey;
    }

    const ctx = canvas.getContext("2d");
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, pxW, pxH);
    ctx.drawImage(ch.offscreen, 0, 0);

    if (!ch.hasData) return;

    const n = ch.values.length;
    if (this.hoverIndex === null || this.hoverIndex < 0 || this.hoverIndex >= n) return;

    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    const plotW = Math.max(10, w - PAD_LEFT - PAD_RIGHT);
    const plotH = Math.max(10, h - PAD_TOP - PAD_BOTTOM);
    const baseY = PAD_TOP + plotH;
    const range = Math.max(1e-6, ch.maxVal - ch.minVal);
    const hx = PAD_LEFT + (this.xFractions[this.hoverIndex] ?? 0) * plotW;
    const yOf = (val) => PAD_TOP + plotH * (1 - Math.max(0, Math.min(1, (val - ch.minVal) / range)));
    const strokeColor = dark ? ch.cfg.strokeDark : ch.cfg.strokeLight;

    // 悬停同步标尺线、圆点与锚定在顶栏净空区的读数气泡（绝不遮挡曲线峰值）
    ctx.save();
    ctx.beginPath();
    ctx.moveTo(Math.round(hx) + 0.5, PAD_TOP);
    ctx.lineTo(Math.round(hx) + 0.5, baseY);
    ctx.strokeStyle = dark ? "rgba(255, 255, 255, 0.35)" : "rgba(17, 17, 17, 0.28)";
    ctx.lineWidth = 1;
    ctx.stroke();

    const hv = ch.values[this.hoverIndex];
    const hoverXFrac = this.xFractions[this.hoverIndex] ?? 0;
    const hrInterpVal =
      ch.cfg.key === "hr" && Array.isArray(ch.displaySegments) && ch.displaySegments.length > 0
        ? interpolateDisplaySegments(ch.displaySegments, hoverXFrac, hv === null || hv === undefined)
        : null;
    const displayVal =
      ch.cfg.key === "hr" && hrInterpVal !== null
        ? hrInterpVal
        : hv;
    const labelVal = hv !== null && hv !== undefined ? hv : hrInterpVal;
    if (displayVal !== null && displayVal !== undefined && labelVal !== null && labelVal !== undefined) {
      const hy = yOf(displayVal);
      ctx.beginPath();
      ctx.arc(hx, hy, 4, 0, Math.PI * 2);
      ctx.fillStyle = dark ? "#1C1C1E" : "#FFFFFF";
      ctx.fill();
      ctx.lineWidth = 2;
      ctx.strokeStyle = strokeColor;
      ctx.stroke();

      const distKm = ((Number(this.points[this.hoverIndex]?.distanceFromStart) || 0) / 1000).toFixed(2);
      const formattedVal = ch.cfg.key === "hr" ? Math.round(labelVal).toString() : labelVal.toFixed(ch.cfg.digits);
      const bubbleText = this.useDistanceAxis
        ? `${formattedVal} ${ch.cfg.unit} · ${distKm} km`
        : `${formattedVal} ${ch.cfg.unit}`;
      ctx.font = `600 11px ${CANVAS_FONT_STACK}`;
      const textW = ctx.measureText(bubbleText).width;
      const boxW = textW + 16;
      const boxH = 22;
      let bx = hx - boxW / 2;
      const minX = PAD_LEFT + 2;
      const maxX = PAD_LEFT + plotW - boxW - 2;
      if (bx < minX) bx = minX;
      if (bx > maxX) bx = maxX;
      const by = 2;

      this._drawRoundedRect(ctx, bx, by, boxW, boxH, 7);
      ctx.fillStyle = dark ? "rgba(28, 28, 30, 0.96)" : "rgba(255, 255, 255, 0.96)";
      ctx.fill();
      ctx.strokeStyle = dark ? "rgba(255, 255, 255, 0.16)" : "rgba(17, 17, 17, 0.12)";
      ctx.lineWidth = 1;
      ctx.stroke();

      ctx.fillStyle = dark ? "#FFFFFF" : "#111111";
      ctx.textAlign = "center";
      ctx.textBaseline = "middle";
      ctx.fillText(bubbleText, bx + boxW / 2, by + boxH / 2 + 0.5);
    }
    ctx.restore();
  }
}
