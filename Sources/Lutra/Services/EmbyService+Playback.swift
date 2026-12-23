import Foundation
import CFNetwork

// MARK: - EmbyService + 302 DirectPlay Resolution, Proxy Passthrough & Session Telemetry

extension EmbyService {
    func resolvePlaybackStream(
        for item: EmbyItem,
        preferredMediaSourceId: String? = nil,
        useUniversalEngine: Bool = true,
        audioStreamIndex: Int? = nil,
        subtitleStreamIndex: Int? = nil
    ) async -> ResolvedPlaybackStream? {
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
            for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = ["DeviceProfile": profile]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)

            if let (data, res) = try? await session.data(for: req),
               let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                pbResponse = try? JSONDecoder().decode(EmbyPlaybackInfoResponse.self, from: data)
            }
        }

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
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                modeDescription: "原画直连 Direct Play",
                isHLS: fullURL.path.lowercased().contains(".m3u8"),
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
                    modeDescription: "原画直连 Direct Play",
                    isHLS: false,
                    proxyURL: detectProxy(for: fullURL)
                )
            }
        }

        // Priority 3: HLS Direct Stream / Remux (for private home Emby servers when using AVPlayer)
        if let transPath = chosenSource?.TranscodingUrl, !transPath.isEmpty,
           let fullURL = buildAuthenticatedStreamURL(from: transPath) {
            return ResolvedPlaybackStream(
                url: fullURL,
                headers: redirectSafeStreamHeaders,
                playSessionId: pbResponse?.PlaySessionId,
                mediaSource: chosenSource,
                allMediaSources: candidates,
                modeDescription: "智能流化 HLS Stream",
                isHLS: true,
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
            modeDescription: "原画直连 Direct Play",
            isHLS: false,
            proxyURL: detectProxy(for: fallbackURL)
        )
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
        let raw = (UserDefaults.standard.string(forKey: "lutra_tv_manual_proxy_url") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty,
              let parsed = URL(string: raw),
              let scheme = parsed.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              parsed.host != nil else {
            return nil
        }
        return raw
        #endif
    }

    // MARK: - Playback Session Progress Sync (Start / Progress / Stopped)

    func reportPlaybackStart(itemId: String, mediaSourceId: String?, playSessionId: String?, positionTicks: Int64) async {
        unmarkHiddenFromResume(itemId)
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0),
            "IsPaused": false,
            "CanSeek": true,
            "PlayMethod": "DirectPlay"
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        await postSessionEvent(path: "/Sessions/Playing", payload: payload)
    }

    func reportPlaybackProgress(
        itemId: String,
        mediaSourceId: String?,
        playSessionId: String?,
        positionTicks: Int64,
        isPaused: Bool
    ) async {
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0),
            "IsPaused": isPaused,
            "CanSeek": true,
            "PlayMethod": "DirectPlay"
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        await postSessionEvent(path: "/Sessions/Playing/Progress", payload: payload)
    }

    func reportPlaybackStopped(itemId: String, mediaSourceId: String?, playSessionId: String?, positionTicks: Int64) async {
        var payload: [String: Any] = [
            "ItemId": itemId,
            "PositionTicks": max(positionTicks, 0)
        ]
        if let ms = mediaSourceId { payload["MediaSourceId"] = ms }
        if let ps = playSessionId { payload["PlaySessionId"] = ps }
        await postSessionEvent(path: "/Sessions/Playing/Stopped", payload: payload)
    }

    private func postSessionEvent(path: String, payload: [String: Any]) async {
        guard let url = endpointURL(path) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        for (k, v) in standardHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await session.data(for: req)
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
