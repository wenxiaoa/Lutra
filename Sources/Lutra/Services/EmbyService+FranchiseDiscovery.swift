import Foundation

// MARK: - EmbyService + Automatic Movie Series / Franchise Collection Discovery

extension EmbyService {
    /// Resolves all sibling movies belonging to the same film series as `movie` (e.g.《钢铁侠》-> 钢铁侠 1 / 2 / 3),
    /// trying official Emby BoxSet membership first, then smart title-stem + live-action/animation & cast/director verification.
    func fetchMovieSeriesCollection(for movie: EmbyItem) async -> (title: String, items: [EmbyItem])? {
        guard movie.isMovie else { return nil }

        if let cached = franchiseCollectionCache[movie.Id] {
            return (title: cached.title, items: cached.items.map { overlayLiveUserData(on: $0) })
        }

        // Tier 1: Official Emby BoxSet parent (on servers that maintain BoxSet collections)
        let boxCandidates = await fetchItems(
            path: "/Users/\(userId)/Items?Recursive=true&IncludeItemTypes=BoxSet&ItemIds=\(movie.Id)&Limit=5&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        ).filter { $0.itemType == "BoxSet" }

        if let parentBox = boxCandidates.first {
            let children = await fetchCollectionItems(boxSetId: parentBox.Id).filter { $0.isMovie }
            if children.count >= 2 {
                let entry = (title: parentBox.Name, items: children)
                for m in children { franchiseCollectionCache[m.Id] = entry }
                return entry
            }
        }

        // Tier 2: Smart Franchise Stem + Cast/Director & Animation Parity Discovery (for servers without BoxSet items)
        let stems = Self.extractFranchiseStems(from: movie.Name)
        guard !stems.isEmpty else { return nil }

        let seedDetail: EmbyItem
        if movie.Genres != nil || movie.People != nil {
            seedDetail = overlayLiveUserData(on: movie)
        } else if let cachedSeed = movieDetailMemoryCache[movie.Id] {
            seedDetail = overlayLiveUserData(on: cachedSeed)
        } else if let loadedSeed = await fetchItemDetail(itemId: movie.Id) {
            seedDetail = loadedSeed
        } else {
            seedDetail = overlayLiveUserData(on: movie)
        }

        let seedAnimated = Self.isAnimatedMovie(seedDetail)
        let seedPeopleKeys = Self.peopleIdentityKeys(for: seedDetail)

        for stem in stems {
            var comps = URLComponents()
            comps.queryItems = [
                URLQueryItem(name: "Recursive", value: "true"),
                URLQueryItem(name: "SearchTerm", value: stem),
                URLQueryItem(name: "IncludeItemTypes", value: "Movie"),
                URLQueryItem(name: "Limit", value: "24"),
                URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
                URLQueryItem(name: "Fields", value: "\(standardItemFields),People")
            ]
            let q = comps.percentEncodedQuery ?? ""
            let rawCandidates = await fetchItems(path: "/Users/\(userId)/Items?\(q)").filter(\.isMovie)

            var prelim: [(item: EmbyItem, isNumberedSequel: Bool)] = []
            var seenIds = Set<String>()

            for cand in rawCandidates {
                if cand.Id == seedDetail.Id {
                    if seenIds.insert(cand.Id).inserted {
                        prelim.append((seedDetail, true))
                    }
                    continue
                }
                let check = Self.isValidFranchiseContinuation(candidateName: cand.Name, stem: stem)
                if check.matches, seenIds.insert(cand.Id).inserted {
                    prelim.append((cand, check.isNumberedSequel))
                }
            }

            if !seenIds.contains(seedDetail.Id) {
                prelim.insert((seedDetail, true), at: 0)
            }

            guard prelim.count >= 2 else { continue }

            let cappedPrelim = Array(prelim.prefix(10))
            var hydrated: [(item: EmbyItem, isNumberedSequel: Bool)] = []
            await withTaskGroup(of: (EmbyItem?, Bool).self) { group in
                for entry in cappedPrelim {
                    let cand = entry.item
                    let isNum = entry.isNumberedSequel
                    if cand.Id == seedDetail.Id {
                        hydrated.append((seedDetail, isNum))
                    } else if cand.Genres != nil && cand.People != nil {
                        hydrated.append((overlayLiveUserData(on: cand), isNum))
                    } else if let mem = movieDetailMemoryCache[cand.Id] {
                        hydrated.append((overlayLiveUserData(on: mem), isNum))
                    } else {
                        group.addTask { [weak self] in
                            let det = await self?.fetchItemDetail(itemId: cand.Id)
                            return (det, isNum)
                        }
                    }
                }
                for await (detOpt, isNum) in group {
                    if let det = detOpt {
                        hydrated.append((det, isNum))
                    }
                }
            }

            var verified: [EmbyItem] = []
            let cleanSeedTitle = seedDetail.Name.trimmingCharacters(in: .whitespacesAndNewlines)

            for (det, isNum) in hydrated {
                if det.Id == seedDetail.Id {
                    verified.append(det)
                    continue
                }
                if Self.isAnimatedMovie(det) != seedAnimated {
                    continue
                }
                let candPeopleKeys = Self.peopleIdentityKeys(for: det)
                let sharesCastOrDirector = !seedPeopleKeys.isEmpty && !candPeopleKeys.isEmpty && !seedPeopleKeys.isDisjoint(with: candPeopleKeys)
                let isDistinctNumberedSequel = isNum && det.Name.trimmingCharacters(in: .whitespacesAndNewlines) != cleanSeedTitle

                if sharesCastOrDirector || isDistinctNumberedSequel || (seedPeopleKeys.isEmpty && candPeopleKeys.isEmpty) {
                    verified.append(det)
                }
            }

            var dedupedByTitleYear: [String: EmbyItem] = [:]
            for m in verified {
                let key = "\(m.Name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())|\(m.ProductionYear ?? 0)"
                if let existing = dedupedByTitleYear[key] {
                    if m.Id == seedDetail.Id {
                        dedupedByTitleYear[key] = m
                    } else if existing.Id != seedDetail.Id, (m.CommunityRating ?? 0) > (existing.CommunityRating ?? 0) {
                        dedupedByTitleYear[key] = m
                    }
                } else {
                    dedupedByTitleYear[key] = m
                }
            }

            let sortedSeries = dedupedByTitleYear.values.sorted { lhs, rhs in
                let y1 = lhs.ProductionYear ?? 9999
                let y2 = rhs.ProductionYear ?? 9999
                if y1 != y2 { return y1 < y2 }
                let d1 = lhs.PremiereDate ?? "9999"
                let d2 = rhs.PremiereDate ?? "9999"
                if d1 != d2 { return d1 < d2 }
                return lhs.Name.localizedStandardCompare(rhs.Name) == .orderedAscending
            }.map { overlayLiveUserData(on: $0) }

            if sortedSeries.count >= 2 {
                let title = "\(stem) · 系列合集"
                let result = (title: title, items: sortedSeries)
                for m in sortedSeries {
                    franchiseCollectionCache[m.Id] = result
                }
                return result
            }
        }

        return nil
    }

    private static func isAnimatedMovie(_ item: EmbyItem) -> Bool {
        (item.Genres ?? []).contains { g in
            g.contains("动画") || g.lowercased() == "animation"
        }
    }

    private static func peopleIdentityKeys(for item: EmbyItem) -> Set<String> {
        var keys = Set<String>()
        for person in (item.People ?? []).prefix(14) {
            if let pid = person.Id, !pid.isEmpty {
                keys.insert("id:\(pid)")
            }
            let trimmed = person.Name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                keys.insert("name:\(trimmed)")
            }
        }
        return keys
    }

