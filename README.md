# VeloPro

[中文](#中文) | [English](#english)

---

<a id="中文"></a>

## 中文

VeloPro 是一个自己日常骑车用的 iOS 骑行码表 App，顺带配了一个可选的自建同步与复盘后端（FastAPI + SQLite）。

### 为什么做这个 App

平时骑车的时候，我大多把手机锁屏塞在骑行服后袋里，耳机里放着音乐，只靠外接心率设备、蓝牙踏频器和车上的 Shimano 105 Di2 电变记录数据。市面上的骑行 App 要么带一堆社区信息流和弹窗，要么语音播报会直接把音乐掐断，对 Di2 档位和左握把按键的支持也比较有限。所以干脆按自己的习惯写了一个：界面保持干净克制，锁屏能稳定记录轨迹和外设数据，提示音和语音只做轻量压低音乐（Ducking），骑完可以导出 GPX、写回 Apple 健康，或者生成一张骑行海报。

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

### 从零跑通指南

#### 环境要求

- macOS 与支持 iOS 26.0+ SDK 的 Xcode（工程开启 Swift 严格并发检查）
- 如果只是在 **iOS 模拟器** 里试跑或跑单元测试，**不需要 Apple 开发者账号、不需要下载高德 SDK、也不需要部署后端**

#### 第一步：仅在模拟器中运行（零配置）

```bash
git clone https://github.com/emokeshi/VeloPro.git
cd VeloPro
open VeloPro.xcodeproj
```

在 Xcode 顶部选择任意 iPhone 模拟器，按 `Cmd + R` 运行或 `Cmd + U` 跑测试即可。未创建 `Config/Secrets.xcconfig` 时，工程会使用 `Config/VeloPro.xcconfig` 里的空默认值：高德 SDK 自动跳过注册，地图走 Apple MapKit，App 以纯本地离线模式运行。

#### 第二步：下载并放置高德 iOS SDK（真机必需）

由于高德 SDK 二进制体积较大且受第三方许可限制，仓库不包含二进制文件。工程仅在 `[sdk=iphoneos*]`（真机）下链接它们：

1. 前往[高德开放平台 iOS SDK 下载页](https://lbs.amap.com/api/ios-sdk/download)，勾选下载以下两个 **无 IDFA 版本（NO-IDFA）**：
   - `AMap3DMap-NO-IDFA` `11.3.300` → 解压出 `MAMapKit.xcframework`
   - `AMapFoundation-NO-IDFA` `1.9.5` → 解压出 `AMapFoundationKit.xcframework`
2. 将两个 `.xcframework` 放进 `Vendor/AMap/` 目录，确保目录层级与下方完全一致（Xcode 资源拷贝阶段会直接引用内置的 `AMap.bundle`）：
   ```text
   Vendor/AMap/
   ├── MAMapKit.xcframework/
   │   └── ios-arm64/
   │       └── MAMapKit.framework/
   │           └── AMap.bundle
   └── AMapFoundationKit.xcframework/
       └── ios-arm64/
           └── AMapFoundationKit.framework/
   ```
3. 在高德开放平台控制台新建一个 iOS 平台 Key，**安全码（Bundle Identifier）必须与你在 Xcode 中实际使用的主 App Bundle ID 完全一致**。

#### 第三步：配置 `Config/Secrets.xcconfig`

1. 复制本地配置模板（`Config/Secrets.xcconfig` 已被 `.gitignore` 忽略，不会被提交）：
   ```bash
   cp Config/Secrets.xcconfig.example Config/Secrets.xcconfig
   chmod 600 Config/Secrets.xcconfig
   ```
2. 编辑 `Config/Secrets.xcconfig`：
   ```xcconfig
   // 1. Apple 开发者 Team ID（真机签名必填；仅跑模拟器可留空）
   VELOPRO_DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID

   // 2. 高德开放平台申请的 iOS API Key（真机高德地图必填；留空则跳过注册）
   VELOPRO_AMAP_API_KEY = YOUR_AMAP_IOS_API_KEY

   // 3. 可选：自建后端地址。留空则以纯本地模式运行，关闭云端同步/AI分析/云端TTS
   // 重要：.xcconfig 语法会把 `//` 当成行内注释截断，必须使用 $(SLASH)/ 替代 //
   // （Config/VeloPro.xcconfig 已预定义 SLASH = /）
   VELOPRO_SERVER_BASE_URL = https:$(SLASH)/your-domain.example.com
   // 如果直接用 IP + 端口访问，例如：
   // VELOPRO_SERVER_BASE_URL = http:$(SLASH)/192.168.1.10:8765

   // 4. 可选：与服务端 server/.env 中 VELOPRO_API_KEY 一致的同步密钥（留空为纯本地模式）
   VELOPRO_SYNC_API_KEY = YOUR_SYNC_API_KEY
   ```

> **纯本地运行模式**：如果你不想部署后端，直接把 `VELOPRO_SERVER_BASE_URL` 和 `VELOPRO_SYNC_API_KEY` 留空即可。骑行记录、蓝牙踏频/Di2、Apple 健康同步、GPX 导出、海报工坊和本地语音提示都可以正常使用。

#### 第四步：Xcode 真机与 Widget 签名要点

打开 `VeloPro.xcodeproj` 后，准备装到自己的 iPhone 真机前需要核对三件事：

1. **Team 同步**：在 `Config/Secrets.xcconfig` 中填好 `VELOPRO_DEVELOPMENT_TEAM` 后，`VeloPro`、`VeloProWidgetExtension` 与 `VeloProTests` 三个 Target 会自动继承同一个 Team。你也可以在 Xcode 各 Target 的 **Signing & Capabilities** 页面确认账号登录状态。
2. **修改 Bundle Identifier 前缀**：
   - 工程默认使用了 `com.aaron.VeloPro`（主 App）、`com.aaron.VeloPro.VeloProWidget`（灵动岛扩展）和 `com.aaron.VeloProTests`。
   - 换成你自己的 Apple 账号签名时，请将主 App 与 Widget 扩展改成你自己唯一的前缀，且 **Widget 的 Bundle ID 必须以主 App Bundle ID 开头**（例如 `com.yourname.VeloPro` 与 `com.yourname.VeloPro.VeloProWidget`），同时让高德控制台里的 Bundle ID 与之保持一致。
3. **系统权限与账号要求**：
   - **HealthKit**：主 App 通过 `VeloPro/VeloPro.entitlements` 声明了 `com.apple.developer.healthkit`。通过 Xcode 自动签名装机需要**付费 Apple Developer 账号**（免费个人账号不支持 HealthKit 自动描述文件；如仅想在无付费账号下测试，可先移除 HealthKit Capability 或用支持重签的工具打包）。
   - **后台与蓝牙权限**：`VeloPro/Info.plist` 已声明后台定位（`location`）、后台蓝牙中心（`bluetooth-central`）、后台音频（`audio`）、灵动岛（`NSSupportsLiveActivities`）以及蓝牙/定位/气压计/相册使用说明，首次启动 App 时会按顺序自动弹出系统授权。

配置完毕后，在 Xcode 选择已连接的 iPhone，直接 `Cmd + R` 编译安装即可。

#### 第五步：可选部署自建后端（`server/`）

如果你需要多设备同步、`/admin` 网页复盘、AI 骑行分析或云端神经网络人声播报，可以在自己的 Linux 服务器或本机 Docker 中启动 `server/`。

1. 准备环境变量文件：
   ```bash
   cd server
   cp .env.example .env
   chmod 600 .env
   # 生成随机密钥示例（分别用于 VELOPRO_API_KEY / ADMIN_SESSION_SECRET）
   openssl rand -hex 24
   ```
2. `server/.env.example` 环境变量逐项说明：

   | 变量名 | 是否必填 | 说明 |
   | --- | --- | --- |
   | `VELOPRO_API_KEY` | 使用同步时必填 | iOS 客户端访问 `/api/*` 的鉴权密钥，需与 `Config/Secrets.xcconfig` 中的 `VELOPRO_SYNC_API_KEY` 完全一致。与 `/admin` 密码隔离，不能用于登录管理后台。 |
   | `ADMIN_PASSWORD` | 使用 `/admin` 时必填 | Web `/admin` 后台的独立登录密码。留空时后台接口默认处于关闭状态并返回 `503`（不会回退到 `VELOPRO_API_KEY`）。 |
   | `ADMIN_SESSION_SECRET` | 可选 | `/admin` 登录 Cookie 的签名密钥；留空时服务端会自动基于 `ADMIN_PASSWORD` 派生。 |
   | `ADMIN_LOGIN_FAIL_DELAY` | 可选 | `/admin` 登录失败时的退避延迟秒数（默认 `1.0`），用于防爆破。 |
   | `ADMIN_SECURE_COOKIE` | 可选 | 是否强制为 `/admin` 登录 Cookie 添加 `Secure` 标记（`1`/`0`）；留空时根据 HTTPS 或反代头自动判断。 |
   | `TRUSTED_PROXY_IPS` | 可选 | 逗号分隔的可信反向代理 IP（如 `127.0.0.1`），用于安全解析 `X-Forwarded-Proto` 与客户端真实 IP。 |
   | `MAX_REQUEST_BODY_BYTES` | 可选 | 单次请求体大小上限字节数（默认 `67108864`，即 64 MiB）。 |
   | `MAX_TRACK_DECOMPRESSED_BYTES` | 可选 | 轨迹 gzip 解压后大小上限字节数（默认 `134217728`，即 128 MiB）。 |
   | `LLM_API_KEY` | 可选 | OpenAI 兼容 LLM 接口密钥，用于生成骑行详情页的文字分析；留空则关闭 AI 分析。 |
   | `LLM_API_BASE` | 可选 | LLM 接口 Base URL，默认 `https://open.bigmodel.cn/api/paas/v4`（可换成 DeepSeek、阿里云百炼等 OpenAI 兼容地址）。 |
   | `LLM_MODEL` | 可选 | 主分析模型名称（默认 `glm-4.7-flash`）。 |
   | `LLM_FALLBACK_MODEL` | 可选 | 主模型失败或超时后的备用模型（默认 `glm-4-flash-250414`）。 |
   | `LLM_MAX_CONCURRENCY` | 可选 | 服务端并发调用 LLM 的上限（默认 `2`）。 |
   | `LLM_REQUEST_TIMEOUT_SECONDS` | 可选 | 单次 LLM 请求超时秒数（默认 `45`）。 |
   | `LLM_MAX_TOKENS` | 可选 | LLM 单次输出最大 Token 数（默认 `2048`）。 |
   | `LLM_THINKING_MODE` | 可选 | 针对支持思考模式的模型控制开关（默认 `disabled` 以加快响应）。 |
   | `TTS_PROVIDER` | 可选 | 云端 TTS 服务商，默认 `dashscope`（阿里云百炼 CosyVoice）。 |
   | `DASHSCOPE_API_KEY` | 可选 | 阿里云百炼 API Key；留空时 `/api/tts` 返回 `503`，iOS 端自动回退系统本地 `AVSpeech`。 |
   | `DASHSCOPE_WORKSPACE_ID` | 可选 | 百炼业务空间 ID（有需要时填写）。 |
   | `COSYVOICE_MODEL` | 可选 | CosyVoice 模型名（默认 `cosyvoice-v3-flash`）。 |
   | `COSYVOICE_VOICE_FEMALE` / `COSYVOICE_VOICE_MALE` | 可选 | 女声 / 男声音色名称（默认 `longanhuan_v3` / `longanyang`）。 |
   | `VELOPRO_DATA_DIR` | 可选 | 数据根目录；Docker Compose 中默认映射到 `/app/data`（对应宿主机 `./data`）。 |

   > **安全模型说明**：`VELOPRO_API_KEY` 与各客户端自动生成的 `X-User-Id` 组合仅用于个人或可信小圈子自托管同步（同一密钥下按 `X-User-Id` 做目录隔离，并非多租户强身份认证系统）。请妥善保管 `VELOPRO_API_KEY`，切勿对不可信公网用户共用同一密钥。

3. 启动容器（默认监听 `8765` 端口，数据持久化在 `server/data/`）：
   ```bash
   docker compose up -d --build
   docker compose logs -f --tail=100
   ```
   本地调试也可以不走 Docker，直接运行 `./run.sh`。

4. 验证接口并打开 `/admin` 后台：
   ```bash
   # 未带密钥访问健康检查，应返回 401
   curl -i http://127.0.0.1:8765/api/health

   # 带上 .env 里的 VELOPRO_API_KEY，应返回 {"status":"ok"}
   curl -i -H "X-API-Key: $VELOPRO_API_KEY" http://127.0.0.1:8765/api/health
   ```
   浏览器打开 `http://<你的服务器地址>:8765/admin`（如配置了 HTTPS 反向代理则打开 `https://your-domain.example.com/admin`），输入 `.env` 中设置的 `ADMIN_PASSWORD` 即可登录查看各用户骑行记录、图表和复盘。iOS 端填入 `VELOPRO_SERVER_BASE_URL` 与 `VELOPRO_SYNC_API_KEY` 重编后，可在 App 内 **设置 → 云端同步** 查看自动生成的 `X-User-Id`。

更详细的反向代理与生产部署步骤见 [server/DEPLOY.md](server/DEPLOY.md)。

### 运行构建与测试

```bash
# 1. iOS 严格并发构建检查（需先放置 Vendor/AMap 框架才能链接 iphoneos 真机目标）
xcodebuild build -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'generic/platform=iOS' SWIFT_STRICT_CONCURRENCY=complete

# 2. iOS 模拟器单元测试（无需高德 SDK、无需 Apple Team、无需后端）
xcodebuild test -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:VeloProTests -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 30 \
  SWIFT_STRICT_CONCURRENCY=complete

# 3. 后端语法检查、隔离单元测试与 /admin 前端脚本检查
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

### Step-by-Step Setup Guide

#### Requirements

- macOS with Xcode supporting the iOS 26.0+ SDK (strict Swift concurrency enabled)
- For **iOS Simulator** runs and unit tests, **no Apple Developer account, no AMap SDK, and no backend are required**

#### Step 1: Run on iOS Simulator (Zero Config)

```bash
git clone https://github.com/emokeshi/VeloPro.git
cd VeloPro
open VeloPro.xcodeproj
```

Pick any iPhone Simulator in Xcode and hit `Cmd + R` to run or `Cmd + U` to test. When `Config/Secrets.xcconfig` is absent, `Config/VeloPro.xcconfig` supplies empty defaults: AMap registration is skipped safely, maps render via Apple MapKit, and the app runs fully offline.

#### Step 2: Download & Place the AMap iOS SDK (Physical iPhone Only)

Because the AMap binaries are large and distributed under third-party terms, they are excluded from Git. The Xcode project conditionally links them only for `[sdk=iphoneos*]`:

1. Go to the [AMap Open Platform iOS SDK Download Page](https://lbs.amap.com/api/ios-sdk/download) and download the two **NO-IDFA** packages:
   - `AMap3DMap-NO-IDFA` `11.3.300` -> extract `MAMapKit.xcframework`
   - `AMapFoundation-NO-IDFA` `1.9.5` -> extract `AMapFoundationKit.xcframework`
2. Place both frameworks under `Vendor/AMap/` with the exact paths below (Xcode's Copy Bundle Resources phase references `AMap.bundle` directly from inside `MAMapKit.framework`):
   ```text
   Vendor/AMap/
   ├── MAMapKit.xcframework/
   │   └── ios-arm64/
   │       └── MAMapKit.framework/
   │           └── AMap.bundle
   └── AMapFoundationKit.xcframework/
       └── ios-arm64/
           └── AMapFoundationKit.framework/
   ```
3. Create an iOS API Key in the AMap Console using the **exact same Bundle Identifier** as your main app target in Xcode.

#### Step 3: Create `Config/Secrets.xcconfig`

1. Copy the template (`Config/Secrets.xcconfig` is gitignored):
   ```bash
   cp Config/Secrets.xcconfig.example Config/Secrets.xcconfig
   chmod 600 Config/Secrets.xcconfig
   ```
2. Fill in `Config/Secrets.xcconfig`:
   ```xcconfig
   // 1. Apple Developer Team ID (required for physical iPhone signing; leave empty for Simulator)
   VELOPRO_DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID

   // 2. AMap iOS API Key (required for AMap on physical iPhone; leave empty to skip)
   VELOPRO_AMAP_API_KEY = YOUR_AMAP_IOS_API_KEY

   // 3. Optional: Self-hosted backend URL. Leave empty for local-only mode.
   // IMPORTANT: `//` starts an inline comment in .xcconfig files, so always write `$(SLASH)/`
   // instead of `//` (`SLASH = /` is already defined in Config/VeloPro.xcconfig).
   VELOPRO_SERVER_BASE_URL = https:$(SLASH)/your-domain.example.com
   // Example with IP and port:
   // VELOPRO_SERVER_BASE_URL = http:$(SLASH)/192.168.1.10:8765

   // 4. Optional: Client sync key matching VELOPRO_API_KEY in server/.env
   VELOPRO_SYNC_API_KEY = YOUR_SYNC_API_KEY
   ```

> **Local-only mode**: Leave `VELOPRO_SERVER_BASE_URL` and `VELOPRO_SYNC_API_KEY` blank if you do not want a server. Riding telemetry, BLE cadence/Di2, Apple Health sync, GPX export, Poster Studio, and on-device audio cues all work offline.

#### Step 4: Xcode Signing, Widget Target & Capabilities

Before installing onto a physical iPhone in Xcode, check these three items:

1. **Signing Team**: Setting `VELOPRO_DEVELOPMENT_TEAM` in `Config/Secrets.xcconfig` applies automatically to `VeloPro`, `VeloProWidgetExtension`, and `VeloProTests`. Make sure your Apple account is signed in under Xcode Settings -> Accounts.
2. **Unique Bundle Identifiers**:
   - The repo defaults to `com.aaron.VeloPro` (app), `com.aaron.VeloPro.VeloProWidget` (Live Activity widget extension), and `com.aaron.VeloProTests`.
   - Change these to your own prefix when signing under your own Team. **Keep the widget Bundle ID prefixed with the main app Bundle ID** (e.g. `com.yourname.VeloPro` and `com.yourname.VeloPro.VeloProWidget`), and match the main app Bundle ID in your AMap API key settings.
3. **HealthKit & Background Capabilities**:
   - **HealthKit**: Declared in `VeloPro/VeloPro.entitlements` (`com.apple.developer.healthkit`). Automatic provisioning in Xcode requires a **paid Apple Developer Program membership** (free personal teams cannot provision HealthKit automatically; if testing without a paid team, remove the HealthKit capability or resign with a sideloading tool).
   - **Bluetooth, Location, Motion & Audio**: `VeloPro/Info.plist` already includes `UIBackgroundModes` (`audio`, `location`, `bluetooth-central`), `NSSupportsLiveActivities`, and all usage descriptions. Permissions are requested sequentially on first launch.

Select your connected iPhone in Xcode and build with `Cmd + R`.

#### Step 5: Optional Self-Hosted Backend (`server/`)

Deploy `server/` with Docker Compose if you want cloud sync, the `/admin` web console, LLM ride analysis, or cloud CosyVoice announcements.

1. Create `.env` from the template:
   ```bash
   cd server
   cp .env.example .env
   chmod 600 .env
   # Generate random secrets for VELOPRO_API_KEY / ADMIN_SESSION_SECRET:
   openssl rand -hex 24
   ```
2. `server/.env.example` variable reference:

   | Variable | Required | Description |
   | --- | --- | --- |
   | `VELOPRO_API_KEY` | For sync | API key for `/api/*` endpoints. Must match `VELOPRO_SYNC_API_KEY` in `Config/Secrets.xcconfig`. Isolated from `/admin` login. |
   | `ADMIN_PASSWORD` | For `/admin` | Dedicated password for the `/admin` web console. When empty, `/admin` auth fails closed with `503` (never falls back to `VELOPRO_API_KEY`). |
   | `ADMIN_SESSION_SECRET` | Optional | Secret for signing `/admin` session cookies; derived from `ADMIN_PASSWORD` if omitted. |
   | `ADMIN_LOGIN_FAIL_DELAY` | Optional | Backoff delay in seconds after a failed `/admin` login (default `1.0`). |
   | `ADMIN_SECURE_COOKIE` | Optional | Force `Secure` flag on `/admin` session cookies (`1`/`0`); auto-detected from HTTPS or proxy headers when omitted. |
   | `TRUSTED_PROXY_IPS` | Optional | Comma-separated trusted reverse proxy IPs (e.g. `127.0.0.1`) for `X-Forwarded-Proto` and client IP headers. |
   | `MAX_REQUEST_BODY_BYTES` | Optional | Max incoming request body size in bytes (default `67108864`, 64 MiB). |
   | `MAX_TRACK_DECOMPRESSED_BYTES` | Optional | Max decompressed gzip track size in bytes (default `134217728`, 128 MiB). |
   | `LLM_API_KEY` | Optional | OpenAI-compatible API key for post-ride text analysis. Leave empty to disable. |
   | `LLM_API_BASE` | Optional | Base URL for the LLM provider (default `https://open.bigmodel.cn/api/paas/v4`; works with DeepSeek, DashScope compatible mode, etc.). |
   | `LLM_MODEL` | Optional | Primary LLM model ID (default `glm-4.7-flash`). |
   | `LLM_FALLBACK_MODEL` | Optional | Fallback model used when the primary request fails (default `glm-4-flash-250414`). |
   | `LLM_MAX_CONCURRENCY` | Optional | Max concurrent LLM requests on the server (default `2`). |
   | `LLM_REQUEST_TIMEOUT_SECONDS` | Optional | Timeout in seconds per LLM request (default `45`). |
   | `LLM_MAX_TOKENS` | Optional | Max output tokens per analysis request (default `2048`). |
   | `LLM_THINKING_MODE` | Optional | Controls reasoning/thinking mode on compatible models (default `disabled`). |
   | `TTS_PROVIDER` | Optional | Cloud TTS provider, default `dashscope` (Alibaba Cloud CosyVoice). |
   | `DASHSCOPE_API_KEY` | Optional | Alibaba Cloud DashScope key; when empty, `/api/tts` returns `503` and iOS falls back to local `AVSpeech`. |
   | `DASHSCOPE_WORKSPACE_ID` | Optional | Optional DashScope workspace ID. |
   | `COSYVOICE_MODEL` | Optional | CosyVoice model name (default `cosyvoice-v3-flash`). |
   | `COSYVOICE_VOICE_FEMALE` / `COSYVOICE_VOICE_MALE` | Optional | Female / male voice presets (default `longanhuan_v3` / `longanyang`). |
   | `VELOPRO_DATA_DIR` | Optional | Data storage root; mapped to `/app/data` (`./data` on host) in Docker Compose. |

   > **Sync Trust Model**: The shared `VELOPRO_API_KEY` + client-generated `X-User-Id` scheme is designed for personal or trusted-circle self-hosting (directory isolation per `X-User-Id` under a shared key, not multi-tenant user authentication). Keep `VELOPRO_API_KEY` private and do not share it with untrusted public users.

3. Start the server (listens on port `8765`, persists data under `server/data/`):
   ```bash
   docker compose up -d --build
   docker compose logs -f --tail=100
   ```
   For local Python development without Docker, run `./run.sh`.

4. Verify endpoints and open `/admin`:
   ```bash
   # Without API key -> should return 401
   curl -i http://127.0.0.1:8765/api/health

   # With X-API-Key -> should return {"status":"ok"}
   curl -i -H "X-API-Key: $VELOPRO_API_KEY" http://127.0.0.1:8765/api/health
   ```
   Open `http://<your-server>:8765/admin` (or `https://your-domain.example.com/admin` behind your reverse proxy) and sign in with `ADMIN_PASSWORD`. Once `VELOPRO_SERVER_BASE_URL` and `VELOPRO_SYNC_API_KEY` are configured in the iOS app, check or switch your Keychain-generated `X-User-Id` under **Settings -> Cloud Sync**.

See [server/DEPLOY.md](server/DEPLOY.md) for reverse-proxy setup and production notes.

### Build & Test Commands

```bash
# 1. Strict concurrency device build check (requires Vendor/AMap frameworks for iphoneos)
xcodebuild build -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'generic/platform=iOS' SWIFT_STRICT_CONCURRENCY=complete

# 2. iOS Simulator unit tests (no AMap SDK, Apple Team, or backend required)
xcodebuild test -project VeloPro.xcodeproj -scheme VeloPro \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -only-testing:VeloProTests -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 30 \
  SWIFT_STRICT_CONCURRENCY=complete

# 3. Backend syntax check, isolation unit tests & /admin JS check
python3 -m py_compile server/main.py
uv run --with-requirements server/requirements.txt python -m unittest server/test_backend_isolation.py -v
node --check server/admin/app.js server/admin/js/*.js
```

### License

Licensed under the [MIT License](LICENSE).
