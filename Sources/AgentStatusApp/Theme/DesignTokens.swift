import AgentStatusCore
import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Set to `true` during offscreen snapshot rendering so translucent system materials
    /// fall back to crisp opaque macOS window surfaces.
    @Entry var isSnapshotRendering: Bool = false
    /// True while rendering cards for the clipboard: hides interactive affordances (chevrons).
    @Entry var isExportingImage: Bool = false
}

enum DesignTokens {
    // MARK: - Geometry & Spacing (4pt / 8pt Grid)
    static let popoverWidth: CGFloat = 424
    static let outerPadding: CGFloat = 12
    static let cardPadding: CGFloat = 10
    static let cardSpacing: CGFloat = 7
    static let cardCornerRadius: CGFloat = 10
    static let innerCornerRadius: CGFloat = 6
    static let iconButtonSize: CGFloat = 24
    static let providerBadgeSize: CGFloat = 23

    // MARK: - Fluid Motion (Critically Damped Springs)
    static let layoutSpring: Animation = .spring(duration: 0.25, bounce: 0.0)
    static let meterSpring: Animation = .spring(duration: 0.30, bounce: 0.0)
    static let numericSpring: Animation = .snappy(duration: 0.20, extraBounce: 0.0)
    static let hoverEase: Animation = .easeOut(duration: 0.14)

    static func animation(_ base: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : base
    }

    // MARK: - Cohesive Monochrome / Graphite Meters & Semantic Thresholds
    static func neutralMeterFill(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.85, green: 0.87, blue: 0.91)
            : Color(red: 0.22, green: 0.24, blue: 0.29)
    }

    static func meterColor(
        usedPercent: Double,
        isLimitReached: Bool = false,
        colorScheme: ColorScheme
    ) -> Color {
        if isLimitReached || usedPercent >= 90.0 {
            return colorScheme == .dark
                ? Color(red: 0.98, green: 0.37, blue: 0.35)
                : Color(red: 0.80, green: 0.17, blue: 0.16)
        }
        if usedPercent >= 75.0 {
            return colorScheme == .dark
                ? Color(red: 0.96, green: 0.66, blue: 0.20)
                : Color(red: 0.78, green: 0.46, blue: 0.05)
        }
        return neutralMeterFill(colorScheme: colorScheme)
    }

    static func headlinePercentColor(
        usedPercent: Double,
        isLimitReached: Bool = false,
        colorScheme: ColorScheme
    ) -> Color {
        if isLimitReached || usedPercent >= 90.0 {
            return colorScheme == .dark
                ? Color(red: 1.0, green: 0.43, blue: 0.41)
                : Color(red: 0.76, green: 0.14, blue: 0.14)
        }
        if usedPercent >= 75.0 {
            return colorScheme == .dark
                ? Color(red: 0.98, green: 0.70, blue: 0.25)
                : Color(red: 0.72, green: 0.41, blue: 0.03)
        }
        return .primary
    }

    static func activeGreen(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.26, green: 0.82, blue: 0.49)
            : Color(red: 0.11, green: 0.59, blue: 0.31)
    }

    /// Signature Claude Code `/stats` warm terracotta-coral accent.
    static func claudeCoralAccent(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.871, green: 0.451, blue: 0.337) // #DE7356
            : Color(red: 0.761, green: 0.337, blue: 0.227) // #C2563A
    }

    /// 4-level terracotta-coral intensity ramp matching Claude Code `/stats` heatmap bars.
    static func claudeHeatmapColor(level: Int, colorScheme: ColorScheme) -> Color {
        switch (max(1, min(4, level)), colorScheme) {
        case (1, .dark):
            Color(red: 0.310, green: 0.192, blue: 0.157) // #4F3128
        case (1, _):
            Color(red: 0.945, green: 0.816, blue: 0.773) // #F1D0C5
        case (2, .dark):
            Color(red: 0.506, green: 0.290, blue: 0.227) // #814A3A
        case (2, _):
            Color(red: 0.902, green: 0.651, blue: 0.573) // #E6A692
        case (3, .dark):
            Color(red: 0.698, green: 0.376, blue: 0.286) // #B26049
        case (3, _):
            Color(red: 0.855, green: 0.486, blue: 0.380) // #DA7C61
        case (_, .dark):
            Color(red: 0.871, green: 0.451, blue: 0.337) // #DE7356
        default:
            Color(red: 0.761, green: 0.337, blue: 0.227) // #C2563A
        }
    }

    /// Matte obsidian card surface for the signature `/stats` panel.
    static func claudeStatsCardFill(colorScheme: ColorScheme, reduceTransparency: Bool) -> Color {
        if colorScheme == .dark {
            return Color(red: 0.102, green: 0.102, blue: 0.102) // #1A1A1A
        }
        return reduceTransparency
            ? Color.white
            : Color.white.opacity(0.92)
    }

    static func emptyDotColor(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.28)
            : Color.black.opacity(0.20)
    }

    static func sourceColor(for source: DataSourceKind, isStale: Bool, colorScheme: ColorScheme = .light) -> Color {
        if isStale {
            return .orange
        }
        return switch source {
        case .liveAPI, .liveCLI: activeGreen(colorScheme: colorScheme)
        case .localLogs: .secondary
        case .cached: .orange
        case .none: .secondary
        }
    }

    // MARK: - Adaptive Neutral Chrome
    static func cardFill(
        colorScheme: ColorScheme,
        reduceTransparency: Bool,
        isHovered: Bool = false
    ) -> Color {
        if colorScheme == .dark {
            if reduceTransparency {
                return isHovered
                    ? Color(red: 0.18, green: 0.19, blue: 0.21)
                    : Color(red: 0.155, green: 0.16, blue: 0.18)
            }
            return Color.white.opacity(isHovered ? 0.075 : 0.048)
        } else {
            if reduceTransparency {
                return isHovered
                    ? Color(red: 0.99, green: 0.99, blue: 1.0)
                    : Color.white
            }
            return Color.white.opacity(isHovered ? 0.92 : 0.80)
        }
    }

    static func insetTileFill(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.04)
            : Color.black.opacity(0.032)
    }

    static func cardBorderColor(
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast,
        isHovered: Bool = false
    ) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(isHovered ? 0.42 : 0.30)
        }
        switch colorScheme {
        case .dark:
            return Color.white.opacity(isHovered ? 0.14 : 0.085)
        default:
            return Color.black.opacity(isHovered ? 0.12 : 0.075)
        }
    }

    static func cardBorderWidth(contrast: ColorSchemeContrast) -> CGFloat {
        contrast == .increased ? 1.0 : 0.5
    }

    static func meterTrackFill(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(0.20)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.08)
    }

    static func hairlineColor(colorScheme: ColorScheme, contrast: ColorSchemeContrast) -> Color {
        if contrast == .increased {
            return Color.primary.opacity(0.28)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.075)
    }

    static func popoverOpaqueBackground(colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.115, green: 0.12, blue: 0.135)
            : Color(red: 0.945, green: 0.95, blue: 0.96)
    }
}

