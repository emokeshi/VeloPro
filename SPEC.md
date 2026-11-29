# VeloPro 架构与开发规范（SPEC）

## 1. 项目概述

**VeloPro** 是一款个人专用的原生 iOS 骑行码表应用，对标 Strava 骑行记录与数据分析核心能力，不包含任何社交功能。应用采用 **离线优先（Offline-First）** 架构，以本地 SwiftData 与本地轨迹切片文件作为主数据源，面向户外真机骑行场景设计，并预留个人服务器异步同步能力。

---

## 2. 硬件、系统与编译环境

| 项目 | 规范值 |
| --- | --- |
| 目标运行系统 | iOS 27.3（真机） |
| 最低部署版本 | iOS 27.0 |
| 开发工具与语言 | Xcode 27 / Swift 6.4 |
| UI 与数据框架 | SwiftUI、SwiftData、Swift Charts、MapKit |
| 传感器与健康框架 | CoreLocation、CoreMotion、HealthKit、AVFAudio |
| 并发编译配置 | `SWIFT_APPROACHABLE_CONCURRENCY = YES`、`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`、`SWIFT_UPCOMING_FEATURE_MEMBER_IMPORT_VISIBILITY = YES` |

### 并发与隔离规范

1. 项目启用了 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`，未显式标注隔离域的类型默认归属 `@MainActor`。
2. 所有纯值类型、传感器输出切片、持久化 DTO、文件读写存储体与网络请求负载（如 `TrackPoint`、`RideSettings`、`RideSyncStatus`、`RideState`、`HeartRateZone`、`RideUploadPayload`）必须显式标注 `nonisolated` 并遵循 `Sendable`、`Codable`，确保可在后台任务与传感器回调线程无跨 Actor 阻塞地编解码。
3. `@Observable` 实时视图状态（`LiveRideState`）与 SwiftData `@Model`（`RideRecord`）保持 `@MainActor` 隔离，直接驱动 SwiftUI 视图更新。
4. 遵守 SwiftUI 状态初始化规范：不在 `@State` 属性声明处与 `init` 中重复赋值；所有文件显式导入所用到的模块以适配 `MEMBER_IMPORT_VISIBILITY`。

---

## 3. 目录与模块划分

后续模块严格按照以下目录结构组织，当前阶段仅完成 `SPEC.md` 与 `VeloPro/Models/`：

```text
VeloPro/
├── SPEC.md                          # 本文档：架构、算法、UI 与文案红线
└── VeloPro/
    ├── VeloProApp.swift             # App 入口与 SwiftData ModelContainer 注册
    ├── ContentView.swift            # 根视图占位 / 主导航容器
    ├── Info.plist                   # 后台定位 (location) 与后台任务配置
    ├── VeloPro.entitlements         # HealthKit 权限声明
    ├── Models/                      # 核心数据模型、状态模型与服务协议
    │   ├── RideSettings.swift       # 用户骑行物理参数、阈值与服务器预留配置
    │   ├── TrackPoint.swift         # 每秒轨迹切片模型（Codable / Sendable）
    │   ├── RideRecord.swift         # SwiftData 单次骑行汇总模型与轨迹文件存储约定
    │   └── LiveRideState.swift      # 实时码表 @Observable 状态、状态机枚举、同步 DTO 与服务协议
    ├── Services/                    # [后续阶段] 定位、气压计、HealthKit、语音、GPX、同步实现
    ├── ViewModels/                  # [后续阶段] 骑行协调器、功率/爬升计算引擎、历史详情协调器
    └── Views/                       # [后续阶段] 码表大字屏、实时地图、历史列表、Charts 详情页、设置页
