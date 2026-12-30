import Foundation

// MARK: - Paginated Library Browsing, Details, Search, Artwork & Remote Subtitles

extension EmbyService {
    func fetchViews() async -> [EmbyItem] {
        guard let stamp = currentStamp() else { return [] }
        return await fetchItems(path: "/Users/\(userId)/Views", stamp: stamp)
    }

    // MARK: - Paginated Library Browsing (Never crawls full library!)

    func fetchLibraryPageResult(
        parentId: String? = nil,
        includeItemTypes: String? = nil,
        personId: String? = nil,
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        isFavorite: Bool = false,
        watchedFilter: Bool? = nil,
        genre: String? = nil,
        startIndex: Int = 0,
        limit: Int = 36
    ) async -> (items: [EmbyItem], total: Int, didSucceed: Bool) {
        guard let stamp = currentStamp() else { return ([], 0, false) }
        var components = URLComponents()
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SortBy", value: sortBy),
            URLQueryItem(name: "SortOrder", value: sortOrder),
            URLQueryItem(name: "StartIndex", value: "\(startIndex)"),
            URLQueryItem(name: "Limit", value: "\(limit)"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
            URLQueryItem(name: "Fields", value: standardItemFields)
        ]
        if let parentId, !parentId.isEmpty {
            queryItems.append(URLQueryItem(name: "ParentId", value: parentId))
        }
        if let includeItemTypes, !includeItemTypes.isEmpty {
            queryItems.append(URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes))
        }
        if let personId, !personId.isEmpty {
            queryItems.append(URLQueryItem(name: "PersonIds", value: personId))
        }

        var filters: [String] = []
        if isFavorite { filters.append("IsFavorite") }
        if let watchedFilter {
            filters.append(watchedFilter ? "IsPlayed" : "IsUnplayed")
        }
        if !filters.isEmpty {
            queryItems.append(URLQueryItem(name: "Filters", value: filters.joined(separator: ",")))
        }

        if let genre, !genre.isEmpty {
            queryItems.append(URLQueryItem(name: "Genres", value: genre))
        }

