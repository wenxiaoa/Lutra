<div align="center">
  <img src="Resources/LutraLogo.png" width="136" height="136" alt="Lutra Icon" />
  <h1>Lutra</h1>
  <p><strong>原生 macOS 液态玻璃流媒体私人影院播放器 · Native Liquid Glass Cinema Player for Emby</strong></p>
  <p>
    <img src="https://img.shields.io/badge/Version-v1.4.1-white?style=flat-square" alt="v1.4.1" />
    <img src="https://img.shields.io/badge/Platform-macOS%2026%2B%20%7C%20tvOS%2026%2B-white?style=flat-square&logo=apple" alt="macOS 26+ | tvOS 26+" />
    <img src="https://img.shields.io/badge/Swift-5.10%20%2F%206-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
    <img src="https://img.shields.io/badge/Engine-Metal%20%2B%20libplacebo%2016--bit%20EDR-000000?style=flat-square" alt="Engine" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="License" />
  </p>
</div>

---

**Lutra**（取自海獭拉丁学名 *Lutra*）是一款专为 **macOS（Apple Silicon）** 原生打造的极简、纯净、高性能 Emby 媒体服务器客户端。

摒弃传统臃肿的多色网页套壳与繁杂侧边栏，Lutra 采用纯粹的 **Apple TV 级单色黑曜石暗场 + macOS 原生 Solarium 液态玻璃（Liquid Glass）** 设计语言，融合 `libmpv` VideoToolbox 16-bit 浮点 HDR/EDR 全格式硬件解码与 SwiftUI 原生同源字幕渲染管线，为 4K 原盘直连（Direct Play）与沉浸追剧而生。

---

## 核心特性 · Highlights

### 1. 纯粹 Apple 原生液态玻璃美学与 0.05s 秒开体验
- **无侧边栏全画布沉浸架构**：居中悬浮顶部液态玻璃胶囊导航栏（`首页 · 搜索 · 个人收藏 · 设置`），完美融合 macOS 窗口红黄绿交通灯与全屏无界视口。
- **本地 SWR 瞬时快照秒开（Stale-While-Revalidate）**：冷启动 **15 毫秒内瞬时呈现完整海报墙与继续观看进度**，后台静默并发刷新最新入库内容，彻底告别首屏骨架等待。
- **无限循环双指滑动海报巨幕（Hero Showcase）**：触控板双指顺滑翻页，支持透明片名 Logo、景深遮罩与双层像素裁切对比度进度按钮。
- **演职人员作品集与电影合集（BoxSet）穿透**：点击详情页任意导演或演员头像即可一键浏览其馆藏全部电影与剧集；点开系列电影合集自动按上映年份展示合集海报墙并支持顺序连播；非销毁式分层导航栈确保从详情页或播放器返回媒体库时 **0ms 原地保留原本的海报滚动位置**（支持 `Esc`、`⌘ + [` 与鼠标侧键返回）。
- **零跳动搜索与分组式个人收藏**：搜索框全局居中锁定零位移，进入自动弹出输入光标并附带最近搜索胶囊；个人收藏默认按「电影 · 剧集 · 剧集单集」分栏分组清晰呈现。

### 2. 原生 Metal + `libplacebo` 16-bit 浮点 HDR/EDR 渲染管线（Direct Play First）
- **Apple 原生 `CAMetalLayer` + `MoltenVK` + `libplacebo` (`vo=gpu-next`) 旗舰渲染架构**：全面告别已废弃的 `CAOpenGLLayer`，采用零拷贝 `VK_EXT_metal_objects` + `ExtendedLinearSRGB RGBA16Float` 原生 Metal 管线，完整支持**单层杜比视界（Dolby Vision Profile 5 / Profile 8）动态 RPU 色彩空间重塑**（彻底根治 P5 杜比视界偏紫偏绿问题），并启用 `spline36` 高阶亮度/色度放大与 `spline` 动态峰值色调映射。
- **晚高峰抗卡顿大内存单流顺序预读缓冲（`256 MB / 1 GB / 2 GB`）**：针对跨境网络晚高峰瞬时波动，内置严格遵守单连接 1 路并发规范的可选大内存顺序预读档位（默认 `1 GB`，支持实时切换至 `2 GB`），配合底层 `stream-lavf-o` 流级断流自动重连与主备线路切换，零封号风险熨平网络抖动。
- **可选 Apple 原生 `AVPlayer` 内核**：一键切换系统原生播放管线，支持隔空播放（AirPlay）。

