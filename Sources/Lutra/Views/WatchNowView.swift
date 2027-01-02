import SwiftUI

// MARK: - Apple TV + Infuse "立即观看 (Watch Now)" Storefront

struct WatchNowView: View {
    @ObservedObject var emby: EmbyService
    let onOpenItem: (EmbyItem) -> Void
    let onPlayItem: (PlaybackLaunchRequest) -> Void
    let onOpenLibrary: (EmbyItem) -> Void

    /// Prioritizes items with genuine 16:9 cinema backdrops for the Hero Showcase
    private var heroCandidates: [EmbyItem] {
        let pool = emby.latestMovies.prefix(10) + emby.latestShows.prefix(8)
        var withBackdrop: [EmbyItem] = []
        var fallback: [EmbyItem] = []
        var seen = Set<String>()

        for item in pool where !seen.contains(item.Id) {
            seen.insert(item.Id)
            if item.hasBackdrop {
                withBackdrop.append(item)
            } else {
                fallback.append(item)
            }
        }
        let merged = withBackdrop + fallback
        return Array(merged.prefix(8))
    }

    private var combinedUpNext: [EmbyItem] {
        var list = emby.resumeItems
        for next in emby.nextUpItems where !list.contains(where: { $0.Id == next.Id }) {
            list.append(next)
        }
        return list
    }

    private var quickAccessLibraries: [EmbyItem] {
        emby.visibleLibraries
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 32) {
                // 1. Infinite Looping Two-Finger Trackpad Hero Showcase Pager
                if !heroCandidates.isEmpty {
                    InfiniteHeroShowcasePager(
                        items: heroCandidates,
                        emby: emby,
                        onPlay: { item in
                            if item.isDirectlyPlayable {
                                onPlayItem(PlaybackLaunchRequest(item: item))
                            } else {
                                onOpenItem(item)
                            }
                        },
                        onDetail: { item in
                            onOpenItem(item)
                        }
                    )
                    .transition(.opacity)
                } else if emby.isLoadingHome {
                    HeroLoadingPlaceholder()
                        .transition(.opacity)
                }

                // Error Banner (if any)
                if let err = emby.errorMessage, !err.isEmpty {
                    HStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.white.opacity(0.88))
                        Text(err)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.9))
                        Spacer()
                        Button("重试") {
                            Task { await emby.fetchHomeContent(force: true) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                    .liquidGlassRounded(cornerRadius: 14)
                    .padding(.horizontal, 40)
                }

                // 2. Continue Watching / Up Next (Card tap -> Open Detail; Right-click -> Direct Play / From Start / Remove)
                if !combinedUpNext.isEmpty {
                    MediaShelfSection(
                        title: "继续观看",
                        items: combinedUpNext
                    ) { item in
                        UpNextWideCard(
                            item: item,
                            emby: emby,
                            onPlay: {
                                if item.isDirectlyPlayable {
                                    onPlayItem(PlaybackLaunchRequest(item: item))
                                } else {
                                    onOpenItem(item)
                                }
                            },
                            onPlayFromStart: item.isDirectlyPlayable ? {
                                onPlayItem(PlaybackLaunchRequest(item: item, startFromBeginning: true))
                            } : nil,
                            onOpenDetail: {
                                onOpenItem(item)
                            },
                            onRemoveFromContinueWatching: {
                                Task { await emby.removeFromContinueWatching(itemId: item.Id) }
                            }
                        )
                    }
                }

                // 3. Liquid Glass Quick Library Channel Bar (Replaces Sidebar Sub-Libraries!)
                if !quickAccessLibraries.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LiquidGlassCluster(spacing: 10) {
                            HStack(spacing: 10) {
                                ForEach(quickAccessLibraries) { lib in
                                    Button {
                                        onOpenLibrary(lib)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: iconForChannel(lib))
                                                .font(.system(size: 12.5, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.88))
                                            Text(lib.Name)
                                                .font(.system(size: 13.5, weight: .semibold))
                                                .foregroundStyle(.white.opacity(0.95))
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.vertical, 9.5)
                                        .liquidGlassCapsule(interactive: true)
                                    }
                                    .buttonStyle(.plain)
                                    .interactiveGlassHover(scale: 1.03)
                                }
                            }
                        }
                        .padding(.horizontal, 40)
                        .padding(.vertical, 2)
                    }
                }

                // 4. Fallback Shelves if Server Has No Library Views
                if emby.librarySections.isEmpty {
                    if !emby.latestMovies.isEmpty {
                        MediaShelfSection(title: "最新添加电影", items: emby.latestMovies) { item in
                            PosterCardView(
                                item: item,
                                emby: emby,
                                onSelect: { onOpenItem(item) },
                                onPlayDirect: { onPlayItem(PlaybackLaunchRequest(item: item)) }
                            )
                        }
                    }
                    if !emby.latestShows.isEmpty {
                        MediaShelfSection(title: "最新添加剧集", items: emby.latestShows) { item in
                            PosterCardView(
                                item: item,
                                emby: emby,
                                onSelect: { onOpenItem(item) },
                                onPlayDirect: { onOpenItem(item) }
                            )
                        }
                    }
                }

                // 5. Curated Shelves Mixing 16:9 Editorial Showcases & 2:3 Cinema Poster Walls
                ForEach(Array(emby.librarySections.enumerated()), id: \.element.library.Id) { sectionIdx, section in
                    let useLandscapeEditorial = shouldRenderAsEditorialLandscape(
                        libraryName: section.library.Name,
                        index: sectionIdx,
                        items: section.items
                    )

                    if useLandscapeEditorial {
                        MediaShelfSection(
                            title: section.library.Name,
                            items: section.items,
                            onSeeAll: { onOpenLibrary(section.library) }
                        ) { item in
                            LandscapeShowcaseCard(
                                item: item,
                                emby: emby,
                                onSelect: { onOpenItem(item) },
                                onPlayDirect: {
                                    if item.isDirectlyPlayable {
                                        onPlayItem(PlaybackLaunchRequest(item: item))
                                    } else {
                                        onOpenItem(item)
                                    }
                                }
                            )
                        }
                    } else {
                        MediaShelfSection(
                            title: section.library.Name,
                            items: section.items,
                            onSeeAll: { onOpenLibrary(section.library) }
                        ) { item in
                            PosterCardView(
                                item: item,
                                emby: emby,
                                onSelect: { onOpenItem(item) },
                                onPlayDirect: {
                                    if item.isDirectlyPlayable {
                                        onPlayItem(PlaybackLaunchRequest(item: item))
                                    } else {
                                        onOpenItem(item)
                                    }
                                }
                            )
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 56)
        }
        .ignoresSafeArea(edges: .top)
    }

    private func shouldRenderAsEditorialLandscape(libraryName: String, index: Int, items: [EmbyItem]) -> Bool {
        let lower = libraryName.lowercased()
        if lower.contains("高分") || lower.contains("netflix") || lower.contains("精选") {
            return true
        }
        let backdropRatio = Double(items.filter(\.hasBackdrop).count) / Double(max(items.count, 1))
        return index == 2 && backdropRatio >= 0.5
    }

    private func iconForChannel(_ lib: EmbyItem) -> String {
        let n = lib.Name.lowercased()
        if n.contains("高分") { return "star.circle.fill" }
        if n.contains("netflix") { return "play.rectangle.fill" }
        if n.contains("漫") || n.contains("动画") { return "sparkles.tv.fill" }
        if n.contains("纪录") { return "globe.asia.australia.fill" }
        if n.contains("综艺") { return "music.mic" }
        if (lib.CollectionType ?? "").lowercased() == "movies" || n.contains("影") { return "film.fill" }
        return "tv.fill"
    }
}

