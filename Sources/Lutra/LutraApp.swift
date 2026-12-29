import SwiftUI
import AppKit
import CMPV

final class LutraAppDelegate: NSObject, NSApplicationDelegate {
    weak var embyService: EmbyService?
    private var windowObservers: [NSObjectProtocol] = []
    private var isTerminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)

        DispatchQueue.main.async {
            for window in NSApplication.shared.windows {
                Self.configureImmersiveWindow(window)
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
        }

        // Re-ensure transparent full-bleed titlebar after exiting native macOS Fullscreen
        let exitObs = NotificationCenter.default.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: nil,
            queue: .main
        ) { note in
            MainActor.assumeIsolated {
                if let win = note.object as? NSWindow {
                    Self.configureImmersiveWindow(win)
                }
            }
        }
        windowObservers.append(exitObs)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let emby = embyService, emby.activeSessionHook != nil else {
            return .terminateNow
        }
        guard !isTerminating else {
            return .terminateLater
        }
        isTerminating = true

        var didReply = false
        let replyOnce: () -> Void = {
            if !didReply {
                didReply = true
                sender.reply(toApplicationShouldTerminate: true)
            }
        }

        // Bounded safety net using Task.sleep so Cmd+Q can never hang indefinitely.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            replyOnce()
        }

        Task { @MainActor in
            await emby.flushActivePlaybackBeforeTermination()
            replyOnce()
        }
        return .terminateLater
    }

    static let mainWindowAutosaveName = NSWindow.FrameAutosaveName("LutraMainWindow")

    @MainActor
    static func configureImmersiveWindow(_ window: NSWindow) {
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        if !window.styleMask.contains(.fullScreen) {
            window.styleMask.insert(.fullSizeContentView)
        }
        window.backgroundColor = NSColor(calibratedRed: 0.04, green: 0.04, blue: 0.06, alpha: 1.0)
        window.isMovableByWindowBackground = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        if !window.styleMask.contains(.fullScreen),
           !MiniPlayerWindowCoordinator.isMiniPlayerActive,
           window.frameAutosaveName != mainWindowAutosaveName {
            window.setFrameAutosaveName(mainWindowAutosaveName)
        }
        if !MiniPlayerWindowCoordinator.isMiniPlayerActive && !MiniPlayerWindowCoordinator.isPlayerViewActive {
            for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(type)?.alphaValue = 1.0
                window.standardWindowButton(type)?.isHidden = false
            }
        }
    }
}

@main
struct LutraApp: App {
    @NSApplicationDelegateAdaptor(LutraAppDelegate.self) private var appDelegate
    @StateObject private var emby = EmbyService()

    init() {
        // Configure MoltenVK ICD environment before SwiftUI / URLSession spawn worker threads.
        CMPVRenderBridge.configureMoltenVKEnvironmentIfNeeded()
    }

    var body: some Scene {
        // Use standard WindowGroup + .unified(showsTitle: false) instead of .hiddenTitleBar
        // to avoid macOS SwiftUI's fullscreen hit-testing, toolbar band, and exit-fullscreen layout bugs.
        WindowGroup("Lutra") {
            RootView(emby: emby)
                .background(WindowConfigurator())
                .onAppear {
                    appDelegate.embyService = emby
                }
        }
        .defaultSize(width: 1360, height: 860)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("媒体库") {
                Button("刷新首页与片库") {
                    Task { await emby.fetchHomeContent(force: true) }
                }
                .keyboardShortcut("r", modifiers: [.command])

                Button("搜索影片与剧集") {
                    NotificationCenter.default.post(name: .embyOpenSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command])

                Divider()

                Button("返回上一级") {
                    NotificationCenter.default.post(name: .embyNavigateBack, object: nil)
                }
                .keyboardShortcut("[", modifiers: [.command])
            }
        }
    }
}

private struct WindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            if let window = view.window {
                LutraAppDelegate.configureImmersiveWindow(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async {
            if let window = nsView.window {
                LutraAppDelegate.configureImmersiveWindow(window)
            }
        }
    }
}
