import Foundation

// MARK: - EmbyService + Automatic Movie Series / Franchise Collection Discovery

extension EmbyService {
    private static let wikidataSession: URLSession = NetworkSessionFactory.makeEphemeralSession(
        timeout: 4.5,
        resourceTimeout: 6.0,
        maxConnectionsPerHost: 2,
        userAgent: ClientIdentity.metadataUserAgent
    )

    private struct WikidataSeriesGraph: Sendable {
        let seriesLabel: String
        let siblingTmdbIds: Set<String>
        let searchTerms: [String]
    }

    private static var wikidataSeriesMemo: [String: WikidataSeriesGraph?] = [:]
    private static var wikidataMemoOrder: [String] = []
    private static let maxWikidataMemoEntries = 128

    static func clearWikidataSeriesMemo() {
        wikidataSeriesMemo.removeAll()
        wikidataMemoOrder.removeAll()
    }

    private static func recordWikidataMemo(key: String, value: WikidataSeriesGraph?) {
        wikidataSeriesMemo[key] = value
        wikidataMemoOrder.removeAll { $0 == key }
        wikidataMemoOrder.append(key)
        if wikidataMemoOrder.count > maxWikidataMemoEntries {
            let evictCount = wikidataMemoOrder.count - maxWikidataMemoEntries
            for oldKey in wikidataMemoOrder.prefix(evictCount) {
                wikidataSeriesMemo.removeValue(forKey: oldKey)
            }
            wikidataMemoOrder.removeFirst(evictCount)
        }
    }

    func fetchMovieSeriesCollection(for movie: EmbyItem, stamp: SessionStamp? = nil) async -> (title: String, items: [EmbyItem])? {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard movie.isMovie, let effectiveStamp, isCurrentSession(effectiveStamp) else { return nil }

        if let cached = franchiseCollectionCache[movie.Id] {
            return (title: cached.title, items: cached.items.map { overlayLiveUserData(on: $0) })
        }

        // Tier 1: Official Emby BoxSet ancestor lookup (GET /Items/{movieId}/Ancestors)
        let ancestors = await fetchItems(
            path: "/Items/\(movie.Id)/Ancestors?UserId=\(userId)",
            stamp: effectiveStamp
        ).filter { $0.itemType == "BoxSet" }

        guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }

