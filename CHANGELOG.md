# Changelog

[中文](#中文) | [English](#english)

---

<a id="中文"></a>

## 中文

### v3.9.5 (Build 50) — 2027-01-02
- 加固 Open-Meteo 风况查询：统一按 UTC/GMT 对齐时间戳，正确处理近期预报与历史归档接口的截止边界，改用 `O(N log H)` 二分逐段匹配每小时风场，并新增 `< 8 km/h` 微风门控，避免无风天显示误导性的顺逆风占比。
- 骑行分析卡片顶部新增可选的单行天气/风况摘要（与现有 `v5` 报告结构向后兼容）；精简骑行分析系统提示词（缩短 `54%`），去掉重复罗列数据和空泛套话。
- 详情页海拔图恢复单色填充，拖动搓擦时过滤 `< 1.0%` 的平路坡度噪声（仅在明显坡度上显示「上坡 X.X%」/「下坡 X.X%」），并让爬坡列表标签更清晰易读。

### v3.9.4 (Build 49) — 2027-01-02
- 重做「外接设备」与「身体与车辆」设置页为原生 iOS 设置分组样式，并将 Di2 握把按键配置拆分为独立子页。
- 调优自动启停滞回与踏频联动（GPS 恢复抬高至 `7.8 km/h + 18 m`，`0 RPM` 时为 `9.5 km/h + 20 m`，`25 RPM` 持续 `1.5s` 快速恢复，红灯短停语音采用 `20s` 对称防抖），减少推车步行误恢复与停车响应拖沓。
- 修复训练后 3 分钟恢复心率的多项边界问题：将结束时间戳锚定在弹出结算页之前，跳过尾段已裁剪骑行的恢复心率查询，收紧 1 分钟回落窗口并保留心率反升的有符号展示，隐藏单点或过短跨度数据，同时统一 Apple 健康心率毛刺过滤与去重逻辑。
- 骑行分析升级至 `v5`：对齐界面去毛刺后的心率与最高速度口径，改用时间加权计算标准化功率与踏频分布，补齐完整的 5 区间 Karvonen 心率范围，改进爬坡与地形归类，明确区分估算功率与默认体重上下文；新增静默降级的 Open-Meteo 顺逆风分析与待命地图紧凑风况标签。
- 骑行详情海拔卡片新增 100m 平滑坡度（`%`）搓擦读数与自动爬坡识别；活动列表新增 `本周` / `本月` / `今年` 周期汇总、原生搜索及长按菜单（`生成海报`、`裁剪轨迹`、`导出 GPX`、`删除`）；待命态新增静默心率权限检查提示条。

### v3.9.3 (Build 48) — 2026-12-29
- 修复历史骑行报告在健康数据恢复检查或并发刷新后，可能卡在「分析生成中」状态的问题。
- 修复裁剪后的原生骑行在同步保护逻辑下被跳过上传的问题；完善上传取消时的清理流程、海报工坊错峰双指缩放与拖动时的手势跳变、SwiftData 损坏隔离顺序，以及语音播报结束后的音频会话退避去激活，确保背景音乐音量能正常恢复。
- 降低数小时锁屏骑行时的耗电、发热和闪存写入开销：后台与暂停时动态调整 GPS 精度，后台灵动岛更新节流至 18 秒，断点保存改为 30 秒周期并复用编码器，蓝牙重连改用间歇扫描，电量写入去重，回到前台解锁时在 GCJ-02 坐标转换前先对积压轨迹点降采样，手动暂停时同步暂停气压计，并用同步 `Mutex` 更新健康同步游标。
- 服务端、`/admin` 后台与构建整理：只读骑行详情改为快照读取，写入保护判断前移到临时文件落地之前，移除持锁 gzip 解压；预计算 Karvonen 心率区间边界，`/admin` 单条骑行变更改为按单用户增量拉取；移除 Widget 中未使用的 `224 KB` `Figtree` 字体副本，清理死代码，并补齐轻量化 GitHub Actions CI 检查。

### v3.9.2 (Build 47) — 2026-12-27
- 修复重新签名或更换 Bundle ID 后，Apple 健康重复导入可能覆盖原生骑行记录的问题：iOS 端会跳过本应用自身写入的记录，且不把原生骑行误判为待修复；服务端同步写入时也会阻止健康导入记录覆盖原生记录。
- 优化 iOS 详情页与 Web `/admin` 后台的心率曲线：改为均匀距离分桶与轻量高斯平滑，静止段不再出现密集竖线，并采用动态 Y 轴范围，峰谷走势更清晰、连续。
- 最高心率、平均心率与心率区间统计口径保持不变。

### v3.9.1 (Build 46) — 2026-12-26
- 修复 iOS 详情页与 Web `/admin` 后台心率曲线因整数采样平台产生的阶梯锯齿：展示层改为 `Double` 精度去阶梯、距离分桶均值与轻微平滑，曲线过渡更自然。
- 最高心率、平均心率与心率区间统计口径保持不变。

### v3.9.0 (Build 45) — 2026-12-26
- **数据同步、健康导出与指标精度**：
  - 修复了保存骑行时 Apple 健康踏频样本可能丢失的问题；崩溃恢复后继续骑行也能正确衔接之前的健康记录窗口。
  - 加强本地与云端同步、删除和切换备份码时的一致性，避免旧请求串号或已删除/忽略的记录复活；切换备份码改用页内表单与单层确认弹窗。
  - 离线功率、心率区间、峰值极速、海拔爬升与分段计算口径进一步对齐，减少停顿空档和毛刺对均值与极值的影响；飞轮速比推断覆盖全部常用快捷配置。
  - 裁剪路线改为两阶段原子写入，保存失败时自动回滚；持久化遇到损坏时按白名单隔离并展示恢复横幅，避免误删。
- **裁剪、海报、图表与列表体验**：
  - 路线裁剪换装单轨双滑块（绿色起点、红色终点），起终点大头针与被裁剪虚线显示更准确，加载期间不再闪现 `0.00`。
  - 分享海报数据选择器按当前模板上限实时限制已选项，并优化无 GPS 数据时三套模板的排版重排与照片取景稳定性。
  - 详情页图表搓擦浮标移至图表上方固定槽位，不再遮挡曲线峰值；新增可水平拖动查看的档位与齿比图，并为恢复心率图补齐 Y 轴刻度。
  - 活动列表路线缩略图升级至 `crisp_v10` 缓存，按容器真实宽高比 Retina 渲染；详情页展开顶栏四枚按钮视觉高度统一、标题居中，收起态平滑过渡。
- **日常可读性与交互细节**：
  - 调整浅色模式下的琥珀文字、踏频浅色阶和次级文本对比度，并将关键小图标的触控热区扩大到 `44×44pt` 以上；全屏码表暂停态增加顶部亮黄边条。
  - 补齐长按结束按钮的辅助功能操作、锁屏拖动收尾与骑行中蓝牙外设重连处理。
- **服务端与 `/admin` 后台**：
  - 轨迹 `.json.gz` 写入改为事务内原子替换，完善同步游标、时间戳合并与删除/忽略记录拦截；修复离线重算细节、GPX 解析防护与令牌吊销机制。
  - `/admin` 后台改用内联提示替换原生弹窗，图表支持按距离横轴查看，补充键盘可达性与主题色统一。

### v3.8.0 (Build 44) — 2026-12-15
- **骑行与界面交互优化**：
  - 结束并保存骑行（含崩溃热恢复直接保存）后，自动切至活动列表并直达新保存的骑行详情页。
  - 自动暂停（`.autoPaused`）状态下直接显示「继续」与「长按结束」按钮；锁屏态轻点顶部琥珀锁图标会触发轻触感并脉冲提示底部「长按解锁」。
  - 实时地图悬浮窗与全屏码表共享 `speedDisplayMode`（平均速度 / 实时速度）同步切换；实时地图 `3D` 按钮文案统一为 `3D`。
  - 待命快捷面板诚实展示心率授权就绪态，传感器行支持轻点直达「外接设备」；声音提示支持按需渐进披露，静音模式下绝不触发试听。
- **详情、列表、裁剪与海报工坊**：
  - 活动列表左滑删除与详情页菜单共用删除确认守卫；活动空态补充引导文案与「去骑行」快捷入口。
  - 骑行详情页展开态顶栏保留居中活动标题、`<` 返回与 `地图` 收起胶囊；内联标题编辑新增清空按钮并在编辑时自动抬升抽屉；无心率数据时省略空白心率列。
  - 结算页指标网格对齐详情页总览，顶部左侧为「返回」、右侧为「丢弃」；裁剪路线增加确认提示与成功触感反馈。
  - 分享海报工坊新增数据项 `已选 X / Y` 上限提示；照片封面模板空态仅在预览层显示可点「轻点选择照片」，导出成片时自动剔除。
- **设置、同步提示与全仓文案统一**：
  - 补齐定位拒权跳转系统设置、纯本地模式数据导入入口，以及外接设备页添加/更换拆分与骑行中不可改动的页脚提示；切换备份码采用空白初值，弹窗主确认按钮统一为运动蓝。
  - 区分离线 `网络未连接` 与服务端 `同步失败，请稍后重试` 错误提示；全仓统一 `bpm`、`kcal`、`km`、`累计爬升`、`最高速度`、`丢弃`、`蓝牙关闭`、`备份码`、`应用齿比` 等日常用语。

### v3.7.0 (Build 43) — 2026-12-15
- **iOS 骑行与传感器修复**：
  - 暂停或心率断流超时后不再把整段空档计入心率区间时长；崩溃恢复继续骑行时会保留此前累计的 HealthKit 千卡基数。
  - 修复 Shimano Di2 两字节报文长间隔重连后按键序号差值过大导致的无响应问题；重连已缓存的 BLE 踏频器时保留其协议校验状态。
  - 实时高德地图冻结的分段轨迹与描边统一插在当前尾段之下，避免折返路段遮挡高亮线；长按结束骑行改用 `@GestureState`，滑动或切后台会立即中断。
- **iOS 同步与健康导入修复**：
  - 骑行同步改为按用户世代串行排队，切换 `X-User-Id` 时会先等待上一轮同步彻底结束，防止旧账号数据写串；本地和服务端配置均按更新时间戳（LWW）合并，冷启动遇 5xx 错误不再用默认设置覆盖本地档案。
  - 裁剪后的骑行和删除记录会记录在按用户隔离的本地状态中，后续重新导入 Apple 健康时不会把已裁剪或已删的记录复活。
  - 遇到存储空间不足或数据保护锁等瞬时 SwiftData 错误时保留原库并弹出降级提示；缩短灵动岛续期阈值并防止海报导出过程中受设置变更影响。
- **后端与 `/admin` 管理后台**：
  - 启动时的历史数据检查改为后台非阻塞任务，接口请求加了流式请求体（64 MiB）与 gzip 解压（128 MiB）上限，输入严格拒绝 `NaN`/`Infinity`。
  - 同步游标放进 `BEGIN IMMEDIATE` 写事务内递增，避免并发上传漏拉；离线功率/NP/千卡重算会过滤 10–60 秒的红灯低速停顿。
  - `/admin` 后台补齐 `SameSite=Strict`、`ADMIN_SECURE_COOKIE`、CSRF 头与来源校验、服务端登出吊销及 `TRUSTED_PROXY_IPS` 反代配置，并修复自定义 2x 牙盘提交与异步切换骑行详情串台问题。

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

### v3.9.5 (Build 50) — 2027-01-02
- Hardened Open-Meteo wind lookups: normalized timestamps strictly to UTC/GMT, handled the boundary cutoff between recent forecast and archive endpoints, switched to `O(N log H)` per-segment hourly matching via binary search, and added a `< 8 km/h` calm-wind gate to avoid misleading headwind/tailwind percentages on calm days.
- Added an optional single-line weather/wind summary at the top of the ride analysis card (backwards-compatible with `v5` reports), and tightened the ride analysis prompt (`54%` shorter) to cut repeated stats and generic filler.
- Restored the single clean fill color on the elevation chart, filtered out sub-`1.0%` flat-road scrub grade noise (showing `"上坡 X.X%"` / `"下坡 X.X%"` only on meaningful grades), and made climb list labels clearer.

### v3.9.4 (Build 49) — 2027-01-02
- Redesigned the External Devices (`外接设备`) and Body & Bike (`身体与车辆`) settings screens into native iOS Settings layouts, including a dedicated Di2 hood-buttons sub-page.
- Tuned auto-pause hysteresis and cadence integration (`7.8 km/h + 18 m` GPS resume, `9.5 km/h + 20 m` at `0 RPM`, `25 RPM` for `1.5s` cadence fast-resume, and `20s` symmetric short-stop voice debounce) to reduce walking false-resumes and sluggish stops.
- Fixed 3-minute post-workout heart-rate recovery edge cases: anchored the finish timestamp before finish-sheet delay, skipped recovery queries for tail-cropped rides, tightened the 1-minute drop window with signed display when heart rate rises, hid single-sample or short-span stubs, and aligned HealthKit despiking and deduplication.
- Upgraded AI ride analysis to `v5`: aligned despiked heart rate and peak speed with the UI, switched to time-weighted NP and cadence distributions, included full 5-zone Karvonen BPM ranges, improved climb and terrain classification, added explicit estimated-power and default-weight context, integrated fail-silent Open-Meteo headwind/tailwind analysis, and added a compact standby map wind indicator.
- Added smoothed elevation grade (`%`) scrubbing and automatic climb detection to ride detail, a history period summary (`本周` / `本月` / `今年`) with native search and long-press row actions (`生成海报`, `裁剪轨迹`, `导出 GPX`, `删除`), and a silent standby heart-rate permission reminder bar.

### v3.9.3 (Build 48) — 2026-12-29
- Fixed historical ride AI reports getting stuck on `"分析生成中"` after HealthKit recovery checks or concurrent reloads.
- Fixed cropped native ride uploads being skipped by native-ride sync protection, hardened upload cancellation cleanup, fixed poster studio staggered pinch-and-drag gesture jumps, hardened SwiftData corruption quarantine ordering, and added audio session deactivation retry backoff so background music volume restores cleanly after voice cues.
- Reduced battery, thermal, and storage overhead during multi-hour screen-locked rides: dynamic GPS accuracy in background/pause states, 18s background Live Activity throttling, 30s checkpoints with a reused encoder, duty-cycled BLE reconnect scans, battery write deduplication, foreground unlock map backlog downsampling before GCJ-02 conversion, manual-pause altimeter pause, and synchronous `Mutex` HealthKit anchor updates.
- Backend, `/admin`, & build hygiene: switched read-only admin ride detail reads to snapshot queries, evaluated upsert guards before temp file staging and removed lock-held gzip decompression, precomputed Karvonen HR zone boundaries, switched single-ride admin refreshes to incremental single-user fetches, removed unused `224 KB` Widget `Figtree` font copies, cleaned dead code, and added lightweight GitHub Actions CI checks.

### v3.9.2 (Build 47) — 2026-12-27
- Prevented Apple Health re-imports from overwriting native rides after re-signing or bundle ID changes: the iOS app skips workouts written by its own base bundle identifier and avoids flagging native rides for repair, and the server blocks imported records from replacing native rides during sync.
- Updated heart-rate curves on both the iOS ride detail view and the Web `/admin` console to use uniform distance binning with light Gaussian smoothing and dynamic Y-axis scaling, keeping curves single-valued, smooth, and free of dense vertical spikes during stops.
- Peak heart rate, average heart rate, and heart-rate zone calculations remain unchanged.

### v3.9.1 (Build 46) — 2026-12-26
- Smoothed heart-rate chart curves on both the iOS ride detail view and Web `/admin` console by moving display processing to `Double` precision with plateau handling and distance-bucket averaging, removing visible staircase steps.
- Peak heart rate, average heart rate, and heart-rate zone calculations remain unchanged.

### v3.9.0 (Build 45) — 2026-12-26
- **Sync, Apple Health Export & Metric Accuracy**:
  - Fixed Apple Health cadence export so cycling cadence samples are preserved when saving a ride, and aligned HealthKit route windows when resuming from crash recovery.
  - Hardened local/cloud sync, deletion, and backup-code account switching so in-flight requests don't cross accounts or resurrect deleted/ignored rides; replaced chained alerts with an in-page form and single confirmation dialog when switching backup codes.
  - Aligned offline power, heart rate zone, peak speed, elevation, and split calculations to better filter pause gaps and spikes, and expanded cassette inference across all quick-select options.
  - Route cropping now writes tracks atomically with automatic rollback if saving fails; SwiftData store quarantine only triggers on explicit corruption errors and shows a recovery banner without discarding valid files.
- **Crop, Posters, Charts & Thumbnails**:
  - Replaced route crop handles with a single-track dual-thumb slider (green start, red end) with accurate start/end map pins, clearer dashed discarded segments, and no `0.00` flicker while loading.
  - Share Studio metric selection now enforces each template's maximum count immediately, improves layout spacing for zero-GPS rides across templates, and stabilizes photo framing and export cancellation.
  - Moved chart scrub readouts into a dedicated slot above the chart so they no longer cover peaks, made the gear-ratio chart scrubbable horizontally, and added a Y-axis scale to post-workout heart rate recovery.
  - Upgraded activity feed route thumbnails to the `crisp_v10` Retina cache matched to container aspect ratio; aligned the expanded detail header buttons and centered title with smoother collapse transitions.
- **Contrast, Layout & Accessibility**:
  - Improved daylight contrast for amber status text, low-cadence colors, and secondary labels, expanded key icon touch targets to at least `44×44pt`, and added a yellow top edge bar on the paused full-screen dashboard.
  - Added accessibility actions to the long-press finish button, cleaned up map gesture states when locking the screen mid-drag, and handled mid-ride sensor reconnects cleanly.
- **Server & `/admin` Console**:
  - Made `.json.gz` track writes atomic within transactions, tightened sync cursors, timestamp conflict handling, and deleted/ignored record guards, and hardened GPX parsing and token revocation.
  - Replaced browser popups in `/admin` with inline notices, added distance-axis chart support, and improved keyboard navigation and visual theme alignment.

### v3.8.0 (Build 44) — 2026-12-15
- **Live Ride & Controls**:
  - Saving a finished ride (including crash-recovery direct save) now switches to the Activities tab and opens the newly saved ride detail page.
  - `.autoPaused` now shows Resume and Long-Press Finish directly; tapping the amber lock badge while screen-locked triggers subtle haptics and pulses the bottom "Long-press to unlock" hint.
  - Shared `speedDisplayMode` (average vs. live speed) between the floating map card and the full-screen dashboard, and unified the map perspective button label to `3D`.
  - Standby quick panel reflects honest HealthKit heart rate readiness and links sensor rows straight to External Devices; voice cue settings expand progressively and never play previews while muted.
- **History, Details, Crop & Share Studio**:
  - Unified delete confirmation guards across activity swipe-to-delete and the detail menu; added an empty-state guide with a "Go Ride" shortcut.
  - Kept the centered ride title, `<` back button, and `Map` collapse pill in the expanded detail header; added a clear button and auto-sheet lift for inline title editing, and omitted empty heart rate columns when no HR samples exist.
  - Aligned the finish sheet metric grid with the detail overview (`Back` on the left, destructive `Discard` on the right), and added confirmation copy plus success haptics to route cropping.
  - Added an `Selected X / Y` metric counter and limit guard in Share Studio, and kept the tappable "Tap to select photo" prompt on the preview layer only so exported posters stay clean.
- **Settings, Sync Feedback & Copy Consistency**:
  - Added direct Settings deep-links when location permission is denied, an Apple Health import entry for local-only mode, separate add/replace menus for external devices with an in-ride footer note, blank initial input for switching backup codes, and `athleticBlue` primary dialog confirmations.
  - Separated offline `No network connection` from server `Sync failed, please retry later`, and standardized units/terms across the app (`bpm`, `kcal`, `km`, elevation gain, max speed, discard, Bluetooth off, backup code, apply gearing).

### v3.7.0 (Build 43) — 2026-12-15
- **iOS Ride & Sensor Fixes**:
  - Stopped counting pause/disconnect gaps into heart rate zone durations, and preserved prior HealthKit calorie offsets when resuming from crash recovery.
  - Fixed Shimano Di2 2-byte button frames getting stuck after large sequence jumps, and preserved protocol validation state when reusing connected BLE cadence sensors.
  - Kept frozen AMap route chunks and outlines strictly below the active tail polyline so out-and-back routes don't cover the active path; switched long-press finish to `@GestureState` so interruptions cancel cleanly.
- **iOS Sync & HealthKit Fixes**:
  - Serialized ride sync per user generation and drained active syncs before switching `X-User-Id` to avoid cross-account writes; enforced last-write-wins (LWW) timestamps on profile updates and prevented 5xx startup errors from overwriting local settings.
  - Tracked cropped rides and repair fingerprints per user so HealthKit re-imports won't overwrite trimmed tracks or resurrect deleted rides.
  - Preserved the existing SwiftData store with an in-memory fallback banner on transient errors (e.g. disk full or data protection lock), tightened Live Activity TTL renewal, and froze poster export settings during rendering.
- **Backend & `/admin` Console**:
  - Moved startup maintenance to a non-blocking background task, added streaming request body (64 MiB) and gzip decompression (128 MiB) limits, and rejected `NaN`/`Infinity` floats with 422 responses.
  - Moved sync cursor updates inside `BEGIN IMMEDIATE` write transactions to prevent missed pulls under concurrent uploads, and filtered 10–60s red-light stops out of offline power/NP/calorie recalculations.
  - Hardened `/admin` with `SameSite=Strict`, `ADMIN_SECURE_COOKIE`, CSRF header/origin checks, server-side logout revocation, and `TRUSTED_PROXY_IPS` support, and fixed custom 2x drivetrain saving and async detail selection races.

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
