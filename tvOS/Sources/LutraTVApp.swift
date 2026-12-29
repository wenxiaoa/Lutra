import SwiftUI
import AVFoundation
import UIKit

@main
struct LutraTVApp: App {
    @StateObject private var emby = EmbyService()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        configureAudioSession()
    }

    var body: some Scene {
        WindowGroup {
            TVRootView(emby: emby)
                .preferredColorScheme(.dark)
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .background {
                        Task {
                            await emby.handleAppBackgroundPause()
                        }
                    }
                }
        }
    }

    private func configureAudioSession() {
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                try session.setActive(true)
            } catch {
                // Best-effort audio session activation
            }
        }
    }
}