// MARK: - Seamless Infinite Ring-Buffered Trackpad Paging Hero Showcase

private struct HeroCarouselSlot: Identifiable {
    let id: Int
    let item: EmbyItem
}

private struct InfiniteHeroShowcasePager: View {
    let items: [EmbyItem]
    @ObservedObject var emby: EmbyService
    let onPlay: (EmbyItem) -> Void
    let onDetail: (EmbyItem) -> Void

    // 25 virtual ring cycles centered at cycle 12: swiping past the last item smoothly enters the first item,
    // and swiping left before the first item smoothly enters the last item — never hits a wall!
    private let repeatCycles = 25
    private var midCycle: Int { repeatCycles / 2 }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var activeSlotId: Int?
    @ViewState private var isHovered: Bool = false
    @ViewState private var recenterTask: Task<Void, Never>?

    private var slots: [HeroCarouselSlot] {
        guard items.count > 1 else {
            return items.enumerated().map { HeroCarouselSlot(id: $0.offset, item: $0.element) }
        }
        let total = repeatCycles * items.count
        var result: [HeroCarouselSlot] = []
        result.reserveCapacity(total)
        for slotIdx in 0..<total {
            result.append(HeroCarouselSlot(id: slotIdx, item: items[slotIdx % items.count]))
        }
        return result
    }

