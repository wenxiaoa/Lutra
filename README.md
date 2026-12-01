<div align="center">
  <img src="Resources/LutraLogo.png" width="136" height="136" alt="Lutra Icon" />
  <h1>Lutra</h1>
  <p><strong>原生 macOS 液态玻璃流媒体私人影院播放器 · Native Liquid Glass Cinema Player for Emby</strong></p>
  <p>
    <img src="https://img.shields.io/badge/Platform-macOS%2026%2B%20(Apple%20Silicon)-white?style=flat-square&logo=apple" alt="macOS 26+" />
    <img src="https://img.shields.io/badge/Swift-5.10%20%2F%206-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift" />
    <img src="https://img.shields.io/badge/Engine-libmpv%20VideoToolbox%20%2B%20AVKit-000000?style=flat-square" alt="Engine" />
    <img src="https://img.shields.io/badge/License-MIT-blue?style=flat-square" alt="License" />
  </p>
</div>

---

**Lutra**（取自海獭拉丁学名 *Lutra*）是一款专为 **macOS（Apple Silicon）** 原生打造的极简、纯净、高性能 Emby 媒体服务器客户端。

摒弃传统臃肿的多色网页套壳与繁杂侧边栏，Lutra 采用纯粹的 **Apple TV 级单色黑曜石暗场 + macOS 原生 Solarium 液态玻璃（Liquid Glass）** 设计语言，融合 `libmpv` VideoToolbox 全格式硬件解码与 SwiftUI 原生同源字幕渲染管线，为 4K 原盘直连（Direct Play）与沉浸追剧而生。

---

## 核心特性 · Highlights

### 1. 纯粹 Apple 原生液态玻璃美学（Solarium Liquid Glass）
- **无侧边栏全画布沉浸架构**：居中悬浮顶部液态玻璃胶囊导航栏（`首页 · 搜索 · 个人收藏 · 设置`），完美融合 macOS 窗口红黄绿交通灯与全屏无界视口。
- **无限循环双指滑动海报巨幕（Hero Showcase）**：触控板双指顺滑翻页，支持透明片名 Logo、景深遮罩与双层像素裁切对比度进度按钮。
- **高度可定制首页货架**：支持对服务器内任意分类媒体库进行**一键置顶、上下排序与显隐开关**，实时联动首页快捷频道与内容货架。

### 2. 双擎全格式原画直连（Direct Play First）
- **全格式硬解内核（`libmpv` + Apple VideoToolbox）**：原生直连硬解 `MKV / MP4 / MOV / AVI / TS / WebM`、4K HEVC 10-bit、Dolby Vision / HDR10、TrueHD / DTS-HD 多声道音轨，智能透传系统网络代理与 302 直链存储节点。
- **可选 Apple 原生 `AVPlayer` 内核**：一键切换系统原生播放管线，支持隔空播放（AirPlay）。
- **多线路容灾切换**：支持为单个服务器配置多条主备线路地址，按需一键无感切换，不触发并发测速风控。

### 3. 影院级播放交互与原生 SwiftUI 同容器字幕托举
- **同源动画字幕平滑托举**：文本字幕（`.srt / .ass / .ssa / .vtt`）由独立隔离的原生 SwiftUI 组件接管渲染，自动识别**中英双语主次字号层级**并叠加多层光学描边柔光阴影；平时稳贴最底部，唤起控件时随底部悬浮控制舱沿同一条弹簧曲线 **0ms 误差同步平滑托举**，蓝光原盘 `PGS` 图形字幕自动无缝回退底层渲染。
- **AppKit 物理坐标级悬停状态机**：
  - 光标停留在控制舱、右上角三层实时播放信息卡片（源文件名 / 分辨率硬解徽章 / 实时网速与缓冲秒数）或展开菜单时 **100% 锁定常亮**；
  - 光标移回画面后完整驻留 **`3.5s`** 再柔和淡出并自动隐藏指针；
  - 播放期间自动持有系统 `IOKit` 防休眠电源锁，全程免碰键鼠绝不自动黑屏锁屏，暂停或退出立即释放。
