# VeloPro

[中文](#中文) | [English](#english)

---

<a id="中文"></a>

## 中文

VeloPro 是一个自己日常骑车用的 iOS 骑行码表 App，顺带配了一个可选的自建同步与复盘后端（FastAPI + SQLite）。

### 为什么做这个 App

平时骑车的时候，我大多把手机锁屏塞在骑行服后袋里，耳机里放着音乐，只靠外接心率设备、蓝牙踏频器和车上的 Shimano 105 Di2 电变记录数据。市面上的骑行 App 要么带一堆社区信息流和弹窗，要么语音播报会直接把音乐掐断，对 Di2 档位和左握把按键的支持也比较有限。所以干脆按自己的习惯写了一个：界面保持干净克制，锁屏能稳定记录轨迹和外设数据，提示音和语音只做轻量压低音乐（Ducking），骑完可以导出 GPX、写回 Apple 健康，或者生成一张好看的骑行海报。

App 默认可以**纯本地独立运行**，不需要部署任何服务器。

### 主要功能

- **骑行追踪与双轨地图**
  - 真机通过条件链接使用高德 3D 地图 SDK，模拟器自动回退 Apple MapKit。
  - 所有本地存储、冷热轨迹、GPX 导出、Apple 健康写入与云端同步统一保留标准 WGS-84 坐标，仅在中国大陆地图显示层做 GCJ-02 纠偏。
  - 卡尔曼速度滤波（含长隧道丢星衰减）、3 秒峰值极速、锁屏后台保活（`CLBackgroundActivitySession`）以及 15 秒间隔 + JSONL 追加写的崩溃断点恢复。
- **海拔与坡度**
  - 气压计（`CMAltimeter`）结合 1.8m 滞回爬升统计与 30m 滑动窗口坡度，并配合 GPS 高程慢速互补滤波抑制长途气压漂移。
- **功率估算、心率区间与恢复心率**
  - 基于 Martin et al. (1998) 物理模型估算户外功率、Coggan 30 秒标准化功率（NP）与卡路里消耗；在线踏频器读数为 `0 RPM` 滑行时自动将估算机械功率归零。
  - 结合近 30 天静息心率与最大心率，按 Karvonen 储备心率法（HRR）划分 Z1–Z5 五个心率区间；骑行结束后支持采集 3 分钟恢复心率曲线和 1 分钟回落值。
- **原生蓝牙外设**
  - 原生 CoreBluetooth 支持标准 BLE CSC（`0x1816` / `0x2A5B`）踏频传感器与电量读取。
  - 原生支持 Shimano 105 Di2 电子变速：记录实时前后档位与齿比分布、读取主电池电量，并支持左握把按键触发语音播报或暂停/恢复骑行。
- **不打断音乐的声音提示与灵动岛**
  - 默认使用清脆的短提示音和轻触感反馈，也可切换到语音播报（按需压低背景音乐音量，播完恢复）。
  - 锁屏实时活动与灵动岛同步显示时长、平均速度与距离，暂停态高亮提示。
- **记录管理、Apple 健康互通与海报工坊**
  - 支持从 Apple 健康导入历史骑行记录、将新骑行写回 Apple 健康、双滑块路线裁剪（自动重算各项指标）以及 GPX 1.1 导出（含踏频扩展）。
  - 内置 7 套海报模板（航拍大片、午夜路网、白色路网、纸白藏书票、几何赛道、骑行小票、照片封面），支持自由取景和高清 PNG 导出。
- **可选自建后端（`server/`）**
  - FastAPI + SQLite WAL + gzip 轨迹文件，按客户端 Keychain 自动生成的 `X-User-Id` 独立目录隔离数据，并按日自动热备份保留 7 天。
  - 可选接入 OpenAI 兼容 LLM 做单次骑行数据分析、接入阿里云百炼 CosyVoice 做云端人声播报（未配置时自动回退本地 `AVSpeech`），并附带 `/admin` 网页查看后台。

### 目录结构

```text
VeloPro/
├── VeloPro/                # iOS 主 App（Models / Services / Views / Resources）
├── VeloProWidget/          # 灵动岛与锁屏实时活动扩展
├── Shared/                 # 主 App 与 Widget 共享的 Live Activity 模型和字体级联工具
├── Config/                 # xcconfig 构建配置与密钥示例模板
├── Vendor/AMap/            # 高德 iOS SDK 放置目录（二进制文件不随仓库分发）
├── VeloProTests/           # Swift Testing 单元测试（10 个领域套件 + 共享夹具）
└── server/                 # 可选自建后端（FastAPI、Docker Compose 与 /admin 网页端）
```

### 本地运行指南

#### 环境要求

- macOS 与 Xcode（支持 iOS 26.0+ SDK，Swift 严格并发模式）
- 仅运行模拟器与单元测试时，**无需 Apple 开发者账号、无需高德 SDK、也无需后端服务**

#### 1. 仅在模拟器中运行或跑测试

直接克隆仓库并用 Xcode 打开 `VeloPro.xcodeproj`，选择任意 iPhone 模拟器即可直接编译、运行和执行单元测试。未配置 `Config/Secrets.xcconfig` 时，高德 SDK 会安全跳过注册，App 以纯本地模式运行。

#### 2. 真机编译运行

1. 复制本地配置模板：
   ```bash
   cp Config/Secrets.xcconfig.example Config/Secrets.xcconfig
   ```
   按需填写 `Config/Secrets.xcconfig`（该文件已被 `.gitignore` 忽略，不会被提交）：
   ```xcconfig
   VELOPRO_DEVELOPMENT_TEAM = 你的Apple_Team_ID
   VELOPRO_AMAP_API_KEY = 你的高德iOS_API_Key
   // 可选：如自建了后端则填写，留空即纯本地模式
   // 注意：.xcconfig 中 `//` 会被当作注释截断，URL 请用 $(SLASH)/ 替代 //
   VELOPRO_SERVER_BASE_URL = https:$(SLASH)/your-domain.example.com
   VELOPRO_SYNC_API_KEY = 与服务端_VELOPRO_API_KEY_一致的密钥
   ```
2. 前往[高德开放平台](https://lbs.amap.com/api/ios-sdk/download)下载官方 iOS 3D 地图 SDK（无 IDFA 版本）：
   - `AMap3DMap-NO-IDFA` `11.3.300` → 解压出 `MAMapKit.xcframework`
   - `AMapFoundation-NO-IDFA` `1.9.5` → 解压出 `AMapFoundationKit.xcframework`
   
   将这两个 `.xcframework` 放进 `Vendor/AMap/` 目录：
   ```text
   Vendor/AMap/
   ├── MAMapKit.xcframework
   └── AMapFoundationKit.xcframework
   ```
3. 在 Xcode 中选择已连接的 iPhone 真机，编译运行即可。

#### 3. 可选：部署自建后端（Docker）

```bash
cd server
cp .env.example .env
chmod 600 .env
# 编辑 .env 填入 VELOPRO_API_KEY、ADMIN_PASSWORD 以及可选的 LLM / TTS 密钥
docker compose up -d --build
```

更完整的部署、反向代理与环境变量说明见 [server/DEPLOY.md](server/DEPLOY.md)。

### 运行测试

```bash
# iOS 严格并发构建检查
xcodebuild build -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'generic/platform=iOS' SWIFT_STRICT_CONCURRENCY=complete

# iOS 模拟器单元测试
xcodebuild test -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:VeloProTests -parallel-testing-enabled NO \
  SWIFT_STRICT_CONCURRENCY=complete

# 后端单测与管理端脚本语法检查
python3 -m py_compile server/main.py
uv run --with-requirements server/requirements.txt python -m unittest server/test_backend_isolation.py -v
node --check server/admin/app.js server/admin/js/*.js
```

### 许可证

本项目采用 [MIT License](LICENSE) 开源。

---

<a id="english"></a>

## English

VeloPro is a personal iOS bike computer built for everyday riding, paired with an optional self-hosted sync and analysis backend (FastAPI + SQLite).

### Why I Built This

Most of the time I ride with my phone locked in a jersey pocket while listening to music, using an external heart rate sensor, a BLE cadence sensor, and Shimano 105 Di2. Many cycling apps feel noisy with social feeds and popups, interrupt music playback during voice cues, or leave Di2 gear data and hood buttons untouched. I wanted a quiet, instrument-like cycling app that tracks reliably in the background, lowers music volume briefly instead of pausing it during cues, logs Di2 gears and cadence natively, writes cleanly to Apple Health, and stays 100% usable offline without a backend.

### Features

- **GPS Tracking & Dual Map Engine**
  - Conditionally links the AMap 3D iOS SDK on physical iPhones (`iphoneos`) and falls back to Apple MapKit on iOS Simulator.
  - Keeps all stored tracks, GPX exports, Apple Health routes, and sync payloads in standard WGS-84; GCJ-02 offset conversion is applied only at the map rendering layer in Mainland China.
  - Kalman speed filtering (with long-tunnel decay), 3-second peak speed, `CLBackgroundActivitySession` background keep-alive, and crash recovery via 15-second metadata checkpoints plus append-only JSONL track logs.
- **Elevation & Grade**
  - Uses `CMAltimeter` with a 1.8m hysteresis climb filter, a 30m sliding-window grade estimator, and slow GPS altitude blending to curb long-ride barometric drift.
- **Estimated Power, Heart Rate Zones & Recovery**
  - Outdoor cycling power, Coggan 30s Normalized Power (NP), and calorie estimation based on Martin et al. (1998); estimated mechanical power is gated to `0 W` whenever a connected cadence sensor reports `0 RPM` coasting.
  - Five-zone Karvonen Heart Rate Reserve (HRR) breakdown calibrated against recent resting heart rate, plus a 3-minute post-ride heart rate recovery chart and 1-minute drop metric.
- **Native Bluetooth Peripherals**
  - CoreBluetooth support for standard BLE CSC (`0x1816` / `0x2A5B`) cadence sensors and battery service reads.
  - Native Shimano 105 Di2 support: live front/rear gear logging, gear-ratio breakdown, main battery readout, and left hood button actions for audio cues or pause/resume.
- **Audio Cues & Live Activities**
  - Crisp system sound effects and light haptics by default, with optional voice announcements that duck background audio instead of interrupting it.
  - Lock Screen and Dynamic Island Live Activity displaying elapsed/moving time, average speed, and distance.
- **History, Apple Health & Poster Studio**
  - Two-way Apple Health ride import/export, dual-slider route cropping with full metric recalculation, and GPX 1.1 export (with cadence extension).
  - Seven shareable poster templates (satellite, dark/light road network, minimal white, geometric track, ride receipt, photo cover) with high-res PNG export.
- **Optional Self-Hosted Backend (`server/`)**
  - FastAPI + SQLite WAL + gzipped tracks isolated per `X-User-Id` directory, with daily hot backups kept for 7 days.
  - Optional OpenAI-compatible LLM post-ride analysis, optional Alibaba Cloud DashScope CosyVoice TTS (falls back to local `AVSpeech` when unconfigured), and a `/admin` web viewer.

### Project Structure

```text
VeloPro/
├── VeloPro/                # Main iOS app (Models / Services / Views / Resources)
├── VeloProWidget/          # Dynamic Island & Lock Screen Live Activity extension
├── Shared/                 # Shared Live Activity attributes and font helpers
├── Config/                 # Base xcconfig and secrets template
├── Vendor/AMap/            # Drop-in folder for AMap iOS SDK (gitignored binaries)
├── VeloProTests/           # Swift Testing suites (10 domain suites + shared fixtures)
└── server/                 # Optional FastAPI sync backend, Docker Compose & /admin UI
```

### Getting Started

#### Requirements

- macOS with Xcode (iOS 26.0+ deployment target, strict Swift concurrency)
- Simulator builds and unit tests work out of the box with **no Apple Team ID, no AMap SDK, and no backend**

#### 1. Run on Simulator or Execute Tests

Clone the repository, open `VeloPro.xcodeproj` in Xcode, pick any iPhone Simulator, and run or test directly. Without `Config/Secrets.xcconfig`, AMap registration is safely skipped and the app runs in local-only mode.

#### 2. Build for a Physical iPhone

1. Copy the local config template:
   ```bash
   cp Config/Secrets.xcconfig.example Config/Secrets.xcconfig
   ```
   Fill in `Config/Secrets.xcconfig` (ignored by Git):
   ```xcconfig
   VELOPRO_DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
   VELOPRO_AMAP_API_KEY = YOUR_AMAP_IOS_API_KEY
   // Optional: leave empty for local-only mode
   // Note: `//` starts a comment in .xcconfig, so write `$(SLASH)/` instead of `//`
   VELOPRO_SERVER_BASE_URL = https:$(SLASH)/your-domain.example.com
   VELOPRO_SYNC_API_KEY = MATCHING_SERVER_VELOPRO_API_KEY
   ```
2. Download the official **AMap iOS 3D Map SDK (NO-IDFA)** from the [AMap Open Platform](https://lbs.amap.com/api/ios-sdk/download):
   - `AMap3DMap-NO-IDFA` `11.3.300` -> `MAMapKit.xcframework`
   - `AMapFoundation-NO-IDFA` `1.9.5` -> `AMapFoundationKit.xcframework`

   Place both frameworks inside `Vendor/AMap/`:
   ```text
   Vendor/AMap/
   ├── MAMapKit.xcframework
   └── AMapFoundationKit.xcframework
   ```
3. Select your connected iPhone in Xcode and build.

#### 3. Optional Self-Hosted Backend (Docker)

```bash
cd server
cp .env.example .env
chmod 600 .env
# Edit .env to set VELOPRO_API_KEY, ADMIN_PASSWORD, and optional LLM / TTS keys
docker compose up -d --build
```

See [server/DEPLOY.md](server/DEPLOY.md) for reverse-proxy, environment variables, and verification details.

### Running Tests

```bash
# Strict concurrency build check
xcodebuild build -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'generic/platform=iOS' SWIFT_STRICT_CONCURRENCY=complete

# iOS Simulator unit tests
xcodebuild test -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:VeloProTests -parallel-testing-enabled NO \
  SWIFT_STRICT_CONCURRENCY=complete

# Backend tests and admin JS syntax check
python3 -m py_compile server/main.py
uv run --with-requirements server/requirements.txt python -m unittest server/test_backend_isolation.py -v
node --check server/admin/app.js server/admin/js/*.js
```

### License

Licensed under the [MIT License](LICENSE).
