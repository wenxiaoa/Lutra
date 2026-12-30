import SwiftUI
import AppKit

// MARK: - Native macOS Liquid Glass Design System (macOS 26+ Hardware Glass + Crisp Edges)
// Note: Intentionally avoids `GlassEffectContainer(spacing:)` around sibling buttons because
// `GlassEffectContainer`'s SDF metaball pass blurs/melts adjacent capsules when gap <= spacing!

struct LiquidGlassCluster<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
    }
}

private struct LiquidGlassSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    let tint: Color?
    let clear: Bool
    let borderColors: [Color]
    let lineWidth: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewBuilder
    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background {
                    shape
                        .fill(Color(red: 0.11, green: 0.11, blue: 0.14).opacity(0.96))
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(0.24))
                            }
                        }
                }
                .overlay(
                    shape.strokeBorder(Color.white.opacity(0.28), lineWidth: 0.9)
                )
        } else if #available(macOS 26.0, *) {
            let base = clear ? Glass.clear : Glass.regular
            let tinted = tint != nil ? base.tint(tint) : base
            let configured = interactive ? tinted.interactive(true) : tinted
            content.glassEffect(configured, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: borderColors,
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: lineWidth
                    )
                )
        }
    }
}

extension View {
    func liquidGlassCapsule(
        interactive: Bool = false,
        tint: Color? = nil,
        clear: Bool = false
    ) -> some View {
        modifier(
            LiquidGlassSurfaceModifier(
                shape: Capsule(),
                interactive: interactive,
                tint: tint,
                clear: clear,
                borderColors: [.white.opacity(0.32), .white.opacity(0.10)],
                lineWidth: 0.8
            )
        )
    }

    func liquidGlassRounded(
        cornerRadius: CGFloat = 16,
        interactive: Bool = false,
        tint: Color? = nil,
        clear: Bool = false
    ) -> some View {
        modifier(
            LiquidGlassSurfaceModifier(
                shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                interactive: interactive,
                tint: tint,
                clear: clear,
                borderColors: [.white.opacity(0.28), .white.opacity(0.08)],
                lineWidth: 0.8
            )
        )
    }

    func liquidGlassCircle(
        interactive: Bool = true,
        tint: Color? = nil,
        clear: Bool = false
    ) -> some View {
        modifier(
            LiquidGlassSurfaceModifier(
                shape: Circle(),
                interactive: interactive,
                tint: tint,
                clear: clear,
                borderColors: [.white.opacity(0.28), .white.opacity(0.28)],
                lineWidth: 0.8
            )
        )
    }
}

// MARK: - Percentage-Filled Liquid Glass "继续播放" Button
// Fills the button horizontally according to actual watch progress (0% ~ 100%)
// with pixel-clipped dual-layer contrast typography so text stays razor-sharp at every percentage.

struct LiquidGlassProgressPlayButton: View {
    let title: String
    var icon: String = "play.fill"
    var progress: Double = 0 // 0.0 ... 1.0
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isHovered: Bool = false

    private var hasProgressFill: Bool {
        progress > 0.005
    }

    private var clampedProgress: CGFloat {
        guard hasProgressFill else { return 0 }
        return CGFloat(min(max(progress, 0.04), 1.0))
    }

    var body: some View {
        Button(action: action) {
            if hasProgressFill {
                // Percentage-filled Liquid Glass Capsule
                buttonLabel(foreground: .white)
                    .liquidGlassCapsule(interactive: true)
                    .overlay {
                        GeometryReader { geo in
                            let fillWidth = geo.size.width * clampedProgress
                            ZStack(alignment: .leading) {
                                // White progress fill layer from leading edge
                                Rectangle()
                                    .fill(
                                        LinearGradient(
                                            colors: [Color.white, Color.white.opacity(0.92)],
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(width: fillWidth, height: geo.size.height)

                                // Inverted black typography masked strictly to the filled width
                                buttonLabel(foreground: .black)
                                    .frame(width: geo.size.width, height: geo.size.height)
                                    .mask(alignment: .leading) {
                                        Rectangle()
                                            .frame(width: fillWidth, height: geo.size.height)
                                    }
                            }
                            .clipShape(Capsule())
                        }
                        .allowsHitTesting(false)
                    }
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.white.opacity(isHovered ? 0.55 : 0.34), .white.opacity(0.14)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.9
                            )
                    )
                    .shadow(color: .black.opacity(isHovered ? 0.48 : 0.34), radius: isHovered ? 14 : 9, y: 4)
            } else {
                // Unwatched / Fresh Start: Luminous Solid White Capsule
                buttonLabel(foreground: .black)
                    .background(Color.white.opacity(isHovered ? 1.0 : 0.95), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white, lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(isHovered ? 0.48 : 0.34), radius: isHovered ? 14 : 9, y: 4)
            }
        }
        .buttonStyle(.plain)
        .scaleEffect((isHovered && !reduceMotion) ? 1.025 : 1.0)
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.8), value: isHovered)
        .onHover { isHovered = $0 }
    }

    private func buttonLabel(foreground: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .bold))
            Text(title)
                .font(.system(size: 14.5, weight: .bold))
                .lineLimit(1)
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 24)
        .padding(.vertical, 11)
    }
}