### 3. 影院级播放交互、置顶小窗（PiP）与系统生态深度联动
- **双擎智能字幕渲染（ASS 原版特效 + 极简重排自动记忆）**：`.ass / .ssa` 特效字幕默认启用 `libmpv (libass)` 原版矢量特效直出（完美呈现字幕组台标、贴字定位与双语排版，内置 macOS 苹方字体保底），并支持一键切换为 **`极简重排`**（AST 级剥离 `\p1` 矢量绘图代码与残损标签、分离 `\an8` 顶部注释并联动底部控制舱弹簧平滑托举），自动全局记忆上一次选择的模式。
- **内置多源免配置在线搜字幕（Online Subtitle Search）**：支持在播放页（快捷键 `S` 或字幕菜单）与影片详情页一键并发检索**云端智能片源库、OpenSubtitles 全球库、Emby 服务端远程插件及可选伪射手网（Assrt）源**；自动完成片长吻合度排序、ZIP 解包及 `GB18030 / Big5 / UTF-16 -> UTF-8` 零乱码转码，并按影片自动持久化记忆已挂载字幕。
- **进度条画面缩略图预览（Trickplay / BIF）与智能跳片头片尾**：悬停或拖拽进度条自动解析服务端 BIF 雪碧图与章节预览卡片并标出章节刻度锚点；支持识别 Emby `IntroStart / IntroEnd / CreditsStart` 标记及自定义记忆单部剧集的固定片头/片尾时长与自动跳过；按剧集（`SeriesId`）跨会话自动记忆播放倍速、音轨/字幕语言与时间轴偏移，且从首页/搜索/收藏直点单集播放时自动补全同季选集队列。
- **全桌面置顶悬浮小窗（Always-on-Top Mini Player）**：播放页支持一键（或按 `P` 键）缩入右下角 `16:9` 无边框全桌面置顶小窗，支持跨桌面空间一边追剧一边写代码或回消息。
- **macOS 原生媒体中心联动**：完整接入 `MPNowPlayingInfoCenter` 与 `MPRemoteCommandCenter`——原生支持 **AirPods 捏合/摘下耳机控制**、Mac 键盘顶排物理媒体键（`F7 / F8 / F9` 切集）以及系统控制中心封面与进度条拖拽。
- **全场景防呆守护**：
  - 播放期间自动持有系统 `IOKit` 防休眠电源锁，全程免碰键鼠绝不自动锁屏；
  - 播放途中直接按 `⌘ + Q` 退出应用时自动拦截并完成最终观看进度同步与 `libmpv` 安全销毁，绝不丢失最后观看记录；
  - 进入 4K 播放自动释放非活跃海报解码位图内存，退出毫秒级恢复。

### 4. 硬件级安全与隐私隔离
- **macOS Keychain 系统钥匙串加密**：所有服务器 `AccessToken` 均通过 `Security.framework` 硬件级加密存储于 macOS 钥匙串，`UserDefaults` 配置文件零明文凭证残留（支持旧版平滑自动迁移）。
- **ATS 传输安全与 302 跨域鉴权头隔离**：公网域名默认走 HTTPS/TLS 校验（仅局域网地址放行本地 HTTP）；请求外部对象存储或跨源/HTTPS 降级重定向时，自动剥离 `X-Emby-Token`、`X-Emby-Authorization`、`Authorization`、`Cookie` 与 `Proxy-Authorization` 请求头并对异常日志全链路脱敏。

---

## 快捷键与手势一览 · Shortcuts & Gestures

