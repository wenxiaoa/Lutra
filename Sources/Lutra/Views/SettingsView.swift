import SwiftUI
import AppKit

// MARK: - Full-Page Liquid Glass Settings View (Top Nav Tab #4: "设置")

struct SettingsView: View {
    @ObservedObject var emby: EmbyService
    let isWindowFullscreen: Bool
    let onAddNewServer: () -> Void

    @ViewState private var newBackupLine: String = ""
    @ViewState private var isRefreshing: Bool = false
    @ViewState private var imageCacheBytes: Int = 0
    @ViewState private var subtitleCacheBytes: Int = 0
    @ViewState private var didClearImageToast: Bool = false
    @ViewState private var didClearSubsToast: Bool = false
    @ViewState private var didCopyDiagnosticsToast: Bool = false
    @ViewState private var confirmDeleteSubtitles: Bool = false
    @ViewState private var confirmDeleteProfile: SavedServerProfile? = nil
    @ViewState private var assrtTokenInput: String = ""
    @ViewState private var assrtStatusText: String? = nil
    @ViewState private var assrtStatusIsError: Bool = false
    @ViewState private var assrtToastTask: Task<Void, Never>? = nil
    @ViewState private var clearImageToastTask: Task<Void, Never>? = nil
    @ViewState private var clearSubsToastTask: Task<Void, Never>? = nil
    @ViewState private var copyDiagToastTask: Task<Void, Never>? = nil
    @ViewState private var isCheckingUpdate: Bool = false
    @ViewState private var updateStatusText: String? = nil
    @ViewState private var latestReleaseURL: URL? = nil
    @ViewState private var bufferProfile: PlaybackBufferProfile = PlaybackBufferProfile(
        rawValue: UserDefaults.standard.string(forKey: PlaybackBufferProfile.storageKey) ?? ""
    ) ?? .peakEvening

    private static var currentAppVersion: String { ClientIdentity.appVersion }

    var body: some View {
        ZStack {
            // Subtle ambient color fields so Liquid Glass panels refract rich depth
            ZStack {
                Circle()
                    .fill(Color.indigo.opacity(0.16))
                    .frame(width: 520, height: 520)
                    .blur(radius: 130)
                    .offset(x: -260, y: -160)

                Circle()
                    .fill(Color.cyan.opacity(0.10))
                    .frame(width: 440, height: 440)
                    .blur(radius: 130)
                    .offset(x: 280, y: 160)
            }
            .allowsHitTesting(false)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 24) {
                    // 1. Current Server & Account Card (No redundant "设置" heading — directly starts cleanly below top nav!)
                    if let prof = emby.activeProfile {
                        VStack(alignment: .leading, spacing: 16) {
                            HStack(spacing: 14) {
                                ZStack {
                                    Circle()
                                        .fill(Color.white.opacity(0.14))
                                        .frame(width: 44, height: 44)
                                    Image(systemName: "externaldrive.connected.to.line.below.fill")
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.95))
                                }

                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 8) {
                                        Text(prof.name)
                                            .font(.system(size: 17, weight: .bold))
                                            .foregroundStyle(.white)
                                        Text("已连接")
                                            .font(.system(size: 11, weight: .bold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 8.5)
                                            .padding(.vertical, 2.5)
                                            .background(Color.white.opacity(0.94), in: Capsule())
                                        HStack(spacing: 3.5) {
                                            Image(systemName: "lock.shield.fill")
                                                .font(.system(size: 10))
                                            Text("钥匙串加密")
                                                .font(.system(size: 10.5, weight: .semibold))
                                        }
                                        .foregroundStyle(.white.opacity(0.75))
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 2.5)
                                        .background(Color.white.opacity(0.08), in: Capsule())
                                    }

                                    Text("\(prof.username)  ·  \(emby.serverURL)")
                                        .font(.system(size: 13))
                                        .foregroundStyle(.white.opacity(0.62))
                                        .lineLimit(1)
                                }

                                Spacer()

                                Button {
                                    guard !isRefreshing else { return }
                                    isRefreshing = true
                                    Task {
                                        await emby.fetchHomeContent(force: true)
                                        isRefreshing = false
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        if isRefreshing {
                                            ProgressView()
                                                .controlSize(.small)
                                                .tint(.white)
                                        } else {
                                            Image(systemName: "arrow.clockwise")
                                                .font(.system(size: 11.5, weight: .semibold))
                                        }
                                        Text(isRefreshing ? "正在同步..." : "刷新媒体库")
                                            .font(.system(size: 12.5, weight: .semibold))
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7.5)
                                    .liquidGlassCapsule(interactive: true)
                                }
                                .buttonStyle(.plain)

                                Button {
                                    emby.logout()
                                } label: {
                                    Text("退出账号")
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(.red.opacity(0.95))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 7.5)
                                        .liquidGlassCapsule(interactive: true, tint: .red.opacity(0.18))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(22)
                        .liquidGlassRounded(cornerRadius: 20)

                        // 2. Server Lines / Backup Routes Card
                        VStack(alignment: .leading, spacing: 14) {
                            Text("服务器线路切换")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))

