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
                Image(nsImage: MenuBarGaugeRenderer.renderCompactLogoStrip(
                    snapshots: snapshots,
                    mode: percentageMode
                ))
                .renderingMode(.original)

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

/// Renders crisp `@2x` macOS status-bar `NSImage` assets:
/// - Template gauges (`iconAndBars`, `iconOnly`) for automatic system tinting.
/// - Full-color official 3-logo + adaptive `NSColor.labelColor` monospaced percentage strip
///   (`compactPercentages`) so SwiftUI `MenuBarExtra` renders all 3 logos cleanly in a single image.
enum MenuBarGaugeRenderer {
    /// Renders `[Logo] 92%  [Logo] 78%  [Logo] 34%` into a single full-color `NSImage`
    /// (`isTemplate = false`) whose text uses `NSColor.labelColor` so it adapts cleanly
    /// to both Light and Dark macOS menu bars.
    @MainActor
    static func renderCompactLogoStrip(
        snapshots: [ProviderUsageSnapshot],
        mode: PercentageDisplayMode
    ) -> NSImage {
        let items: [(logo: NSImage?, fallbackGlyph: String, text: String, used: Double?)] = snapshots.map { snapshot in
            let text: String
            if let used = snapshot.headlineUsedPercent {
                let pct = Int(UsageFormatters.displayPercent(usedPercent: used, mode: mode).rounded())
                text = "\(pct)%"
            } else {
                text = "–"
            }
            return (
                logo: ProviderLogoLoader.image(for: snapshot.provider),
                fallbackGlyph: snapshot.provider.compactGlyph,
                text: text,
                used: snapshot.headlineUsedPercent
            )
        }

        guard !items.isEmpty else {
            return renderMinimalGlyph()
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        let iconSize: CGFloat = 14.0
        let iconToTextGap: CGFloat = 3.0
        let groupGap: CGFloat = 7.0
        let horizontalPad: CGFloat = 1.0
        let height: CGFloat = 18.0

        let measureAttrs: [NSAttributedString.Key: Any] = [.font: font]
        let textSizes: [NSSize] = items.map { item in
            let label = item.logo == nil ? "\(item.fallbackGlyph) \(item.text)" : item.text
            return (label as NSString).size(withAttributes: measureAttrs)
        }

        var totalWidth: CGFloat = horizontalPad * 2
        for (index, item) in items.enumerated() {
            if item.logo != nil {
                totalWidth += iconSize + iconToTextGap
            }
            totalWidth += ceil(textSizes[index].width)
            if index < items.count - 1 {
                totalWidth += groupGap
            }
        }

        let canvasSize = NSSize(width: max(18, ceil(totalWidth)), height: height)
        let image = NSImage(size: canvasSize, flipped: false) { rect in
            // Resolve text color dynamically against the active menu bar NSAppearance.
            let textColor = NSColor.labelColor
            let drawAttrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: textColor
            ]

            var cursorX = horizontalPad
            for (index, item) in items.enumerated() {
                if let logo = item.logo {
                    let iconY = floor((rect.height - iconSize) / 2.0)
                    let iconRect = NSRect(x: cursorX, y: iconY, width: iconSize, height: iconSize)
                    NSGraphicsContext.current?.imageInterpolation = .high
                    logo.draw(
                        in: iconRect,
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 1.0
                    )
                    cursorX += iconSize + iconToTextGap
                }

                let label = item.logo == nil ? "\(item.fallbackGlyph) \(item.text)" : item.text
                let textSize = textSizes[index]
                let textY = floor((rect.height - textSize.height) / 2.0)
                // Same 75/90% thresholds as the in-app meters, so a near-limit tool stands out at a glance.
                var itemAttrs = drawAttrs
                if let used = item.used, used >= 75 {
                    itemAttrs[.foregroundColor] = used >= 90 ? NSColor.systemRed : NSColor.systemOrange
                }
                (label as NSString).draw(at: NSPoint(x: cursorX, y: textY), withAttributes: itemAttrs)
                cursorX += ceil(textSize.width)

                if index < items.count - 1 {
                    cursorX += groupGap
                }
            }
            return true
        }

        image.isTemplate = false
        return image
    }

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
