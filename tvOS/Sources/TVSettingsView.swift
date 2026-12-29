import SwiftUI

private enum TVSettingsCategory: String, CaseIterable, Identifiable {
    case servers = "服务器与账号"
    case playback = "播放与字幕"
    case storage = "存储与关于"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .servers: return "server.rack"
        case .playback: return "play.tv"
        case .storage: return "internaldrive"
        }
    }
}

struct TVSettingsView: View {
    @ObservedObject var emby: EmbyService
    var onAddServer: () -> Void

    @State private var selectedCategory: TVSettingsCategory = .servers
    @State private var bufferProfile: PlaybackBufferProfile = .current
    @State private var renderBackend: TVMPVRenderBackend = .current
    @State private var assMode: ASSRenderMode = .current
    @State private var statusBanner: String?
    @State private var bannerTask: Task<Void, Never>?
    @State private var pendingDeleteProfile: SavedServerProfile?

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(alignment: .top, spacing: 56) {
                VStack(alignment: .leading, spacing: 24) {
                    Text("设置")
                        .font(.title2)
                        .fontWeight(.bold)
                        .foregroundStyle(.white)
                        .padding(.leading, 8)

                    VStack(spacing: 14) {
                        ForEach(TVSettingsCategory.allCases) { category in
                            let isSelected = selectedCategory == category
                            Button {
                                selectedCategory = category
                            } label: {
                                HStack(spacing: 14) {
                                    Capsule()
                                        .fill(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.clear))
                                        .frame(width: 4, height: 28)
                                    Image(systemName: category.systemImage)
                                        .font(.caption)
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(category.rawValue)
                                            .font(.caption)
                                            .fontWeight(isSelected ? .bold : .semibold)
                                            .lineLimit(1)
                                        Text(categorySubtitle(for: category))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.vertical, 6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .tvSelectablePillStyle(selected: isSelected, cornerRadius: 20)
                        }
                    }

                    Spacer()
                }
                .frame(width: 390)
                .focusSection()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 32) {
                        switch selectedCategory {
                        case .servers:
                            serversDetailSection
                        case .playback:
                            playbackDetailSection
                        case .storage:
                            storageDetailSection
                        }
                    }
                    .padding(.vertical, 22)
                    .padding(.horizontal, 36)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .focusSection()
            }
            .padding(.leading, 80)
            .padding(.trailing, 44)
            .padding(.top, 56)
            .padding(.bottom, 60)

