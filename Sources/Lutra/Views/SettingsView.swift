import SwiftUI
import AppKit

// MARK: - Flat Single-Page Liquid Glass Settings View (Top Nav Tab #4: "设置")

struct SettingsView: View {
    @ObservedObject var emby: EmbyService
    let isWindowFullscreen: Bool
    let onAddNewServer: () -> Void

    @ViewState private var isRefreshing: Bool = false
    @ViewState private var imageCacheBytes: Int = 0
    @ViewState private var subtitleCacheBytes: Int = 0
    @ViewState private var didClearImageToast: Bool = false
    @ViewState private var didClearSubtitleToast: Bool = false
    @ViewState private var pendingDeleteProfile: SavedServerProfile? = nil
    @ViewState private var isCheckingUpdate: Bool = false
    @ViewState private var updateStatusText: String? = nil
    @ViewState private var latestReleaseURL: URL? = nil
    @ViewState private var bufferProfile: PlaybackBufferProfile = .current
    @ViewState private var assRenderMode: ASSRenderMode = .current
    @ViewState private var subtitleSizePreset: SubtitleSizePreset = .current
    @ViewState private var isLibraryManagerExpanded: Bool = false

    private static var currentAppVersion: String { ClientIdentity.appVersion }
    private static var currentBuildNumber: String { ClientIdentity.buildNumber }