| 快捷键 / 手势 | 功能说明 |
| :--- | :--- |
| `Space` / 单击画面 | 播放 / 暂停（单击画面可显隐沉浸控制栏） |
| `←` / `→`（单击） | 快退 10 秒 / 快进 10 秒 |
| `→`（长按不放） | 临时 `2.0x` 倍速快进（松手自动恢复原倍速） |
| 触控板双指上下滑动 / `↑` `↓` | 平滑无级调节播放器音量（最高 `130%` 增益，附悬浮音量胶囊提示） |
| `P` | 进入 / 退出全桌面置顶悬浮小窗（Mini Player PiP） |
| `M` | 一键静音 / 恢复静音前音量 |
| `C` | 循环切换当前片源字幕轨（并自动按剧集记忆） |
| `,` / `.` | 暂停并逐帧后退 / 逐帧前进 |
| `S` | 播放页打开 / 关闭「在线搜索字幕」悬浮面板 |
| `Z` / `X`（加 `Shift` 步进 `0.5s`） | 实时微调字幕时间轴同步（`-0.1s` / `+0.1s`） |
| `F` / 双击画面 | 进入 / 退出 macOS 原生全屏 |
| `Esc` / `⌘ + [` / 鼠标侧键 | 退出小窗 / 退出全屏 / 保存进度并返回上一级（0ms 保留原列表滚动位置） |
| `F7` / `F8` / `F9` / AirPods | 快退 / 播放暂停 / 直接跳至下一集 |
| `⌘ + F` | 快速跳转全局媒体库搜索并自动聚焦输入框 |
| `⌘ + R` | 刷新首页与片库最新内容 |

---

## 安装说明 · Installation

### 从源码编译并安装（推荐）

当前开发主线版本为 **v1.4.1（Build 23）**，按本地直接安装方式发布，不提供预编译 `.dmg` 安装包。请使用以下命令从 `main` 分支构建并安装。

环境要求：Apple Silicon Mac（`arm64`）、支持 macOS 26 SDK 的 Xcode 工具链、Swift 5.10+、Homebrew `mpv` / `molten-vk` / `meson` / `ninja` / `pkgconf`。

> **最低系统版本说明**：Lutra 主程序与 `Info.plist` `LSMinimumSystemVersion` 保持声明为 `macOS 26.0`；但在 macOS 27.x 构建机上由 Homebrew 打包的动态库（`minos=27.0 / 27.2`）可能高于 `26.0`。`bundle.sh` 会在打包时自动审计并打印警告（可通过 `LUTRA_STRICT_MINOS=1` 强制拦截），若需严格在 macOS 26.0 实机运行，请在 macOS 26.0 环境或以 `26.0` 为目标重新编译依赖库。

```zsh
# 1. 安装编译期依赖
brew install mpv molten-vk meson ninja pkgconf

# 2. 克隆仓库并运行回归测试 / 一键构建自包含 App 并直接安装到 /Applications/Lutra.app（默认不生成 DMG）
git clone https://github.com/wenxiaoa/Lutra.git
cd Lutra
swift test
./bundle.sh
```
编译产物将自动生成在 `dist/Lutra.app` 并直接安装到 `/Applications/Lutra.app`（已有同名应用时将替换）。默认不生成 `.dmg`；如需仅构建而不安装，可运行 `INSTALL_APP=0 ./bundle.sh`；确需生成本地安装包，可运行 `INSTALL_APP=0 BUILD_DMG=1 ./bundle.sh`。

---

## 项目结构 · Architecture