// MARK: - Top Centered Floating Liquid Glass Navigation Bar (首页 · 搜索 · 个人收藏 · 设置)

enum TopNavTab: String, CaseIterable, Identifiable {
    case home = "首页"
    case search = "搜索"
    case favorites = "个人收藏"
    case settings = "设置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .home: return "house.fill"
        case .search: return "magnifyingglass"
        case .favorites: return "heart.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

struct TopLiquidGlassNavBar: View {
    let selectedTab: TopNavTab
    let onSelectTab: (TopNavTab) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var pillNamespace
    @ViewState private var hoveredTab: TopNavTab? = nil

    var body: some View {
        LiquidGlassCluster(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(TopNavTab.allCases) { tab in
                    let isSelected = (selectedTab == tab)
                    let isHovered = (hoveredTab == tab)

                    Button {
                        onSelectTab(tab)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(tab.rawValue)
                                .font(.system(size: 13.5, weight: isSelected ? .bold : .semibold))
                        }
                        .foregroundStyle(
                            isSelected
                                ? Color.black
                                : Color.white.opacity(isHovered ? 1.0 : 0.82)
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background {
                            if isSelected {
                                if reduceMotion {
                                    Capsule()
                                        .fill(Color.white.opacity(0.95))
                                        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
                                } else {
                                    Capsule()
                                        .fill(Color.white.opacity(0.95))
                                        .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
                                        .matchedGeometryEffect(id: "activeTopNavPill", in: pillNamespace)
                                }
                            } else if isHovered {
                                Capsule()
                                    .fill(Color.white.opacity(0.10))
                            }
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        if hovering {
                            hoveredTab = tab
                        } else if hoveredTab == tab {
                            hoveredTab = nil
                        }
                    }
                }
            }
            .padding(5)
            .liquidGlassCapsule(interactive: false)
            .shadow(color: .black.opacity(0.38), radius: 16, y: 6)
        }
    }
}

// MARK: - Window Drag Handle Strip (Allows Moving Frameless Window from Empty Top Area)

struct WindowTopDragStrip: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DraggableHeaderNSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DraggableHeaderNSView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.zoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

// MARK: - Native AppKit NSMenu PopUp Trigger (Zero NSPopUpButtonCell Bitmap Blur & Zero Submenu Flicker!)

@MainActor
final class AppKitMenuBuilder {
    let menu = NSMenu()
    private let dispatcher: AppKitMenuActionDispatcher

    init(dispatcher: AppKitMenuActionDispatcher) {
        self.dispatcher = dispatcher
        self.menu.autoenablesItems = false
    }

    func addHeader(_ title: String) {
        if #available(macOS 14.0, *) {
            menu.addItem(.sectionHeader(title: title))
        } else {
            addDisabledItem(title)
        }
    }

    func addDisabledItem(_ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    func addSeparator() {
        menu.addItem(.separator())
    }

    func addItem(
        title: String,
        checked: Bool = false,
        symbolName: String? = nil,
        action: @escaping () -> Void
    ) {
        let item = dispatcher.makeItem(title: title, action: action)
        item.state = checked ? .on : .off
        if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            item.image = img
        }
        menu.addItem(item)
    }

    func addSubmenu(
        title: String,
        symbolName: String? = nil,
        populate: (AppKitMenuBuilder) -> Void
    ) {
        let parentItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let symbolName, let img = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil) {
            parentItem.image = img
        }
        let childBuilder = AppKitMenuBuilder(dispatcher: dispatcher)
        populate(childBuilder)
        parentItem.submenu = childBuilder.menu
        menu.addItem(parentItem)
    }
}

@MainActor
final class AppKitMenuActionDispatcher: NSObject {
    private var actions: [Int: () -> Void] = [:]
    private var nextTag: Int = 1

    func makeItem(title: String, action: @escaping () -> Void) -> NSMenuItem {
        let tag = nextTag
        nextTag += 1
        actions[tag] = action
        let item = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
        item.target = self
        item.tag = tag
        item.isEnabled = true
        return item
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        actions[sender.tag]?()
    }
}

enum PopUpMenuDirection {
    case above
    case below
}

