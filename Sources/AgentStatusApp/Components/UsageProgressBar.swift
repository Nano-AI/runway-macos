import AgentStatusCore
import SwiftUI

struct UsageProgressBar: View {
    let usedPercent: Double
    let displayMode: PercentageDisplayMode
    let isLimitReached: Bool
    let height: CGFloat
    let dimmed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        usedPercent: Double,
        displayMode: PercentageDisplayMode,
        isLimitReached: Bool = false,
        height: CGFloat = 5,
        dimmed: Bool = false
    ) {
        self.usedPercent = usedPercent
        self.displayMode = displayMode
        self.isLimitReached = isLimitReached
        self.height = height
        self.dimmed = dimmed
    }

    private var displayedFraction: CGFloat {
        let displayed = UsageFormatters.displayPercent(usedPercent: usedPercent, mode: displayMode)
        return CGFloat(max(0.0, min(100.0, displayed)) / 100.0)
    }

    private var fillColor: Color {
        DesignTokens.meterColor(
            usedPercent: usedPercent,
            isLimitReached: isLimitReached,
            colorScheme: colorScheme
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            let rawFill = totalWidth * displayedFraction
            let fillWidth: CGFloat = displayedFraction > 0.001
                ? min(totalWidth, max(height, rawFill))
                : 0

            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(DesignTokens.meterTrackFill(colorScheme: colorScheme, contrast: contrast))

                if fillWidth > 0 {
                    Capsule(style: .continuous)
                        .fill(fillColor.opacity(dimmed ? 0.58 : 1.0))
                        .frame(width: fillWidth)
                        .animation(
                            DesignTokens.animation(DesignTokens.meterSpring, reduceMotion: reduceMotion),
                            value: displayedFraction
                        )
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

struct SkeletonBar: View {
    let widthRatio: CGFloat
    let height: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshotRendering) private var isSnapshotRendering
    @State private var pulse = false

    init(widthRatio: CGFloat = 1.0, height: CGFloat = 6) {
        self.widthRatio = widthRatio
        self.height = height
    }

    var body: some View {
        GeometryReader { proxy in
            Capsule(style: .continuous)
                .fill(baseColor.opacity(pulse ? 0.14 : 0.07))
                .frame(width: max(12, proxy.size.width * widthRatio), height: height)
        }
        .frame(height: height)
        .onAppear {
            guard !reduceMotion, !isSnapshotRendering else { return }
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .accessibilityHidden(true)
    }

    private var baseColor: Color {
        colorScheme == .dark ? .white : .black
    }
}