```

---

## 4. 核心业务与算法规范

### 4.1 定位与海拔引擎（CoreLocation + CoreMotion）

1. **高精度定位配置**：
   - 使用 `CLLocationManager` 配置 `desiredAccuracy = kCLLocationAccuracyBestForNavigation`、`activityType = .fitness`、`distanceFilter = kCLDistanceFilterNone`、`allowsBackgroundLocationUpdates = true`、`pausesLocationUpdatesAutomatically = false`、`showsBackgroundLocationIndicator = true`，充分利用 iPhone 硬件内置的 GPS + 北斗多星双频融合引擎。
   - 结合 `CLBackgroundActivitySession` 确保锁屏与后台骑行不中断定位。
   - `LocationTelemetrySample` 携带 `verticalAccuracy`（默认 `-1`）以支撑气压计高置信度海拔锚定判断。
2. **脏点过滤与速度平滑**：
   - **无效点剔除**：丢弃时间戳过期超过 `5.0 s` 的点；丢弃 `horizontalAccuracy < 0` 或 `horizontalAccuracy > 20.0` 米的定位点；丢弃时间戳非单调递增（`dt <= 0`）的点；丢弃瞬时多普勒速度或两点间推算速度超过合理骑行上限（`> 35 m/s` 即 `126 km/h`）以及异常飙升的跳变漂移点。
   - **速度平滑与有效里程**：优先参考硬件多普勒瞬时速度（`location.speed >= 0`），结合位移差分兜底，采用时间常数约为 `2.5s ~ 3.0s` 的指数移动平均（EMA）做平滑输出，避免码表瞬时速度数字剧烈抖动；静止微抖位移不计入累计里程。
3. **气压计爬升与实时坡度（`CMAltimeter`）**：
   - 设备支持气压计（`CMAltimeter.isRelativeAltitudeAvailable()`）时：使用首个高置信度 GPS 海拔（`verticalAccuracy > 0 && verticalAccuracy <= 15`）作为基准海拔，随后用气压计 `relativeAltitude` 增量计算平滑精确的实时海拔；不支持时降级为滤波后的 GPS 海拔。
   - **爬升去抖**：采用滞回算法（默认滞回阈值 `1.8 m`，处于 `1.5 ~ 2.0 m` 区间），仅当累计变化突破滞回死区时计入 `totalElevationGain`（正向）或 `totalElevationLoss`（负向），消除迎面阵风或静止引起的气压微幅漂移。
   - **实时坡度（Grade %）**：基于最近 `25 ~ 35 m`（默认 `30 m`）水平骑行距离滑动窗口内的海拔差 $\Delta h$ 与水平距离 $\Delta d$ 计算：
     $$\text{Grade (\%)} = \text{clamp}\left(\frac{\Delta h}{\Delta d} \times 100,\ -30.0,\ +30.0\right)$$
     当车辆低速或样本覆盖距离不足 `15 m` 时输出 `0%`。

### 4.2 心率与体能训练接入（HealthKit + AirPods Pro 3）

1. **会话模式**：
   - 使用 `HKWorkoutSession` 与 `HKLiveWorkoutBuilder`，配置 `HKWorkoutConfiguration` 为 `activityType = .cycling`、`locationType = .outdoor`。
   - 实时采集 `HKQuantityType(.heartRate)`（面向 AirPods Pro 3 耳机心率与 Apple Watch/蓝牙心率数据源）与 `HKQuantityType(.activeEnergyBurned)`。
2. **权限降级策略**：
   - 骑行前请求 HealthKit 读写授权（心率、活跃能量、骑行体能训练、体能训练路线 `HKWorkoutRouteType`）。
   - 若用户未佩戴心率耳机或拒绝心率读取，心率字段保持 `nil`，不得阻塞定位与骑行记录；热量消耗自动切换至功率做功估算兜底。
3. **Apple 健康路线写入**：
   - 骑行结束且用户保存记录后，通过 `HKWorkoutRouteBuilder` 批量插入有效 `CLLocation` 序列并关联至已完成保存的 `HKWorkout`，保存生成的 `healthKitWorkoutUUID`。

### 4.3 骑行核心计算与状态机

#### 双时间轴定义

- **总时间（Elapsed Time）**：从点击“开始”到“结束”的完整墙钟时间（含手动暂停与自动暂停时段）。
- **移动时间（Moving Time）**：仅在状态处于 `riding` 时累计的时间，与暂停时段严格隔离。
- **移动均速（Average Moving Speed）**：
  $$v_{\text{avg}} = \begin{cases} \dfrac{\text{totalDistance}}{\text{movingTime}}, & \text{movingTime} > 0 \\ 0, & \text{otherwise} \end{cases}$$

#### 自动启停状态机（Auto-Pause）

状态枚举 `RideState`：`idle`、`riding`、`autoPaused`、`manualPaused`、`finished`。

```text
[idle] ──(用户开始)──> [riding]
                         │  ▲
   ┌─────────────────────┘  └─────────────────────┐
   ▼ (用户手动暂停)                                  │ (用户手动继续)
[manualPaused] ───────────────────────────────────┘
   │                                              ▲
   │ (用户长按结束)                                  │
   ▼                                              │
[finished] <──(用户长按结束)── [autoPaused] <──────┤
                                 │                │
     触发自动暂停：                 └────────────────┘
     连续 >= autoPauseDelaySeconds (默认 3s)
     平滑速度 < autoPauseSpeedThreshold (默认 3.0 km/h)
     -> 记录停车锚点 anchorLocation

     触发自动恢复：
     平滑速度 >= autoResumeSpeedThreshold (默认 5.0 km/h)
     且距 anchorLocation >= autoResumeDistanceMeters (默认 12.0 m)
