import Foundation
import CFNetwork

// MARK: - EmbyService + 302 DirectPlay Resolution, Proxy Passthrough & Session Telemetry

extension EmbyService {
    func resolvePlaybackStream(
        for item: EmbyItem,
        preferredMediaSourceId: String? = nil,
        useUniversalEngine: Bool = true,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil,
        requireConfirmedSource: Bool? = nil
    ) async -> ResolvedPlaybackStream? {
        guard let stamp = currentStamp() else { return nil }
        let capturedSession = self.session
        let capturedHeaders = self.standardHeaders
        let profile = useUniversalEngine ? Self.universalDirectPlayProfile() : Self.nativeAVPlayerDeviceProfile()

        var queryItems = [
            URLQueryItem(name: "UserId", value: userId),
            URLQueryItem(name: "StartTimeTicks", value: "0"),
            URLQueryItem(name: "IsPlayback", value: "true"),
            URLQueryItem(name: "AutoOpenLiveStream", value: "true"),
            URLQueryItem(name: "MaxStreamingBitrate", value: "200000000")
        ]
        if let msId = preferredMediaSourceId ?? item.MediaSources?.first?.Id {
            queryItems.append(URLQueryItem(name: "MediaSourceId", value: msId))
        }
        if let aIdx = audioStreamIndex {
            queryItems.append(URLQueryItem(name: "AudioStreamIndex", value: "\(aIdx)"))
        }
        if let sIdx = subtitleStreamIndex, sIdx >= 0 {
            queryItems.append(URLQueryItem(name: "SubtitleStreamIndex", value: "\(sIdx)"))
        }

        var comps = URLComponents()
        comps.queryItems = queryItems
        let q = comps.percentEncodedQuery ?? ""

        var pbResponse: EmbyPlaybackInfoResponse?
        if let pbURL = endpointURL("/Items/\(item.Id)/PlaybackInfo?\(q)") {
            var req = URLRequest(url: pbURL)
            req.httpMethod = "POST"
            for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = ["DeviceProfile": profile]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            if let (data, res) = try? await capturedSession.data(for: req),
               isCurrent(stamp),
               let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                pbResponse = try? JSONDecoder().decode(EmbyPlaybackInfoResponse.self, from: data)
            }
        }
        guard isCurrent(stamp) else { return nil }

        let responseSources = pbResponse?.MediaSources ?? []
        let itemSources = item.MediaSources ?? []
        var mergedSources: [EmbyMediaSource] = []
        var seenSourceIds = Set<String>()
        for src in responseSources where seenSourceIds.insert(src.Id).inserted {
            mergedSources.append(src)
        }
        for src in itemSources where seenSourceIds.insert(src.Id).inserted {
            mergedSources.append(src)
        }
        let chosenSource: EmbyMediaSource?
        if let wanted = preferredMediaSourceId, !wanted.isEmpty {
            let mustConfirm = requireConfirmedSource ?? true
            if let exact = responseSources.first(where: { $0.Id == wanted }) {
                chosenSource = exact
            } else if mustConfirm {
                // Explicit / manual source selection requires confirmation from a non-empty PlaybackInfo response.
                return nil
            } else if !responseSources.isEmpty {
                // Never silently play a different version when server returned a non-empty list lacking the requested ID.
                return nil
            } else {
                // Non-strict automatic initial playback compatibility when PlaybackInfo failed or returned empty.
                chosenSource = itemSources.first(where: { $0.Id == wanted })
            }
        } else {
            chosenSource = responseSources.first ?? itemSources.first
        }
        let candidates = mergedSources

