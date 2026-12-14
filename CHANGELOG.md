# Changelog

[中文](#中文) | [English](#english)

---

<a id="中文"></a>

## 中文

### v3.6.1 (Build 42) — 2026-12-13 ~ 2026-12-14
- 骑行实时仪表、数据网格与灵动岛切回 Apple 原生 `SF Pro` 等宽数字，消除大字号实时刷新时的数字抖动和中英混排基线偏移；活动列表、骑行详情、结算弹窗与分享海报继续使用 `Figtree` + `PingFang SC`。
- 调整骑行主页悬浮卡布局：待命和正常骑行态去掉多余的状态标签，仅暂停态保留亮黄胶囊提示，收紧三列主数据字号并统一“开始骑行”按钮的对齐比例。
- 整理开源构建配置：将高德 Key、同步地址/密钥与 Apple Team ID 抽离至 Git 忽略的 `Config/Secrets.xcconfig`，解除高德 SDK 二进制追踪，补充 `server/.env.example` 与中英双语部署说明。

### v3.6.0 (Build 41) — 2026-12-13
- 为静态回顾页面（活动列表、骑行详情、结算页与 7 套海报模板）以及 Web `/admin` 后台引入 `Figtree` + `PingFang SC` 字体级联与统一的字号阶梯。

### v3.5.2 (Build 40) — 2026-12-13
- 调整骑行详情页顶部总览卡片为左对齐双列网格（优先展示平均心率，无心率时自动由最高速度替补，避免出现孤立单格，移除峰值踏频）。
- 重新整理详情页纵向卡片顺序：`总览 → 骑行分析 → 心率（区间与曲线）→ 训练后恢复心率 → 速度 → 踏频 → 功率 → 档位与齿比 → 海拔 → 分段`。

### v3.5.1 (Build 39) — 2026-12-13
- 修复底部 TabBar 裁切问题，将骑行待命态操作区整合为统一的 24pt 圆角毛玻璃卡片。

### v3.5.0 (Build 38) — 2026-12-13
- 调整设置页、外接设备页与骑行底栏细节。
- 活动列表路线缩略图升级为 `crisp_v9` 速度渐变色阶缓存。
- 骑行结束后增加 4 分钟延迟自动复查，补全未及时同步的训练后恢复心率数据。

### v3.4.1 (Build 37) — 2026-12-13
- 更换蓝色系 App 图标。

### v3.4.0 (Build 36) — 2026-12-13
- 调整整体配色为浅灰/纯黑静默背景搭配运动蓝、活力绿与珊瑚红遥测色，区分心率、速度、功率、踏频和海拔五条曲线颜色。

### v3.3.0 (Build 35) — 2026-12-13
- 整体界面迁移到原生苹果黑白灰容器与分组列表样式（设置、外接设备、骑行主页、活动列表、详情页与裁剪页）。
- 分享海报工坊新增「白色路网」模板（共 7 套模板），按明暗风格隔离地图快照缓存，防止切换时串图。
- Web `/admin` 管理后台同步更新浅色/深色主题与图表配色。

### v3.2.0 (Build 34) — 2026-12-13
- 实时地图新增拖动后 5 秒自动吸回跟随状态，修复高德缩放级别与暂停态追踪问题。
- 优化客户端渲染与内存占用：实时轨迹分片冻结、地图隐藏时暂停渲染、图表搓擦改用 `.chartOverlay`、海报导出降采样并移至后台编码、缩略图快照引入 LRU 上限控制、BLE 帧解析零拷贝。
- 后端启用响应 GZip 压缩、`.json.gz` 轨迹直通返回、SQLite 建表与齿比解析缓存以及共享 `httpx.AsyncClient`。

### v3.1.0 (Build 31–32) — 2026-12-09 ~ 2026-12-10
- 修复首次启动串行权限引导与 Apple 健康授权反馈，支持在骑行进行中直接进入设置页。
- 重构外接设备总览页，将心率通道、踏频传感器与电子变速整合到同一入口，并增加导航栏快捷添加/更换菜单。
- 抽象统一蓝牙连接守卫与设备绑定编解码，对齐客户端与服务端的生理参数及运动阈值边界。

### v3.0.x 阶段更新（2026-11-29 ~ 2026-12-07）
- **Shimano Di2 电子变速**：支持 `0x2AC1` 实时前后档位记录、`0x2AC2` 左握把按键语音播报与控制、`0x2A19` 主电池直读、详情页齿比×踏频分布卡，以及同步到后端、骑行分析和 `/admin` 后台。
- **BLE CSC 踏频传感器**：接入标准蓝牙踏频与电量读取，新增 `0 RPM` 滑行功率归零门控、详情页踏频图表、裁剪重算、GPX `<gpxtpx:cad>` 扩展与 HealthKit 踏频同步。
- **分享海报工坊**：新增 6 套基础高清海报模板（航拍、午夜路网、纸白藏书票、几何赛道、骑行小票、照片封面）与 3x 导出器。
- **声音提示与云端语音**：升级可选云端神经网络语音播报（支持 CosyVoice v3-flash、本地固定短语缓存与超时快速回退本地 `AVSpeech`），修复锁屏后台音频播放问题。
- **骑行分析 v4**：改版为结构化结论与四段紧凑指标图卡，按用户分目录缓存，支持多平台 OpenAI 兼容模型与主备回退。
- **数据可靠性与防丢**：新增 SwiftData `V1 → V2` 轻量迁移，活动断点改用 15 秒元数据 + JSONL 追加写轨迹，修复隧道丢星、启动静止漂移与同步去重问题。

### v3.0.0 (Build 30) — 2026-11-29
- 完成基础版本基线：高德 3D / MapKit 双轨地图、卡尔曼速度滤波、气压计爬升与坡度、Martin 户外功率模型、Karvonen HRR 心率区间、Apple 健康双向同步、GPX 导出、灵动岛实时活动与 FastAPI 多用户隔离后端。

---

<a id="english"></a>

## English

### v3.6.1 (Build 42) — 2026-12-13 to 2026-12-14
- Switched live riding dashboards, metric grids, and Live Activities back to native Apple `SF Pro` tabular digits to prevent jitter and baseline shifts during 1Hz updates, while keeping `Figtree` + `PingFang SC` on history, detail, finish sheet, and poster screens.
- Refined the floating card on the live ride screen: removed redundant idle/riding status pills (kept yellow pill for paused state only), tightened the 3-column metric typography, and aligned the Start Ride button.
- Prepared open-source build setup: moved AMap key, sync URL/key, and Apple Team ID into gitignored `Config/Secrets.xcconfig`, untracked AMap SDK binaries, and added `server/.env.example` with bilingual setup guides.

### v3.6.0 (Build 41) — 2026-12-13
- Introduced the `Figtree` + `PingFang SC` font cascade and unified type scale across activity history, ride details, finish sheet, poster templates, and the `/admin` web UI.

### v3.5.2 (Build 40) — 2026-12-13
- Rebuilt the ride detail summary card into a left-aligned 2-column grid (prioritizes average heart rate with max speed fallback, avoids orphan cells, removes peak cadence).
- Reordered the detail page sections into: Summary -> Ride Analysis -> Heart Rate (zones + chart) -> Post-Workout Recovery -> Speed -> Cadence -> Power -> Gears & Ratio -> Elevation -> Splits.

### v3.5.1 (Build 39) — 2026-12-13
- Fixed tab bar clipping and consolidated the idle ride controls into a single 24pt rounded glass card.

### v3.5.0 (Build 38) — 2026-12-13
- Adjusted Settings, External Devices, and the ride control dock.
- Upgraded activity feed route thumbnails to the `crisp_v9` speed-colored cache.
- Added a delayed 4-minute recheck after rides finish to capture late-arriving post-workout recovery heart rate samples.

### v3.4.1 (Build 37) — 2026-12-13
- Updated the App Icon to a blue theme.

### v3.4.0 (Build 36) — 2026-12-13
- Refined the visual palette to quiet native gray/OLED black surfaces paired with vivid blue, green, and coral telemetry accents across all five chart channels.

### v3.3.0 (Build 35) — 2026-12-13
- Migrated screens to native iOS monochrome surfaces and `.insetGrouped` lists across Settings, External Devices, Live Ride, Activity Feed, Ride Detail, and Route Crop.
- Added the Light Road Network template to Poster Studio (7 templates total) with isolated map snapshot cache keys per map style.
- Updated the `/admin` web console light/dark themes and chart colors to match the iOS app.

### v3.2.0 (Build 34) — 2026-12-13
- Added 5-second auto-snap-back follow on the live map and fixed AMap zoom retention and pause tracking edge cases.
- Client performance and power improvements: chunked live polylines, rendering pause when hidden, `.chartOverlay` scrubbing, downsampled background PNG export for posters, LRU cap on route thumbnails, and zero-copy BLE payload parsing.
- Backend optimizations: GZip response middleware, direct `.json.gz` track passthrough, SQLite schema and gear-token caches, and shared `httpx.AsyncClient`.

### v3.1.0 (Build 31–32) — 2026-12-09 to 2026-12-10
- Fixed sequential first-launch permission prompts and Apple Health authorization feedback; allowed opening Settings during an active ride.
- Reorganized External Devices to group heart rate, cadence, and Di2 in one screen with a quick add/replace toolbar menu.
- Unified BLE connection guards and aligned physiology/motion thresholds between the iOS client and backend.

### v3.0.x Updates (2026-11-29 to 2026-12-07)
- **Shimano Di2 Integration**: Live `0x2AC1` front/rear gear telemetry, `0x2AC2` left hood button actions, `0x2A19` main battery monitoring, gear-ratio analytics card, plus backend sync and `/admin` visualization.
- **BLE CSC Cadence Sensor**: Standard BLE cadence and battery reads, `0 RPM` coasting power gating, cadence charts, crop recalculation, GPX cadence extension export, and HealthKit cadence sync.
- **Ride Poster Studio**: Added 6 initial poster templates and 3x PNG export.
- **Audio Cues & Neural TTS**: Added optional cloud TTS (CosyVoice v3-flash) with local phrase caching and fast `AVSpeech` fallback, plus lock-screen background audio fixes.
- **Ride Analysis v4**: Structured summary cards with compact metric charts, per-user disk caching, and multi-provider OpenAI-compatible LLM fallback.
- **Reliability & Data Safety**: Added SwiftData `V1 -> V2` lightweight migration, append-only JSONL ride checkpoints, tunnel GPS decay, startup drift protection, and sync deduplication.

### v3.0.0 (Build 30) — 2026-11-29
- Initial v3 baseline: AMap 3D / MapKit dual map engine, Kalman speed filter, barometric climb & grade, Martin outdoor power estimation, Karvonen HRR zones, two-way Apple Health sync, GPX export, Dynamic Island Live Activities, and multi-user FastAPI backend.
