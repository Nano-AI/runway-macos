import AgentStatusCore
import SwiftUI

struct UsageProgressBar: View {
    let usedPercent: Double
    let displayMode: PercentageDisplayMode
    let isLimitReached: Bool
    let height: CGFloat
    let dimmed: Bool
    let paceMarkerFraction: Double?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        usedPercent: Double,
        displayMode: PercentageDisplayMode,
        isLimitReached: Bool = false,
        height: CGFloat = 5,
        dimmed: Bool = false,
        paceMarkerFraction: Double? = nil
    ) {
        self.usedPercent = usedPercent
        self.displayMode = displayMode
        self.isLimitReached = isLimitReached
        self.height = height
        self.dimmed = dimmed
        self.paceMarkerFraction = paceMarkerFraction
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

    private var resolvedPaceMarkerFraction: CGFloat? {
        guard let raw = paceMarkerFraction else { return nil }
        let clamped = max(0.0, min(1.0, raw))
        switch displayMode {
        case .used:
            return CGFloat(clamped)
        case .remaining:
            return CGFloat(1.0 - clamped)
        }
    }

    var body: some View {
        let markerOverhang: CGFloat = paceMarkerFraction != nil ? 2.5 : 0
        let containerHeight = height + markerOverhang

        GeometryReader { proxy in
            let totalWidth = max(0, proxy.size.width)
            // True width, clipped to the track: 1% is a sliver, not a circle that reads as a slider thumb.
            let fillWidth: CGFloat = displayedFraction > 0.001 ? min(totalWidth, totalWidth * displayedFraction) : 0

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(DesignTokens.meterTrackFill(colorScheme: colorScheme, contrast: contrast))

                    if fillWidth > 0 {
                        Capsule(style: .continuous)
                            .fill(fillColor.opacity(dimmed ? 0.58 : 1.0))
                            .frame(width: max(height, fillWidth))
                            .offset(x: min(0, fillWidth - height))
                            .animation(
                                DesignTokens.animation(DesignTokens.meterSpring, reduceMotion: reduceMotion),
                                value: displayedFraction
                            )
                    }
                }
                .frame(height: height)
                .clipShape(Capsule(style: .continuous))

                if let markerRatio = resolvedPaceMarkerFraction, totalWidth > 6 {
                    let markerX = min(totalWidth - 1.5, max(1.5, totalWidth * markerRatio))
                    let tickHeight = height + 2.5
                    ZStack {
                        Capsule(style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.65) : Color.white.opacity(0.88))
                            .frame(width: 3.0, height: tickHeight + 1.0)
                        Capsule(style: .continuous)
                            .fill(colorScheme == .dark ? Color.white.opacity(0.92) : Color.black.opacity(0.78))
                            .frame(width: 1.5, height: tickHeight)
                    }
                    .position(x: markerX, y: containerHeight / 2.0)
                }
            }
            .frame(height: containerHeight, alignment: .center)
        }
        .frame(height: containerHeight)
        .accessibilityHidden(true)
    }
}

struct SkeletonBar: View {
    let widthRatio: CGFloat
    let height: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isSnapshotRendering) private var isSnapshotRendering

    init(widthRatio: CGFloat = 1.0, height: CGFloat = 6) {
        self.widthRatio = widthRatio
        self.height = height
    }

    // Pulse is computed per frame instead of `withAnimation(.repeatForever)` on appear:
    // that transaction also captured the popover's first layout pass and replayed it
    // forever, making the whole MenuBarExtra panel wobble while cards were loading.
    var body: some View {
        TimelineView(.animation(paused: reduceMotion || isSnapshotRendering)) { context in
            let phase = (sin(context.date.timeIntervalSinceReferenceDate * .pi / 1.05) + 1) / 2
            GeometryReader { proxy in
                Capsule(style: .continuous)
                    .fill(baseColor.opacity(0.07 + 0.07 * phase))
                    .frame(width: max(12, proxy.size.width * widthRatio), height: height)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }

    private var baseColor: Color {
        colorScheme == .dark ? .white : .black
    }
}
