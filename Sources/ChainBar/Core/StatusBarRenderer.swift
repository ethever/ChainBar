import AppKit
import Foundation

/// Single source of truth for rendering ChainBar's macOS menu bar item (both the live `NSStatusBarButton`
/// and the Settings sticky preview bar), ensuring pixel-identical typography, kerning, alignment, and state colors.
@MainActor
enum StatusBarRenderer {
    struct ResolvedIcon {
        let image: NSImage
        let isTinted: Bool
    }

    /// Adaptive high-contrast yellow/amber so status text stays legible on both dark and light macOS menu bars.
    static let latencyTintColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return .systemYellow
        }
        return NSColor(calibratedRed: 0.78, green: 0.50, blue: 0.0, alpha: 1.0)
    }

    /// The icon is purely cosmetic (controlled solely by the user's `iconMode` & `iconStyle`);
    /// alerts never pop up or swap icons.
    static func resolvedSymbolName(
        kind: TemplateKind,
        display: StatusBarDisplayOptions
    ) -> String? {
        guard display.iconMode == .always else { return nil }
        return display.iconStyle.sfSymbol(for: kind)
    }

    /// State is communicated strictly via the foreground color of the entire status bar widget
    /// (text + optional cosmetic icon): default adaptive color when healthy, red/yellow/purple on alert.
    static func resolvedAlertTintColor(
        display: StatusBarDisplayOptions,
        freshness: FreshnessLevel,
        outOfRange: Bool
    ) -> NSColor? {
        guard let alert = display.resolvedAlert(freshness: freshness, outOfRange: outOfRange) else {
            return nil
        }
        switch alert {
        case .critical: return .systemRed
        case .latency: return latencyTintColor
        case .outOfRange: return .systemPurple
        }
    }

    static func resolveIcon(
        kind: TemplateKind,
        display: StatusBarDisplayOptions,
        alertTintColor: NSColor?,
        forDarkPreview: Bool = false
    ) -> ResolvedIcon? {
        guard let symbolName = resolvedSymbolName(kind: kind, display: display) else {
            return nil
        }

        let ptSize: CGFloat = display.compactFont ? 11.0 : 12.0
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: ptSize, weight: .medium)
        guard let baseImg = NSImage(systemSymbolName: symbolName, accessibilityDescription: "ChainBar")?
            .withSymbolConfiguration(symbolConfig) else {
            return nil
        }

        if let tintColor = alertTintColor {
            let tinted = baseImg.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [tintColor])) ?? baseImg
            tinted.isTemplate = false
            return ResolvedIcon(image: tinted, isTinted: true)
        } else if forDarkPreview {
            let whiteSym = baseImg.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.white])) ?? baseImg
            whiteSym.isTemplate = false
            return ResolvedIcon(image: whiteSym, isTinted: false)
        } else {
            baseImg.isTemplate = true
            return ResolvedIcon(image: baseImg, isTinted: false)
        }
    }

    static func singleLineAttributedTitle(
        text: String,
        hasLeadingIcon: Bool,
        display: StatusBarDisplayOptions,
        foregroundColor: NSColor? = nil
    ) -> NSAttributedString {
        let fontSize: CGFloat = display.compactFont ? 11.5 : 12.5
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        let kern: CGFloat = display.compactFont ? -0.2 : 0.0
        let titleString = (hasLeadingIcon && !text.isEmpty) ? " \(text)" : text
        var attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .kern: kern
        ]
        if let foregroundColor {
            attrs[.foregroundColor] = foregroundColor
        }
        return NSAttributedString(string: titleString, attributes: attrs)
    }

    static func renderStackedImage(
        topLine: String,
        bottomLine: String,
        layoutMode: StatusBarLayoutMode,
        display: StatusBarDisplayOptions,
        leadingIcon: NSImage?,
        alertTintColor: NSColor?,
        forDarkPreview: Bool = false
    ) -> NSImage {
        let topPt = CGFloat(display.resolvedTopFontSize())
        let botPt = CGFloat(display.resolvedBottomFontSize())

        let topWeight: NSFont.Weight
        let botWeight: NSFont.Weight
        let topAlpha: CGFloat
        let botAlpha: CGFloat

        switch layoutMode {
        case .stackedValueDetail:
            topWeight = topPt >= botPt ? .semibold : .medium
            botWeight = botPt > topPt ? .semibold : .regular
            topAlpha = (display.dimSecondaryLine && botPt > topPt + 0.4) ? 0.65 : 1.0
            botAlpha = (display.dimSecondaryLine && topPt >= botPt) ? 0.62 : 1.0
        case .stackedLabelValue:
            topWeight = topPt > botPt + 0.4 ? .semibold : .medium
            botWeight = .bold
            topAlpha = (display.dimSecondaryLine && botPt >= topPt) ? 0.68 : 1.0
            botAlpha = (display.dimSecondaryLine && topPt > botPt + 0.4) ? 0.62 : 1.0
        default: // .stackedEqual
            if topPt > botPt + 0.4 {
                topWeight = .semibold
                botWeight = .regular
                topAlpha = 1.0
                botAlpha = display.dimSecondaryLine ? 0.62 : 1.0
            } else if botPt > topPt + 0.4 {
                topWeight = .regular
                botWeight = .semibold
                topAlpha = display.dimSecondaryLine ? 0.68 : 1.0
                botAlpha = 1.0
            } else {
                topWeight = .medium
                botWeight = .medium
                topAlpha = 1.0
                botAlpha = 1.0
            }
        }

        let topFont = NSFont.monospacedDigitSystemFont(ofSize: topPt, weight: topWeight)
        let botFont = NSFont.monospacedDigitSystemFont(ofSize: botPt, weight: botWeight)

        let totalH: CGFloat = 22.0
        let topCap = max(4.5, topFont.capHeight)
        let botCap = max(4.5, botFont.capHeight)
        let gap = max(1.2, min(2.3, (totalH - topCap - botCap) * 0.26))
        let visualStackH = topCap + gap + botCap
        let botBaselineY = max(2.2, (totalH - visualStackH) / 2.0)
        let topBaselineY = botBaselineY + botCap + gap
        let botY = botBaselineY + botFont.descender
        let topY = topBaselineY + topFont.descender

        let kern: CGFloat = display.compactFont ? -0.25 : -0.1
        let topMeasure = NSAttributedString(string: topLine, attributes: [.font: topFont, .kern: kern]).size()
        let botMeasure = NSAttributedString(string: bottomLine, attributes: [.font: botFont, .kern: kern]).size()

        let textBlockW = ceil(max(topMeasure.width, botMeasure.width))
        let iconW: CGFloat = (leadingIcon != nil) ? 13.0 : 0.0
        let iconGap: CGFloat = (leadingIcon != nil) ? 3.5 : 0.0
        let padH: CGFloat = 1.0
        let totalW = max(12.0, padH + iconW + iconGap + textBlockW + padH)

        let alignment = display.stackedAlignment
        let hasAlertColor = (alertTintColor != nil)
        let drawIcon: NSImage? = {
            guard let leadingIcon else { return nil }
            if hasAlertColor || forDarkPreview { return leadingIcon }
            let blackSymbol = leadingIcon.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.black])) ?? leadingIcon
            blackSymbol.isTemplate = false
            return blackSymbol
        }()

        let img = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
            // Entire widget foreground (both rows of text + optional cosmetic icon) adopts the state color!
            let baseColor: NSColor
            if let alertTintColor {
                baseColor = alertTintColor
            } else if forDarkPreview {
                baseColor = .white
            } else {
                baseColor = .black
            }

            if let icon = drawIcon {
                let iconSz = icon.size
                let drawH = min(13.0, iconSz.height > 0 ? iconSz.height : 12.0)
                let drawW = iconSz.height > 0 ? (iconSz.width / iconSz.height) * drawH : 12.0
                let iconRect = NSRect(
                    x: padH + (iconW - drawW) / 2.0,
                    y: (totalH - drawH) / 2.0,
                    width: drawW,
                    height: drawH
                )
                icon.draw(in: iconRect)
            }

            let textOriginX = padH + iconW + iconGap
            func alignedX(for width: CGFloat) -> CGFloat {
                switch alignment {
                case .leading: return textOriginX
                case .center: return textOriginX + (textBlockW - width) / 2.0
                case .trailing: return textOriginX + (textBlockW - width)
                }
            }

            let topAttrs: [NSAttributedString.Key: Any] = [
                .font: topFont,
                .foregroundColor: baseColor.withAlphaComponent(topAlpha),
                .kern: kern
            ]
            let botAttrs: [NSAttributedString.Key: Any] = [
                .font: botFont,
                .foregroundColor: baseColor.withAlphaComponent(botAlpha),
                .kern: kern
            ]

            NSAttributedString(string: topLine, attributes: topAttrs)
                .draw(at: NSPoint(x: alignedX(for: topMeasure.width), y: topY))
            NSAttributedString(string: bottomLine, attributes: botAttrs)
                .draw(at: NSPoint(x: alignedX(for: botMeasure.width), y: botY))

            return true
        }
        img.isTemplate = (!hasAlertColor && !forDarkPreview)
        return img
    }

    static func renderPreviewImage(
        content: StatusBarRenderedContent,
        kind: TemplateKind,
        display: StatusBarDisplayOptions,
        freshness: FreshnessLevel,
        outOfRange: Bool
    ) -> NSImage {
        let alertColor = resolvedAlertTintColor(
            display: display,
            freshness: freshness,
            outOfRange: outOfRange
        )
        // Preview capsule always has a dark menu bar backdrop, so resolve dynamic colors in darkAqua
        let previewColor: NSColor? = alertColor.map { color in
            if color == latencyTintColor { return .systemYellow }
            return color
        }
        let resolvedIcon = resolveIcon(
            kind: kind,
            display: display,
            alertTintColor: previewColor,
            forDarkPreview: true
        )

        if content.isStacked, let bottomLine = content.bottomLine {
            return renderStackedImage(
                topLine: content.topLine,
                bottomLine: bottomLine,
                layoutMode: content.layoutMode,
                display: display,
                leadingIcon: resolvedIcon?.image,
                alertTintColor: previewColor,
                forDarkPreview: true
            )
        }

        // Single-line pixel-identical AppKit preview
        let fontSize: CGFloat = display.compactFont ? 11.5 : 12.5
        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .medium)
        let kern: CGFloat = display.compactFont ? -0.2 : 0.0
        let text = content.topLine
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: previewColor ?? NSColor.white,
            .kern: kern
        ]
        let textSize = NSAttributedString(string: text, attributes: attrs).size()
        let iconW: CGFloat = (resolvedIcon != nil) ? 13.0 : 0.0
        let iconGap: CGFloat = (resolvedIcon != nil && !text.isEmpty) ? 4.0 : 0.0
        let padH: CGFloat = 1.0
        let totalH: CGFloat = 22.0
        let totalW = max(14.0, padH + iconW + iconGap + ceil(textSize.width) + padH)

        let img = NSImage(size: NSSize(width: totalW, height: totalH), flipped: false) { _ in
            if let icon = resolvedIcon?.image {
                let iconSz = icon.size
                let drawH = min(13.0, iconSz.height > 0 ? iconSz.height : 12.0)
                let drawW = iconSz.height > 0 ? (iconSz.width / iconSz.height) * drawH : 12.0
                let iconRect = NSRect(
                    x: padH + (iconW - drawW) / 2.0,
                    y: (totalH - drawH) / 2.0,
                    width: drawW,
                    height: drawH
                )
                icon.draw(in: iconRect)
            }

            if !text.isEmpty {
                let baselineY = (totalH - font.capHeight) / 2.0
                let drawY = baselineY + font.descender
                NSAttributedString(string: text, attributes: attrs)
                    .draw(at: NSPoint(x: padH + iconW + iconGap, y: drawY))
            }
            return true
        }
        img.isTemplate = false
        return img
    }
}
