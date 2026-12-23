import SwiftUI

struct TVSettingsView: View {
    @ObservedObject var emby: EmbyService
    var onAddServer: () -> Void

    @State private var bufferProfile: PlaybackBufferProfile = .current
    @State private var assMode: ASSRenderMode = .current
    @State private var manualProxyURL: String = UserDefaults.standard.string(forKey: "lutra_tv_manual_proxy_url") ?? ""
    @State private var assrtToken: String = OnlineSubtitleService.shared.assrtToken
    @State private var newBackupLine: String = ""
    @State private var statusBanner: String?

    var body: some View {
        Form {
            Section("当前服务器与多服务器切换") {
                ForEach(emby.savedServers) { prof in
                    Button {
                        emby.applyProfile(prof)
                        Task { await emby.fetchHomeContent(force: true) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(prof.name)
                                    .font(.system(size: 24, weight: .semibold))
                                Text("\(prof.username) · \(prof.activeURL)")
                                    .font(.system(size: 19))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if prof.id == emby.activeProfileId {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            emby.deleteServerProfile(prof)
                        } label: {
                            Label("删除此服务器", systemImage: "trash")
                        }
                    }
                }

                Button {
                    onAddServer()
                } label: {
                    Label("添加新 Emby 服务器", systemImage: "plus.circle.fill")
                }
            }

            if let active = emby.activeProfile {
                Section("备用线路（防断流一键切换）") {
                    ForEach(active.allLines, id: \.self) { line in
                        Button {
                            Task {
                                await emby.switchLine(to: line)
                                statusBanner = "已切换至线路：\(line)"
                            }
                        } label: {
                            HStack {
                                Text(line)
                                Spacer()
                                if line == active.activeURL {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }

                    TextField("新增备用线路地址", text: $newBackupLine)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.URL)
                    Button("保存备用线路") {
                        emby.addBackupLine(newBackupLine)
                        newBackupLine = ""
                        statusBanner = "已添加备用线路"
                    }
                }
            }

            Section("默认播放引擎") {
                ForEach(PlayerEnginePreference.allCases) { pref in
                    Button {
                        emby.enginePreference = pref
                    } label: {
                        HStack {
                            Text(pref.label)
                            Spacer()
                            if emby.enginePreference == pref {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Section("Apple TV 内存安全缓冲档位（3 GB RAM 优化）") {
                ForEach(PlaybackBufferProfile.allCases) { tier in
                    Button {
                        bufferProfile = tier
                        PlaybackBufferProfile.current = tier
                    } label: {
                        HStack {
                            Text(tier.label)
                            Spacer()
                            if bufferProfile == tier {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Section("ASS 特效字幕渲染") {
                ForEach(ASSRenderMode.allCases) { mode in
                    Button {
                        assMode = mode
                        ASSRenderMode.current = mode
                    } label: {
                        HStack {
                            Text(mode.label)
                            Spacer()
                            if assMode == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Section("网络与外挂字幕源") {
                TextField("可选 HTTP 代理（直连留空，如 10.0.1.167:7890）", text: $manualProxyURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                Button("保存代理设置") {
                    var clean = manualProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty && !clean.lowercased().hasPrefix("http://") && !clean.lowercased().hasPrefix("https://") {
                        clean = "http://" + clean
                    }
                    manualProxyURL = clean
                    UserDefaults.standard.set(clean, forKey: "lutra_tv_manual_proxy_url")
                    statusBanner = clean.isEmpty ? "已恢复直连模式" : "已启用 HTTP 代理：\(clean)"
                }

                SecureField("伪射手网（Assrt）API Token（选填）", text: $assrtToken)
                Button("保存 Assrt Token") {
                    OnlineSubtitleService.shared.updateAssrtToken(assrtToken)
                    statusBanner = "已保存 Assrt Token 到系统钥匙串"
                }
            }

            Section("缓存与账号") {
                Button("清理海报与下载字幕缓存") {
                    ImagePipeline.shared.clearCaches()
                    OnlineSubtitleService.shared.clearAllDownloadedSubtitles()
                    statusBanner = "已清理全部本地图片与字幕缓存"
                }

                Button(role: .destructive) {
                    emby.logout()
                } label: {
                    Text("退出当前服务器登录")
                }
            }

            if let msg = statusBanner {
                Section {
                    Text(msg)
                        .foregroundStyle(.green)
                }
            }

            Section {
                Text("Lutra for Apple TV · v1.3.1 (Build 15) · tvOS 26 Liquid Glass")
                    .font(.system(size: 19))
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("设置")
    }
}