// MARK: - Surface Modifiers

struct PopoverBackgroundModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.isSnapshotRendering) private var isSnapshotRendering

    func body(content: Content) -> some View {
        content
            .background {
                if reduceTransparency || isSnapshotRendering {
                    DesignTokens.popoverOpaqueBackground(colorScheme: colorScheme)
                } else {
                    Rectangle().fill(.regularMaterial)
                }
            }
    }
}

extension View {
    func popoverChromeBackground() -> some View {
        modifier(PopoverBackgroundModifier())
    }
}

// MARK: - Native macOS Button Styles

struct CompactIconButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    let isActive: Bool

    init(isActive: Bool = false) {
        self.isActive = isActive
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: DesignTokens.iconButtonSize, height: DesignTokens.iconButtonSize)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.innerCornerRadius, style: .continuous)
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.94 : 1.0)
            .animation(DesignTokens.animation(DesignTokens.hoverEase, reduceMotion: reduceMotion), value: configuration.isPressed)
            .animation(DesignTokens.animation(DesignTokens.hoverEase, reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
            .contentShape(.rect(cornerRadius: DesignTokens.innerCornerRadius))
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPressed {
            return colorScheme == .dark ? Color.white.opacity(0.15) : Color.black.opacity(0.11)
        }
        if isActive {
            return colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
        }
        if isHovered {
            return colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)
        }
        return .clear
    }
}

struct SubtleActionButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    let prominent: Bool

    init(prominent: Bool = false) {
        self.prominent = prominent
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background {
                RoundedRectangle(cornerRadius: DesignTokens.innerCornerRadius, style: .continuous)
                    .fill(fillColor(isPressed: configuration.isPressed))
            }
            .overlay {
                RoundedRectangle(cornerRadius: DesignTokens.innerCornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: contrast == .increased ? 1.0 : 0.5)
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .animation(DesignTokens.animation(DesignTokens.hoverEase, reduceMotion: reduceMotion), value: configuration.isPressed)
            .animation(DesignTokens.animation(DesignTokens.hoverEase, reduceMotion: reduceMotion), value: isHovered)
            .onHover { hovering in
                isHovered = hovering
            }
            .contentShape(.rect(cornerRadius: DesignTokens.innerCornerRadius))
    }

    private func fillColor(isPressed: Bool) -> Color {
        if prominent {
            let base: Double = isPressed ? 0.20 : (isHovered ? 0.14 : 0.10)
            return Color.primary.opacity(base)
        }
        if isPressed {
            return colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
        }
        if isHovered {
            return colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065)
        }
        return colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.035)
    }

    private var borderColor: Color {
        if contrast == .increased {
            return Color.primary.opacity(0.35)
        }
        return colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }
}

struct CardHeaderButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.86 : 1.0)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.992 : 1.0)
            .animation(DesignTokens.animation(DesignTokens.hoverEase, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}
