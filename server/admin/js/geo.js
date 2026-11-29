/**
 * 中国大陆 WGS-84 -> GCJ-02 显示层坐标纠偏与 Web Mercator 投影工具
 * 与 iOS 端 ChinaCoordinateConverter.swift 保持完全一致的常数与算法；仅用于地图显示层。
 */

const SEMI_MAJOR_AXIS = 6378245.0;
const ECCENTRICITY_SQ = 0.00669342162296594323;
const TILE_SIZE = 256;

export function isInChinaMainland(lat, lon) {
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return false;
  return lon >= 72.004 && lon <= 137.8347 && lat >= 0.8293 && lat <= 55.8271;
}

function transformLat(x, y) {
  let ret =
    -100.0 + 2.0 * x + 3.0 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * Math.sqrt(Math.abs(x));
  ret += ((20.0 * Math.sin(6.0 * x * Math.PI) + 20.0 * Math.sin(2.0 * x * Math.PI)) * 2.0) / 3.0;
  ret += ((20.0 * Math.sin(y * Math.PI) + 40.0 * Math.sin((y / 3.0) * Math.PI)) * 2.0) / 3.0;
  ret += ((160.0 * Math.sin((y / 12.0) * Math.PI) + 320.0 * Math.sin((y * Math.PI) / 30.0)) * 2.0) / 3.0;
  return ret;
}

function transformLon(x, y) {
  let ret =
    300.0 + x + 2.0 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * Math.sqrt(Math.abs(x));
  ret += ((20.0 * Math.sin(6.0 * x * Math.PI) + 20.0 * Math.sin(2.0 * x * Math.PI)) * 2.0) / 3.0;
  ret += ((20.0 * Math.sin(x * Math.PI) + 40.0 * Math.sin((x / 3.0) * Math.PI)) * 2.0) / 3.0;
  ret += ((150.0 * Math.sin((x / 12.0) * Math.PI) + 300.0 * Math.sin((x / 30.0) * Math.PI)) * 2.0) / 3.0;
  return ret;
}

export function wgs84ToGcj02(lat, lon) {
  if (!isInChinaMainland(lat, lon)) {
    return { lat, lon };
  }
  const offsetLon = lon - 105.0;
  const offsetLat = lat - 35.0;
  const dLat = transformLat(offsetLon, offsetLat);
  const dLon = transformLon(offsetLon, offsetLat);

  const radLat = (lat / 180.0) * Math.PI;
  let magic = Math.sin(radLat);
  magic = 1.0 - ECCENTRICITY_SQ * magic * magic;
  const sqrtMagic = Math.sqrt(magic);

  const adjLat =
    (dLat * 180.0) /
    (((SEMI_MAJOR_AXIS * (1.0 - ECCENTRICITY_SQ)) / (magic * sqrtMagic)) * Math.PI);
  const adjLon =
    (dLon * 180.0) / ((SEMI_MAJOR_AXIS / sqrtMagic) * Math.cos(radLat) * Math.PI);

  return { lat: lat + adjLat, lon: lon + adjLon };
}

export function latLonToWorldPx(lat, lon, zoom) {
  const clampedLat = Math.max(-85.05112878, Math.min(85.05112878, lat));
  const scale = TILE_SIZE * Math.pow(2, zoom);
  const x = ((lon + 180.0) / 360.0) * scale;
  const sinLat = Math.sin((clampedLat * Math.PI) / 180.0);
  const y = (0.5 - Math.log((1 + sinLat) / (1 - sinLat)) / (4 * Math.PI)) * scale;
  return { x, y };
}

export function worldPxToLatLon(x, y, zoom) {
  const scale = TILE_SIZE * Math.pow(2, zoom);
  const lon = (x / scale) * 360.0 - 180.0;
  const n = Math.PI - (2.0 * Math.PI * y) / scale;
  const lat = (180.0 / Math.PI) * Math.atan(0.5 * (Math.exp(n) - Math.exp(-n)));
  return { lat, lon };
}