            if let msg = statusBanner {
                Text(msg)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 16)
                    .tvLiquidGlassCapsule(interactive: false)
                    .padding(.bottom, 56)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .tvCinemaBackdrop()
        .animation(.easeInOut(duration: 0.22), value: statusBanner)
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
                showToast("已删除服务器配置")
            }
        } message: { prof in
            Text("将移除「\(prof.name)」的本地登录配置、已下载字幕及剧集偏好，不会删除 Emby 服务器上的任何媒体文件。")
        }
    }

    // MARK: - Detail Sections

    private var serversDetailSection: some View {
        VStack(alignment: .leading, spacing: 30) {
            if let warning = emby.credentialWarning, !warning.isEmpty {
                settingsCard(title: "凭据存储提醒") {
                    Text(warning)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }

            settingsCard(title: "服务器") {
                VStack(spacing: 14) {
                    ForEach(emby.savedServers) { prof in
                        let isActive = prof.id == emby.activeProfileId
                        Button {
                            if emby.applyProfile(prof) {
                                Task { await emby.fetchHomeContent(force: true) }
                                showToast("已切换服务器")
                            } else {
                                showToast(emby.errorMessage ?? "切换失败：缺少有效凭据，请重新登录")
                            }
                        } label: {
                            HStack(spacing: 16) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(prof.name)
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                    Text("\(prof.username) · \(prof.activeURL)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                if isActive {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.primary)
                                }
                            }
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity)
                        }
                        .tvSelectablePillStyle(selected: isActive, cornerRadius: 20)
                        .contextMenu {
                            Button(role: .destructive) {
                                pendingDeleteProfile = prof
                            } label: {
                                Label("删除服务器", systemImage: "trash")
                            }
                        }
                    }

                    Button {
                        onAddServer()
                    } label: {
                        HStack {
                            Label("添加服务器", systemImage: "plus.circle.fill")
                                .font(.caption)
                                .fontWeight(.medium)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                    }
                    .tvGlassActionButtonStyle(prominent: false)
                }
            }

            if emby.activeProxy != nil {
                settingsCard(title: "网络代理（旧版配置）") {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("当前正在使用旧版手动代理配置，如遇网络异常可恢复系统默认设置。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Button {
                            do {
                                _ = try emby.updateManualProxy("")
                                showToast("已恢复系统网络设置")
                            } catch {
                                showToast("清除代理失败")
                            }
                        } label: {
                            HStack {
                                Label("恢复系统网络设置", systemImage: "network")
                                    .font(.caption)
                                    .fontWeight(.semibold)
                                Spacer()
                            }
                            .padding(.vertical, 4)
                            .frame(maxWidth: .infinity)
                        }
                        .tvGlassActionButtonStyle(prominent: false)
                    }
                }
            }

            settingsCard(title: "账号") {
                Button {
                    emby.logout()
                } label: {
                    HStack {
                        Label("退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(TVPalette.destructiveRed)
                        Spacer()
                    }
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity)
                }
                .tvGlassActionButtonStyle(prominent: false)
            }
        }
    }

    private var playbackDetailSection: some View {
        VStack(alignment: .leading, spacing: 30) {
            settingsCard(title: "播放引擎") {
                TVGlassContainer(spacing: 14) {
                    HStack(spacing: 14) {
                        ForEach(PlayerEnginePreference.allCases) { pref in
                            let selected = emby.enginePreference == pref
                            Button {
                                emby.enginePreference = pref
                            } label: {
                                Text(shortEngineLabel(pref))
                                    .font(.caption)
                                    .fontWeight(selected ? .bold : .medium)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .tvSelectablePillStyle(selected: selected)
                        }
                    }
                }
            }

            if emby.enginePreference != .nativeAVKit {
                settingsCard(title: "渲染管线") {
                    TVGlassContainer(spacing: 14) {
                        HStack(spacing: 14) {
                            ForEach(TVMPVRenderBackend.allCases) { backend in
                                let selected = renderBackend == backend
                                Button {
                                    renderBackend = backend
                                    TVMPVRenderBackend.current = backend
                                } label: {
                                    Text(backend.label)
                                        .font(.caption)
                                        .fontWeight(selected ? .bold : .medium)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                }
                                .tvSelectablePillStyle(selected: selected)
                            }
                        }
                    }
                }

                settingsCard(title: "缓冲大小") {
                    TVGlassContainer(spacing: 14) {
                        HStack(spacing: 14) {
                            ForEach(PlaybackBufferProfile.allCases) { tier in
                                let selected = bufferProfile == tier
                                Button {
                                    bufferProfile = tier
                                    PlaybackBufferProfile.current = tier
                                } label: {
                                    Text(tier.label)
                                        .font(.caption)
                                        .fontWeight(selected ? .bold : .medium)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 4)
                                }
                                .tvSelectablePillStyle(selected: selected)
                            }
                        }
                    }
                }
            }

            settingsCard(title: "字幕渲染") {
                TVGlassContainer(spacing: 14) {
                    HStack(spacing: 14) {
                        ForEach(ASSRenderMode.allCases) { mode in
                            let selected = assMode == mode
                            Button {
                                assMode = mode
                                ASSRenderMode.current = mode
                            } label: {
                                Text(mode.label)
                                    .font(.caption)
                                    .fontWeight(selected ? .bold : .medium)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .tvSelectablePillStyle(selected: selected)
                        }
                    }
                }
            }
        }
    }

    private var storageDetailSection: some View {
        VStack(alignment: .leading, spacing: 30) {
            settingsCard(title: "本地存储") {
                VStack(alignment: .leading, spacing: 14) {
                    Button {
                        ImagePipeline.shared.clearAllCaches()
                        showToast("已清理全部图片缓存")
                    } label: {
                        HStack {
                            Label("清理海报图片缓存（全部账号共享）", systemImage: "photo.on.rectangle")
                                .font(.caption)
                                .fontWeight(.medium)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                    }
                    .tvGlassActionButtonStyle(prominent: false)

                    Button {
                        OnlineSubtitleService.shared.clearDownloadedSubtitles(forProfileID: emby.activeProfileId)
                        showToast("已清理当前账号已下载字幕")
                    } label: {
                        HStack {
                            Label("清理当前账号已下载字幕", systemImage: "captions.bubble")
                                .font(.caption)
                                .fontWeight(.medium)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity)
                    }
                    .tvGlassActionButtonStyle(prominent: false)

                    Text("海报缓存可自动重新加载；已下载字幕仅按当前账号清理，均不影响服务器观看进度。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                }
            }

            settingsCard(title: "关于") {
                HStack {
                    Text("Lutra for Apple TV")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                    Spacer()
                    Text("v\(ClientIdentity.appVersion)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .tvLiquidGlassRounded(cornerRadius: 18, interactive: false)
            }
        }
    }

    @ViewBuilder
    private func settingsCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            content()
        }
        .focusSection()
    }

    private func categorySubtitle(for category: TVSettingsCategory) -> String {
        switch category {
        case .servers:
            return emby.activeProfile?.name ?? "未连接"
        case .playback:
            return emby.enginePreference == .nativeAVKit ? "AVPlayer" : "MPV · \(renderBackend.label)"
        case .storage:
            return "v\(ClientIdentity.appVersion)"
        }
    }

    private func showToast(_ message: String) {
        statusBanner = message
        bannerTask?.cancel()
        bannerTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            statusBanner = nil
        }
    }

    private func shortEngineLabel(_ pref: PlayerEnginePreference) -> String {
        switch pref {
        case .universalMetal: return "MPV"
        case .nativeAVKit: return "AVPlayer"
        }
    }
}