                            VStack(spacing: 8) {
                                ForEach(prof.allLines, id: \.self) { line in
                                    let isActive = (line == emby.serverURL)
                                    let isBackup = prof.backupURLs.contains(line)

                                    HStack(spacing: 12) {
                                        Button {
                                            guard !isActive else { return }
                                            Task { await emby.switchLine(to: line) }
                                        } label: {
                                            HStack(spacing: 10) {
                                                Image(systemName: isActive ? "checkmark.circle.fill" : "circle")
                                                    .font(.system(size: 15, weight: .semibold))
                                                    .foregroundStyle(isActive ? .white : .white.opacity(0.4))

                                                Text(line)
                                                    .font(.system(size: 13.5, weight: isActive ? .semibold : .regular, design: .monospaced))
                                                    .foregroundStyle(.white.opacity(isActive ? 0.96 : 0.72))
                                                    .lineLimit(1)

                                                if line == prof.primaryURL {
                                                    Text("主线路")
                                                        .font(.system(size: 10.5, weight: .semibold))
                                                        .foregroundStyle(.white.opacity(0.6))
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 2)
                                                        .background(Color.white.opacity(0.08), in: Capsule())
                                                }

                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        if isBackup {
                                            Button {
                                                emby.removeBackupLine(line)
                                            } label: {
                                                Image(systemName: "trash")
                                                    .font(.system(size: 12.5))
                                                    .foregroundStyle(.white.opacity(0.48))
                                            }
                                            .buttonStyle(.plain)
                                            .help("移除此备用线路")
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(isActive ? Color.white.opacity(0.09) : Color.white.opacity(0.035))
                                    )
                                }
                            }

                            HStack(spacing: 10) {
                                TextField("输入备用线路地址（如 https://host:port）", text: $newBackupLine)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 9)
                                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                                    )

                                Button {
                                    emby.addBackupLine(newBackupLine)
                                    newBackupLine = ""
                                } label: {
                                    Text("添加线路")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.black)
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9)
                                        .background(Color.white.opacity(0.92), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .disabled(newBackupLine.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        .padding(22)
                        .liquidGlassRounded(cornerRadius: 20)
                    }

                    // 3. Playback Engine Card
                    VStack(alignment: .leading, spacing: 14) {
                        Text("播放内核")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.95))

