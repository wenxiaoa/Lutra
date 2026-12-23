import SwiftUI

struct TVLoginView: View {
    @ObservedObject var emby: EmbyService
    var isSheet: Bool = false
    var onDismiss: (() -> Void)? = nil

    @State private var serverURL: String = ""
    @State private var displayName: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var manualProxyURL: String = UserDefaults.standard.string(forKey: "lutra_tv_manual_proxy_url") ?? ""
    @State private var localError: String?

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.04, green: 0.06, blue: 0.11), Color.black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 42) {
                    VStack(spacing: 14) {
                        Image(systemName: "play.tv.fill")
                            .font(.system(size: 72))
                            .foregroundStyle(
                                LinearGradient(
                                    colors: [.white, Color(red: 0.56, green: 0.80, blue: 1.0)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                        Text(isSheet ? "添加 Emby 服务器" : "Lutra for Apple TV")
                            .font(.system(size: 56, weight: .bold))
                            .foregroundStyle(.white)
                        Text("原生 Metal 杜比视界 · ASS 特效字幕 · 可用 iPhone 遥控器快速粘贴地址")
                            .font(.system(size: 24))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .padding(.top, 40)

                    VStack(spacing: 22) {
                        TextField("服务器地址（如 10.0.1.167:8096 或服务器域名）", text: $serverURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.URL)

                        TextField("用户名", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)

                        SecureField("密码（可留空）", text: $password)

                        TextField("备注名称（选填，留空自动获取）", text: $displayName)

                        TextField("可选 HTTP 代理（如 10.0.1.167:7890，直连留空）", text: $manualProxyURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.URL)
                    }
                    .frame(maxWidth: 920)

                    if let err = localError ?? emby.errorMessage, !err.isEmpty {
                        Text(err)
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.45))
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 920)
                    }

                    HStack(spacing: 28) {
                        Button {
                            Task { await submitLogin() }
                        } label: {
                            HStack(spacing: 14) {
                                if emby.isAuthenticating {
                                    ProgressView()
                                }
                                Text(emby.isAuthenticating ? "正在连接..." : "连接媒体库")
                                    .font(.system(size: 26, weight: .semibold))
                            }
                        }
                        .buttonStyle(TVGlassPillButtonStyle(prominent: true))
                        .disabled(emby.isAuthenticating)

                        if isSheet, let onDismiss {
                            Button("取消") {
                                onDismiss()
                            }
                            .buttonStyle(TVGlassPillButtonStyle(prominent: false))
                        }
                    }

                    if !emby.savedServers.isEmpty && !isSheet {
                        VStack(alignment: .leading, spacing: 18) {
                            Text("已保存的服务器")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.8))
                            ForEach(emby.savedServers) { prof in
                                Button {
                                    emby.applyProfile(prof)
                                    Task { await emby.fetchHomeContent(force: true) }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(prof.name)
                                                .font(.system(size: 24, weight: .semibold))
                                            Text("\(prof.username) · \(prof.activeURL)")
                                                .font(.system(size: 20))
                                                .foregroundStyle(.white.opacity(0.65))
                                        }
                                        Spacer()
                                        Image(systemName: "arrow.right.circle.fill")
                                            .font(.system(size: 28))
                                    }
                                    .padding(.horizontal, 28)
                                    .padding(.vertical, 18)
                                    .frame(maxWidth: 920)
                                }
                                .tvLiquidGlassRounded(cornerRadius: 20, interactive: true)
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
        var cleanProxy = manualProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanProxy.isEmpty && !cleanProxy.lowercased().hasPrefix("http://") && !cleanProxy.lowercased().hasPrefix("https://") {
            cleanProxy = "http://" + cleanProxy
        }
        UserDefaults.standard.set(cleanProxy, forKey: "lutra_tv_manual_proxy_url")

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