    var body: some View {
        ZStack {
            ZStack {
                Circle()
                    .fill(Color.indigo.opacity(0.14))
                    .frame(width: 500, height: 500)
                    .blur(radius: 130)
                    .offset(x: -240, y: -150)

                Circle()
                    .fill(Color.cyan.opacity(0.08))
                    .frame(width: 420, height: 420)
                    .blur(radius: 130)
                    .offset(x: 260, y: 150)
            }
            .allowsHitTesting(false)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    if let warn = emby.credentialWarning ?? OnlineSubtitleService.shared.credentialWarning, !warn.isEmpty {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.orange)
                            Text(warn)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.orange.opacity(0.95))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(14)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.32), lineWidth: 0.8)
                        )
                    }

                    // 1. 服务器与账号 (Merged single card)
                    serversAndAccountCard

                    // 2. 播放 (Compact segmented controls + inline collapsible library manager)
                    playbackCard

                    // 3. 存储 (2 compact rows)
                    storageCard

                    // 4. 关于 (Single compact row)
                    aboutRow
                }
                .frame(maxWidth: 740)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 104 : 90)
                .padding(.bottom, 64)
            }
        }
        .onAppear {
            imageCacheBytes = ImagePipeline.shared.diskCacheUsageBytes()
            subtitleCacheBytes = OnlineSubtitleService.shared.diskUsageBytes(forProfileID: emby.activeProfileId)
            bufferProfile = .current
            assRenderMode = .current
            subtitleSizePreset = .current
        }
        .alert(
            "删除服务器配置？",
            isPresented: Binding(
                get: { pendingDeleteProfile != nil },
                set: { if !$0 { pendingDeleteProfile = nil } }
            ),
            presenting: pendingDeleteProfile
        ) { prof in
            Button("取消", role: .cancel) {
                pendingDeleteProfile = nil
            }
            Button("删除", role: .destructive) {
                emby.deleteServerProfile(prof)
                pendingDeleteProfile = nil
            }
        } message: { prof in
            Text("将移除「\(prof.name)」的本地登录配置、已下载字幕及剧集偏好，不会删除 Emby 服务器上的任何媒体文件。")
        }
    }

    // MARK: - Card 1: 服务器与账号

    private var serversAndAccountCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text("服务器与账号")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white.opacity(0.95))

                Spacer()

                if emby.activeProfile != nil {
                    Button {
                        guard !isRefreshing else { return }
                        isRefreshing = true
                        Task {
                            await emby.fetchHomeContent(force: true)
                            isRefreshing = false
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isRefreshing {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(.white)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            Text(isRefreshing ? "同步中" : "刷新媒体库")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .liquidGlassCapsule(interactive: true)
                    }
                    .buttonStyle(.plain)
                    .interactiveGlassHover(scale: 1.03)
                }

                Button(action: onAddNewServer) {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                        Text("添加服务器")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .interactiveGlassHover(scale: 1.03)

                if emby.activeProfile != nil {
                    Button {
                        emby.logout()
                    } label: {
                        Text("退出账号")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.red.opacity(0.95))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .liquidGlassCapsule(interactive: true, tint: .red.opacity(0.16))
                    }
                    .buttonStyle(.plain)
                    .interactiveGlassHover(scale: 1.03)
                }
            }

            VStack(spacing: 8) {
                ForEach(emby.savedServers) { prof in
                    let isCurrent = (prof.id == emby.activeProfileId)
                    HStack(spacing: 12) {
                        Image(systemName: isCurrent ? "checkmark.circle.fill" : "server.rack")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(isCurrent ? .white : .white.opacity(0.45))

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 7) {
                                Text(prof.name)
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                if isCurrent {
                                    Text("已连接")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.white.opacity(0.92), in: Capsule())
                                }
                            }
                            Text("\(prof.username) · \(isCurrent ? emby.serverURL : prof.activeURL)")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.52))
                                .lineLimit(1)
                        }

                        Spacer()

                        if !isCurrent {
                            Button {
                                if emby.applyProfile(prof) {
                                    Task { await emby.fetchHomeContent(force: true) }
                                }
                            } label: {
                                Text("切换")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.black)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 5)
                                    .background(Color.white.opacity(0.94), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .interactiveGlassHover(scale: 1.03)

                            Button {
                                pendingDeleteProfile = prof
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.white.opacity(0.48))
                                    .frame(width: 26, height: 26)
                            }
                            .buttonStyle(.plain)
                            .interactiveGlassHover(scale: 1.08)
                            .help("删除此服务器")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.white.opacity(isCurrent ? 0.09 : 0.035))
                    )
                }
            }
        }
        .padding(20)
        .liquidGlassRounded(cornerRadius: 18)
    }

    // MARK: - Card 2: 播放

    private var playbackCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("播放")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white.opacity(0.95))

            VStack(spacing: 12) {
                settingSegmentRow(title: "播放引擎") {
                    SettingsSegmentedPills(
                        options: PlayerEnginePreference.allCases.map { ($0, shortEngineLabel($0)) },
                        selection: emby.enginePreference,
                        onSelect: { emby.enginePreference = $0 }
                    )
                }

                if emby.enginePreference != .nativeAVKit {
                    settingSegmentRow(title: "网络缓冲") {
                        SettingsSegmentedPills(
                            options: PlaybackBufferProfile.allCases.map { ($0, $0.compactLabel) },
                            selection: bufferProfile,
                            onSelect: {
                                bufferProfile = $0
                                PlaybackBufferProfile.current = $0
                            }
                        )
                    }
                }

                settingSegmentRow(title: "默认字幕样式") {
                    SettingsSegmentedPills(
                        options: ASSRenderMode.allCases.map { ($0, $0.label) },
                        selection: assRenderMode,
                        onSelect: {
                            assRenderMode = $0
                            ASSRenderMode.current = $0
                        }
                    )
                }

                settingSegmentRow(title: "默认字幕字号") {
                    SettingsSegmentedPills(
                        options: SubtitleSizePreset.allCases.map { ($0, $0.label) },
                        selection: subtitleSizePreset,
                        onSelect: {
                            subtitleSizePreset = $0
                            SubtitleSizePreset.current = $0
                        }
                    )
                }
            }

            if !emby.orderedAllLibraries.isEmpty {
                let orderedLibs = emby.orderedAllLibraries
                let visibleCount = orderedLibs.filter { !emby.isLibraryHidden($0.Id) }.count

                Divider().opacity(0.14)

                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        isLibraryManagerExpanded.toggle()
                    }
                } label: {
                    HStack {
                        Text("首页片库管理")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))

                        Spacer()

                        Text("已显示 \(visibleCount) / \(orderedLibs.count)")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.50))

                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white.opacity(0.45))
                            .rotationEffect(.degrees(isLibraryManagerExpanded ? 90 : 0))
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isLibraryManagerExpanded {
                    VStack(spacing: 6) {
                        HStack {
                            Spacer()
                            Button {
                                emby.resetLibraryDisplayPreferences()
                            } label: {
                                Text("恢复默认顺序")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.76))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.08), in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .interactiveGlassHover(scale: 1.03)
                        }

                        ForEach(Array(orderedLibs.enumerated()), id: \.element.Id) { idx, lib in
                            let hidden = emby.isLibraryHidden(lib.Id)
                            HStack(spacing: 10) {
                                Text("\(idx + 1)")
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(hidden ? 0.25 : 0.50))
                                    .frame(width: 20, alignment: .trailing)

                                Text(lib.Name)
                                    .font(.system(size: 13, weight: hidden ? .regular : .medium))
                                    .foregroundStyle(.white.opacity(hidden ? 0.40 : 0.92))
                                    .lineLimit(1)

                                Spacer(minLength: 8)

                                HStack(spacing: 2) {
                                    libraryActionIcon("arrow.up.to.line", disabled: idx == 0, help: "置顶") {
                                        emby.moveLibraryToTop(libId: lib.Id)
                                    }
                                    libraryActionIcon("chevron.up", disabled: idx == 0, help: "上移") {
                                        emby.moveLibrary(libId: lib.Id, offset: -1)
                                    }
                                    libraryActionIcon("chevron.down", disabled: idx == orderedLibs.count - 1, help: "下移") {
                                        emby.moveLibrary(libId: lib.Id, offset: 1)
                                    }
                                }

                                Button {
                                    emby.toggleLibraryVisibility(lib.Id)
                                } label: {
                                    Text(hidden ? "已隐藏" : "显示")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(hidden ? .white.opacity(0.55) : .black)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4)
                                        .background(
                                            hidden ? Color.white.opacity(0.08) : Color.white.opacity(0.94),
                                            in: Capsule()
                                        )
                                }
                                .buttonStyle(.plain)
                                .interactiveGlassHover(scale: 1.03)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6.5)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.white.opacity(hidden ? 0.02 : 0.05))
                            )
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .padding(20)
        .liquidGlassRounded(cornerRadius: 18)
    }

    // MARK: - Card 3: 存储

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("存储")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(.white.opacity(0.95))

            VStack(spacing: 12) {
                storageRow(
                    title: "海报图片缓存",
                    value: didClearImageToast ? "已清空" : Self.formatBytes(imageCacheBytes),
                    buttonTitle: "清空"
                ) {
                    ImagePipeline.shared.clearAllCaches()
                    imageCacheBytes = ImagePipeline.shared.diskCacheUsageBytes()
                    withAnimation(.easeOut(duration: 0.2)) { didClearImageToast = true }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation(.easeOut(duration: 0.2)) { didClearImageToast = false }
                    }
                }

                Divider().opacity(0.14)

                storageRow(
                    title: "已下载外挂字幕",
                    value: didClearSubtitleToast ? "已清空" : Self.formatBytes(subtitleCacheBytes),
                    buttonTitle: "清空"
                ) {
                    OnlineSubtitleService.shared.clearDownloadedSubtitles(forProfileID: emby.activeProfileId)
                    subtitleCacheBytes = OnlineSubtitleService.shared.diskUsageBytes(forProfileID: emby.activeProfileId)
                    withAnimation(.easeOut(duration: 0.2)) { didClearSubtitleToast = true }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        withAnimation(.easeOut(duration: 0.2)) { didClearSubtitleToast = false }
                    }
                }
            }
        }
        .padding(20)
        .liquidGlassRounded(cornerRadius: 18)
    }

    // MARK: - Card 4: 关于

    private var aboutRow: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)

            Text("Lutra \(Self.currentAppVersion) (\(Self.currentBuildNumber))")
                .font(.system(size: 13.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.90))

            Spacer()

            if let releaseURL = latestReleaseURL, let status = updateStatusText {
                Button {
                    NSWorkspace.shared.open(releaseURL)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text(status)
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.95), in: Capsule())
                }
                .buttonStyle(.plain)
                .interactiveGlassHover(scale: 1.03)
            } else {
                if let status = updateStatusText {
                    Text(status)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }

                Button {
                    let summary = DiagnosticsLogger.shared.exportSanitizedSummary(
                        engineName: emby.enginePreference.rawValue,
                        bufferProfile: bufferProfile.rawValue
                    )
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(summary, forType: .string)
                    updateStatusText = "已复制诊断"
                } label: {
                    Text("复制诊断")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.62))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(Color.white.opacity(0.06), in: Capsule())
                }
                .buttonStyle(.plain)
                .interactiveGlassHover(scale: 1.03)

                Button {
                    Task { await checkForGitHubUpdate() }
                } label: {
                    HStack(spacing: 5) {
                        if isCheckingUpdate {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        }
                        Text("检查更新")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(0.90))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .interactiveGlassHover(scale: 1.03)
                .disabled(isCheckingUpdate)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .liquidGlassRounded(cornerRadius: 16, clear: true)
    }

    // MARK: - Compact Sub-Components

    private func settingSegmentRow<Content: View>(title: String, @ViewBuilder control: () -> Content) -> some View {
        HStack(spacing: 16) {
            Text(title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
            Spacer(minLength: 12)
            control()
        }
    }

    private func storageRow(title: String, value: String, buttonTitle: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.88))

            Spacer()

            Text(value)
                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.66))

            Button(action: action) {
                Text(buttonTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 13)
                    .padding(.vertical, 5.5)
                    .liquidGlassCapsule(interactive: true)
            }
            .buttonStyle(.plain)
            .interactiveGlassHover(scale: 1.03)
        }
    }

    private func libraryActionIcon(_ name: String, disabled: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(disabled ? 0.20 : 0.72))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help)
    }

    private func shortEngineLabel(_ pref: PlayerEnginePreference) -> String {
        switch pref {
        case .universalMetal: return "MPV（推荐）"
        case .nativeAVKit: return "AVPlayer"
        }
    }

    private static func formatBytes(_ bytes: Int) -> String {
        guard bytes > 10_240 else { return "0.0 MB" }
        let mb = Double(bytes) / 1_048_576.0
        if mb >= 1024.0 {
            return String(format: "%.2f GB", mb / 1024.0)
        }
        return String(format: "%.1f MB", mb)
    }

    private struct GitHubLatestReleaseDTO: Decodable {
        struct Asset: Decodable {
            let name: String?
            let browser_download_url: String?
        }
        let tag_name: String?
        let html_url: String?
        let assets: [Asset]?
    }

    private func checkForGitHubUpdate() async {
        guard let apiURL = URL(string: "https://api.github.com/repos/wenxiaoa/Lutra/releases/latest") else { return }
        isCheckingUpdate = true
        defer { isCheckingUpdate = false }

        var req = URLRequest(url: apiURL)
        req.timeoutInterval = 8
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        guard let (data, res) = try? await URLSession.shared.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let release = try? JSONDecoder().decode(GitHubLatestReleaseDTO.self, from: data),
              let rawTag = release.tag_name else {
            updateStatusText = "暂时无法连接更新源"
            return
        }

        let cleanRemote = rawTag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        if Self.isVersion(cleanRemote, newerThan: Self.currentAppVersion) {
            let releaseLink = release.html_url
                ?? release.assets?.first(where: { ($0.name ?? "").lowercased().hasSuffix(".dmg") })?.browser_download_url
            if let str = releaseLink,
               let url = URL(string: str),
               url.scheme?.lowercased() == "https",
               let host = url.host?.lowercased(),
               (host == "github.com" || host == "objects.githubusercontent.com") {
                latestReleaseURL = url
                updateStatusText = "查看新版 v\(cleanRemote)"
            }
        } else {
            latestReleaseURL = nil
            updateStatusText = "已是最新版本"
        }
    }

    private static func isVersion(_ remote: String, newerThan local: String) -> Bool {
        let rCore = remote.split(separator: "-").first.map(String.init) ?? remote
        let lCore = local.split(separator: "-").first.map(String.init) ?? local
        let rParts = rCore.split(separator: ".").map { Int($0) ?? 0 }
        let lParts = lCore.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(rParts.count, lParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let lv = i < lParts.count ? lParts[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}

private struct SettingsSegmentedPills<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    let selection: Value
    let onSelect: (Value) -> Void

    @ViewState private var hoveredValue: Value? = nil

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let isSelected = (selection == option.value)
                let isHovered = (hoveredValue == option.value)
                Button {
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.86)) {
                        onSelect(option.value)
                    }
                } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                        .foregroundStyle(isSelected ? .black : .white.opacity(isHovered ? 1.0 : 0.78))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5.5)
                        .background {
                            if isSelected {
                                Capsule().fill(Color.white.opacity(0.95))
                            } else if isHovered {
                                Capsule().fill(Color.white.opacity(0.10))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hoveredValue = option.value } else if hoveredValue == option.value { hoveredValue = nil }
                }
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(Color.white.opacity(0.06))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
        )
    }
}