```text
Lutra/
├── Package.swift                 # SwiftPM 工程定义 (macOS 26 Solarium SDK)
├── bundle.sh                     # 一键 Release 编译 + 动态库闭包内嵌 + 签名 + 直装 /Applications（可选 BUILD_DMG=1）
├── Resources/
│   ├── LutraMasterIcon.png       # 极简主义播放标识高清母版图标
│   └── LutraLogo.png             # 透明通道 Squircle 应用图标
├── Scripts/
│   ├── GenerateIcon.swift        # 原生 CoreGraphics 全分辨率 Retina .iconset 生成器
│   └── BundleDylibs.py           # Mach-O 动态库递归闭包收集与 @rpath 重写校验器
└── Sources/
    ├── CMPV/                     # libmpv C/ObjC 桥接模块与 16-bit Float EDR 硬件渲染层 (CMPVRenderBridge)
    └── Lutra/
        ├── LutraApp.swift        # 应用入口、无边框标题栏配置与 Cmd+Q 进度防丢拦截钩子
        ├── Models/               # 弹性 JSON 解码模型、本地 SWR 快照模型与导航栈路由
        ├── Services/             # Emby API 引擎、Keychain 钥匙串加密、NowPlaying 媒体中心与图片缓存管线
        └── Views/                # 液态玻璃组件库、无限轮播首页、影人作品集、详情页与 CinemaPlayerView 播放器
```

---

## 版本演进 · Changelog

- **v1.4.1**：独立复核可靠性与细节修复版（`VERSION = 1.4.1 / Build 23`）——① **完整首页刷新分栏保护与代际守卫（P1-01）**：抽离共享 `mergeContinueWatchingRails` 由 `fetchHomeContent` 与 `refreshContinueWatchingAfterPlayback` 共用，新增 `homeFetchGeneration` 防慢请求覆写新结果；Resume / NextUp / Views / 各片库货架 / 兜底最新列表均按成功态独立合并，全失败不覆盖磁盘快照，成功空结果仍正常清空；② **收藏读写版本保护（P1-02）**：`fetchAllFavoritesResult` 记录读起点 `favoriteMutationVersion` 与全量读序号，合并时保留期间新收藏/取消及在途条目并丢弃过期全量 `GET`；③ **收藏并发回包单调确认（P1-03）**：新增 `latestConfirmedFavoriteSeq`，晚到的旧成功 `POST` 不再覆写基线或复活已取消收藏；④ **字幕简繁变体优先级（P2-01）**：`SubtitleSelectionPolicy` 拆分简体/繁体/通用中文并新增 `bestExternalSubtitleIndex`，双端外挂字幕严格优先匹配所选文字变体（缺失时再兜底）；⑤ **容器不可直播守卫（P2-02）**：新增 `EmbyItem.isDirectlyPlayable`，双端卡片、右键播放及 Apple TV 遥控器 `Play/Pause` 遇到剧集/季/合集（`BoxSet`）统一进入详情页；⑥ **同进程 `libmpv` 基准升级**：`Scripts/BenchmarkLutra.sh` 改为单 `mpv_handle` 10 次连续 `loadfile/stop` RSS 探针、强校验断流重试成功，默认不启停运行中的 `Lutra.app`（`BENCH_LAUNCH_APP=1` 开启）。

- **v1.4.0**：工程健康度、可靠性与体验综合加固版（`VERSION = 1.4.0 / Build 22`）——① **数据可信度与弱网保护（Track A）**：`LocalPlaybackSnapshot` 新增 `actionSeq` 序号并抽离 `WatchedStateLedger`，已确认的整季/单集操作自动清除旧快照且禁止回滚恢复过期进度；续看刷新改为独立判断 Resume / NextUp 成功状态（HTTP 503 不再抹除本地有效行）；收藏接口新增 `fetchAllFavoritesResult` 与 `IsPlayed/IsUnplayed` 服务端筛选+分页（最高 6,000 条）且失败绝不清空既有缓存；双端片库抽离 `LibraryQueryPaginationState`，切换筛选立即隔离旧列表；② **架构治理与严格并发清零（Track C）**：抽离跨端 `PlaybackSessionCoordinator`，消除全仓 47 条 `-strict-concurrency=complete` 诊断至 0 警告，新增 `.github/workflows/test-macos.yml` CI 并清理 `deploy/watch_atv.sh` 本机路径；③ **双端体验精修（Track D）**：Apple TV 卡片支持物理遥控器播放/暂停键直接起播、补齐货架稳定 `id` 与退出播放无损刷新；macOS 外挂字幕统一接入 `SubtitleSelectionPolicy` 并确保 tvOS 仅显式默认本地字幕覆盖偏好语言；④ **可复现性能基线（Track B）**：新增 `Scripts/BenchmarkLutra.sh`（合成 4K HEVC+ASS 测 TTFF、10 次快切 RSS 与断流恢复）及 `PerformanceBaselineTests`（1,000 条收藏与 200 张封面解码基线）。

