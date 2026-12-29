import Foundation
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import MediaPlayer

// MARK: - macOS System Media Center Integration (AirPods, Physical Media Keys & Control Center Now Playing)

@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    struct Handlers {
        var onPlay: () -> Void
        var onPause: () -> Void
        var onTogglePlayPause: () -> Void
        var onSkipForward: (Double) -> Void
        var onSkipBackward: (Double) -> Void
        var onSeekTo: (Double) -> Void
        var onNextTrack: (() -> Void)?
    }

    private var handlers: Handlers?
    private var hasRegisteredTargets = false
    private var currentTitle: String = ""
    private var currentSubtitle: String = ""
    private var currentArtwork: MPMediaItemArtwork?
    private var currentArtworkURL: URL?
    private var lastDuration: Double = 0
    private var lastElapsed: Double = 0
    private var lastRate: Double = 1.0
    private var lastIsPlaying: Bool = false

    var isActive: Bool {
        handlers != nil
    }

    private init() {}

    func activate(
        title: String,
        subtitle: String?,
        artworkURL: URL?,
        duration: Double,
        elapsed: Double,
        rate: Double,
        isPlaying: Bool,
        handlers: Handlers
    ) {
        self.handlers = handlers
        self.currentTitle = title
        self.currentSubtitle = subtitle ?? ""
        self.lastDuration = duration
        self.lastElapsed = elapsed
        self.lastRate = rate
        self.lastIsPlaying = isPlaying
        registerCommandTargetsIfNeeded(hasNextTrack: handlers.onNextTrack != nil)

        if currentArtworkURL != artworkURL {
            currentArtwork = nil
            currentArtworkURL = artworkURL
            if let artworkURL {
                Task { [weak self] in
                    guard let self else { return }
                    if let image = await ImagePipeline.shared.loadImage(from: artworkURL, maxPixelSize: 600),
                       self.currentArtworkURL == artworkURL,
                       self.handlers != nil {
                        let size = image.size
                        self.currentArtwork = MPMediaItemArtwork(boundsSize: size) { _ in image }
                        self.publishInfo(
                            duration: self.lastDuration,
                            elapsed: self.lastElapsed,
                            rate: self.lastRate,
                            isPlaying: self.lastIsPlaying
                        )
                    }
                }
            }
        }

        publishInfo(duration: duration, elapsed: elapsed, rate: rate, isPlaying: isPlaying)
    }

    func updateProgress(duration: Double, elapsed: Double, rate: Double, isPlaying: Bool) {
        guard handlers != nil else { return }
        lastDuration = duration
        lastElapsed = elapsed
        lastRate = rate
        lastIsPlaying = isPlaying
        publishInfo(duration: duration, elapsed: elapsed, rate: rate, isPlaying: isPlaying)
    }

    func updateNextTrackHandler(_ onNextTrack: (() -> Void)?) {
        guard handlers != nil else { return }
        handlers?.onNextTrack = onNextTrack
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = (onNextTrack != nil)
    }

    func deactivate() {
        handlers = nil
        currentTitle = ""
        currentSubtitle = ""
        currentArtwork = nil
        currentArtworkURL = nil
        lastDuration = 0
        lastElapsed = 0
        lastRate = 1.0
        lastIsPlaying = false
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped

        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = false
        cmd.pauseCommand.isEnabled = false
        cmd.togglePlayPauseCommand.isEnabled = false
        cmd.skipForwardCommand.isEnabled = false
        cmd.skipBackwardCommand.isEnabled = false
        cmd.changePlaybackPositionCommand.isEnabled = false
        cmd.nextTrackCommand.isEnabled = false
    }

    private func publishInfo(duration: Double, elapsed: Double, rate: Double, isPlaying: Bool) {
        let center = MPNowPlayingInfoCenter.default()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(elapsed, 0),
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? max(rate, 0.1) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
        ]
        if !currentSubtitle.isEmpty {
            info[MPMediaItemPropertyArtist] = currentSubtitle
        }
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let art = currentArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    private func registerCommandTargetsIfNeeded(hasNextTrack: Bool) {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = true
        cmd.pauseCommand.isEnabled = true
        cmd.togglePlayPauseCommand.isEnabled = true
        cmd.skipForwardCommand.isEnabled = true
        cmd.skipBackwardCommand.isEnabled = true
        cmd.changePlaybackPositionCommand.isEnabled = true
        cmd.nextTrackCommand.isEnabled = hasNextTrack

        guard !hasRegisteredTargets else { return }
        hasRegisteredTargets = true

        cmd.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onPlay() }
            return .success
        }

        cmd.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onPause() }
            return .success
        }

        cmd.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onTogglePlayPause() }
            return .success
        }

        cmd.skipForwardCommand.preferredIntervals = [10]
        cmd.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.handlers?.onSkipForward(interval) }
            return .success
        }

        cmd.skipBackwardCommand.preferredIntervals = [10]
        cmd.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            Task { @MainActor in self?.handlers?.onSkipBackward(interval) }
            return .success
        }

        cmd.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let pos = posEvent.positionTime
            Task { @MainActor in self?.handlers?.onSeekTo(pos) }
            return .success
        }

        cmd.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.handlers?.onNextTrack?() }
            return .success
        }
    }
}
