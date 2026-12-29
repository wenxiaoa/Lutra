import SwiftUI
import AppKit

// MARK: - Infuse / Apple TV Style Server Connection View

struct LoginView: View {
    @ObservedObject var emby: EmbyService
    var onConnected: (() -> Void)? = nil

    @ViewState private var serverAddress: String = ""
    @ViewState private var serverAlias: String = ""
    @ViewState private var username: String = ""
    @ViewState private var password: String = ""
    @ViewState private var pendingDeleteProfile: SavedServerProfile? = nil

    private var isSubmitDisabled: Bool {
        serverAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
        emby.isAuthenticating
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Ambient Apple TV Cinema Backdrop
            LinearGradient(
                colors: [
                    Color(red: 0.08, green: 0.10, blue: 0.16),
                    Color(red: 0.04, green: 0.04, blue: 0.06)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            Circle()
                .fill(Color.indigo.opacity(0.18))
                .frame(width: 520, height: 520)
                .blur(radius: 120)
                .offset(x: -220, y: -180)

            Circle()
                .fill(Color.cyan.opacity(0.10))
                .frame(width: 460, height: 460)
                .blur(radius: 120)
                .offset(x: 240, y: 180)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 28) {
                    // Brand Header
                    VStack(spacing: 12) {
                        Image(nsImage: NSApplication.shared.applicationIconImage)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 92, height: 92)
                            .shadow(color: .black.opacity(0.55), radius: 18, y: 8)

                        Text("Lutra")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                            .tracking(0.6)
                            .foregroundStyle(.white)

                        Text("连接你的媒体服务器")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.58))
                    }

                    // Quick Reconnect Saved Servers (if any)
                    if !emby.savedServers.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("已保存的服务器")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.5))

                            ForEach(emby.savedServers) { prof in
                                HStack(spacing: 12) {
                                    Image(systemName: "externaldrive.connected.to.line.below.fill")
                                        .foregroundStyle(.white.opacity(0.88))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(prof.name)
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundStyle(.white)
                                        Text("\(prof.username) · \(prof.activeURL)")
                                            .font(.caption)
                                            .foregroundStyle(.white.opacity(0.5))
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button("进入") {
                                        if emby.applyProfile(prof) {
                                            Task {
                                                await emby.fetchHomeContent(force: true)
                                                onConnected?()
                                            }
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.white)
                                    .foregroundStyle(.black)

                                    Button {
                                        pendingDeleteProfile = prof
                                    } label: {
                                        Image(systemName: "trash")
                                            .foregroundStyle(.white.opacity(0.48))
                                            .frame(width: 24, height: 24)
                                    }
                                    .buttonStyle(.plain)
                                    .interactiveGlassHover(scale: 1.08)
                                }
                                .padding(12)
                                .liquidGlassRounded(cornerRadius: 14)
                            }
                        }
                        .frame(width: 430)
                    }

                    // Connection Form Card
                    VStack(alignment: .leading, spacing: 16) {
                        labeledInput(
                            label: "服务器地址",
                            placeholder: "例如 https://xxx.terminus.media 或 https://host:12345",
                            text: $serverAddress
                        )

                        HStack(spacing: 12) {
                            labeledInput(
                                label: "用户名",
                                placeholder: "Emby 账号用户名",
                                text: $username
                            )

                            VStack(alignment: .leading, spacing: 6) {
                                Text("密码")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.68))
                                SecureField("无密码可留空", text: $password)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 13.5))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                                    )
                            }
                        }

                        labeledInput(
                            label: "备注名称（可选）",
                            placeholder: "例如 终点站 / Terminus+",
                            text: $serverAlias
                        )

                        if let warn = emby.credentialWarning, !warn.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "key.slash.fill")
                                    .foregroundStyle(.orange)
                                Text(warn)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.orange.opacity(0.95))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        if let err = emby.errorMessage, !err.isEmpty {
                            HStack(alignment: .top, spacing: 8) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .foregroundStyle(.red)
                                Text(err)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(.red.opacity(0.95))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(10)
                            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }

                        Button {
                            submitLogin()
                        } label: {
                            HStack(spacing: 8) {
                                if emby.isAuthenticating {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.black)
                                }
                                Text(emby.isAuthenticating ? "正在连接..." : "连接并进入影院")
                                    .font(.system(size: 14.5, weight: .bold))
                            }
                            .foregroundStyle(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .opacity(isSubmitDisabled ? 0.38 : 1.0)
                        .disabled(isSubmitDisabled)
                        .keyboardShortcut(.defaultAction)
                    }
                    .padding(24)
                    .frame(width: 430)
                    .liquidGlassRounded(cornerRadius: 22)
                    .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
                }
                .padding(.vertical, 48)
                .frame(maxWidth: .infinity)
            }

            if onConnected == nil {
                WindowTopDragStrip()
                    .frame(height: 34)
            }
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

    private func labeledInput(label: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.68))
            TextField(placeholder, text: text)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8)
                )
        }
    }

    private func submitLogin() {
        Task {
            let ok = await emby.login(
                server: serverAddress,
                displayName: serverAlias,
                backupLines: [],
                user: username,
                password: password
            )
            if ok {
                onConnected?()
            }
        }
    }
}