- **v1.3.6**：定向并发状态机与切源停报修复版（`VERSION = 1.3.6 / Build 21`）——① **整季与单集并发状态收口（P1-01）**：为已看状态建立无锁已确认基线（`confirmedPlayedBaseline` / `inFlightPlayedCount` / `latestConfirmedPlayedSeq` / `latestFailedPlayedSeq`）与季-集映射表，逐集补发 `await` 返回后二次核对操作序号，任意单集成功/失败回滚及整季结算时统一重算所属季状态，彻底修复「双败变已看」「季成集败漏标季」「晚到补发误标季」三类竞态；② **macOS 手动切源停报防自取消（P1-02）**：`switchMediaSourceSafely` 确认最新切源后先解除 `sourceSwitchTask` 句柄再进入 `prepareAndStartPlayback`，并以独立非取消任务结算旧会话 `/Stopped` 且记录失败诊断；吸纳全部 4 项 `testReview135*` 复现测试及 3 项新增行为回归测试（`110/110` 通过）。

- **v1.3.5**：复审稳定性加固版（`VERSION = 1.3.5 / Build 20`）——① **分集详情身份核验（P0）**：`fetchItemDetail(itemId:)` 解码后强制校验 `decoded.Id == itemId` 再更新用户数据与缓存，双端整季写入统一复用 `verifySeasonEpisodeIdsForMutation` 逐条校验并在冲突时整批中止；② **整季聚合状态校正（P1）**：`setSeasonPlayedResult` 明确区分确认、被更新操作取代与失败/取消三类结果，仅在全部分集当前满足已看时保留整季已看；③ **手动切源严格确认与防竞态（P1）**：显式/手动指定片源要求本次 `PlaybackInfo` 返回非空响应确认（失败 500 或空数组不再接受旧片源，自动初播保留直连兼容），双端引入 `SourceSwitchGate` 与可取消 `sourceSwitchTask` 丢弃晚到的旧切源结果；④ **tvOS 重连停报与外挂字幕偏好（P1）**：断线重连切换新 `PlaySessionId` 前保存并独立派发旧会话 `/Stopped`（复用同会话不误停），抽离 `SubtitleSelectionPolicy` 确保关闭/本地字幕/`preferredSubLang` 优先于中文外挂默认选轨；⑤ **交互边界与工程卫生（P2）**：macOS 货架箭头改用 `.onScrollGeometryChange` 精确判定滚动边界，`build-tvos.yml` 增加 `VERSION` 触发路径并校验包内版本号与构建号，移除 README 未建标签死链及部署脚本中的版本回退常量、本机卷路径与局域网主机默认值。

- **v1.3.4**：稳定性、状态一致性与交互边界加固版（`VERSION = 1.3.4 / Build 19`）——① **数据一致性（P0/P1）**：新增分集归属校验阻止跨季/异常响应误标，整季回退发送前复核单集操作序号且取消任务时执行增量回滚，收藏并发失败改为回滚至已确认基线并在旧成功晚于新失败时自动对齐服务端状态，修复已看影片残留 `PlaybackPositionTicks` 导致误从半途开播的问题；② **播放可靠性与生命周期（P1/P2）**：修复 macOS AVPlayer `activeGen` 会话编号错误，禁止手动指定片源 B 时静默回退至 A 并保留合并版本列表，双端接入 `MediaVersionSwitchPolicy.resolvePosition` 时长差异提示，tvOS 切集 `/Stopped` 改用独立非取消任务、重连不再误跳进且 `NowPlaying` 二次校验会话代际，补齐 tvOS 剧集偏好重置与字幕禁用恢复、`preResolvedNextCache` 衔接与非阻塞 `shutdownAsync()`；③ **交互边界与工程卫生（P2）**：修复 AppKit 菜单 `trackingArea` 抖动与光标/悬停残留，侧键与 `⌘[` 优先关闭在线字幕弹层，首页货架箭头追踪实际可见索引，双端区分片库加载失败（支持重试）与空筛选结果，补齐分集「从头播放」右键菜单，动态读取 CI 版本号并内嵌 `OFL-NotoSansSC.txt` 许可证，同时加强 tvOS 字体文件可读性与 `mpv_set_option_string` 返回值校验（失败自动降级 SwiftUI）；吸纳全部 7 项审查复现测试及新增行为回归测试。