```

- 仅当 `RideSettings.isAutoPauseEnabled == true` 且当前处于 `riding` / `autoPaused` 时参与自动启停判定；处于 `manualPaused` 时绝不被速度变化自动恢复。
- 进入 `autoPaused` 或从 `autoPaused` 恢复至 `riding` 时，若 `RideSettings.isVoiceAnnouncementEnabled == true`，调用语音服务播报 2~4 字短指令（“已暂停”、“继续骑行”）。

#### 实时物理功率与热量模型

在无外接功率计的场景下，基于牛顿力学稳态骑行功率模型估算瞬时功率 $P$（单位：W）：

- 设总质量 $m = m_{\text{rider}} + m_{\text{bike}}$（kg），重力加速度 $g = 9.80665\,\text{m/s}^2$，空气密度 $\rho = 1.225\,\text{kg/m}^3$（后续可按海拔微调），坡度角 $\theta = \arctan(\text{grade} / 100)$，速度 $v$（m/s，仅在 `riding` 状态计算）：
  1. **重力爬升功率**：$P_{\text{gravity}} = m \cdot g \cdot \sin(\theta) \cdot v$
  2. **滚动阻力功率**：$P_{\text{rolling}} = C_{rr} \cdot m \cdot g \cdot \cos(\theta) \cdot v$
  3. **空气动力学风阻功率**：$P_{\text{aero}} = 0.5 \cdot \rho \cdot C_d A \cdot v^3$
  4. **传动损耗校正（可选系数 $\eta \approx 0.97$）与非负截断**：
     $$P_{\text{est}} = \max\left(0,\ \frac{P_{\text{gravity}} + P_{\text{rolling}} + P_{\text{aero}}}{0.97}\right)$$
- **活跃千卡估算（兜底）**：当 HealthKit 未返回有效实时活跃千卡时，按机械功与人体代谢效率（约 `24%`，即 $1\,\text{kJ}$ 机械功 $\approx 1\,\text{kcal}$ 代谢消耗的工程近似）累加：
  $$\Delta E_{\text{kcal}} = \frac{P_{\text{est}} \cdot \Delta t}{1000}$$

#### 心率加权平均与 Z1~Z5 区间分布

- **时间加权平均心率**：记录每个有效心率采样区间 $\Delta t_i$，累计 $\sum (\text{HR}_i \cdot \Delta t_i)$ 与有效心率总时长 $\sum \Delta t_i$，避免变采样率导致的均值偏差。
- **Z1~Z5 区间划分**（基于 `RideSettings.maxHeartRate` 百分比）：
  - **Z1（恢复区）**：$< 60\%$ `maxHR`
  - **Z2（有氧耐力区）**：$60\% \sim 70\%$ `maxHR`
  - **Z3（节奏区）**：$70\% \sim 80\%$ `maxHR`
  - **Z4（乳酸阈值区）**：$80\% \sim 90\%$ `maxHR`
  - **Z5（最大摄氧区）**：$\ge 90\%$ `maxHR`
- 耗时分布持久化为字典 `heartRateZoneSeconds: [String: TimeInterval]`（键为 `"Z1"` 至 `"Z5"`），保证 SwiftData 与 JSON 序列化结构稳定。

### 4.4 图表、地图与数据导出

1. **实时码表与地图**：
   - 码表主屏显示核心实时指标与状态控制条，支持切换/分栏查看 MapKit 实时轨迹（`Map` + `MapPolyline`）。
2. **历史详情页（Swift Charts）**：
   - 复刻 Strava 风格多图层剖面图：底层为中性灰海拔剖面 `AreaMark`，上层叠加可切换的单一指标 `LineMark`（速度 / 心率 / 估算功率）。
   - 支持手势横向滑动（`chartXSelection` / 拖拽手势）实时定位单个轨迹点，同步刷新悬浮读数面板与地图上的对应位置标记。
   - 心率区间分布采用横向或纵向 `BarMark` 柱状图展示各区间耗时与占比。
3. **GPX 导出**：
   - 生成符合 GPX 1.1 规范的 `.gpx` 文件，包含 `<metadata>`、`<trk><trkseg><trkpt lat="..." lon="...">`、`ele`、`time`（ISO 8601 UTC）以及 `<extensions>` 中的心率 `<gpxtpx:hr>` 与估算功率字段。

### 4.5 离线优先持久化与云端同步预留

1. **冷热分离存储（禁止大数组入主表）**：
   - `RideRecord`（SwiftData）仅存储单次骑行元数据、聚合统计指标、区间耗时字典、相对轨迹文件路径及同步状态。
   - 每秒轨迹切片 `[TrackPoint]`（单次长途骑行可达数万点）不直接平铺存入 SwiftData 表中，而是通过 `RideTrackStore` 序列化保存至沙盒目录：
     `Application Support/VeloPro/Tracks/<rideID>.json`（使用 `.atomic` 原子写入；`RideRecord` 仅保存相对路径 `Tracks/<rideID>.json`，避免沙盒容器路径变更失效）。
2. **幂等云端同步契约**：
   - 每条 `RideRecord` 维护 `syncStatus`（`localOnly`、`pendingUpload`、`synced`、`failed`，默认 `pendingUpload`）、`serverId: String?`、`updatedAt: Date`、`syncedAt: Date?`。
   - 未来上传至个人服务器时，构建 `RideUploadPayload`（汇总统计 + `[TrackPoint]`），以本地 `id: UUID` 作为幂等键（请求头或主键），防止弱网重试导致的重复入库。
   - 当前阶段仅定义模型、协议（`RideSyncServiceProtocol`）与设置预留项（`serverBaseURL`、`enableAutoSync`），**不发起任何实际网络请求**。

---

## 5. UI 与文案“去 AI 味”硬性红线

所有后续界面开发与交互文案必须严格遵守本节规范，违反任意一条视为不合规代码。

### 5.1 视觉风格定位

对标 **Strava**、**Apple 体能训练（Fitness）** 与专业硬件码表（**Wahoo / Garmin**）的克制、高对比工业工具美学。界面为骑行者服务，优先保证强光、颠簸环境下的瞬间可读性。

### 5.2 UI 硬性禁令

1. **禁止廉价装饰**：严禁使用蓝紫/霓虹渐变背景、发光边框、过度毛玻璃叠加（`ultraThinMaterial` 滥用）以及冗余装饰性阴影。
2. **禁止 Emoji**：严禁在任何界面文字、标签、标题、按钮、弹窗、通知或空状态中使用 Emoji；图标仅限克制的原生 SF Symbols（优先使用单色或层级清晰的线框/填充符号）。
3. **高密度码表网格**：码表主界面采用高对比度网格与 `0.5pt` 细分割线组织数据单元，最大化核心数字的可视面积，严禁堆砌浪费屏幕空间的圆角大卡片。
4. **强制等宽数字**：所有实时变化或对齐展示的数值（速度、时间、心率、功率、里程、坡度、爬升）必须强制使用 `.monospacedDigit()`，防止数字刷新时发生横向跳动。

### 5.3 文案硬性禁令

1. **极简工具中文**：全部使用地道、极简、克制的中文工具软件文案。
   - 允许示例：`开始`、`暂停`、`继续`、`长按结束`、`自动暂停`、`估算功率`、`移动均速`、`累计爬升`、`上午骑行`、`夜骑`、`已保存`、`导出 GPX`。
2. **禁止营销腔与 AI 套话**：严禁出现任何营销词汇、鸡汤鼓励语、拟人化或客服式冗长提示。
   - 禁用示例：`智能赋能`、`AI 预测`、`开启精彩骑行之旅`、`系统已为您检测到……`、`太棒了，继续加油！`、`贴心守护您的每一次出发`。
3. **语音播报规范**：播报提示仅限 2~4 字短指令，禁止完整长句。
   - 规范示例：`已暂停`、`继续骑行`、`骑行开始`、`骑行结束`。

---

## 6. 里程碑规划

- **Phase 1（当前阶段）**：确立 `SPEC.md`、创建 `Models/` 核心数据模型与协议、配置 SwiftData `ModelContainer` 并验证零报错编译。
- **Phase 2**：实现定位滤波、气压计爬升/坡度引擎、物理功率计算器、Auto-Pause 滞回状态机与语音播报服务。
- **Phase 3**：接入 HealthKit 室外骑行会话（AirPods Pro 3 心率与能量采集）及 `HKWorkoutRouteBuilder` 路线写入。
- **Phase 4**：构建高对比工业风实时码表大字屏与 MapKit 实时轨迹页面。
- **Phase 5**：实现历史骑行列表、Swift Charts Strava 风格交互详情页及标准 `.gpx` 导出。
- **Phase 6**：接入个人服务器 REST API 离线队列异步同步。