    private var currentRealIndex: Int {
        guard !items.isEmpty else { return 0 }
        let slot = activeSlotId ?? (midCycle * items.count)
        return ((slot % items.count) + items.count) % items.count
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if items.count == 1, let single = items.first {
                HeroSlideContentView(
                    item: single,
                    emby: emby,
                    onPlay: { onPlay(single) },
                    onDetail: { onDetail(single) }
                )
                .frame(height: 510)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 0) {
                        ForEach(slots) { slot in
                            HeroSlideContentView(
                                item: slot.item,
                                emby: emby,
                                onPlay: { onPlay(slot.item) },
                                onDetail: { onDetail(slot.item) }
                            )
                            .containerRelativeFrame(.horizontal)
                            .id(slot.id)
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.paging)
                .scrollPosition(id: $activeSlotId)
                .frame(height: 510)
            }

            // Bottom-Right Liquid Glass Page Indicator Pills & Prev/Next Chevrons
            if items.count > 1 {
                LiquidGlassCluster(spacing: 8) {
                    HStack(spacing: 10) {
                        Button {
                            let base = activeSlotId ?? (midCycle * items.count)
                            if reduceMotion {
                                activeSlotId = base - 1
                            } else {
                                withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                                    activeSlotId = base - 1
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))
                                .frame(width: 30, height: 30)
                                .liquidGlassCircle(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .opacity(isHovered ? 1 : 0)

                        HStack(spacing: 6) {
                            ForEach(0..<items.count, id: \.self) { idx in
                                let isCurrent = (idx == currentRealIndex)
                                Capsule()
                                    .fill(isCurrent ? Color.white : Color.white.opacity(0.36))
                                    .frame(width: isCurrent ? 20 : 6, height: 6)
                                    .animation(.spring(response: 0.3, dampingFraction: 0.82), value: currentRealIndex)
                                    .onTapGesture {
                                        let base = activeSlotId ?? (midCycle * items.count)
                                        let delta = idx - currentRealIndex
                                        if reduceMotion {
                                            activeSlotId = base + delta
                                        } else {
                                            withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                                                activeSlotId = base + delta
                                            }
                                        }
                                    }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .liquidGlassCapsule()

                        Button {
                            let base = activeSlotId ?? (midCycle * items.count)
                            if reduceMotion {
                                activeSlotId = base + 1
                            } else {
                                withAnimation(.spring(response: 0.45, dampingFraction: 0.86)) {
                                    activeSlotId = base + 1
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(.white.opacity(0.95))
                                .frame(width: 30, height: 30)
                                .liquidGlassCircle(interactive: true)
                        }
                        .buttonStyle(.plain)
                        .opacity(isHovered ? 1 : 0)
                    }
                }
                .padding(.trailing, 40)
                .padding(.bottom, 30)
            }
        }
        .frame(height: 510)
        .onHover { isHovered = $0 }
        .onAppear {
            centerSlotImmediatelyIfNeeded(force: activeSlotId == nil)
        }
        .onChange(of: items.map(\.Id)) { _, _ in
            centerSlotImmediatelyIfNeeded(force: true)
        }
        .onChange(of: activeSlotId) { _, newSlot in
            guard items.count > 1, let slot = newSlot else { return }
            let minSafe = 4 * items.count
            let maxSafe = (repeatCycles - 4) * items.count
            if slot < minSafe || slot >= maxSafe {
                let target = midCycle * items.count + (((slot % items.count) + items.count) % items.count)
                recenterTask?.cancel()
                recenterTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    guard !Task.isCancelled else { return }
                    var tx = Transaction()
                    tx.disablesAnimations = true
                    withTransaction(tx) {
                        activeSlotId = target
                    }
                }
            }
        }
        .onDisappear {
            recenterTask?.cancel()
            recenterTask = nil
        }
        .task(id: "\(items.count)-\(reduceMotion)") {
            guard items.count > 1, !reduceMotion else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_500_000_000)
                guard !isHovered, items.count > 1 else { continue }
                let base = activeSlotId ?? (midCycle * items.count)
                withAnimation(.spring(response: 0.55, dampingFraction: 0.88)) {
                    activeSlotId = base + 1
                }
            }
        }
    }

    private func centerSlotImmediatelyIfNeeded(force: Bool) {
        guard items.count > 1 else {
            activeSlotId = 0
            return
        }
        if force {
            let target = midCycle * items.count
            var tx = Transaction()
            tx.disablesAnimations = true
            withTransaction(tx) {
                activeSlotId = target
            }
            DispatchQueue.main.async {
                var tx2 = Transaction()
                tx2.disablesAnimations = true
                withTransaction(tx2) {
                    activeSlotId = target
                }
            }
        }
    }
}

// MARK: - Individual Hero Showcase Slide