- **v1.3.3**：双端交互统一、设置与播放器菜单精简及 tvOS 字幕字体修复版（`VERSION = 1.3.3 / Build 18`）——① **修复 Apple TV `libass` 中文方框字幕**：内嵌开源静态字体 `Noto Sans SC Medium`（OFL 1.1）并通过 `sub-font-provider=none` + `sub-fonts-dir` + `sub-ass-override=scale` 直供 `libmpv`，彻底避开 tvOS HVF `PingFang.ttc` 栅格化缺陷，双端默认启用 `原版特效`；② **卡片点击统一先进入详情页**：移除 macOS 卡片悬停快捷播放按钮与分集缩略图播放按钮，tvOS 继续观看与分集卡默认打开详情（长按/右键保留直播与从头播放），并修复已观看影片在 Hero/详情页残留「继续播放」的问题；③ **tvOS 全局焦点与按钮尺寸统一**：重构 `TVActionPillButtonStyle`（固定 `60pt`）、`TVActionCircleButtonStyle`（`60×60pt` 无文字已看圆钮）、`TVFilterPillButtonStyle`（固定 `52pt`）与 `TVCardRowButtonStyle`，彻底分离「选中/主按钮」与「焦点纯白高亮」状态，修复详情页切焦点后继续播放仍呈按压白色的问题，并用类型化导航栈防剧集无限叠栈；④ **双端平铺单页设置**：tvOS 移除左侧栏与二级页面，macOS 合并服务器卡片并内联折叠片库管理，移除冗余工程项（渲染管线、缓冲长说明、音频同步、贴底高度等）；⑤ **双端播放器菜单瘦身与两档字号**：精简 macOS `⋯` 与 tvOS `更多` 菜单（tvOS 扁平化字幕列表并补齐切换版本与右上角播放信息开关），字幕字号精简为「标准（1.22）/ 大号（1.45，默认）」两档并自动迁移旧小字号；⑥ 修复 macOS 详情页在线字幕弹层按 `Esc` 误退详情页的问题。

- **[v1.3.2](../../releases/tag/v1.3.2)**：统一 **macOS 26+ / tvOS 26+** 双端主线与版本号单一源（`VERSION = 1.3.2 / Build 16`）——完成 Stage 0–4 审计修复（跨账号/跨季操作隔离、进度防覆盖、收藏/空季/续看回滚、播放事件返回状态与脱敏诊断、tvOS 切集/换引擎竞态与预解析缓存隔离、纯 Swift 安全 ZIP 解压），保留 MoltenVK 内嵌 `libmpv` 探针、`audioDelay`、防重名截图、播完完成卡与无障碍适配；统一回归测试 `78/78` 通过。默认从源码直接安装，不附带 DMG。

- **[v1.3.1](../../releases/tag/v1.3.1)**：修复 `vo=gpu-next` 在上游默认 `macvk` 上下文中无视 `--wid` 独立弹出外部 `mpv` 窗口的问题——新增专为 macOS 视图内嵌定制的无窗口 `moltenvk`（`CAMetalLayer` `--wid` + `VK_EXT_metal_surface` + 线程安全 KVO 尺寸同步）渲染上下文与编译管线，补齐 `!HAVE_SWIFT` 桩函数并阻止 `player/main.c` 创建孤儿 `"mac"` 客户端导致的播放挂起与销毁死锁；同步完成安全/会话隔离加固（纯钥匙串存储、跨源重定向脱敏、纯 Swift 安全 ZIP 解包、按账号隔离本地记忆/搜索历史/外挂字幕、`PlayerSessionLifecycle` 单次停止语义、延迟创建 `libmpv`、错误与空态区分、无障碍标签及 `LutraTests` 回归测试集）。

