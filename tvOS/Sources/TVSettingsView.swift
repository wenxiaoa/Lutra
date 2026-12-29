import SwiftUI

// MARK: - Flat Single-Page Apple TV Settings (Zero Sidebar, Zero Sub-Pages)

struct TVSettingsView: View {
    @ObservedObject var emby: EmbyService
    var onAddServer: () -> Void

    @State private var bufferProfile: PlaybackBufferProfile = .current
    @State private var assMode: ASSRenderMode = .current
    @State private var subtitleSizePreset: SubtitleSizePreset = .current
    @State private var statusBanner: String?
    @State private var bannerTask: Task<Void, Never>?
    @State private var pendingDeleteProfile: SavedServerProfile?

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrollView(.vertical, showsIndicators: false) {
                HStack {
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: 44) {
                        if let warning = emby.credentialWarning, !warning.isEmpty {
                            Text(warning)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(Color.orange.opacity(0.14))
                                )
                        }

                        // Group 1: 服务器与账号
                        settingsGroup(title: "服务器与账号") {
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
                                        HStack(spacing: 18) {
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(prof.name)
                                                    .font(.caption)
                                                    .fontWeight(.semibold)
                                                Text("\(prof.username) · \(prof.activeURL)")
                                                    .font(.caption2)
                                                    .opacity(0.62)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            if isActive {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.caption)
                                            }
                                        }
                                    }
                                    .buttonStyle(TVCardRowButtonStyle(selected: isActive, cornerRadius: 20))
                                    .contextMenu {
                                        Button(role: .destructive) {
                                            pendingDeleteProfile = prof
                                        } label: {
                                            Label("删除服务器", systemImage: "trash")
                                        }
                                    }
                                }

                                Button(action: onAddServer) {
                                    HStack {
                                        Label("添加服务器", systemImage: "plus.circle.fill")
                                            .font(.caption)
                                            .fontWeight(.medium)
                                        Spacer()
                                    }
                                }
                                .buttonStyle(TVCardRowButtonStyle(selected: false, cornerRadius: 20))

                                if emby.activeProxy != nil {
                                    Button {
                                        do {
                                            _ = try emby.updateManualProxy("")
                                            showToast("已恢复系统网络设置")
                                        } catch {
                                            showToast("清除代理失败")
                                        }
                                    } label: {
                                        HStack {
                                            Label("恢复系统网络设置（清除旧版代理）", systemImage: "network")
                                                .font(.caption)
                                                .fontWeight(.medium)
                                            Spacer()
                                        }
                                    }
                                    .buttonStyle(TVCardRowButtonStyle(selected: false, cornerRadius: 20))
                                }

                                Button {
                                    emby.logout()
                                } label: {
                                    TVDestructiveRowLabel(title: "退出登录", systemImage: "rectangle.portrait.and.arrow.right")
                                }
                                .buttonStyle(TVCardRowButtonStyle(selected: false, cornerRadius: 20))
                            }
                        }

                        // Group 2: 播放
                        settingsGroup(title: "播放") {
                            VStack(alignment: .leading, spacing: 26) {
                                inlineOptionRow(title: "播放引擎") {
                                    HStack(spacing: 16) {
                                        ForEach(PlayerEnginePreference.allCases) { pref in
                                            let selected = emby.enginePreference == pref
                                            Button {
                                                emby.enginePreference = pref
                                            } label: {
                                                Text(shortEngineLabel(pref))
                                                    .font(.caption)
                                                    .frame(minWidth: 168)
                                            }
                                            .buttonStyle(TVFilterPillButtonStyle(selected: selected))
                                        }
                                    }
                                }

                                if emby.enginePreference != .nativeAVKit {
                                    inlineOptionRow(title: "缓冲大小") {
                                        HStack(spacing: 16) {
                                            ForEach(PlaybackBufferProfile.allCases) { tier in
                                                let selected = bufferProfile == tier
                                                Button {
                                                    bufferProfile = tier
                                                    PlaybackBufferProfile.current = tier
                                                } label: {
                                                    Text(tier.label)
                                                        .font(.caption)
                                                        .monospacedDigit()
                                                        .frame(minWidth: 132)
                                                }
                                                .buttonStyle(TVFilterPillButtonStyle(selected: selected))
                                            }
                                        }
                                    }
                                }

                                inlineOptionRow(title: "默认字幕样式") {
                                    HStack(spacing: 16) {
                                        ForEach(ASSRenderMode.allCases) { mode in
                                            let selected = assMode == mode
                                            Button {
                                                assMode = mode
                                                ASSRenderMode.current = mode
                                            } label: {
                                                Text(mode.label)
                                                    .font(.caption)
                                                    .frame(minWidth: 152)
                                            }
                                            .buttonStyle(TVFilterPillButtonStyle(selected: selected))
                                        }
                                    }
                                }

                                inlineOptionRow(title: "默认字幕字号") {
                                    HStack(spacing: 16) {
                                        ForEach(SubtitleSizePreset.allCases) { preset in
                                            let selected = subtitleSizePreset == preset
                                            Button {
                                                subtitleSizePreset = preset
                                                SubtitleSizePreset.current = preset
                                            } label: {
                                                Text(preset.label)
                                                    .font(.caption)
                                                    .frame(minWidth: 152)
                                            }
                                            .buttonStyle(TVFilterPillButtonStyle(selected: selected))
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 28)
                            .padding(.vertical, 24)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 24, style: .continuous)
                                    .fill(Color.white.opacity(0.05))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                                    )
                            )
                        }

                        // Group 3: 存储与关于
                        settingsGroup(title: "存储与关于") {
                            VStack(spacing: 14) {
                                Button {
                                    ImagePipeline.shared.clearAllCaches()
                                    showToast("已清理全部海报图片缓存")
                                } label: {
                                    HStack {
                                        Label("清理海报图片缓存", systemImage: "photo.on.rectangle")
                                            .font(.caption)
                                            .fontWeight(.medium)
                                        Spacer()
                                        Text("全部账号共享")
                                            .font(.caption2)
                                            .opacity(0.55)
                                    }
                                }
                                .buttonStyle(TVCardRowButtonStyle(selected: false, cornerRadius: 20))

                                Button {
                                    OnlineSubtitleService.shared.clearDownloadedSubtitles(forProfileID: emby.activeProfileId)
                                    showToast("已清理当前账号已下载字幕")
                                } label: {
                                    HStack {
                                        Label("清理已下载字幕", systemImage: "captions.bubble")
                                            .font(.caption)
                                            .fontWeight(.medium)
                                        Spacer()
                                        Text("仅当前账号")
                                            .font(.caption2)
                                            .opacity(0.55)
                                    }
                                }
                                .buttonStyle(TVCardRowButtonStyle(selected: false, cornerRadius: 20))

                                HStack {
                                    Text("Lutra for Apple TV")
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.white.opacity(0.88))
                                    Spacer()
                                    Text("v\(ClientIdentity.appVersion) (\(ClientIdentity.buildNumber))")
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 24)
                                .padding(.vertical, 18)
                                .frame(maxWidth: .infinity)
                                .background(
                                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                                        .fill(Color.white.opacity(0.04))
                                )
                            }
                        }
                    }
                    .frame(maxWidth: 1120, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 64)
                .padding(.top, 36)
                .padding(.bottom, 96)
            }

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
        .onAppear {
            bufferProfile = .current
            assMode = .current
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
                showToast("已删除服务器配置")
            }
        } message: { prof in
            Text("将移除「\(prof.name)」的本地登录配置、已下载字幕及剧集偏好，不会删除 Emby 服务器上的任何媒体文件。")
        }
    }

    @ViewBuilder
    private func settingsGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(title)
                .font(.callout)
                .fontWeight(.bold)
                .foregroundStyle(.white.opacity(0.76))
                .padding(.leading, 8)
            content()
        }
        .focusSection()
    }

    @ViewBuilder
    private func inlineOptionRow<Content: View>(title: String, @ViewBuilder control: () -> Content) -> some View {
        HStack(spacing: 24) {
            Text(title)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.white.opacity(0.88))
                .frame(minWidth: 220, alignment: .leading)
            Spacer(minLength: 16)
            control()
        }
        .focusSection()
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
        case .universalMetal: return "MPV（推荐）"
        case .nativeAVKit: return "AVPlayer"
        }
    }
}

private struct TVDestructiveRowLabel: View {
    let title: String
    let systemImage: String
    @Environment(\.isFocused) private var isFocused

    var body: some View {
        HStack {
            Label(title, systemImage: systemImage)
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(isFocused ? Color(red: 0.72, green: 0.08, blue: 0.12) : TVPalette.destructiveRed)
            Spacer()
        }
    }
}
