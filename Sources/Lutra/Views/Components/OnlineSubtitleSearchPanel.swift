import AppKit
import SwiftUI

// MARK: - Native Solarium Liquid Glass Online Subtitle Search Panel
// Works seamlessly both as an in-player right-side floating drawer and as a pre-playback modal sheet on MediaDetailView.

struct OnlineSubtitleSearchPanel: View {
    let item: EmbyItem
    let rawSourceFileName: String?
    let targetDurationSeconds: Double
    @ObservedObject var emby: EmbyService
    var mpvController: MPVPlayerController? = nil
    var panelWidth: CGFloat = 396
    var maxPanelHeight: CGFloat = 520
    let onSubtitleDownloaded: (_ saved: SavedLocalSubtitle, _ localURL: URL, _ utf8Content: String) -> Void
    let onClose: () -> Void

    @ObservedObject private var subtitleService = OnlineSubtitleService.shared

    @ViewState private var queryText: String = ""
    @ViewState private var selectedFilter: SubtitleLanguageFilter = .all
    @ViewState private var results: [OnlineSubtitleCandidate] = []
    @ViewState private var isSearching: Bool = true
    @ViewState private var downloadingId: String? = nil
    @ViewState private var activeDownloadedId: String? = nil
    @ViewState private var errorBanner: String? = nil
    @ViewState private var warningBanner: String? = nil
    @ViewState private var showAssrtTokenBar: Bool = false
    @ViewState private var assrtTokenDraft: String = ""