struct NativeAppKitMenuHitTarget: NSViewRepresentable {
    var tooltip: String = ""
    var direction: PopUpMenuDirection = .above
    var isEnabled: Bool = true
    var onHoverChanged: ((Bool) -> Void)? = nil
    let buildMenu: (AppKitMenuBuilder) -> Void

    func makeNSView(context: Context) -> MenuHitNSView {
        let v = MenuHitNSView()
        v.toolTip = tooltip.isEmpty ? nil : tooltip
        v.direction = direction
        v.isEnabled = isEnabled
        v.onHoverChanged = onHoverChanged
        v.buildMenu = buildMenu
        return v
    }

    func updateNSView(_ nsView: MenuHitNSView, context: Context) {
        let wasEnabled = nsView.isEnabled
        nsView.toolTip = tooltip.isEmpty ? nil : tooltip
        nsView.direction = direction
        nsView.isEnabled = isEnabled
        nsView.onHoverChanged = onHoverChanged
        nsView.buildMenu = buildMenu
        if wasEnabled && !isEnabled {
            nsView.resetHoverState()
        }
    }

    final class MenuHitNSView: NSView {
        var direction: PopUpMenuDirection = .above
        var isEnabled: Bool = true
        var onHoverChanged: ((Bool) -> Void)?
        var buildMenu: ((AppKitMenuBuilder) -> Void)?
        private var retainedDispatcher: AppKitMenuActionDispatcher?
        private var hoverTrackingArea: NSTrackingArea?
        nonisolated(unsafe) private var windowResignObserver: NSObjectProtocol?
        private var isPointerInside = false

        deinit {
            if let obs = windowResignObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func resetHoverState() {
            if isPointerInside {
                isPointerInside = false
                onHoverChanged?(false)
            }
            NSCursor.arrow.set()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let obs = windowResignObserver {
                NotificationCenter.default.removeObserver(obs)
                windowResignObserver = nil
            }
            if let win = window {
                windowResignObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: win,
                    queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.resetHoverState()
                    }
                }
            }
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = hoverTrackingArea {
                removeTrackingArea(existing)
            }
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            hoverTrackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            guard isEnabled else { return }
            isPointerInside = true
            NSCursor.pointingHand.set()
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            guard isPointerInside else { return }
            isPointerInside = false
            NSCursor.arrow.set()
            onHoverChanged?(false)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil {
                resetHoverState()
            }
            super.viewWillMove(toWindow: newWindow)
        }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let buildMenu else { return }
            let dispatcher = AppKitMenuActionDispatcher()
            self.retainedDispatcher = dispatcher
            let builder = AppKitMenuBuilder(dispatcher: dispatcher)
            buildMenu(builder)
            builder.menu.appearance = NSAppearance(named: .darkAqua)

            let menuSize = builder.menu.size
            let anchor: NSPoint = {
                switch direction {
                case .above:
                    let xOffset = round((bounds.width - menuSize.width) * 0.5)
                    let yOffset = isFlipped ? -(menuSize.height + 10) : (bounds.height + menuSize.height + 10)
                    return NSPoint(x: xOffset, y: yOffset)
                case .below:
                    let yOffset = isFlipped ? (bounds.height + 6) : -6
                    return NSPoint(x: 0, y: yOffset)
                }
            }()
            builder.menu.popUp(positioning: nil, at: anchor, in: self)
            self.retainedDispatcher = nil
            if let win = self.window {
                let loc = convert(win.mouseLocationOutsideOfEventStream, from: nil)
                if !isEnabled || !bounds.contains(loc) {
                    resetHoverState()
                }
            } else {
                resetHoverState()
            }
        }
    }
}

struct InteractiveGlassHoverModifier: ViewModifier {
    var scaleOnHover: CGFloat = 1.025
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isHovered: Bool = false

    func body(content: Content) -> some View {
        content
            .brightness(isHovered ? 0.08 : 0.0)
            .scaleEffect((isHovered && !reduceMotion) ? scaleOnHover : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.82), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

extension View {
    func interactiveGlassHover(scale: CGFloat = 1.025) -> some View {
        modifier(InteractiveGlassHoverModifier(scaleOnHover: scale))
    }

    func appKitPopUpMenu(
        tooltip: String = "",
        direction: PopUpMenuDirection = .below,
        isEnabled: Bool = true,
        onHoverChanged: ((Bool) -> Void)? = nil,
        buildMenu: @escaping (AppKitMenuBuilder) -> Void
    ) -> some View {
        self.overlay {
            NativeAppKitMenuHitTarget(
                tooltip: tooltip,
                direction: direction,
                isEnabled: isEnabled,
                onHoverChanged: onHoverChanged,
                buildMenu: buildMenu
            )
        }
    }
}