        components.queryItems = queryItems
        let query = components.percentEncodedQuery ?? ""
        return await fetchItemsWithStatus(path: "/Users/\(userId)/Items?\(query)", stamp: stamp)
    }

    func fetchLibraryPage(
        parentId: String? = nil,
        includeItemTypes: String? = nil,
        personId: String? = nil,
        sortBy: String = "DateCreated,SortName",
        sortOrder: String = "Descending",
        isFavorite: Bool = false,
        watchedFilter: Bool? = nil,
        genre: String? = nil,
        startIndex: Int = 0,
        limit: Int = 36
    ) async -> (items: [EmbyItem], total: Int) {
        let res = await fetchLibraryPageResult(
            parentId: parentId,
            includeItemTypes: includeItemTypes,
            personId: personId,
            sortBy: sortBy,
            sortOrder: sortOrder,
            isFavorite: isFavorite,
            watchedFilter: watchedFilter,
            genre: genre,
            startIndex: startIndex,
            limit: limit
        )
        return (res.items, res.total)
    }

    func fetchGenres(parentId: String?, includeItemTypes: String?) async -> [String] {
        guard let stamp = currentStamp() else { return [] }
        var comps = URLComponents()
        var q: [URLQueryItem] = [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "Limit", value: "30")
        ]
        if let parentId, !parentId.isEmpty {
            q.append(URLQueryItem(name: "ParentId", value: parentId))
        }
        if let includeItemTypes, !includeItemTypes.isEmpty {
            q.append(URLQueryItem(name: "IncludeItemTypes", value: includeItemTypes))
        }
        comps.queryItems = q
        let query = comps.percentEncodedQuery ?? ""
        let items = await fetchItems(path: "/Genres?\(query)", stamp: stamp)
        return items.map(\.Name).filter { !$0.isEmpty }
    }

    // MARK: - Item Details, Seasons, Episodes, Similar & Search

    func fetchItemDetail(itemId: String) async -> EmbyItem? {
        guard let stamp = currentStamp(),
              let url = endpointURL("/Users/\(userId)/Items/\(itemId)") else { return nil }
        let capturedSession = self.session
        var req = URLRequest(url: url)
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, res) = try await capturedSession.data(for: req)
            guard isCurrent(stamp), !Task.isCancelled else { return nil }
            if let http = res as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
            let decoded = try JSONDecoder().decode(EmbyItem.self, from: data)
            guard isCurrent(stamp), decoded.Id == itemId else { return nil }
            applyAuthoritativeItemUserData(decoded)
            let overlaid = overlayLiveUserData(on: decoded)
            storeMovieDetailInCache(overlaid)
            return overlaid
        } catch {
            return nil
        }
    }

    func fetchSeasons(seriesId: String) async -> [EmbyItem] {
        guard let stamp = currentStamp() else { return [] }
        return await fetchItems(path: "/Shows/\(seriesId)/Seasons?UserId=\(userId)&Fields=Overview,PrimaryImageAspectRatio", stamp: stamp)
    }

    static func validateSeasonEpisodes(
        _ items: [EmbyItem],
        expectedSeriesId: String,
        expectedSeasonId: String?,
        requireExplicitSeasonId: Bool = false
    ) -> Bool {
        guard !items.isEmpty else { return true }
        for item in items {
            guard item.isEpisode else { return false }
            if let sId = item.SeriesId, !sId.isEmpty, sId != expectedSeriesId {
                return false
            }
            if let expectedSeason = expectedSeasonId, !expectedSeason.isEmpty {
                if let actualSeason = item.SeasonId, !actualSeason.isEmpty {
                    if actualSeason != expectedSeason {
                        return false
                    }
                } else if requireExplicitSeasonId {
                    return false
                }
            }
        }
        return true
    }

    /// Unified pre-mutation ownership verification shared by macOS and tvOS.
    /// Rejects any episode whose identity (`Id`), `SeriesId`, `SeasonId`, or `Type` conflicts
    /// or cannot be confirmed when `SeasonId` is missing from the list response.
    func verifySeasonEpisodeIdsForMutation(
        _ episodes: [EmbyItem],
        expectedSeriesId: String,
        expectedSeasonId: String?,
        stamp: SessionStamp
    ) async -> [String]? {
        guard isCurrent(stamp) else { return nil }
        guard Self.validateSeasonEpisodes(
            episodes,
            expectedSeriesId: expectedSeriesId,
            expectedSeasonId: expectedSeasonId,
            requireExplicitSeasonId: false
        ) else { return nil }

        if let expectedSeason = expectedSeasonId, !expectedSeason.isEmpty {
            for ep in episodes where (ep.SeasonId ?? "").isEmpty {
                guard let verified = await fetchItemDetail(itemId: ep.Id),
                      isCurrent(stamp),
                      verified.Id == ep.Id,
                      Self.validateSeasonEpisodes(
                        [verified],
                        expectedSeriesId: expectedSeriesId,
                        expectedSeasonId: expectedSeason,
                        requireExplicitSeasonId: true
                      ) else { return nil }
            }
        }

        guard isCurrent(stamp) else { return nil }
        var seen = Set<String>()
        var ids: [String] = []
        ids.reserveCapacity(episodes.count)
        for ep in episodes where seen.insert(ep.Id).inserted {
            ids.append(ep.Id)
        }
        return ids
    }

    func fetchEpisodesResult(seriesId: String, seasonId: String? = nil, stamp: SessionStamp? = nil) async -> (items: [EmbyItem], didSucceed: Bool) {
        guard let effectiveStamp = stamp ?? currentStamp(), isCurrent(effectiveStamp) else {
            return ([], false)
        }
        var path = "/Shows/\(seriesId)/Episodes?UserId=\(userId)&Fields=\(standardItemFields)"
        if let seasonId, !seasonId.isEmpty {
            path += "&SeasonId=\(seasonId)"
        }
        let outcome = await fetchItemsWithStatus(path: path, stamp: effectiveStamp)
        guard outcome.didSucceed, isCurrent(effectiveStamp), !Task.isCancelled else {
            return ([], false)
        }
        guard Self.validateSeasonEpisodes(outcome.items, expectedSeriesId: seriesId, expectedSeasonId: seasonId, requireExplicitSeasonId: false) else {
            return ([], false)
        }
        return (outcome.items.map { overlayLiveUserData(on: $0) }, true)
    }

    func fetchEpisodes(seriesId: String, seasonId: String? = nil, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        await fetchEpisodesResult(seriesId: seriesId, seasonId: seasonId, stamp: stamp).items
    }

    func fetchSimilar(itemId: String) async -> [EmbyItem] {
        guard let stamp = currentStamp() else { return [] }
        return await fetchItems(
            path: "/Items/\(itemId)/Similar?UserId=\(userId)&Limit=14&Fields=Overview,PrimaryImageAspectRatio,ProductionYear,CommunityRating",
            stamp: stamp
        )
    }

    func fetchCollectionItems(boxSetId: String) async -> [EmbyItem] {
        guard let stamp = currentStamp() else { return [] }
        let path = "/Users/\(userId)/Items?ParentId=\(boxSetId)&SortBy=ProductionYear,PremiereDate,SortName&SortOrder=Ascending&EnableImageTypes=Primary,Backdrop,Thumb,Logo&Fields=\(standardItemFields)"
        let children = await fetchItems(path: path, stamp: stamp)
        guard isCurrent(stamp) else { return [] }
        return children.map { overlayLiveUserData(on: $0) }
    }

    func bifTrickplayURLs(itemId: String, mediaSourceId: String?) -> [URL] {
        var urls: [URL] = []
        for width in [320, 240] {
            var path = "/Videos/\(itemId)/index.bif?Width=\(width)&api_key=\(accessToken)"
            if let msId = mediaSourceId, !msId.isEmpty,
               let encoded = msId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                path += "&MediaSourceId=\(encoded)"
            }
            if let u = endpointURL(path) {
                urls.append(u)
            }
        }
        return urls
    }

    func chapterImageURL(itemId: String, chapterIndex: Int, imageTag: String?, maxWidth: Int = 360) -> URL? {
        guard let tag = imageTag, !tag.isEmpty else { return nil }
        return endpointURL("/Items/\(itemId)/Images/Chapter/\(chapterIndex)?maxWidth=\(maxWidth)&quality=84&tag=\(tag)")
    }

    func search(query: String) async -> [EmbyItem] {
        guard let stamp = currentStamp() else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "Recursive", value: "true"),
            URLQueryItem(name: "SearchTerm", value: trimmed),
            URLQueryItem(name: "IncludeItemTypes", value: "Movie,Series,Episode,BoxSet"),
            URLQueryItem(name: "Limit", value: "40"),
            URLQueryItem(name: "EnableImageTypes", value: "Primary,Backdrop,Thumb,Logo"),
            URLQueryItem(name: "Fields", value: standardItemFields)
        ]
        let q = comps.percentEncodedQuery ?? ""
        return await fetchItems(path: "/Users/\(userId)/Items?\(q)", stamp: stamp)
            .filter { $0.itemType != "CollectionFolder" }
    }

    // MARK: - Artwork URL Builders (Apple TV / Infuse Multi-Aspect Artwork)

    func posterURL(for item: EmbyItem, maxWidth: Int = 460) -> URL? {
        if item.isEpisode, let seriesId = item.SeriesId {
            if let tag = item.SeriesPrimaryImageTag {
                return endpointURL("/Items/\(seriesId)/Images/Primary?maxWidth=\(maxWidth)&quality=90&tag=\(tag)")
            }
            return endpointURL("/Items/\(seriesId)/Images/Primary?maxWidth=\(maxWidth)&quality=90")
        }
        if let tag = item.ImageTags?["Primary"] {
            return endpointURL("/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&quality=90&tag=\(tag)")
        }
        return endpointURL("/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&quality=90")
    }

    func wideCardURL(for item: EmbyItem, maxWidth: Int = 760) -> URL? {
        if item.isEpisode {
            if let tag = item.ImageTags?["Primary"] {
                return endpointURL("/Items/\(item.Id)/Images/Primary?maxWidth=\(maxWidth)&quality=88&tag=\(tag)")
            }
            if let thumbTag = item.ImageTags?["Thumb"] {
                return endpointURL("/Items/\(item.Id)/Images/Thumb?maxWidth=\(maxWidth)&quality=88&tag=\(thumbTag)")
            }
        }
        if let thumbTag = item.ImageTags?["Thumb"] {
            return endpointURL("/Items/\(item.Id)/Images/Thumb?maxWidth=\(maxWidth)&quality=88&tag=\(thumbTag)")
        }
        return backdropURL(for: item, maxWidth: maxWidth) ?? posterURL(for: item, maxWidth: maxWidth)
    }

    func backdropURL(for item: EmbyItem, maxWidth: Int = 1920) -> URL? {
        if let tags = item.BackdropImageTags, let first = tags.first {
            return endpointURL("/Items/\(item.Id)/Images/Backdrop/0?maxWidth=\(maxWidth)&quality=90&tag=\(first)")
        }
        if let parentId = item.ParentBackdropItemId,
           let pTags = item.ParentBackdropImageTags, let first = pTags.first {
            return endpointURL("/Items/\(parentId)/Images/Backdrop/0?maxWidth=\(maxWidth)&quality=90&tag=\(first)")
        }
        if item.isEpisode, let seriesId = item.SeriesId {
            return endpointURL("/Items/\(seriesId)/Images/Backdrop/0?maxWidth=\(maxWidth)&quality=90")
        }
        return nil
    }

    func logoURL(for item: EmbyItem, maxWidth: Int = 800) -> URL? {
        if let logoTag = item.ImageTags?["Logo"] {
            return endpointURL("/Items/\(item.Id)/Images/Logo?maxWidth=\(maxWidth)&quality=92&tag=\(logoTag)")
        }
        if let parentLogoId = item.ParentLogoItemId, let parentTag = item.ParentLogoImageTag {
            return endpointURL("/Items/\(parentLogoId)/Images/Logo?maxWidth=\(maxWidth)&quality=92&tag=\(parentTag)")
        }
        return nil
    }

    func personImageURL(for person: EmbyPerson, maxWidth: Int = 260) -> URL? {
        guard let pid = person.Id else { return nil }
        if let tag = person.PrimaryImageTag {
            return endpointURL("/Items/\(pid)/Images/Primary?maxWidth=\(maxWidth)&quality=85&tag=\(tag)")
        }
        return endpointURL("/Items/\(pid)/Images/Primary?maxWidth=\(maxWidth)&quality=85")
    }

    // MARK: - Emby Server Remote Subtitle Search & Download

    struct RemoteSubtitleResult: Decodable {
        let Id: String
        let Name: String
        let Format: String?
        let ProviderName: String?
        let ThreeLetterISOLanguageName: String?
        let IsHashMatch: Bool?
        let DownloadCount: Int?

        enum CodingKeys: String, CodingKey {
            case Id, Name, Format, ProviderName, ThreeLetterISOLanguageName, IsHashMatch, DownloadCount
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.Id = c.decodeFlexString(.Id) ?? ""
            self.Name = c.decodeFlexString(.Name) ?? ""
            self.Format = c.decodeFlexString(.Format)
            self.ProviderName = c.decodeFlexString(.ProviderName)
            self.ThreeLetterISOLanguageName = c.decodeFlexString(.ThreeLetterISOLanguageName)
            self.IsHashMatch = c.decodeFlexBool(.IsHashMatch)
            self.DownloadCount = c.decodeFlexInt(.DownloadCount)
        }
    }

    func searchServerRemoteSubtitles(itemId: String, language: String, mediaSourceId: String?) async -> [RemoteSubtitleResult] {
        guard let stamp = currentStamp() else { return [] }
        var path = "/Items/\(itemId)/RemoteSearch/Subtitles/\(language)"
        if let msId = mediaSourceId, !msId.isEmpty,
           let encoded = msId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?MediaSourceId=\(encoded)"
        }
        guard let url = endpointURL(path) else { return [] }
        let capturedSession = self.session
        var req = URLRequest(url: url)
        req.timeoutInterval = 5.0
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, res) = try? await capturedSession.data(for: req),
              isCurrent(stamp),
              let http = res as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let list = try? JSONDecoder().decode([RemoteSubtitleResult].self, from: data) else {
            return []
        }
        return list.filter { !$0.Id.isEmpty && !$0.Name.isEmpty }
    }

    func downloadServerRemoteSubtitle(itemId: String, subtitleId: String) async -> Bool {
        guard let stamp = currentStamp(),
              let encodedSubId = subtitleId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = endpointURL("/Items/\(itemId)/RemoteSearch/Subtitles/\(encodedSubId)") else {
            return false
        }
        let capturedSession = self.session
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 14.0
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        guard let (_, res) = try? await capturedSession.data(for: req),
              isCurrent(stamp),
              let http = res as? HTTPURLResponse else {
            return false
        }
        return (200...299).contains(http.statusCode)
    }
}