                        VStack(spacing: 8) {
                            ForEach(PlayerEnginePreference.allCases) { eng in
                                let isChosen = (emby.enginePreference == eng)
                                Button {
                                    emby.enginePreference = eng
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(isChosen ? .white : .white.opacity(0.4))

                                        Text(eng.label)
                                            .font(.system(size: 13.5, weight: isChosen ? .semibold : .regular))
                                            .foregroundStyle(.white.opacity(isChosen ? 0.96 : 0.72))

                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(isChosen ? Color.white.opacity(0.10) : Color.white.opacity(0.035))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(22)
                    .liquidGlassRounded(cornerRadius: 20)

                    // 3b. Compliant Single-Stream Readahead Buffer Card ("网络缓冲与晚高峰抗卡顿")
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("网络缓冲与晚高峰抗卡顿")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))
                            Text("采用官方允许的播放器单连接顺序内存预读策略，播放中也可在控制栏「更多选项」随时无感切换")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.52))
                        }

                        VStack(spacing: 8) {
                            ForEach(PlaybackBufferProfile.allCases) { profile in
                                let isChosen = (bufferProfile == profile)
                                Button {
                                    bufferProfile = profile
                                    UserDefaults.standard.set(profile.rawValue, forKey: PlaybackBufferProfile.storageKey)
                                } label: {
                                    HStack(alignment: .top, spacing: 12) {
                                        Image(systemName: isChosen ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(isChosen ? .white : .white.opacity(0.4))
                                            .padding(.top, 1)

                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack(spacing: 8) {
                                                Text(profile.shortLabel)
                                                    .font(.system(size: 13.5, weight: isChosen ? .semibold : .medium))
                                                    .foregroundStyle(.white.opacity(isChosen ? 0.96 : 0.78))
                                                if profile == .peakEvening {
                                                    Text("默认推荐")
                                                        .font(.system(size: 10, weight: .bold))
                                                        .foregroundStyle(.black)
                                                        .padding(.horizontal, 7)
                                                        .padding(.vertical, 2)
                                                        .background(Color.white.opacity(0.92), in: Capsule())
                                                }
                                            }
                                            Text(profile.settingsSubtitle)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(.white.opacity(0.50))
                                                .fixedSize(horizontal: false, vertical: true)
                                        }

                                        Spacer()
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 11)
                                    .background(
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .fill(isChosen ? Color.white.opacity(0.10) : Color.white.opacity(0.035))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        HStack(alignment: .top, spacing: 9) {
                            Image(systemName: "shield.lefthalf.filled.badge.checkmark")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.76))
                                .padding(.top, 1)
                            Text("合规防封提示：服务端明确严禁使用下载工具离线缓存或批量拉取视频文件（触发流量风控将自动封号）。大内存单流顺序预读完全符合单设备 1 路并发规范——周末晚高峰开场暂停片刻即可提前缓冲数十分钟正片；若使用国内直连/中转线路，请确保代理规则配置为 DIRECT 直连。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.white.opacity(0.56))
                                .lineSpacing(2)
                        }
                        .padding(12)
                        .background(
                            RoundedRectangle(cornerRadius: 11, style: .continuous)
                                .fill(Color.white.opacity(0.04))
                        )
                    }
                    .padding(22)
                    .liquidGlassRounded(cornerRadius: 20)

                    // 4. Home Library Visibility & Ordering Card ("首页媒体库展示管理")
                    if !emby.orderedAllLibraries.isEmpty {
                        let orderedLibs = emby.orderedAllLibraries
                        VStack(alignment: .leading, spacing: 14) {
                            HStack(alignment: .center) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("首页媒体库展示管理")
                                        .font(.system(size: 15.5, weight: .bold))
                                        .foregroundStyle(.white.opacity(0.95))
                                    Text("调整首页快捷频道与内容货架的排序及显隐（排在前面的启用媒体库将优先作为首页货架加载）")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.52))
                                }

                                Spacer()

                                Button {
                                    emby.resetLibraryDisplayPreferences()
                                } label: {
                                    Text("恢复默认")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.88))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .liquidGlassCapsule(interactive: true)
                                }
                                .buttonStyle(.plain)
                            }

                            VStack(spacing: 6) {
                                ForEach(Array(orderedLibs.enumerated()), id: \.element.Id) { idx, lib in
                                    let hidden = emby.isLibraryHidden(lib.Id)
                                    HStack(spacing: 10) {
                                        Text("\(idx + 1)")
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(.white.opacity(hidden ? 0.28 : 0.55))
                                            .frame(width: 22, alignment: .trailing)

                                        Text(lib.Name)
                                            .font(.system(size: 13.5, weight: hidden ? .regular : .semibold))
                                            .foregroundStyle(.white.opacity(hidden ? 0.42 : 0.94))
                                            .lineLimit(1)

                                        Spacer(minLength: 10)

                                        HStack(spacing: 4) {
                                            Button {
                                                emby.moveLibraryToTop(libId: lib.Id)
                                            } label: {
                                                Image(systemName: "arrow.up.to.line")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(.white.opacity(idx == 0 ? 0.2 : 0.72))
                                                    .frame(width: 26, height: 26)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx == 0)
                                            .help("置顶")

                                            Button {
                                                emby.moveLibrary(libId: lib.Id, offset: -1)
                                            } label: {
                                                Image(systemName: "chevron.up")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(.white.opacity(idx == 0 ? 0.2 : 0.72))
                                                    .frame(width: 26, height: 26)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx == 0)
                                            .help("上移")

                                            Button {
                                                emby.moveLibrary(libId: lib.Id, offset: 1)
                                            } label: {
                                                Image(systemName: "chevron.down")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundStyle(.white.opacity(idx == orderedLibs.count - 1 ? 0.2 : 0.72))
                                                    .frame(width: 26, height: 26)
                                            }
                                            .buttonStyle(.plain)
                                            .disabled(idx == orderedLibs.count - 1)
                                            .help("下移")
                                        }

                                        Button {
                                            emby.toggleLibraryVisibility(lib.Id)
                                        } label: {
                                            HStack(spacing: 4) {
                                                Image(systemName: hidden ? "eye.slash" : "eye.fill")
                                                    .font(.system(size: 10.5, weight: .bold))
                                                Text(hidden ? "已隐藏" : "显示")
                                                    .font(.system(size: 11.5, weight: .semibold))
                                            }
                                            .foregroundStyle(hidden ? .white.opacity(0.58) : .black)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(
                                                hidden ? Color.white.opacity(0.08) : Color.white.opacity(0.94),
                                                in: Capsule()
                                            )
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                                            .fill(Color.white.opacity(hidden ? 0.02 : 0.055))
                                    )
                                }
                            }
                        }
                        .padding(22)
                        .liquidGlassRounded(cornerRadius: 20)
                    }

                    // 5. Multi-Server Profiles Card
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Text("媒体服务器档案")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))

                            Spacer()

                            Button(action: onAddNewServer) {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11.5, weight: .bold))
                                    Text("添加服务器")
                                        .font(.system(size: 12.5, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }

                        ForEach(emby.savedServers) { prof in
                            let isCurrent = (prof.id == emby.activeProfileId)
                            HStack(spacing: 12) {
                                Image(systemName: isCurrent ? "checkmark.seal.fill" : "server.rack")
                                    .foregroundStyle(isCurrent ? .white : .white.opacity(0.55))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(prof.name)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                    Text("\(prof.username)  ·  \(prof.activeURL)")
                                        .font(.system(size: 12))
                                        .foregroundStyle(.white.opacity(0.5))
                                        .lineLimit(1)
                                }

                                Spacer()

                                if !isCurrent {
                                    Button {
                                        emby.applyProfile(prof)
                                        Task { await emby.fetchHomeContent(force: true) }
                                    } label: {
                                        Text("切换")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(.black)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 5.5)
                                            .background(Color.white, in: Capsule())
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        confirmDeleteProfile = prof
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(.white.opacity(0.45))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("删除服务器档案 \(prof.name)")
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isCurrent ? Color.white.opacity(0.08) : Color.white.opacity(0.035))
                            )
                        }
                    }
                    .padding(22)
                    .liquidGlassRounded(cornerRadius: 20)

                    // 5A. Online Subtitle Search & Optional Assrt API Token Card
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("在线字幕搜索源")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))
                            Text("默认已内置免配置的云端智能片源字幕库、OpenSubtitles 与服务端远程字幕；可额外填入伪射手网（assrt.net）API Token 扩展冷门字幕源（加密存储于 macOS 钥匙串）")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.52))
                        }

                        HStack(spacing: 10) {
                            SecureField("可选：输入 assrt.net API Token...", text: $assrtTokenInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.white.opacity(0.06))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
                                        )
                                )

                            Button {
                                let res = OnlineSubtitleService.shared.updateAssrtToken(assrtTokenInput)
                                withAnimation(.easeOut(duration: 0.2)) {
                                    if res.isSuccess {
                                        assrtStatusIsError = false
                                        assrtStatusText = "已保存"
                                    } else {
                                        assrtStatusIsError = true
                                        assrtStatusText = res.errorDescription ?? "钥匙串保存失败"
                                    }
                                }
                                if res.isSuccess {
                                    assrtToastTask?.cancel()
                                    assrtToastTask = Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                                        guard !Task.isCancelled else { return }
                                        withAnimation(.easeOut(duration: 0.2)) {
                                            if !assrtStatusIsError { assrtStatusText = nil }
                                        }
                                    }
                                }
                            } label: {
                                Text((assrtStatusText == "已保存") ? "已保存" : "保存密钥")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                                    .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }

                        if let msg = assrtStatusText, assrtStatusIsError {
                            Text(msg)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.red.opacity(0.95))
                        }
                    }
                    .padding(22)
                    .liquidGlassRounded(cornerRadius: 20)

                    // 5B. Separated Artwork Cache & Downloaded Subtitles Management Card
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("存储与本地文件")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))
                            Text("图片缓存可随时安全重建；已下载字幕会按账号隔离保存，删除前需要二次确认")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.52))
                        }

                        HStack(alignment: .center) {
                            Text("海报与背景图磁盘缓存")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                            Spacer()
                            HStack(spacing: 12) {
                                Text(didClearImageToast ? "已清空" : Self.formatBytes(imageCacheBytes))
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.82))
                                Button {
                                    ImagePipeline.shared.clearDiskAndMemoryCaches()
                                    imageCacheBytes = ImagePipeline.shared.diskCacheUsageBytes()
                                    withAnimation(.easeOut(duration: 0.2)) { didClearImageToast = true }
                                    clearImageToastTask?.cancel()
                                    clearImageToastTask = Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                                        guard !Task.isCancelled else { return }
                                        withAnimation(.easeOut(duration: 0.2)) { didClearImageToast = false }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "photo.on.rectangle")
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text("清空图片缓存")
                                            .font(.system(size: 12.5, weight: .semibold))
                                    }
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .liquidGlassCapsule(interactive: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        Divider().opacity(0.14)

                        HStack(alignment: .center) {
                            Text("已下载的外挂字幕")
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.88))
                            Spacer()
                            HStack(spacing: 12) {
                                Text(didClearSubsToast ? "已删除" : Self.formatBytes(subtitleCacheBytes))
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.82))
                                Button {
                                    confirmDeleteSubtitles = true
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "trash")
                                            .font(.system(size: 11.5, weight: .semibold))
                                        Text("删除已下载字幕")
                                            .font(.system(size: 12.5, weight: .semibold))
                                    }
                                    .foregroundStyle(.red.opacity(0.95))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .liquidGlassCapsule(interactive: true, tint: .red.opacity(0.14))
                                }
                                .buttonStyle(.plain)
                                .disabled(subtitleCacheBytes == 0)
                            }
                        }

                        Divider().opacity(0.14)

                        HStack(alignment: .center) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("诊断与排障")
                                    .font(.system(size: 13.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.88))
                                Text("仅包含脱敏路由模板、状态码与耗时，不含账号、地址或片名")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.white.opacity(0.48))
                            }
                            Spacer()
                            Button {
                                let summary = DiagnosticsLogger.shared.exportSanitizedSummary(
                                    engineName: emby.enginePreference.rawValue,
                                    bufferProfile: bufferProfile.rawValue
                                )
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(summary, forType: .string)
                                withAnimation(.easeOut(duration: 0.2)) { didCopyDiagnosticsToast = true }
                                copyDiagToastTask?.cancel()
                                copyDiagToastTask = Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                                    guard !Task.isCancelled else { return }
                                    withAnimation(.easeOut(duration: 0.2)) { didCopyDiagnosticsToast = false }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: didCopyDiagnosticsToast ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 11.5, weight: .semibold))
                                    Text(didCopyDiagnosticsToast ? "已复制" : "复制脱敏诊断摘要")
                                        .font(.system(size: 12.5, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(22)
                    .liquidGlassRounded(cornerRadius: 20)

                    // 6. Lutra Brand Footer & One-Click GitHub Update Checker
                    HStack(spacing: 12) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 38, height: 38)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Lutra")
                                .font(.system(size: 14, weight: .bold, design: .rounded))
                                .foregroundStyle(.white.opacity(0.92))
                            Text("Version \(Self.currentAppVersion)  ·  Native Liquid Glass Cinema")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.45))
                        }

                        Spacer()

                        if let releaseURL = latestReleaseURL, let status = updateStatusText {
                            Button {
                                NSWorkspace.shared.open(releaseURL)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(status)
                                        .font(.system(size: 12, weight: .bold))
                                }
                                .foregroundStyle(.black)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6.5)
                                .background(Color.white.opacity(0.95), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        } else {
                            if let status = updateStatusText {
                                Text(status)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.62))
                            }

                            Button {
                                Task { await checkForGitHubUpdate() }
                            } label: {
                                HStack(spacing: 5) {
                                    if isCheckingUpdate {
                                        ProgressView()
                                            .controlSize(.mini)
                                            .tint(.white)
                                    } else {
                                        Image(systemName: "arrow.triangle.2.circlepath")
                                            .font(.system(size: 11, weight: .semibold))
                                    }
                                    Text("检查更新")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundStyle(.white.opacity(0.88))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 6.5)
                                .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                            .disabled(isCheckingUpdate)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .liquidGlassRounded(cornerRadius: 16, clear: true)
                }
                .frame(maxWidth: 780)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 40)
                .padding(.top, isWindowFullscreen ? 104 : 90)
                .padding(.bottom, 64)
            }
        }
        .onAppear {
            imageCacheBytes = ImagePipeline.shared.diskCacheUsageBytes()
            subtitleCacheBytes = OnlineSubtitleService.shared.diskUsageBytes()
            assrtTokenInput = OnlineSubtitleService.shared.assrtToken
        }
        .onDisappear {
            assrtToastTask?.cancel()
            clearImageToastTask?.cancel()
            clearSubsToastTask?.cancel()
            copyDiagToastTask?.cancel()
        }
        .confirmationDialog(
            "确定要删除全部已下载的外挂字幕吗？",
            isPresented: $confirmDeleteSubtitles,
            titleVisibility: .visible
        ) {
            Button("删除所有已下载字幕", role: .destructive) {
                OnlineSubtitleService.shared.clearAllDownloadedSubtitles()
                subtitleCacheBytes = OnlineSubtitleService.shared.diskUsageBytes()
                withAnimation(.easeOut(duration: 0.2)) { didClearSubsToast = true }
                clearSubsToastTask?.cancel()
                clearSubsToastTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_800_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeOut(duration: 0.2)) { didClearSubsToast = false }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("该操作会删除本地所有账号保存的在线字幕文件，且无法撤销。")
        }
        .confirmationDialog(
            "确定要删除服务器档案“\(confirmDeleteProfile?.name ?? "")”吗？",
            isPresented: Binding(
                get: { confirmDeleteProfile != nil },
                set: { if !$0 { confirmDeleteProfile = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除档案与本地凭据", role: .destructive) {
                if let prof = confirmDeleteProfile {
                    emby.deleteServerProfile(prof)
                }
                confirmDeleteProfile = nil
            }
            Button("取消", role: .cancel) {
                confirmDeleteProfile = nil
            }
        } message: {
            Text("将同时移除钥匙串中的登录凭据以及该账号的播放记忆、搜索历史和已下载外挂字幕。")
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

        let updateSession = NetworkSessionFactory.makeEphemeralSession(
            timeout: 8,
            resourceTimeout: 10,
            userAgent: ClientIdentity.userAgent
        )
        defer { updateSession.invalidateAndCancel() }

        var req = URLRequest(url: apiURL)
        req.timeoutInterval = 8
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        guard let (data, res) = try? await updateSession.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let release = try? JSONDecoder().decode(GitHubLatestReleaseDTO.self, from: data),
              let rawTag = release.tag_name else {
            updateStatusText = "暂时无法连接更新源"
            return
        }

        let cleanRemote = rawTag.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        if Self.isVersion(cleanRemote, newerThan: Self.currentAppVersion) {
            let dmgURLString = release.assets?.first(where: { ($0.name ?? "").lowercased().hasSuffix(".dmg") })?.browser_download_url
                ?? release.html_url
            if let str = dmgURLString, let url = URL(string: str) {
                latestReleaseURL = url
                updateStatusText = "下载新版 v\(cleanRemote)"
            }
        } else {
            latestReleaseURL = nil
            updateStatusText = "已是最新版本"
        }
    }

    private static func isVersion(_ remote: String, newerThan local: String) -> Bool {
        let rParts = remote.split(separator: ".").map { Int($0) ?? 0 }
        let lParts = local.split(separator: ".").map { Int($0) ?? 0 }
        let count = max(rParts.count, lParts.count)
        for i in 0..<count {
            let rv = i < rParts.count ? rParts[i] : 0
            let lv = i < lParts.count ? lParts[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
}
