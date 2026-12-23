<div align="center">
  <img src="Resources/LutraLogo.png" width="136" height="136" alt="Lutra Icon" />
  <h1>Lutra</h1>
  <p><strong>原生 macOS 液态玻璃流媒体私人影院播放器 · Native Liquid Glass Cinema Player for Emby</strong></p>
  <p>
    <img src="https://img.shields.io/badge/Version-v1.3.1-white?style=flat-square" alt="v1.3.1" />
    <img src="https://img.shields.io/badge/Platform-macOS%2026%2B%20(Apple%20Silicon)-white?style=flat-square&logo=apple" alt="macOS 26+" />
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
- **ATS 传输安全与 302 跨域鉴权头隔离**：公网域名强制走 HTTPS/TLS 校验（仅局域网 IP 放行本地 HTTP）；302 重定向外部对象存储 CDN 时自动剥离主站敏感 `X-Emby-Token` 请求头并对异常日志全链路脱敏。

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

### 方式一：下载独立安装包（推荐）
1. 前往 [**Releases**](../../releases) 下载最新版本的 **`Lutra-1.3.1-arm64.dmg`**（已内嵌完整 `libmpv` + `MoltenVK` 动态库闭包，**零 Homebrew 外部依赖**，开箱即用）。
2. 双击打开 `.dmg`，将 **Lutra.app** 拖入右侧 **Applications（应用程序）** 文件夹。
3. *首次打开提示*：由于独立开源应用采用本地 Ad-hoc 签名（未经过付费 Apple 公证），首次启动若遇到系统提示“无法验证开发者”，请在终端执行一次以下命令解除隔离属性即可正常打开：
   ```zsh
   xattr -cr /Applications/Lutra.app
   ```

### 方式二：从源码编译打包
环境要求：Apple Silicon Mac（`arm64`）、macOS 26.0+、Swift 5.10+、Homebrew `mpv`（用于首次提取动态库）。

```zsh
# 1. 安装编译期依赖 libmpv 与 molten-vk
brew install mpv molten-vk

# 2. 克隆仓库并一键构建自包含 App 与 DMG 安装镜像
git clone https://github.com/wenxiaoa/Lutra.git
cd Lutra
./bundle.sh
```
编译产物将自动生成在 `dist/Lutra.app` 与 `dist/Lutra-1.3.1-arm64.dmg`。

---

## 项目结构 · Architecture

```text
Lutra/
├── Package.swift                 # SwiftPM 工程定义 (macOS 26 Solarium SDK)
├── bundle.sh                     # 一键 Release 编译 + 动态库闭包内嵌 + 签名 + DMG 打包脚本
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

- **[v1.3.1](../../releases/tag/v1.3.1)**：全量代码审计与稳定性加固版——① **渲染与生命周期加固**：默认改用窗口内嵌 `vo=libmpv`（`_CMPVEDRLayer` 16-bit Float EDR + VideoToolbox 硬解，并统一 `CGLContext` 共享与 `_renderLock` 保护）彻底解决上游 Homebrew `libmpv` `gpu-context=macvk` 忽略 `wid` 弹出独立播放窗口的问题（保留 `LUTRA_ENABLE_MACVK_EMBED=1` 供自编译补丁版 `libmpv` 启用）；修复 GL 路径销毁竞态与 presentation layer 指针拷贝；将 MoltenVK ICD 环境变量配置前移至进程启动期；`MPVAsyncEngine` 补齐 `deinit` / 可等待 `shutdown(waitTimeout:)`、`Cmd+Q` 增加 3.5 秒防挂死兜底、`WindowConfigurator` 改为单次配置；② **安全与凭据保护**：`KeychainStore` 升级 `ThisDeviceOnly` + 并发冲突重试，禁止 Keychain 失败时明文回退 `UserDefaults`；在线字幕 ZIP 解压加入 8 秒超时、退出码校验、软链/目录穿越拦截与 20 MB 解压上限；字幕缓存改用 `SHA256` 稳定命名并自动清理旧文件；更新链接强制 `https` + GitHub 域名白名单校验并修复 prerelease 版本比较；统一 `URLComponents` 编码与大小写不敏感 Token 脱敏；③ **播放器与状态一致性**：修复 `NSEvent` 本地监听重复注册泄漏、键盘监听绑定窗口归属、窗口失焦自动解除长按 `→` 2.0x 倍速卡死；PiP 退出全屏改用 `didExitFullScreenNotification` 事件驱动；`autoReconnect` 与下一集 `preResolve` 任务纳入取消管理；`NowPlayingManager` 修复异步封面覆盖实时进度与剧集队列补全后切下集按钮状态；BIF 缩略图改为后台异步解码、`autoHideLoop` 自适应节流、`AVPlayer` 字幕改为二分查找；④ **同步、编码与打包**：修复 `ImageCache` 并发去重竞态、跨账号切换残留 `localPlaybackSnapshots`、收藏超 300 条截断、`setSeasonPlayed` 失败回滚、`Big5` 繁体字幕编码识别与 `VTTParser` 正则预编译；`BundleDylibs.py` 与 `bundle.sh` 支持动态 `MoltenVK` 版本检测、`ditto` 打包与全量非系统路径泄漏审计。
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
