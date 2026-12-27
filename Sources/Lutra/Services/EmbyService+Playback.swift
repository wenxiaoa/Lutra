import Foundation

// MARK: - EmbyService + 302 DirectPlay Resolution, Proxy Passthrough & Session Telemetry

extension EmbyService {
    func resolvePlaybackStream(
        for item: EmbyItem,
        preferredMediaSourceId: String? = nil,
        useUniversalEngine: Bool = true,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil,
        stamp: SessionStamp? = nil
    ) async -> ResolvedPlaybackStream? {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else { return nil }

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
        var pbStatusCode: Int?
        let pbStartedAt = CFAbsoluteTimeGetCurrent()
        if let pbURL = endpointURL("/Items/\(item.Id)/PlaybackInfo?\(q)") {
            var req = URLRequest(url: pbURL)
            req.httpMethod = "POST"
            for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = ["DeviceProfile": profile]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            if let (data, res) = try? await session.data(for: req),
               let http = res as? HTTPURLResponse {
                pbStatusCode = http.statusCode
                if (200...299).contains(http.statusCode) {
                    pbResponse = try? JSONDecoder().decode(EmbyPlaybackInfoResponse.self, from: data)
                }
            }
        }
        let pbDurationMs = Int((CFAbsoluteTimeGetCurrent() - pbStartedAt) * 1000)

        guard !Task.isCancelled, isCurrentSession(effectiveStamp) else { return nil }

        let candidates = pbResponse?.MediaSources ?? item.MediaSources ?? []
        let chosenSource: EmbyMediaSource? = {
            if let wanted = preferredMediaSourceId,
               let match = candidates.first(where: { $0.Id == wanted }) {
                return match
            }
            return candidates.first
        }()

        // Priority 1: DirectStreamUrl returned by PlaybackInfo (Terminus & Emby 302 Direct Play!)
        if let dsPath = chosenSource?.DirectStreamUrl, !dsPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: dsPath) {
            let isHLS = fullURL.path.lowercased().contains(".m3u8")
            let method = Self.derivePlayMethod(source: chosenSource, isHLS: isHLS, usedTranscodingURL: false)
            DiagnosticsLogger.shared.record(
                category: "playback",
                route: "/Items/{id}/PlaybackInfo",
                statusCode: pbStatusCode,
                durationMs: pbDurationMs,
                outcome: "resolved:\(method.rawValue)"
            )
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                playMethod: method,
                modeDescription: method.displayDescription,
                isHLS: isHLS,
                proxyURL: detectProxy(for: fullURL)
            )
        }

        // Priority 2: Static DirectPlay stream URL
        if useUniversalEngine || (chosenSource?.SupportsDirectPlay == true) || chosenSource == nil {
            let msId = chosenSource?.Id ?? preferredMediaSourceId ?? item.Id
            let ext = chosenSource?.Container.map { ".\($0)" } ?? ""
            let rawPath = "/Videos/\(item.Id)/stream\(ext)?static=true&MediaSourceId=\(msId)&DeviceId=\(deviceId)&api_key=\(accessToken)"
            if let fullURL = endpointURL(rawPath) {
                DiagnosticsLogger.shared.record(
                    category: "playback",
                    route: "/Items/{id}/PlaybackInfo",
                    statusCode: pbStatusCode,
                    durationMs: pbDurationMs,
                    outcome: "resolved:\(EmbyPlayMethod.directPlay.rawValue):static"
                )
                return ResolvedPlaybackStream(
                    url: fullURL,
                    headers: redirectSafeStreamHeaders,
                    playSessionId: pbResponse?.PlaySessionId,
                    mediaSource: chosenSource,
                    allMediaSources: candidates,
                    playMethod: .directPlay,
                    modeDescription: EmbyPlayMethod.directPlay.displayDescription,
                    isHLS: false,
                    proxyURL: detectProxy(for: fullURL)
                )
            }
        }

        // Priority 3: HLS Direct Stream / Transcode (for servers requiring remux/transcode under AVPlayer)
        if let transPath = chosenSource?.TranscodingUrl, !transPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: transPath) {
            let method = Self.derivePlayMethod(source: chosenSource, isHLS: true, usedTranscodingURL: true)
            DiagnosticsLogger.shared.record(
                category: "playback",
                route: "/Items/{id}/PlaybackInfo",
                statusCode: pbStatusCode,
                durationMs: pbDurationMs,
                outcome: "resolved:\(method.rawValue):hls"
            )
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                playMethod: method,
                modeDescription: method.displayDescription,
                isHLS: true,
                proxyURL: detectProxy(for: fullURL)
            )
        }

        let fallbackPath = "/Videos/\(item.Id)/stream?static=true&api_key=\(accessToken)"
        guard let fallbackURL = endpointURL(fallbackPath) else {
            DiagnosticsLogger.shared.record(
                category: "playback",
                route: "/Items/{id}/PlaybackInfo",
                statusCode: pbStatusCode,
                durationMs: pbDurationMs,
                outcome: "resolve-failed",
                isError: true
            )
            return nil
        }
        DiagnosticsLogger.shared.record(
            category: "playback",
            route: "/Items/{id}/PlaybackInfo",
            statusCode: pbStatusCode,
            durationMs: pbDurationMs,
            outcome: "resolved:\(EmbyPlayMethod.directPlay.rawValue):fallback"
        )
        return ResolvedPlaybackStream(
            url: fallbackURL,
            headers: redirectSafeStreamHeaders,
            playSessionId: pbResponse?.PlaySessionId,
            mediaSource: chosenSource,
            allMediaSources: candidates,
            playMethod: .directPlay,
            modeDescription: EmbyPlayMethod.directPlay.displayDescription,
            isHLS: false,
            proxyURL: detectProxy(for: fallbackURL)
        )
    }

    static func derivePlayMethod(
        source: EmbyMediaSource?,
        isHLS: Bool,
        usedTranscodingURL: Bool
    ) -> EmbyPlayMethod {
        if usedTranscodingURL {
            if let tURL = source?.TranscodingUrl?.lowercased(),
               !tURL.contains("transcodereasons="),
               tURL.contains("videocodec=copy") || source?.SupportsDirectStream == true {
                return .directStream
            }
            return .transcode
        }
        if isHLS {
            if source?.SupportsDirectStream == true && source?.SupportsTranscoding != true {
                return .directStream
            }
            return .transcode
        }
        return .directPlay
    }

    /// Only attaches `api_key` when the target URL is same-origin with the active Emby server!
    func buildAuthenticatedStreamURL(from serverReturnedPath: String) -> URL? {
        if serverReturnedPath.lowercased().hasPrefix("http://") || serverReturnedPath.lowercased().hasPrefix("https://") {
            return URL(string: serverReturnedPath)
        }
        guard var url = endpointURL(serverReturnedPath) else { return nil }
        let isSameOrigin = activeServerOriginURL.map { NetworkSessionFactory.isSameOrigin($0, url) } ?? false
        let abs = url.absoluteString
        if isSameOrigin && !abs.lowercased().contains("api_key=") && !accessToken.isEmpty {
            let sep = abs.contains("?") ? "&" : "?"
            if let withKey = URL(string: "\(abs)\(sep)api_key=\(accessToken)") {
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
        NetworkSessionFactory.detectSystemProxy(for: targetURL)
    }

    // MARK: - Playback Session Progress Sync (Start / Progress / Stopped)

    func reportPlaybackStart(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        playMethod: EmbyPlayMethod = .directPlay,
        stamp: SessionStamp? = nil
    ) async {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else { return }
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
        await postSessionEvent(path: "/Sessions/Playing", payload: payload, stamp: effectiveStamp)
    }

    func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        isPaused: Bool,
        playMethod: EmbyPlayMethod = .directPlay,
        stamp: SessionStamp? = nil
    ) async -> Bool {
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else { return false }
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
        let effectiveStamp = stamp ?? currentSessionStamp
        guard let effectiveStamp, isCurrentSession(effectiveStamp) else { return false }
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0)
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        let ok = await postSessionEvent(path: "/Sessions/Playing/Stopped", payload: payload, stamp: effectiveStamp)
        if ok, isCurrentSession(effectiveStamp), var snap = localPlaybackSnapshots[itemId] {
            snap.serverConfirmed = true
            localPlaybackSnapshots[itemId] = snap
        }
        return ok
    }

    @discardableResult
    private func postSessionEvent(path: String, payload: [String: Any], stamp: SessionStamp) async -> Bool {
        guard isCurrentSession(stamp), let url = endpointURL(path) else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        guard let (_, res) = try? await session.data(for: req),
              let http = res as? HTTPURLResponse else {
            return false
        }
        return (200...299).contains(http.statusCode)
    }

    // MARK: - Device Profiles

    private static func universalDirectPlayProfile() -> [String: Any] {
        [
            "Name": "Lutra Mac Universal DirectPlay",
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
            "Name": "Lutra Mac AVPlayer",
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
