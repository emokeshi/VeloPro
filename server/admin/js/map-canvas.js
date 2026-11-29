/**
 * VeloPro Web Admin — 内置中国大陆 GCJ-02 纠偏的纯原生 Canvas 交互地图
 * 支持缩放/拖动、高德公开中文路网瓦片（webrd01~04.is.autonavi.com）自动加载、
 * 瓦片不可用时优雅降级为干净坐标系底网格、路线裁剪双色预览与图表悬停游标联动。
 */

import { latLonToWorldPx, wgs84ToGcj02, worldPxToLatLon } from "./geo.js";

const TILE_SIZE = 256;
const MIN_ZOOM = 4;
const MAX_ZOOM = 18;
const MAX_TILE_CACHE = 260;

export class RouteMapCanvas {
  constructor(canvas, options = {}) {
    this.canvas = canvas;
    this.ctx = canvas.getContext("2d");
    this.onTileStatus = options.onTileStatus || (() => {});

    this.rawPoints = [];
    this.gcjPoints = [];
    this.centerLat = 31.2304;
    this.centerLon = 121.4737;
    this.zoom = 13;
    this.showRoadTiles = true;

    this.hoverIndex = null;
    this.cropRange = null; // { startIdx, endIdx } over rawPoints indices

    this.tileCache = new Map();
    this.loadedTileCount = 0;
    this.failedTileCount = 0;

    this.isDragging = false;
    this.dragStartX = 0;
    this.dragStartY = 0;
    this.dragStartWorldX = 0;
    this.dragStartWorldY = 0;
    this.activePointers = new Map();
    this.lastPinchDist = null;
    this.rafPending = false;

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
      this._ro = new ResizeObserver(() => this.scheduleDraw());
      this._ro.observe(this.canvas);
    }
    window.addEventListener("resize", () => this.scheduleDraw());
  }

  _bindEvents() {
    const c = this.canvas;

    c.addEventListener(
      "wheel",
      (e) => {
        e.preventDefault();
        const rect = c.getBoundingClientRect();
        const sx = e.clientX - rect.left;
        const sy = e.clientY - rect.top;
        const delta = e.deltaY < 0 ? 0.55 : -0.55;
        this.zoomAtScreenPoint(this.zoom + delta, sx, sy);
      },
      { passive: false }
    );

    c.addEventListener("pointerdown", (e) => {
      c.setPointerCapture(e.pointerId);
      this.activePointers.set(e.pointerId, { x: e.clientX, y: e.clientY });
      if (this.activePointers.size === 1) {
        this.isDragging = true;
        this.dragStartX = e.clientX;
        this.dragStartY = e.clientY;
        const world = latLonToWorldPx(this.centerLat, this.centerLon, this.zoom);
        this.dragStartWorldX = world.x;
        this.dragStartWorldY = world.y;
      } else if (this.activePointers.size === 2) {
        this.isDragging = false;
        this.lastPinchDist = this._pinchDistance();
      }
    });

    c.addEventListener("pointermove", (e) => {
      if (!this.activePointers.has(e.pointerId)) return;
      this.activePointers.set(e.pointerId, { x: e.clientX, y: e.clientY });

      if (this.activePointers.size === 2) {
        const dist = this._pinchDistance();
        if (this.lastPinchDist && dist > 0) {
          const factor = dist / this.lastPinchDist;
          if (Math.abs(factor - 1) > 0.01) {
            const rect = c.getBoundingClientRect();
            const pts = [...this.activePointers.values()];
            const mx = (pts[0].x + pts[1].x) / 2 - rect.left;
            const my = (pts[0].y + pts[1].y) / 2 - rect.top;
            this.zoomAtScreenPoint(this.zoom + Math.log2(factor), mx, my);
            this.lastPinchDist = dist;
          }
        }
        return;
      }

      if (!this.isDragging) return;
      const dx = e.clientX - this.dragStartX;
      const dy = e.clientY - this.dragStartY;
      const nextLatLon = worldPxToLatLon(
        this.dragStartWorldX - dx,
        this.dragStartWorldY - dy,
        this.zoom
      );
      this.centerLat = Math.max(-84, Math.min(84, nextLatLon.lat));
      this.centerLon = nextLatLon.lon;
      this.scheduleDraw();
    });

    const releasePointer = (e) => {
      this.activePointers.delete(e.pointerId);
      if (this.activePointers.size < 2) this.lastPinchDist = null;
      if (this.activePointers.size === 0) this.isDragging = false;
    };

    c.addEventListener("pointerup", releasePointer);
    c.addEventListener("pointercancel", releasePointer);
  }

  _pinchDistance() {
    const pts = [...this.activePointers.values()];
    if (pts.length < 2) return 0;
    return Math.hypot(pts[0].x - pts[1].x, pts[0].y - pts[1].y);
  }

  setTrackPoints(points) {
    this.rawPoints = Array.isArray(points) ? points : [];
    this.gcjPoints = this.rawPoints.map((pt) => {
      const lat = Number(pt.latitude);
      const lon = Number(pt.longitude);
      if (!Number.isFinite(lat) || !Number.isFinite(lon)) return null;
      return wgs84ToGcj02(lat, lon);
    });
    this.hoverIndex = null;
    this.cropRange = null;
    this.fitToTrack();
  }

  setRoadTilesMode(enabled) {
    this.showRoadTiles = Boolean(enabled);
    this._emitTileStatus();
    this.scheduleDraw();
  }

  setHoverIndex(idx) {
    const next = idx === null || idx === undefined ? null : idx;
    if (this.hoverIndex === next) return;
    this.hoverIndex = next;
    this.scheduleDraw();
  }

  setCropRange(range) {
    this.cropRange = range;
    this.scheduleDraw();
  }

  zoomBy(delta) {
    const rect = this.canvas.getBoundingClientRect();
    this.zoomAtScreenPoint(this.zoom + delta, rect.width / 2, rect.height / 2);
  }

  zoomAtScreenPoint(nextZoom, sx, sy) {
    const clamped = Math.max(MIN_ZOOM, Math.min(MAX_ZOOM, nextZoom));
    if (Math.abs(clamped - this.zoom) < 0.001) return;

    const rect = this.canvas.getBoundingClientRect();
    const cx = rect.width / 2;
    const cy = rect.height / 2;
    const oldCenterWorld = latLonToWorldPx(this.centerLat, this.centerLon, this.zoom);
    const targetWorldOld = {
      x: oldCenterWorld.x + (sx - cx),
      y: oldCenterWorld.y + (sy - cy),
    };
    const targetLatLon = worldPxToLatLon(targetWorldOld.x, targetWorldOld.y, this.zoom);

    this.zoom = clamped;
    const targetWorldNew = latLonToWorldPx(targetLatLon.lat, targetLatLon.lon, this.zoom);
    const newCenterWorld = {
      x: targetWorldNew.x - (sx - cx),
      y: targetWorldNew.y - (sy - cy),
    };
    const newCenterLatLon = worldPxToLatLon(newCenterWorld.x, newCenterWorld.y, this.zoom);
    this.centerLat = Math.max(-84, Math.min(84, newCenterLatLon.lat));
    this.centerLon = newCenterLatLon.lon;
    this.scheduleDraw();
  }

  fitToTrack() {
    const valid = this.gcjPoints.filter(Boolean);
    if (valid.length === 0) {
      this.scheduleDraw();
      return;
    }

    let minLat = Infinity;
    let maxLat = -Infinity;
    let minLon = Infinity;
    let maxLon = -Infinity;
    for (const p of valid) {
      if (p.lat < minLat) minLat = p.lat;
      if (p.lat > maxLat) maxLat = p.lat;
      if (p.lon < minLon) minLon = p.lon;
      if (p.lon > maxLon) maxLon = p.lon;
    }

    this.centerLat = (minLat + maxLat) / 2;
    this.centerLon = (minLon + maxLon) / 2;

    const rect = this.canvas.getBoundingClientRect();
    const w = Math.max(240, rect.width - 72);
    const h = Math.max(180, rect.height - 72);

    let bestZoom = 15;
    for (let z = MAX_ZOOM; z >= MIN_ZOOM; z -= 0.25) {
      const p1 = latLonToWorldPx(maxLat, minLon, z);
      const p2 = latLonToWorldPx(minLat, maxLon, z);
      const spanX = Math.abs(p2.x - p1.x);
      const spanY = Math.abs(p2.y - p1.y);
      if (spanX <= w && spanY <= h) {
        bestZoom = z;
        break;
      }
    }
    this.zoom = Math.max(MIN_ZOOM, Math.min(16.5, bestZoom));
    this.scheduleDraw();
  }

  _emitTileStatus() {
    if (!this.showRoadTiles) {
      this.onTileStatus("纯轨迹素净模式");
      return;
    }
    if (this.loadedTileCount > 0) {
      this.onTileStatus("GCJ-02 路网底图");
    } else if (this.failedTileCount > 0) {
      this.onTileStatus("路网离线 · 坐标网格");
    } else {
      this.onTileStatus("加载路网瓦片中");
    }
  }

  _getTile(z, x, y) {
    const key = `${z}/${x}/${y}`;
    const existing = this.tileCache.get(key);
    if (existing) return existing;

    if (this.tileCache.size >= MAX_TILE_CACHE) {
      const firstKey = this.tileCache.keys().next().value;
      if (firstKey) this.tileCache.delete(firstKey);
    }

    const sub = ((Math.abs(x + y) % 4) + 1);
    const url = `https://webrd0${sub}.is.autonavi.com/appmaptile?lang=zh_cn&size=1&scale=1&style=8&x=${x}&y=${y}&z=${z}`;
    const entry = { status: "loading", img: null };
    this.tileCache.set(key, entry);

    const img = new Image();
    img.decoding = "async";
    img.referrerPolicy = "no-referrer";
    img.onload = () => {
      entry.status = "loaded";
      entry.img = img;
      this.loadedTileCount += 1;
      this._emitTileStatus();
      this.scheduleDraw();
    };
    img.onerror = () => {
      entry.status = "error";
      this.failedTileCount += 1;
      this._emitTileStatus();
      this.scheduleDraw();
    };
    img.src = url;
    return entry;
  }

  scheduleDraw() {
    if (this.rafPending) return;
    this.rafPending = true;
    requestAnimationFrame(() => {
      this.rafPending = false;
      this.draw();
    });
  }

  draw() {
    const rect = this.canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return;

    const dpr = Math.min(window.devicePixelRatio || 1, 2);
    const pxW = Math.round(rect.width * dpr);
    const pxH = Math.round(rect.height * dpr);
    if (this.canvas.width !== pxW || this.canvas.height !== pxH) {
      this.canvas.width = pxW;
      this.canvas.height = pxH;
    }

    const ctx = this.ctx;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);

    const w = rect.width;
    const h = rect.height;
    const dark = this._isDarkMode();

    // 底色
    ctx.fillStyle = dark ? "#111115" : "#ECEAE2";
    ctx.fillRect(0, 0, w, h);

    // 坐标系底网格（纯轨迹模式或瓦片尚未加载完成时可见）
    this._drawCoordinateGrid(ctx, w, h, dark);

    // 高德路网瓦片层
    if (this.showRoadTiles) {
      this._drawRoadTiles(ctx, w, h, dark);
    }

    if (this.gcjPoints.length === 0) {
      ctx.fillStyle = dark ? "#94949B" : "#6B6A66";
      ctx.font = "500 13px -apple-system, BlinkMacSystemFont, PingFang SC, sans-serif";
      ctx.textAlign = "center";
      ctx.fillText("暂无可绘制的 GPS 轨迹点", w / 2, h / 2);
      return;
    }

    const centerWorld = latLonToWorldPx(this.centerLat, this.centerLon, this.zoom);
    const toScreen = (p) => {
      const wp = latLonToWorldPx(p.lat, p.lon, this.zoom);
      return { x: wp.x - centerWorld.x + w / 2, y: wp.y - centerWorld.y + h / 2 };
    };

    const screenPts = this.gcjPoints.map((p) => (p ? toScreen(p) : null));

    if (this.cropRange) {
      const { startIdx, endIdx } = this.cropRange;
      // 裁掉段（灰线）
      this._strokeSegment(ctx, screenPts, 0, startIdx, dark ? "rgba(180,180,190,0.38)" : "rgba(110,110,106,0.45)", 3, [5, 5], false);
      this._strokeSegment(ctx, screenPts, endIdx, screenPts.length - 1, dark ? "rgba(180,180,190,0.38)" : "rgba(110,110,106,0.45)", 3, [5, 5], false);
      // 保留段（骑行橙实线 + 轻白边）
      this._strokeSegment(ctx, screenPts, startIdx, endIdx, "#FC4C02", 4.2, [], true, dark);

      const startPt = screenPts[startIdx];
      const endPt = screenPts[endIdx];
      if (startPt) this._drawStartMarker(ctx, startPt.x, startPt.y);
      if (endPt) this._drawFinishMarker(ctx, endPt.x, endPt.y);
    } else {
      // 标准模式：骑行橙渐变轨迹 + 柔和描边
      this._strokeGradientRoute(ctx, screenPts, dark);
      const firstPt = screenPts.find(Boolean);
      const lastPt = [...screenPts].reverse().find(Boolean);
      if (firstPt) this._drawStartMarker(ctx, firstPt.x, firstPt.y);
      if (lastPt) this._drawFinishMarker(ctx, lastPt.x, lastPt.y);
    }

    // 悬停联动高亮游标
    if (this.hoverIndex !== null && screenPts[this.hoverIndex]) {
      const hp = screenPts[this.hoverIndex];
      ctx.save();
      ctx.beginPath();
      ctx.arc(hp.x, hp.y, 10, 0, Math.PI * 2);
      ctx.fillStyle = "rgba(252, 76, 2, 0.24)";
      ctx.fill();
      ctx.beginPath();
      ctx.arc(hp.x, hp.y, 5.5, 0, Math.PI * 2);
      ctx.fillStyle = "#FC4C02";
      ctx.fill();
      ctx.lineWidth = 2;
      ctx.strokeStyle = "#FFFFFF";
      ctx.stroke();
      ctx.restore();
    }
  }

  _drawCoordinateGrid(ctx, w, h, dark) {
    ctx.save();
    ctx.strokeStyle = dark ? "rgba(255,255,255,0.055)" : "rgba(17,17,17,0.055)";
    ctx.lineWidth = 1;
    const step = 48;
    for (let x = step / 2; x < w; x += step) {
      ctx.beginPath();
      ctx.moveTo(x, 0);
      ctx.lineTo(x, h);
      ctx.stroke();
    }
    for (let y = step / 2; y < h; y += step) {
      ctx.beginPath();
      ctx.moveTo(0, y);
      ctx.lineTo(w, y);
      ctx.stroke();
    }
    ctx.restore();
  }

  _drawRoadTiles(ctx, w, h, dark) {
    const tileZoom = Math.max(MIN_ZOOM, Math.min(MAX_ZOOM, Math.round(this.zoom)));
    const scale = Math.pow(2, this.zoom - tileZoom);
    const tileDrawSize = TILE_SIZE * scale;
    const centerWorldAtTileZ = latLonToWorldPx(this.centerLat, this.centerLon, tileZoom);

    const halfW = w / 2 / scale;
    const halfH = h / 2 / scale;
    const minTileX = Math.floor((centerWorldAtTileZ.x - halfW) / TILE_SIZE);
    const maxTileX = Math.floor((centerWorldAtTileZ.x + halfW) / TILE_SIZE);
    const minTileY = Math.floor((centerWorldAtTileZ.y - halfH) / TILE_SIZE);
    const maxTileY = Math.floor((centerWorldAtTileZ.y + halfH) / TILE_SIZE);
    const maxIndex = Math.pow(2, tileZoom) - 1;

    ctx.save();
    if (dark) {
      // 深色模式下对浅色路网做克制反相柔化，避免刺眼白块
      ctx.filter = "invert(0.90) hue-rotate(180deg) saturate(0.45) brightness(0.86) contrast(0.95)";
    } else {
      ctx.filter = "saturate(0.85) contrast(0.96)";
    }

    for (let ty = minTileY; ty <= maxTileY; ty++) {
      if (ty < 0 || ty > maxIndex) continue;
      for (let tx = minTileX; tx <= maxTileX; tx++) {
        const wrappedX = ((tx % (maxIndex + 1)) + (maxIndex + 1)) % (maxIndex + 1);
        const entry = this._getTile(tileZoom, wrappedX, ty);
        if (entry.status === "loaded" && entry.img) {
          const dx = (tx * TILE_SIZE - centerWorldAtTileZ.x) * scale + w / 2;
          const dy = (ty * TILE_SIZE - centerWorldAtTileZ.y) * scale + h / 2;
          ctx.drawImage(entry.img, dx, dy, tileDrawSize + 0.6, tileDrawSize + 0.6);
        }
      }
    }
    ctx.restore();
  }

  _strokeGradientRoute(ctx, screenPts, dark) {
    const valid = screenPts.filter(Boolean);
    if (valid.length < 2) return;

    // 底层柔和描边增强路网对比度
    ctx.save();
    ctx.lineCap = "round";
    ctx.lineJoin = "round";
    ctx.beginPath();
    let started = false;
    for (const p of screenPts) {
      if (!p) continue;
      if (!started) {
        ctx.moveTo(p.x, p.y);
        started = true;
      } else {
        ctx.lineTo(p.x, p.y);
      }
    }
    ctx.strokeStyle = dark ? "rgba(11, 11, 13, 0.78)" : "rgba(255, 255, 255, 0.85)";
    ctx.lineWidth = 6.8;
    ctx.stroke();

    const first = valid[0];
    const last = valid[valid.length - 1];
    const grad = ctx.createLinearGradient(first.x, first.y, last.x, last.y);
    grad.addColorStop(0, "#FF7A33");
    grad.addColorStop(0.5, "#FC4C02");
    grad.addColorStop(1, "#D93B00");

    ctx.strokeStyle = grad;
    ctx.lineWidth = 3.8;
    ctx.stroke();
    ctx.restore();
  }

  _strokeSegment(ctx, screenPts, startIdx, endIdx, color, width, dash = [], withHalo = false, dark = false) {
    if (endIdx <= startIdx) return;
    ctx.save();
    ctx.lineCap = "round";
    ctx.lineJoin = "round";
    ctx.beginPath();
    let started = false;
    for (let i = Math.max(0, startIdx); i <= Math.min(screenPts.length - 1, endIdx); i++) {
      const p = screenPts[i];
      if (!p) continue;
      if (!started) {
        ctx.moveTo(p.x, p.y);
        started = true;
      } else {
        ctx.lineTo(p.x, p.y);
      }
    }
    if (!started) {
      ctx.restore();
      return;
    }
    if (withHalo) {
      ctx.strokeStyle = dark ? "rgba(11,11,13,0.8)" : "rgba(255,255,255,0.9)";
      ctx.lineWidth = width + 3;
      ctx.stroke();
    }
    if (dash.length) ctx.setLineDash(dash);
    ctx.strokeStyle = color;
    ctx.lineWidth = width;
    ctx.stroke();
    ctx.restore();
  }

  _drawStartMarker(ctx, x, y) {
    ctx.save();
    ctx.beginPath();
    ctx.arc(x, y, 6.5, 0, Math.PI * 2);
    ctx.fillStyle = "#249E4D";
    ctx.fill();
    ctx.lineWidth = 2.2;
    ctx.strokeStyle = "#FFFFFF";
    ctx.stroke();
    ctx.restore();
  }

  _drawFinishMarker(ctx, x, y) {
    // 简洁棋盘格终点标
    const size = 12;
    const half = size / 2;
    ctx.save();
    ctx.fillStyle = "#FFFFFF";
    ctx.fillRect(x - half - 1.5, y - half - 1.5, size + 3, size + 3);
    const cell = size / 3;
    for (let r = 0; r < 3; r++) {
      for (let c = 0; c < 3; c++) {
        ctx.fillStyle = (r + c) % 2 === 0 ? "#111111" : "#FFFFFF";
        ctx.fillRect(x - half + c * cell, y - half + r * cell, cell, cell);
      }
    }
    ctx.strokeStyle = "#111111";
    ctx.lineWidth = 1;
    ctx.strokeRect(x - half, y - half, size, size);
    ctx.restore();
  }
}