- **[v1.3.0](../../releases/tag/v1.3.0)**：原生 Metal / `libplacebo` 渲染管线与四大架构突破版——① **底层视频引擎跃迁至 Apple 原生 `CAMetalLayer` + 内嵌 `MoltenVK` + `libplacebo` (`vo=gpu-next`)**：支持单层杜比视界（Dolby Vision Profile 5 / Profile 8）动态 RPU 色彩重塑（彻底消除 P5 紫绿偏色）、`spline36` 高阶色度/亮度缩放、`hdr-compute-peak` 动态色调映射与 `ExtendedLinearSRGB RGBA16Float` 零拷贝直出；② **新增「网络缓冲与晚高峰抗卡顿」单流顺序预读档位（`256 MB / 1 GB / 2 GB`）**：在严格遵守服务端单路并发与防下载规则的前提下，允许通过大内存前向顺序缓冲熨平晚高峰代理抖动（设置页与播放页「更多选项」均可实时切换）；③ **视口令牌桶静音 `UserData` 校准队列**：海报卡片进入视口即以低频单连接令牌桶（播放期间自动挂起）静默校准 CDN 归零的 `Played / IsFavorite` 状态，无需先悬停即可获得 100% 准确的右键菜单状态；④ **跨片名官方系列电影合集图谱 & 片尾 15 秒单次流元数据预解析**：基于 `TMDB ID -> Wikidata P179` 免密钥图谱自动聚合无共同片名前缀的同系列电影（如《皇家赌场 / 大破天幕杀机 / 无暇赴死》、《普罗米修斯 / 异形：契约》、《黑暗骑士》三部曲），并在剧集剩余 15 秒时单次预解析下一集 `PlaybackInfo` 元数据（零提前拉流），实现 `< 0.2s` 瞬时无感连播切集。
- **[v1.2.2](../../releases/tag/v1.2.2)**：架构模块化重构与观影细节精修版——① 修复控制栏自动隐藏（`showHUD == false`）期间直接按 `Esc` / `⌘+Q` 或自动切集时读取到冻结进度的问题（引入 `accuratePlaybackTime` 全链路实时校准）；② 修复 `Trickplay` 会话泄漏并将退出播放后的首页刷新精简为仅刷新「继续观看 / 待看」（减少 85% 冗余网络请求）；③ 剧集详情页新增**整季一键标记已观看 / 未观看**与**按剧集自动记忆多版本片源规格（如 4K DoVi vs 1080p）**；④ 优化系列电影连播时的「下一部 / 系列合集」专属文案、对齐 `AVPlayer` 模式跳过片头/滚轮音量/完播连播能力、新增 `M` 静音 / `C` 循环切字幕 / `, .` 逐帧步进快捷键，并将播放页与服务层拆分为高内聚模块化源码结构。
- **[v1.2.1](../../releases/tag/v1.2.1)**：全局状态同步与系列电影智能合集升级版——① 修复部分 Emby 服务端在首页 `/Items/Latest` 及批量列表接口开启全局 CDN 缓存并归零 `UserData` 导致已看/已收藏影片在首页右键菜单仍显示「标记为已观看 / 加入收藏」的问题，新增按账号持久化的全局响应式 `UserData` 覆盖层、首页并发收藏同步、悬停防抖单条目状态静默校准与跨视图 0ms 乐观联动；② 针对未配置服务端 `BoxSet` 合集的片库，新增**单部电影详情页「同系列电影合集」智能聚合**（如进入《钢铁侠》自动按上映年份聚合展示《钢铁侠 1 / 2 / 3》、《指环王》三部曲、《哈利·波特》全系列，精准剔除动画衍生番外与幕后花絮并支持系列连播）。
- **[v1.2.0](../../releases/tag/v1.2.0)**：观影闭环与进阶交互大版本——新增进度条 BIF / 章节画面缩略图悬停预览与章节刻度锚点、对接 Emby `IntroStart / IntroEnd / CreditsStart` 片头片尾标记并支持按剧集自定义/自动跳片头与提前切集、按剧集（`SeriesId`）跨次自动记忆倍速/音轨/字幕偏好与延迟、首页/搜索/收藏直点单集自动补全同季选集队列、重构分层保活导航栈实现返回片库 0ms 原地保留滚动位置（新增 `⌘+[` 与鼠标侧键返回）、完整支持 `BoxSet` 电影合集详情页顺序连播，并在设置页加入一键检查更新。
- **[v1.1.8](../../releases/tag/v1.1.8)**：精简播放倍速菜单（`2.0x -> 1.75x -> 1.5x -> 1.25x -> 1.0x` 精确数值格式）并修正底部控制栏弹窗菜单向上锚定坐标，消除遮挡按钮现象。
- **[v1.1.6](../../releases/tag/v1.1.6)**：双擎字幕兼容性全面升级——`.ass / .ssa` 默认启用 `原版特效`（`libass` 原生渲染 + 苹方字体映射），支持一键切换 `极简重排`（AST 级剥离 `\p1` 矢量绘图坐标与残损半截标签、分离 `\an8` 顶部注释）并全局自动记忆上次使用的模式；新增暂停态 0ms 刷新、残缺分段字幕智能降权提示及面板内免关菜单时间轴微调（快捷键 `Z / X`）。
- **[v1.1.5](../../releases/tag/v1.1.5)**：新增多源免配置「在线搜索字幕」能力——支持播放页（快捷键 `S` / 字幕菜单）与详情页并发检索云端智能字幕库、OpenSubtitles、Emby 远程字幕及可选伪射手网（Assrt）源，支持时长吻合标记、ZIP 自动解包、`GB18030/Big5/UTF-16` 自动转码 UTF-8 与按影片持久化记忆。
- **[v1.1.4](../../releases/tag/v1.1.4)**：焕新极简亮色播放标识图标（Minimalist Alabaster Play Icon），适配全分辨率 Retina `.icns` 与连续曲率圆角（Continuous Squircle）。
- **[v1.1.3](../../releases/tag/v1.1.3)**：Apple TV 原生「未看圆点」减法美学定稿版——已看完分集与海报彻底留白零打勾干扰，仅在未看分集集号前点缀精致亮白圆点（`● 第 X 集`），同时解耦单集详情顶部剧集跳转与集号标签并实现智能防套娃回退。
- **[v1.1.1](../../releases/tag/v1.1.1)**：交互与视觉精细打磨版——重构原生 AppKit `NSMenu` 播放与全局下拉菜单（彻底解决播放时多级子菜单闪退与模糊问题）、消除 `GlassEffectContainer` 邻近胶囊边缘虚化、重构按「电影 / 剧集」自动分组的个人收藏页、锁定搜索与筛选栏零位移几何布局，并移除冗余页面标题与单集自动滚动。
- **[v1.1.0](../../releases/tag/v1.1.0)**：全面架构升级版——新增 macOS Keychain 硬件凭证加密、ATS 局域网精细策略与 302 鉴权隔离、16-bit Float EDR/HDR 零警告渲染桥接、0.05s 本地 SWR 秒开缓存、AirPods 与物理媒体键控制中心集成、全桌面置顶小窗（PiP）与双指滚轮调音量、演职人员作品集穿透、`⌘+Q` 退出防丢进度及断流无感自动重连。
- **[v1.0.0](../../releases/tag/v1.0.0)**：首个正式发行版——确立海獭液态玻璃视觉体系、无侧边栏顶部胶囊导航、无限循环海报巨幕、同源弹簧动画原生字幕托举、AppKit 坐标级悬停状态机与全自包含动态库打包架构。

---

## 开源协议 · License

本项目基于 [MIT License](LICENSE) 开源发布。