        if let parentBox = ancestors.first {
            let children = await fetchCollectionItems(boxSetId: parentBox.Id, stamp: effectiveStamp).filter { $0.isMovie }
            guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }
            if children.count >= 2 {
                let entry = (title: parentBox.Name, items: children)
                for m in children { franchiseCollectionCache[m.Id] = entry }
                return entry
            }
        }

        // Hydrate seed movie detail once (reused across Tier 2 & Tier 3)
        let seedDetail: EmbyItem
        if (movie.Genres != nil || movie.People != nil) && movie.ProviderIds != nil {
            seedDetail = overlayLiveUserData(on: movie)
        } else if let cachedSeed = movieDetailMemoryCache[movie.Id] {
            seedDetail = overlayLiveUserData(on: cachedSeed)
        } else if let loadedSeed = await fetchItemDetail(itemId: movie.Id, stamp: effectiveStamp) {
            seedDetail = loadedSeed
        } else {
            seedDetail = overlayLiveUserData(on: movie)
        }

        guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }

        // Tier 2: Smart Franchise Stem + Cast/Director & Animation Parity Discovery
        let stems = Self.extractFranchiseStems(from: movie.Name)
        let seedAnimated = Self.isAnimatedMovie(seedDetail)
        let seedPeopleKeys = Self.peopleIdentityKeys(for: seedDetail)

        for stem in stems {
            guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }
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
            let rawCandidates = await fetchItems(path: "/Users/\(userId)/Items?\(q)", stamp: effectiveStamp).filter(\.isMovie)
            guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }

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
                            let det = await self?.fetchItemDetail(itemId: cand.Id, stamp: effectiveStamp)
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

            guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }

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

        // Tier 3: Cross-Title Official Series Graph via TMDB ID -> Wikidata P179 (gentle capped lookup)
        if let crossTitleResult = await resolveCrossTitleCollectionViaWikidata(seedDetail: seedDetail, stamp: effectiveStamp) {
            return crossTitleResult
        }

        return nil
    }

    private func resolveCrossTitleCollectionViaWikidata(
        seedDetail: EmbyItem,
        stamp: SessionStamp
    ) async -> (title: String, items: [EmbyItem])? {
        guard let seedTmdb = seedDetail.tmdbId, !seedTmdb.isEmpty, isCurrentSession(stamp) else { return nil }

        let graph: WikidataSeriesGraph
        if let cachedOpt = Self.wikidataSeriesMemo[seedTmdb] {
            guard let cachedGraph = cachedOpt else { return nil }
            graph = cachedGraph
        } else {
            guard let fetchedGraph = await Self.queryWikidataSeriesGraph(forTmdbId: seedTmdb) else {
                Self.recordWikidataMemo(key: seedTmdb, value: nil)
                return nil
            }
            guard !Task.isCancelled, isCurrentSession(stamp) else { return nil }
            for id in fetchedGraph.siblingTmdbIds.prefix(24) {
                Self.recordWikidataMemo(key: id, value: fetchedGraph)
            }
            graph = fetchedGraph
        }

        var matchedByTmdb: [String: EmbyItem] = [seedTmdb: overlayLiveUserData(on: seedDetail)]
        var unverifiedTitleMatches: [EmbyItem] = []
        let targetTitlesLower = Set(graph.searchTerms.map { $0.lowercased() })

        // Gentle capped search (max 8 terms, concurrency 2) to respect server rate limits
        let terms = Array(graph.searchTerms.prefix(8))
        let capturedUserId = userId
        let capturedFields = standardItemFields
        var idx = 0
        while idx < terms.count {
            guard !Task.isCancelled, isCurrentSession(stamp) else { return nil }
            let batch = Array(terms[idx..<min(idx + 2, terms.count)])
            idx += 2

            await withTaskGroup(of: [EmbyItem].self) { group in
                for term in batch {
                    group.addTask { [weak self] in
                        guard let self else { return [] }
                        var comps = URLComponents()
                        comps.queryItems = [
                            URLQueryItem(name: "Recursive", value: "true"),
                            URLQueryItem(name: "SearchTerm", value: term),
                            URLQueryItem(name: "IncludeItemTypes", value: "Movie"),
                            URLQueryItem(name: "Limit", value: "6"),
                            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
                            URLQueryItem(name: "Fields", value: capturedFields)
                        ]
                        let q = comps.percentEncodedQuery ?? ""
                        return await self.fetchItems(path: "/Users/\(capturedUserId)/Items?\(q)", stamp: stamp).filter(\.isMovie)
                    }
                }
                for await found in group {
                    for cand in found {
                        if let cTmdb = cand.tmdbId {
                            if graph.siblingTmdbIds.contains(cTmdb), matchedByTmdb[cTmdb] == nil {
                                matchedByTmdb[cTmdb] = overlayLiveUserData(on: cand)
                            }
                        } else if targetTitlesLower.contains(cand.Name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ||
                                  (cand.OriginalTitle.map { targetTitlesLower.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) } ?? false) {
                            if !unverifiedTitleMatches.contains(where: { $0.Id == cand.Id }) {
                                unverifiedTitleMatches.append(cand)
                            }
                        }
                    }
                }
            }
        }

        for cand in unverifiedTitleMatches.prefix(4) {
            guard !Task.isCancelled, isCurrentSession(stamp) else { return nil }
            let detOpt: EmbyItem?
            if let cached = movieDetailMemoryCache[cand.Id] {
                detOpt = cached
            } else {
                detOpt = await fetchItemDetail(itemId: cand.Id, stamp: stamp)
            }
            if let det = detOpt,
               let cTmdb = det.tmdbId,
               graph.siblingTmdbIds.contains(cTmdb),
               matchedByTmdb[cTmdb] == nil {
                matchedByTmdb[cTmdb] = overlayLiveUserData(on: det)
            }
        }

        guard isCurrentSession(stamp), matchedByTmdb.count >= 2 else { return nil }

        let sortedMovies = matchedByTmdb.values.sorted { lhs, rhs in
            let y1 = lhs.ProductionYear ?? 9999
            let y2 = rhs.ProductionYear ?? 9999
            if y1 != y2 { return y1 < y2 }
            let d1 = lhs.PremiereDate ?? "9999"
            let d2 = rhs.PremiereDate ?? "9999"
            if d1 != d2 { return d1 < d2 }
            return lhs.Name.localizedStandardCompare(rhs.Name) == .orderedAscending
        }.map { overlayLiveUserData(on: $0) }

        let cleanSeriesName = Self.cleanWikidataSeriesTitle(graph.seriesLabel, fallbackMovieName: seedDetail.Name)
        let shelfTitle = "\(cleanSeriesName) · 系列合集"
        let result = (title: shelfTitle, items: sortedMovies)
        for m in sortedMovies {
            franchiseCollectionCache[m.Id] = result
        }
        return result
    }

    private static func cleanWikidataSeriesTitle(_ raw: String, fallbackMovieName: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { title = fallbackMovieName }
        for suffix in ["电影系列", "系列电影", "系列", " film series", " Tetralogy", " Trilogy", " film franchise"] {
            if title.lowercased().hasSuffix(suffix.lowercased()), title.count > suffix.count + 1 {
                title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return title.isEmpty ? fallbackMovieName : title
    }

    private static func queryWikidataSeriesGraph(forTmdbId seedTmdb: String) async -> WikidataSeriesGraph? {
        let safeDigits = seedTmdb.filter(\.isNumber)
        guard !safeDigits.isEmpty else { return nil }
        let sparql = """
        SELECT ?series ?seriesZh ?seriesEn ?sibTmdb ?zh ?en WHERE {
          ?seed wdt:P4947 "\(safeDigits)" ; wdt:P179 ?series .
          ?sib wdt:P179 ?series ; wdt:P4947 ?sibTmdb .
          OPTIONAL { ?series rdfs:label ?seriesZh FILTER(LANG(?seriesZh) IN ("zh-hans","zh-cn","zh")) }
          OPTIONAL { ?series rdfs:label ?seriesEn FILTER(LANG(?seriesEn) = "en") }
          OPTIONAL { ?sib rdfs:label ?zh FILTER(LANG(?zh) IN ("zh-hans","zh-cn","zh")) }
          OPTIONAL { ?sib rdfs:label ?en FILTER(LANG(?en) = "en") }
        } LIMIT 120
        """
        var comps = URLComponents(string: "https://query.wikidata.org/sparql")
        comps?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "query", value: sparql)
        ]
        guard let url = comps?.url else { return nil }

        var req = URLRequest(url: url)
        req.timeoutInterval = 4.5
        req.setValue("application/sparql-results+json", forHTTPHeaderField: "Accept")

        guard let (data, res) = try? await wikidataSession.data(for: req),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = root["results"] as? [String: Any],
              let bindings = results["bindings"] as? [[String: Any]] else {
            return nil
        }

        struct GroupAccum {
            var seriesZh: String?
            var seriesEn: String?
            var members: [String: (zh: String?, en: String?)] = [:]
        }
        var groups: [String: GroupAccum] = [:]

        func val(_ row: [String: Any], _ key: String) -> String? {
            ((row[key] as? [String: Any])?["value"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for row in bindings {
            guard let seriesURI = val(row, "series"),
                  let sibTmdb = val(row, "sibTmdb"),
                  !sibTmdb.isEmpty else { continue }
            var g = groups[seriesURI] ?? GroupAccum()
            if g.seriesZh == nil, let sz = val(row, "seriesZh"), !sz.isEmpty { g.seriesZh = sz }
            if g.seriesEn == nil, let se = val(row, "seriesEn"), !se.isEmpty { g.seriesEn = se }
            var mem = g.members[sibTmdb] ?? (zh: nil, en: nil)
            if mem.zh == nil, let z = val(row, "zh"), !z.isEmpty { mem.zh = z }
            if mem.en == nil, let e = val(row, "en"), !e.isEmpty { mem.en = e }
            g.members[sibTmdb] = mem
            groups[seriesURI] = g
        }

        let eligible = groups.values.filter { $0.members.count >= 2 && $0.members.count <= 28 }
        guard let best = eligible.min(by: { $0.members.count < $1.members.count }) else {
            return nil
        }

        var searchTerms: [String] = []
        var seenTerms = Set<String>()
        for (tmdb, labels) in best.members where tmdb != safeDigits {
            if let zh = labels.zh, zh.count >= 2 {
                let cleanZh = zh.replacingOccurrences(of: #"（[^）]*电影）$"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanZh.isEmpty, seenTerms.insert(cleanZh.lowercased()).inserted {
                    searchTerms.append(cleanZh)
                    continue
                }
            }
            if let en = labels.en, en.count >= 2 {
                let cleanEn = en.replacingOccurrences(of: #"\s*\([^)]*film\)$"#, with: "", options: [.regularExpression, .caseInsensitive])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanEn.isEmpty, seenTerms.insert(cleanEn.lowercased()).inserted {
                    searchTerms.append(cleanEn)
                }
            }
        }

        guard !searchTerms.isEmpty else { return nil }
        let label = best.seriesZh ?? best.seriesEn ?? ""
        return WikidataSeriesGraph(
            seriesLabel: label,
            siblingTmdbIds: Set(best.members.keys),
            searchTerms: searchTerms
        )
    }

    static func isAnimatedMovie(_ item: EmbyItem) -> Bool {
        (item.Genres ?? []).contains { g in
            g.contains("动画") || g.lowercased() == "animation"
        }
    }

    static func peopleIdentityKeys(for item: EmbyItem) -> Set<String> {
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

    static func extractFranchiseStems(from rawTitle: String) -> [String] {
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

    static func isValidFranchiseContinuation(candidateName: String, stem: String) -> (matches: Bool, isNumberedSequel: Bool) {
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