private struct HeroSlideContentView: View {
    let item: EmbyItem
    @ObservedObject var emby: EmbyService
    let onPlay: () -> Void
    let onDetail: () -> Void

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            GeometryReader { geo in
                if let backdrop = emby.backdropURL(for: item, maxWidth: 1920) {
                    CachedRemoteImage(url: backdrop, maxPixelSize: 1600) {
                        ambientFallbackCanvas(size: geo.size)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                } else {
                    ambientFallbackCanvas(size: geo.size)
                }
            }
            .frame(height: 510)

            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.28), location: 0.0),
                    .init(color: .clear, location: 0.28),
                    .init(color: Color(red: 0.05, green: 0.05, blue: 0.07).opacity(0.68), location: 0.74),
                    .init(color: Color(red: 0.05, green: 0.05, blue: 0.07), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 510)
            .allowsHitTesting(false)

            LinearGradient(
                colors: [.black.opacity(0.72), .black.opacity(0.26), .clear],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 510)
            .allowsHitTesting(false)

            HStack(alignment: .bottom, spacing: 26) {
                if !item.hasBackdrop {
                    CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 440), maxPixelSize: 440) {
                        RoundedRectangle(cornerRadius: 14).fill(Color.white.opacity(0.08))
                    }
                    .frame(width: 146, height: 219)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(0.55), radius: 18, y: 8)
                }

                VStack(alignment: .leading, spacing: 13) {
                    if let logoURL = emby.logoURL(for: item, maxWidth: 760) {
                        CachedRemoteImage(url: logoURL, contentMode: .fit, maxPixelSize: 760) {
                            Text(item.Name)
                                .font(.system(size: 38, weight: .bold))
                                .foregroundStyle(.white)
                        }
                        .frame(maxWidth: 360, maxHeight: 98, alignment: .bottomLeading)
                        .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
                    } else {
                        Text(item.Name)
                            .font(.system(size: 38, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .shadow(color: .black.opacity(0.55), radius: 12, y: 4)
                    }

                    HStack(spacing: 8) {
                        Text(item.isSeries ? "剧集" : "电影")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))

                        if let genres = item.Genres, !genres.isEmpty {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            Text(genres.prefix(2).joined(separator: " / "))
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(.white.opacity(0.84))
                        }

                        if let year = item.ProductionYear {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            Text(String(year))
                                .font(.system(size: 12.5))
                                .foregroundStyle(.white.opacity(0.78))
                        }

                        if let rating = item.CommunityRating, rating > 0 {
                            Text("·").foregroundStyle(.white.opacity(0.45))
                            HStack(spacing: 3) {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.yellow)
                                Text(String(format: "%.1f", rating))
                                    .font(.system(size: 12.5, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.95))
                            }
                        }

                        ForEach(item.mediaBadges.prefix(3), id: \.self) { badge in
                            MediaBadgePill(text: badge)
                        }
                    }

                    if let overview = item.Overview, !overview.isEmpty {
                        Text(overview)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.80))
                            .lineSpacing(3)
                            .lineLimit(2)
                            .frame(maxWidth: 540, alignment: .leading)
                            .shadow(color: .black.opacity(0.5), radius: 6, y: 2)
                    }

                    LiquidGlassCluster(spacing: 12) {
                        let liveHero = emby.overlayLiveUserData(on: item)
                        let hasHeroResume = !liveHero.isSeries && !emby.isEffectivelyPlayed(liveHero) && (liveHero.resumeSeconds > 15 || liveHero.progressRatio > 0.01)
                        HStack(spacing: 12) {
                            LiquidGlassProgressPlayButton(
                                title: liveHero.isSeries
                                    ? "浏览剧集"
                                    : (hasHeroResume ? "继续播放 · \(liveHero.resumeTimeFormatted)" : "立即播放"),
                                icon: liveHero.isSeries ? "rectangle.stack.fill" : "play.fill",
                                progress: hasHeroResume ? liveHero.progressRatio : 0,
                                action: onPlay
                            )

                            Button(action: onDetail) {
                                HStack(spacing: 6) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 14, weight: .semibold))
                                    Text("详情")
                                        .font(.system(size: 14.5, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 11)
                                .liquidGlassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                            .interactiveGlassHover(scale: 1.025)
                        }
                    }
                    .padding(.top, 4)
                }

                // Reserves horizontal space so left metadata never collides with bottom-right carousel dots
                Spacer(minLength: 230)
            }
            .padding(.horizontal, 40)
            .padding(.bottom, 28)
        }
        .frame(height: 510)
    }

    private func ambientFallbackCanvas(size: CGSize) -> some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.10, green: 0.12, blue: 0.18), Color(red: 0.05, green: 0.05, blue: 0.07)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            CachedRemoteImage(url: emby.posterURL(for: item, maxWidth: 360), maxPixelSize: 280) {
                Color.clear
            }
            .frame(width: size.width, height: size.height)
            .blur(radius: 40)
            .scaleEffect(1.22)
            .overlay(Color.black.opacity(0.32))
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

private struct HeroLoadingPlaceholder: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(white: 0.12), Color(red: 0.05, green: 0.05, blue: 0.07)],
                startPoint: .top,
                endPoint: .bottom
            )
            ProgressView("正在同步媒体库...")
                .tint(.white)
                .foregroundStyle(.white.opacity(0.75))
        }
        .frame(height: 460)
    }
}