- **无感追剧体验**：退出播放 **0ms 本地进度同步**刷新详情页百分比填充按钮；同剧切集自动继承**倍速、音轨语言与字幕开关偏好**；内置章节识别一键**跳过片头**与片尾自动连播。

---

## 快捷键一览 · Keyboard Shortcuts

| 快捷键 | 功能说明 |
| :--- | :--- |
| `Space` | 播放 / 暂停 |
| `←` / `→`（单击） | 快退 10 秒 / 快进 10 秒 |
| `→`（长按不放） | 临时 `2.0x` 倍速快进（松手自动恢复原倍速） |
| `↑` / `↓` | 增大音量 / 减小音量（支持最高 `130%` 增益） |
| `F` / 双击画面 | 进入 / 退出 macOS 原生全屏 |
| `Esc` | 退出全屏（全屏态） / 保存进度并返回详情页（窗口态） |
| `⌘ + F` | 快速跳转全局媒体库搜索 |
| `⌘ + R` | 刷新首页与片库最新内容 |

---

## 安装说明 · Installation

### 方式一：下载独立安装包（推荐）
1. 前往 [**Releases**](../../releases) 下载最新版本的 **`Lutra-x.x.x-arm64.dmg`**（已内嵌完整 `libmpv` 动态库闭包，**零 Homebrew 外部依赖**，开箱即用）。
2. 双击打开 `.dmg`，将 **Lutra.app** 拖入右侧 **Applications（应用程序）** 文件夹。
3. *首次打开提示*：由于独立开源应用采用本地 Ad-hoc 签名（未经过付费 Apple 公证），首次启动若遇到系统提示“无法验证开发者”，请在终端执行一次以下命令解除隔离属性即可正常打开：
   ```zsh
   xattr -cr /Applications/Lutra.app
   ```

### 方式二：从源码编译打包
环境要求：Apple Silicon Mac（`arm64`）、macOS 26.0+、Swift 5.10+、Homebrew `mpv`（用于首次提取动态库）。

```zsh
# 1. 安装编译期依赖 libmpv
brew install mpv

# 2. 克隆仓库并一键构建自包含 App 与 DMG 安装镜像
git clone https://github.com/wenxiaoa/Lutra.git
cd Lutra
./bundle.sh
```
编译产物将自动生成在 `dist/Lutra.app` 与 `dist/Lutra-1.0.0-arm64.dmg`。

---

## 项目结构 · Architecture

```text
Lutra/
├── Package.swift                 # SwiftPM 工程定义 (macOS 26 Solarium SDK)
├── bundle.sh                     # 一键 Release 编译 + 动态库闭包内嵌 + 签名 + DMG 打包脚本
├── Resources/
│   ├── LutraMasterArtwork.jpg    # 高清液态玻璃海獭母版图腾
│   └── LutraLogo.png             # 透明通道 Squircle 应用图标
├── Scripts/
│   ├── GenerateIcon.swift        # 原生 CoreGraphics 全分辨率 Retina .iconset 生成器
│   └── BundleDylibs.py           # Mach-O 动态库递归闭包收集与 @rpath 重写校验器
└── Sources/
    ├── CMPV/                     # libmpv C API 头文件桥接模块 (client.h / render_gl.h)
    └── Lutra/
        ├── LutraApp.swift        # 应用入口、沉浸式无边框标题栏配置与菜单命令
        ├── Models/               # 弹性 JSON 解码模型、纯值技术徽章提取与会话状态
        ├── Services/             # Emby API 引擎、多线路管理、本地进度快照与双层图片缓存管线
        └── Views/                # 液态玻璃组件库、无限轮播首页、详情页与 CinemaPlayerView 播放器
```

---

## 开源协议 · License

本项目基于 [MIT License](LICENSE) 开源发布。