    private static func extractFranchiseStems(from rawTitle: String) -> [String] {
        var s = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2 else { return [] }

        for sep in ["：", ":", " - "] {
            if let range = s.range(of: sep) {
                let prefix = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if prefix.count >= 2 {
                    s = prefix
                    break
                }
            }
        }

        let partPattern = #"([（(](上|下|中|上篇|下篇|前篇|后篇|终章|完结篇|剧场版|电影版)[)）]|(上篇|下篇|前篇|后篇|终章|完结篇))$"#
        let partStripped = s.replacingOccurrences(of: partPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if partStripped.count >= 2 {
            s = partStripped
        }

        let chapterPattern = #"第[一二三四五六七八九十百0-9]+[部章集篇]$"#
        let chapterStripped = s.replacingOccurrences(of: chapterPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if chapterStripped.count >= 2 {
            s = chapterStripped
        }

        let romanPattern = #"\s+(II|III|IV|V|VI|VII|VIII|IX|X)$"#
        let romanStripped = s.replacingOccurrences(of: romanPattern, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if romanStripped.count >= 2 {
            s = romanStripped
        }

        if let numRange = s.range(of: #"[\s·]*[0-9]{1,2}$"#, options: .regularExpression) {
            let prefix = String(s[..<numRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.count >= 2 && !prefix.allSatisfy(\.isNumber) {
                s = prefix
            }
        }

        var stems: [String] = []
        if let yuRange = s.range(of: "与") {
            let beforeYu = String(s[..<yuRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if beforeYu.count >= 2 {
                stems.append(beforeYu)
            }
        }
        if s.count >= 2 && !stems.contains(s) {
            stems.append(s)
        }
        return stems
    }

    private static func isValidFranchiseContinuation(candidateName: String, stem: String) -> (matches: Bool, isNumberedSequel: Bool) {
        let trimmed = candidateName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(stem) else { return (false, false) }
        let rem = String(trimmed.dropFirst(stem.count))

        let noiseTokens = ["幕后", "花絮", "特辑", "纪录", "制作", "周年", "重聚", "解说"]
        if noiseTokens.contains(where: { rem.contains($0) }) {
            return (false, false)
        }

        if rem.isEmpty {
            return (true, true)
        }

        let seqPattern = #"^\s*([0-9]{1,2}|II|III|IV|V|VI|VII|VIII|IX|X|第[一二三四五六七八九十0-9]+[部章篇])($|[：:\s（(·\-])"#
        if rem.range(of: seqPattern, options: [.regularExpression, .caseInsensitive]) != nil {
            return (true, true)
        }

        let subtitleConnectors = ["：", ":", " - ", "（", "(", "与", "·"]
        if subtitleConnectors.contains(where: { rem.hasPrefix($0) }) {
            return (true, false)
        }

        return (false, false)
    }
}