    private var filteredResults: [OnlineSubtitleCandidate] {
        results.filter { $0.matches(filter: selectedFilter) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 1. Header Row
            HStack(spacing: 8) {
                Image(systemName: "captions.bubble.fill")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))

                Text("在线搜索字幕")
                    .font(.system(size: 14.5, weight: .bold))
                    .foregroundStyle(.white)

                if !isSearching && !filteredResults.isEmpty {
                    Text("\(filteredResults.count)")
                        .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.72))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }

                Spacer(minLength: 4)

                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        assrtTokenDraft = subtitleService.assrtToken
                        showAssrtTokenBar.toggle()
                    }
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: subtitleService.assrtToken.isEmpty ? "key" : "key.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("射手源")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white.opacity(showAssrtTokenBar || !subtitleService.assrtToken.isEmpty ? 0.92 : 0.58))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        Capsule().fill(Color.white.opacity(showAssrtTokenBar ? 0.18 : 0.08))
                    )
                }
                .buttonStyle(.plain)
                .help("配置可选的伪射手网 (assrt.net) API Token 扩展源")

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)

            // Optional Inline Assrt Token Input Bar
            if showAssrtTokenBar {
                HStack(spacing: 8) {
                    SecureField("可选：输入 assrt.net API Token 扩展片源", text: $assrtTokenDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white)

                    Button {
                        let res = subtitleService.updateAssrtToken(assrtTokenDraft)
                        if res.isSuccess {
                            withAnimation(.easeOut(duration: 0.16)) {
                                showAssrtTokenBar = false
                            }
                            Task { await performSearch(useCustomText: false) }
                        } else {
                            errorBanner = res.errorDescription ?? "无法将射手网 API Token 写入钥匙串"
                        }
                    } label: {
                        Text("保存")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Color.white.opacity(0.94), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.6)
                        )
                )
                .padding(.horizontal, 14)
            }

            // 2. Editable Keyword Search Bar
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))

                TextField("输入片名、英文原名或 S01E01 关键词...", text: $queryText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white)
                    .onSubmit {
                        Task { await performSearch(useCustomText: true) }
                    }

                if !queryText.isEmpty {
                    Button {
                        queryText = OnlineSubtitleService.defaultQuery(for: item)
                        Task { await performSearch(useCustomText: false) }
                    } label: {
                        Image(systemName: "arrow.counterclockwise.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.white.opacity(0.45))
                    }
                    .buttonStyle(.plain)
                    .help("重置为智能默认匹配")
                }

                Button {
                    Task { await performSearch(useCustomText: true) }
                } label: {
                    Text("搜索")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 4.5)
                        .background(Color.white.opacity(0.94), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isSearching)
            }
            .padding(.leading, 11)
            .padding(.trailing, 6)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.white.opacity(0.09))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.15), lineWidth: 0.6)
                    )
            )
            .padding(.horizontal, 14)

            // 3. Language Filter Pills
            HStack(spacing: 6) {
                ForEach(SubtitleLanguageFilter.allCases) { filter in
                    let isSelected = (selectedFilter == filter)
                    Button {
                        selectedFilter = filter
                    } label: {
                        Text(filter.rawValue)
                            .font(.system(size: 11.5, weight: isSelected ? .bold : .medium))
                            .foregroundStyle(isSelected ? .black : .white.opacity(0.80))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4.5)
                            .background(
                                Capsule().fill(isSelected ? Color.white.opacity(0.95) : Color.white.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)

            if let err = errorBanner {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11.5))
                    Text(err)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Color(red: 1.0, green: 0.65, blue: 0.62))
                .padding(.horizontal, 16)
            } else if let warn = warningBanner {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle.fill")
                        .font(.system(size: 11.5))
                    Text(warn)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(2)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Color(red: 0.98, green: 0.84, blue: 0.48))
                .padding(.horizontal, 16)
            }

            Divider()
                .opacity(0.16)
                .padding(.horizontal, 14)

            // 4. Subtitle Candidate Results List
            if isSearching {
                VStack(spacing: 10) {
                    Spacer(minLength: 24)
                    ProgressView()
                        .controlSize(.regular)
                        .tint(.white)
                    Text("正在检索云端字幕与 OpenSubtitles...")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else if filteredResults.isEmpty {
                VStack(spacing: 8) {
                    Spacer(minLength: 24)
                    Image(systemName: "captions.bubble")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.white.opacity(0.40))
                    Text(results.isEmpty ? "未检索到匹配的在线字幕" : "当前语言筛选下暂无结果")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.80))
                    Text("可尝试在上方输入英文原名或精简关键词重新搜索")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.white.opacity(0.48))
                    Spacer(minLength: 24)
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredResults) { candidate in
                            OnlineSubtitleCandidateRow(
                                candidate: candidate,
                                isDownloading: downloadingId == candidate.id,
                                isApplied: activeDownloadedId == candidate.id
                            ) {
                                guard downloadingId == nil else { return }
                                Task { await selectAndDownload(candidate) }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, mpvController == nil ? 14 : 4)
                }
            }

            // 5. In-Player Live ASS Style & Timeline Sync Calibration Bar
            if let controller = mpvController {
                InPlayerSubtitleQuickControlsFooter(controller: controller)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
            }
        }
        .frame(width: panelWidth)
        .frame(maxHeight: maxPanelHeight)
        .liquidGlassRounded(cornerRadius: 22)
        .shadow(color: .black.opacity(0.56), radius: 24, y: 10)
        .task(id: "\(emby.activeProfileId ?? "")|\(item.Id)") {
            queryText = OnlineSubtitleService.defaultQuery(for: item)
            activeDownloadedId = subtitleService.savedSubtitles(for: item.Id, profileId: emby.activeProfileId).first(where: \.isSelectedDefault)?.id
            await performSearch(useCustomText: false)
        }
    }

    private func performSearch(useCustomText: Bool) async {
        let stamp = emby.currentSessionStamp
        errorBanner = nil
        warningBanner = nil
        isSearching = true
        let fetched = await subtitleService.searchSubtitles(
            for: item,
            rawSourceFileName: rawSourceFileName,
            targetDurationSeconds: targetDurationSeconds,
            customQuery: useCustomText ? queryText : nil,
            emby: emby
        )
        guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }
        results = fetched
        isSearching = false
    }

    private func selectAndDownload(_ candidate: OnlineSubtitleCandidate) async {
        let stamp = emby.currentSessionStamp
        errorBanner = nil
        warningBanner = nil
        downloadingId = candidate.id
        defer { downloadingId = nil }

        do {
            let result = try await subtitleService.downloadAndSaveSubtitle(
                candidate: candidate,
                for: item,
                targetDurationSeconds: targetDurationSeconds,
                emby: emby
            )
            guard !Task.isCancelled, emby.isCurrentSession(stamp) else { return }
            activeDownloadedId = candidate.id
            warningBanner = result.qualityWarning
            onSubtitleDownloaded(result.saved, result.localURL, result.utf8Content)
        } catch is CancellationError {
            return
        } catch {
            guard emby.isCurrentSession(stamp) else { return }
            errorBanner = error.localizedDescription
        }
    }
}

