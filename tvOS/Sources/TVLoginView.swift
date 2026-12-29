import SwiftUI

struct TVLoginView: View {
    @ObservedObject var emby: EmbyService
    var isSheet: Bool = false
    var onDismiss: (() -> Void)? = nil

    @State private var serverURL: String = ""
    @State private var displayName: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var localError: String?

    var body: some View {
        ZStack {
            TVCinemaBackdrop()

            ScrollView {
                VStack(spacing: 42) {
                    VStack(spacing: 14) {
                        Image(systemName: "play.tv.fill")
                            .font(.system(size: 72))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [.white, Color.white.opacity(0.68)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        Text(isSheet ? "添加服务器" : "Lutra for Apple TV")
                            .font(.title2)
                            .fontWeight(.bold)
                            .foregroundStyle(.primary)
                    }
                    .padding(.top, 60)

                    VStack(spacing: 22) {
                        TextField("服务器地址", text: $serverURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.URL)

                        TextField("用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)

                        SecureField("密码", text: $password)

                        TextField("备注名称", text: $displayName)
                    }
                    .frame(maxWidth: 920)

                    if let warning = emby.credentialWarning, !warning.isEmpty {
                        Text(warning)
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 920)
                    }

                    if let err = localError ?? emby.errorMessage, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .fontWeight(.medium)
                            .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 920)
                    }

                    if emby.activeProxy != nil {
                        HStack(spacing: 20) {
                            Text("检测到旧版手动代理配置")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Button("恢复系统网络设置") {
                                _ = try? emby.updateManualProxy("")
                                localError = nil
                            }
                            .tvGlassActionButtonStyle(prominent: false)
                        }
                        .frame(maxWidth: 920)
                    }

                    TVGlassContainer(spacing: 28) {
                        HStack(spacing: 28) {
                            Button {
                                Task { await submitLogin() }
                            } label: {
                                HStack(spacing: 14) {
                                    if emby.isAuthenticating {
                                        ProgressView()
                                    }
                                    Text(emby.isAuthenticating ? "正在连接..." : "连接媒体库")
                                        .font(.caption)
                                        .fontWeight(.semibold)
                                }
                            }
                            .tvGlassActionButtonStyle(prominent: true)
                            .disabled(emby.isAuthenticating)

                            if isSheet, let onDismiss {
                                Button("取消") {
                                    onDismiss()
                                }
                                .tvGlassActionButtonStyle(prominent: false)
                            }
                        }
                    }

                    if !emby.savedServers.isEmpty && !isSheet {
                        VStack(alignment: .leading, spacing: 18) {
                            Text("已保存的服务器")
                                .font(.caption)
                                .fontWeight(.semibold)
                                .foregroundStyle(.secondary)
                            ForEach(emby.savedServers) { prof in
                                Button {
                                    if emby.applyProfile(prof) {
                                        localError = nil
                                        Task { await emby.fetchHomeContent(force: true) }
                                    } else {
                                        localError = emby.errorMessage ?? "该服务器缺少有效凭据，请重新输入密码登录"
                                    }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(prof.name)
                                                .font(.caption)
                                                .fontWeight(.semibold)
                                            Text("\(prof.username) · \(prof.activeURL)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        Image(systemName: "arrow.right.circle.fill")
                                            .font(.body)
                                    }
                                    .padding(.horizontal, 28)
                                    .padding(.vertical, 18)
                                    .frame(maxWidth: 920)
                                }
                                .tvGlassActionButtonStyle(prominent: false)
                            }
                        }
                        .padding(.top, 20)
                    }
                }
                .padding(.horizontal, 80)
                .padding(.bottom, 80)
            }
        }
    }

    private func submitLogin() async {
        localError = nil

        let ok = await emby.login(
            server: serverURL,
            displayName: displayName,
            backupLines: [],
            user: username,
            password: password
        )
        if ok {
            onDismiss?()
        } else {
            localError = emby.errorMessage ?? "连接失败，请核对地址与凭据"
        }
    }
}
