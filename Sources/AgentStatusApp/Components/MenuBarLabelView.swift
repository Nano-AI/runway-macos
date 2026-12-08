import AgentStatusCore
import AppKit
import SwiftUI

struct MenuBarLabelView: View {
    let snapshots: [ProviderUsageSnapshot]
    let displayMode: MenuBarDisplayMode
    let percentageMode: PercentageDisplayMode
    let overallHealth: OverallHealth

    var body: some View {
        Group {
            switch displayMode {
            case .iconAndBars:
                Image(nsImage: MenuBarGaugeRenderer.renderThreeBarGauge(
                    snapshots: snapshots,
                    mode: percentageMode
                ))
                .renderingMode(.template)

            case .compactPercentages:
                HStack(spacing: 4) {
                    Image(nsImage: MenuBarGaugeRenderer.renderMinimalGlyph())
                        .renderingMode(.template)
                    Text(UsageFormatters.compactMenuBarText(
                        snapshots: snapshots,
                        mode: percentageMode
                    ))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                }

            case .iconOnly:
                Image(nsImage: MenuBarGaugeRenderer.renderMinimalGlyph())
                    .renderingMode(.template)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            UsageFormatters.accessibilityMenuBarSummary(
                snapshots: snapshots,
                mode: percentageMode
            )
        )
    }
}

/// Renders crisp `@2x` macOS template `NSImage` glyphs for the status bar so macOS
/// automatically handles light/dark menu bars, wallpaper tinting, and inactive displays.
enum MenuBarGaugeRenderer {
    static func renderThreeBarGauge(
        snapshots: [ProviderUsageSnapshot],
        mode: PercentageDisplayMode
    ) -> NSImage {
        let size = NSSize(width: 18, height: 15)
        let barCount = max(1, min(3, snapshots.isEmpty ? 3 : snapshots.count))
        let levels: [Double?] = snapshots.isEmpty
            ? [nil, nil, nil]
            : snapshots.prefix(3).map { snapshot in
                guard let used = snapshot.headlineUsedPercent else { return nil }
                return UsageFormatters.displayPercent(usedPercent: used, mode: mode) / 100.0
            }

        let image = NSImage(size: size, flipped: false) { rect in
            let barWidth: CGFloat = 3.5
            let spacing: CGFloat = 2.25
            let barHeight: CGFloat = 12.0
            let totalWidth = CGFloat(barCount) * barWidth + CGFloat(max(0, barCount - 1)) * spacing
            let startX = (rect.width - totalWidth) / 2.0
            let startY = (rect.height - barHeight) / 2.0
            let cornerRadius: CGFloat = 1.5

            for index in 0..<barCount {
                let x = startX + CGFloat(index) * (barWidth + spacing)
                let trackRect = NSRect(x: x, y: startY, width: barWidth, height: barHeight)
                let trackPath = NSBezierPath(
                    roundedRect: trackRect,
                    xRadius: cornerRadius,
                    yRadius: cornerRadius
                )
                NSColor.black.withAlphaComponent(0.26).setFill()
                trackPath.fill()

                if index < levels.count, let fraction = levels[index] {
                    let clamped = max(0.0, min(1.0, fraction))
                    if clamped > 0.005 {
                        let fillHeight = max(2.5, barHeight * CGFloat(clamped))
                        let fillRect = NSRect(x: x, y: startY, width: barWidth, height: fillHeight)
                        let fillPath = NSBezierPath(
                            roundedRect: fillRect,
                            xRadius: cornerRadius,
                            yRadius: cornerRadius
                        )
                        NSColor.black.setFill()
                        fillPath.fill()
                    }
                } else {
                    // Subtle base dot indicating an unauthenticated or unavailable provider slot.
                    let dotRect = NSRect(x: x + 0.75, y: startY + 0.75, width: 2.0, height: 2.0)
                    let dotPath = NSBezierPath(ovalIn: dotRect)
                    NSColor.black.withAlphaComponent(0.55).setFill()
                    dotPath.fill()
                }
            }
            return true
        }

        image.isTemplate = true
        return image
    }

    static func renderMinimalGlyph() -> NSImage {
        let size = NSSize(width: 15, height: 15)
        let image = NSImage(size: size, flipped: false) { rect in
            let frameRect = rect.insetBy(dx: 1.0, dy: 1.5)
            let borderPath = NSBezierPath(roundedRect: frameRect, xRadius: 3.0, yRadius: 3.0)
            borderPath.lineWidth = 1.25
            NSColor.black.setStroke()
            borderPath.stroke()

            let heights: [CGFloat] = [5.0, 7.5, 4.0]
            let barWidth: CGFloat = 2.0
            let spacing: CGFloat = 1.5
            let totalWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * spacing
            let startX = (rect.width - totalWidth) / 2.0
            let baseY = frameRect.minY + 2.25

            NSColor.black.setFill()
            for (index, height) in heights.enumerated() {
                let x = startX + CGFloat(index) * (barWidth + spacing)
                let barRect = NSRect(x: x, y: baseY, width: barWidth, height: height)
                NSBezierPath(roundedRect: barRect, xRadius: 0.9, yRadius: 0.9).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