private struct InPlayerSubtitleQuickControlsFooter: View {
    @ObservedObject var controller: MPVPlayerController

    var body: some View {
        VStack(spacing: 8) {
            Divider().opacity(0.16)

            // Row A: ASS Render Mode (Persisted Globally)
            HStack(spacing: 8) {
                Text("ASS 样式")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.58))

                Spacer(minLength: 4)

                HStack(spacing: 3) {
                    ForEach(ASSRenderMode.allCases) { mode in
                        let active = (controller.assRenderMode == mode)
                        Button {
                            controller.setASSRenderMode(mode)
                        } label: {
                            Text(mode.menuTitle)
                                .font(.system(size: 11, weight: active ? .bold : .medium))
                                .foregroundStyle(active ? .black : .white.opacity(0.80))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(active ? Color.white.opacity(0.95) : Color.clear)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(2)
                .background(Capsule().fill(Color.white.opacity(0.09)))
            }

            // Row B: Non-Closing Timeline Sync Stepper
            HStack(spacing: 6) {
                Text("时间同步")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.58))

                Spacer(minLength: 4)

                syncStepButton("-0.5s") { controller.adjustSubtitleDelay(by: -0.5) }
                syncStepButton("-0.1s") { controller.adjustSubtitleDelay(by: -0.1) }

                Button {
                    controller.adjustSubtitleDelay(by: 0)
                } label: {
                    let hasOffset = abs(controller.subtitleDelay) >= 0.05
                    Text(String(format: "%+.1fs", controller.subtitleDelay))
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .foregroundStyle(hasOffset ? .black : .white.opacity(0.75))
                        .frame(minWidth: 46)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule().fill(hasOffset ? Color.white.opacity(0.94) : Color.white.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
                .help("点击重置同步为 0.0s（快捷键 Z / X）")

                syncStepButton("+0.1s") { controller.adjustSubtitleDelay(by: 0.1) }
                syncStepButton("+0.5s") { controller.adjustSubtitleDelay(by: 0.5) }
            }
        }
    }

    private func syncStepButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.86))
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.white.opacity(0.09))
                )
        }
        .buttonStyle(.plain)
    }
}

private struct OnlineSubtitleCandidateRow: View {
    let candidate: OnlineSubtitleCandidate
    let isDownloading: Bool
    let isApplied: Bool
    let onTap: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(candidate.title)
                        .font(.system(size: 12.5, weight: isApplied ? .bold : .medium))
                        .foregroundStyle(.white.opacity(isApplied ? 1.0 : 0.92))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)

                    HStack(spacing: 5) {
                        // Language Pill
                        let isPreferredChinese = ["双语", "简体"].contains(candidate.languageBadge)
                        Text(candidate.languageBadge)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(isPreferredChinese ? .black : .white.opacity(0.88))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(isPreferredChinese ? Color.white.opacity(0.90) : Color.white.opacity(0.14))
                            )

                        // Format Pill (ASS / SRT)
                        Text(candidate.formatExt.uppercased())
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.82))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(Color.white.opacity(0.11))
                            )

                        // Runtime Match OR Suspected Fragment Pill
                        if candidate.isSuspectedFragment {
                            Text("疑似片段")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(red: 0.98, green: 0.82, blue: 0.46))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color(red: 0.85, green: 0.62, blue: 0.16).opacity(0.22))
                                )
                        } else if candidate.isDurationMatch {
                            Text("时长吻合")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Color(red: 0.65, green: 0.96, blue: 0.78))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                                        .fill(Color(red: 0.20, green: 0.72, blue: 0.44).opacity(0.22))
                                )
                        }

                        Text(candidate.providerBadge)
                            .font(.system(size: 10.5, weight: .regular))
                            .foregroundStyle(.white.opacity(0.48))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                Group {
                    if isDownloading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else if isApplied {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                    } else {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(.white.opacity(isHovered ? 0.92 : 0.46))
                    }
                }
                .frame(width: 22, height: 22)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(
                        isApplied
                            ? Color.white.opacity(0.17)
                            : (isHovered ? Color.white.opacity(0.10) : Color.white.opacity(0.035))
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
