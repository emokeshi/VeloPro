/**
 * VeloPro Web Admin — 内置中国大陆 GCJ-02 纠偏的纯原生 Canvas 交互地图
 * 支持缩放/拖动、高德公开中文路网瓦片（webrd01~04.is.autonavi.com）自动加载、
 * 瓦片不可用时优雅降级为干净坐标系底网格、路线裁剪双色预览与图表悬停游标联动。
 */

import { latLonToWorldPx, wgs84ToGcj02, worldPxToLatLon } from "./geo.js";
import { isDarkTheme } from "./utils.js";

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
    this.mercator0Points = [];
    this._hasValidGps = false;
    this._trackVersion = 0;
    this._tileVersion = 0;
    this.centerLat = 31.2304;
    this.centerLon = 121.4737;
    this.zoom = 13;
    this.showRoadTiles = true;

    this.hoverIndex = null;
    this.cropRange = null; // { startIdx, endIdx } over rawPoints indices

    this.tileCache = new Map();
    this.loadedTileCount = 0;
    this.failedTileCount = 0;

    // 离屏缓存：baseCanvas 缓存底色/网格/带滤镜瓦片，sceneCanvas 额外缓存静态路线供悬停 O(1) 复用
    this.baseCanvas = document.createElement("canvas");
    this.baseCtx = this.baseCanvas.getContext("2d");
    this._baseCacheKey = "";
    this.sceneCanvas = document.createElement("canvas");
    this.sceneCtx = this.sceneCanvas.getContext("2d");
    this._sceneCacheKey = "";
    this._lastViewport = null;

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
    return isDarkTheme();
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
    this.gcjPoints = new Array(this.rawPoints.length);
    this.mercator0Points = new Array(this.rawPoints.length);
    let hasValid = false;
    for (let i = 0; i < this.rawPoints.length; i++) {
      const pt = this.rawPoints[i];
      const lat = Number(pt.latitude);
      const lon = Number(pt.longitude);
      if (!Number.isFinite(lat) || !Number.isFinite(lon)) {
        this.gcjPoints[i] = null;
        this.mercator0Points[i] = null;
      } else {
        const gcj = wgs84ToGcj02(lat, lon);
        this.gcjPoints[i] = gcj;
        this.mercator0Points[i] = latLonToWorldPx(gcj.lat, gcj.lon, 0);
        hasValid = true;
      }
    }
    this._hasValidGps = hasValid;
    this._trackVersion += 1;
    this._baseCacheKey = "";
    this._sceneCacheKey = "";
    this.hoverIndex = null;
    this.cropRange = null;
    this._emitTileStatus();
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
    let minLat = Infinity;
    let maxLat = -Infinity;
    let minLon = Infinity;
    let maxLon = -Infinity;
    let minX0 = Infinity;
    let maxX0 = -Infinity;
    let minY0 = Infinity;
    let maxY0 = -Infinity;
    let validCount = 0;

    for (let i = 0; i < this.gcjPoints.length; i++) {
      const p = this.gcjPoints[i];
      const m0 = this.mercator0Points[i];
      if (!p || !m0) continue;
      validCount += 1;
      if (p.lat < minLat) minLat = p.lat;
      if (p.lat > maxLat) maxLat = p.lat;
      if (p.lon < minLon) minLon = p.lon;
      if (p.lon > maxLon) maxLon = p.lon;
      if (m0.x < minX0) minX0 = m0.x;
      if (m0.x > maxX0) maxX0 = m0.x;
      if (m0.y < minY0) minY0 = m0.y;
      if (m0.y > maxY0) maxY0 = m0.y;
    }

    if (validCount === 0) {
      this.scheduleDraw();
      return;
    }

    this.centerLat = (minLat + maxLat) / 2;
    this.centerLon = (minLon + maxLon) / 2;

    const rect = this.canvas.getBoundingClientRect();
    const w = Math.max(240, rect.width - 72);
    const h = Math.max(180, rect.height - 72);

    const spanX0 = Math.max(1e-9, maxX0 - minX0);
    const spanY0 = Math.max(1e-9, maxY0 - minY0);
    let bestZoom = MIN_ZOOM;
    for (let z = MAX_ZOOM; z >= MIN_ZOOM; z -= 0.25) {
      const scale = Math.pow(2, z);
      if (spanX0 * scale <= w && spanY0 * scale <= h) {
        bestZoom = z;
        break;
      }
    }
    this.zoom = Math.max(MIN_ZOOM, Math.min(16.5, bestZoom));
    this.scheduleDraw();
  }

  _emitTileStatus() {
    if (!this._hasValidGps) {
      this.onTileStatus("无 GPS 轨迹");
      return;
    }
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
      this._tileVersion += 1;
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

    const w = rect.width;
    const h = rect.height;
    const dark = this._isDarkMode();
    const zoomScale = Math.pow(2, this.zoom);
    const centerWorld = latLonToWorldPx(this.centerLat, this.centerLon, this.zoom);
    const halfW = w / 2;
    const halfH = h / 2;

    // 1. 离屏底图层（底色 + 坐标网格 + 仅在存在有效 GPS 轨迹时绘制路网瓦片，空轨迹彻底清空旧底图）
    const shouldDrawTiles = this.showRoadTiles && this._hasValidGps;
    const baseKey = `${pxW}|${pxH}|${dpr}|${dark ? 1 : 0}|${shouldDrawTiles ? 1 : 0}|${this._hasValidGps ? 1 : 0}|${this.centerLat.toFixed(6)}|${this.centerLon.toFixed(6)}|${this.zoom.toFixed(4)}|${this._tileVersion}`;
    if (this._baseCacheKey !== baseKey) {
      if (this.baseCanvas.width !== pxW || this.baseCanvas.height !== pxH) {
        this.baseCanvas.width = pxW;
        this.baseCanvas.height = pxH;
      }
      const bCtx = this.baseCtx;
      bCtx.setTransform(dpr, 0, 0, dpr, 0, 0);
      bCtx.fillStyle = dark ? "#000000" : "#F2F2F7";
      bCtx.fillRect(0, 0, w, h);
      this._drawCoordinateGrid(bCtx, w, h, dark);
      if (shouldDrawTiles) {
        this._drawRoadTiles(bCtx, w, h, dark);
      }
      this._baseCacheKey = baseKey;
    }

    // 2. 离屏静态场景层（底图 + 路线 + 起终点标），悬停仅变更 hoverIndex 时直接复用
    const cropKey = this.cropRange ? `${this.cropRange.startIdx}:${this.cropRange.endIdx}` : "";
    const sceneKey = `${baseKey}|${this._trackVersion}|${cropKey}`;
    if (this._sceneCacheKey !== sceneKey) {
      if (this.sceneCanvas.width !== pxW || this.sceneCanvas.height !== pxH) {
        this.sceneCanvas.width = pxW;
        this.sceneCanvas.height = pxH;
      }
      const sCtx = this.sceneCtx;
      sCtx.setTransform(1, 0, 0, 1, 0, 0);
      sCtx.clearRect(0, 0, pxW, pxH);
      sCtx.drawImage(this.baseCanvas, 0, 0);
      sCtx.setTransform(dpr, 0, 0, dpr, 0, 0);

      if (!this._hasValidGps) {
        sCtx.fillStyle = dark ? "#98989F" : "#6E6E73";
        sCtx.font = '500 13px "Figtree", -apple-system, BlinkMacSystemFont, "PingFang SC", sans-serif';
        sCtx.textAlign = "center";
        sCtx.textBaseline = "middle";
        sCtx.fillText("暂无可绘制的 GPS 轨迹点", halfW, halfH);
      } else {
        const screenPts = new Array(this.mercator0Points.length);
        const offsetX = halfW - centerWorld.x;
        const offsetY = halfH - centerWorld.y;
        let firstPt = null;
        let lastPt = null;
        for (let i = 0; i < this.mercator0Points.length; i++) {
          const m0 = this.mercator0Points[i];
          if (!m0) {
            screenPts[i] = null;
            continue;
          }
          const sp = { x: m0.x * zoomScale + offsetX, y: m0.y * zoomScale + offsetY };
          screenPts[i] = sp;
          if (!firstPt) firstPt = sp;
          lastPt = sp;
        }

        const routeBlue = dark ? "#0A84FF" : "#007AFF";
        if (this.cropRange) {
          const { startIdx, endIdx } = this.cropRange;
          this._strokeSegment(sCtx, screenPts, 0, startIdx, dark ? "rgba(180,180,190,0.38)" : "rgba(110,110,115,0.42)", 3, [5, 5], false);
          this._strokeSegment(sCtx, screenPts, endIdx, screenPts.length - 1, dark ? "rgba(180,180,190,0.38)" : "rgba(110,110,115,0.42)", 3, [5, 5], false);
          this._strokeSegment(sCtx, screenPts, startIdx, endIdx, routeBlue, 4.2, [], true, dark);

          const startPt = screenPts[startIdx];
          const endPt = screenPts[endIdx];
          if (startPt) this._drawStartMarker(sCtx, startPt.x, startPt.y, dark);
          if (endPt) this._drawFinishMarker(sCtx, endPt.x, endPt.y);
        } else {
          this._strokeGradientRoute(sCtx, screenPts, dark, firstPt, lastPt);
          if (firstPt) this._drawStartMarker(sCtx, firstPt.x, firstPt.y, dark);
          if (lastPt) this._drawFinishMarker(sCtx, lastPt.x, lastPt.y);
        }
      }
      this._sceneCacheKey = sceneKey;
    }

    // 3. 合成到主 Canvas + 绘制轻量悬停游标（零三角函数、零瓦片滤镜）
    const ctx = this.ctx;
    ctx.setTransform(1, 0, 0, 1, 0, 0);
    ctx.clearRect(0, 0, pxW, pxH);
    ctx.drawImage(this.sceneCanvas, 0, 0);

    if (this.hoverIndex !== null && this.mercator0Points[this.hoverIndex]) {
      const m0 = this.mercator0Points[this.hoverIndex];
      const hx = m0.x * zoomScale - centerWorld.x + halfW;
      const hy = m0.y * zoomScale - centerWorld.y + halfH;
      const routeBlue = dark ? "#0A84FF" : "#007AFF";
      ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
      ctx.save();
      ctx.beginPath();
      ctx.arc(hx, hy, 10, 0, Math.PI * 2);
      ctx.fillStyle = dark ? "rgba(10, 132, 255, 0.26)" : "rgba(0, 122, 255, 0.22)";
      ctx.fill();
      ctx.beginPath();
      ctx.arc(hx, hy, 5.5, 0, Math.PI * 2);
      ctx.fillStyle = routeBlue;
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

  _strokeGradientRoute(ctx, screenPts, dark, firstPt = null, lastPt = null) {
    const first = firstPt || screenPts.find(Boolean);
    const last = lastPt || [...screenPts].reverse().find(Boolean);
    if (!first || !last || first === last) return;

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
    ctx.strokeStyle = dark ? "rgba(0, 0, 0, 0.80)" : "rgba(255, 255, 255, 0.90)";
    ctx.lineWidth = 6.8;
    ctx.stroke();

    ctx.strokeStyle = dark ? "#0A84FF" : "#007AFF";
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

  _drawStartMarker(ctx, x, y, dark = false) {
    ctx.save();
    ctx.beginPath();
    ctx.arc(x, y, 6.5, 0, Math.PI * 2);
    ctx.fillStyle = dark ? "#30D158" : "#18A957";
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