        // Priority 1: DirectStreamUrl returned by PlaybackInfo (Terminus & Emby 302 Direct Play / Direct Stream)
        if let dsPath = chosenSource?.DirectStreamUrl, !dsPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: dsPath) {
            let method = Self.inferPlayMethod(fromDirectStreamURL: fullURL, source: chosenSource)
            let isHLS = fullURL.path.lowercased().contains(".m3u8")
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                modeDescription: Self.modeDescription(for: method, isHLS: isHLS),
                playMethod: method,
                isHLS: isHLS,
                proxyURL: detectProxy(for: fullURL)
            )
        }

        // Priority 2: If Universal Engine OR source supports DirectPlay, build standard static stream URL
        if useUniversalEngine || (chosenSource?.SupportsDirectPlay == true) || chosenSource == nil {
            let msId = chosenSource?.Id ?? preferredMediaSourceId ?? item.Id
            let ext = chosenSource?.Container.map { ".\($0)" } ?? ""
            var streamComps = URLComponents()
            streamComps.queryItems = [
                URLQueryItem(name: "static", value: "true"),
                URLQueryItem(name: "MediaSourceId", value: msId),
                URLQueryItem(name: "DeviceId", value: deviceId),
                URLQueryItem(name: "api_key", value: accessToken)
            ]
            let streamQuery = streamComps.percentEncodedQuery ?? ""
            let rawPath = "/Videos/\(item.Id)/stream\(ext)?\(streamQuery)"
            if let fullURL = endpointURL(rawPath) {
                return ResolvedPlaybackStream(
                    url: fullURL,
                    headers: redirectSafeStreamHeaders,
                    playSessionId: pbResponse?.PlaySessionId,
                    mediaSource: chosenSource,
                    allMediaSources: candidates,
                    modeDescription: Self.modeDescription(for: .directPlay, isHLS: false),
                    playMethod: .directPlay,
                    isHLS: false,
                    proxyURL: detectProxy(for: fullURL)
                )
            }
        }

        // Priority 3: Server-provided TranscodingUrl (may be HLS Remux/DirectStream OR Transcode)
        if let transPath = chosenSource?.TranscodingUrl, !transPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: transPath) {
            let method = Self.inferPlayMethod(fromTranscodingURL: fullURL, source: chosenSource)
            let isHLS = fullURL.path.lowercased().contains(".m3u8")
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                modeDescription: Self.modeDescription(for: method, isHLS: isHLS),
                playMethod: method,
                isHLS: isHLS,
                proxyURL: detectProxy(for: fullURL)
            )
        }

        var fbComps = URLComponents()
        fbComps.queryItems = [
            URLQueryItem(name: "static", value: "true"),
            URLQueryItem(name: "api_key", value: accessToken)
        ]
        let fallbackPath = "/Videos/\(item.Id)/stream?\(fbComps.percentEncodedQuery ?? "")"
        guard let fallbackURL = endpointURL(fallbackPath) else { return nil }
        return ResolvedPlaybackStream(
            url: fallbackURL,
            headers: redirectSafeStreamHeaders,
            playSessionId: pbResponse?.PlaySessionId,
            mediaSource: chosenSource,
            allMediaSources: candidates,
            modeDescription: Self.modeDescription(for: .directPlay, isHLS: false),
            playMethod: .directPlay,
            isHLS: false,
            proxyURL: detectProxy(for: fallbackURL)
        )
    }

    // MARK: - PlayMethod Inference (Protocol-Accurate, Never Assumes HLS == Transcode)

    nonisolated static func inferPlayMethod(fromDirectStreamURL url: URL, source: EmbyMediaSource?) -> EmbyPlayMethod {
        let params = lowercaseQueryMap(for: url)
        if params["static"] == "true" {
            return .directPlay
        }
        if hasExplicitEncodeParams(params) {
            return .transcode
        }
        let isHLS = url.path.lowercased().contains(".m3u8")
        if isHLS || params["static"] == "false" {
            return .directStream
        }
        if source?.SupportsDirectPlay == false && source?.SupportsDirectStream == true {
            return .directStream
        }
        return .directPlay
    }

    nonisolated static func inferPlayMethod(fromTranscodingURL url: URL, source: EmbyMediaSource?) -> EmbyPlayMethod {
        let params = lowercaseQueryMap(for: url)
        if params["static"] == "true" {
            return .directPlay
        }

        let videoCodec = params["videocodec"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let audioCodec = params["audiocodec"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let transcodeReasonsRaw = params["transcodereasons"] ?? ""
        let reasons = Set(
            transcodeReasonsRaw
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        if hasExplicitEncodeParams(params) {
            return .transcode
        }

        // Pure container remux (e.g. MKV -> HLS fMP4 with copy streams) is DirectStream, not Transcode.
        let remuxOnlyReasons: Set<String> = ["containernotsupported", "directplayerror"]
        if !reasons.isEmpty {
            if reasons.isSubset(of: remuxOnlyReasons) {
                return .directStream
            }
            return .transcode
        }

        if videoCodec == "copy" && audioCodec == "copy" {
            return .directStream
        }

        if source?.SupportsDirectStream == true && source?.SupportsTranscoding != true {
            return .directStream
        }

        return .transcode
    }

    private nonisolated static func hasExplicitEncodeParams(_ params: [String: String]) -> Bool {
        let videoCodec = params["videocodec"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let audioCodec = params["audiocodec"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let videoIsCopyOrUnset = videoCodec.isEmpty || videoCodec == "copy"
        let audioIsCopyOrUnset = audioCodec.isEmpty || audioCodec == "copy"
        return !videoIsCopyOrUnset
            || !audioIsCopyOrUnset
            || params["videobitrate"] != nil
            || params["audiobitrate"] != nil
            || params["maxwidth"] != nil
            || params["maxheight"] != nil
            || (params["subtitlemethod"] == "encode")
    }

    nonisolated static func modeDescription(for method: EmbyPlayMethod, isHLS: Bool) -> String {
        switch method {
        case .directPlay:
            return "原画直连 Direct Play"
        case .directStream:
            return isHLS ? "无损封装 HLS Direct Stream" : "无损流化 Direct Stream"
        case .transcode:
            return isHLS ? "服务端转码 HLS Transcode" : "服务端转码 Transcode"
        }
    }

    private nonisolated static func lowercaseQueryMap(for url: URL) -> [String: String] {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return [:]
        }
        var map: [String: String] = [:]
        for item in items {
            if let val = item.value {
                map[item.name.lowercased()] = val.lowercased()
            }
        }
        return map
    }

    private func buildAuthenticatedStreamURL(from serverReturnedPath: String) -> URL? {
        if serverReturnedPath.lowercased().hasPrefix("http://") || serverReturnedPath.lowercased().hasPrefix("https://") {
            return URL(string: serverReturnedPath)
        }
        guard var url = endpointURL(serverReturnedPath) else { return nil }
        let abs = url.absoluteString
        if !abs.lowercased().contains("api_key=") && !accessToken.isEmpty,
           var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            var items = comps.queryItems ?? []
            items.append(URLQueryItem(name: "api_key", value: accessToken))
            comps.queryItems = items
            if let withKey = comps.url {
                url = withKey
            }
        }
        return url
    }

    func externalSubtitleURL(itemId: String, mediaSourceId: String, stream: EmbyMediaStream) -> URL? {
        if let delivery = stream.DeliveryUrl, !delivery.isEmpty {
            return buildAuthenticatedStreamURL(from: delivery)
        }
        let path = "/Videos/\(itemId)/\(mediaSourceId)/Subtitles/\(stream.Index)/0/Stream.vtt?api_key=\(accessToken)"
        return endpointURL(path)
    }

    // MARK: - Automatic Silent macOS System Proxy Passthrough

    func detectProxy(for targetURL: URL) -> String? {
        #if os(macOS)
        guard let unmanagedSettings = CFNetworkCopySystemProxySettings() else { return nil }
        let settings = unmanagedSettings.takeRetainedValue()
        let unmanagedProxies = CFNetworkCopyProxiesForURL(targetURL as CFURL, settings)
        let proxies = unmanagedProxies.takeRetainedValue() as? [[String: Any]] ?? []

        for proxy in proxies {
            guard let pType = proxy[kCFProxyTypeKey as String] as? String else { continue }
            if pType == (kCFProxyTypeNone as String) {
                return nil
            }
            if pType == (kCFProxyTypeHTTP as String) || pType == (kCFProxyTypeHTTPS as String),
               let host = proxy[kCFProxyHostNameKey as String] as? String,
               let port = proxy[kCFProxyPortNumberKey as String] as? Int {
                let scheme = pType == (kCFProxyTypeHTTPS as String) ? "https" : "http"
                return "\(scheme)://\(host):\(port)"
            }
        }
        return nil
        #else
        return (activeProxy ?? NetworkSessionFactory.loadSavedProxy(from: defaults))?.displayURL
        #endif
    }

    // MARK: - Playback Session Progress Sync (Start / Progress / Stopped)

    @discardableResult
    func reportPlaybackStart(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        playMethod: EmbyPlayMethod = .directPlay,
        stamp: SessionStamp? = nil
    ) async -> Bool {
        guard let effectiveStamp = stamp ?? currentStamp(), isCurrent(effectiveStamp) else { return false }
        unmarkHiddenFromResume(itemId)
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0),
            "IsPaused": false,
            "CanSeek": true,
            "PlayMethod": playMethod.rawValue
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        return await postSessionEvent(path: "/Sessions/Playing", payload: payload, stamp: effectiveStamp)
    }

    @discardableResult
    func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        isPaused: Bool,
        playMethod: EmbyPlayMethod = .directPlay,
        stamp: SessionStamp? = nil
    ) async -> Bool {
        guard let effectiveStamp = stamp ?? currentStamp(), isCurrent(effectiveStamp) else { return false }
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0),
            "IsPaused": isPaused,
            "CanSeek": true,
            "PlayMethod": playMethod.rawValue
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        return await postSessionEvent(path: "/Sessions/Playing/Progress", payload: payload, stamp: effectiveStamp)
    }

    @discardableResult
    func reportPlaybackStopped(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        stamp: SessionStamp? = nil
    ) async -> Bool {
        guard let effectiveStamp = stamp ?? currentStamp(), isCurrent(effectiveStamp) else { return false }
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0)
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        return await postSessionEvent(path: "/Sessions/Playing/Stopped", payload: payload, stamp: effectiveStamp)
    }

    /// Asynchronously hydrates the episode playback queue for a directly resumed episode
    /// (e.g. from Continue Watching), handling Season 0 Specials, skipped numbers, multi-version
    /// duplicates, cross-season handoff, and series finales.
    func resolveEpisodeQueue(for item: EmbyItem, stamp: SessionStamp? = nil) async -> [EmbyItem] {
        guard item.isEpisode,
              let seriesId = item.SeriesId,
              !seriesId.isEmpty,
              let effectiveStamp = stamp ?? currentStamp(),
              isCurrent(effectiveStamp) else {
            return []
        }

        let seasons = await fetchSeasons(seriesId: seriesId)
        guard isCurrent(effectiveStamp), !Task.isCancelled else { return [] }

        let targetSeasonId: String? = {
            if let sid = item.SeasonId, !sid.isEmpty {
                return sid
            }
            if let pIdx = item.ParentIndexNumber,
               let match = seasons.first(where: { $0.IndexNumber == pIdx }) {
                return match.Id
            }
            return PlayerSessionLifecycle.preferredSeasonId(
                in: seasons,
                seriesId: seriesId,
                resumeItems: [item],
                nextUpItems: []
            )
        }()

        let currentSeasonEpisodes = await fetchEpisodes(seriesId: seriesId, seasonId: targetSeasonId)
        guard isCurrent(effectiveStamp), !Task.isCancelled else { return [] }

        var combined = currentSeasonEpisodes
        if !combined.contains(where: { $0.Id == item.Id }) {
            combined.append(item)
        }
        var sorted = PlayerSessionLifecycle.sortedDeduplicatedEpisodes(combined)

        // If the current episode is the last episode in a regular season (> 0),
        // append the next regular season so cross-season auto-next works seamlessly.
        let currentSeasonNumber = item.ParentIndexNumber
            ?? seasons.first(where: { $0.Id == targetSeasonId })?.IndexNumber
            ?? 1

        if currentSeasonNumber > 0,
           PlayerSessionLifecycle.nextEpisode(after: item, in: sorted) == nil {
            let regularSeasons = seasons
                .filter { ($0.IndexNumber ?? 0) > 0 }
                .sorted { ($0.IndexNumber ?? 0) < ($1.IndexNumber ?? 0) }
            if let nextSeason = regularSeasons.first(where: { ($0.IndexNumber ?? 0) > currentSeasonNumber }) {
                let nextEpisodes = await fetchEpisodes(seriesId: seriesId, seasonId: nextSeason.Id)
                guard isCurrent(effectiveStamp), !Task.isCancelled else { return sorted }
                if !nextEpisodes.isEmpty {
                    sorted = PlayerSessionLifecycle.sortedDeduplicatedEpisodes(sorted + nextEpisodes)
                }
            }
        }

        return sorted
    }

    private func postSessionEvent(path: String, payload: [String: Any], stamp: SessionStamp) async -> Bool {
        guard isCurrent(stamp), let url = endpointURL(path) else { return false }
        let capturedSession = self.session
        let capturedHeaders = self.standardHeaders
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in capturedHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        let startedAt = CFAbsoluteTimeGetCurrent()
        do {
            let (_, res) = try await capturedSession.data(for: req)
            let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            guard let http = res as? HTTPURLResponse else {
                DiagnosticsLogger.shared.record(category: "playback", route: path, durationMs: durMs, outcome: "no-http-response", isError: true)
                return false
            }
            let ok = (200...299).contains(http.statusCode)
            DiagnosticsLogger.shared.record(
                category: "playback",
                route: path,
                statusCode: http.statusCode,
                durationMs: durMs,
                outcome: ok ? "ok" : "HTTP-\(http.statusCode)",
                isError: !ok
            )
            return ok
        } catch {
            let durMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
            if !Task.isCancelled && (error as? URLError)?.code != .cancelled {
                DiagnosticsLogger.shared.record(category: "playback", route: path, durationMs: durMs, outcome: "network-error", isError: true)
            }
            return false
        }
    }

    // MARK: - Device Profiles

    private static func universalDirectPlayProfile() -> [String: Any] {
        [
            "Name": "Lutra \(ClientIdentity.deviceName) Universal DirectPlay",
            "MaxStreamingBitrate": 200_000_000,
            "MaxStaticBitrate": 200_000_000,
            "DirectPlayProfiles": [
                [
                    "Container": "mkv,mp4,m4v,mov,webm,avi,ts,m2ts,flv,wmv,mpg,mpeg,ogv,strm",
                    "Type": "Video"
                ],
                [
                    "Container": "mp3,aac,m4a,flac,alac,wav,ogg,opus,wma",
                    "Type": "Audio"
                ]
            ],
            "TranscodingProfiles": [],
            "SubtitleProfiles": [
                ["Format": "srt", "Method": "Embed"],
                ["Format": "srt", "Method": "External"],
                ["Format": "subrip", "Method": "Embed"],
                ["Format": "subrip", "Method": "External"],
                ["Format": "ass", "Method": "Embed"],
                ["Format": "ass", "Method": "External"],
                ["Format": "ssa", "Method": "Embed"],
                ["Format": "ssa", "Method": "External"],
                ["Format": "pgssub", "Method": "Embed"],
                ["Format": "dvdsub", "Method": "Embed"],
                ["Format": "vtt", "Method": "External"]
            ]
        ]
    }

    private static func nativeAVPlayerDeviceProfile() -> [String: Any] {
        [
            "Name": "Lutra \(ClientIdentity.deviceName) AVPlayer",
            "MaxStreamingBitrate": 140_000_000,
            "MaxStaticBitrate": 140_000_000,
            "DirectPlayProfiles": [
                [
                    "Container": "mp4,m4v,mov",
                    "Type": "Video",
                    "VideoCodec": "h264,hevc,h265,av1,mpeg4",
                    "AudioCodec": "aac,ac3,eac3,mp3,flac,alac,pcm"
                ]
            ],
            "TranscodingProfiles": [
                [
                    "Container": "mp4",
                    "Type": "Video",
                    "VideoCodec": "h264,hevc",
                    "AudioCodec": "aac,ac3,eac3,mp3,alac",
                    "Protocol": "hls",
                    "Context": "Streaming",
                    "MaxAudioChannels": "8",
                    "MinSegments": 1,
                    "BreakOnNonKeyFrames": true
                ]
            ],
            "SubtitleProfiles": [
                ["Format": "vtt", "Method": "External"],
                ["Format": "srt", "Method": "External"],
                ["Format": "subrip", "Method": "External"],
                ["Format": "ass", "Method": "External"],
                ["Format": "ssa", "Method": "External"],
                ["Format": "mov_text", "Method": "Embed"],
                ["Format": "pgssub", "Method": "Encode"]
            ]
        ]
    }
}
