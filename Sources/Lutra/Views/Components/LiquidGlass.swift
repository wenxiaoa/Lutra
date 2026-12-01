import SwiftUI
import AppKit

// MARK: - Native macOS Liquid Glass Design System (macOS 26+ Hardware Glass + Fallback)

struct LiquidGlassCluster<Content: View>: View {
    var spacing: CGFloat = 10
    @ViewBuilder var content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

extension View {
    @ViewBuilder
    func liquidGlassCapsule(
        interactive: Bool = false,
        tint: Color? = nil,
        clear: Bool = false
    ) -> some View {
        if #available(macOS 26.0, *) {
            let base = clear ? Glass.clear : Glass.regular
            let tinted = tint != nil ? base.tint(tint) : base
            let configured = interactive ? tinted.interactive(true) : tinted
            self.glassEffect(configured, in: Capsule())
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.32), .white.opacity(0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.8
                        )
                )
        }
    }

    @ViewBuilder
    func liquidGlassRounded(
        cornerRadius: CGFloat = 16,
        interactive: Bool = false,
        tint: Color? = nil,
        clear: Bool = false
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *) {
            let base = clear ? Glass.clear : Glass.regular
            let tinted = tint != nil ? base.tint(tint) : base
            let configured = interactive ? tinted.interactive(true) : tinted
            self.glassEffect(configured, in: shape)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.28), .white.opacity(0.08)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
        }
    }

    @ViewBuilder
    func liquidGlassCircle(
        interactive: Bool = true,
        tint: Color? = nil,
        clear: Bool = false
    ) -> some View {
        if #available(macOS 26.0, *) {
            let base = clear ? Glass.clear : Glass.regular
            let tinted = tint != nil ? base.tint(tint) : base
            let configured = interactive ? tinted.interactive(true) : tinted
            self.glassEffect(configured, in: Circle())
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
                )
        }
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
        .scaleEffect(isHovered ? 1.025 : 1.0)
        .animation(.spring(response: 0.24, dampingFraction: 0.8), value: isHovered)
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
                                Capsule()
                                    .fill(Color.white.opacity(0.95))
                                    .shadow(color: .black.opacity(0.24), radius: 6, y: 2)
                                    .matchedGeometryEffect(id: "activeTopNavPill", in: pillNamespace)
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
